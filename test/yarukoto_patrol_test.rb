# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'open3'
require 'rbconfig'
require_relative '../skills/yarukoto/scripts/yarukoto'

class YarukotoPatrolTest < Minitest::Test
  SCRIPT = File.expand_path('../skills/yarukoto/scripts/yarukoto.rb', __dir__)
  RECENT = '2026-12-10T11:50:00+09:00'
  OLD = '2026-12-01T09:00:00+09:00'

  def setup
    @root = Dir.mktmpdir('yarukoto-patrol-')
    @store = File.join(@root, 'store')
    bin = File.join(@root, 'bin')
    FileUtils.mkdir_p([@store, bin])
    script = File.join(bin, 'muse-task')
    File.write(script, "#!#{RbConfig.ruby}\n" + <<~'RUBY')
      root = ENV.fetch('FAKE_ROOT')
      case ARGV
      when ['ls', '--json']
        abort 'Rex unavailable' if ENV['FAIL_LS']
        puts File.read(File.join(root, 'leads.json'))
      when ['inbox-pending']
        puts ENV.fetch('INBOX', 'empty')
      else
        abort "unexpected call: #{ARGV.inspect}" unless ARGV.size == 3 && ARGV.first(2) == ['tell', '--once']
        abort 'cannot deliver' if ENV['FAIL_TELL']
        File.open(File.join(root, 'sent'), 'a') { |f| f.puts ARGV.last }
      end
    RUBY
    File.chmod(0o755, script)
    things = File.join(bin, 'things')
    File.write(things, "#!#{RbConfig.ruby}\n" + <<~'RUBY')
      require 'json'
      STDOUT.sync = true
      STDIN.each_line do |line|
        r = JSON.parse(line)
        next unless r['id']
        result = if r['method'] == 'initialize'
          { serverInfo: { version: '3.26' } }
        else
          File.open(File.join(ENV.fetch('FAKE_ROOT'), 'calls'), 'a') { |f| f.puts r.dig('params','name') }
          attrs = { title: 'Private title 4', completed: !!ENV['PULL'] }
          { structuredContent: { items: [{ type: 'to-do', id: 'existing', attributes: attrs }] } }
        end
        puts JSON.generate(jsonrpc: '2.0', id: r['id'], result: result)
      end
    RUBY
    File.chmod(0o755, things)
    @env = { 'HOME' => @root, 'PATH' => bin, 'FAKE_ROOT' => @root, 'VAULT_HOST' => 'test',
             'YARUKOTO_THINGS_MCP' => things,
             'YARUKOTO_DIR' => @store, 'YARUKOTO_STATE' => File.join(@root, 'state'),
             'YARUKOTO_NOW' => '2026-12-10T12:00:00+09:00', 'YARUKOTO_MUSE_TASK' => script,
             'MUSE_TASK_STATE' => File.join(@root, 'muse'), 'REX_BLOCK' => nil, 'MUSE_TASK_SELF' => nil, 'CLAUDECODE' => nil }
    areas('personal')
    leads
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def areas(*names)
    File.write(File.join(@store, 'yarukoto-config.md'),
               YAML.dump('oyakata_hosts' => names.to_h { |name| [name, 'test'] }) + "---\n")
  end

  def leads(*rows)
    File.write(File.join(@root, 'leads.json'), JSON.generate(rows))
  end

  def item(n, status, notes: [], details: '', **fields)
    id = format('yk-20261210-1000%02d-test', n)
    data = { 'id' => id, 'title' => "Private title #{n}", 'kind' => 'task', 'area' => 'personal',
             'status' => status, 'updated' => RECENT, 'from' => 'asonas' }.merge(fields.transform_keys(&:to_s))
    entries = notes.map { |who, text| "- 2026-12-10 11:50 #{who}: #{text}\n" }.join
    File.write(File.join(@store, "#{id}.md"), Yarukoto.render(data, "#{details}\n## やりとり\n#{entries}"))
  end

  def patrol(*args, env: {}, success: true)
    out, err, status = Open3.capture3(@env.merge(env), RbConfig.ruby, SCRIPT, 'patrol', *args)
    assert_equal success, status.success?, "#{out}\n#{err}" unless success.nil?
    out
  end

  def sent
    path = File.join(@root, 'sent')
    File.exist?(path) ? File.readlines(path, chomp: true) : []
  end

  def test_dry_run_does_not_notify_or_consume_a_change
    item(1, 'todo')
    item(2, 'proposed', from: 'agent')
    patrol('--dry-run')
    assert_empty sent
    refute File.exist?(File.join(@env['YARUKOTO_STATE'], 'patrol.json'))
    patrol
    assert_equal 1, sent.size
    assert_match(/\A\[yarukoto\] patrol\b/, sent.first)
    refute_includes sent.first, 'Private title'
  end

  def test_a_helper_hears_of_its_tasks_and_of_what_was_written_elsewhere
    File.write(File.join(@store, 'yarukoto-config.md'),
               YAML.dump('oyakata_hosts' => { 'personal' => 'main' }, 'helper_hosts' => { 'personal' => ['test'] }) + "---\n")
    item(1, 'todo')
    item(2, 'todo', owner: 'asonas', machine: 'test')
    patrol
    assert_empty sent, 'a helper heard of tasks that are not its own'
    item(3, 'todo', machine: 'test')
    2.times { patrol }
    assert_equal 1, sent.size
    leads({ name: 'exec-a', state: 'working', updated_at: RECENT })
    written = [%w[oyakata 任せた], %w[agent 進めている]]
    item(3, 'doing', machine: 'test', lead: 'exec-a', notes: written)
    patrol
    assert_equal 1, sent.size
    item(3, 'doing', machine: 'test', lead: 'exec-a', notes: [%w[watch PRが承認された]] + written)
    2.times { patrol }
    assert_equal 2, sent.size, 'the note that another machine made was not heard'
    refute File.exist?(File.join(@root, 'calls')), 'a helper read Things'
  end

  def test_no_work_no_area_and_unsorted_scope
    patrol
    areas
    item(1, 'todo', area: 'unsorted')
    patrol
    areas('work')
    patrol
    assert_empty sent
    areas('personal')
    patrol
    assert_equal 1, sent.size
  end

  def test_only_new_or_reappearing_work_wakes_the_parent
    item(1, 'todo')
    patrol
    patrol
    assert_equal 1, sent.size
    item(2, 'proposed', from: 'agent')
    patrol
    assert_equal 2, sent.size
    item(1, 'done')
    patrol
    assert_equal 2, sent.size
    item(1, 'todo')
    patrol
    assert_equal 3, sent.size
  end

  def test_only_a_reply_wakes_the_parent_for_existing_questions
    question = [['oyakata', 'A or B?']]
    item(1, 'waiting', notes: question, updated: OLD)
    item(2, 'proposed', from: 'agent', notes: question)
    item(3, 'doing', lead: 'mine')
    item(4, 'todo', owner: 'asonas', things_id: 'existing')
    item(5, 'snoozed')
    leads({ name: 'mine', state: 'idle', taken: true, updated_at: OLD })
    patrol
    assert_empty sent
    item(1, 'waiting', notes: question + [['asonas', 'Private reply']])
    patrol
    patrol
    assert_equal 1, sent.size
    refute_includes sent.first, 'Private reply'
  end

  def test_a_role_that_was_lost_while_asonas_talked_with_it_wakes_the_parent
    item(1, 'waiting', lead: 'land', notes: [['oyakata', 'A or B?']])
    land = { name: 'land', role: 'lander', state: 'idle', taken: true, closed: false, updated_at: RECENT }
    leads(land)
    patrol
    assert_empty sent
    leads(land.merge(state: 'gone'))
    patrol
    assert_equal 1, sent.size
  end

  # Two sessions that act on one answer get in each other's way.
  def test_an_answer_that_asonas_gave_a_lead_directly_does_not_wake_the_parent
    item(1, 'waiting', lead: 'land', notes: [['oyakata', 'A or B?'], ['asonas', 'A']])
    land = { name: 'land', role: 'lander', state: 'idle', taken: true, closed: false, updated_at: RECENT }
    leads(land)
    patrol
    assert_empty sent
    leads(land.merge(taken: false))
    patrol
    assert_equal 1, sent.size
  end

  def test_a_role_held_up_by_a_dialog_wakes_the_parent_each_time_it_happens
    item(1, 'doing', lead: 'land')
    # asonas talks with the lander, not with the executor.
    land = { name: 'land', role: 'lander', item: 'yk-20261210-100001-test', state: 'idle', taken: true, closed: false, updated_at: RECENT }
    exec = land.merge(name: 'exec', role: 'executor', state: 'working', taken: false)
    leads(land, exec)
    patrol
    assert_empty sent
    leads(land, exec.merge(state: 'blocked'))
    2.times { patrol }
    patrol(env: { 'FAIL_LS' => '1' }, success: nil)
    patrol
    assert_equal 1, sent.size
    leads(land, exec)
    patrol
    leads(land, exec.merge(state: 'blocked'))
    patrol
    assert_equal 2, sent.size
  end

  def test_stopped_and_stale_leads_are_detected_once_despite_a_listing_outage
    item(1, 'doing', lead: 'one')
    item(2, 'doing', lead: 'two')
    active = { name: 'one', state: 'working', updated_at: RECENT }
    other = active.merge(name: 'two')
    leads(active, other)
    patrol
    assert_empty sent
    stopped = active.merge(state: 'done', result: 'done')
    leads(stopped, other)
    patrol
    assert_equal 1, sent.size
    patrol(env: { 'FAIL_LS' => '1' }, success: nil)
    patrol
    assert_equal 1, sent.size
    leads(stopped, other.merge(updated_at: OLD))
    patrol
    patrol
    assert_equal 2, sent.size
  end

  def test_a_lead_waiting_for_ci_wakes_the_parent_each_time_its_wait_breaks
    item(1, 'doing', lead: 'one')
    waiting = { name: 'one', state: 'idle', waiting: 'ci', updated_at: RECENT }
    leads(waiting)
    patrol
    assert_empty sent
    2.times { patrol(env: { 'YARUKOTO_NOW' => '2026-12-10T13:00:00+09:00' }) }
    assert_equal 1, sent.size
    # No patrol ran while the second wait was fresh, for example during sleep.
    leads(waiting.merge(updated_at: '2026-12-10T13:10:00+09:00'))
    2.times { patrol(env: { 'YARUKOTO_NOW' => '2026-12-10T15:00:00+09:00' }) }
    assert_equal 2, sent.size
  end

  def test_delivery_failure_is_retried
    item(1, 'todo')
    patrol(env: { 'FAIL_TELL' => '1' }, success: false)
    assert_empty sent
    patrol
    patrol
    assert_equal 1, sent.size
  end

  def test_things_is_only_previewed_and_changed_items_wake_the_parent
    item(4, 'todo', owner: 'asonas', things_id: 'existing')
    path = Dir.glob(File.join(@store, 'yk-*.md')).first
    bytes = File.read(path)
    patrol
    assert_empty sent
    2.times { patrol(env: { 'PULL' => 'yes' }) }
    assert_equal 1, sent.size
    assert_equal ['FindItems'] * 3, File.readlines(File.join(@root, 'calls'), chomp: true)
    assert_equal bytes, File.read(path)
  end

  def test_a_daily_habit_waits_until_its_hour_and_skips_an_already_reported_day
    item(1, 'todo', kind: 'habit', cycle: 'daily', details: '20時30分から')
    item(2, 'todo', kind: 'habit', cycle: 'daily', notes: [['oyakata', 'reported']])
    patrol
    patrol(env: { 'YARUKOTO_NOW' => '2026-12-10T20:29:00+09:00' })
    assert_empty sent
    2.times { patrol(env: { 'YARUKOTO_NOW' => '2026-12-10T20:30:00+09:00' }) }
    assert_equal 1, sent.size
  end

  def test_warning_only_for_same_unread_batch_after_half_an_hour
    patrol(env: { 'INBOX' => 'pending 42' })
    later = { 'YARUKOTO_NOW' => '2026-12-10T12:30:00+09:00' }
    assert JSON.parse(patrol('--dry-run', env: later.merge('INBOX' => 'pending 42')))['would_alert']
    refute JSON.parse(patrol('--dry-run', env: later.merge('INBOX' => 'pending 43')))['would_alert']
    refute JSON.parse(patrol('--dry-run', env: later))['would_alert']
    assert_empty sent
  end

  def test_plist_schedules_only_local_patrol_every_half_hour
    xml = patrol('--plist')
    assert_includes xml, '<string>as.asonas.oyakata-patrol</string>'
    assert_match(%r{<string>[^<]*/yarukoto</string>\s*<string>patrol</string>}, xml)
    assert_includes xml, '<key>StartCalendarInterval</key>'
    assert_equal %w[0 30], xml.scan(%r{<key>Minute</key>\s*<integer>(\d+)</integer>}).flatten.sort
    refute_match(%r{<key>(?:Hour|Weekday)</key>}, xml)
    assert_empty sent
  end
end
