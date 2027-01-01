# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'open3'
require 'yaml'
require 'date'
require 'time'
require 'json'
require 'rbconfig'

# Runs the yarukoto entry script against a temporary store. The parent's pane and
# inbox are the real muse-task's, in a temporary state directory.
class YarukotoTest < Minitest::Test
  SCRIPT = File.expand_path('../skills/yarukoto/scripts/yarukoto', __dir__)

  def setup
    @root = Dir.mktmpdir('yarukoto-')
    @store = File.join(@root, 'store')
    @muse = File.join(@root, 'muse')
    bin = File.join(@root, 'bin')
    FileUtils.mkdir_p(bin)
    FileUtils.mkdir_p(@muse)
    File.write(File.join(@muse, 'parent'), "p1\n")
    File.write(File.join(bin, 'claude'), "#!/bin/sh\nexit 99\n")
    FileUtils.chmod(0o755, File.join(bin, 'claude'))
    @env = {
      'PATH' => "#{bin}:#{ENV.fetch('PATH')}", 'MUSE_TASK_STATE' => @muse,
      'YARUKOTO_DIR' => @store, 'YARUKOTO_STATE' => File.join(@root, 'state'),
      'YARUKOTO_CLAUDE' => File.join(bin, 'claude'),
      'CLAUDECODE' => nil, 'REX_BLOCK' => nil, 'MUSE_TASK_SELF' => nil, 'VAULT_HOST' => 'test-mac'
    }
    use_mcp
    ENV.each_key { |k| @env[k] = nil if k.start_with?('CODEX_') }
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def test_note_by_lead_reaches_its_open_items_only
    mine, other, finished = %w[mine other finished].map { |title| add(title) }
    run_yk('set', mine, 'status=doing', 'lead=lead-a')
    run_yk('set', other, 'status=doing', 'lead=lead-b')
    run_yk('set', finished, 'status=done', 'lead=lead-a')

    _, err, code = run_yk('note', '--lead', 'lead-a', "B に決定\n理由", env: AGENT)
    assert_equal 0, code, err
    assert_match(/ agent: B に決定\n  理由$/, item(mine)[1])
    [other, finished].each { |id| refute_includes item(id)[1], 'B に決定' }

    ['lead-none', ''].each { |name| refute_equal 0, run_yk('note', '--lead', name, 'x')[2] }
  end

  def run_yk(*args, env: {}, stdin: '')
    out, err, status = Open3.capture3(@env.merge(env), SCRIPT, *args, stdin_data: stdin)
    [out, err, status.exitstatus]
  end

  def add(*args, **kw)
    out, err, code = run_yk('add', *args, **kw)
    assert_equal 0, code, err
    out[/^id: (\S+)/, 1]
  end

  def item(id)
    text = File.read(File.join(@store, "#{id}.md"))
    [YAML.safe_load(text.split(/^---$\n/, 3)[1]), text]
  end

  def sends
    path = File.join(@muse, 'inbox')
    File.exist?(path) ? File.readlines(path, chomp: true) : []
  end

  AGENT = { 'CLAUDECODE' => '1' }.freeze

  def test_snooze_saves_replaces_and_clears_conditions
    id = add('Wait for results')
    out, err, code = run_yk('snooze', id, '--at', '2027-03-14', '--mail', 'from:@mymc.clinic', '--note', '健診の結果が届いたら')
    assert_equal 0, code, err
    assert_includes out, "#{id}: snoozed (at=2027-03-14 mail=from:@mymc.clinic"
    data, = item(id)
    assert_equal 'snoozed', data['status']
    assert_equal ['at', 'mail', 'note', 'since'], data['wake'].keys.sort
    assert_equal '2027-03-14', data['wake']['at']
    assert_equal 'from:@mymc.clinic', data['wake']['mail']
    assert Time.iso8601(data['wake']['since'])
    path = File.join(@store, "#{id}.md")
    File.write(path, File.read(path).sub(data['wake']['since'], '2000-01-01T00:00:00+09:00'))
    assert_equal 0, run_yk('snooze', id, '--slack', 'results', '--calendar', '健診')[2]
    refute_equal '2000-01-01T00:00:00+09:00', item(id).first['wake']['since']
    assert_equal %w[calendar since slack], item(id).first['wake'].keys.sort
    refute_equal 0, run_yk('set', id, 'status=snoozed')[2]
    run_yk('set', id, 'status=todo')
    refute item(id).first.key?('wake')
    run_yk('snooze', id, '--at', '2027-03-14T12:00:00+09:00')
    run_yk('done', id)
    refute item(id).first.key?('wake')
  end

  def test_snooze_rejects_invalid_conditions_states_and_habits
    id = add('Waiting')
    [[], ['--note', 'only note'], ['--mail', ''], ['--note', ' ', '--at', '2027-03-14'],
     ['--at', 'tomorrow'], ['--at', '2027-02-30'], ['--at', '20270314']].each do |args|
      refute_equal 0, run_yk('snooze', id, *args)[2], args.inspect
      assert_equal 'todo', item(id).first['status']
    end
    habit = add('--kind', 'habit', 'Habit')
    proposal = add('Proposal', env: AGENT)
    [habit, proposal].each { |other| refute_equal 0, run_yk('snooze', other, '--mail', 'x')[2] }
    %w[done dropped proposed].each do |status|
      run_yk('set', id, "status=#{status}")
      refute_equal 0, run_yk('snooze', id, '--mail', 'x')[2]
    end
    _, err, code = run_yk('set', habit, 'status=snoozed')
    refute_equal 0, code
    assert_includes err, 'yarukoto snooze'
  end

  def test_snoozed_list_is_last_and_keeps_wake
    asleep = add('Asleep')
    awake = add('Awake')
    run_yk('snooze', asleep, '--mail', 'results')
    rows = JSON.parse(run_yk('ls', '--json').first)
    assert_equal [awake, asleep], rows.map { |d| d['id'] }
    assert_equal 'results', rows.last.dig('wake', 'mail')
    assert_equal [awake, asleep], run_yk('ls').first.lines.map { |l| l.split("\t").first }
  end

  def test_snoozed_items_never_call_things_and_resume_after_waking
    run_yk('parent', '--claim', '--area', 'personal')
    existing = add('--area', 'personal', '--owner', 'asonas', 'Existing')
    run_yk('things-sync')
    tid = item(existing).first['things_id']
    fresh = add('--area', 'personal', '--owner', 'asonas', 'New')
    [existing, fresh].each { |id| run_yk('snooze', id, '--mail', 'results') }
    FileUtils.rm_f(@mcp_log)
    assert_equal 0, run_yk('things-sync')[2]
    refute File.exist?(@mcp_log)
    assert_equal tid, item(existing).first['things_id']
    refute item(fresh).first.key?('things_id')
    run_yk('set', fresh, 'status=todo')
    assert_equal 0, run_yk('things-sync')[2]
    assert item(fresh).first['things_id']
  end

  def test_items_from_asonas_start_as_todo_with_details_in_frontmatter
    id = add('--repo', 'acme/widget', '--body', 'More details', 'Fix the typo: README')
    data, text = item(id)
    assert_match(/\Ayk-\d{8}-\d{6}-test-mac\z/, id)
    assert_equal %w[task Fix\ the\ typo:\ README todo asonas acme/widget], data.values_at('kind', 'title', 'status', 'from', 'repo')
    assert_includes text, "More details\n\n## やりとり\n"
  end

  SERVER = { 'VAULT_HOST' => 'Home Server' }.freeze
  LABELLED = { 'REX_BLOCK' => 'p1' }.freeze

  def config
    YAML.safe_load(File.read(File.join(@store, 'yarukoto-config.md')).split(/^---$\n/, 3)[1])
  end

  def write_owners(work:, personal:)
    path = File.join(@store, 'yarukoto-config.md')
    File.write(path, YAML.dump(config.merge('repo_owners' => { 'work' => work, 'personal' => personal })) + "---\n")
  end

  # Work repositories live on the company laptop and hobby ones on the home
  # server, so each area has its own parent machine.
  def test_each_area_has_one_parent_machine
    out, err, code = run_yk('parent')
    refute_equal 0, code
    assert_match(/no parent machine is set/, err)
    assert_includes out, 'this machine: test-mac'
    refute_equal 0, run_yk('parent', '--claim')[2], 'a claim names its area'

    out, _, code = run_yk('parent', '--claim', '--area', 'work')
    assert_equal 0, code
    assert_includes out, "work: test-mac\npersonal: (not set)\n"
    assert_includes out, 'this machine runs: work'
    assert_equal 0, run_yk('parent', '--claim', '--area', 'personal', env: SERVER)[2]
    assert_equal({ 'work' => 'test-mac', 'personal' => 'home-server' }, config['oyakata_hosts'])
    assert_equal({ 'work' => [], 'personal' => ['asonas'] }, config['repo_owners'])
    assert_equal [], run_yk('ls').first.lines, 'the setting is not an item'

    assert_equal 0, run_yk('parent', '--area', 'personal', env: SERVER)[2]
    _, err, code = run_yk('parent', '--area', 'personal')
    refute_equal 0, code
    assert_match(/personal runs on home-server/, err)
    assert_match(/-home-server\z/, add('From the server', env: SERVER))
  end

  def test_the_area_comes_from_the_repository_owner_or_is_left_for_sorting
    run_yk('parent', '--claim', '--area', 'personal')
    write_owners(work: ['Acme-Corp'], personal: ['asonas'])
    work = add('--repo', 'acme-corp/billing', 'Fix invoices')
    hobby = add('--repo', 'asonas/skills', 'Tidy README')
    unknown = add('--repo', 'someone/lib', 'Read the code')
    loose = add('Think about the talk')
    told = add('--area', 'work', 'Prepare the talk')
    assert_equal %w[work personal unsorted unsorted work], [work, hobby, unknown, loose, told].map { |id| item(id).first['area'] }
    assert_equal [loose, unknown].sort, run_yk('ls', '--area', 'unsorted').first.lines.map { |l| l.split("\t").first }.sort
    refute_equal 0, run_yk('add', '--area', 'hobby', 'x')[2]
  end

  def test_a_parent_handles_only_its_areas_and_the_personal_parent_sorts
    run_yk('parent', '--claim', '--area', 'work')
    run_yk('parent', '--claim', '--area', 'personal', env: SERVER)
    work_parent = AGENT.merge(LABELLED)
    home_parent = AGENT.merge(LABELLED, SERVER)
    work = add('--area', 'work', 'Fix invoices')
    hobby = add('--area', 'personal', 'Tidy README')
    loose = add('Think about the talk')

    refute_equal 0, run_yk('set', hobby, 'status=doing', env: work_parent)[2]
    refute_equal 0, run_yk('snooze', hobby, '--at', '2027-03-14', env: work_parent)[2]
    refute_equal 0, run_yk('note', '--from', 'oyakata', loose, 'x', env: work_parent)[2], 'only the personal parent sorts'
    refute_equal 0, run_yk('done', work, env: home_parent)[2]
    assert_equal 0, run_yk('set', loose, 'area=work', env: home_parent)[2]
    assert_equal 'work', item(loose).first['area']
    assert_equal 0, run_yk('set', loose, 'status=doing', env: work_parent)[2]
    refute_equal 0, run_yk('set', loose, 'area=hobby')[2]
  end

  HELPER = { 'VAULT_HOST' => 'helper-pc' }.freeze

  def with_helper
    assert_equal 0, run_yk('parent', '--claim', '--area', 'personal')[2]
    assert_equal 0, run_yk('parent', '--claim', '--helper', '--area', 'personal', env: HELPER)[2]
    [AGENT.merge(LABELLED), AGENT.merge(LABELLED, HELPER)]
  end

  # Both machines have every file, so two parents that take the same task would
  # both work on it.
  def test_only_the_parent_that_has_a_task_touches_it
    main, helper = with_helper
    given, kept = %w[given kept].map { |title| add('--repo', 'asonas/widget', title) }
    touch = lambda do |id, env|
      [['set', id, 'title=x'], ['note', '--from', 'oyakata', id, 'x'], ['snooze', id, '--at', '2030-01-01'], ['set', id, 'status=todo'],
       ['watch', '--add', id, 'https://github.com/asonas/widget/pull/1'], ['done', id], ['set', id, 'status=todo']].map { |args| run_yk(*args, env: env)[2] == 0 }
    end
    mine = ->(env) { run_yk('ls', '--mine', env: env).first.lines.map { |line| line.split("\t").first } }
    assert_equal [[true], [false]], [main, helper].map { |env| touch.(given, env).uniq }
    assert_equal 0, run_yk('set', given, 'machine=helper-pc', env: main)[2]
    assert_equal [[false], [true]], [main, helper].map { |env| touch.(given, env).uniq }
    assert_equal [[true], [false]], [main, helper].map { |env| touch.(kept, env).uniq }
    assert_equal [[kept], [given]], [main, helper].map(&mine)
    assert_includes run_yk('ls').first, "\tmachine=helper-pc\n"
  end

  # The settings and the items reach a machine one by one, and a helper can be
  # removed while it works.
  def test_the_parent_does_not_start_on_the_task_of_an_unknown_machine
    main, helper = with_helper
    started, given, kept = ids = %w[started given kept].map { |title| add('--repo', 'asonas/widget', title) }
    [started, given].each { |id| assert_equal 0, run_yk('set', id, 'machine=helper-pc', env: main)[2] }
    assert_equal 0, run_yk('set', started, 'status=doing', 'lead=exec-a', env: helper)[2]
    flagged = -> { run_yk('flags', env: main).first.lines.map { |line| line.split("\t").first(2) }.sort }
    assert_empty flagged.()

    File.write(File.join(@store, 'yarukoto-config.md'), YAML.dump(config.merge('helper_hosts' => { 'personal' => [] })) + "---\n")
    assert_equal [['machine-gone', started], ['machine-gone', given]].sort, flagged.()
    assert_equal [[kept], []], [main, helper].map { |env| run_yk('ls', '--mine', env: env).first.lines.map { |line| line.split("\t").first } }
    start = ->(id) { [run_yk('set', id, 'status=doing', env: main), run_yk('startable', id, env: main)].map { |_, _, code| code == 0 } }
    assert_equal [[false, false], [false, false], [true, true]], ids.map(&start)
    ids.first(2).each { |id| assert_equal 0, run_yk('set', id, 'status=todo', 'lead=', 'machine=', env: main)[2] }
    assert_equal [[true, true]] * 3, ids.map(&start)
  end

  # Another parent takes a todo as soon as it is given to its machine.
  def test_a_role_starts_only_on_an_item_that_is_held_here
    main, helper = with_helper
    id = add('--repo', 'asonas/widget', 'x')
    startable = -> { [main, helper].map { |env| run_yk('startable', id, env: env)[2] == 0 } }
    assert_equal [false, false], startable.()
    run_yk('set', id, 'status=doing', env: main)
    assert_equal [true, false], startable.()
    run_yk('done', id, env: main)
    assert_equal [false, false], startable.()
  end

  def test_a_task_that_another_machine_has_already_is_a_duplicate
    main, = with_helper
    first, second = Array.new(2) { add('--repo', 'asonas/widget', 'Tidy README') }
    assert_equal 0, run_yk('set', first, 'machine=helper-pc', env: main)[2]
    assert_equal [['duplicate', second]], run_yk('flags', env: main).first.lines.map { |line| line.split("\t").first(2) }
  end

  def test_a_helper_has_neither_the_rest_of_the_area_nor_its_settings
    main, helper = with_helper
    assert_equal({ 'personal' => 'test-mac' }, config['oyakata_hosts'])
    out, _, code = run_yk('parent', env: helper)
    assert_equal 0, code
    assert_includes out, "this machine runs: (none)\nthis machine helps with: personal\n"
    refute_includes run_yk('parent', env: main).first, 'helps with'
    refute_equal 0, run_yk('parent', '--area', 'work', env: helper)[2]
    refute_equal 0, run_yk('things-sync', env: helper)[2]
    refute_equal 0, run_yk('parent', '--claim', '--helper', '--area', 'personal', env: main)[2], 'a parent became its own helper'

    loose = add('Think about the talk')
    refute_equal 0, run_yk('set', loose, 'machine=helper-pc', env: main)[2], 'a helper got an item that nobody sorted'
    refute_equal 0, run_yk('set', loose, 'area=personal', env: helper)[2]
    asked = add('--from', 'oyakata', '--repo', 'asonas/widget', 'asked there', env: helper)
    proposed = add('--repo', 'asonas/widget', 'proposed there', env: HELPER.merge(AGENT))
    assert_equal ['helper-pc', nil], [asked, proposed].map { |id| item(id).first['machine'] }
  end

  def test_a_task_changes_machines_only_while_nothing_works_on_it
    main, helper = with_helper
    id = add('--repo', 'asonas/widget', 'x')
    set = ->(env, *pairs) { run_yk('set', id, *pairs, env: env)[2] == 0 }
    refute set.(AGENT, 'machine=helper-pc'), 'an agent that is not the parent chose the machine'
    refute set.(main, 'machine=elsewhere')
    assert set.(main, 'status=doing', 'lead=exec-a')
    refute set.(main, 'machine=helper-pc')
    refute set.(main, 'status=todo', 'lead=', 'machine=helper-pc')
    assert set.(main, 'status=todo')
    refute set.(main, 'machine=helper-pc'), 'a session of this machine was still on the task'
    assert set.(main, 'lead=')
    assert set.(main, 'machine=helper-pc')
    refute set.(main, 'machine='), 'the task was taken from the machine that may have started it'
    assert set.(helper, 'status=doing', 'lead=exec-b')
    refute set.(helper, 'owner=asonas'), 'the owner moved a task that a session works on'
    refute set.(AGENT, 'area=work'), 'the area moved a task that a session works on'
    assert set.(helper, 'status=waiting', 'lead=')
    refute set.(helper, 'machine='), 'the parent that gets a waiting task would not hear of it'
    assert set.(helper, 'status=todo')
    refute set.({}, 'machine='), 'asonas took the task where a start on the other machine may not have arrived'
    assert set.(helper, 'machine=test-mac')
    assert_nil item(id).first['machine']
    refute set.(main, 'machine=helper-pc', 'status=doing', 'lead=exec-a'), 'the other machine got a session that it cannot see'

    proposal = add('--repo', 'asonas/widget', 'proposal', env: AGENT)
    refute_equal 0, run_yk('set', proposal, 'machine=helper-pc', env: main)[2], 'a helper got a proposal'
    assert_equal 0, run_yk('set', proposal, 'status=todo', 'machine=helper-pc', env: main)[2]
    assert_equal 0, run_yk('set', proposal, 'status=done', 'lead=exec-c', env: helper)[2]
    assert_equal 0, run_yk('set', proposal, 'area=work')[2], 'a finished task could not be sorted again'

    assert set.(main, 'owner=asonas')
    refute set.(main, 'machine=helper-pc')
    assert set.(main, 'status=doing', 'area=work'), 'asonas could not sort what no session works on'
    habit = add('--kind', 'habit', '--area', 'personal', 'Habit')
    refute_equal 0, run_yk('set', habit, 'machine=helper-pc', env: main)[2]
  end

  def test_items_for_a_parent_on_another_machine_are_not_sent_to_this_one
    run_yk('parent', '--claim', '--area', 'personal', env: SERVER)
    _, err, code = run_yk('add', 'Think about the talk')
    assert_equal 0, code
    assert_match(/personal parent runs on home-server/, err)
    assert_empty sends
    add('--area', 'work', 'Fix invoices')
    assert_equal 1, sends.size, 'work has no parent yet, so the local one hears about it'
  end

  def test_japanese_items_work_without_a_locale
    no_locale = { 'LANG' => nil, 'LC_ALL' => nil, 'LC_CTYPE' => nil, 'RUBYOPT' => nil }
    id = add('--body', '本文', 'お散歩する', env: no_locale)
    assert_equal 0, run_yk('note', id, '行ってきた', env: no_locale)[2]
    out, err, code = run_yk('ls', env: no_locale)
    assert_equal 0, code, err
    assert_includes out.force_encoding('UTF-8'), 'お散歩する'
  end

  def test_agents_are_recorded_as_agents_and_their_items_wait_for_acceptance
    id, = nil
    out, err, code = run_yk('add', '--from', 'asonas', 'Refactor the parser', env: AGENT)
    assert_equal 0, code
    id = out[/^id: (\S+)/, 1]
    assert_match(/recorded as agent/, err)
    assert_equal %w[agent proposed], item(id).first.values_at('from', 'status')

    _, err, code = run_yk('set', id, 'status=todo', env: AGENT)
    refute_equal 0, code
    assert_match(/cannot accept/, err)
    assert_equal 0, run_yk('set', id, 'status=todo')[2]
    assert_equal 'todo', item(id).first['status']
  end

  def test_only_the_labelled_parent_terminal_may_act_as_oyakata
    _, err, code = run_yk('add', '--from', 'oyakata', 'x', env: AGENT.merge('REX_BLOCK' => 't5'))
    refute_equal 0, code
    assert_match(/only the oyakata parent/, err)

    parent = AGENT.merge(LABELLED)
    _, err, code = run_yk('add', '--from', 'oyakata', 'x', env: parent)
    refute_equal 0, code, 'a labelled terminal is not the parent until a machine is set'
    assert_match(/parent machine/, err)

    assert_equal 0, run_yk('parent', '--claim', '--area', 'personal')[2]
    id = add('--from', 'oyakata', 'Split the request', env: parent)
    assert_equal %w[oyakata todo p1], item(id).first.values_at('from', 'status', 'terminal')
    assert_empty sends, 'oyakata does not notify itself'
    run_yk('set', add('x', env: AGENT), 'status=todo', env: parent).then { |_, e, c| assert_equal 0, c, e }
  end

  def test_the_parent_orders_items_but_not_against_asonas
    run_yk('parent', '--claim', '--area', 'personal')
    parent = AGENT.merge(LABELLED)
    order = ->(id, *pairs, env: parent) { run_yk('set', id, *pairs, env: env)[2] == 0 }
    id = add('--repo', 'asonas/widget', 'x')
    refute order.(id, 'priority=now', env: AGENT), 'an agent that is not the parent set a priority'
    refute order.(id, 'priority=now', 'priority_by=asonas', env: AGENT)
    refute order.(id, 'priority=high')
    assert order.(id, 'priority=now')
    assert_equal %w[now oyakata], item(id).first.values_at('priority', 'priority_by')
    assert order.(id, 'priority=next'), 'the parent cannot change its own order'

    # asonas sets it in a terminal, or writes it into the file by hand.
    by_hand = lambda do
      path = File.join(@store, "#{id}.md")
      File.write(path, File.read(path).sub(/^priority_by: .*\n/, ''))
    end
    [-> { assert order.(id, 'priority=next', env: {}) }, by_hand].each do |by_asonas|
      by_asonas.call
      ['priority=now', 'priority=next', 'priority='].each { |change| refute order.(id, change), "the parent overruled asonas with #{change}" }
      refute order.(id, 'priority_by=oyakata')
      assert order.(id, 'status=doing'), 'the order of asonas stopped the work'
    end
    assert order.(id, 'priority=now', 'priority_by=asonas')
    assert_equal %w[now asonas], item(id).first.values_at('priority', 'priority_by')
    assert order.(id, 'priority=', 'priority_by=asonas')
    assert_equal [nil, nil], item(id).first.values_at('priority', 'priority_by')
  end

  def test_a_repository_has_one_now_and_two_next
    ids = Array.new(4) { |n| add('--repo', 'asonas/widget', "item #{n}") }
    elsewhere = add('--repo', 'asonas/gadget', 'gadget')
    bare = add('no repository')
    set = ->(*args) { run_yk('set', *args)[2] == 0 }
    assert set.(ids[3], 'priority=now')
    _, err, code = run_yk('set', ids[0], 'priority=now')
    refute_equal 0, code, 'two items are now'
    assert_includes err, ids[3]
    assert set.(elsewhere, 'priority=now'), 'another repository took the place'
    refute set.(elsewhere, 'repo=asonas/widget'), 'a move made a second now'
    refute set.(bare, 'priority=next')
    ids.first(2).each { |id| assert set.(id, 'priority=next') }
    refute set.(ids[2], 'priority=next')
    assert_equal ['now', 'now', 'next', 'next', nil, nil], run_yk('ls')[0].lines.map { |line| line[/\tpriority=(\w+)$/, 1] }
    run_yk('done', ids[3])
    assert set.(ids[0], 'priority=now'), 'a finished item kept its place'
    refute set.(ids[3], 'status=todo'), 'an item that was opened again made a second now'
    path = File.join(@store, "#{ids[2]}.md")
    File.write(path, File.read(path).sub("---\n", "---\npriority: now\n"))
    assert set.(ids[2], 'status=doing'), 'a second now that asonas wrote by hand stopped the work'
  end

  # The item belongs to the parent; a role adds what it knows.
  def test_a_role_notes_and_proposes_but_never_manages_items
    run_yk('parent', '--claim', '--area', 'personal')
    id = add('--repo', 'asonas/widget', 'x')
    role = AGENT.merge('MUSE_TASK_SELF' => 'land-widget-1230000000', 'REX_BLOCK' => 'b9')
    before = Dir.children(@store).to_h { |name| [name, File.read(File.join(@store, name))] }
    [['set', id, 'status=doing'], ['done', id], ['snooze', id, '--at', '2030-01-01'], ['parent', '--claim', '--area', 'work'],
     ['watch', '--add', id, 'https://example.com/'], ['watch'], ['things-sync'], ['intake'], ['patrol'], ['board'], ['talk']].each do |args|
      _, err, code = run_yk(*args, env: role)
      refute_equal 0, code, "a role ran #{args.first}"
      assert_includes err, 'a role leaves', args.first
    end
    assert_equal before, Dir.children(@store).to_h { |name| [name, File.read(File.join(@store, name))] }

    assert_equal 0, run_yk('note', '--from', 'asonas', id, 'B に決定', env: role)[2]
    assert_match(/ agent: B に決定$/, item(id)[1])
    assert_equal 'proposed', item(add('--from', 'asonas', '--repo', 'asonas/widget', 'y', env: role)).first['status']
  end

  def test_the_parent_gets_one_line_without_the_item_text
    id = add('--body', 'SECRET-BODY', 'SECRET-TITLE')
    assert_equal ["[yarukoto] new #{id} kind=task status=todo from=asonas"], sends
    run_yk('note', id, 'SECRET-NOTE')
    assert_equal "[yarukoto] note #{id} kind=task status=todo from=asonas", sends.last
    refute_match(/SECRET/, sends.join)
  end

  def test_items_are_kept_when_the_parent_cannot_be_notified
    out, err, code = run_yk('add', 'y', env: { 'YARUKOTO_MUSE_TASK' => '/nonexistent' })
    assert_equal 0, code
    assert_match(/could not notify the parent/, err)
    assert File.exist?(File.join(@store, "#{out[/^id: (\S+)/, 1]}.md"))
  end

  def test_habits_are_done_for_the_current_day_or_week
    daily = add('--kind', 'habit', 'Walk')
    weekly = add('--kind', 'habit', '--cycle', 'weekly', 'Weekly review')
    assert_equal 'daily', item(daily).first['cycle']
    assert_equal 0, run_yk('done', daily)[2]
    assert_equal Date.today.iso8601, item(daily).first['last_done']

    path = File.join(@store, "#{weekly}.md")
    File.write(path, File.read(path).sub("cycle: weekly\n", "cycle: weekly\nlast_done: #{Date.today - 7}\n"))
    rows = run_yk('ls', '--kind', 'habit').first.lines.to_h { |l| l.split("\t").first(3).values_at(0, 2) }
    assert_equal({ daily => 'done', weekly => 'todo' }, rows)
    assert_equal 'todo', item(daily).first['status'], 'habits stay open'
  end

  def test_ls_hides_finished_items_unless_asked
    open_id = add('Open')
    done_id = add('Finished')
    run_yk('done', done_id)
    assert_equal [open_id], run_yk('ls').first.lines.map { |l| l.split("\t").first }
    assert_equal [open_id, done_id].sort, run_yk('ls', '--all').first.lines.map { |l| l.split("\t").first }.sort
    assert_equal [done_id], run_yk('ls', '--status', 'done').first.lines.map { |l| l.split("\t").first }
  end

  def test_notes_append_to_the_conversation_with_their_source
    id = add('Ask about the deploy')
    run_yk('note', id, "first line\nsecond line")
    run_yk('note', id, 'from an agent', env: AGENT)
    text = item(id).last
    assert_match(/^- \d{4}-\d\d-\d\d \d\d:\d\d asonas: first line\n  second line\n- .* agent: from an agent\n\z/, text)
  end

  def test_hand_edited_frontmatter_survives_updates
    id = add('Hand edited')
    path = File.join(@store, "#{id}.md")
    File.write(path, File.read(path).sub("status: todo\n", "status: todo\ndue: 2026-12-24\ntags:\n  - home\n"))
    assert_equal 0, run_yk('set', id, 'status=doing', 'lead=lead-x')[2]
    data, = item(id)
    assert_equal ['doing', 'lead-x', '2026-12-24', ['home']], data.values_at('status', 'lead', 'due', 'tags')
  end

  def test_invalid_input_is_rejected
    id = add('Valid')
    [
      ['show', '../escape'], %w[show yk-1], %w[add --kind chore x], %w[add --cycle daily x],
      %w[add --due tomorrow x], ['set', id, 'status=later'], ['set', id, 'kind=habit'], ['set', id, 'title='],
      ['add', '--from', 'stranger', 'x'], %w[add], ['note', id]
    ].each do |args|
      refute_equal 0, run_yk(*args)[2], "accepted: #{args.join(' ')}"
    end
    assert_equal 2, run_yk('bogus')[2]
  end

  def test_concurrent_adds_get_distinct_items
    threads = Array.new(6) { |i| Thread.new { run_yk('add', "Parallel #{i}") } }
    results = threads.map(&:value)
    assert(results.all? { |_, _, code| code.zero? })
    ids = results.map { |out, _, _| out[/^id: (\S+)/, 1] }
    assert_equal 6, ids.uniq.size
    assert_equal 6, Dir.glob(File.join(@store, 'yk-*.md')).size
  end

  def use_mcp(mode = '')
    path = File.join(@root, 'mcp')
    @mcp_log = File.join(@root, 'mcp.log')
    @mcp_data = File.join(@root, 'mcp.json')
    File.write(@mcp_data, '{}') unless File.exist?(@mcp_data)
    File.write(path, "#!#{RbConfig.ruby}\n" + <<~'RUBY')
      require 'json'
      STDOUT.sync = true
      mode = ENV['FAKE_MCP_MODE']
      exit if mode == 'exit'
      cursor_results = {}
      writes = 0
      STDIN.each_line do |line|
        request = JSON.parse(line)
        File.open(ENV.fetch('FAKE_MCP_LOG'), 'a') { |f| f.puts(JSON.generate(request)) }
        unless request.key?('id')
          sleep 5 if mode == 'no-read'
          next
        end
        result = {}
        if request['method'] == 'initialize'
          sleep 5 if mode == 'initialize-timeout'
          result = { 'serverInfo' => { 'version' => mode == 'old' ? '3.25' : '3.26' } }
        else
          params = request.fetch('params')
          args = params.fetch('arguments')
          data = JSON.parse(File.read(ENV.fetch('FAKE_MCP_DATA')))
          if params['name'] == 'FindItems'
            exit if mode == 'read-disconnect'
            if mode == 'bad-read'
              puts 'not json'
              next
            end
            if args['cursor']
              items = cursor_results.fetch(args['cursor'])
            else
              bad = Array(args['ids']).index { |id| id == 'bad' }
              if bad
                result = { 'isError' => true, 'content' => [{ 'text' => "Invalid arguments: \"ids[#{bad}]\": Bad BSIdentifier format" }] }
              end
              items = data.values.select do |item|
                (!args['ids'] || args['ids'].include?(item['id'])) &&
                  (!args['types'] || args['types'].include?(item['type'])) &&
                  (!args['notes'] || item['attributes']['notes'].to_s.include?(args['notes']))
              end
            end
            if result.empty?
              items = [] if args['types'] == ['area'] && (args.key?('status') || args.key?('notes'))
              content = { 'items' => items.take(2) }
              if items.size > 2
                cursor = "page-#{cursor_results.size}"
                cursor_results[cursor] = items.drop(2)
                content['nextCursor'] = cursor
              end
              result = { 'structuredContent' => content }
            end
          elsif params['name'] == 'CreateOrUpdateItems'
            operations = args.fetch('items')
            if operations.any? { |item| item['attributes']['title'] == 'REJECT' }
              result = { 'isError' => true, 'content' => [{ 'text' => 'rejected title' }] }
            else
              assigned = {}
              operations.each do |item|
                if item['operation'] == 'create' && !args['dryRun']
                  assigned[item['id']] = "M#{data.size + assigned.size + 1}"
                end
              end
              items = operations.map do |item|
                id = args['dryRun'] ? item['id'] : assigned.fetch(item['id'], item['id'])
                attrs = (data.dig(id, 'attributes') || {}).merge(item['attributes'])
                attrs['list-id'] = assigned.fetch(attrs['list-id'], attrs['list-id']) if attrs['list-id']
                { 'type' => item['type'], 'id' => id, 'attributes' => attrs }
              end
              unless args['dryRun']
                writes += 1
                items.each { |item| data[item['id']] = item } unless mode == 'no-apply'
                File.write(ENV.fetch('FAKE_MCP_DATA'), JSON.generate(data))
                exit if %w[disconnect no-apply].include?(mode)
                exit if mode == 'second-disconnect' && writes == 2
                sleep 5 if mode == 'write-timeout'
                assigned.delete(operations.find { |item| item['type'] == 'to-do' }['id']) if mode == 'partial'
                if mode == 'bad-write'
                  puts 'not json'
                  next
                end
              end
              content = { 'items' => items.reverse.uniq { |item| item['id'] }.reverse }
              if args['dryRun']
                content['dryRun'] = true
              elsif operations.any? { |item| item['operation'] == 'create' }
                content['assignedIDs'] = assigned
              end
              result = { 'structuredContent' => content }
              result['structuredContent'] = {} if mode == 'bad-dry' && args['dryRun']
            end
          else
            abort 'unexpected tool'
          end
        end
        puts JSON.generate({ 'jsonrpc' => '2.0', 'method' => 'notification' })
        puts JSON.generate({ 'result' => result, 'id' => request['id'], 'jsonrpc' => '2.0' })
      end
    RUBY
    FileUtils.chmod(0o755, path)
    @env.merge!('YARUKOTO_THINGS_MCP' => path, 'FAKE_MCP_LOG' => @mcp_log,
                'FAKE_MCP_DATA' => @mcp_data, 'FAKE_MCP_MODE' => mode, 'YARUKOTO_THINGS_TIMEOUT' => '2')
  end

  def mcp_calls(name)
    (File.exist?(@mcp_log) ? File.readlines(@mcp_log) : []).map { |line| JSON.parse(line) }.select { |call| call.dig('params', 'name') == name }.map { |call| call['params']['arguments'] }
  end

  def mcp_seed(id, type: 'to-do', **attributes)
    data = JSON.parse(File.read(@mcp_data))
    data[id] = { type: type, id: id, attributes: attributes }
    File.write(@mcp_data, JSON.generate(data))
  end

  def test_mcp_batches_creates_and_updates_with_area_notes_deadline_and_dry_run
    claim('work')
    first = owned('MCP task')
    second = owned('Second')
    run_yk('set', first, 'due=2026-12-25')
    before = [item(first).last, File.read(@mcp_data)]
    out, = sync('--dry-run')
    assert_includes out, 'would create'
    assert_empty mcp_calls('CreateOrUpdateItems')
    assert_equal before, [item(first).last, File.read(@mcp_data)]
    refute File.exist?(File.join(@env['YARUKOTO_STATE'], 'things-pending.json'))
    sync
    calls = mcp_calls('CreateOrUpdateItems')
    assert_equal [true, false], calls.map { |call| call['dryRun'] }
    assert_equal 1, calls.last['items'].count { |row| row['type'] == 'area' }
    data = JSON.parse(File.read(@mcp_data))
    attrs = data.fetch(item(first).first['things_id'])['attributes']
    assert_equal '2026-12-25', attrs['deadline']
    assert_equal "\n\nobsidian://open?vault=asonas&file=yarukoto/#{first}", attrs['notes']
    assert_equal '仕事', data.fetch(attrs['list-id'])['attributes']['title']
    run_yk('set', first, 'due=', 'title=Changed')
    run_yk('set', second, 'status=done')
    reads = mcp_calls('FindItems').size
    sync
    assert_equal 1, mcp_calls('FindItems').size - reads
    data = JSON.parse(File.read(@mcp_data))
    assert_equal '', data.fetch(item(first).first['things_id'])['attributes']['deadline']
    assert_equal 'Changed', data.fetch(item(first).first['things_id'])['attributes']['title']
    assert data.fetch(item(second).first['things_id'])['attributes']['completed']
  end

  def test_mcp_rejects_one_item_and_preserves_other_operations
    claim('work')
    bad = owned('REJECT')
    good = owned('Accepted')
    _, err, code = run_yk('things-sync')
    assert_equal 1, code, err
    assert_includes err, "#{bad}: rejected title"
    refute item(bad).first['things_id']
    assert item(good).first['things_id']
  end

  def test_mcp_reuses_existing_area_and_accepts_coalesced_updates
    claim('work')
    first = owned('First')
    sync
    owned('Second')
    sync
    assert_equal 1, JSON.parse(File.read(@mcp_data)).values.count { |row| row['type'] == 'area' }
    duplicate = owned('Duplicate')
    tid = item(first).first['things_id']
    run_yk('set', duplicate, "things_id=#{tid}")
    run_yk('set', first, 'title=Changed')
    run_yk('set', duplicate, 'title=Changed')
    sync
    assert_equal 'Changed', JSON.parse(File.read(@mcp_data))[tid]['attributes']['title']
  end

  def test_invalid_things_area_only_blocks_its_own_items
    claim('work', 'personal')
    path = File.join(@store, 'yarukoto-config.md')
    File.write(path, YAML.dump(config.merge('things_areas' => { 'work' => nil })) + "---\n")
    bad = owned('Invalid area')
    good = owned('Valid area', area: 'personal')
    _, err, code = run_yk('things-sync')
    assert_equal 1, code, err
    assert_includes err, "#{bad}: Things area must be a nonempty string"
    refute item(bad).first['things_id']
    assert item(good).first['things_id']
  end

  def test_mcp_uncertain_writes_recover_without_duplicate_creation
    claim('work')
    %w[disconnect write-timeout no-apply bad-write].each do |mode|
      use_mcp(mode)
      id = owned("Task #{mode}")
      _, err, code = run_yk('things-sync')
      assert_equal 1, code
      assert_includes err, "#{id}: Things write result unknown; will retry on the next run:"
      refute item(id).first['things_id']
      @env['FAKE_MCP_MODE'] = ''
      out, = sync
      assert_includes out, mode == 'no-apply' ? 'created in Things' : 'linked to existing Things to do'
      data = JSON.parse(File.read(@mcp_data)).values
      assert_equal 1, data.count { |row| row['attributes']['notes'].to_s.lines.map(&:chomp).include?("obsidian://open?vault=asonas&file=yarukoto/#{id}") }
      assert_equal [], JSON.parse(File.read(File.join(@env['YARUKOTO_STATE'], 'things-pending.json')))
    end
  end

  def test_no_sync_targets_does_not_start_server
    claim('work')
    %w[done dropped snoozed proposed].each do |status|
      id = owned(status)
      args = status == 'snoozed' ? ['snooze', id, '--at', '2099-01-01'] : ['set', id, "status=#{status}"]
      assert_equal 0, run_yk(*args)[2]
    end
    FileUtils.rm_f(@mcp_log)
    out, err, code = run_yk('things-sync')
    assert_equal ['', '', 0], [out, err, code]
    refute File.exist?(@mcp_log)
  end

  def test_mcp_unavailable_leaves_everything_unchanged
    claim('work')
    owned
    %w[missing old exit initialize-timeout read-disconnect bad-read bad-dry].each do |mode|
      use_mcp(mode)
      @env['YARUKOTO_THINGS_TIMEOUT'] = '0.2' if mode == 'initialize-timeout'
      @env['YARUKOTO_THINGS_MCP'] = File.join(@root, 'missing') if mode == 'missing'
      FileUtils.rm_f(@mcp_log)
      pending = File.join(@env['YARUKOTO_STATE'], 'things-pending.json')
      File.write(pending, '[]')
      before = Dir.glob(File.join(@store, '*')).to_h { |path| [path, File.binread(path)] }
      remote = File.read(@mcp_data)
      out, err, code = run_yk('things-sync', *(['old', 'missing'].include?(mode) ? ['--dry-run'] : []))
      assert_equal 1, code, err
      assert_empty out
      assert_equal 1, err.lines.size
      assert_includes err, 'things-sync を飛ばしました'
      assert_equal before, Dir.glob(File.join(@store, '*')).to_h { |path| [path, File.binread(path)] }
      assert_equal remote, File.read(@mcp_data)
      assert_equal '[]', File.read(pending)
      assert_empty mcp_calls('CreateOrUpdateItems').reject { |call| call['dryRun'] }
    end
  end

  def test_mcp_reads_all_pages_handles_missing_ids_and_syncs_closed_states
    claim('work')
    cases = [ ['A', { completed: true }, 'todo', 'done'],
              ['B', { canceled: true }, 'todo', 'dropped'],
              ['C', {}, 'dropped', 'dropped'],
              ['D', { trashed: true }, 'todo', 'todo'],
              ['absent', nil, 'todo', 'todo'], ['bad', nil, 'todo', 'todo'], ['wrong', {}, 'todo', 'todo'] ]
    rows = cases.map do |tid, attrs, status, target|
      id = owned(tid)
      run_yk('set', id, "things_id=#{tid}", "status=#{status}")
      mcp_seed(tid, type: tid == 'wrong' ? 'area' : 'to-do', title: tid, **attrs) if attrs
      [id, tid, target]
    end
    excluded = owned('Proposed', env: AGENT)
    run_yk('set', excluded, 'things_id=A')
    before = rows.map { |id,| item(id).last }
    remote = File.read(@mcp_data)
    sync('--dry-run')
    assert_equal before, rows.map { |id,| item(id).last }
    assert_equal remote, File.read(@mcp_data)
    assert_empty mcp_calls('CreateOrUpdateItems')
    out, err = sync
    rows.each { |id, _, target| assert_equal target, item(id).first['status'] }
    %w[D absent bad wrong].each { |tid| assert_includes err, "Things to do #{tid} not found" }
    assert_includes out, 'cancel in Things'
    assert_equal 'proposed', item(excluded).first['status']
    assert mcp_calls('FindItems').any? { |args| args.keys == ['cursor'] }
    assert mcp_calls('FindItems').reject { |args| args['cursor'] }.all? { |args| args['status'] == %w[open completed canceled] }
  end

  def test_mcp_partial_assigned_ids_save_known_results_and_recover_the_rest
    claim('work')
    use_mcp('partial')
    ids = [owned('First'), owned('Second')]
    _, err, code = run_yk('things-sync')
    assert_equal 1, code
    assert_includes err, 'missing assignedID'
    assert_equal 1, ids.count { |id| item(id).first['things_id'] }
    @env['FAKE_MCP_MODE'] = ''
    out, = sync
    assert_includes out, 'linked to existing Things to do'
    assert ids.all? { |id| item(id).first['things_id'] }
  end

  def test_mcp_pending_dry_run_exact_note_matching_and_broken_pending_file
    claim('work')
    id = owned('Recover')
    pending = File.join(@env['YARUKOTO_STATE'], 'things-pending.json')
    File.write(pending, JSON.generate([id]))
    link = "obsidian://open?vault=asonas&file=yarukoto/#{id}"
    mcp_seed('near', notes: "#{link}-extra")
    mcp_seed('trash', notes: link, trashed: true)
    out, = sync('--dry-run')
    assert_includes out, 'would create in Things'
    mcp_seed('real', notes: "before\n#{link}\nafter")
    before = [item(id).last, File.read(@mcp_data), File.read(pending)]
    out, = sync('--dry-run')
    assert_includes out, 'would link to existing Things to do'
    assert_equal before, [item(id).last, File.read(@mcp_data), File.read(pending)]
    assert_empty mcp_calls('CreateOrUpdateItems')
    sync
    assert_equal 'real', item(id).first['things_id']
    run_yk('set', id, 'title=Updated')
    other = owned('Blocked')
    File.write(pending, '{broken')
    _, err, code = run_yk('things-sync')
    assert_equal 1, code
    assert_includes err, "#{other}: cannot read things-pending.json"
    assert_equal 'Updated', JSON.parse(File.read(@mcp_data))['real']['attributes']['title']
    refute item(other).first['things_id']
  end

  def test_mcp_chunks_creations_reuses_assigned_area_and_preserves_earlier_success
    claim('work')
    use_mcp('second-disconnect')
    first = owned('Batch')
    data, text = item(first)
    body = text.split(/^---$\n/, 3).last
    200.times do |i|
      id = "yk-20300101-000000-#{i}"
      File.write(File.join(@store, "#{id}.md"), YAML.dump(data.merge('id' => id)) + "---\n" + body)
    end
    _, err, code = run_yk('things-sync')
    assert_equal 1, code
    assert_includes err, 'Things write result unknown'
    writes = mcp_calls('CreateOrUpdateItems').reject { |call| call['dryRun'] }
    assert_equal [200, 1], writes.map { |call| call['items'].count { |row| row['type'] == 'to-do' } }
    assert_equal [1, 0], writes.map { |call| call['items'].count { |row| row['type'] == 'area' } }
    area = JSON.parse(File.read(@mcp_data)).values.find { |row| row['type'] == 'area' }
    assert_equal area['id'], writes.last['items'].first['attributes']['list-id']
    files = Dir.glob(File.join(@store, 'yk-*.md'))
    assert_equal 200, files.count { |path| YAML.safe_load(File.read(path).split(/^---$\n/, 3)[1])['things_id'] }
    @env['FAKE_MCP_MODE'] = ''
    sync
    assert_equal 201, JSON.parse(File.read(@mcp_data)).values.count { |row| row['type'] == 'to-do' }
  end

  def test_mcp_deadline_also_limits_writing_to_a_server_that_stops_reading
    use_mcp('no-read')
    @env['YARUKOTO_THINGS_TIMEOUT'] = '1'
    runner = File.join(@root, 'client.rb')
    library = File.expand_path('../skills/yarukoto/scripts/yarukoto_things', __dir__)
    File.write(runner, "require #{library.dump}\n" + <<~'RUBY')
      client = nil
      begin
        client = Yarukoto::ThingsMCP.new
        client.call('FindItems', { notes: 'x' * 2_000_000 })
        abort 'expected a timeout'
      rescue Yarukoto::ThingsUnavailable => e
        abort e.message unless e.message == 'timed out'
        puts e.message
      ensure
        client&.close
      end
    RUBY
    out, err, status = Open3.capture3(@env, RbConfig.ruby, runner)
    assert status.success?, err
    assert_equal "timed out\n", out
  end

  def owned(title = '本人の作業', area: 'work', **kw)
    add('--owner', 'asonas', '--area', area, title, **kw)
  end

  def claim(*areas)
    areas.each { |a| assert_equal 0, run_yk('parent', '--claim', '--area', a)[2] }
  end

  def sync(*args, **kw)
    out, err, code = run_yk('things-sync', *args, **kw)
    assert_equal 0, code, err
    [out, err]
  end

  def operation_calls
    mcp_calls('CreateOrUpdateItems').reject { |call| call['dryRun'] }.flat_map do |call|
      call['items'].select { |row| row['type'] == 'to-do' }.map do |row|
        attrs = row['attributes']
        if row['operation'] == 'create'
          area = call['items'].find { |r| r['id'] == attrs['list-id'] }
          ['create', area ? area['attributes']['title'] : JSON.parse(File.read(@mcp_data)).fetch(attrs['list-id'])['attributes']['title'], attrs['title'], attrs['notes'], attrs['deadline']]
        else
          [attrs['completed'] ? 'complete' : attrs['canceled'] ? 'cancel' : 'update', row['id']]
        end
      end
    end
  end

  def remote_row(tid)
    data = JSON.parse(File.read(@mcp_data))
    a = data.fetch(tid)['attributes']
    [a['canceled'] ? 'canceled' : a['completed'] ? 'completed' : 'open', a['title'], a['deadline'], data.dig(a['list-id'], 'attributes', 'title')]
  end

  def linked(state: 'open', status: 'todo', title: '本人の作業', due: '')
    id = owned(title)
    tid = "T#{JSON.parse(File.read(@mcp_data)).size + 1}"
    mcp_seed('work-area', type: 'area', title: '仕事')
    mcp_seed(tid, title: title, deadline: due, completed: state == 'completed', canceled: state == 'canceled', 'list-id': 'work-area')
    assert_equal 0, run_yk('set', id, "things_id=#{tid}", "status=#{status}")[2]
    [id, tid]
  end

  def test_owner_can_be_added_set_removed_and_listed_but_unknown_owners_are_rejected
    id = owned
    assert_equal 'asonas', item(id).first['owner']
    assert_equal 'asonas', JSON.parse(run_yk('ls', '--json').first).first['owner']
    assert_equal 0, run_yk('set', id, 'owner=')[2]
    refute item(id).first.key?('owner')
    assert_equal 0, run_yk('set', id, 'owner=asonas')[2]
    refute_equal 0, run_yk('set', id, 'owner=other')[2]
    refute_equal 0, run_yk('add', '--owner', 'other', 'x')[2]
    refute_equal 0, run_yk('add', '--owner', '', 'x')[2]
  end

  def test_sync_creates_only_owned_open_tasks_with_area_due_notes_and_link
    claim('work', 'personal')
    body = "一行目\n\n二行目\n三行目\n四行目\n五行目\n六行目\n\n## やりとり\n秘密の会話"
    work = add('--owner', 'asonas', '--area', 'work', '--due', '2026-12-24', '--body', body, '仕事の作業')
    personal = owned('個人の作業', area: 'personal')
    excluded = [add('--area', 'work', 'Ownerなし'), add('--owner', 'asonas', '--area', 'work', '--kind', 'habit', '習慣'),
                owned('提案', env: AGENT), owned('未分類', area: 'personal')]
    run_yk('set', excluded.last, 'area=work', 'status=done')
    sync
    creates = operation_calls.select { |c| c[0] == 'create' }
    assert_equal 2, creates.size
    c = creates.find { |r| r[2] == '仕事の作業' }
    assert_equal ['create', '仕事', '仕事の作業', "一行目\n二行目\n三行目\n四行目\n五行目\n\nobsidian://open?vault=asonas&file=yarukoto/#{work}", '2026-12-24'], c
    assert_equal '個人', creates.find { |r| r[2] == '個人の作業' }[1]
    [work, personal].each { |id| assert_match(/\AM\d+\z/, item(id).first['things_id']) }
    excluded.each { |id| refute item(id).first.key?('things_id') }
    assert JSON.parse(run_yk('ls', '--json').first).find { |r| r['id'] == work }['things_id']
    sync
    assert_equal 2, operation_calls.count { |c| c[0] == 'create' }
  end

  def test_things_completion_and_cancellation_are_recorded_as_asonas_without_notification
    claim('work')
    done, = linked(state: 'completed')
    dropped, = linked(state: 'canceled')
    before = sends
    sync(env: AGENT)
    assert_equal 'done', item(done).first['status']
    assert_match(/^- .* asonas: Things で完了$/, item(done).last)
    assert_equal 'dropped', item(dropped).first['status']
    assert_includes item(dropped).last, 'asonas: Things で取り消し'
    assert_equal before, sends
    text = item(done).last
    sync
    assert_equal text, item(done).last
  end

  def test_local_finished_statuses_complete_or_cancel_things_and_leave_closed_things_alone
    claim('work')
    _, complete = linked(status: 'done')
    _, cancel = linked(status: 'dropped')
    _, closed = linked(status: 'done', state: 'canceled')
    sync
    assert_equal 'completed', remote_row(complete)[0]
    assert_equal 'canceled', remote_row(cancel)[0]
    assert_equal 'canceled', remote_row(closed)[0]
    assert_equal 1, operation_calls.count { |c| c[0] == 'complete' }
    assert_equal 1, operation_calls.count { |c| c[0] == 'cancel' }
  end

  def test_sync_limits_areas_to_this_machine_and_requires_a_responsibility
    _, err, code = run_yk('things-sync')
    assert_equal 1, code
    assert_includes err, 'this machine runs no area'
    claim('work')
    work = owned
    personal = owned('個人', area: 'personal')
    unsorted = add('--owner', 'asonas', '未分類')
    assert_equal 1, run_yk('things-sync', '--area', 'personal')[2]
    refute File.exist?(@mcp_log)
    sync('--area', 'work')
    assert item(work).first['things_id']
    [personal, unsorted].each { |id| refute item(id).first.key?('things_id') }
    assert_equal 1, operation_calls.count { |c| c[0] == 'create' }
  end

  def test_dry_run_changes_neither_store_nor_things_and_only_reads
    claim('work')
    owned
    id, = linked
    run_yk('set', id, 'title=変更')
    linked(status: 'done')
    linked(status: 'dropped')
    linked(state: 'completed')
    before = Dir.glob(File.join(@store, '*')).to_h { |p| [p, File.binread(p)] }
    things = File.read(@mcp_data)
    out, = sync('--dry-run')
    %w[create update complete cancel].each { |op| assert_includes out, "would #{op}" }
    assert_includes out, 'would set done'
    assert_equal before, Dir.glob(File.join(@store, '*')).to_h { |p| [p, File.binread(p)] }
    assert_equal things, File.read(@mcp_data)
    assert_empty mcp_calls('CreateOrUpdateItems')
  end

  def test_missing_things_warns_without_changing_the_item
    claim('work')
    id = owned
    run_yk('set', id, 'things_id=deleted')
    before = item(id).last
    _, err = sync
    assert_includes err, "yarukoto: warning: #{id}: Things to do deleted not found"
    assert_equal before, item(id).last
  end

  def test_custom_area_names_and_unreadable_items
    claim('work')
    path = File.join(@store, 'yarukoto-config.md')
    File.write(path, YAML.dump(config.merge('things_areas' => { 'work' => '勤務先' })) + "---\n")
    owned
    File.write(File.join(@store, 'yk-broken.md'), 'broken')
    _, err = sync
    assert_includes err, 'skipped unreadable item yk-broken.md'
    assert_equal '勤務先', operation_calls.first[1]
  end

  def test_sync_lock_skips_a_second_run_without_contacting_things
    claim('work')
    owned
    File.open(File.join(@env['YARUKOTO_STATE'], 'things-sync.lock'), 'w') do |f|
      f.flock(File::LOCK_EX)
      _, err = sync
      assert_includes err, 'yarukoto: things-sync is already running'
      refute File.exist?(@mcp_log)
    end
  end

  def test_area_filter_leaves_other_owned_areas_and_linked_proposals_untouched
    claim('work', 'personal')
    work = owned
    personal = owned('個人', area: 'personal')
    proposal, tid = linked(status: 'proposed', state: 'completed')
    before = item(proposal).last
    sync('--area', 'work')
    assert item(work).first['things_id']
    refute item(personal).first.key?('things_id')
    assert_equal before, item(proposal).last
    refute operation_calls.any? { |c| c[1] == tid }
  end

  def test_waiting_and_doing_tasks_are_created_and_terminal_statuses_without_ids_are_not
    claim('work')
    ids = %w[waiting doing done dropped].to_h do |status|
      id = owned(status)
      assert_equal 0, run_yk('set', id, "status=#{status}")[2]
      [status, id]
    end
    sync
    %w[waiting doing].each { |s| assert item(ids[s]).first['things_id'] }
    %w[done dropped].each { |s| refute item(ids[s]).first.key?('things_id') }
    assert_equal 2, operation_calls.count { |c| c[0] == 'create' }
  end
end
