# frozen_string_literal: true

require 'open3'
require 'optparse'
require_relative 'agent_light_daemon'

# Shows on a blink(1) USB light what Claude Code and Codex in Rex wait for.
module AgentLight
  USAGE = <<~TEXT
    Usage:
      agent-light run [--verbose] [--dry-run]  Follow the agents until stopped; --verbose also logs each signal,
                                               and --dry-run leaves the light alone
      agent-light run --plist                  Print launchd configuration; see SKILL.md for installation
      agent-light play <signal> [options]      Show one signal, with changes to try out
      agent-light demo                         Show every signal in turn
      agent-light status                       Print what the agents report and what the light should show
      agent-light config                       Print all settings, defaults included

    Signals: #{Config::SIGNALS.keys.join(', ')}

    Options of play, named like the settings:
      --color '#rrggbb'  --led both|top|bottom|alternate  --count N  --on SEC  --off SEC
      --fade SEC  --brightness 0..1  --seconds SEC (only for #{Config::LASTING.join(' and ')}, default 5)

    Settings: #{Config.path}
  TEXT

  module_function

  def main(argv)
    command, *rest = argv
    case command
    when 'run' then run(rest)
    when 'play' then play(rest)
    when 'demo'
      raise Error, 'demo takes no arguments' unless rest.empty?

      show(Config::SIGNALS.keys.map { |name| { 'name' => name, 'changes' => {}, 'seconds' => preview(name) } })
    when 'status' then status
    when 'config' then puts JSON.pretty_generate(Config.load.to_h)
    when '-h', '--help', 'help' then puts USAGE
    else
      warn USAGE
      exit 2
    end
  rescue Error, OptionParser::ParseError => e
    abort "agent-light: #{e.message}"
  end

  def run(argv)
    return puts(plist) if argv == ['--plist']
    raise Error, 'run takes --verbose, --dry-run or --plist' unless (argv - %w[--verbose --dry-run]).empty?

    verbose = argv.include?('--verbose')
    return Daemon.new(verbose: verbose, dry_run: true).run if argv.include?('--dry-run')

    lock = AgentLight.lock
    # Exit code 0, so that launchd does not keep starting a second one.
    return warn('agent-light: already running') unless lock

    Daemon.new(verbose: verbose).run
  end

  def play(argv)
    changes = {}
    seconds = nil
    names = OptionParser.new do |o|
      o.on('--color C') { |v| changes['color'] = v }
      o.on('--led LED') { |v| changes['led'] = v }
      o.on('--count N', Integer) { |v| changes['count'] = v }
      %w[on off fade brightness].each { |key| o.on("--#{key} N", Float) { |v| changes[key] = v } }
      o.on('--seconds N', Float) { |v| seconds = v }
    end.parse(argv)
    raise Error, 'play takes one signal' unless names.size == 1

    name = names.first
    raise Error, '--seconds must be from 1 to 60' unless seconds.nil? || seconds.between?(1, 60)

    show([{ 'name' => name, 'changes' => changes, 'seconds' => seconds || preview(name) }])
  end

  def preview(name) = Config::LASTING.include?(name) ? 5.0 : nil

  def show(requests)
    config = Config.load
    effects = requests.map { |r| config.effect(r['name'], r['changes'], seconds: r['seconds']) }
    lock = AgentLight.lock
    return hand_over(requests) unless lock

    player = Player.new(device: config.device)
    begin
      effects.each do |effect|
        puts effect.name
        player.add(effect)
        while (wait = player.tick)
          sleep wait
        end
        raise Error, 'blink1-tool failed; is the light plugged in?' unless player.working
      end
    ensure
      player.close
    end
  end

  def hand_over(requests)
    tmp = "#{request_path}.#{Process.pid}"
    File.write(tmp, JSON.generate(requests))
    File.rename(tmp, request_path)
    50.times do
      return puts("handed to the running agent-light: #{requests.map { |r| r['name'] }.join(', ')}") unless File.exist?(request_path)

      sleep 0.1
    end
    FileUtils.rm_f(request_path)
    raise Error, 'the light is in use by another agent-light command; try again when it ends'
  end

  def status
    config = Config.load
    out, _, result = Open3.capture3(*watch_command('--all', 'once=true'))
    raise Error, 'cannot read agent states from Rex' unless result.success?

    leads = Leads.new(muse_dir)
    tracker = Tracker.new(leads: leads, apps: config.apps)
    out.each_line { |line| tracker.apply(JSON.parse(line)) if line.start_with?('{') }
    tracker.rows.each do |block, record|
      lead = leads.find(block)
      state = [record['state'], record['kind']].compact.join(' ')
      puts [block[-8..], record['app'], state, record['id'].empty? ? '-' : "background #{record['id']}",
            Time.iso8601(record['at']).localtime.strftime('%m-%d %H:%M:%S'), lead ? File.basename(lead) : '-'].join("\t")
    end
    puts "pending: #{tracker.pending || 'nothing (dark)'}"
    held = AgentLight.lock
    puts "agent-light: #{held ? 'not running' : 'running'}"
    held&.close
  rescue Errno::ENOENT
    raise Error, 'rex is not installed'
  end

  def plist
    home = Dir.home.gsub('&', '&amp;').gsub('<', '&lt;').gsub('>', '&gt;')
    <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
      <plist version="1.0"><dict>
      <key>Label</key><string>as.asonas.agent-light</string>
      <key>ProgramArguments</key><array><string>#{home}/.local/bin/agent-light</string><string>run</string></array>
      <key>RunAtLoad</key><true/>
      <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
      <key>EnvironmentVariables</key><dict>
      <key>PATH</key><string>#{home}/.local/share/mise/shims:#{home}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
      <key>LANG</key><string>ja_JP.UTF-8</string><key>RUBYOPT</key><string>-EUTF-8</string></dict>
      <key>WorkingDirectory</key><string>#{home}</string>
      <key>StandardErrorPath</key><string>#{home}/Library/Logs/agent-light.log</string>
      </dict></plist>
    XML
  end
end

AgentLight.main(ARGV) if $PROGRAM_NAME == __FILE__
