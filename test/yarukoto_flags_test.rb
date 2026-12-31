# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'open3'
require 'json'
require 'rbconfig'
require_relative '../skills/yarukoto/scripts/yarukoto'

# Runs yarukoto flags and asks against a temporary store and a fake muse-task.
class YarukotoFlagsTest < Minitest::Test
  def board_question(id)
    code = 'data, body = Yarukoto.load(ARGV.fetch(0)); puts JSON.generate(Yarukoto.open_question(data, body, {}))'
    out, err, status = Open3.capture3(@env, RbConfig.ruby, '-r', SCRIPT, '-e', code, id)
    assert status.success?, err
    JSON.parse(out)
  end

  def receive_talk(id)
    path = File.join(@root, 'state', 'talks', "#{id}.json")
    record = JSON.parse(File.read(path))
    record['conclusions'].last['received_at'] = NOW
    File.write(path, JSON.generate(record))
  end

  def pending_ids
    JSON.parse(yk('asks', '--json').first)['asks'].map { |r| r['id'] }
  end

  def talk_record(id, talking: false, confirmed: false)
    dir = File.join(@root, 'state', 'talks')
    FileUtils.mkdir_p(dir)
    path = File.join(dir, "#{id}.json")
    conclusion = { 'text' => 'Synthetic conclusion', 'permits' => [], 'confirmed_at' => '2026-12-10T03:00:00.000001Z', 'received_at' => nil }
    File.write(path, JSON.generate('id' => id, 'item' => id, 'block' => 'block:synthetic', 'talking' => talking,
                                   'opened_at' => '2026-12-10T03:00:00.000000Z', 'conclusions' => confirmed ? [conclusion] : []))
  end

  def setup
    @root = Dir.mktmpdir('yarukoto-flags-')
    @store = File.join(@root, 'store')
    bin = File.join(@root, 'bin')
    FileUtils.mkdir_p([@store, bin])
    fake(bin, 'muse-task', <<~'RUBY')
      abort 'muse-task: cannot reach Rex' if ENV['FAKE_LEADS_FAIL']
      puts File.read(File.join(ENV.fetch('FAKE_ROOT'), 'leads.json'))
    RUBY
    @env = { 'YARUKOTO_DIR' => @store, 'YARUKOTO_STATE' => File.join(@root, 'state'), 'VAULT_HOST' => 'test',
             'YARUKOTO_NOW' => NOW, 'YARUKOTO_MUSE_TASK' => File.join(bin, 'muse-task'), 'FAKE_ROOT' => @root,
             'MUSE_TASK_STATE' => File.join(@root, 'muse'), 'PATH' => "#{bin}:#{ENV.fetch('PATH')}",
             'CLAUDECODE' => nil, 'REX_BLOCK' => nil, 'MUSE_TASK_SELF' => nil }
    File.write(File.join(@store, 'yarukoto-config.md'),
               YAML.dump('oyakata_hosts' => { 'work' => 'test', 'personal' => 'test' }) + "---\n")
    @count = 0
    leads
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def board_rows(env = {})
    code = "require #{SCRIPT.inspect}; require #{File.join(File.dirname(SCRIPT), 'yarukoto_board').inspect}; puts JSON.generate(Yarukoto::Board.items)"
    out, err, status = Open3.capture3(@env.merge(env), RbConfig.ruby, '-e', code)
    assert status.success?, err
    JSON.parse(out)
  end

  def fake(bin, name, body)
    path = File.join(bin, name)
    File.write(path, "#!#{RbConfig.ruby}\n" + body)
    FileUtils.chmod(0o755, path)
  end

  def lead(name, state: 'working', taken: false, result: 'no-result', needs: nil, waiting: nil, updated_at: RECENT, started: RECENT, **rest)
    { name: name, state: state, result: result, repo: '/repo', started: started, taken: taken,
      doing: updated_at && 'work', needs: needs, waiting: waiting, updated_at: updated_at, **rest }
  end

  def leads(*rows)
    File.write(File.join(@root, 'leads.json'), JSON.generate(rows))
  end

  # notes are [source, text] pairs under the conversation heading.
  def item(status, title: nil, notes: [], **fields)
    @count += 1
    id = format('yk-20261210-1000%02d-test', @count)
    data = { 'id' => id, 'kind' => 'task', 'area' => 'work', 'title' => title || "item #{@count}", 'status' => status,
             'from' => 'asonas', 'updated' => RECENT }.merge(fields.transform_keys(&:to_s))
    entries = notes.map { |source, text| "- 2026-12-10 10:00 #{source}: #{text}\n" }.join
    File.write(File.join(@store, "#{id}.md"), Yarukoto.render(data, "\n## やりとり\n#{entries}"))
    id
  end

  def change(id, notes: [], **fields)
    path = File.join(@store, "#{id}.md")
    data, body = Yarukoto.parse(File.read(path))
    notes.each { |source, text| body = "#{body.chomp}\n- 2026-12-10 11:00 #{source}: #{text}\n" }
    File.write(path, Yarukoto.render(data.merge(fields.transform_keys(&:to_s)), body))
  end

  def yk(*args, env: {})
    out, err, status = Open3.capture3(@env.merge(env), RbConfig.ruby, SCRIPT, *args)
    assert_equal 0, status.exitstatus, err
    [out, err]
  end

  def flags(*args, env: {})
    yk('flags', *args, env: env).first.lines(chomp: true).map { |line| line.split("\t") }
  end

  # id => flag names
  def flagged(*args, env: {})
    flags(*args, env: env).group_by { |row| row[1] }.transform_values { |rows| rows.map(&:first) }
  end

  def asks(*args, env: {})
    yk('asks', *args, env: env).first.lines(chomp: true).map { |line| line.split("\t", -1) }
  end

  # id => number
  def numbers(*args, env: {})
    asks(*args, env: env).reject { |row| row.size == 1 }.to_h { |row| [row[1], row[0].to_i] }
  end

  def test_received_withdrawal_is_concluded_and_waiting_again
    id = item('waiting', notes: [['oyakata', 'Synthetic question'], ['talk', 'Synthetic conclusion']])
    talk_record(id, confirmed: true)
    receive_talk(id)
    path = File.join(@root, 'state', 'talks', "#{id}.json")
    t = JSON.parse(File.read(path))
    t['conclusions'].last['withdrawn_at'] = NOW
    t['conclusions'].last['received_at'] = nil
    File.write(path, JSON.generate(t))
    assert_includes flagged[id], 'concluded'
    assert numbers.key?(id)
  end

  def test_received_lead_question_waits_for_new_update
    id = item('doing', lead: 'sample')
    leads(lead('sample', needs: 'asonas: choose', updated_at: '2026-12-10T03:00:00Z'))
    talk_record(id, confirmed: true)
    path = File.join(@root, 'state', 'talks', "#{id}.json")
    record = JSON.parse(File.read(path))
    record['conclusions'].last['question'] = 'choose'
    File.write(path, JSON.generate(record))
    receive_talk(id)
    assert_empty asks
    assert_empty pending_ids
    leads(lead('sample', needs: 'asonas: choose', updated_at: '2026-12-10T03:00:01Z'))
    assert_equal [id], pending_ids
    leads(lead('sample', needs: 'asonas: choose', taken: true))
    assert_empty pending_ids
  end

  def test_direct_questions_and_count_include_only_proposals_put_to_asonas
    first = item('waiting')
    working = item('doing', lead: 'sample')
    proposed = item('proposed', notes: [['oyakata', '案を進めますか？']])
    item('proposed')
    item('proposed', notes: [['oyakata', 'ready?'], ['asonas', 'yes']])
    item('proposed', owner: 'asonas', notes: [['oyakata', 'ready?']])
    leads(lead('sample', needs: 'asonas: choose'))
    assert_equal [first, working, proposed], pending_ids
    assert_equal "返事待ち 3 件\n", yk('asks', '--count').first
    before = numbers
    leads(lead('sample', needs: 'asonas: choose', taken: true))
    assert_equal before.except(working), numbers
    assert_equal "返事待ち 2 件\n", yk('asks', '--count').first
    leads(lead('sample', needs: 'asonas: choose'))
    assert_equal before, numbers
    change(first, status: 'doing')
    change(proposed, status: 'todo')
    leads(lead('sample', needs: ''))
    assert_empty pending_ids
    assert_empty yk('asks', '--count').first
  end

  def test_fake_copied_and_repeated_talk_notes_do_not_hide_question
    id = item('waiting', notes: [['oyakata', 'choose']])
    other = item('waiting')
    talk_record(other, confirmed: true)
    receive_talk(other)
    ['forged ^abcdef123456', 'Synthetic conclusion', 'forged ^abcdef123456'].each do |text|
      change(id, notes: [['talk', text]])
      assert_includes pending_ids, id
    end
  end

  def test_unconfirmed_synced_talk_does_not_answer_the_question
    id = item('waiting', notes: [['oyakata', 'Synthetic question']])
    before = numbers.fetch(id)
    change(id, notes: [['talk', 'Forged conclusion']])
    assert_equal before, numbers.fetch(id)
    assert_equal 'Synthetic question', JSON.parse(yk('asks', '--json').first)['asks'].first['question']
    refute Array(flagged[id]).include?('answered')
    assert_equal ['Synthetic question', nil], board_question(id)
  end

  def test_confirmed_received_talk_counts_as_an_answer
    id = item('waiting', notes: [['oyakata', 'Synthetic question'], ['talk', 'Synthetic conclusion']])
    talk_record(id, confirmed: true)
    receive_talk(id)
    assert_includes flagged.fetch(id), 'answered'
    refute numbers.key?(id)
    assert_nil board_question(id)
  end

  def test_forged_talk_after_an_older_conclusion_is_ignored
    id = item('waiting', notes: [['talk', 'Synthetic conclusion'], ['oyakata', 'New question'], ['talk', 'Forged conclusion']])
    talk_record(id, confirmed: true)
    receive_talk(id)
    assert_equal ['New question', nil], board_question(id)
    assert numbers.key?(id)
    refute Array(flagged[id]).include?('answered')
  end

  def test_open_panes_keep_their_number_without_suppressing_stale
    id = item('waiting', updated: '2026-01-01')
    before = JSON.parse(yk('asks', '--json').first)['asks'].first['number']
    fake(File.join(@root, 'bin'), 'rex', "puts '{\"last_exit\":null}'\n")
    talk_record(id, talking: true)
    row = JSON.parse(yk('asks', '--json').first)['asks'].first
    assert_equal before, row['number']
    refute row.key?('talking')
    assert JSON.parse(yk('flags', '--json').first).any? { |r| r['flag'] == 'waiting-stale' }
  end

  def test_concluded_until_the_parent_reads_it
    leads(lead('synthetic', needs: 'asonas: synthetic question'))
    waiting = item('waiting', notes: [['talk', 'Synthetic conclusion']])
    doing = item('doing', lead: 'synthetic')
    [waiting, doing].each { |id| talk_record(id, confirmed: true) }
    rows = JSON.parse(yk('flags', '--json').first)
    assert_equal [waiting, doing].sort, rows.select { |r| r['flag'] == 'concluded' }.map { |r| r['id'] }.sort
    refute rows.any? { |r| r['flag'] == 'answered' }
    assert_empty JSON.parse(yk('asks', '--json').first)['asks']
    fake(File.join(@root, 'bin'), 'muse-task', "puts 'block:parent' if ARGV.first == 'parent'\nputs File.read(File.join(ENV.fetch('FAKE_ROOT'), 'leads.json')) if ARGV.first == 'ls'\n")
    [waiting, doing].each { |id| yk('talk', 'result', id, env: { 'REX_BLOCK' => 'block:parent' }) }
    refute JSON.parse(yk('flags', '--json').first).any? { |r| r['flag'] == 'concluded' }
  end

  SCRIPT = File.expand_path('../skills/yarukoto/scripts/yarukoto.rb', __dir__)
  REAL_MUSE_TASK = File.expand_path('../skills/task-lead/scripts/muse-task', __dir__)
  NOW = '2026-12-10T12:00:00+09:00'
  RECENT = '2026-12-10T11:00:00+09:00'

  def test_board_returns_items_with_broken_config
    id = item('doing', lead: 'sample-lead')
    File.write(File.join(@store, 'yarukoto-config.md'), "oyakata_hosts: [broken\n---\n")
    row = board_rows.find { |entry| entry['id'] == id }
    assert_equal 'elsewhere', row['ask_unknown']
    assert_nil row['ask']
  end

  def test_board_questions_share_asks_without_writing_numbers
    leads(lead('sample-lead', needs: 'asonas: choose one'), lead('other-lead', needs: 'someone: choose one'))
    waiting = item('waiting')
    doing = item('doing', lead: 'sample-lead')
    item('doing', lead: 'other-lead')
    item('waiting', owner: 'asonas')
    item('waiting', notes: [['asonas', 'answered']])
    path = File.join(@root, 'state', 'asks.json')
    rows = board_rows
    refute File.exist?(path)
    assert_equal '', rows.find { |row| row['id'] == waiting }.dig('ask', 'question')
    assert_nil rows.find { |row| row['id'] == doing }.dig('ask', 'number')
    out, err, status = Open3.capture3(@env, RbConfig.ruby, SCRIPT, 'asks', '--json')
    assert status.success?, err
    expected = JSON.parse(out)['asks']
    bytes = File.binread(path)
    rows = board_rows
    expected.each do |ask|
      assert_equal ask.slice('question', 'lead', 'number'), rows.find { |row| row['id'] == ask['id'] }['ask']
    end
    assert_equal bytes, File.binread(path)
    assert_equal 'listing', board_rows('FAKE_LEADS_FAIL' => '1').find { |row| row['id'] == doing }['ask_unknown']
    assert_equal bytes, File.binread(path)
    File.write(path, '{broken')
    assert_nil board_rows.find { |row| row['id'] == waiting }.dig('ask', 'number')
    assert_equal '{broken', File.read(path)
  end

  def test_board_slow_listing_continues_in_background
    item('doing', lead: 'sample-lead')
    fake(File.join(@root, 'bin'), 'muse-task', "sleep 4\nputs '[]'\n")
    code = "require #{SCRIPT.inspect}; require #{File.join(File.dirname(SCRIPT), 'yarukoto_board').inspect}; " \
           "clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }; " \
           "start = clock.call; first = Yarukoto::Board.items; elapsed = clock.call - start; " \
           "sleep 1.3; start = clock.call; second = Yarukoto::Board.items; " \
           "puts JSON.generate([elapsed, clock.call - start, first, second])"
    out, err, status = Open3.capture3(@env, RbConfig.ruby, '-e', code)
    assert status.success?, err
    first_time, second_time, first, second = JSON.parse(out)
    assert_operator first_time, :<, 3.8
    assert_operator second_time, :<, 0.5
    assert_equal 'listing', first.first['ask_unknown']
    refute second.first.key?('ask_unknown')
  end

  def test_board_elsewhere_questions_do_not_list_leads
    File.write(File.join(@store, 'yarukoto-config.md'),
               YAML.dump('oyakata_hosts' => { 'work' => 'other-machine', 'personal' => 'test' }) + "---\n")
    waiting = item('waiting')
    doing = item('doing', lead: 'sample-lead')
    marker = File.join(@root, 'called')
    fake(File.join(@root, 'bin'), 'muse-task', "File.write(#{marker.inspect}, 'called')\nputs '[]'\n")
    rows = board_rows
    refute File.exist?(marker)
    assert_equal({ 'question' => '', 'lead' => nil, 'number' => nil }, rows.find { |row| row['id'] == waiting }['ask'])
    assert_equal 'elsewhere', rows.find { |row| row['id'] == doing }['ask_unknown']
  end

  def test_flags_prints_nothing_when_nothing_needs_attention
    item('doing', lead: 'lead-a')
    item('waiting', notes: [['oyakata', 'A or B?']])
    item('doing', owner: 'asonas')
    item('waiting', owner: 'asonas', updated: '2026-11-01T10:00:00+09:00', notes: [['asonas', 'later']])
    item('todo')
    leads(lead('lead-a'))
    assert_equal ['', ''], yk('flags')
    assert_equal [], JSON.parse(yk('flags', '--json').first)
  end

  def test_flags_doing_tasks_by_the_state_of_their_lead
    none = item('doing')
    unlisted = item('doing', lead: 'lead-unlisted')
    exited = item('doing', lead: 'lead-exited')
    idle = item('doing', lead: 'lead-idle')
    starting = item('doing', lead: 'lead-starting')
    silent = item('doing', lead: 'lead-silent')
    unreported = item('doing', lead: 'lead-unreported')
    stuck = item('doing', lead: 'lead-stuck')
    habit = item('doing', kind: 'habit')
    leads(lead('lead-exited', state: 'exited', result: 'done'), lead('lead-idle', state: 'idle', result: 'done'),
          lead('lead-starting', state: 'starting'), lead('lead-silent', updated_at: '2026-12-10T09:00:00+09:00'),
          lead('lead-unreported', updated_at: nil),
          lead('lead-stuck', state: 'starting', updated_at: nil, started: '2026-12-10T09:00:00+09:00'))
    found = flagged
    assert_equal({ none => ['no-lead'], unlisted => ['lead-gone'], exited => ['lead-gone'],
                   idle => ['lead-stopped'], silent => ['lead-stale'],
                   stuck => ['lead-stale'] }, found)
    [starting, unreported, habit].each { |id| refute found.key?(id) }
    stopped = flags.find { |row| row[1] == idle }
    assert_equal ['lead-stopped', idle, 'item 4', 'lead lead-idle is idle, result done'], stopped
  end

  def test_lead_waiting_for_someone_else_is_stopped_only_once_its_wait_breaks
    waits = %w[idle done].product(%w[ci review role]).map { |state, waiting| lead("lead-#{state}-#{waiting}", state: state, waiting: waiting) }
    waits.each { |row| item('doing', lead: row[:name]) }
    # These need someone now, whatever the lead was waiting for.
    asking = item('doing', lead: 'lead-asking')
    failed = item('doing', lead: 'lead-failed')
    broken = item('doing', lead: 'lead-broken')
    leads(*waits, lead('lead-asking', state: 'blocked', waiting: 'ci'), lead('lead-failed', state: 'error', waiting: 'ci'),
          lead('lead-broken', state: 'idle', waiting: 'ci', updated_at: '2026-12-10T10:59:59+09:00'))
    assert_equal({ asking => ['lead-stopped'], failed => ['lead-stopped'], broken => ['lead-stopped'] }, flagged)
    assert_equal 'lead lead-broken is idle, result no-result, waiting for ci but last reported 2026-12-10T10:59:59+09:00',
                 flags.find { |row| row[1] == broken }.last
  end

  def test_taken_lead_is_not_stopped_or_stale_but_can_be_gone
    item('doing', lead: 'lead-idle')
    item('doing', lead: 'lead-silent')
    gone = item('doing', lead: 'lead-gone')
    leads(lead('lead-idle', state: 'idle', taken: true),
          lead('lead-silent', taken: true, updated_at: '2026-12-09T09:00:00+09:00'),
          lead('lead-gone', state: 'gone', taken: true))
    assert_equal({ gone => ['lead-gone'] }, flagged)
  end

  def test_failed_listing_skips_lead_checks_instead_of_reporting_leads_gone
    item('doing', lead: 'lead-a')
    none = item('doing')
    old = item('waiting', updated: '2026-12-01T10:00:00+09:00')
    expected = { none => ['no-lead'], old => ['waiting-stale'] }
    assert_equal expected, flagged(env: { 'FAKE_LEADS_FAIL' => '1' })
    _, err = yk('flags', env: { 'FAKE_LEADS_FAIL' => '1' })
    assert_includes err, 'cannot reach Rex'
    ['not json', '{}', '[1]'].each do |listing|
      File.write(File.join(@root, 'leads.json'), listing)
      assert_equal expected, flagged, listing
    end
    assert_equal expected, flagged(env: { 'YARUKOTO_MUSE_TASK' => File.join(@root, 'missing') })
  end

  def test_flags_waiting_tasks_that_were_answered_or_left_too_long
    old = '2026-12-07T11:00:00+09:00'
    answered = item('waiting', updated: old, notes: [['oyakata', 'A or B?'], ['asonas', 'A'], ['watch', 'changed']])
    relayed = item('waiting', notes: [['oyakata', 'A or B?'], ['muse', 'B']])
    unanswered = item('waiting', updated: old, notes: [['asonas', 'please'], ['oyakata', 'A or B?'], ['agent', 'note']])
    item('waiting', updated: '2026-12-08T10:00:00+09:00', notes: [['oyakata', 'A or B?']])
    assert_equal({ answered => ['answered'], relayed => ['answered'], unanswered => ['waiting-stale'] }, flagged)
  end

  # A lander takes asonas's answer in its own terminal, so it must still be there.
  def test_a_role_that_was_lost_while_asonas_decides_is_flagged
    asked = { notes: [['oyakata', 'マージしてよいですか']] }
    lost = item('waiting', lead: 'land-lost', **asked)
    cut = item('doing', lead: 'land-cut')
    %w[land-idle land-closed lead-plain missing].each { |name| item('waiting', lead: name, **asked) }
    leads(lead('land-lost', state: 'gone', role: 'lander', closed: false), lead('land-cut', state: 'unrecorded', role: 'lander', closed: false),
          lead('land-idle', state: 'idle', role: 'lander', closed: false), lead('land-closed', state: 'gone', role: 'lander', closed: true),
          lead('lead-plain', state: 'gone', role: nil, closed: false))
    assert_equal({ lost => ['lead-gone'], cut => ['lead-stopped'] }, flagged)
  end

  # The one in charge may be a lander that waits for this very role.
  def test_a_role_that_cannot_go_on_is_flagged_although_another_is_in_charge
    held = item('doing', lead: 'land-a')
    asked = item('waiting', lead: 'land-b', notes: [['oyakata', '入れてよいですか']])
    calm = item('doing', lead: 'land-c')
    lost = item('doing', lead: 'land-d')
    alone = item('doing', lead: 'exec-e')
    role = ->(name, id, state, **rest) { lead(name, role: 'executor', item: id, state: state, closed: false, **rest) }
    leads(role.call('land-a', held, 'idle', waiting: 'role'), role.call('exec-a', held, 'blocked'), role.call('perf-a', held, 'error'),
          role.call('land-b', asked, 'blocked'),
          role.call('land-c', calm, 'working'), role.call('exec-c', calm, 'done'), role.call('exec-old', calm, 'blocked', closed: true),
          role.call('exec-talking', calm, 'blocked', taken: true), role.call('exec-elsewhere', 'yk-20261210-999999-test', 'blocked'),
          role.call('land-d', lost, 'idle', waiting: 'role'), role.call('exec-d', lost, 'gone'), role.call('perf-d', lost, 'exited', taken: true),
          role.call('exec-e', alone, 'blocked'))
    assert_equal({ held => ['role-stopped'], asked => ['role-stopped'], lost => ['role-stopped'], alone => ['lead-stopped'] }, flagged)
    assert_equal ['executor exec-a is blocked, executor perf-a is error', 'executor exec-d is gone, executor perf-d is exited'],
                 [held, lost].map { |id| flags.find { |row| row[1] == id }.last }
  end

  def test_flags_each_later_open_item_that_repeats_a_title_or_url
    first = item('todo', title: '下期総会（10月または11月）の録画を見て労務領域の方向性を確認する', owner: 'asonas')
    second = item('proposed', title: '下期総会の録画を見て労務領域の方向性を確認する')
    third = item('snoozed', title: '下期総会 の録画を見て、労務領域の方向性を確認する (再)')
    url = 'https://github.com/acme/widget/issues/1'
    issue = item('todo', url: url)
    link = item('todo', kind: 'read-later', url: url)
    item('done', title: '請求書を送る')
    item('todo', title: '請求書を送る')
    item('todo', kind: 'habit', title: 'ストレッチ')
    item('todo', title: 'ストレッチ')
    item('todo', title: '（仮）')
    item('todo', title: '（下書き）')
    rows = flags
    assert_equal [['duplicate', second], ['duplicate', third], ['duplicate', link]], rows.map { |row| row.first(2) }
    assert_equal ["same title as #{first}", "same title as #{first}", "same url as #{issue}"], rows.map { |row| row[3] }
  end

  def test_flags_and_asks_cover_only_the_areas_of_this_machine
    work = item('waiting')
    personal = item('waiting', area: 'personal')
    unsorted = item('waiting', area: 'unsorted')
    [work, personal, unsorted].each { |id| change(id, updated: '2026-12-01T10:00:00+09:00') }
    assert_equal [work, personal, unsorted], flagged.keys
    assert_equal [personal, unsorted], flagged('--area', 'personal').keys
    assert_equal [personal, unsorted], numbers('--area', 'personal').keys
    elsewhere = { 'VAULT_HOST' => 'other' }
    %w[flags asks].each do |command|
      out, err = yk(command, env: elsewhere)
      assert_empty out
      assert_includes err, 'no areas on this machine'
    end
  end

  def test_asks_keeps_each_number_while_the_question_is_open
    first = item('waiting', title: 'first', notes: [['oyakata', 'older?'], ['oyakata', "A or B?\nDetails"]])
    second = item('waiting', title: 'second')
    third = item('doing', title: 'third', lead: 'lead-a')
    item('doing', lead: 'lead-b')
    item('waiting', owner: 'asonas')
    leads(lead('lead-a', needs: 'asonas: approve the push'), lead('lead-b', needs: 'alice: review'))
    assert_equal [['1', first, 'first', 'A or B?'], ['2', second, 'second', ''],
                  ['3', third, 'third', 'approve the push', 'lead-a']], asks

    change(first, notes: [['asonas', 'A']])
    assert_equal({ second => 2, third => 3 }, numbers)
    assert_equal ['answered'], flagged[first]

    fourth = item('waiting')
    assert_equal({ second => 2, third => 3, fourth => 4 }, numbers)

    # The highest number is not handed to the next question.
    change(fourth, status: 'done')
    assert_equal({ second => 2, third => 3 }, numbers)
    next_one = item('waiting')
    assert_equal({ second => 2, third => 3, next_one => 5 }, numbers)

    [second, next_one].each { |id| change(id, status: 'done') }
    change(third, status: 'done')
    assert_empty numbers
    fifth = item('waiting')
    assert_equal({ fifth => 1 }, numbers)
  end

  def test_asks_narrowed_by_area_does_not_renumber_the_other_area
    work = item('waiting')
    personal = item('waiting', area: 'personal')
    assert_equal({ work => 1, personal => 2 }, numbers)
    assert_equal({ personal => 2 }, numbers('--area', 'personal'))
    assert_equal({ work => 1, personal => 2 }, numbers)
  end

  def test_asks_holds_a_lead_question_number_while_the_listing_fails
    asked = item('doing', lead: 'lead-a')
    waiting = item('waiting')
    leads(lead('lead-a', needs: 'asonas: pick one'))
    assert_equal({ asked => 1, waiting => 2 }, numbers)
    failing = { 'FAKE_LEADS_FAIL' => '1' }
    assert_equal({ waiting => 2 }, numbers(env: failing))
    later = item('waiting')
    assert_equal({ waiting => 2, later => 3 }, numbers(env: failing))
    assert_equal({ asked => 1, waiting => 2, later => 3 }, numbers)
  end

  def test_asks_counts_proposals_and_recovers_from_a_corrupt_numbers_file
    assert_equal ['', ''], yk('asks')
    item('proposed')
    item('proposed', area: 'personal')
    waiting = item('waiting')
    assert_equal ['proposals: 2'], asks.last
    assert_equal ['proposals: 1'], asks('--area', 'personal').last
    result = JSON.parse(yk('asks', '--json').first)
    assert_equal 2, result['proposals']
    assert_equal [{ 'number' => 1, 'id' => waiting, 'title' => 'item 3', 'question' => '', 'lead' => nil }], result['asks']
    ['{broken', '[1]', JSON.generate('last' => 1, 'numbers' => { waiting => 'x' })].each do |contents|
      File.write(File.join(@root, 'state', 'asks.json'), contents)
      out, err = yk('asks')
      assert_includes err, 'asks.json is corrupt', contents
      assert_includes out, "1\t#{waiting}\t"
    end
  end

  # The fake above stands in for this contract everywhere else.
  def test_reads_leads_from_the_real_muse_task
    fake(File.join(@root, 'bin'), 'rex', <<~'RUBY')
      puts '{"records":[{"state":"done"}]}'
    RUBY
    task = File.join(@root, 'muse', 'lead-real')
    FileUtils.mkdir_p(task)
    File.write(File.join(task, 'meta'), "repo=/repo\n")
    File.write(File.join(task, 'launch.json'), '{"initial_windows":[{"block_ids":["block:b1"]}]}')
    File.write(File.join(task, 'status.json'), JSON.generate(updated_at: '2026-12-10T02:00:00Z', doing: 'x', needs: 'asonas: ok?'))
    id = item('doing', lead: 'lead-real')
    env = { 'YARUKOTO_MUSE_TASK' => nil }
    assert_equal({ id => ['lead-stopped'] }, flagged(env: env))
    assert_equal [['1', id, 'item 1', 'ok?', 'lead-real']], asks(env: env)
    out, status = Open3.capture2e(@env, REAL_MUSE_TASK, 'report', 'lead-real', '--doing', 'x', '--waiting', 'ci')
    assert status.success?, out
    assert_empty flagged(env: env.merge('YARUKOTO_NOW' => Time.now.iso8601))
  end
end
