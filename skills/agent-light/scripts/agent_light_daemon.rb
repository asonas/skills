# frozen_string_literal: true

require 'json'
require 'fileutils'
require_relative 'agent_light_config'
require_relative 'agent_light_player'
require_relative 'agent_light_tracker'

module AgentLight
  WATCH = File.join(__dir__, 'rex_watch.lua')

  module_function

  def state_dir = ENV['AGENT_LIGHT_STATE'] || File.join(Dir.home, '.local/state/agent-light')
  def muse_dir = ENV['MUSE_TASK_STATE'] || File.join(Dir.home, '.local/state/muse-task')
  def request_path = File.join(state_dir, 'play.json')

  # Only one program may write to the light. Returns nil while another does.
  def lock
    FileUtils.mkdir_p(state_dir)
    file = File.open(File.join(state_dir, 'lock'), File::RDWR | File::CREAT, 0o600)
    return file if file.flock(File::LOCK_EX | File::LOCK_NB)

    file.close
    nil
  end

  # Rex is never started from here: a retry must not bring back a server that
  # asonas stopped.
  def watch_command(*args) = ['rex', '--autostart=false', 'do', WATCH, *args]

  class Daemon
    POLL = 1.0
    # The watcher prints a snapshot every minute.
    SILENCE = 180.0

    def initialize(verbose: false, dry_run: false)
      @verbose = verbose
      @dry_run = dry_run
      @config = Config.load
      @config_at = stamp(Config.path)
      @player = Player.new(**(dry_run ? { tool: '/usr/bin/true' } : {}), device: @config.device, log: method(:log))
      @leads = Leads.new(AgentLight.muse_dir)
      @tracker = Tracker.new(leads: @leads, apps: @config.apps)
      @receipt = File.join(AgentLight.muse_dir, 'inbox.read')
      @receipt_at = stamp(@receipt)
      @start_at = 0
      @delay = 2
      @buffer = +''
      FileUtils.rm_f(AgentLight.request_path) unless dry_run
    end

    def run
      wake, signal = IO.pipe
      %w[TERM INT HUP].each { |name| trap(name) { signal.write_nonblock('.', exception: false) } }
      log('started')
      loop do
        poll if clock >= (@poll_at ||= 0)
        open_watcher if @rex.nil? && clock >= @start_at
        close_watcher('is silent') if @rex && clock - @heard_at > SILENCE
        wait = [@player.tick, @poll_at - clock].compact.min
        ready, = IO.select([wake, @rex].compact, nil, nil, [wait, 0].max)
        break if ready&.include?(wake)

        read if ready&.include?(@rex)
      end
    ensure
      @player.close
      close_watcher(nil) if @rex
      log('stopped')
    end

    private

    def poll
      @poll_at = clock + POLL
      reload
      at = stamp(@receipt)
      show('received') if at && at != @receipt_at
      @receipt_at = at
      play_request unless @dry_run
    end

    def reload
      at = stamp(Config.path)
      return if at == @config_at

      @config_at = at
      @config = Config.load
      @player.device = @config.device
      @tracker.apps = @config.apps
      update
      log('read the settings again')
    rescue Error => e
      log("kept the previous settings: #{e.message}")
    end

    # From `agent-light play` while this program holds the light.
    def play_request
      path = AgentLight.request_path
      return unless File.exist?(path)

      requests = JSON.parse(File.read(path))
      FileUtils.rm_f(path)
      requests.each { |r| @player.add(@config.effect(r['name'], r['changes'], seconds: r['seconds'])) }
    rescue SystemCallError, JSON::ParserError, Error => e
      FileUtils.rm_f(path)
      log("could not play a request: #{e.class}")
    end

    def show(name)
      log("signal #{name}") if @verbose
      @player.add(@config.effect(name)) if @config.enabled?(name)
    end

    def update
      name = @tracker.pending
      log("pending #{name || 'nothing'}") if @verbose && name != @pending
      @pending = name
      @player.pending = name && @config.enabled?(name) ? @config.effect(name) : nil
    end

    def open_watcher
      @buffer.clear
      @tracker.reset
      @heard_at = clock
      # stderr could quote what a terminal reported, so it is not kept.
      @rex = IO.popen([*AgentLight.watch_command('--all'), { in: File::NULL, err: File::NULL, pgroup: true }])
    rescue SystemCallError => e
      retry_later("could not start (#{e.class})")
    end

    def close_watcher(reason)
      begin
        Process.kill(:TERM, @rex.pid)
      rescue Errno::ESRCH
        nil
      end
      @rex.close
      @rex = nil
      # Nothing is known without Rex, so nobody is shown as waiting.
      @tracker.reset
      update
      retry_later(reason) if reason
    end

    def retry_later(reason)
      log("the Rex watcher #{reason}; trying again") unless @lost
      @lost = true
      @start_at = clock + @delay
      @delay = [@delay * 2, 30].min
    end

    def read
      @buffer << @rex.read_nonblock(65_536)
      while (line = @buffer.slice!(/\A.*\n/))
        handle(line) if line.start_with?('{')
      end
    rescue IO::WaitReadable
      nil
    rescue EOFError
      close_watcher('ended')
    end

    def handle(line)
      message = JSON.parse(line)
      @heard_at = clock
      log('connected to Rex') if @start_at.zero? || @lost
      @start_at = clock
      @lost = false
      @delay = 2
      @tracker.apply(message).each { |name| show(name) }
      update
    rescue JSON::ParserError, ArgumentError, TypeError, NoMethodError => e
      log("skipped a report from Rex: #{e.class}")
    end

    def stamp(path)
      File.mtime(path)
    rescue SystemCallError
      nil
    end

    def log(text) = warn("#{Time.now.strftime('%F %T')} #{text}")
    def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
