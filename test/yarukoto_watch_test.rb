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
             'YARUKOTO_RETRY_WAIT' => '0',
             'REX_BLOCK' => nil, 'MUSE_TASK_SELF' => nil, 'MUSE_TASK_STATE' => File.join(@root, 'muse'), 'PATH' => "#{@bin}:#{ENV.fetch('PATH')}",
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
      File.write(File.join(root, 'claude-args.json'), JSON.generate(ARGV))
      abort 'failed' if ENV['CLAUDE_FAIL']
      script = File.join(root, 'claude-script.json')
      if File.exist?(script)
        count = File.join(root, 'claude-count')
        turn = File.exist?(count) ? File.read(count).to_i : 0
        File.write(count, turn + 1)
        File.open(File.join(root, 'claude-prompts'), 'a') { |f| f.puts JSON.generate(ARGV[ARGV.index('-p') + 1]) }
        turns = JSON.parse(File.read(script))
        step = turns[[turn, turns.size - 1].min]
        abort 'failed' if step['fail']
        step['calls'].each_with_index do |(name, input, failed), i|
          puts JSON.generate(type: 'assistant', message: {content: [{type: 'tool_use', id: "t#{i}", name: name, input: input}]})
          result = {type: 'tool_result', tool_use_id: "t#{i}", content: '{}'}
          result[:is_error] = true if failed
          puts JSON.generate(type: 'user', message: {content: [result]})
        end
        puts JSON.generate(type: 'result', result: JSON.generate(step['rows']))
        exit
      end
      puts JSON.generate(type: 'user', message: {content: [{type: 'tool_result', content: 'data'}]}) unless ENV['NO_TOOL']
      # Reads every watched URL, as a working run does.
      targets = JSON.parse(ARGV[ARGV.index('-p') + 1][/^対象: (.*)$/, 1]).values.select { |t| t['kind'] }
      reads = targets.flat_map do |t|
        case t['kind']
        when 'jira' then %w[Atlassian_MCP__getJiraIssue Atlassian_MCP__listJiraIssueComments].map { |n| [n, {cloudId: t['cloudId'], issueIdOrKey: t['key']}] }
        when 'slack' then [['Slack__slack_read_thread', {channel_id: t['channel_id'], message_ts: t['message_ts']}]]
        when 'esa' then %w[esa__esa_get_post esa__esa_get_post_comments].map { |n| [n, {teamName: t['team'], postNumber: t['number'].to_i}] }
        end
      end
      (ENV['NO_TOOL'] ? [] : reads).each_with_index do |(name, input), i|
        puts JSON.generate(type: 'assistant', message: {content: [{type: 'tool_use', id: "t#{i}", name: "mcp__claude_ai_#{name}", input: input}]})
        puts JSON.generate(type: 'user', message: {content: [{type: 'tool_result', tool_use_id: "t#{i}", content: 'data'}]})
      end
      puts JSON.generate(type: 'result', result: File.read(File.join(root, 'claude.json')))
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

  LOAD = ['ToolSearch', { query: 'select:x' }].freeze

  def mail(query, failed: false)
    ['mcp__claude_ai_Gmail__search_threads', { query: query }, failed]
  end

  def calendar(query)
    ['mcp__claude_ai_Google_Calendar__search_events', { query: query }]
  end

  def slack_thread(channel_id, message_ts)
    ['mcp__claude_ai_Slack__slack_read_thread', { channel_id: channel_id, message_ts: message_ts }]
  end

  def jira(tool, key = 'TEST-12', failed: false)
    ["mcp__claude_ai_Atlassian_MCP__#{tool}", { cloudId: 'example.atlassian.net', issueIdOrKey: key }, failed]
  end

  def esa(tool, number = 1, team: 'example')
    ["mcp__claude_ai_esa__#{tool}", { teamName: team, postNumber: number }]
  end

  # One answer per claude run; the last one repeats.
  def claude_turns(*turns)
    %w[claude-count claude-prompts calls].each { |name| FileUtils.rm_f(File.join(@root, name)) }
    File.write(File.join(@root, 'claude-script.json'), JSON.generate(turns))
  end

  def turn(calls, rows)
    { calls: calls, rows: rows }
  end

  def prompts
    File.readlines(File.join(@root, 'claude-prompts')).map { |line| JSON.parse(line) }
  end

  def status(id)
    Yarukoto.parse(text(id)).first['status']
  end

  def log
    path = File.join(@state, 'watch.log')
    File.exist?(path) ? File.read(path) : ''
  end

  def subscriptions
    Yarukoto.parse(File.read(File.join(@store, 'yarukoto-subscriptions.md')))
  end

  def test_esa_subscription_uses_current_snapshot
    run_yk('watch', '--subscribe', ESA)
    remote([{url: ESA, revision: 1, comment_count: 0}])
    run_yk('watch')
    remote([{url: ESA, revision: 2, comment_count: 1}])
    run_yk('watch')
    assert_includes subscriptions.last, '記事が更新'
    assert_includes subscriptions.last, 'コメント（0→1）'
    assert_includes File.read(File.join(@root, 'muse', 'inbox')), "[yarukoto] subscription #{ESA}"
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
    FileUtils.rm_f(File.join(@root, 'muse', 'inbox'))
    github(count: 1)
    out, = run_yk('watch', '--dry-run')
    assert_includes out, "subscription #{GH} widget#42"
    assert_equal saved, state
    assert_equal original, File.read(File.join(@store, 'yarukoto-subscriptions.md'))
    refute File.exist?(File.join(@root, 'muse', 'inbox'))
    run_yk('watch')
    assert_includes subscriptions.last, "watch: #{GH} widget#42 に alice がコメント（0→1）"
    assert_includes File.read(File.join(@root, 'muse', 'inbox')), "[yarukoto] subscription #{GH}"
    id = create(GH)
    github(count: 2)
    run_yk('watch')
    assert_equal 1, text(id).scan('コメント（1→2）').size
    assert_equal 1, subscriptions.last.scan('コメント（1→2）').size
    assert_equal %w[gh gh gh gh], calls
  end

  def test_subscription_read_and_send_failures
    create(GH)
    due = sleeping('at' => '2026-12-03')
    path = File.join(@store, 'yarukoto-subscriptions.md')
    File.write(path, 'broken')
    _, err = run_yk('watch')
    assert_includes err, 'frontmatter'
    assert_equal ['gh'], calls
    assert_equal 'todo', Yarukoto.parse(text(due)).first['status']
    File.unlink(path)
    run_yk('watch', '--subscribe', GH)
    saved = state
    github(count: 1)
    fake('fail-muse', "abort 'failed'\n")
    _, err = run_yk('watch', env: {'YARUKOTO_MUSE_TASK' => File.join(@bin, 'fail-muse')})
    assert_includes err, 'not notified'
    refute_equal saved, state
    run_yk('watch')
    assert_equal 1, subscriptions.last.scan('コメント（0→1）').size
  end

  def sleeping(wake = {}, area: 'work', urls: [], **conditions)
    id = create(*urls, status: 'snoozed')
    data, body = Yarukoto.parse(text(id))
    data['area'] = area
    data['wake'] = { 'since' => '2026-12-02T10:00:00+09:00' }.merge(wake).merge(conditions)
    File.write(File.join(@store, "#{id}.md"), Yarukoto.render(data, body))
    id
  end

  def test_due_wake_is_atomic_notifies_once_and_does_not_call_claude
    id = sleeping('at' => '2026-12-03T10:00:00+09:00', 'mail' => 'results')
    run_yk('watch')
    data, = Yarukoto.parse(text(id))
    assert_equal 'todo', data['status']
    refute data.key?('wake')
    assert_includes text(id), 'watch: 寝かせ明け: 時刻 2026-12-03T10:00:00+09:00 を過ぎた'
    assert_empty calls
    sends = File.readlines(File.join(@root, 'muse', 'inbox'))
    assert_equal 1, sends.size
    assert_includes sends.first, 'status=todo from=watch'
    run_yk('watch')
    assert_equal sends, File.readlines(File.join(@root, 'muse', 'inbox'))
  end

  def test_future_and_local_midnight_wake_boundary
    id = sleeping('at' => '2026-12-04')
    before = text(id)
    run_yk('watch', '--anytime', env: { 'TZ' => 'Asia/Tokyo', 'YARUKOTO_NOW' => '2026-12-03T23:59:59+09:00' })
    assert_equal before, text(id)
    assert_empty calls
    run_yk('watch', '--anytime', env: { 'TZ' => 'Asia/Tokyo', 'YARUKOTO_NOW' => '2026-12-04T00:00:00+09:00' })
    assert_equal 'todo', Yarukoto.parse(text(id)).first['status']
    assert_empty calls
  end

  def test_remote_wake_batches_read_only_conditions_and_records_reason
    id = sleeping('mail' => 'from:@mymc.clinic', 'note' => '健診の結果が届いたら')
    other = sleeping('calendar' => '健診', 'slack' => SLACK, 'at' => '2027-03-14')
    claude_turns(turn([LOAD, mail('from:@mymc.clinic after:2026/12/02'), calendar('健診'), slack_thread('C123', '1796197320.803799')],
                    [{id: id, met: true, reason: "clinic 結果\n2026-12-03"}, {id: other, met: false}]))
    run_yk('watch')
    assert_equal ['claude'], calls
    assert_equal 'todo', Yarukoto.parse(text(id)).first['status']
    assert_equal 'snoozed', Yarukoto.parse(text(other)).first['status']
    assert_includes text(id), 'watch: 寝かせ明け: clinic 結果 2026-12-03'
    args = JSON.parse(File.read(File.join(@root, 'claude-args.json')))
    allowed = args[args.index('--allowedTools') + 1].split
    assert_equal %w[ToolSearch mcp__claude_ai_Gmail__search_threads mcp__claude_ai_Gmail__get_thread mcp__claude_ai_Google_Calendar__list_events mcp__claude_ai_Google_Calendar__search_events mcp__claude_ai_Slack__slack_read_thread mcp__claude_ai_Slack__slack_search_public_and_private], allowed
    prompt = args[args.index('-p') + 1]
    ['from:@mymc.clinic', '健診の結果が届いたら', 'since', '2026-12-02T10:00:00+09:00', '1796197320.803799', 'C123', @env['YARUKOTO_NOW']].each { |value| assert_includes prompt, value }
    assert_equal 'haiku', args[args.index('--model') + 1]
    assert_equal 'ToolSearch', args[args.index('--tools') + 1]
    %w[--disable-slash-commands --no-session-persistence].each { |flag| assert_includes args, flag }
    assert_equal 1, Dir.glob(File.join(@state, 'watch-logs', '*-wake.jsonl')).size
  end

  def test_failed_or_unproven_remote_wakes_leave_item_untouched
    id = sleeping('mail' => 'results')
    original = text(id)
    [[], [{id: id, met: false}], [{id: id, error: 'no access'}], [{id: id, met: true}],
     [{id: id, met: 'true', reason: 'x'}], [{id: id, met: true, reason: ' '}],
     [{id: id, met: true, reason: 'x', error: 'failed'}]].each do |rows|
      claude_turns(turn([LOAD, mail('results')], rows))
      run_yk('watch')
      assert_equal original, text(id)
    end
    File.unlink(File.join(@root, 'claude-script.json'))
    remote([{id: id, met: true, reason: 'received'}])
    [{ 'NO_TOOL' => '1' }, { 'CLAUDE_FAIL' => '1' }].each do |env|
      run_yk('watch', env: env)
      assert_equal original, text(id)
    end
    refute File.exist?(File.join(@root, 'muse', 'inbox'))
    assert_includes File.read(File.join(@state, 'watch.log')), 'no tool_result'
    assert_includes File.read(File.join(@state, 'watch.log')), 'claude failed'
  end

  def test_wake_retries_only_unconfirmed_items
    first = sleeping('mail' => 'invoice')
    second = sleeping('mail' => 'contract')
    rows = [{id: first, met: true, reason: 'received'}, {id: second, met: true, reason: 'signed'}]
    # The second run searches one item only, so its claim about the other is not taken.
    claude_turns(turn([], rows), turn([LOAD, mail('invoice')], rows), turn([LOAD, mail('contract')], rows))
    run_yk('watch')
    assert_equal %w[claude claude claude], calls
    assert_equal %w[todo todo], [status(first), status(second)]
    [first, second].each { |id| assert_equal 1, text(id).scan('寝かせ明け').size }
    assert_equal 2, File.readlines(File.join(@root, 'muse', 'inbox')).size
    assert_includes prompts[1], first
    refute_includes prompts[2], first
    assert_includes prompts[2], second
    assert_empty log
  end

  def test_wake_keeps_confirmed_results_when_later_runs_fail
    first = sleeping('mail' => 'invoice')
    quiet = sleeping('mail' => 'receipt')
    second = sleeping('mail' => 'contract')
    claude_turns(turn([LOAD, mail('invoice'), mail('receipt')], [{id: first, met: true, reason: 'received'}, {id: quiet, met: false}]), { fail: true })
    run_yk('watch')
    assert_equal 3, calls.size
    assert_equal %w[todo snoozed snoozed], [first, quiet, second].map { |id| status(id) }
    refute_includes prompts.last, quiet
    assert_equal 1, log.lines.size
    assert_includes log, "#{second}: claude failed"
  end

  def test_wake_rejects_results_without_a_search_of_the_condition
    id = sleeping('mail' => 'from:a@example.com')
    original = text(id)
    unproven = [[LOAD], [LOAD, mail('from:a@example.com', failed: true)], [LOAD, mail('from:b@example.com')],
                [LOAD, mail('from:a@example.com subject:x')], [LOAD, mail('from:a@example.com after:2026/12/03')],
                [LOAD, mail('')], [LOAD, calendar('from:a@example.com')],
                [LOAD, ['mcp__claude_ai_Gmail__get_thread', { threadId: 'from:a@example.com' }]]]
    unproven.product([{met: true, reason: 'received'}, {met: false}]).each do |used, row|
      FileUtils.rm_f(File.join(@state, 'watch.log'))
      claude_turns(turn(used, [row.merge(id: id)]))
      run_yk('watch')
      assert_equal 3, calls.size, used.inspect
      assert_equal original, text(id)
      assert_equal 1, log.lines.size
      assert_includes log, id
    end
    refute File.exist?(File.join(@root, 'muse', 'inbox'))
  end

  def test_wake_not_met_needs_every_condition_and_met_needs_one
    id = sleeping('mail' => 'results', 'calendar' => '健診')
    claude_turns(turn([LOAD, mail('results')], [{id: id, met: false}]))
    run_yk('watch')
    assert_equal 3, calls.size
    assert_equal 'snoozed', status(id)
    assert_includes log, id
    FileUtils.rm_f(File.join(@state, 'watch.log'))
    claude_turns(turn([LOAD, mail('results'), calendar('健診')], [{id: id, met: false}]))
    run_yk('watch')
    assert_equal ['claude'], calls
    assert_equal 'snoozed', status(id)
    assert_empty log
    claude_turns(turn([LOAD, mail('results')], [{id: id, met: true, reason: 'received'}]))
    run_yk('watch')
    assert_equal ['claude'], calls
    assert_equal 'todo', status(id)
  end

  def test_wake_matches_grouped_and_split_search_words
    search = 'mcp__claude_ai_Slack__slack_search_public_and_private'
    grouped = sleeping('mail' => 'from:a@example.com OR from:b@example.com')
    split = sleeping('slack' => '"release note" in:#general')
    claude_turns(turn([LOAD, mail('(from:a@example.com OR from:b@example.com) after:2026/12/02'),
                     [search, { keywords: ['"release note"'], filters: 'in:#general after:2026-12-01', after: Time.iso8601('2026-12-02T10:00:00+09:00').to_i.to_s, natural_language_query: 'any news?' }]],
                    [{id: grouped, met: false}, {id: split, met: false}]))
    run_yk('watch')
    assert_equal ['claude'], calls
    assert_empty log
  end

  def test_wake_reads_the_slack_thread_of_the_condition
    id = sleeping('slack' => SLACK)
    claude_turns(turn([LOAD, slack_thread('C123', '1.000000')], [{id: id, met: true, reason: 'replied'}]))
    run_yk('watch')
    assert_equal 3, calls.size
    assert_equal 'snoozed', status(id)
  end

  def test_wake_prompt_loads_only_the_needed_tools_first
    sleeping('mail' => 'results')
    sleeping('slack' => SLACK)
    claude_turns(turn([LOAD], []))
    run_yk('watch')
    assert_includes prompts.first, 'query="select:mcp__claude_ai_Gmail__search_threads,mcp__claude_ai_Slack__slack_read_thread"'
    refute_includes prompts.first, 'mcp__claude_ai_Google_Calendar'
  end

  JIRA_ROW = { url: JIRA, status: 'todo', updated: 'one', comment_count: 0 }.freeze
  SLACK_ROW = { url: SLACK, reply_count: 1 }.freeze
  ESA_ROW = { url: ESA, revision: 1, comment_count: 0 }.freeze

  def test_url_watch_retries_only_unconfirmed_urls
    create(JIRA, SLACK, ESA)
    rows = [JIRA_ROW, SLACK_ROW, ESA_ROW]
    claude_turns(turn([], rows),
               turn([LOAD, jira('getJiraIssue'), jira('listJiraIssueComments'), esa('esa_get_post')], rows),
               turn([LOAD, slack_thread('C123', '1796197320.803799'), esa('esa_get_post'), esa('esa_get_post_comments')], rows))
    run_yk('watch')
    assert_equal 3, calls.size
    assert_equal [JIRA, SLACK, ESA].sort, JSON.parse(state).keys.sort
    [JIRA, SLACK, ESA].each { |url| assert_includes prompts[1], url }
    refute_includes prompts[2], JIRA
    refute_includes prompts[2], 'getJiraIssue,'
    assert_includes prompts[2], 'query="select:mcp__claude_ai_Slack__slack_read_thread,mcp__claude_ai_esa__esa_get_post,mcp__claude_ai_esa__esa_get_post_comments"'
    assert_empty log
  end

  def test_url_watch_rejects_results_without_a_read_of_the_url
    id = create(JIRA, SLACK, ESA)
    good = [LOAD, jira('getJiraIssue'), jira('listJiraIssueComments'), slack_thread('C123', '1796197320.803799'),
            esa('esa_get_post'), esa('esa_get_post_comments')]
    claude_turns(turn(good, [JIRA_ROW, SLACK_ROW, ESA_ROW]))
    run_yk('watch')
    assert_equal ['claude'], calls
    original = text(id)
    saved = state
    changed = [JIRA_ROW.merge(status: 'done'), SLACK_ROW.merge(reply_count: 9), ESA_ROW.merge(revision: 9)]
    [[LOAD],
     [LOAD, jira('getJiraIssue', failed: true), jira('listJiraIssueComments'), esa('esa_get_post')],
     [LOAD, jira('getJiraIssue', 'TEST-13'), jira('listJiraIssueComments', 'TEST-13'), slack_thread('C123', '1.000000'),
      esa('esa_get_post', 2), esa('esa_get_post_comments', 2)],
     [LOAD, jira('getJiraIssue'), esa('esa_get_post', team: 'other'), esa('esa_get_post_comments', team: 'other')]].each do |used|
      FileUtils.rm_f(File.join(@state, 'watch.log'))
      claude_turns(turn(used, changed))
      run_yk('watch')
      assert_equal 3, calls.size, used.inspect
      assert_equal saved, state
      assert_equal original, text(id)
      assert_equal 3, log.lines.size
      [JIRA, SLACK, ESA].each { |url| assert_includes log, "#{url}: claude result without a successful read" }
    end
  end

  def test_url_watch_keeps_confirmed_snapshots_when_later_runs_fail
    create(JIRA, SLACK)
    claude_turns(turn([LOAD, slack_thread('C123', '1796197320.803799')], [SLACK_ROW]), { fail: true })
    run_yk('watch')
    assert_equal 3, calls.size
    assert_equal [SLACK], JSON.parse(state).keys
    assert_equal 1, log.lines.size
    assert_includes log, "#{JIRA}: claude failed"
  end

  def test_wake_dry_run_and_outside_area
    due = sleeping('at' => '2026-12-03')
    received = sleeping('mail' => 'results')
    other = sleeping({ 'at' => '2026-12-03' }, area: 'personal')
    before = [due, received, other].map { |id| text(id) }
    claude_turns(turn([LOAD, mail('results')], [{id: received, met: true, reason: 'received'}]))
    out, = run_yk('watch', '--dry-run')
    assert_includes out, "#{due} 寝かせ明け:"
    assert_includes out, "#{received} 寝かせ明け: received"
    refute_includes out, other
    assert_equal before, [due, received, other].map { |id| text(id) }
    assert_equal ['claude'], calls
    refute File.exist?(File.join(@root, 'muse', 'inbox'))
    run_yk('watch')
    assert_equal before.last, text(other)
  end

  def test_broken_wake_does_not_stop_other_items_or_url_watch
    bad = sleeping('at' => 'not a date')
    broken = sleeping('mail' => '')
    due = sleeping({ 'at' => '2026-12-03' }, urls: [GH])
    run_yk('watch')
    assert_equal 'snoozed', Yarukoto.parse(text(bad)).first['status']
    assert_equal 'snoozed', Yarukoto.parse(text(broken)).first['status']
    assert_equal 'todo', Yarukoto.parse(text(due)).first['status']
    assert_equal ['gh'], calls
    assert_includes File.read(File.join(@state, 'watch.log')), 'invalid wake.at'
    assert_includes File.read(File.join(@state, 'watch.log')), 'wake values cannot be empty'
  end

  def test_wake_rereads_status_before_writing_or_notifying
    id = sleeping('mail' => 'results')
    fake('claude', <<~'RUBY')
      root = ENV.fetch('FAKE_ROOT')
      Dir.glob(File.join(root, 'store', 'yk-*.md')).each do |path|
        File.write(path, File.read(path).sub('status: snoozed', 'status: doing'))
      end
      puts JSON.generate(type: 'assistant', message: {content: [{type: 'tool_use', id: 't', name: 'mcp__claude_ai_Gmail__search_threads', input: {query: 'results'}}]})
      puts JSON.generate(type: 'user', message: {content: [{type: 'tool_result', tool_use_id: 't', content: 'data'}]})
      puts JSON.generate(type: 'result', result: File.read(File.join(root, 'claude.json')))
    RUBY
    remote([{id: id, met: true, reason: 'received'}])
    run_yk('watch')
    assert_equal 'doing', Yarukoto.parse(text(id)).first['status']
    assert_empty log
    refute_includes text(id), '寝かせ明け'
    refute File.exist?(File.join(@root, 'muse', 'inbox'))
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
    FileUtils.rm_f(File.join(@root, 'muse', 'inbox'))
    github(count: 1)
    run_yk('watch', env: { 'CLAUDECODE' => '1' })
    ids.each do |id|
      assert_includes text(id), 'watch: widget#42 に alice がコメント（0→1）'
      assert_equal 'proposed', Yarukoto.parse(text(id)).first['status']
    end
    assert_includes File.read(File.join(@root, 'muse', 'inbox')), '[yarukoto] note'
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
    # Each of the three failing checks above runs claude three times.
    assert_equal 11, Dir.glob(File.join(@state, 'watch-logs', '*.jsonl')).size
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
    remote([slack.merge(latest_reply_ts: nil)])
    run_yk('watch')
    remote([slack.merge(reply_count: 16, latest_reply_ts: nil)])
    run_yk('watch')
    run_yk('watch')
    assert_equal 1, text(id).scan('返信 15→16').size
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
    FileUtils.rm_f(File.join(@root, 'muse', 'inbox'))
    github(count: 3)
    out, = run_yk('watch', '--dry-run')
    assert_includes out, "#{id} widget#42"
    assert_equal saved, state
    assert_equal original, text(id)
    refute File.exist?(File.join(@root, 'muse', 'inbox'))
  end

  def test_classification_and_plist
    assert_equal '42', Yarukoto.watch_target("#{GH}?a=1#x")[:number]
    assert_equal 'TEST-12', Yarukoto.watch_target('https://example.atlassian.net/jira/software?selectedIssue=TEST-12')[:key]
    assert_equal '2.345678', Yarukoto.watch_target("#{SLACK}?thread_ts=2.345678")[:message_ts]
    assert_nil Yarukoto.watch_target('https://example.com/x')
    out, = run_yk('watch', '--plist')
    if RUBY_PLATFORM.include?('darwin')
      lint, err, status = Open3.capture3('plutil', '-lint', '-', stdin_data: out)
      assert status.success?, lint + err
    end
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

  def test_subscription_note_failure_keeps_previous_snapshot
    run_yk('watch', '--subscribe', GH)
    run_yk('watch')
    saved = state
    github(count: 1)
    fake('gh', <<~'RUBY')
      root = ENV.fetch('FAKE_ROOT')
      File.write(File.join(root, 'store', 'yarukoto-subscriptions.md'), 'broken')
      puts File.read(File.join(root, 'gh.json'))
    RUBY
    run_yk('watch')
    assert_equal saved, state
    assert_includes File.read(File.join(@state, 'watch.log')), 'frontmatter'
    inbox = File.join(@root, 'muse', 'inbox')
    refute_includes(File.exist?(inbox) ? File.read(inbox) : '', '[yarukoto] subscription')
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
