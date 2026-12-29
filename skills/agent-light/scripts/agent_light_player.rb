# frozen_string_literal: true

module AgentLight
  # Plays one effect at a time through blink1-tool without blocking the caller.
  # Signals are shown in the order they came; the pending state fills the rest.
  class Player
    RETRY = 10.0
    # blink1-tool can run forever, for example on a pattern it cannot read.
    GRACE = 3.0

    def initialize(tool: ENV['AGENT_LIGHT_BLINK1'] || 'blink1-tool', device: nil, log: ->(_) {})
      @tool = tool
      @device = device
      @log = log
      @queue = []
      @retry_at = 0
      @working = true
      # Whatever an earlier program left on.
      @shown = :unknown
    end

    attr_writer :device
    attr_reader :working

    def add(effect) = @queue << effect

    # The effect that lasts, or nil for a dark light.
    def pending=(effect)
      @pending = effect
    end

    # Returns the seconds until the player has something to do, or nil.
    def tick(now = clock)
      reap(now)
      stop if @pid && @current.equal?(@lasting) && (@queue.any? || @lasting != @pending)
      start(now) unless @pid
      return [@ends - now, 0.02].max if @pid

      [@retry_at - now, 0.02].max if @pending
    end

    def close
      stop
      @queue.clear
      clear
    end

    private

    def start(now)
      effect = @queue.shift
      @lasting = nil
      unless effect
        if @pending.nil?
          clear if @shown
          return
        end
        return if now < @retry_at

        effect = @lasting = @pending
      end
      # What the last effect left on must not mix with the next one.
      clear unless @shown.nil? || @shown == effect
      @shown = @current = effect
      @pid = spawn_tool(*effect.args)
      @ends = now + effect.seconds
      failed(now, 'is not installed') unless @pid
    end

    def reap(now)
      return unless @pid

      if Process.wait(@pid, Process::WNOHANG)
        @pid = nil
        status = $?
        status.success? ? worked : failed(now, "failed with exit code #{status.exitstatus.inspect}")
      elsif now > @ends + GRACE
        stop
        failed(now, 'did not finish')
      end
    end

    # A signal that could not be shown is dropped: hours later it would be old news.
    def failed(now, reason)
      @queue.clear
      @shown = :unknown
      @retry_at = now + RETRY
      @log.call("blink1-tool #{reason}; the light may be unplugged") if @working
      @working = false
    end

    def worked
      @log.call('blink1-tool works again') unless @working
      @working = true
    end

    def stop
      return unless @pid

      Process.kill(:KILL, @pid)
      Process.wait(@pid)
      @pid = nil
    end

    def clear
      @shown = nil
      pid = spawn_tool('-q', '-m', '0', '--rgb', '000000') or return
      limit = clock + GRACE
      until Process.wait(pid, Process::WNOHANG)
        if clock > limit
          Process.kill(:KILL, pid)
          Process.wait(pid)
          break
        end
        sleep 0.005
      end
    end

    # In its own process group, so that Ctrl-C reaches this program alone and
    # the light is turned off by it.
    def spawn_tool(*args)
      device = @device ? ['-d', @device] : []
      Process.spawn(@tool, *device, *args, in: File::NULL, out: File::NULL, err: File::NULL, pgroup: true)
    rescue SystemCallError
      nil
    end

    def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
