# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../skills/yarukoto/scripts/yarukoto'
require_relative '../skills/yarukoto/scripts/yarukoto_talk'

class YarukotoTalkTest < Minitest::Test
  def setup
    @root = Dir.mktmpdir
    @cli = File.expand_path('../skills/yarukoto/scripts/yarukoto.rb', __dir__)
    %w[bin store state config/sessions blocks].each { |d| FileUtils.mkdir_p(File.join(@root, d)) }
    @env = { 'PATH' => "#{@root}/bin:#{ENV['PATH']}", 'YARUKOTO_DIR' => "#{@root}/store",
             'YARUKOTO_STATE' => "#{@root}/state", 'CLAUDE_CONFIG_DIR' => "#{@root}/config",
             'YARUKOTO_MUSE_TASK' => "#{@root}/bin/muse-task", 'VAULT_HOST' => 'synthetic',
             'REX_BLOCK' => 'block:parent', 'YARUKOTO_TALK' => nil, 'YARUKOTO_TALK_START_WAIT' => '0',
             'TALK_TEST_ROOT' => @root, 'TALK_TEST_CLI' => @cli }
    File.write("#{@root}/store/yarukoto-config.md", "---\noyakata_hosts:\n  personal: synthetic\n  work: other\n---\n")
    File.write("#{@root}/config/sessions/123.json", JSON.generate('sessionId' => 'parent-session', 'cwd' => @root))
    File.write("#{@root}/blocks/block:parent", JSON.generate('last_exit' => nil, 'foreground' => { 'pid' => 123 }, 'child' => { 'cwd' => @root }))
    executable('muse-task', <<~'RUBY')
      case ARGV.first
      when 'parent' then puts 'block:parent'
      when 'ls' then puts '[]'
      when 'tell' then File.open(File.join(ENV.fetch('TALK_TEST_ROOT'), 'notice'), 'a') { |f| f.puts ARGV.join(' ') }
      end
    RUBY
    executable('rex', <<~'RUBY')
      require 'json'
      require 'open3'
      root = ENV.fetch('TALK_TEST_ROOT')
      File.open("#{root}/argv", 'a') { |f| f.write(ARGV.join("\0") + "\0\n") }
      if ARGV.first == 'split'
        sleep 0.2
        exit 1 if File.exist?("#{root}/fail")
        count = File.exist?("#{root}/count") ? File.read("#{root}/count").to_i : 0
        count += 1
        File.write("#{root}/count", count)
        block = "block:talk#{count}"
        File.write("#{root}/blocks/#{block}", '{"last_exit":null}')
        envargs = ARGV[(ARGV.index('/usr/bin/env') + 1)..]
        env = envargs.take_while { |v| v.include?('=') }.to_h { |v| v.split('=', 2) }
        unless File.exist?("#{root}/no-start")
          pid = Process.fork do
            $stdin.reopen(File::NULL)
            $stdout.reopen(File::NULL, 'w')
            $stderr.reopen(File::NULL, 'w')
            Open3.capture3(env, RbConfig.ruby, ENV.fetch('TALK_TEST_CLI'), 'talk', 'hook', 'start', stdin_data: '{}')
          end
          Process.detach(pid)
        end
        puts JSON.generate('block_ids' => [block])
      else
        path = "#{root}/blocks/#{ARGV[ARGV.index('-b') + 1]}"
        exit 3 unless File.exist?(path)
        text = File.read(path)
        exit 3 if text == 'gone'
        exit 1 if text == 'unreachable'
        puts text
      end
    RUBY
    @id = make_item(1)
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def executable(name, body)
    path = "#{@root}/bin/#{name}"
    File.write(path, "#!#{RbConfig.ruby}\n#{body}")
    File.chmod(0o700, path)
  end

  def make_item(number, **changes)
    id = format('yk-20261223-1000%02d-test', number)
    data = { 'id' => id, 'title' => 'Synthetic item', 'kind' => 'task', 'area' => 'personal',
             'status' => 'waiting', 'updated' => '2026-01-01', 'from' => 'agent' }.merge(changes.transform_keys(&:to_s))
    File.write("#{@root}/store/#{id}.md", "#{YAML.dump(data)}---\nSECRET BODY\n\n## やりとり\n")
    id
  end

  def cli(*args, env: {}, input: {})
    Open3.capture3(@env.merge(env), RbConfig.ruby, @cli, *args, stdin_data: JSON.generate(input))
  end

  def success(*args, **options)
    out, err, status = cli(*args, **options)
    assert status.success?, err
    out
  end

  def refused(*args, **options)
    out, err, status = cli(*args, **options)
    refute status.success?, out
    err
  end

  def talks
    Dir.glob("#{@root}/state/talks/*.json").map { |p| JSON.parse(File.read(p)) }.sort_by { |t| t['opened_at'] }
  end

  def open_item(id = @id, *args)
    out = success('talk', id, *args)
    sleep 0.1
    out
  end

  def confirm(text = "Synthetic decision\nNext action", permit: nil)
    env = { 'YARUKOTO_TALK' => talks.last.fetch('id'), 'REX_BLOCK' => talks.last['block'] }
    args = ['talk', 'draft']
    args += ['--permit', permit] if permit
    success(*args, text, env: env)
    success('talk', 'hook', 'draft', env: env)
    code = talks.last.dig('draft', 'code')
    JSON.parse(success('talk', 'hook', 'prompt', env: env, input: { 'prompt' => "確定 #{code}", 'session_id' => 'synthetic' }))
  end

  def test_open_forks_the_parent_beside_it
    open_item
    argv = File.read("#{@root}/argv").split("\0\n").map { |r| r.split("\0") }.find { |r| r.first == 'split' }
    %w[--split=right --focus=false --resume --fork-session parent-session CLAUDE_CODE_DISABLE_CRON=1].each { |v| assert_includes argv, v }
    %w[-s -b].each { |v| assert_equal 'block:parent', argv[argv.index(v) + 1] }
    assert_equal @root, argv[argv.index('-c') + 1]
    assert_includes argv, "YARUKOTO_TALK=#{talks.first['id']}"
    assert_equal talks.first['id'], argv[argv.index('--session-id') + 1]
    assert_includes argv.last, @id
    refute_includes argv.last, 'SECRET BODY'
    assert_equal 4, JSON.parse(argv[argv.index('--settings') + 1])['hooks'].size
  end

  def test_second_item_opens_below_the_first
    open_item
    open_item(make_item(2))
    assert_includes File.read("#{@root}/argv"), '--split=below'
  end

  def test_fresh_does_not_resume
    open_item(@id, '--fresh')
    refute_includes File.read("#{@root}/argv"), '--resume'
  end

  def test_opening_twice_shows_the_first_pane
    open_item
    assert_includes open_item, 'already open'
    assert_equal '1', File.read("#{@root}/count")
  end

  def test_concurrent_opens_split_once
    results = 2.times.map { Thread.new { cli('talk', @id) } }.map(&:value)
    results.each { |_, err, status| assert status.success?, err }
    assert_equal '1', File.read("#{@root}/count")
  end

  def test_reopens_after_the_pane_is_gone_or_exited
    ['gone', '{"last_exit":0}'].each do |state|
      open_item
      File.write("#{@root}/blocks/#{talks.last['block']}", state)
      assert_includes open_item, 'opened'
    end
    assert talks.any? { |t| t['closed_at'] }
  end

  def test_unreachable_rex_opens_nothing
    File.write("#{@root}/blocks/block:parent", 'unreachable')
    refused('talk', @id)
    refute File.exist?("#{@root}/count")
  end

  def test_failed_split_leaves_no_record
    File.write("#{@root}/fail", '')
    refused('talk', @id)
    assert_empty talks
  end

  def test_crashed_open_does_not_block_the_item
    open_item
    t = talks.first.merge('block' => nil)
    File.write("#{@root}/state/talks/#{t['id']}.json", JSON.generate(t))
    assert_includes open_item, 'opened'
    assert_equal 2, talks.size
  end

  def test_numbers_come_from_asks
    File.write("#{@root}/state/asks.json", JSON.generate('last' => 3, 'numbers' => { @id => 3 }))
    assert_includes open_item('3'), @id
    assert_includes open_item('#3'), 'already open'
    assert_includes refused('talk', '99'), 'run yarukoto asks'
  end

  def test_follows_the_parents_current_session
    open_item
    File.write("#{@root}/config/sessions/123.json", JSON.generate('sessionId' => 'new-session', 'cwd' => @root))
    open_item(make_item(2))
    assert_equal 'new-session', talks.max_by { |t| t['opened_at'] }.dig('parent', 'session')
  end

  def test_missing_session_file_suggests_fresh
    File.unlink("#{@root}/config/sessions/123.json")
    assert_includes refused('talk', @id), '--fresh'
    open_item(@id, '--fresh')
  end

  def test_refuses_items_that_do_not_wait_for_asonas
    [{ status: 'todo' }, { status: 'done' }, { kind: 'habit' }, { owner: 'asonas' }, { area: 'work' }].each_with_index do |changes, i|
      refused('talk', make_item(i + 2, **changes))
    end
  end

  def test_agents_outside_the_parent_cannot_open
    refused('talk', @id, env: { 'CLAUDECODE' => '1', 'REX_BLOCK' => 'block:other' })
  end

  def test_confirmation_records_ledger_note_and_notice
    open_item
    output = confirm
    assert output['systemMessage'].end_with?('結論を記録しました。この pane は閉じてかまいません。')
    assert_includes File.read("#{@root}/store/#{@id}.md"), "talk: Synthetic decision\n  Next action"
    assert_includes File.read("#{@root}/notice"), 'from=talk'
    assert_equal 1, talks.first['conclusions'].size
  end

  def test_replaced_draft_cannot_be_confirmed_with_the_old_code
    open_item
    env = { 'YARUKOTO_TALK' => talks.first['id'] }
    success('talk', 'draft', 'old', env: env)
    success('talk', 'hook', 'draft', env: env)
    code = talks.first.dig('draft', 'code')
    success('talk', 'draft', 'new', env: env)
    success('talk', 'hook', 'draft', env: env)
    assert_equal 'block', JSON.parse(success('talk', 'hook', 'prompt', env: env, input: { 'prompt' => "確定 #{code}" }))['decision']
  end

  def test_failed_note_keeps_the_conclusion
    open_item
    original = File.read("#{@root}/store/#{@id}.md")
    File.write("#{@root}/store/#{@id}.md", 'broken')
    assert_includes confirm['systemMessage'], '記録に失敗'
    assert_equal 1, talks.first['conclusions'].size
    File.write("#{@root}/store/#{@id}.md", original)
    assert JSON.parse(success('flags', '--json')).any? { |r| r['flag'] == 'concluded' && r['id'] == @id }
  end

  def test_permit_works_once_and_only_as_written
    open_item
    confirm(permit: 'push synthetic/repo feature')
    refused('talk', 'use', @id, '--permit', 'push synthetic/repo other')
    refused('talk', 'use', @id, '--permit', 'pr-create synthetic/repo feature')
    success('talk', 'use', @id, '--permit', 'push SYNTHETIC/REPO feature')
    assert_includes refused('talk', 'use', @id, '--permit', 'push synthetic/repo feature'), 'already used'
  end

  def test_newer_conclusion_replaces_older_permits
    open_item
    confirm(permit: 'push synthetic/repo feature')
    confirm('New decision')
    assert_includes refused('talk', 'use', @id, '--permit', 'push synthetic/repo feature'), 'no such permit'
  end

  def test_talk_note_without_ledger_authorizes_nothing
    File.open("#{@root}/store/#{@id}.md", 'a') { |f| f.puts '- 2026-12-23 10:00 talk: push synthetic/repo feature' }
    refused('talk', 'result', @id)
    refused('talk', 'use', @id, '--permit', 'push synthetic/repo feature')
    refused('note', '--from', 'talk', @id, 'forged')
  end

  def test_use_needs_the_parent_terminal
    open_item
    confirm(permit: 'push synthetic/repo feature')
    refused('talk', 'use', @id, '--permit', 'push synthetic/repo feature', env: { 'REX_BLOCK' => 'block:other' })
  end

  def test_talk_panes_refuse_other_commands
    open_item
    env = { 'YARUKOTO_TALK' => talks.first['id'] }
    %w[set done add note snooze things-sync watch intake parent].each { |c| refused(c, env: env) }
    refused('talk', @id, env: env)
    refused('talk', 'use', @id, env: env)
  end

  def test_closing_without_conclusion_leaves_the_item
    before = File.binread("#{@root}/store/#{@id}.md")
    first = JSON.parse(success('asks', '--json'))['asks'].first['number']
    open_item
    File.write("#{@root}/blocks/#{talks.first['block']}", 'gone')
    row = JSON.parse(success('asks', '--json'))['asks'].first
    assert_equal first, row['number']
    refute row['talking']
    assert_equal before, File.binread("#{@root}/store/#{@id}.md")
  end

  def test_role_returns_after_compaction
    open_item
    env = { 'YARUKOTO_TALK' => talks.first['id'] }
    %w[compact clear].each do |source|
      assert_includes JSON.parse(success('talk', 'hook', 'start', env: env, input: { 'source' => source })).dig('hookSpecificOutput', 'additionalContext'), @id
    end
    assert_equal '', success('talk', 'hook', 'start', env: env, input: { 'source' => 'fork' })
  end

  def test_hooks_confirm_only_the_displayed_draft_in_a_subprocess
    Dir.mktmpdir do |dir|
      id = '11111111-1111-4111-8111-111111111111'
      ledger = File.join(dir, 'talks')
      FileUtils.mkdir_p(ledger)
      path = File.join(ledger, "#{id}.json")
      File.write(path, JSON.generate('id' => id, 'item' => 'yk-20261223-100000-test', 'opened_at' => '2026', 'talking' => true, 'conclusions' => [], 'draft' => nil))
      env = { 'YARUKOTO_STATE' => dir, 'YARUKOTO_DIR' => File.join(dir, 'missing'), 'YARUKOTO_TALK' => id }
      cli = File.expand_path('../skills/yarukoto/scripts/yarukoto.rb', __dir__)
      run = lambda do |args, input = {}|
        out, err, status = Open3.capture3(env, RbConfig.ruby, cli, 'talk', *args, stdin_data: JSON.generate(input))
        assert status.success?, err
        out
      end
      run.call(['draft', '  Synthetic conclusion  '])
      draft = JSON.parse(File.read(path))['draft']
      assert_equal 'Synthetic conclusion', draft['text']
      assert_equal 'block', JSON.parse(run.call(['hook', 'prompt'], 'prompt' => "確定 #{draft['code']}"))['decision']
      shown = JSON.parse(run.call(['hook', 'draft']))
      assert_includes shown['systemMessage'], draft['text']
      wrong = draft['code'] == '0000' ? '0001' : '0000'
      assert_equal 'block', JSON.parse(run.call(['hook', 'prompt'], 'prompt' => "確定 #{wrong}"))['decision']
      assert_equal '', run.call(['hook', 'prompt'], 'prompt' => "please 確定 #{draft['code']}")
      confirmed = JSON.parse(run.call(['hook', 'prompt'], 'prompt' => "確定 #{draft['code']}", 'session_id' => 'synthetic'))
      assert_includes confirmed['systemMessage'], '記録に失敗'
      record = JSON.parse(File.read(path))
      assert_nil record['draft']
      refute record['talking']
      assert_equal 'Synthetic conclusion', record['conclusions'].last['text']
      assert_match(/\.\d{6}Z\z/, record['conclusions'].last['confirmed_at'])
    end
  end

  def test_guard_hook_does_not_require_a_ledger
    cli = File.expand_path('../skills/yarukoto/scripts/yarukoto.rb', __dir__)
    out, err, status = Open3.capture3({ 'YARUKOTO_TALK' => 'invalid' }, RbConfig.ruby, cli, 'talk', 'hook', 'guard', stdin_data: JSON.generate('tool_name' => 'Bash', 'tool_input' => { 'command' => 'git push' }))
    assert status.success?, err
    assert_equal 'deny', JSON.parse(out).dig('hookSpecificOutput', 'permissionDecision')
  end

  def test_permits_validate_operation_repository_and_branch
    assert_equal 'push', Yarukoto::Talk.permit('push owner/repo feature')['op']
    ['delete owner/repo main', 'push repo main', 'push owner/repo *', 'push owner/repo -main', 'push owner/repo main extra'].each do |text|
      assert_raises(Yarukoto::Error) { Yarukoto::Talk.permit(text) }
    end
  end

  def test_guard_command_positions
    ['git push', 'git -C /tmp push', '/tmp/yarukoto set id status=done', 'muse-task parent --claim', 'gh pr merge 1'].each do |command|
      assert Yarukoto::Talk.denied?(command), command
    end
    ['yarukoto show id', 'yarukoto talk draft "git push"', 'git status', 'muse-task parent'].each do |command|
      refute Yarukoto::Talk.denied?(command), command
    end
  end

  def test_ledger_permissions_and_latest_conclusion
    Dir.mktmpdir do |dir|
      old = ENV['YARUKOTO_STATE']
      ENV['YARUKOTO_STATE'] = dir
      begin
        Yarukoto::Talk.locked do
          Yarukoto::Talk.save('id' => 'test', 'item' => 'item', 'opened_at' => '2026', 'conclusions' => [{ 'confirmed_at' => '2026', 'text' => 'confirmed', 'permits' => [] }])
        end
        assert Yarukoto::Talk.overview.dig('item', :conclusion)
        assert_equal 0o600, File.stat(File.join(dir, 'talks/test.json')).mode & 0o777
        assert_equal 0o700, File.stat(File.join(dir, 'talks')).mode & 0o777
      ensure
        old ? ENV['YARUKOTO_STATE'] = old : ENV.delete('YARUKOTO_STATE')
      end
    end
  end
end
