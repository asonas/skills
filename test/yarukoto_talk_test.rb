# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../skills/yarukoto/scripts/yarukoto'
require_relative 'yarukoto_merge_fixture'

class YarukotoTalkTest < Minitest::Test
  include YarukotoMergeFixture
  CLI = File.expand_path('../skills/yarukoto/scripts/yarukoto.rb', __dir__)

  def setup
    @root = Dir.mktmpdir
    @id = 'yk-20261225-100000-test'
    @env = { 'YARUKOTO_DIR' => "#{@root}/store", 'YARUKOTO_STATE' => "#{@root}/state",
             'YARUKOTO_MUSE_TASK' => "#{@root}/bin/muse-task", 'VAULT_HOST' => 'test',
             'REX_BLOCK' => 'block:parent', 'MUSE_TASK_SELF' => nil, 'YARUKOTO_TALK' => nil, 'PATH' => "#{@root}/bin:#{ENV['PATH']}" }
    %w[bin store state/talks].each { |dir| FileUtils.mkdir_p("#{@root}/#{dir}") }
    File.write("#{@root}/store/yarukoto-config.md", "---\noyakata_hosts:\n  personal: test\n---\n")
    @item = "#{@root}/store/#{@id}.md"
    data = { 'id' => @id, 'title' => 'Synthetic item', 'kind' => 'task', 'area' => 'personal',
             'status' => 'waiting', 'repo' => 'owner/repo' }
    File.write(@item, Yarukoto.render(data, "\n## やりとり\n- 2026-12-25 10:00 oyakata: A or B?\n"))
    fake('muse-task', <<~'RUBY')
      case ARGV.first
      when 'parent' then puts 'block:parent'
      when 'ls' then puts '[]'
      else abort 'unexpected write to the parent'
      end
    RUBY
    %w[rex claude].each { |name| fake(name, "File.write('#{@root}/started', ARGV.inspect); exit 1") }
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def fake(name, body)
    path = "#{@root}/bin/#{name}"
    File.write(path, "#!#{RbConfig.ruby}\n#{body}")
    File.chmod(0o700, path)
  end

  def cli(*args, env: {}, ok: true)
    out, err, status = Open3.capture3(@env.merge(env), RbConfig.ruby, CLI, *args)
    assert_equal ok, status.success?, "#{out}\n#{err}"
    ok ? out : err
  end

  def test_old_entry_points_only_display_questions_and_never_start_a_session
    before = File.read(@item)
    [[], ['1'], ['#1'], [@id]].each do |args|
      out = cli('talk', *args)
      assert_includes out, "1\tSynthetic item\tA or B?"
      assert_includes out, '親方の端末'
    end
    cli('talk', '2', ok: false)
    assert_equal before, File.read(@item)
    assert_empty Dir.children("#{@root}/state/talks")
    refute File.exist?("#{@root}/started")
  end

  def test_history_is_readable_and_old_permits_can_never_be_consumed
    entry = { 'item' => @id, 'confirmed_at' => '2026-12-25T00:00:00Z', 'id' => 'first',
              'text' => 'A', 'permits' => [{ 'op' => 'push', 'repo' => 'owner/repo', 'target' => 'main' }] }
    latest = entry.merge('confirmed_at' => '2026-12-25T01:00:00Z', 'id' => 'last', 'replaces' => 'first', 'text' => 'B')
    path = "#{@root}/state/talks/old.json"
    File.write(path, JSON.generate('id' => 'old', 'conclusions' => [entry, latest]))
    bytes = File.read(path)
    out = cli('talk', 'result', @id, env: { 'REX_BLOCK' => 'block:other' })
    assert_includes out, '承認には使えません'
    assert_includes out, "前の答え:\nA"
    assert_includes out, "asonas の原文:\nB"
    refute_includes out, 'permit:'
    assert_equal bytes, File.read(path)
    cli('talk', 'result', @id)
    received = File.read(path)
    refute_nil JSON.parse(received).dig('conclusions', 1, 'received_at')
    %w[push merge merge-push].each do |op|
      cli('talk', 'use', @id, '--permit', "#{op} owner/repo main", ok: false)
    end
    %w[next answer later undo permit propose-merge hook].each { |cmd| cli('talk', cmd, ok: false) }
    assert_equal received, File.read(path)
  end

  def test_an_old_consultation_remains_restricted
    pane = { 'YARUKOTO_TALK' => 'old' }
    guard = JSON.parse(cli('talk', 'hook', 'guard', env: pane))
    assert_equal 'deny', guard.dig('hookSpecificOutput', 'permissionDecision')
    cli('talk', 'answer', '1', env: pane, ok: false)
    cli('set', @id, 'status=done', env: pane, ok: false)
    cli('talk', 'quick', env: pane, ok: false)
    refute File.exist?("#{@root}/started")
  end

  def test_parent_can_preview_a_prefix_without_changing_the_task_or_creating_a_permit
    make_checkout
    bytes = File.read(@item)
    args = ['merge-preview', @id, '--dir', @dir, '--source', 'feature/test', '--through', @through]
    cli(*args, env: { 'REX_BLOCK' => 'block:other' }, ok: false)
    cli(*args, '--push', ok: false)
    out = cli(*args)
    [@base, "#{@through} included", @tip, '対象外', 'owner/repo', '1 file changed', '統合後の tree'].each do |s|
      assert_includes out, s
    end
    refute_includes out, "#{@tip} excluded"
    assert_equal @base, git('rev-parse', 'main')
    assert_equal bytes, File.read(@item)
    assert_empty Dir.children("#{@root}/state/talks")
  end

  def test_only_the_lander_of_the_item_may_preview_besides_the_parent
    make_checkout
    args = ['merge-preview', @id, '--dir', @dir, '--source', 'feature/test', '--through', @through]
    land = { 'name' => 'land-a', 'role' => 'lander', 'item' => @id, 'taken' => false, 'closed' => false, 'unrecorded_talk' => true }
    exec = { 'name' => 'exec-a', 'role' => 'executor', 'item' => @id, 'taken' => false, 'closed' => false, 'unrecorded_talk' => false }
    preview = lambda do |me, lead: 'land-a', rows: [land, exec], ok: true|
      data, body = Yarukoto.parse(File.read(@item))
      File.write(@item, Yarukoto.render(data.merge('lead' => lead), body))
      fake('muse-task', "puts(ARGV == %w[parent] ? 'block:parent' : #{JSON.generate(rows).inspect})")
      cli(*args, env: me ? { 'MUSE_TASK_SELF' => me, 'REX_BLOCK' => "block:#{me}" } : {}, ok: ok)
    end
    assert_includes preview.('land-a'), '統合後の tree'
    preview.('exec-a', ok: false)
    preview.('exec-a', lead: 'exec-a', rows: [exec], ok: false)
    preview.('land-a', lead: 'land-b', ok: false)
    preview.('land-a', rows: [exec], ok: false)
    preview.('land-a', rows: [land.merge('item' => 'yk-20261225-100001-test'), exec], ok: false)
    preview.('land-a', rows: [land.merge('closed' => true), exec], ok: false)
    # asonas may be changing the request in the session that wrote the code.
    %w[taken unrecorded_talk].each do |mark|
      preview.('land-a', rows: [land, exec.merge(mark => true)], ok: false)
      preview.(nil, rows: [land, exec.merge(mark => true)], ok: false)
      preview.('land-a', rows: [land, exec.merge(mark => true, 'closed' => true)])
      preview.('land-a', rows: [land, exec.merge(mark => true, 'item' => 'yk-20261225-100001-test')])
    end
    preview.(nil, lead: 'lead-a', rows: [{ 'name' => 'lead-a', 'taken' => true }], ok: false)
  end

  def test_count_is_exclusive_with_json_and_never_reports_an_incomplete_list
    assert_equal "返事待ち 1 件\n", cli('asks', '--count')
    assert_includes cli('asks', '--count', '--json', ok: false), 'cannot be combined'
    fake('muse-task', 'exit 1')
    assert_includes cli('asks', '--count', ok: false), 'リードの状態を確認できません'
  end
end
