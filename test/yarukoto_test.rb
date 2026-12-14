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

# Runs the yarukoto entry script against a temporary store and a fake hc.
class YarukotoTest < Minitest::Test
  SCRIPT = File.expand_path('../skills/yarukoto/scripts/yarukoto', __dir__)

  def setup
    @root = Dir.mktmpdir('yarukoto-')
    @store = File.join(@root, 'store')
    @log = File.join(@root, 'hc.log')
    bin = File.join(@root, 'bin')
    FileUtils.mkdir_p(bin)
    File.write(File.join(bin, 'hc'), <<~SH)
      #!/bin/bash
      printf '%s\\0' "$@" >> "$FAKE_HC_LOG"; printf '\\n' >> "$FAKE_HC_LOG"
      case "$1" in
        ls) if [ -n "${FAKE_HC_LS:-}" ]; then printf '%s\\n' "$FAKE_HC_LS"; else echo '{"terminals":[]}'; fi ;;
        get) if [ -n "${FAKE_HC_LABELS:-}" ]; then printf '{"labels":%s}\\n' "$FAKE_HC_LABELS"; else echo '{"labels":{}}'; fi ;;
        send) [ -z "${FAKE_HC_SEND_FAIL:-}" ] || exit 1; echo '{}' ;;
      esac
    SH
    FileUtils.chmod(0o755, File.join(bin, 'hc'))
    File.write(File.join(bin, 'claude'), "#!/bin/sh\nexit 99\n")
    FileUtils.chmod(0o755, File.join(bin, 'claude'))
    @osa_log = File.join(@root, 'osa.log')
    @things = File.join(@root, 'things')
    FileUtils.mkdir_p(@things)
    File.write(File.join(bin, 'osascript'), "#!#{RbConfig.ruby}\n" + <<~'RUBY')
      script = STDIN.read
      abort 'expected -' unless ARGV.shift == '-'
      File.open(ENV.fetch('FAKE_OSA_LOG'), 'ab') { |f| f.write(ARGV.join("\0") + "\0\x1e") }
      op, *args = ARGV
      abort 'fake failure' if ENV['FAKE_OSA_FAIL'] == op
      dir = ENV.fetch('FAKE_THINGS')
      if op == 'create'
        File.write(ENV.fetch('FAKE_OSA_SCRIPT'), script)
        id = "T#{Dir.children(dir).size + 1}"
        area, title, notes, due = args
        File.write(File.join(dir, id), ['open', title, due, area].join("\t"))
        puts id
      else
        path = File.join(dir, args[0])
        if !File.exist?(path)
          puts 'missing'
          exit
        end
        row = File.read(path).split("\t", -1)
        case op
        when 'status' then puts row.first(3).join("\t")
        when 'update' then row[1, 2] = args[1, 2]
        when 'complete' then row[0] = 'completed'
        when 'cancel' then row[0] = 'canceled'
        else abort 'unknown operation'
        end
        File.write(path, row.join("\t")) unless op == 'status'
      end
    RUBY
    FileUtils.chmod(0o755, File.join(bin, 'osascript'))
    @env = {
      'PATH' => "#{bin}:#{ENV.fetch('PATH')}", 'FAKE_HC_LOG' => @log,
      'FAKE_OSA_LOG' => @osa_log, 'FAKE_THINGS' => @things,
      'FAKE_OSA_SCRIPT' => File.join(@root, 'create.applescript'),
      'YARUKOTO_DIR' => @store, 'YARUKOTO_STATE' => File.join(@root, 'state'),
      'YARUKOTO_CLAUDE' => File.join(bin, 'claude'),
      'CLAUDECODE' => nil, 'HC_TERMINAL_ID' => nil, 'VAULT_HOST' => 'test-mac'
    }
    ENV.each_key { |k| @env[k] = nil if k.start_with?('CODEX_') }
  end

  def teardown
    FileUtils.remove_entry(@root)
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
    File.exist?(@log) ? File.read(@log).split("\n").map { |l| l.split("\0") }.select { |a| a.first == 'send' } : []
  end

  AGENT = { 'CLAUDECODE' => '1' }.freeze
  ONE_PARENT = { 'FAKE_HC_LS' => '{"terminals":[{"address":"p1"}]}' }.freeze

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
    FileUtils.rm_f(@osa_log)
    assert_equal 0, run_yk('things-sync')[2]
    refute File.exist?(@osa_log)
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
  LABELLED = { 'HC_TERMINAL_ID' => 'p1', 'FAKE_HC_LABELS' => '{"oyakata.parent":"1"}' }.freeze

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

  def test_items_for_a_parent_on_another_machine_are_not_sent_to_this_one
    run_yk('parent', '--claim', '--area', 'personal', env: SERVER)
    _, err, code = run_yk('add', 'Think about the talk', env: ONE_PARENT)
    assert_equal 0, code
    assert_match(/personal parent runs on home-server/, err)
    assert_empty sends
    add('--area', 'work', 'Fix invoices', env: ONE_PARENT)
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
    _, err, code = run_yk('add', '--from', 'oyakata', 'x', env: AGENT.merge('HC_TERMINAL_ID' => 't5'))
    refute_equal 0, code
    assert_match(/only the oyakata parent/, err)

    parent = AGENT.merge('HC_TERMINAL_ID' => 'p1', 'FAKE_HC_LABELS' => '{"oyakata.parent":"1"}').merge(ONE_PARENT)
    _, err, code = run_yk('add', '--from', 'oyakata', 'x', env: parent)
    refute_equal 0, code, 'a labelled terminal is not the parent until a machine is set'
    assert_match(/parent machine/, err)

    assert_equal 0, run_yk('parent', '--claim', '--area', 'personal')[2]
    id = add('--from', 'oyakata', 'Split the request', env: parent)
    assert_equal %w[oyakata todo p1], item(id).first.values_at('from', 'status', 'terminal')
    assert_empty sends, 'oyakata does not notify itself'
    run_yk('set', add('x', env: AGENT), 'status=todo', env: parent).then { |_, e, c| assert_equal 0, c, e }
  end

  def test_the_parent_gets_one_line_without_the_item_text
    id = add('--body', 'SECRET-BODY', 'SECRET-TITLE', env: ONE_PARENT)
    assert_equal [['send', 'p1', "[yarukoto] new #{id} kind=task status=todo from=asonas"]], sends
    run_yk('note', id, 'SECRET-NOTE', env: ONE_PARENT)
    assert_equal ['send', 'p1', "[yarukoto] note #{id} kind=task status=todo from=asonas"], sends.last
    refute_match(/SECRET/, File.read(@log))
  end

  def test_items_are_kept_when_the_parent_cannot_be_notified
    ['{"terminals":[]}', '{"terminals":[{"address":"p1"},{"address":"p2"}]}'].each do |ls|
      out, _, code = run_yk('add', 'x', env: { 'FAKE_HC_LS' => ls })
      assert_equal 0, code
      assert File.exist?(File.join(@store, "#{out[/^id: (\S+)/, 1]}.md"))
    end
    out, err, code = run_yk('add', 'y', env: ONE_PARENT.merge('FAKE_HC_SEND_FAIL' => '1'))
    assert_equal 0, code
    assert_match(/hc send failed/, err)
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

  def osa_calls
    File.exist?(@osa_log) ? File.read(@osa_log).split("\x1e").map { |s| s.split("\0", -1)[0...-1] } : []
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

  def linked(state: 'open', status: 'todo', title: '本人の作業', due: '')
    id = owned(title)
    tid = "T#{Dir.children(@things).size + 1}"
    File.write(File.join(@things, tid), [state, title, due, '仕事'].join("\t"))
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
    creates = osa_calls.select { |c| c[0] == 'create' }
    assert_equal 2, creates.size
    c = creates.find { |r| r[2] == '仕事の作業' }
    assert_equal ['create', '仕事', '仕事の作業', "一行目\n二行目\n三行目\n四行目\n五行目\n\nobsidian://open?vault=asonas&file=yarukoto/#{work}", '2026-12-24'], c
    assert_equal '個人', creates.find { |r| r[2] == '個人の作業' }[1]
    [work, personal].each { |id| assert_match(/\AT\d+\z/, item(id).first['things_id']) }
    excluded.each { |id| refute item(id).first.key?('things_id') }
    assert JSON.parse(run_yk('ls', '--json').first).find { |r| r['id'] == work }['things_id']
    sync
    assert_equal 2, osa_calls.count { |c| c[0] == 'create' }
  end

  def test_sync_assigns_the_area_after_creating_a_to_do
    claim('work')
    owned
    sync
    assert_equal 'create', osa_calls.first[0]
    assert_includes File.read(@env.fetch('FAKE_OSA_SCRIPT')), 'set area of t to area'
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
    assert_equal 'completed', File.read(File.join(@things, complete)).split("\t")[0]
    assert_equal 'canceled', File.read(File.join(@things, cancel)).split("\t")[0]
    assert_equal 'canceled', File.read(File.join(@things, closed)).split("\t")[0]
    assert_equal 1, osa_calls.count { |c| c[0] == 'complete' }
    assert_equal 1, osa_calls.count { |c| c[0] == 'cancel' }
  end

  def test_local_title_and_due_are_authoritative_including_clearing_due
    claim('work')
    id, tid = linked
    run_yk('set', id, 'title=変更した題名', 'due=2026-12-25')
    sync
    assert_equal ['open', '変更した題名', '2026-12-25', '仕事'], File.read(File.join(@things, tid)).split("\t", -1)
    run_yk('set', id, 'due=')
    sync
    assert_equal '', File.read(File.join(@things, tid)).split("\t", -1)[2]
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
    assert_empty osa_calls
    sync('--area', 'work')
    assert item(work).first['things_id']
    [personal, unsorted].each { |id| refute item(id).first.key?('things_id') }
    assert_equal 1, osa_calls.size
  end

  def test_dry_run_changes_neither_store_nor_things_and_calls_only_status
    claim('work')
    owned
    id, = linked
    run_yk('set', id, 'title=変更')
    linked(status: 'done')
    linked(status: 'dropped')
    linked(state: 'completed')
    before = Dir.glob(File.join(@store, '*')).to_h { |p| [p, File.binread(p)] }
    things = Dir.children(@things).to_h { |n| [n, File.binread(File.join(@things, n))] }
    out, = sync('--dry-run')
    %w[create update complete cancel].each { |op| assert_includes out, "would #{op}" }
    assert_includes out, 'would set done'
    assert_equal before, Dir.glob(File.join(@store, '*')).to_h { |p| [p, File.binread(p)] }
    assert_equal things, Dir.children(@things).to_h { |n| [n, File.binread(File.join(@things, n))] }
    assert osa_calls.all? { |c| c[0] == 'status' }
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
    assert_equal '勤務先', osa_calls.first[1]
  end

  def test_osascript_failures_warn_continue_and_exit_unsuccessfully
    claim('work')
    first = owned('失敗1')
    second = owned('失敗2')
    _, err, code = run_yk('things-sync', env: { 'FAKE_OSA_FAIL' => 'create' })
    assert_equal 1, code
    [first, second].each do |id|
      assert_includes err, "warning: #{id}: osascript create failed"
      refute item(id).first.key?('things_id')
    end
    assert_equal 2, osa_calls.size
  end

  def test_sync_lock_skips_a_second_run_without_contacting_things
    claim('work')
    owned
    File.open(File.join(@env['YARUKOTO_STATE'], 'things-sync.lock'), 'w') do |f|
      f.flock(File::LOCK_EX)
      _, err = sync
      assert_includes err, 'yarukoto: things-sync is already running'
      assert_empty osa_calls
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
    refute osa_calls.any? { |c| c[1] == tid }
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
    assert_equal 2, osa_calls.size
  end
end
