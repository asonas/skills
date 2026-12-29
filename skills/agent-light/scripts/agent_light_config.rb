# frozen_string_literal: true

require 'json'

module AgentLight
  class Error < StandardError; end

  # What each signal looks like. The file holds only what differs from here.
  class Config
    LEDS = { 'both' => 0, 'top' => 1, 'bottom' => 2, 'alternate' => nil }.freeze
    # A lasting signal is played in pieces of this length, so that an unplugged
    # light is noticed and a light that comes back shows it again.
    PIECE = 20.0
    LASTING = %w[permission question].freeze
    SIGNALS = {
      'permission' => { 'color' => '#ff0000', 'on' => 0.5, 'off' => 0.5 },
      'question' => { 'color' => '#ffb000', 'on' => 1.0, 'off' => 0 },
      'lead_done' => { 'color' => '#00ff00', 'count' => 3, 'on' => 0.7, 'off' => 0.3 },
      'lead_waiting' => { 'color' => '#ffb000', 'count' => 5, 'on' => 0.5, 'off' => 0.3 },
      'agent_done' => { 'color' => '#0050ff', 'count' => 2, 'on' => 0.7, 'off' => 0.3 },
      'received' => { 'color' => '#b000ff', 'count' => 2, 'on' => 0.7, 'off' => 0.3 },
      'error' => { 'color' => '#ffffff', 'count' => 4, 'on' => 0.3, 'off' => 0.3 }
    }.freeze
    COMMON = { 'enabled' => true, 'led' => 'both', 'fade' => 0.1 }.freeze
    DEFAULTS = { 'brightness' => 0.1, 'device' => nil, 'apps' => %w[claude-code codex] }.freeze

    Effect = Struct.new(:name, :args, :seconds)

    def self.path = ENV['AGENT_LIGHT_CONFIG'] || File.join(Dir.home, '.config/agent-light/config.json')

    def self.load(file = path)
      new(File.exist?(file) ? JSON.parse(File.read(file)) : {})
    rescue SystemCallError, JSON::ParserError
      raise Error, "cannot read #{file} as JSON"
    end

    def initialize(data = {})
      raise Error, 'the settings must be a JSON object' unless data.is_a?(Hash)

      reject_unknown(data, DEFAULTS.keys + ['signals'], 'setting')
      @top = DEFAULTS.merge(data.except('signals'))
      apps = @top['apps']
      raise Error, 'apps must be a list of names' unless apps.is_a?(Array) && apps.all?(String)
      raise Error, 'device must be a serial number' unless @top['device'].nil? || @top['device'].is_a?(String)

      given = data.fetch('signals', {})
      raise Error, 'signals must be a JSON object' unless given.is_a?(Hash)

      reject_unknown(given, SIGNALS.keys, 'signal')
      @signals = SIGNALS.to_h { |name, base| [name, merge(name, base, given.fetch(name, {}))] }
    end

    def to_h = @top.merge('signals' => @signals)
    def apps = @top['apps']
    def device = @top['device']
    def signal(name) = @signals.fetch(name) { raise Error, "unknown signal: #{name} (#{SIGNALS.keys.join(', ')})" }
    def enabled?(name) = signal(name)['enabled']

    # seconds: shows a lasting signal only this long, to try it out.
    def effect(name, changes = {}, seconds: nil)
      s = merge(name, signal(name), changes)
      period = s['on'] + s['off']
      if LASTING.include?(name)
        length = seconds || PIECE
        count = s['off'].zero? ? 1 : [(length / period).floor, 1].max
        s = s.merge('on' => length) if s['off'].zero?
      else
        count = s['count']
      end
      steps = steps(s)
      pattern = [count, *steps.flat_map { |rgb, time, led| [rgb, format('%.3f', time), led] }].join(',')
      args = ['-q', '-g', '-m', (s['fade'] * 1000).round.to_s, '--playpattern', pattern]
      Effect.new(name, args, count * steps.sum { |_, time, _| time })
    end

    private

    def steps(signal)
      rgb = scale(signal['color'], signal['brightness'])
      on, off, led = signal.values_at('on', 'off', 'led')
      black = '#000000'
      if led == 'alternate'
        return [[black, 0, 2], [rgb, on, 1], [black, 0, 1], [rgb, off, 2]]
      end

      steps = [[rgb, on, LEDS[led]]]
      steps << [black, off, LEDS[led]] if off.positive?
      steps
    end

    # blink1-tool corrects gamma after dimming, which leaves two or three
    # levels for a dim color and turns yellow into red. Correct it first here.
    def scale(color, brightness)
      levels = color.delete_prefix('#').scan(/../).map { |c| ((c.hex / 255.0)**2.2 * brightness * 255).round }
      format('#%02x%02x%02x', *levels)
    end

    def merge(name, base, changes)
      raise Error, "#{name} must be a JSON object" unless changes.is_a?(Hash)

      s = COMMON.merge('brightness' => @top['brightness']).merge(base)
      reject_unknown(changes, %w[enabled color led count on off fade brightness], "#{name} setting")
      s = s.merge(changes)
      check(name, 'enabled', [true, false].include?(s['enabled']))
      check(name, 'color', s['color'].is_a?(String) && s['color'].match?(/\A#?\h{6}\z/), 'like #ff8800')
      check(name, 'led', LEDS.key?(s['led']), "one of #{LEDS.keys.join(', ')}")
      check(name, 'brightness', number?(s['brightness'], 0, 1), 'from 0 to 1')
      check(name, 'on', number?(s['on'], 0.05, 60), 'from 0.05 to 60 seconds')
      check(name, 'off', s['off'] == 0 || number?(s['off'], 0.05, 60), '0, or from 0.05 to 60 seconds')
      check(name, 'off', s['off'].positive?, 'above 0 when led is alternate') if s['led'] == 'alternate'
      check(name, 'fade', number?(s['fade'], 0, 60), 'from 0 to 60 seconds')
      if LASTING.include?(name)
        check(name, 'count', !s.key?('count'), 'left out, because this signal lasts')
      else
        # blink1-tool takes 0 as forever.
        check(name, 'count', s['count'].is_a?(Integer) && s['count'].between?(1, 100), 'from 1 to 100')
      end
      s
    end

    def number?(value, min, max) = value.is_a?(Numeric) && value.between?(min, max)

    def check(name, key, valid, expected = 'true or false')
      raise Error, "#{name}: #{key} must be #{expected}" unless valid
    end

    def reject_unknown(data, known, what)
      extra = data.keys - known
      raise Error, "unknown #{what}: #{extra.join(', ')}" unless extra.empty?
    end
  end
end
