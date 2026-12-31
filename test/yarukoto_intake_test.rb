# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'open3'
require 'json'
require 'rbconfig'
require_relative '../skills/yarukoto/scripts/yarukoto'

# Runs yarukoto intake against a temporary store and a fake claude that answers
# each source from a file.
class YarukotoIntakeTest < Minitest::Test
  SCRIPT = File.expand_path('../skills/yarukoto/scripts/yarukoto.rb', __dir__)
  JIRA = 'https://acme.atlassian.net/browse/APP-1'
  SLACK = 'https://acme.slack.com/archives/C1/p1796270000000100'
  ESA = 'https://docs.esa.io/posts/12#comment-3'

  def setup
    @root = Dir.mktmpdir('yarukoto-intake-')
    @store = File.join(@root, 'store')
    FileUtils.mkdir_p(@store)
    claude = File.join(@root, 'claude')
    File.write(claude, "#!#{RbConfig.ruby}\n" + <<~'RUBY')
      require 'json'
      root = ENV.fetch('FAKE_ROOT')
      allowed = ARGV[ARGV.index('--allowedTools') + 1]
      source = { 'Atlassian' => 'jira', 'Slack' => 'slack', 'esa' => 'esa' }.find { |k, _| allowed.include?("claude_ai_#{k}") }.last
      File.write(File.join(root, "#{source}.prompt"), ARGV[1])
      File.open(File.join(root, 'calls'), 'a') { |f| f.puts source }
      answer = JSON.parse(File.read(File.join(root, "#{source}.json")))
      puts JSON.generate(type: 'system', tools: answer['tools'] || ['ToolSearch'])
      unless answer['no_tool']
        puts JSON.generate(type: 'user', message: { content: [{ type: 'tool_result', is_error: answer['is_error'], content: answer['read'] }] })
      end
      puts JSON.generate(type: 'result', result: JSON.generate(answer['rows']))
    RUBY
    FileUtils.chmod(0o755, claude)
    @env = { 'YARUKOTO_DIR' => @store, 'YARUKOTO_STATE' => File.join(@root, 'state'), 'VAULT_HOST' => 'test',
             'MUSE_TASK_STATE' => File.join(@root, 'muse'), 'YARUKOTO_CLAUDE' => claude, 'FAKE_ROOT' => @root,
             'CLAUDECODE' => nil, 'REX_BLOCK' => nil, 'MUSE_TASK_SELF' => nil, 'TZ' => 'Asia/Tokyo' }
    ENV.each_key { |k| @env[k] = nil if k.start_with?('CODEX_') }
    config('jira' => true, 'slack' => true, 'esa' => { 'name' => 'me', 'teams' => ['docs'] })
    %w[jira slack esa].each { |source| answer(source) }
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def config(sources)
    File.write(File.join(@store, 'yarukoto-config.md'),
               YAML.dump('oyakata_hosts' => { 'work' => 'test' }, 'intake' => { 'work' => sources }) + "---\n")
  end

  def answer(source, *rows, read: nil, **extra)
    read ||= 'APP-1 APP-2 1796270000.000100 1796270000.000200 posts/12'
    File.write(File.join(@root, "#{source}.json"), JSON.generate({ rows: rows, read: read }.merge(extra)))
  end

  def row(url, title = 'do it', **extra)
    { url: url, title: title, why: 'alice asks for it', owner: '', same_as: '' }.merge(extra)
  end

  def yk(*args, at: '2026-12-03T10:00:00+09:00', ok: true)
    out, err, status = Open3.capture3(@env.merge('YARUKOTO_NOW' => at), RbConfig.ruby, SCRIPT, *args)
    assert_equal ok, status.success?, err
    [out, err]
  end

  def items
    Dir[File.join(@store, 'yk-*.md')].sort.map { |path| Yarukoto.parse(File.read(path)) }
  end

  def item(status, **fields)
    id = "yk-20261201-10000#{items.size}-test"
    data = { 'id' => id, 'kind' => 'task', 'area' => 'work', 'title' => 'old', 'status' => status, 'from' => 'asonas' }
    File.write(File.join(@store, "#{id}.md"), Yarukoto.render(data.merge(fields.transform_keys(&:to_s)), "\n## やりとり\n"))
    id
  end

  def inbox
    path = File.join(@root, 'muse', 'inbox')
    File.exist?(path) ? File.readlines(path, chomp: true) : []
  end

  def calls
    path = File.join(@root, 'calls')
    File.exist?(path) ? File.readlines(path, chomp: true).sort : []
  end

  def test_new_requests_become_proposals_once
    answer('jira', row(JIRA, 'Fix the form'))
    answer('slack', row(SLACK, 'Reply to alice', owner: 'asonas'))
    answer('esa', row(ESA, 'Review the design'))
    yk('intake')
    found = items.to_h { |data, _| [data['title'], data] }
    assert_equal ['Fix the form', 'Reply to alice', 'Review the design'], found.keys.sort
    found.each_value { |data| assert_equal %w[proposed watch work], data.values_at('status', 'from', 'area') }
    assert_equal [JIRA], found['Fix the form']['watch']
    assert_equal [nil, 'asonas'], [found['Fix the form']['owner'], found['Reply to alice']['owner']]
    assert_includes items.first.last, 'alice asks for it'
    assert_equal 3, inbox.size
    yk('intake', at: '2026-12-03T12:00:00+09:00')
    assert_equal 3, items.size
  end

  def test_an_open_item_gets_a_note_instead_of_a_duplicate
    thread = item('waiting', watch: ["#{SLACK}?thread_ts=1796270000.000100&cid=C1"])
    same = item('todo')
    reply = 'https://acme.slack.com/archives/C1/p1796270000000200?thread_ts=1796270000.000100&cid=C1'
    answer('slack', row(reply, 'Again'))
    answer('esa', row(ESA, 'Same work', same_as: same))
    yk('intake')
    assert_equal 2, items.size
    by_id = items.to_h { |data, body| [data['id'], [data, body]] }
    assert_includes by_id[thread].last, 'watch: slack の新着: alice asks for it'
    assert_includes by_id[same].last, 'watch: esa の新着'
    assert_equal [ESA], by_id[same].first['watch']
    assert_equal 'waiting', by_id[thread].first['status']
  end

  def test_the_source_is_watch_even_when_the_parent_runs_it
    @env.merge!('CLAUDECODE' => '1', 'REX_BLOCK' => 'block:p1')
    FileUtils.mkdir_p(File.join(@root, 'muse'))
    File.write(File.join(@root, 'muse', 'parent'), "block:p1\n")
    answer('jira', row(JIRA))
    yk('intake')
    assert_equal %w[watch proposed], items.first.first.values_at('from', 'status')
    assert_equal 1, inbox.size
  end

  def test_a_finished_item_covers_its_ticket_but_not_a_new_message
    item('done', watch: [JIRA])
    item('done', watch: [SLACK])
    answer('jira', row(JIRA))
    answer('slack', row(SLACK, 'Asked again'))
    yk('intake')
    assert_equal ['Asked again'], items.map(&:first).select { |d| d['status'] == 'proposed' }.map { |d| d['title'] }
    refute_includes items.first.last, '新着'
  end

  def test_links_that_were_not_read_or_belong_elsewhere_are_dropped
    answer('jira', row('https://acme.atlassian.net/browse/APP-99'), row(SLACK), row('javascript:alert(1)'), row(JIRA, ' '))
    answer('esa', row('https://other.esa.io/posts/12'))
    yk('intake')
    assert_empty items
    assert_includes File.read(File.join(@root, 'state', 'watch.log')), 'rejected'
  end

  def test_what_exceeds_the_limit_arrives_on_the_next_run
    urls = (1..7).map { |n| "https://acme.atlassian.net/browse/BIG-#{n}" }
    answer('jira', *urls.map { |url| row(url, url) }, read: urls.join(' '))
    yk('intake')
    assert_equal 5, items.size
    yk('intake')
    assert_equal urls, items.map { |data, _| data['title'] }.sort
  end

  def test_the_period_continues_from_the_last_success
    yk('intake')
    assert_includes File.read(File.join(@root, 'slack.prompt')), '2026-12-02T09:50:00+09:00 より後'
    answer('slack', { error: 'denied' })
    yk('intake', at: '2026-12-03T12:00:00+09:00')
    answer('slack')
    yk('intake', at: '2026-12-03T14:00:00+09:00')
    assert_includes File.read(File.join(@root, 'slack.prompt')), '2026-12-03T09:50:00+09:00 より後'
    assert_includes File.read(File.join(@root, 'jira.prompt')), '"-130m"'
  end

  def test_a_failure_is_told_once_and_does_not_stop_the_other_sources
    answer('jira', row(JIRA))
    answer('slack', no_tool: true)
    answer('esa', is_error: true)
    2.times { yk('intake') }
    assert_equal 1, items.size
    failures = inbox.grep(/failed/)
    assert_equal 2, failures.size
    assert_match(/intake slack failed: .*no mcp__claude_ai_Slack__\* tools/, failures.grep(/slack/).first)
    assert_match(/intake esa failed: every tool call failed/, failures.grep(/esa/).first)
    answer('slack')
    yk('intake')
    answer('slack', no_tool: true)
    yk('intake')
    assert_equal 2, inbox.grep(/slack failed/).size, 'a new failure after a success is news'
  end

  def test_dry_run_changes_nothing
    answer('jira', row(JIRA, 'Fix the form'))
    out, = yk('intake', '--dry-run')
    assert_includes out, "jira: propose: Fix the form #{JIRA}"
    assert_empty items
    assert_empty inbox
    refute File.exist?(File.join(@root, 'state', 'intake.json'))
  end

  def test_watch_runs_it_hourly_and_only_for_configured_sources
    config('jira' => true)
    yk('watch')
    yk('watch', at: '2026-12-03T10:30:00+09:00')
    assert_equal ['jira'], calls
    yk('watch', at: '2026-12-03T11:00:00+09:00')
    assert_equal %w[jira jira], calls
    config({})
    yk('watch', at: '2026-12-03T13:00:00+09:00')
    assert_equal 2, calls.size
    assert_match(/intake is not set/, yk('intake', ok: false).last)
    config('esa' => true)
    assert_match(/esa needs name and teams/, yk('intake', ok: false).last)
  end
end
