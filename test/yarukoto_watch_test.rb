# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'open3'
require_relative '../skills/yarukoto/scripts/yarukoto'

class YarukotoWatchTest < Minitest::Test
  SCRIPT = File.expand_path('../skills/yarukoto/scripts/yarukoto.rb', __dir__)
  GH = 'https://github.com/acme/widget/issues/42'
  JIRA = 'https://example.atlassian.net/browse/TEST-12'
  SLACK = 'https://example.slack.com/archives/C123/p1796197320803799'
  ESA = 'https://example.esa.io/posts/1'

  def setup
    @root = Dir.mktmpdir('yarukoto-watch-')
    @store = File.join(@root, 'store')
    @state = File.join(@root, 'state')
    @bin = File.join(@root, 'bin')
    [@store, @state, @bin].each { |p| FileUtils.mkdir_p(p) }
    @env = { 'YARUKOTO_DIR' => @store, 'YARUKOTO_STATE' => @state, 'VAULT_HOST' => 'test',
             'YARUKOTO_NOW' => '2026-12-03T10:00:00+09:00', 'CLAUDECODE' => nil,
             'HC_TERMINAL_ID' => nil, 'PATH' => "#{@bin}:#{ENV.fetch('PATH')}",
             'YARUKOTO_CLAUDE' => File.join(@bin, 'claude'), 'FAKE_ROOT' => @root }
    ENV.each_key { |k| @env[k] = nil if k.start_with?('CODEX_') }
    fake('gh', <<~'RUBY')
      File.open(File.join(ENV.fetch('FAKE_ROOT'), 'calls'), 'a') { |f| f.puts 'gh' }
      abort 'failed' if ENV['GH_FAIL']
      puts File.read(File.join(ENV.fetch('FAKE_ROOT'), 'gh.json'))
    RUBY
    fake('claude', <<~'RUBY')
      root = ENV.fetch('FAKE_ROOT')
      File.open(File.join(root, 'calls'), 'a') { |f| f.puts 'claude' }
      abort 'failed' if ENV['CLAUDE_FAIL']
      puts JSON.generate(type: 'user', message: {content: [{type: 'tool_result', content: 'data'}]}) unless ENV['NO_TOOL']
      puts JSON.generate(type: 'result', result: File.read(File.join(root, 'claude.json')))
    RUBY
    fake('hc', <<~'RUBY')
      File.open(File.join(ENV.fetch('FAKE_ROOT'), 'hc'), 'a') { |f| f.puts ARGV.join(' ') }
      puts JSON.generate(terminals: [{address: 'parent'}])
    RUBY
    File.write(File.join(@store, 'yarukoto-config.md'), YAML.dump('oyakata_hosts' => { 'work' => 'test' }) + "---\n")
    github
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def fake(name, body)
    path = File.join(@bin, name)
    File.write(path, "#!#{RbConfig.ruby}\nrequire 'json'\n" + body)
    FileUtils.chmod(0o755, path)
  end

  def run_yk(*args, env: {})
    out, err, status = Open3.capture3(@env.merge(env), RbConfig.ruby, SCRIPT, *args)
    assert_equal 0, status.exitstatus, err
    [out, err]
  end

  def create(*urls, status: 'proposed')
    id = "yk-20261203-100000-test-#{Dir.glob(File.join(@store, 'yk-*')).size}"
    data = { 'id' => id, 'kind' => 'task', 'area' => 'work', 'title' => '待つ', 'from' => 'agent', 'status' => status, 'watch' => urls }
    File.write(File.join(@store, "#{id}.md"), Yarukoto.render(data, "\n## やりとり\n"))
    id
  end

  def text(id)
    File.read(File.join(@store, "#{id}.md"))
  end

  def state
    File.read(File.join(@state, 'watch.json'))
  end

  def calls
    path = File.join(@root, 'calls')
    File.exist?(path) ? File.readlines(path, chomp: true) : []
  end

  def github(count: 0, updated: '2026-12-03T00:00:00Z', state: 'OPEN', **extra)
    data = { state: state, updatedAt: updated, comments: Array.new(count) { {author: {login: 'alice'}} }, labels: [], assignees: [] }.merge(extra)
    File.write(File.join(@root, 'gh.json'), JSON.generate(data))
  end

  def remote(rows)
    File.write(File.join(@root, 'claude.json'), JSON.generate(rows))
  end

  def subscriptions
    Yarukoto.parse(File.read(File.join(@store, 'yarukoto-subscriptions.md')))
  end

  def test_esa_classification_and_changes
    expected = {kind: 'esa', teamName: 'example', postNumber: 1, name: 'esa example/1'}
    [ESA, "#{ESA}/", "#{ESA}?a#b"].each { |url| assert_equal expected, Yarukoto.watch_target(url) }
    ["#{ESA}/edit", 'https://esa.io/posts/1', 'https://example.esa.io/posts/x'].each { |url| assert_nil Yarukoto.watch_target(url) }
    id = create(ESA)
    row = {url: ESA, comments_count: 0, revision_number: 1, updated_at: '2026-12-03T00:00:00Z', last_comment_author: 'alice'}
    remote([row])
    run_yk('watch')
    refute_includes text(id), ' watch:'
    row[:comments_count] = '1'
    remote([row])
    run_yk('watch')
    assert_includes text(id), 'esa example/1 に alice がコメント（0→1）'
    row[:updated_at] = '2026-12-03T01:00:00Z'
    remote([row])
    run_yk('watch')
    assert_equal 1, text(id).scan('esa example/1 が更新').size
    row.merge!(comments_count: 2, updated_at: '2026-12-03T02:00:00Z')
    remote([row])
    run_yk('watch')
    assert_equal 1, text(id).scan('esa example/1 が更新').size
    assert_includes text(id), 'コメント（1→2）'
    saved = state
    original = text(id)
    [nil, '', '取得不能'].each do |value|
      remote([row.merge(comments_count: value)])
      run_yk('watch')
      assert_equal saved, state
      assert_equal original, text(id)
    end
    remote([{url: ESA, error: 'failed'}])
    run_yk('watch')
    assert_equal saved, state
    [nil, '', '取得不能'].each do |value|
      assert_empty Yarukoto.watch_changes(expected, row.transform_keys(&:to_s),
                                         row.merge(revision_number: value, updated_at: value).transform_keys(&:to_s))
    end
    remote([row.merge(revision_number: '2')])
    run_yk('watch')
    assert_equal 2, text(id).scan('esa example/1 が更新').size
  end

  def test_subscription_commands
    run_yk('watch', '--subscribe', ESA, ESA, '--from', 'asonas')
    rows, = subscriptions
    assert_equal 1, rows['subscriptions'].size
    assert_equal 'work', rows['subscriptions'][0]['area']
    assert_equal 'asonas', rows['subscriptions'][0]['from']
    assert_match(/\A\d{4}-.*T/, rows['subscriptions'][0]['added'])
    run_yk('watch', '--subscribe', ESA, '--area', 'personal')
    assert_equal rows, subscriptions.first
    run_yk('watch', '--subscribe', GH, '--area', 'personal', '--from', 'muse', env: {'CLAUDECODE' => '1'})
    assert_equal 'agent', subscriptions.first['subscriptions'][1]['from']
    out, = run_yk('watch', '--subscriptions', '--json')
    assert_equal subscriptions.first['subscriptions'], JSON.parse(out)
    out, = run_yk('watch', '--subscriptions')
    assert_includes out, "#{ESA}\twork\tasonas\t"
    [['--subscribe', 'https://example.com/x'], ['--subscribe', JIRA, '--area', 'bad'],
     ['--subscribe', JIRA]].each do |args|
      _, _, status = Open3.capture3(@env.merge('VAULT_HOST' => 'other'), RbConfig.ruby, SCRIPT, 'watch', *args)
      refute status.success?
    end
    path = File.join(@store, 'yarukoto-subscriptions.md')
    File.open(path, 'a') { |f| f.puts '- old history' }
    run_yk('watch', '--unsubscribe', ESA)
    assert_equal [GH], subscriptions.first['subscriptions'].map { |s| s['url'] }
    assert_includes subscriptions.last, '- old history'
    _, err = run_yk('watch', '--unsubscribe', ESA)
    assert_includes err, 'no subscription'
    run_yk('watch', '--unsubscribe', GH)
    out, = run_yk('watch', '--subscriptions', '--json')
    assert_equal [], JSON.parse(out)
    assert_includes subscriptions.last, '- old history'
  end

  def test_subscription_watch_shared_items_areas_and_dry_run
    run_yk('watch', '--subscribe', GH)
    run_yk('watch', '--subscribe', ESA, '--area', 'personal')
    run_yk('watch')
    assert_equal ['gh'], calls
    original = File.read(File.join(@store, 'yarukoto-subscriptions.md'))
    saved = state
    FileUtils.rm_f(File.join(@root, 'hc'))
    github(count: 1)
    out, = run_yk('watch', '--dry-run')
    assert_includes out, "subscription #{GH} widget#42"
    assert_equal saved, state
    assert_equal original, File.read(File.join(@store, 'yarukoto-subscriptions.md'))
    refute File.exist?(File.join(@root, 'hc'))
    run_yk('watch')
    assert_includes subscriptions.last, "watch: #{GH} widget#42 に alice がコメント（0→1）"
    assert_includes File.read(File.join(@root, 'hc')), "send parent [yarukoto] subscription #{GH}"
    id = create(GH)
    github(count: 2)
    run_yk('watch')
    assert_equal 1, text(id).scan('コメント（1→2）').size
    assert_equal 1, subscriptions.last.scan('コメント（1→2）').size
    assert_equal %w[gh gh gh gh], calls
  end

  def test_subscription_read_and_send_failures
    create(GH)
    path = File.join(@store, 'yarukoto-subscriptions.md')
    File.write(path, 'broken')
    _, err = run_yk('watch')
    assert_includes err, 'frontmatter'
    assert_equal ['gh'], calls
    File.unlink(path)
    run_yk('watch', '--subscribe', GH)
    saved = state
    github(count: 1)
    fake('hc', "abort 'failed'\n")
    _, err = run_yk('watch')
    assert_includes err, 'not notified'
    refute_equal saved, state
    run_yk('watch')
    assert_equal 1, subscriptions.last.scan('コメント（0→1）').size
  end

  def test_watch_field_commands_and_yaml
    out, = run_yk('add', '--area', 'work', '--watch', GH, '--watch', JIRA, '待つ')
    id = out[/^id: (\S+)/, 1]
    assert_equal [GH, JIRA], Yarukoto.parse(text(id)).first['watch']
    assert_includes text(id), "watch:\n- #{GH}\n"
    run_yk('set', id, "watch=#{SLACK}")
    run_yk('watch', '--add', id, SLACK, GH, GH)
    assert_equal [SLACK, GH], Yarukoto.parse(text(id)).first['watch']
    run_yk('set', id, 'watch=')
    refute Yarukoto.parse(text(id)).first.key?('watch')
    _, _, status = Open3.capture3(@env, RbConfig.ruby, SCRIPT, 'watch', '--add', id, 'file:///tmp/x')
    refute status.success?
  end

  def test_first_seen_changes_shared_url_and_nudge
    ids = [create(GH), create(GH)]
    run_yk('watch')
    assert_equal ['gh'], calls
    ids.each { |id| refute_includes text(id), 'watch:' + ' widget' }
    FileUtils.rm_f(File.join(@root, 'hc'))
    github(count: 1)
    run_yk('watch', env: { 'CLAUDECODE' => '1' })
    ids.each do |id|
      assert_includes text(id), 'watch: widget#42 に alice がコメント（0→1）'
      assert_equal 'proposed', Yarukoto.parse(text(id)).first['status']
    end
    assert_includes File.read(File.join(@root, 'hc')), 'send parent [yarukoto] note'
    before = ids.map { |id| text(id) }
    run_yk('watch')
    assert_equal before, ids.map { |id| text(id) }
    refute_includes calls, 'claude'
  end

  def test_updated_only_and_github_failure_recovery
    id = create(GH)
    run_yk('watch')
    original = text(id)
    github(updated: '2026-12-03T01:00:00Z')
    run_yk('watch')
    assert_equal original, text(id)
    saved = state
    github(count: 2)
    _, err = run_yk('watch', env: { 'GH_FAIL' => '1' })
    assert_includes err, 'gh failed'
    assert_equal saved, state
    assert_includes File.read(File.join(@state, 'watch.log')), 'gh failed'
    github(updated: '2026-12-03T01:00:00Z')
    run_yk('watch')
    assert_equal original, text(id)
  end

  def test_claude_batches_and_validates_each_url
    id = create(JIRA, SLACK)
    jira = {url: JIRA, kind: 'jira', status: '作業中', updated: 'one', comment_count: 2, last_comment_author: 'a'}
    slack = {url: SLACK, kind: 'slack', reply_count: 2, latest_reply_ts: '1', latest_reply_author: 'b'}
    remote([jira, slack])
    run_yk('watch')
    assert_equal ['claude'], calls
    saved = state
    original = text(id)
    remote([jira.merge(status: '完了'), slack.merge(reply_count: 3)])
    [{ 'NO_TOOL' => '1' }, { 'CLAUDE_FAIL' => '1' }].each do |env|
      run_yk('watch', env: env)
      assert_equal saved, state
      assert_equal original, text(id)
    end
    remote([{url: JIRA, error: 'bad'}])
    run_yk('watch')
    assert_equal saved, state
    remote([jira.merge(status: '完了'), slack.merge(reply_count: 3)])
    run_yk('watch')
    assert_includes text(id), 'TEST-12 が 作業中 → 完了'
    assert_includes text(id), 'Slack スレッド C123/1796197320.803799 に b が返信（返信 2→3）'
    assert_equal 5, Dir.glob(File.join(@state, 'watch-logs', '*.jsonl')).size
  end

  def test_slack_only_notifies_for_reply_count_or_valid_timestamp_changes
    id = create(SLACK)
    slack = {url: SLACK, kind: 'slack', reply_count: 15, latest_reply_ts: '', latest_reply_author: 'b'}
    remote([slack])
    run_yk('watch')
    original = text(id)
    refute_includes original, '返信'
    ['取得不能: concise形式の出力にtsが含まれない', '', '1796197320.803799',
     nil, '1', '1796197320.803799'].each do |ts|
      remote([slack.merge(latest_reply_ts: ts)])
      run_yk('watch')
      assert_equal original, text(id)
      snapshot = JSON.parse(state).fetch(SLACK).fetch('snapshot')
      if ts.nil?
        assert_nil snapshot['latest_reply_ts']
      else
        assert_equal ts, snapshot['latest_reply_ts']
      end
    end
    remote([slack.merge(latest_reply_ts: '1796197321.803799')])
    run_yk('watch')
    assert_includes text(id), 'b が返信（返信 15→15）'
    assert_equal 1, text(id).scan('返信 15→15').size
  end

  def test_hours_areas_closed_items_and_anytime
    create(GH, JIRA)
    %w[2026-12-05T10:00:00+09:00 2026-12-03T08:59:00+09:00 2026-12-03T20:01:00+09:00].each do |time|
      run_yk('watch', env: { 'YARUKOTO_NOW' => time })
    end
    run_yk('watch', env: { 'VAULT_HOST' => 'other' })
    run_yk('watch', '--area', 'personal')
    assert_empty calls
    remote([{url: JIRA, status: 'todo', updated: 'one'}])
    run_yk('watch', '--anytime', env: { 'YARUKOTO_NOW' => '2026-12-05T10:00:00+09:00' })
    assert_equal %w[gh claude], calls
    FileUtils.rm_f(File.join(@root, 'calls'))
    Dir.glob(File.join(@store, 'yk-*')).each { |path| FileUtils.rm_f(path) }
    create(GH, status: 'done')
    create(JIRA, status: 'dropped')
    run_yk('watch')
    assert_empty calls
  end

  def test_dry_run_first_and_changes
    id = create(GH)
    original = text(id)
    out, = run_yk('watch', '--dry-run')
    assert_includes out, 'first seen'
    refute File.exist?(File.join(@state, 'watch.json'))
    run_yk('watch')
    saved = state
    FileUtils.rm_f(File.join(@root, 'hc'))
    github(count: 3)
    out, = run_yk('watch', '--dry-run')
    assert_includes out, "#{id} widget#42"
    assert_equal saved, state
    assert_equal original, text(id)
    refute File.exist?(File.join(@root, 'hc'))
  end

  def test_classification_and_plist
    assert_equal '42', Yarukoto.watch_target("#{GH}?a=1#x")[:number]
    assert_equal 'TEST-12', Yarukoto.watch_target('https://example.atlassian.net/jira/software?selectedIssue=TEST-12')[:key]
    assert_equal '2.345678', Yarukoto.watch_target("#{SLACK}?thread_ts=2.345678")[:message_ts]
    assert_nil Yarukoto.watch_target('https://example.com/x')
    out, = run_yk('watch', '--plist')
    lint, err, status = Open3.capture3('plutil', '-lint', '-', stdin_data: out)
    assert status.success?, lint + err
    entries = out.scan(/<key>Weekday<\/key><integer>(\d)<\/integer><key>Hour<\/key><integer>(\d+)<\/integer><key>Minute<\/key><integer>(\d+)<\/integer>/).map { |v| v.map(&:to_i) }
    expected = (1..5).flat_map { |d| ((9..19).flat_map { |h| [0, 30].map { |m| [d, h, m] } } + [[d, 20, 0]]) }
    assert_equal expected, entries
  end

  def test_claude_missing_null_and_error_entries_preserve_previous_values
    id = create(JIRA, SLACK)
    jira = {url: JIRA, status: 'todo', updated: 'one'}
    slack = {url: SLACK, reply_count: 0}
    remote([jira, slack])
    run_yk('watch')
    saved = JSON.parse(state)
    original = text(id)
    [[], [{url: JIRA, status: nil, updated: 'two'}, {url: SLACK, reply_count: nil}],
     [{url: JIRA, error: 'no access'}, {url: SLACK, error: 'no access'}]].each do |rows|
      remote(rows)
      run_yk('watch')
      assert_equal saved, JSON.parse(state)
      assert_equal original, text(id)
    end
  end

  def test_pr_state_reviews_labels_and_assignees
    url = 'https://github.com/acme/widget/pull/42'
    id = create(url)
    github(reviewDecision: '', reviews: [])
    run_yk('watch')
    github(state: 'MERGED', reviewDecision: 'APPROVED', reviews: [{author: {login: 'bob'}, state: 'APPROVED'}],
           labels: [{name: 'ready'}], assignees: [{login: 'carol'}])
    run_yk('watch')
    assert_includes text(id), 'widget#42 が MERGED'
    assert_includes text(id), 'reviewDecision が APPROVED'
    assert_includes text(id), 'bob がレビュー（APPROVED）'
    assert_includes text(id), 'ラベル追加: ready'
    assert_includes text(id), '担当者追加: carol'
    assert_equal 1, text(id).lines.grep(/ watch:/).size
  end

  def test_jira_updated_only_is_not_lost
    id = create(JIRA)
    row = {url: JIRA, status: 'todo', updated: 'one', comment_count: 1, last_comment_author: 'a'}
    remote([row])
    run_yk('watch')
    remote([row.merge(updated: 'two')])
    run_yk('watch')
    assert_includes text(id), 'TEST-12 が更新'
    remote([row.merge(updated: 'three', comment_count: 2)])
    run_yk('watch')
    assert_includes text(id), 'TEST-12 に a がコメント（1→2）'
  end

  def test_watch_lock_is_nonblocking_and_twenty_oclock_is_included
    create(GH)
    File.open(File.join(@state, 'watch.lock'), 'w') do |lock|
      lock.flock(File::LOCK_EX)
      _, err = run_yk('watch')
      assert_includes err, 'already running'
      assert_empty calls
    end
    run_yk('watch', env: { 'YARUKOTO_NOW' => '2026-12-03T20:00:59+09:00' })
    assert_equal ['gh'], calls
  end

  def test_note_failure_keeps_previous_snapshot
    id = create(GH)
    run_yk('watch')
    saved = state
    github(count: 1)
    fake('gh', <<~'RUBY')
      root = ENV.fetch('FAKE_ROOT')
      Dir.glob(File.join(root, 'store', 'yk-*.md')).each { |path| File.unlink(path) }
      puts File.read(File.join(root, 'gh.json'))
    RUBY
    _, err = run_yk('watch')
    assert_includes err, "no such item: #{id}"
    assert_equal saved, state
  end
end
