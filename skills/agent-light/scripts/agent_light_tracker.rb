# frozen_string_literal: true

require 'json'
require 'time'

module AgentLight
  # Decides what to show from the states agents report to Rex. A pending
  # question or permission lasts until it is resolved. Everything else is a
  # signal that is returned once.
  class Tracker
    ACTIVE = %w[working blocked].freeze
    ROOT = ''

    Block = Struct.new(:records, :turn)

    def initialize(leads:, apps:)
      @leads = leads
      @apps = apps
      reset
    end

    attr_writer :apps

    # The next snapshot is a baseline: work finished before it is old news.
    def reset
      @blocks = {}
      @baseline = true
    end

    def apply(message)
      case message['type']
      when 'snapshot' then snapshot(list(message['blocks']))
      when 'status' then [change(message['block'], message['record'])].compact
      when 'removed'
        list(message['ids']).each { |id| @blocks[message['block']]&.records&.delete(id) }
        []
      when 'closed'
        @blocks.delete(message['block'])
        []
      else []
      end
    end

    # A child record can wait for a person too, such as the folder trust
    # dialog of Codex, so every record counts here.
    def pending
      kinds = @blocks.each_value.flat_map { |b| b.records.values }
                     .select { |r| watched?(r) && r['state'] == 'blocked' }.map { |r| r['kind'] }
      return if kinds.empty?

      kinds.include?('permission') ? 'permission' : 'question'
    end

    def rows
      @blocks.flat_map { |id, b| b.records.values.select { |r| watched?(r) }.map { |r| [id, r] } }
    end

    private

    # Lua cannot tell an empty list from an empty table.
    def list(value) = value.is_a?(Array) ? value : []

    def watched?(record) = @apps.empty? || @apps.include?(record['app'])

    def snapshot(blocks)
      baseline = @baseline
      @baseline = false
      seen = blocks.to_h { |b| [b['block'], list(b['records'])] }
      @blocks.keep_if { |id, _| seen.key?(id) }
      seen.flat_map do |id, records|
        known = !baseline && @blocks.key?(id)
        @blocks[id]&.records&.keep_if { |key, _| records.any? { |r| r['id'] == key } }
        records.sort_by { |r| r['id'] == ROOT ? 1 : 0 }.map { |r| change(id, r) }.compact.then { |s| known ? s : [] }
      end
    end

    # Only the root record speaks for the agent. Child records are its
    # background work, whose end is not the end of the agent's.
    def change(id, record)
      block = (@blocks[id] ||= Block.new({}, nil))
      old = block.records[record['id']]
      return if old && time(record) < time(old)

      block.records[record['id']] = record
      return unless record['id'] == ROOT

      was_active = old && ACTIVE.include?(old['state'])
      if ACTIVE.include?(record['state'])
        block.turn = time(record) unless was_active
        return
      end
      return unless was_active && watched?(record)

      case record['state']
      when 'error' then 'error'
      when 'done'
        busy = block.records.any? { |key, r| key != ROOT && r['state'] == 'working' }
        @leads.outcome(id, since: block.turn, busy: busy)
      end
    end

    def time(record) = Time.iso8601(record['at'])
  end

  # Reads the task folders of muse-task.
  class Leads
    def initialize(dir)
      @dir = dir
    end

    # A lead also ends its turn to wait for CI or a coder. It has finished only
    # when it wrote its result, or asked asonas for something, in this turn.
    def outcome(block, since:, busy:)
      lead = find(block)
      return 'agent_done' if lead.nil? || File.exist?(File.join(lead, 'taken'))
      return 'lead_waiting' if fresh?(File.join(lead, 'status.json'), since) && needs(lead).start_with?('asonas:')

      result = File.join(lead, 'result.md')
      if fresh?(result, since)
        status = File.foreach(result).lazy.filter_map { |l| l[/\Astatus:\s*(\S+)/, 1] }.first
        return %w[needs-decision blocked].include?(status) ? 'lead_waiting' : 'lead_done'
      end
      busy ? nil : 'agent_done'
    rescue SystemCallError
      'agent_done'
    end

    def find(block)
      Dir.glob(File.join(@dir, '*', 'launch.json')).each do |path|
        launch = parse(path)
        found = launch.dig('initial_windows', 0, 'block_ids', 0) || launch.dig('block_ids', 0)
        return File.dirname(path) if found == block
      end
      nil
    end

    private

    def needs(lead) = parse(File.join(lead, 'status.json'))['needs'].to_s.strip

    def fresh?(path, since) = File.exist?(path) && File.mtime(path) >= since

    def parse(path)
      value = JSON.parse(File.read(path))
      value.is_a?(Hash) ? value : {}
    rescue SystemCallError, JSON::ParserError
      {}
    end
  end
end
