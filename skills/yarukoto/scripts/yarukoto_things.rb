# frozen_string_literal: true

require 'rubygems/version'
require 'json'
require 'open3'

module Yarukoto
  class ThingsUnavailable < StandardError; end
  class ThingsSetupError < StandardError; end
  class ThingsRejected < StandardError; end

  class ThingsMCP
    STATUSES = %w[open completed canceled].freeze

    def initialize
      path = ENV.fetch('YARUKOTO_THINGS_MCP', '/Applications/Things3.app/Contents/MacOS/thingscli')
      raise ThingsSetupError, "things-sync を飛ばしました: Things の MCP サーバーがありません（#{path}）。Things for Mac を 3.26 以降に更新（または導入）してください" unless File.executable?(path)

      @input, @output, @wait = Open3.popen2(path, 'mcp', err: File::NULL)
      @buffer = +''
      @sequence = 0
      result = request('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'yarukoto', version: '1' } })
      info = result['serverInfo']
      raise ThingsUnavailable, 'invalid serverInfo' unless info.is_a?(Hash) && info['version'].is_a?(String)
      version = info['version']
      raise ThingsSetupError, "things-sync を飛ばしました: Things #{version} は古すぎます。Things for Mac を 3.26 以降に更新してください" if Gem::Version.new(version) < Gem::Version.new('3.26')

      send_message({ jsonrpc: '2.0', method: 'notifications/initialized' }, deadline(30))
    rescue StandardError
      close
      raise
    end

    def deadline(seconds)
      Process.clock_gettime(Process::CLOCK_MONOTONIC) + Float(ENV.fetch('YARUKOTO_THINGS_TIMEOUT', seconds.to_s))
    end

    def wait_io(io, writing, limit)
      remaining = limit - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise ThingsUnavailable, 'timed out' if remaining <= 0 || !IO.select(writing ? nil : [io], writing ? [io] : nil, nil, remaining)
    end

    def send_message(message, limit)
      bytes = (JSON.generate(message) + "\n").b
      until bytes.empty?
        count = @input.write_nonblock(bytes, exception: false)
        if count == :wait_writable
          wait_io(@input, true, limit)
        else
          bytes = bytes.byteslice(count..)
        end
        raise ThingsUnavailable, 'timed out' if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= limit
      end
    end

    def request(method, params, seconds = 30)
      limit = deadline(seconds)
      id = (@sequence += 1)
      send_message({ jsonrpc: '2.0', id: id, method: method, params: params }, limit)
      loop do
        while (line = @buffer.slice!(/.*?\n/m))
          response = JSON.parse(line.force_encoding(Encoding::UTF_8))
          raise ThingsUnavailable, 'invalid JSON-RPC response' unless response.is_a?(Hash) && response['jsonrpc'] == '2.0'
          next unless response['id'] == id
          raise ThingsUnavailable, response['error'].to_s if response.key?('error')

          result = response.fetch('result')
          raise ThingsUnavailable, 'invalid result' unless result.is_a?(Hash)
          return result
        end
        wait_io(@output, false, limit)
        bytes = @output.read_nonblock(65_536, exception: false)
        raise ThingsUnavailable, 'server disconnected' if bytes.nil?
        @buffer << bytes.b unless bytes == :wait_readable
      end
    rescue IOError, SystemCallError, JSON::ParserError, KeyError, ArgumentError => e
      raise ThingsUnavailable, e.message
    end

    def call(name, arguments, writing: false)
      result = request('tools/call', { name: name, arguments: arguments }, writing ? 60 : 30)
      if result.key?('isError') && ![true, false].include?(result['isError'])
        raise ThingsUnavailable, 'invalid isError'
      end
      if result['isError']
        parts = result['content']
        raise ThingsUnavailable, 'invalid error content' unless parts.is_a?(Array) && parts.all? { |part| part.is_a?(Hash) }

        texts = parts.map { |part| part['text'] }.compact
        raise ThingsUnavailable, 'invalid error text' unless !texts.empty? && texts.all? { |text| text.is_a?(String) }

        raise ThingsRejected, texts.join(' ')
      end
      content = result.fetch('structuredContent')
      raise ThingsUnavailable, 'invalid structuredContent' unless content.is_a?(Hash) && content['items'].is_a?(Array)
      content['items'].each do |item|
        raise ThingsUnavailable, 'invalid item' unless item.is_a?(Hash) && item['id'].is_a?(String) && item['type'].is_a?(String) && item['attributes'].is_a?(Hash)

        item['attributes'].each do |key, value|
          invalid = if %w[completed canceled trashed].include?(key)
                      value != true && value != false
                    elsif %w[title deadline notes list-id].include?(key)
                      !value.is_a?(String)
                    end
          raise ThingsUnavailable, "invalid attribute #{key}" if invalid
        end
      end
      content
    rescue KeyError, TypeError => e
      raise ThingsUnavailable, e.message
    end

    def find(arguments)
      items = []
      cursors = []
      loop do
        result = call('FindItems', arguments)
        items.concat(result['items'])
        cursor = result['nextCursor']
        return items unless cursor
        raise ThingsUnavailable, 'invalid pagination cursor' unless cursor.is_a?(String) && !cursor.empty? && !cursors.include?(cursor)

        cursors << cursor
        arguments = { cursor: cursor }
      end
    end

    def read_ids(ids)
      ids.uniq.each_slice(100).flat_map do |batch|
        loop do
          break [] if batch.empty?
          begin
            break find(ids: batch, status: STATUSES)
          rescue ThingsRejected => e
            index = e.message[/"ids\[(\d+)\]": Bad BSIdentifier format/, 1]
            raise ThingsUnavailable, e.message unless index && index.to_i < batch.size

            batch.delete_at(index.to_i)
          end
        end
      end
    end

    def validate(items)
      result = call('CreateOrUpdateItems', { items: items, dryRun: true })
      raise ThingsUnavailable, 'invalid dryRun response' unless result['dryRun'] == true
    end

    def close
      @input&.close unless @input&.closed?
      if @wait && !@wait.join(1)
        Process.kill('TERM', @wait.pid) rescue nil
        unless @wait.join(0.15)
          Process.kill('KILL', @wait.pid) rescue nil
          @wait.join
        end
      end
    ensure
      @output&.close unless @output&.closed?
    end
  end

  class ThingsPending
    attr_reader :broken

    def initialize(path)
      @path = path
      @ids = File.exist?(path) ? JSON.parse(File.read(path)) : []
      raise ArgumentError unless @ids.is_a?(Array) && @ids.all? { |id| id.is_a?(String) }
    rescue StandardError
      @broken = true
      @ids = []
    end

    def include?(id)
      @ids.include?(id)
    end

    def change(add: [], remove: [])
      raise Error, 'cannot read things-pending.json; creation is blocked' if broken

      ids = (@ids + add).uniq - remove
      temp = "#{@path}.#{Process.pid}.tmp"
      File.write(temp, JSON.generate(ids), mode: 'w', perm: 0o600)
      File.rename(temp, @path)
      @ids = ids
    ensure
      File.unlink(temp) if temp && File.exist?(temp)
    end
  end

  module_function

  def things_mcp_sync(targets, names, dry, pending)
    targets = targets.select { |_, data, _| !%w[proposed snoozed].include?(data['status']) && (!data['things_id'].to_s.empty? || %w[todo waiting doing].include?(data['status'])) }
    return false if targets.empty?

    client = ThingsMCP.new
    failed = false
    notices = []
    preparing = true
    warning = lambda do |id, reason, failure = true|
      message = "yarukoto: warning: #{id}: #{reason.to_s.gsub(/[\r\n]+/, ' ')}"
      preparing ? notices << message : warn(message)
      failed = true if failure
    end
    found = client.read_ids(targets.map { |_, data, _| data['things_id'].to_s }.reject(&:empty?)).to_h { |item| [item['id'], item] }
    plans = targets.filter_map do |id, data, body|
      begin
        if data['things_id'].to_s.empty? && %w[todo waiting doing].include?(data['status'])
          raise Error, 'cannot read things-pending.json; creation is blocked' if pending.broken
          if pending.include?(id)
            link = "obsidian://open?vault=asonas&file=yarukoto/#{id}"
            existing = client.find(types: ['to-do'], status: ThingsMCP::STATUSES, notes: link).find do |item|
              item['type'] == 'to-do' && !item['attributes']['trashed'] && item['attributes']['notes'].to_s.lines.map(&:chomp).include?(link)
            end
            next [id, data, 'link', [existing['id']]] if existing
          end
        end
        item = found[data['things_id']]
        attributes = item && item['attributes']
        state = if data['things_id'].to_s.empty?
                  nil
                elsif !item || item['type'] != 'to-do' || attributes['trashed']
                  ['missing']
                else
                  [attributes['canceled'] ? 'canceled' : attributes['completed'] ? 'completed' : 'open', attributes['title'], attributes['deadline']]
                end
        plan = thing_plan(id, data, body, names, state)
        if plan && plan.first == 'missing'
          warning.call(id, "Things to do #{plan.last.first} not found", false)
          next
        end
        [id, data, *plan] if plan
      rescue ThingsRejected => e
        raise ThingsUnavailable, e.message
      rescue Error, KeyError, Psych::Exception, SystemCallError, NoMethodError, TypeError, ArgumentError => e
        warning.call(id, e.message)
        nil
      end
    end
    if dry
      notices.each { |message| warn message }
      plans.each { |id, _, op, args| thing_preview(id, op, args) }
      return failed
    end

    writes = plans.select { |_, _, op, _| %w[create update complete cancel].include?(op) }
    area_ids = {}
    if writes.any? { |_, _, op, _| op == 'create' }
      client.find(types: ['area']).each do |item|
        next unless item['type'] == 'area' && !item['attributes']['trashed']

        area_ids[item['attributes']['title'].to_s.downcase] ||= item['id']
      end
    end
    build = lambda do |group|
      areas = {}
      todos = group.map do |id, _, op, args|
        if op == 'create'
          name, title, notes, due = args
          key = name.downcase
          area_id = area_ids[key] || (areas[key] ||= { type: 'area', id: "area-#{areas.size}", operation: 'create', attributes: { title: name } })[:id]
          { type: 'to-do', id: id, operation: 'create', attributes: { title: title, notes: notes, deadline: due, 'list-id': area_id } }
        else
          attrs = case op
                  when 'update' then { title: args[1], deadline: args[2] }
                  when 'complete' then { completed: true }
                  when 'cancel' then { canceled: true }
                  end
          { type: 'to-do', id: args[0], operation: 'update', attributes: attrs }
        end
      end
      areas.values + todos
    end
    validate = lambda do |group|
      next [] if group.empty?
      begin
        client.validate(build.call(group))
        group
      rescue ThingsRejected => e
        if group.size == 1
          warning.call(group.first[0], e.message)
          []
        else
          middle = group.size / 2
          validate.call(group.take(middle)) + validate.call(group.drop(middle))
        end
      end
    end
    # Every chunk is validated before any local or remote mutation.
    groups = writes.each_slice(200).map { |group| validate.call(group) }.reject(&:empty?)
    if groups.flatten(1).size != writes.size
      rejection = nil
      groups.each do |group|
        begin
          client.validate(build.call(group))
        rescue ThingsRejected => e
          rejection = e.message
          break
        end
      end
      if rejection
        groups.flatten(1).each { |id,| warning.call(id, rejection) }
        groups = []
      end
    end
    preparing = false
    notices.each { |message| warn message }
    plans.select { |_, _, op, _| %w[pull link].include?(op) }.each do |id, data, op, args|
      begin
        thing_save(id, data, op, args, args.first)
        pending.change(remove: [id]) if op == 'link'
      rescue StandardError => e
        warning.call(id, e.message)
      end
    end
    blocked = false
    groups.each do |group|
      if blocked
        group.each { |id,| warning.call(id, 'an earlier Things write failed; not sending this batch') }
        next
      end
      begin
        creates = group.select { |_, _, op, _| op == 'create' }.map(&:first)
        pending.change(add: creates) unless creates.empty?
        operations = build.call(group)
        result = client.call('CreateOrUpdateItems', { items: operations, dryRun: false }, writing: true)
        assigned = result['assignedIDs']
        raise ThingsUnavailable, 'missing assignedIDs' if !creates.empty? && !assigned.is_a?(Hash)
        raise ThingsUnavailable, 'invalid write response' if result['dryRun'] == true

        operations.select { |item| item[:type] == 'area' }.each do |area|
          real = assigned[area[:id]]
          if real.is_a?(String) && !real.empty?
            area_ids[area[:attributes][:title].downcase] = real
          else
            blocked = true
            group.select { |_, _, op, args| op == 'create' && args.first.downcase == area[:attributes][:title].downcase }.each do |id,|
              warning.call(id, 'Things write result unknown; will retry on the next run: missing area assignedID')
            end
          end
        end
        group.each do |id, data, op, args|
          begin
            tid = assigned[id] if op == 'create'
            if op == 'create' && (!tid.is_a?(String) || tid.empty?)
              warning.call(id, 'Things write result unknown; will retry on the next run: missing assignedID')
              blocked = true
              next
            end
            thing_save(id, data, op, args, tid)
            pending.change(remove: [id]) if op == 'create'
          rescue StandardError => e
            warning.call(id, e.message)
          end
        end
      rescue StandardError => e
        group.each { |id,| warning.call(id, "Things write result unknown; will retry on the next run: #{e.message}") }
        blocked = true
      end
    end
    failed
  rescue ThingsSetupError => e
    raise Error, e.message
  rescue ThingsUnavailable, ThingsRejected, SystemCallError, IOError, KeyError, ArgumentError => e
    reason = e.message.gsub(/[\r\n]+/, ' ')
    raise Error, "things-sync を飛ばしました: Things の MCP サーバーが応答しません（#{reason}）。Things を開いて動くか確かめ、もう一度実行してください"
  ensure
    client&.close
  end
end
