# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require_relative '../skills/yarukoto/scripts/yarukoto'
require_relative '../skills/yarukoto/scripts/yarukoto_talk'
require_relative 'yarukoto_merge_fixture'

class YarukotoTalkTest < Minitest::Test
  include YarukotoMergeFixture

  parallelize_me!
  def pane(*args, input: {})
    success('talk', *args, env: { 'YARUKOTO_TALK' => talks.first.fetch('id'), 'REX_BLOCK' => talks.first.fetch('block') }, input: input)
  end

  def utter(text)
    pane('hook', 'prompt', input: { 'prompt' => text })
    talks.first['utterances'].last['n'].to_s
  end

  def shown
    pane('hook', 'stop', input: { 'last_assistant_message' => 'Which option?' })
  end

  def continue_talk(*args)
    shown
    utter('次')
    pane('next', *args)
  end

  def setup
    @root = Dir.mktmpdir
    @cli = File.expand_path('../skills/yarukoto/scripts/yarukoto.rb', __dir__)
    %w[bin store state blocks].each { |d| FileUtils.mkdir_p(File.join(@root, d)) }
    @env = { 'PATH' => "#{@root}/bin:#{ENV['PATH']}", 'YARUKOTO_DIR' => "#{@root}/store",
             'YARUKOTO_STATE' => "#{@root}/state", 'CLAUDE_CONFIG_DIR' => "#{@root}/config",
             'YARUKOTO_MUSE_TASK' => "#{@root}/bin/muse-task", 'VAULT_HOST' => 'synthetic',
             'REX_BLOCK' => 'block:parent', 'YARUKOTO_TALK' => nil, 'YARUKOTO_TALK_START_WAIT' => '2',
             'CLAUDE_ENV_FILE' => nil,
             'TALK_TEST_ROOT' => @root, 'TALK_TEST_CLI' => @cli }
    File.write("#{@root}/store/yarukoto-config.md", "---\noyakata_hosts:\n  personal: synthetic\n  work: other\n---\n")
    File.write("#{@root}/blocks/block:parent", JSON.generate('last_exit' => nil,
      'child' => { 'pid' => 1, 'user_id' => 0, 'user' => 'root', 'name' => 'login', 'path' => '/usr/bin/login' },
      'foreground' => { 'pid' => 3, 'name' => 'claude', 'cwd' => @root },
      'ancestors' => [{ 'pid' => 2, 'name' => 'zsh', 'cwd' => @root }, { 'pid' => 1, 'name' => 'login' }]))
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
      elsif ARGV[1] == 'close'
        File.write("#{root}/blocks/#{ARGV[2]}", 'gone')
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
    success('talk', id, *args)
  end

  def test_three_answers_finish_and_keep_original_text
    make_item(2)
    make_item(3)
    open_item
    pane('next')
    3.times do |i|
      shown
      utter('Can you explain?')
      shown
      n = utter("answer #{i}\nsecond line")
      pane('answer', n)
      continue_talk if i < 2
    end
    t = talks.first
    assert_nil t['current']
    assert t['finished_at']
    assert_equal 3, t['conclusions'].size
    assert_equal "answer 0\nsecond line", t['conclusions'].first['text']
    assert_nil t['utterances'].first['used_by']
    assert_includes pane('hook', 'notice'), 'これで全部終わり'
    assert_empty pane('hook', 'notice')
  end

  def test_deferred_answer_undo_and_stop_notice
    open_item
    pane('next')
    pane('later')
    continue_talk('--deferred')
    shown
    pane('answer', utter('chosen'))
    assert_empty talks.first['deferred']
    assert_includes pane('hook', 'stop'), '記録しました'
    assert_nil talks.first['notice']
    assert_includes pane('undo', @id), '取り消して返事待ち'
    assert_includes continue_talk, @id
  end

  def test_nested_item_lock_releases_after_exception
    script = <<~'RUBY'
      require ENV.fetch('TALK_TEST_CLI')
      begin
        Yarukoto.locked { Yarukoto.locked { raise 'nested' } }
      rescue RuntimeError
      end
      Yarukoto.locked do
        Yarukoto.locked do
          File.open(File.join(Yarukoto.state_dir, 'lock'), 'r+') do |f|
            abort 'unlocked' if f.flock(File::LOCK_EX | File::LOCK_NB)
          end
        end
      end
    RUBY
    _, err, status = Open3.capture3(@env, RbConfig.ruby, '-e', script)
    assert status.success?, err
  end

  def test_answer_and_permission_save_hold_item_lock
    probe = File.join(@root, 'probe.rb')
    File.write(probe, <<~'RUBY')
      require ENV.fetch('TALK_TEST_CLI')
      require File.join(File.dirname(ENV.fetch('TALK_TEST_CLI')), 'yarukoto_talk')
      module SaveProbe
        def save(t)
          if t['conclusions'].any?
            File.open(File.join(Yarukoto.state_dir, 'lock'), 'r+') do |f|
              abort 'answer saved without item lock' if f.flock(File::LOCK_EX | File::LOCK_NB)
            end
          end
          super
        end
      end
      Yarukoto::Talk.singleton_class.prepend(SaveProbe)
      Yarukoto.main(ARGV)
    RUBY
    open_item
    pane('next')
    shown
    n = utter('chosen')
    @cli = probe
    pane('answer', n)
    @cli = @env.fetch('TALK_TEST_CLI')
    pane('undo', @id)
    continue_talk
    pane('permit', 'push owner/repo topic')
    shown
    @cli = probe
    utter('はい')
    assert_equal 2, talks.first['conclusions'].size
  end

  def test_failed_lead_listing_does_not_grant_permission
    open_item
    pane('next')
    path = Dir.glob("#{@root}/state/talks/*.json").first
    t = talks.first
    t['current']['lead'] = 'synthetic-lead'
    File.write(path, JSON.generate(t))
    pane('permit', 'push owner/repo topic')
    shown
    executable('muse-task', "exit 1\n")
    assert_includes pane('hook', 'prompt', input: { 'prompt' => 'はい' }), '許可は付いていない'
    assert_empty talks.first['conclusions']
    assert_nil talks.first['pending']
  end

  def merge_args
    ['talk', 'propose-merge', @id, '--dir', @dir, '--source', 'feature/test',
     '--through', @through, '--impact', 'push で本番の Web が更新される', '--exclude', 'サーバーの変更',
     '--checks', '12 件成功']
  end

  def prepare_merge(push: true, quick: false, **attributes)
    make_checkout
    make_item(1, repo: 'Owner/Repo', status: 'doing', **attributes)
    success(*merge_args, *(push ? ['--push'] : []))
    quick ? start_quick(@id) : open_item
    output = pane('next')
    assert_includes output, push ? 'permit merge-push' : 'permit merge'
    assert_equal 'waiting', Yarukoto.parse(File.read("#{@root}/store/#{@id}.md")).first['status']
  end

  def approve_merge(op = 'merge-push', reply: 'はい')
    pane('permit', op)
    shown
    assert_includes pane('hook', 'prompt', input: { 'prompt' => reply }), '許可は記録済み'
    result = success('talk', 'result', @id)
    label = result[/^permit: (.+) \(unused\)$/, 1]
    assert_match(/\A#{op} owner\/repo main [a-f0-9]{16}\z/, label)
    ['talk', 'use', @id, '--permit', label]
  end

  def test_merge_prompt_shows_fixed_prefix_and_impact_then_only_parent_consumes_once
    prepare_merge
    pane_refused('permit', 'push owner/repo main')
    pane_refused('permit', 'merge', 'push owner/repo main')
    pane_refused('permit', 'merge-push', '--with', '1')
    pane('permit', 'merge-push')
    utter('はい')
    assert_empty talks.first['conclusions']
    message = JSON.parse(shown)['systemMessage']
    [@base, "#{@through} included", 'feature/test', 'owner/repo', '対象 1 件', '1 file changed',
     'サーバーの変更', '12 件成功', '本番の Web', 'origin/main に push', 'マージだけ'].each do |part|
      assert_includes message, part
    end
    refute_includes message, "#{@tip} excluded"
    utter('はい')
    assert_includes File.read("#{@root}/notice"), "note #{@id} kind=task status=waiting from=talk"
    p = talks.first.dig('conclusions', 0, 'permits', 0)
    assert_equal @through, p.dig('plan', 'through')
    label = Yarukoto::Talk.permit_label(p)
    args = ['talk', 'use', @id, '--permit']
    refused(*args, label)
    assert_includes success('talk', 'result', @id), "#{label} (unused)"
    refused(*args, label, env: { 'REX_BLOCK' => 'block:other' })
    pane_refused('use', @id, '--permit', label)
    ['push owner/repo main', label.sub('-push', ''), label.sub('main', 'other'),
     label.sub('owner', 'other'), label.succ].each { |wrong| refused(*args, wrong) }
    results = 2.times.map { Thread.new { cli(*args, label) } }.map(&:value)
    assert_equal 1, results.count { |_, _, status| status.success? }, results.inspect
    assert_includes results.map(&:first).join, "expected tree: #{git('rev-parse', "#{@through}^{tree}")}"
    assert_includes success('talk', 'result', @id), '(used at'
    assert_equal @base, git('rev-parse', 'main')
    assert_equal @base, git('ls-remote', 'origin', 'refs/heads/main').split.first
  end

  def test_quick_merge_can_narrow_to_local_only_without_implying_push
    prepare_merge(quick: true)
    pane('permit', 'merge-push')
    shown
    pane_refused('answer', utter('マージだけ'))
    assert_nil talks.first['pending']
    assert_empty talks.first['conclusions']
    pane('permit', 'merge')
    assert_includes shown, 'push なし'
    assert_includes pane('hook', 'prompt', input: { 'prompt' => 'hai' }), '許可は記録済み'
    result = success('talk', 'result', @id)
    label = result[/^permit: (.+) \(unused\)$/, 1]
    assert_match(/\Amerge owner\/repo main /, label)
    refused('talk', 'use', @id, '--permit', label.sub('merge', 'merge-push'))
    refused('talk', 'use', @id, '--permit', 'push owner/repo main')
    assert_includes success('talk', 'use', @id, '--permit', label), 'push なし'
  end

  def test_merge_requires_parent_plan_and_immediate_consent
    make_checkout
    make_item(1, repo: 'owner/repo')
    refused(*merge_args, env: { 'REX_BLOCK' => 'block:other' })
    refused(*merge_args[0...-2])
    refused(*merge_args, '--impact', "ok\nhide")
    open_item
    pane('next')
    pane_refused('permit', 'merge')
    pane_refused(*merge_args.drop(1))
    assert Yarukoto::Talk.denied?('git -C /tmp merge feature')
    assert Yarukoto::Talk.denied?('yarukoto talk propose-merge task')
    success(*merge_args)
    pane('next')
    pane_refused('permit', 'merge-push')
    shown
    pane_refused('answer', utter('はい'))
    ['はい、でも待って', '何が変わる？', 'マージだけ', '<task-notification>auto'].each do |response|
      pane('permit', 'merge')
      shown
      utter(response)
      utter('はい')
      assert_empty talks.first['conclusions']
      assert_nil talks.first['pending']
    end
    pane('permit', 'merge')
    shown
    pane('hook', 'start', input: { 'source' => 'compact' })
    utter('はい')
    assert_empty talks.first['conclusions']
    pane('answer', utter('今回は見送ります'))
    assert_empty talks.first.dig('conclusions', 0, 'permits')
  end

  def test_merge_reproposal_and_changed_impact_invalidate_displayed_prompt
    prepare_merge
    pane('permit', 'merge-push')
    shown
    success(*merge_args, '--push')
    utter('はい')
    assert_empty talks.first['conclusions']
    pane_refused('permit', 'merge-push')
    pane('next')
    pane('permit', 'merge-push')
    shown
    file = "#{@root}/store/#{@id}.md"
    File.write(file, File.read(file).sub('本番の Web', '別の環境'))
    assert_includes pane('hook', 'prompt', input: { 'prompt' => 'はい' }), '許可は記録していません'
    assert_empty talks.first['conclusions']
    assert_nil talks.first['pending']
  end

  def test_merge_use_refuses_changed_item_after_approval
    prepare_merge(push: false)
    args = approve_merge('merge')
    success('note', @id, 'new request', '--from', 'oyakata')
    assert_includes refused(*args), 'invalidated'
    assert_includes success('talk', 'result', @id), '(invalid)'
  end

  def test_merge_use_refuses_a_lead_taken_over_after_approval
    prepare_merge(lead: 'lead-synthetic')
    args = approve_merge(reply: 'yes')
    executable('muse-task', <<~'RUBY')
      case ARGV.first
      when 'parent' then puts 'block:parent'
      when 'ls' then puts '[{"name":"lead-synthetic","taken":true}]'
      end
    RUBY
    assert_includes refused(*args), 'working with this lead directly'
    assert_includes refused(*merge_args), 'working with this lead directly'
  end

  def test_merge_use_refuses_changed_source_even_if_through_is_still_an_ancestor
    prepare_merge
    args = approve_merge
    git('branch', '-f', 'feature/test', @through)
    assert_includes refused(*args), 'invalidated'
    git('branch', '-f', 'feature/test', @tip)
    refused(*args)
  end

  def test_merge_use_refuses_remote_drift_and_never_retries_an_invalidated_permit
    prepare_merge
    args = approve_merge
    git('clone', '--local', '--bare', '.', "#{@root}/moved.git")
    git('--git-dir', "#{@root}/moved.git", 'update-ref', 'refs/heads/main', @through)
    assert_includes refused(*args, env: { 'TEST_REMOTE' => "#{@root}/moved.git" }), 'origin/main differs'
    refused(*args)
  end

  def test_merge_use_honors_withdrawal_and_correction
    prepare_merge
    args = approve_merge
    pane('undo', @id)
    success('talk', 'result', @id)
    refused(*args)
    success(*merge_args, '--push')
    continue_talk
    args = approve_merge
    pane('answer', utter('待ってください'), '--item', @id)
    success('talk', 'result', @id)
    refused(*args)
  end

  def test_permission_requires_display_and_is_consumed_once
    open_item
    pane('next')
    pane('permit', 'push owner/repo feature')
    utter('はい')
    assert_empty talks.first['conclusions']
    assert talks.first['pending']
    shown
    utter('はい')
    assert_equal 'feature', talks.first['conclusions'].last['permits'].first['target']
    %w[pr-create].each do |op|
      refused('talk', 'use', @id, '--permit', "#{op} owner/repo feature")
    end
    refused('talk', 'use', @id, '--permit', 'push other/repo feature')
    refused('talk', 'use', @id, '--permit', 'push owner/repo other')
    success('talk', 'use', @id, '--permit', 'push owner/repo feature')
    refused('talk', 'use', @id, '--permit', 'push owner/repo feature')
    result = success('talk', 'result', @id)
    ['asonas の原文:', 'AI が書いた物。答えではない', '許可:'].each do |label|
      assert_includes result, label
    end
  end

  def test_pending_utterances_are_recorded_in_number_order
    open_item
    pane('next')
    shown
    first = utter('first')
    second = utter('second')
    pane('permit', 'push owner/repo topic', '--with', "#{second},#{first}")
    shown
    utter('はい')
    assert_equal "first\nsecond\nはい", talks.first['conclusions'].last['text']
  end

  def test_correction_and_withdrawal
    open_item
    pane('next')
    shown
    pane('answer', utter('original'))
    success('talk', 'result', @id)
    n = utter('corrected')
    pane('answer', n, '--item', @id)
    c = talks.first['conclusions'].last
    assert c['replaces']
    result = success('talk', 'result', @id)
    assert_includes result, "前の答え:\noriginal"
    pane('answer', utter('corrected again'), '--item', @id)
    result = success('talk', 'result', @id)
    assert_includes result, "前の答え:\ncorrected"
    assert_includes result, "前の答え:\noriginal"
    refute_includes pane('hook', 'notice'), 'talk next'
    assert_empty c['permits']
    assert_nil talks.first['current']
    pane('undo', @id)
    refute_includes pane('hook', 'notice'), 'talk next'
    refused('talk', 'undo', @id, env: { 'YARUKOTO_TALK' => talks.first['id'] })
    assert talks.first['conclusions'].last['withdrawn_at']
    assert_nil talks.first['conclusions'].last['received_at']
    assert_includes File.read("#{@root}/store/#{@id}.md"), 'talk: 答えを取り消した'
    continue_talk
    assert_equal @id, talks.first.dig('current', 'item')
  end

  def test_pending_replacement_rejection_and_changed_question
    open_item
    pane('next')
    pane('permit', 'push owner/repo old')
    shown
    pane('permit', 'push owner/repo new')
    utter('はい')
    assert_empty talks.first['conclusions']
    shown
    utter('違います')
    assert_nil talks.first['pending']
    utter('はい')
    assert_empty talks.first['conclusions']
    pane('permit', 'push owner/repo new')
    shown
    File.open("#{@root}/store/#{@id}.md", 'a') do |f|
      f.puts '- 2026-12-23 12:00 oyakata: replacement question'
    end
    utter('はい')
    assert_empty talks.first['conclusions']
  end

  def test_pending_does_not_follow_another_item
    second = make_item(2)
    open_item
    pane('next')
    pane('permit', 'push owner/repo old')
    pane('next', second)
    shown
    utter('はい')
    assert_nil talks.first['pending']
    assert_empty talks.first['conclusions']
  end

  def test_guard_wrapped_commands
    denied = ['ruby /tmp/yarukoto.rb talk h\\ook stop',
      'sh -c "git push"', 'env X=1 gh pr create', 'command rex ls',
      'cat /tmp/state/talks/a.json', 'echo YARUKOTO_STATE',
      'sudo yarukoto set id status=done']
    allowed = ['env X=1 yarukoto talk next', 'ruby /tmp/yarukoto.rb talk answer 1',
      'yarukoto talk permit "push o/r b"', 'git status']
    denied.each { |c| assert Yarukoto::Talk.denied?(c), c }
    allowed.each { |c| refute Yarukoto::Talk.denied?(c), c }
  end

  def test_original_whitespace_is_preserved_but_note_matches
    open_item
    pane('next')
    shown
    text = "\n  original\tanswer\ncontinued  \n"
    pane('answer', utter(text))
    assert_equal text, talks.first['conclusions'].last['text']
    success('talk', 'result', @id)
    assert_empty JSON.parse(success('asks', '--json'))['asks']
  end

  def test_first_survives_current_redisplay_and_explicit_deferred_selection
    second = make_item(2)
    open_item
    pane('next')
    open_item(second)
    pane('next')
    assert_equal second, talks.first['first']
    pane('later')
    continue_talk
    assert_equal second, talks.first.dig('current', 'item')
    assert_nil talks.first['first']
    pane('next', @id)
    assert_equal @id, talks.first.dig('current', 'item')
  end

  def test_legacy_result_and_permit
    FileUtils.mkdir_p("#{@root}/state/talks")
    t = { 'id' => 'legacy', 'item' => @id, 'conclusions' => [
      { 'text' => 'legacy answer', 'confirmed_at' => Time.now.utc.iso8601,
        'permits' => [{ 'op' => 'push', 'repo' => 'owner/repo', 'branch' => 'old' }] }
    ] }
    File.write("#{@root}/state/talks/legacy.json", JSON.generate(t))
    assert_includes success('talk', 'result', @id), 'legacy answer'
    success('talk', 'use', @id, '--permit', 'push owner/repo old')
    refused('talk', 'use', @id, '--permit', 'push owner/repo old')
  end

  def test_early_prompt_is_rejected_and_automatic_prompts_are_ignored
    open_item
    pane('next')
    utter('early')
    error = refused('talk', 'answer', '1', env: { 'YARUKOTO_TALK' => talks.first['id'] })
    assert_includes error, '表示される前'
    pane('hook', 'prompt', input: { 'prompt' => '[yarukoto] start' })
    pane('hook', 'prompt', input: { 'prompt' => '<task-notification>done' })
    assert_equal 1, talks.first['utterances'].size
    shown
    a = utter('first')
    b = utter('second')
    pane('answer', b, a)
    assert_equal "first\nsecond", talks.first['conclusions'].first['text']
  end

  def test_deferred_round_and_new_arrivals
    second = make_item(2)
    open_item
    pane('next')
    pane('later')
    continue_talk
    assert_equal second, talks.first.dig('current', 'item')
    pane('later')
    assert talks.first['finished_at']
    continue_talk('--deferred')
    assert_equal @id, talks.first.dig('current', 'item')
    pane('later')
    continue_talk
    assert_equal second, talks.first.dig('current', 'item')
    pane('later')
    assert_nil talks.first['current']
    refute talks.first['show_deferred']
    third = make_item(3)
    continue_talk
    assert_equal third, talks.first.dig('current', 'item')
  end

  def test_invalid_numbers_and_previous_item_utterances
    second = make_item(2)
    open_item
    pane('next')
    shown
    n = utter('answer')
    %w[999].each { |bad| refused('talk', 'answer', bad, env: { 'YARUKOTO_TALK' => talks.first['id'] }) }
    refused('talk', 'answer', n, n, env: { 'YARUKOTO_TALK' => talks.first['id'] })
    pane('next', second)
    shown
    refused('talk', 'answer', n, env: { 'YARUKOTO_TALK' => talks.first['id'] })
    pane('next', @id)
    pane('answer', n)
    shown
    refused('talk', 'answer', n, env: { 'YARUKOTO_TALK' => talks.first['id'] })
    assert_equal 1, talks.first['conclusions'].size
  end

  def test_changed_question_is_not_recorded
    open_item
    pane('next')
    shown
    n = utter('answer')
    path = "#{@root}/store/#{@id}.md"
    File.open(path, 'a') { |f| f.puts '- 2026-12-23 12:00 oyakata: replacement question' }
    assert_includes refused('talk', 'answer', n, env: { 'YARUKOTO_TALK' => talks.first['id'] }), '質問が変わった'
    assert_empty talks.first['conclusions']
    pane('next')
    assert_nil talks.first.dig('current', 'shown_at')
    shown
    refused('talk', 'answer', n, env: { 'YARUKOTO_TALK' => talks.first['id'] })
    refused('talk', 'permit', 'push owner/repo feature', '--with', n,
      env: { 'YARUKOTO_TALK' => talks.first['id'] })
  end

  def test_permission_answer_with_trailing_space_stays_answered
    open_item
    pane('next')
    pane('permit', 'push owner/repo feature')
    shown
    utter('はい ')
    success('talk', 'result', @id)
    assert_empty JSON.parse(success('asks', '--json'))['asks']
  end

  def test_affirmative_table_and_final_permission_notice
    { 'はいお願いします' => true, 'はい。お願いします' => true,
      'いいですよ' => false, 'いいです' => false, 'お願い' => true, 'はい、でも待って' => false,
      'はい？' => false }.each do |text, expected|
      assert_equal expected, Yarukoto::Talk.affirmative?(text), text
    end
    open_item
    pane('next')
    pane('permit', 'push owner/repo feature')
    assert_includes shown, 'branch feature'
    output = pane('hook', 'prompt', input: { 'prompt' => 'はいお願いします' })
    assert_includes output, 'これで全部終わりです'
    assert_nil talks.first['notice']
    assert_empty pane('hook', 'notice')
  end

  def test_wrapped_guard_table
    %w[env sudo command exec nohup time xargs].each do |wrapper|
      ['true && ', 'true; ', 'true | ', 'echo $(', 'echo `'].each do |prefix|
        assert Yarukoto::Talk.denied?("#{prefix}#{wrapper} git -c x=y push"), wrapper
      end
    end
    ['git --git-dir=/tmp/example push', 'ruby yarukoto.rb set x',
      'true; sh -c "git push"', 'ruby -e Yarukoto::Talk',
      'cat yarukoto_talk.rb'].each { |cmd| assert Yarukoto::Talk.denied?(cmd), cmd }
    ['git status', 'env git -C /tmp status', 'yarukoto talk next',
      'yarukoto talk permit "push o/r b"', 'true; command yarukoto show x'].each do |cmd|
      refute Yarukoto::Talk.denied?(cmd), cmd
    end
  end

  def test_answer_note_and_parent_notification
    open_item
    pane('next')
    shown
    pane('answer', utter("original\ncontinued"))
    c = talks.first['conclusions'].first
    assert_includes File.read("#{@root}/store/#{@id}.md"), "talk: original ^#{c['id']}\n  continued"
    assert File.exist?("#{@root}/notice")
  end

  def test_note_failure_preserves_ledger
    open_item
    pane('next')
    shown
    n = utter('keep this')
    code = "require #{@cli.inspect}; require #{File.join(File.dirname(@cli), 'yarukoto_talk').inspect}; def Yarukoto.record_note(*); raise 'synthetic note failure'; end; Yarukoto::Talk.run(['answer', #{n.inspect}])"
    _, err, status = Open3.capture3(@env.merge('YARUKOTO_TALK' => talks.first['id']), RbConfig.ruby, '-e', code)
    assert status.success?, err
    assert_equal 'keep this', talks.first['conclusions'].first['text']
    assert_includes pane('hook', 'notice'), 'synthetic note failure'
  end

  def test_notification_failure_is_reported_after_note_is_saved
    open_item
    pane('next')
    shown
    executable('muse-task', <<~'RUBY')
      case ARGV.first
      when 'parent' then puts 'block:parent'
      when 'ls' then puts '[]'
      when 'tell' then abort 'synthetic notification failure'
      end
    RUBY
    pane('answer', utter('saved answer'))
    assert_equal 1, talks.first['conclusions'].size
    assert_includes File.read("#{@root}/store/#{@id}.md"), 'talk: saved answer ^'
    assert_includes pane('hook', 'notice'), 'synthetic notification failure'
  end

  def test_parent_answer_removes_current_without_recording
    open_item
    pane('next')
    shown
    n = utter('too late')
    File.open("#{@root}/store/#{@id}.md", 'a') { |f| f.puts '- 2026-12-23 12:00 asonas: answered elsewhere' }
    assert_includes refused('talk', 'answer', n, env: { 'YARUKOTO_TALK' => talks.first['id'] }), '質問が変わった'
    assert_empty talks.first['conclusions']
    pane('next')
    assert_nil talks.first['current']
  end
  def test_opening_twice_shows_the_first_pane
    open_item
    assert_includes open_item, 'already open'
    assert_equal '1', File.read("#{@root}/count")
  end

  def assert_talk_commands(args)
    prompt = args[args.index('--append-system-prompt') + 1]
    allowed = args[args.index('--allowedTools') + 1].split(',')
    commands = %w[next answer permit later undo].map { |action| "yarukoto talk #{action}" } + ['yarukoto show']
    assert_equal commands.map { |command| "Bash(#{command}:*)" }, allowed
    commands.each { |command| assert_includes prompt, "`#{command}" }
    refute_includes prompt, File.dirname(@cli)
    hooks = JSON.parse(args[args.index('--settings') + 1]).fetch('hooks')
    hooks.each_value do |rules|
      command = rules.first.fetch('hooks').first.fetch('command')
      assert_equal [@cli.delete_suffix('.rb'), 'talk', 'hook'], Shellwords.split(command).take(3)
    end
  end

  def test_launch_arguments_keep_prompt_last
    open_item
    argv = File.read("#{@root}/argv").split("\0\n").map { |r| r.split("\0") }.find { |r| r.first == 'split' }
    assert_equal '[yarukoto] 最初の質問を出してください', argv.last
    assert_equal '--', argv[-2]
    assert_equal 'Bash,Read,Grep,Glob,WebFetch,WebSearch', argv[argv.index('--tools') + 1]
    assert_includes argv, 'CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1'
    assert_includes argv, 'CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false'
    assert_includes argv, '--strict-mcp-config'
    assert_equal '相談', argv[argv.index('-n') + 1]
    refute_includes argv.join, 'SECRET BODY'
    refute_includes argv.join, @id
    assert_equal 5, JSON.parse(argv[argv.index('--settings') + 1])['hooks'].size
    assert_talk_commands(argv)
    assert_includes argv, "PATH=#{File.dirname(@cli)}:#{@env['PATH']}"
  end

  def test_foreground_cwd_wins_over_child_and_ancestors
    File.write("#{@root}/no-start", '')
    File.write("#{@root}/blocks/block:parent", JSON.generate('last_exit' => nil,
      'foreground' => { 'cwd' => "#{@root}/foreground" }, 'child' => { 'cwd' => "#{@root}/child" },
      'ancestors' => [{ 'cwd' => "#{@root}/ancestor" }]))
    open_item
    argv = File.read("#{@root}/argv").split("\0\n").map { |r| r.split("\0") }.find { |r| r.first == 'split' }
    assert_equal "#{@root}/foreground", argv[argv.index('-c') + 1]
  end

  def test_child_cwd_is_used_when_foreground_has_no_cwd
    File.write("#{@root}/no-start", '')
    File.write("#{@root}/blocks/block:parent", JSON.generate('last_exit' => nil,
      'foreground' => { 'cwd' => '' }, 'child' => { 'cwd' => "#{@root}/child" },
      'ancestors' => [{ 'cwd' => "#{@root}/ancestor" }]))
    open_item
    argv = File.read("#{@root}/argv").split("\0\n").map { |r| r.split("\0") }.find { |r| r.first == 'split' }
    assert_equal "#{@root}/child", argv[argv.index('-c') + 1]
  end

  def test_first_ancestor_with_cwd_is_used_when_foreground_and_child_have_none
    File.write("#{@root}/no-start", '')
    File.write("#{@root}/blocks/block:parent", JSON.generate('last_exit' => nil,
      'foreground' => nil, 'child' => nil,
      'ancestors' => [{}, { 'cwd' => '' }, { 'cwd' => "#{@root}/first" }, { 'cwd' => "#{@root}/second" }]))
    open_item
    argv = File.read("#{@root}/argv").split("\0\n").map { |r| r.split("\0") }.find { |r| r.first == 'split' }
    assert_equal "#{@root}/first", argv[argv.index('-c') + 1]
  end

  def test_missing_parent_cwd_opens_nothing
    [{ 'foreground' => {}, 'child' => { 'cwd' => '' }, 'ancestors' => [{}, { 'cwd' => '' }] },
     { 'foreground' => nil, 'child' => nil },
     { 'ancestors' => nil }].each do |info|
      File.write("#{@root}/blocks/block:parent", JSON.generate(info.merge('last_exit' => nil)))
      assert_includes refused('talk', @id), 'parent cwd not found'
      argv = File.read("#{@root}/argv").split("\0\n").map { |r| r.split("\0") }
      refute argv.any? { |r| r.first == 'split' }
      assert_empty talks
    end
  end

  def test_no_questions_opens_nothing
    File.unlink("#{@root}/store/#{@id}.md")
    assert_includes success('talk'), 'no questions are waiting'
    assert_empty talks
  end

  def test_second_item_becomes_first_without_a_split
    open_item
    id = make_item(2)
    assert_includes open_item(id), 'already open'
    assert_equal id, talks.first['first']
    assert_equal '1', File.read("#{@root}/count")
  end

  def test_finished_pane_is_closed_before_reopening
    open_item
    t = talks.first
    t['finished_at'] = Time.now.utc.iso8601
    File.write("#{@root}/state/talks/#{t['id']}.json", JSON.generate(t))
    open_item
    assert_equal '2', File.read("#{@root}/count")
    assert talks.first['closed_at']
    assert_includes File.read("#{@root}/argv"), ['block', 'close', t['block'], '-s', t['block']].join("\0")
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
    assert_includes open_item('3'), 'next: Synthetic item'
    assert_includes open_item('#3'), 'already open'
    assert_includes refused('talk', '99'), 'run yarukoto asks'
  end

  def test_refuses_items_that_do_not_wait_for_asonas
    [{ status: 'todo' }, { status: 'done' }, { kind: 'habit' }, { owner: 'asonas' }, { area: 'work' }].each_with_index do |changes, i|
      refused('talk', make_item(i + 2, **changes))
    end
  end

  def test_agents_outside_the_parent_cannot_open
    refused('talk', @id, env: { 'CLAUDECODE' => '1', 'REX_BLOCK' => 'block:other' })
  end

  def test_talk_note_without_ledger_authorizes_nothing
    File.open("#{@root}/store/#{@id}.md", 'a') { |f| f.puts '- 2026-12-23 10:00 talk: push synthetic/repo feature' }
    refused('talk', 'result', @id)
    refused('talk', 'use', @id, '--permit', 'push synthetic/repo feature')
    refused('note', '--from', 'talk', @id, 'forged')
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
      assert_includes JSON.parse(success('talk', 'hook', 'start', env: env, input: { 'source' => source })).dig('hookSpecificOutput', 'additionalContext'), '`yarukoto talk next`'
    end
    assert_equal '', success('talk', 'hook', 'start', env: env, input: { 'source' => 'fork' })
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
    ['yarukoto show id', 'yarukoto talk permit "push o/r b"', 'git status', 'muse-task parent'].each do |command|
      refute Yarukoto::Talk.denied?(command), command
    end
  end

  def test_ledger_permissions_and_latest_conclusion
    Dir.mktmpdir do |dir|
      code = <<~'RUBY'
        Yarukoto::Talk.locked do
          Yarukoto::Talk.save('id' => 'test', 'item' => 'item', 'opened_at' => '2026', 'conclusions' => [{ 'confirmed_at' => '2026', 'text' => 'confirmed', 'permits' => [] }])
        end
        abort unless Yarukoto::Talk.overview.dig('item', :conclusion)
      RUBY
      _, err, status = Open3.capture3(@env.merge('YARUKOTO_STATE' => dir), RbConfig.ruby, '-r', @cli, '-r', File.join(File.dirname(@cli), 'yarukoto_talk'), '-e', code)
      assert status.success?, err
      assert_equal 0o600, File.stat(File.join(dir, 'talks/test.json')).mode & 0o777
      assert_equal 0o700, File.stat(File.join(dir, 'talks')).mode & 0o777
    end
  end

  def test_queue_ledger_withdrawal_does_not_revive_an_older_answer
    Dir.mktmpdir do |dir|
      code = <<~'RUBY'
        Yarukoto::Talk.locked do
          Yarukoto::Talk.save('id' => 'queue', 'queue' => true, 'conclusions' => [
            { 'id' => '111111111111', 'item' => 'item', 'text' => 'old', 'confirmed_at' => '2026-12-22T00:00:00Z' },
            { 'id' => '222222222222', 'item' => 'item', 'text' => 'new', 'confirmed_at' => '2026-12-23T00:00:00Z', 'withdrawn_at' => '2026-12-23T01:00:00Z' }
          ])
        end
        abort unless Yarukoto::Talk.overview.dig('item', :conclusion, 'text') == 'new'
        abort if Yarukoto::Talk.confirmed?('item', 'old ^111111111111')
        abort if Yarukoto::Talk.confirmed?('item', 'new ^222222222222')
      RUBY
      _, err, status = Open3.capture3(@env.merge('YARUKOTO_STATE' => dir), RbConfig.ruby, '-r', @cli, '-r', File.join(File.dirname(@cli), 'yarukoto_talk'), '-e', code)
      assert status.success?, err
    end
  end

  def test_asks_count_and_json_are_exclusive
    assert_equal "返事待ち 1 件\n", success('asks', '--count')
    assert_includes refused('asks', '--count', '--json'), 'cannot be combined'
  end

  def test_reopening_starts_with_unanswered_item
    second = make_item(2)
    open_item
    pane('next')
    shown
    pane('answer', utter('done'))
    File.write("#{@root}/blocks/#{talks.first['block']}", 'gone')
    open_item(second)
    success('talk', 'next', env: { 'YARUKOTO_TALK' => talks.last['id'] })
    assert_equal second, talks.last.dig('current', 'item')
    refute_includes JSON.parse(success('asks', '--json'))['asks'].map { |r| r['id'] }, @id
  end

  def next_topic
    id = make_item(2, title: 'Following topic', repo: 'owner/repo')
    path = "#{@root}/store/#{id}.md"
    File.open(path, 'a') { |f| f.puts '- 2026-12-23 12:00 oyakata: DISTINCT NEXT QUESTION' }
    id
  end

  def assert_brief(output, next_id)
    refute_includes output, 'DISTINCT NEXT QUESTION'
    refute_includes output, next_id
  end

  def pane_refused(*args)
    refused('talk', *args, env: { 'YARUKOTO_TALK' => talks.first['id'] })
  end

  def quick_run(code)
    dir = File.dirname(@cli)
    Open3.capture3(@env, RbConfig.ruby, '-r', @cli, '-r', "#{dir}/yarukoto_talk",
      '-r', "#{dir}/yarukoto_quick", '-e', "include Yarukoto; #{code}")
  end

  def start_quick(id)
    File.write("#{@root}/blocks/block:quick", '{"last_exit":null}')
    _, err, status = quick_run("Quick.start(Quick.candidates.find { |r| r['id'] == #{id.inspect} }, 'block:quick')")
    assert status.success?, err
    assert_equal 'block:quick', talks.first['block']
    refute File.exist?("#{@root}/count")
  end

  def test_quick_selection_does_not_number_or_answer_and_cannot_switch
    second = next_topic
    start_quick(second)
    refute File.exist?("#{@root}/state/asks.json")
    assert_empty talks.first['conclusions']
    assert_includes pane('next'), 'DISTINCT NEXT QUESTION'
    assert_includes pane_refused('next', @id), 'not waiting'
    assert_includes refused('talk', @id), 'Quick Terminal'
    shown
    output = pane('answer', utter('selected answer'))
    assert_includes output, 'selected answer'
    refute_includes output, @id
    refute_includes output, '次の話題'
    shown
    utter('次')
    assert_includes pane('next'), '/exit'
    refute_includes pane('next', '--deferred'), 'Synthetic item'
    assert_nil talks.first['current']
    assert_equal [second], talks.first['conclusions'].map { |v| v['item'] }
    output = pane('hook', 'start', input: { 'source' => 'compact' })
    refute_includes output, 'talk next'
    refute_includes output, 'Synthetic item'
    assert_includes pane('undo', second), '取り消し'
    assert_empty talks.first['conclusions'].reject { |c| c['withdrawn_at'] }
  end

  def test_quick_rejects_stale_selection_before_opening_and_before_display
    id = next_topic
    _, err, status = quick_run("row = Quick.candidates.last; row['question'] = 'obsolete'; Quick.start(row, 'block:quick')")
    refute status.success?
    assert_includes err, '質問が変わりました'
    assert_empty talks
    start_quick(id)
    File.open("#{@root}/store/#{id}.md", 'a') { |f| f.puts '- 2026-12-23 12:01 oyakata: changed' }
    output = pane('next')
    assert_includes output, '/exit'
    refute_includes output, 'Synthetic item'
    assert_nil talks.first['current']
  end

  def test_quick_short_commands_use_the_selected_version_after_shell_startup
    second = next_topic
    start_quick(second)
    executable('yarukoto', "abort 'wrong version'")
    file = "#{@root}/session-env"
    File.write(file, "export PREVIOUS=kept\n")
    env = { 'YARUKOTO_TALK' => talks.first['id'], 'REX_BLOCK' => 'block:quick' }
    success('talk', 'hook', 'start', env: env.merge('CLAUDE_ENV_FILE' => file), input: { 'source' => 'startup' })
    assert File.read(file).start_with?("export PREVIOUS=kept\n")
    # Simulate the shell snapshot putting an older installation first.
    shell = @env.merge(env, 'BASH_ENV' => file, 'HOME' => @root)
    out, err, status = Open3.capture3(shell, '/bin/bash', '-c', 'yarukoto talk next')
    assert status.success?, err
    assert_includes out, 'DISTINCT NEXT QUESTION'
    shown
    utter('selected answer')
    out, err, status = Open3.capture3(shell, '/bin/bash', '-c', 'yarukoto talk answer 1')
    assert status.success?, err
    assert_equal [second], talks.first['conclusions'].map { |c| c['item'] }
    refute_includes out, @id
  end

  def test_quick_inline_launch_closes_record_without_closing_terminal
    executable('claude', <<~'RUBY')
      require 'json'
      File.write(File.join(ENV.fetch('TALK_TEST_ROOT'), 'inline'), JSON.generate([ARGV, Dir.pwd, ENV.fetch('YARUKOTO_TALK'), ENV.fetch('PATH')]))
    RUBY
    _, err, status = quick_run("Quick.discuss(Quick.candidates.first, 'block:quick')")
    assert status.success?, err
    args, cwd, id, path = JSON.parse(File.read("#{@root}/inline"))
    assert_talk_commands(args)
    assert_equal "#{File.dirname(@cli)}:#{@env['PATH']}", path
    assert_equal File.realpath(@root), File.realpath(cwd)
    assert_equal talks.first['id'], id
    assert_includes args, '--strict-mcp-config'
    assert_includes args[args.index('--append-system-prompt') + 1], '/exit'
    assert_includes args[args.index('--settings') + 1], 'UserPromptSubmit'
    assert talks.first['closed_at']
    assert_empty talks.first['conclusions']
    refute_includes File.read("#{@root}/argv"), 'close'
    assert_includes pane_refused('next'), 'ended'
  end

  def test_quick_permit_requires_a_displayed_prompt_and_stays_on_topic
    other = next_topic
    start_quick(@id)
    pane('next')
    pane('permit', 'push test/repo test-branch')
    utter('はい')
    assert_empty talks.first['conclusions']
    shown
    result = pane('hook', 'prompt', input: { 'prompt' => 'はい' })
    assert_includes result, '許可は記録済み'
    assert_brief(result, other)
    assert_equal 'test-branch', talks.first.dig('conclusions', 0, 'permits', 0, 'target')
    assert_nil talks.first['pending']
  end

  def test_quick_later_ends_on_selected_topic
    other = next_topic
    start_quick(@id)
    pane('next')
    shown
    assert_brief(pane('later'), other)
    refute_includes pane('hook', 'notice'), '残り'
    shown
    utter('次')
    assert_brief(pane('next', other), other)
    assert_empty talks.first['conclusions']
  end

  def test_pause_brief_and_display_gate
    second = next_topic
    open_item
    pane('next')
    shown
    output = pane('answer', utter('chosen'))
    assert_brief(output, second)
    ['Following topic', 'SECRET BODY', '残り 1 件', 'owner/repo'].each { |text| assert_includes output, text }
    assert_nil talks.first['current']
    assert_nil talks.first['pending']
    assert_nil talks.first['finished_at']
    before = talks.first
    assert_brief(pane('next', '--deferred'), second)
    assert_equal before, talks.first
    utter('次')
    assert_nil talks.first.dig('pause', 'reply')
    assert_brief(pane('next', second), second)
    %w[compact clear].each do |source|
      assert_brief(pane('hook', 'start', input: { 'source' => source }), second)
    end
    shown
    assert_brief(pane('hook', 'prompt', input: { 'prompt' => '次' }), second)
    assert_includes pane('next'), 'DISTINCT NEXT QUESTION'
    assert_nil talks.first['pause']
    assert_equal 'next', talks.first['utterances'].last['used_by']
  end

  def test_paused_continuations_cannot_answer_or_permit_or_revise
    next_topic
    open_item
    pane('next')
    shown
    pane('answer', utter('chosen'))
    shown
    numbers = %w[はい 次].map { |text| utter(text) }
    numbers.each do |n|
      pane_refused('answer', n)
      pane_refused('permit', 'push owner/repo topic', '--with', n)
      pane_refused('answer', n, '--item', @id)
    end
    before = talks.first
    pane_refused('next', 'missing-item')
    assert_equal before, talks.first
    pane('next')
    shown
    numbers.each do |n|
      pane_refused('answer', n)
      pane_refused('permit', 'push owner/repo topic', '--with', n)
      pane_refused('answer', n, '--item', @id)
    end
    assert_equal 1, talks.first['conclusions'].size
    pane('permit', 'push owner/repo topic')
    assert_empty talks.first['conclusions'].last['permits']
    shown
    utter('はい')
    assert_equal 2, talks.first['conclusions'].size
    assert_equal 1, talks.first['conclusions'].last['permits'].size
  end

  def test_correction_pauses_and_resumes_with_fresh_display
    second = next_topic
    open_item
    pane('next')
    shown
    pane('answer', utter('chosen'))
    assert_brief(pane('answer', utter('correction'), '--item', @id), second)
    assert_brief(pane('next'), second)
    continue_talk
    shown
    n = utter('another correction')
    assert_brief(pane('answer', n, '--item', @id), second)
    assert_equal second, talks.first.dig('pause', 'resume', 'item')
    assert_nil talks.first['current']
    continue_talk
    assert_equal second, talks.first.dig('current', 'item')
    assert_nil talks.first.dig('current', 'shown_at')
    pane_refused('answer', utter('too early'))
    assert_brief(pane('undo', @id), second)
    assert_nil talks.first.dig('pause', 'shown_at')
  end

  def test_later_and_permission_pause_without_next_question
    second = next_topic
    open_item
    pane('next')
    assert_brief(pane('later'), second)
    pane_refused('later')
    pane_refused('permit', 'push owner/repo topic')
    continue_talk('--deferred', @id)
    pane('permit', 'push owner/repo topic')
    shown
    output = pane('hook', 'prompt', input: { 'prompt' => 'はい' })
    assert_brief(output, second)
    assert_includes output, '許可は記録済み。answer は呼ばない'
    assert_nil talks.first['current']
    assert_nil talks.first['pending']
  end

  def test_pause_keeps_pane_open_and_waiting_items_survive_reopening
    second = next_topic
    open_item
    pane('next')
    shown
    pane('answer', utter('chosen'))
    assert_includes success('talk'), 'already open'
    assert_includes JSON.parse(success('asks', '--json'))['asks'].map { |r| r['id'] }, second
    File.write("#{@root}/blocks/#{talks.first['block']}", 'gone')
    open_item(second)
    output = success('talk', 'next', env: { 'YARUKOTO_TALK' => talks.last['id'] })
    assert_includes output, 'DISTINCT NEXT QUESTION'
  end

  def test_pause_uses_fresh_queue_and_changed_question
    second = next_topic
    open_item
    pane('next')
    shown
    pane('answer', utter('chosen'))
    File.open("#{@root}/store/#{second}.md", 'a') { |f| f.puts '- 2026-12-23 12:01 oyakata: UPDATED QUESTION' }
    assert_includes continue_talk, 'UPDATED QUESTION'
    pane('later')
    third = make_item(3)
    File.unlink("#{@root}/store/#{second}.md")
    continue_talk
    assert_equal third, talks.first.dig('current', 'item')
  end

  def test_external_answer_enters_gone_pause
    second = next_topic
    open_item
    pane('next')
    File.open("#{@root}/store/#{@id}.md", 'a') { |f| f.puts '- 2026-12-23 12:00 asonas: answered elsewhere' }
    assert_brief(pane('next'), second)
    assert_equal 'gone', talks.first.dig('pause', 'kind')
    assert_nil talks.first['current']
    assert_includes continue_talk, 'DISTINCT NEXT QUESTION'
  end

  def test_last_answer_finishes_without_closing_pane
    open_item
    pane('next')
    shown
    assert_includes pane('answer', utter('chosen')), 'これで全部終わり'
    assert talks.first['finished_at']
    refute_includes File.read("#{@root}/argv"), "block\0close"
  end

  def test_removed_preview_falls_back_to_remaining_item
    second = next_topic
    third = make_item(3)
    open_item
    pane('next')
    shown
    pane('answer', utter('chosen'))
    assert_equal second, talks.first.dig('pause', 'next')
    File.unlink("#{@root}/store/#{second}.md")
    continue_talk
    assert_equal third, talks.first.dig('current', 'item')
  end

  def test_new_question_after_final_pause_offers_next_without_question
    open_item
    pane('next')
    shown
    pane('answer', utter('chosen'))
    shown
    second = next_topic
    output = pane('hook', 'prompt', input: { 'prompt' => '次' })
    assert_includes output, 'talk next'
    assert_brief(output, second)
    assert_includes pane('next'), 'DISTINCT NEXT QUESTION'
  end

  def test_missing_lead_listing_preserves_current_even_with_empty_queue
    open_item
    pane('next')
    path = Dir.glob("#{@root}/state/talks/*.json").first
    t = talks.first
    t['current']['lead'] = 'synthetic-lead'
    File.write(path, JSON.generate(t))
    File.open("#{@root}/store/#{@id}.md", 'a') { |f| f.puts '- 2026-12-23 12:00 asonas: answered elsewhere' }
    executable('muse-task', "exit 1\n")
    [false, true].each do |another|
      make_item(2) if another
      before = talks.first
      assert_includes pane_refused('next'), '少し待って'
      assert_equal before, talks.first
    end
  end

  def test_start_only_lists_leads_for_paused_compact_or_clear
    open_item
    executable('muse-task', "File.write(File.join(ENV.fetch('TALK_TEST_ROOT'), 'listed'), 'yes') if ARGV.first == 'ls'; puts '[]'\n")
    pane('hook', 'start')
    pane('hook', 'start', input: { 'source' => 'compact' })
    refute File.exist?("#{@root}/listed")
    pane('next')
    shown
    pane('answer', utter('chosen'))
    File.unlink("#{@root}/listed")
    pane('hook', 'start')
    refute File.exist?("#{@root}/listed")
    %w[compact clear].each do |source|
      pane('hook', 'start', input: { 'source' => source })
      assert File.exist?("#{@root}/listed")
      File.unlink("#{@root}/listed")
    end
  end

  def test_background_excludes_frontmatter_question_and_notes
    second = next_topic
    path = "#{@root}/store/#{second}.md"
    text = File.read(path).sub('SECRET BODY', "CONTEXT\nDISTINCT NEXT QUESTION\n" + '長' * 700)
    File.write(path, text)
    open_item
    pane('next')
    shown
    output = pane('answer', utter('chosen'))
    assert_brief(output, second)
    assert_includes output, 'CONTEXT'
    refute_includes output, 'updated:'
    refute_includes output, 'やりとり'
    assert_equal 600, output.lines.find { |line| line.start_with?('背景: ') }.delete_prefix('背景: ').strip.size
  end
end
