# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'open3'
require 'yaml'
require 'date'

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
    @env = {
      'PATH' => "#{bin}:#{ENV.fetch('PATH')}", 'FAKE_HC_LOG' => @log,
      'YARUKOTO_DIR' => @store, 'YARUKOTO_STATE' => File.join(@root, 'state'),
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
end
