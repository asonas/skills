# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'rbconfig'
require_relative '../skills/agent-light/scripts/agent_light'

module AgentLightFixtures
  T0 = Time.utc(2026, 12, 10, 3, 0, 0)

  def at(seconds) = (T0 + seconds).iso8601(6)

  def record(state, seconds, id: '', kind: nil, app: 'claude-code')
    { 'id' => id, 'state' => state, 'kind' => kind, 'app' => app, 'at' => at(seconds) }
  end

  def status(state, seconds, block: 'block:a', **rest)
    { 'type' => 'status', 'block' => block, 'record' => record(state, seconds, **rest) }
  end

  def snapshot(blocks)
    { 'type' => 'snapshot', 'blocks' => blocks.map { |id, records| { 'block' => id, 'records' => records } } }
  end
end

class AgentLightTrackerTest < Minitest::Test
  include AgentLightFixtures

  def setup
    @dir = Dir.mktmpdir('agent-light-')
    @tracker = AgentLight::Tracker.new(leads: AgentLight::Leads.new(@dir), apps: %w[claude-code codex])
    @tracker.apply(snapshot({}))
  end

  def teardown = FileUtils.rm_rf(@dir)

  def apply(...) = @tracker.apply(status(...))

  def lead(name = 'lead-x', block: 'block:a')
    dir = File.join(@dir, name)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, 'launch.json'), JSON.generate('block_ids' => [block]))
    dir
  end

  def write(dir, name, text, seconds)
    path = File.join(dir, name)
    File.write(path, text)
    File.utime(T0 + seconds, T0 + seconds, path)
  end

  def needs(dir, text, seconds) = write(dir, 'status.json', JSON.generate('needs' => text), seconds)

  def test_permission_wins_over_question_until_each_is_resolved
    assert_empty apply('blocked', 1, kind: 'question')
    assert_equal 'question', @tracker.pending
    apply('blocked', 2, block: 'block:b', kind: 'permission')
    assert_equal 'permission', @tracker.pending
    apply('working', 3, block: 'block:b')
    assert_equal 'question', @tracker.pending
    @tracker.apply('type' => 'closed', 'block' => 'block:a')
    assert_nil @tracker.pending
  end

  def test_other_reasons_to_wait_count_as_a_question
    apply('blocked', 1, kind: 'auth')
    assert_equal 'question', @tracker.pending
    apply('blocked', 2)
    assert_equal 'question', @tracker.pending
  end

  def test_a_child_record_can_wait_but_its_work_does_not_signal
    assert_empty apply('working', 1, id: 'job')
    assert_nil @tracker.pending
    assert_empty apply('done', 2, id: 'job')
    apply('blocked', 3, id: 'startup/trust', kind: 'permission', app: 'codex')
    assert_equal 'permission', @tracker.pending
    @tracker.apply('type' => 'removed', 'block' => 'block:a', 'ids' => ['startup/trust'])
    assert_nil @tracker.pending
  end

  def test_an_end_signals_once
    apply('working', 1)
    assert_equal ['agent_done'], apply('done', 2)
    assert_empty apply('done', 3)
    apply('working', 4)
    assert_equal ['error'], apply('error', 5)
    assert_empty apply('idle', 6)
  end

  def test_an_interrupted_agent_does_not_signal
    apply('working', 1)
    assert_empty apply('idle', 2)
  end

  def test_other_programs_are_ignored
    apply('blocked', 1, kind: 'permission', app: 'brew')
    assert_nil @tracker.pending
    assert_empty apply('done', 2, app: 'brew')
  end

  def test_what_was_there_at_the_start_does_not_signal_but_still_waits
    @tracker.reset
    old = { 'block:a' => [record('done', 1)], 'block:b' => [record('error', 1)],
            'block:c' => [record('blocked', 1, kind: 'permission')] }
    assert_empty @tracker.apply(snapshot(old))
    assert_equal 'permission', @tracker.pending
  end

  def test_a_later_snapshot_repairs_missed_events
    apply('working', 1)
    apply('blocked', 2, block: 'block:b', kind: 'question')
    assert_equal ['agent_done'], @tracker.apply(snapshot('block:a' => [record('done', 5)], 'block:new' => [record('done', 5)]))
    assert_nil @tracker.pending
    assert_empty apply('working', 3), 'an event older than the snapshot must not bring the state back'
    assert_empty apply('done', 5)
  end

  def test_a_lead_that_wrote_its_result_is_done
    dir = lead
    apply('working', 10)
    apply('blocked', 20, kind: 'permission')
    apply('working', 30)
    write(dir, 'result.md', "status: done\n", 15)
    assert_equal ['lead_done'], apply('done', 40)
    apply('working', 50)
    assert_equal ['agent_done'], apply('done', 60), 'the same result must not count twice'
  end

  def test_a_lead_that_needs_asonas_waits
    dir = lead
    apply('working', 10)
    write(dir, 'result.md', "status: done\n", 15)
    needs(dir, 'asonas: PR を見る', 16)
    assert_equal ['lead_waiting'], apply('done', 20)
    apply('working', 30)
    write(dir, 'result.md', "status: done\n", 35)
    assert_equal ['lead_done'], apply('done', 40), 'an old request must not count'
  end

  def test_a_lead_that_needs_someone_else_or_stops_for_a_decision
    dir = lead
    apply('working', 10)
    write(dir, 'result.md', "status: done\n", 15)
    needs(dir, 'reviewer: 見る', 16)
    assert_equal ['lead_done'], apply('done', 20)
    %w[needs-decision blocked].each_with_index do |state, i|
      apply('working', 30 + i * 10)
      write(dir, 'result.md', "status: #{state}\n", 32 + i * 10)
      assert_equal ['lead_waiting'], apply('done', 35 + i * 10)
    end
  end

  def test_a_lead_waiting_for_background_work_is_silent
    lead
    apply('working', 10)
    apply('working', 11, id: 'ci')
    assert_empty apply('done', 20)
  end

  def test_a_lead_taken_by_asonas_is_an_ordinary_agent
    dir = lead
    FileUtils.touch(File.join(dir, 'taken'))
    apply('working', 10)
    write(dir, 'result.md', "status: done\n", 15)
    assert_equal ['agent_done'], apply('done', 20)
  end
end

class AgentLightConfigTest < Minitest::Test
  def pattern(name, changes = {}, **rest) = AgentLight::Config.new.effect(name, changes, **rest).args.last

  def test_dim_colors_keep_their_hue
    assert_equal '3,#001a00,0.700,0,#000000,0.300,0', pattern('lead_done')
    assert_equal '1,#1a0b00,5.000,0', pattern('question', seconds: 5)
  end

  def test_leds
    assert_equal '1,#ff0000,0.500,1,#000000,0.500,1', pattern('error', { 'color' => '#ff0000', 'brightness' => 1, 'led' => 'top', 'count' => 1, 'on' => 0.5, 'off' => 0.5 })
    assert_equal '1,#000000,0.000,2,#ff0000,0.500,1,#000000,0.000,1,#ff0000,0.500,2',
                 pattern('permission', { 'brightness' => 1, 'led' => 'alternate' }, seconds: 1)
  end

  def test_only_differences_are_written
    config = AgentLight::Config.new('brightness' => 1, 'signals' => { 'received' => { 'enabled' => false, 'count' => 1 } })
    refute config.enabled?('received')
    assert_equal '1,#ff0000,', AgentLight::Config.new('brightness' => 1, 'signals' => { 'error' => { 'color' => '#ff0000', 'count' => 1 } }).effect('error').args.last[0, 10]
    assert config.enabled?('error')
  end

  def test_unusable_settings_are_refused
    [{ 'signals' => { 'lead_done' => { 'count' => 0 } } }, { 'signals' => { 'lead_done' => { 'on' => 0 } } },
     { 'signals' => { 'lead_done' => { 'color' => 'green' } } }, { 'signals' => { 'question' => { 'led' => 'alternate' } } },
     { 'signals' => { 'permission' => { 'count' => 3 } } }, { 'signals' => { 'nope' => {} } }, { 'brightnes' => 1 },
     { 'brightness' => 2 }, { 'apps' => 'codex' }, []].each do |data|
      assert_raises(AgentLight::Error, data.inspect) { AgentLight::Config.new(data) }
    end
  end
end

# The whole program against a fake rex and a fake blink1-tool.
class AgentLightDaemonTest < Minitest::Test
  include AgentLightFixtures

  SCRIPT = File.expand_path('../skills/agent-light/scripts/agent_light.rb', __dir__)

  def setup
    @dir = Dir.mktmpdir('agent-light-')
    @bin = File.join(@dir, 'bin')
    FileUtils.mkdir_p([@bin, path('muse'), path('state')])
    # Each start follows a new feed, like a Rex server that came back.
    tool('rex', <<~'RUBY')
      n = Dir.glob(File.join(ENV['FAKE'], 'feed.*.started')).size + 1
      feed = File.join(ENV['FAKE'], "feed.#{n}")
      File.write("#{feed}.started", ARGV.inspect)
      File.write(feed, '', mode: 'a')
      STDOUT.sync = true
      File.open(feed) do |f|
        loop { (l = f.gets) ? (exit 4 if l == "exit\n"; print l) : sleep(0.02) }
      end
    RUBY
    tool('blink1-tool', <<~'RUBY')
      File.write(File.join(ENV['FAKE'], 'light'), ARGV.join(' ') + "\n", mode: 'a')
      exit 1 if File.exist?(File.join(ENV['FAKE'], 'unplugged'))
      args = ARGV[ARGV.index('--playpattern') + 1].split(',') rescue exit
      sleep args[0].to_i * args.drop(1).each_slice(3).sum { |s| s[1].to_f }
    RUBY
    File.write(path('config.json'), JSON.generate('signals' => AgentLight::Config::SIGNALS.to_h do |name, s|
      [name, s.key?('count') ? { 'count' => 1, 'on' => 0.1, 'off' => 0.05 } : {}]
    end))
    @env = { 'PATH' => "#{@bin}:#{ENV['PATH']}", 'FAKE' => @dir, 'AGENT_LIGHT_CONFIG' => path('config.json'),
            'AGENT_LIGHT_STATE' => path('state'), 'MUSE_TASK_STATE' => path('muse') }
    start
    wait_for { read('log').include?('connected') }
  end

  def start(*options, err: path('log'))
    feed(1, snapshot('block:a' => [record('done', 1)]))
    @pid = spawn(@env, RbConfig.ruby, SCRIPT, 'run', '--verbose', *options, err: err)
  end

  def stop
    Process.kill(:TERM, @pid)
    Process.wait(@pid)
    @pid = nil
  end

  def teardown
    # TERM, not KILL, so that it also ends the fake rex it started.
    stop if @pid
    FileUtils.rm_rf(@dir)
  end

  def path(name) = File.join(@dir, name)
  def read(name) = File.exist?(path(name)) ? File.read(path(name)) : ''

  def tool(name, body)
    File.write(File.join(@bin, name), "#!#{RbConfig.ruby} --disable-gems\n#{body}")
    File.chmod(0o755, File.join(@bin, name))
  end

  def feed(number, *messages)
    File.write(path("feed.#{number}"), messages.map { |m| (m.is_a?(String) ? m : JSON.generate(m)) + "\n" }.join, mode: 'a')
  end

  def wait_for(limit = 10)
    stop = Time.now + limit
    until yield
      flunk "timed out\n#{read('log')}\n#{read('light')}" if Time.now > stop
      sleep 0.02
    end
  end

  def color(name) = AgentLight::Config.load(path('config.json')).effect(name).args.last[/#\h+/]
  def lit?(name) = read('light').include?(color(name))
  def last_light = read('light').lines.last.to_s

  def test_a_signal_gives_way_to_what_is_pending_and_the_light_goes_dark_on_exit
    refute lit?('agent_done'), 'work finished before the start must stay dark'
    feed(1, status('blocked', 2, block: 'block:b', kind: 'permission'))
    wait_for { last_light.include?(color('permission')) }
    feed(1, status('working', 3), status('done', 4))
    wait_for { lit?('agent_done') && last_light.include?(color('permission')) }
    feed(1, status('working', 5, block: 'block:b'))
    wait_for { last_light.include?('--rgb 000000') }
    feed(1, status('blocked', 6, kind: 'question'))
    wait_for { last_light.include?(color('question')) }
    Process.kill(:TERM, @pid)
    Process.wait(@pid)
    assert $?.success?
    @pid = nil
    assert_includes last_light, '--rgb 000000'
  end

  def test_the_light_goes_dark_when_the_terminal_is_gone
    stop
    FileUtils.rm(Dir.glob(path('feed.*')))
    reader, writer = IO.pipe
    start(err: writer)
    writer.close
    feed(1, status('blocked', 2, kind: 'question'))
    wait_for { last_light.include?(color('question')) }
    reader.close
    stop
    assert_includes last_light, '--rgb 000000'
  end

  def test_a_dry_run_leaves_requests_to_the_real_one
    stop
    FileUtils.rm(Dir.glob(path('feed.*')))
    File.write(path('log'), '')
    File.write(path('state/play.json'), '[]')
    start('--dry-run')
    feed(1, status('working', 2), status('done', 3))
    wait_for { read('log').include?('signal agent_done') }
    sleep 1.2
    assert File.exist?(path('state/play.json'))
    refute lit?('agent_done')
  end

  def test_the_parent_reading_its_inbox_and_a_play_request
    FileUtils.touch(File.join(path('muse'), 'inbox.read'))
    wait_for { lit?('received') }
    File.write(path('state/request.tmp'), JSON.generate([{ 'name' => 'error', 'changes' => {}, 'seconds' => nil }]))
    File.rename(path('state/request.tmp'), path('state/play.json'))
    wait_for { lit?('error') }
    refute File.exist?(path('state/play.json'))
  end

  def test_rex_comes_back
    feed(1, status('blocked', 2, kind: 'permission'))
    wait_for { last_light.include?(color('permission')) }
    feed(1, 'exit')
    wait_for { last_light.include?('--rgb 000000') }
    feed(2, snapshot('block:a' => [record('done', 9)], 'block:b' => [record('blocked', 9, kind: 'question')]))
    wait_for { last_light.include?(color('question')) }
    refute lit?('agent_done')
    assert_includes read('feed.2.started'), '--autostart=false'
  end

  def test_the_light_comes_back
    FileUtils.touch(path('unplugged'))
    feed(1, status('blocked', 2, kind: 'permission'))
    wait_for { read('log').include?('unplugged') }
    feed(1, status('working', 3), status('done', 4))
    # The next signal must come after the program noticed that this one failed.
    wait_for { lit?('agent_done') && last_light.include?('--rgb 000000') }
    FileUtils.rm(path('unplugged'))
    feed(1, status('working', 5), status('error', 6))
    wait_for { read('log').include?('works again') }
    assert_equal 1, read('log').scan('may be unplugged').size
  end

  def test_unusable_reports_and_settings_do_not_stop_it
    feed(1, '{"type":"status","block":"block:a","record":{"id":"","state":"done","msg":"secret text"}}', '{broken secret')
    wait_for { read('log').scan('skipped a report').size == 2 }
    File.write(path('config.json'), '{')
    wait_for { read('log').include?('kept the previous settings') }
    feed(1, status('working', 5), status('done', 6))
    wait_for { read('log').include?('signal agent_done') }
    refute_includes read('log'), 'secret'
  end
end
