# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'minitest/autorun'
require 'open3'
require 'rbconfig'
require 'socket'
require 'tmpdir'

# What evidence may call ready, and what it must never do to somebody's files.
class EvidenceTest < Minitest::Test
  parallelize_me!

  SCRIPT = File.expand_path('../skills/task-lead/scripts/evidence.rb', __dir__)
  MAC = RUBY_PLATFORM.include?('darwin')
  HOME_IS_OPEN = begin
    File.write(File.join(Dir.home, ".evidence-test-#{Process.pid}"), '')
    File.delete(File.join(Dir.home, ".evidence-test-#{Process.pid}")) == 1
  rescue SystemCallError
    false
  end

  CODE = <<~RUBY
    def price(total, member)
      total > 100 && member ? total - 10 : total
    end
  RUBY
  # Prints what minitest prints, so that the tests are counted.
  CHECK = <<~'RUBY'
    require_relative 'price'
    failed = [[200, true, 190], [200, false, 200], [100, true, 100]].count { |total, member, want| price(total, member) != want }
    puts "3 runs, 3 assertions, #{failed} failures, 0 errors, 0 skips"
    exit failed.zero?
  RUBY
  WEAK = <<~RUBY
    require_relative 'price'
    price(200, true)
    puts '1 runs, 0 assertions, 0 failures, 0 errors, 0 skips'
  RUBY

  def setup
    @tmp = File.realpath(Dir.mktmpdir('evidence-test'))
    @repo = File.join(@tmp, 'widget')
    @on_github = 'widget'
    FileUtils.mkdir_p([@repo, File.join(@tmp, 'bin'), File.join(@tmp, 'github')])
    key = File.join(@tmp, 'key')
    system('ssh-keygen', '-q', '-t', 'ed25519', '-N', '', '-C', 'asonas', '-f', key, exception: true)
    File.write(File.join(@tmp, 'signers'), "asonas@test.example #{File.read("#{key}.pub")}")
    git('init', '-q', '-b', 'main')
    { 'user.name' => 'asonas', 'user.email' => 'asonas@test.example', 'gpg.format' => 'ssh', 'user.signingkey' => key,
      'gpg.ssh.allowedSignersFile' => File.join(@tmp, 'signers'), 'commit.gpgsign' => 'true' }.each { |name, value| git('config', name, value) }
    git('remote', 'add', 'origin', 'git@github.com:asonas/widget.git')
    @base = commit('Start', 'price.rb' => "def price(total, _member)\n  total\nend\n", 'old.sh' => "echo old\n")
    git('switch', '-q', '-c', 'discount')
    @tip = commit('Give members a discount', 'price.rb' => CODE, 'price_test.rb' => CHECK)
    fake_gh
    fake_uptime
    load_is(1)
    main_is(@base)
    checks({})
  end

  def teardown = FileUtils.rm_rf(@tmp)

  def git(*args, dir: @repo)
    out, status = Open3.capture2e('git', '-C', dir, *args)
    assert status.success?, "git #{args.join(' ')}: #{out}"
    out.chomp
  end

  # A text of nil deletes the file.
  def commit(message, **files)
    files.each { |path, text| text ? File.write(File.join(@repo, path), text) : File.delete(File.join(@repo, path)) }
    git('add', '--', *files.keys)
    git('commit', '-q', '-m', message)
    git('rev-parse', 'HEAD')
  end

  # Answers from files, like GitHub does for a commit it has never seen, and
  # for an empty file with a failure of its own.
  def fake_gh
    tool('gh', <<~SH)
      file="#{@tmp}/github/$(printf '%s' "${2%%\\?*}" | tr / _)"
      [ -e "$file" ] || { echo "gh: No commit found for SHA (HTTP 422)" >&2; exit 1; }
      [ -s "$file" ] || { echo "gh: Bad Gateway (HTTP 502)" >&2; exit 1; }
      cat "$file"
    SH
  end

  # Says what this machine says, but with the next load, and the last one again
  # and again. The real load must not decide how long a test takes.
  def fake_uptime
    tool('uptime', <<~SH)
      cd '#{@tmp}'
      /usr/bin/uptime | sed -E "s/(averages?: )[0-9.]+/\\1$(head -1 load).00/"
      [ "$(wc -l < load)" -eq 1 ] || { tail -n +2 load > rest && mv rest load; }
    SH
  end

  def load_is(*averages) = File.write(File.join(@tmp, 'load'), averages.map { |average| "#{average}\n" }.join)

  def tool(name, script)
    path = File.join(@tmp, 'bin', name)
    File.write(path, "#!/bin/bash\n#{script}")
    File.chmod(0o755, path)
  end

  def github(path, answer) = File.write(File.join(@tmp, 'github', "repos/asonas/#{@on_github}/#{path}".tr('/', '_')), JSON.generate(answer))

  def main_is(commit) = github('git/ref/heads/main', 'object' => { 'sha' => commit })

  # The checks on GitHub => conclusion, and nil for one that still runs. A
  # commit without any was never pushed.
  def checks(runs, statuses = {}, tip: @tip)
    github("commits/#{tip}/status", 'total_count' => statuses.size, 'statuses' => statuses.map { |name, state| { 'context' => name, 'state' => state } })
    return if runs.empty?

    github("commits/#{tip}/check-runs", 'total_count' => runs.size,
                                        'check_runs' => runs.map { |name, result| { 'name' => name, 'status' => result ? 'completed' : 'in_progress', 'conclusion' => result } })
  end

  def evidence(*args, dir: @repo, by: 'land-widget')
    out, err, status = Open3.capture3({ 'PATH' => "#{@tmp}/bin:#{ENV['PATH']}", 'LC_ALL' => 'C', 'MUSE_TASK_SELF' => by, 'CLAUDE_CONFIG_DIR' => @tmp }, RbConfig.ruby, SCRIPT, *args, chdir: dir)
    [out + err, status.exitstatus]
  end

  def assert_evidence(expected, *args, **options)
    out, code = evidence(*args, **options)
    assert_equal expected, code, out
    out
  end

  def checkout(commit = @tip)
    path = File.join(@tmp, "check-#{Dir.children(@tmp).size}")
    git('worktree', 'add', '-q', '--detach', path, commit)
    path
  end

  def ruby(file) = ['--', RbConfig.ruby, file]

  def script(text) = ['--', RbConfig.ruby, '-e', text]

  def records(commit = @tip) = Dir[File.join(@repo, '.git/evidence', commit, '*.json')].sort.map { |file| JSON.parse(File.read(file)) }

  def last(kind) = records.reverse.find { |record| record['kind'] == kind }

  def assert_untouched(dir)
    assert_empty git('status', '--porcelain', dir: dir), 'a planted bug stayed in the files'
  end

  def review(tip: @tip, **changes)
    lines = { 判定: '入れてよい', 変更: '会員は 100 円を超えると 10 円引きになる', 場所: 'discount', 入ると動く物: 'なし', 間違っていたら: '値段が 10 円ずれる。revert 1 回で戻る',
              確かめた: '会員でない人の値段が変わらない事を、画面で見た', 見ていない: 'なし' }.merge(changes)
    path = File.join(@tmp, "review-#{tip}.md")
    File.write(path, "# 判定\n\n#{lines.compact.map { |key, value| "- #{key}: #{value}" }.join("\n")}\n\n## 根拠\n\n- 判定: 前の物\n")
    path
  end

  def waiting(**changes)
    { 判定: 'まだ入れない', 理由: '合計が小数になる', 直し方: '1 円未満を切り捨てる', 次: '作った役が直している。済んだら確かめ直し、入れてよいかをここで聞く',
      'asonas がする事': 'なし。' }.merge(changes)
  end

  def card(dir: @repo, **changes) = evidence('card', review(**changes), dir: dir)

  def verify(**changes) = evidence('verify', review(**changes))

  def assert_ready(pattern = //, **changes)
    out, code = card(**changes)
    assert_equal 0, code, out
    assert_match(/\A\*\*入れてよい\*\*/, out)
    assert_match pattern, out
    out
  end

  def refute_ready(pattern, **changes)
    out, code = card(**changes)
    assert_equal 2, code, "called ready: #{out}"
    assert_match pattern, out
    refute_match(/\*\*入れてよい\*\*/, out)
  end

  # A change with all that it needs to be called ready.
  def prove(tip = @tip)
    dir = checkout(tip)
    assert_evidence 0, 'plan', '全テスト', dir: dir
    assert_evidence 0, 'run', '--label', '全テスト', *ruby('price_test.rb'), dir: dir
    assert_evidence 0, 'mutate', '--base', @base, *ruby('price_test.rb'), dir: dir
    dir
  end

  # The repository where a change may enter main before asonas has seen the card.
  def in_noren
    @on_github = 'Noren'
    git('remote', 'set-url', 'origin', 'git@github.com:asonas/Noren.git')
    main_is(@base)
    checks({})
    allow(JSON.parse(assert_evidence(0, 'unasked')[/^".*"$/]))
  end

  # What asonas has allowed in auto mode.
  def allow(*rules) = File.write(File.join(@tmp, 'settings.json'), JSON.generate('autoMode' => { 'allow' => ['$defaults', *rules] }))

  def unasked(**changes) = { 聞かない理由: '値段の計算だけで、認証、データ、配布に触れない' }.merge(changes)

  # Puts the change on top of others that went in unasked, longer ago than
  # records are kept.
  def landed_unasked(count)
    count.times do |number|
      @base = git('commit-tree', '-p', @base, '-m', "Change #{number}", "#{@base}^{tree}")
      folder = File.join(@repo, '.git/evidence', @base)
      FileUtils.mkdir_p(folder)
      File.write(File.join(folder, '0001.json'), JSON.generate('id' => 1, 'kind' => 'verify', 'commit' => @base, 'at' => "2026-11-#{10 + number}T10:00:00+09:00",
                                                               'unasked' => true, 'lines' => { '変更' => "#{number} 番目の変更" }))
      File.utime(Time.at(0), Time.at(0), folder)
    end
    git('rebase', '-q', @base)
    @tip = git('rev-parse', 'HEAD')
    main_is(@base)
    checks({})
  end

  def plant(dir, text, note: 'a bug', check: ruby('price_test.rb'), path: 'price.rb', minutes: '10')
    File.write(File.join(dir, path), text)
    evidence('plant', '--note', note, '--minutes', minutes, *check, dir: dir)
  end

  def test_run_records_only_what_the_commit_holds
    assert_evidence 0, 'run', '--label', '全テスト', *ruby('price_test.rb')
    assert_equal ['全テスト', 3, 'land-widget', true, false, {}], records.last.values_at('label', 'tests', 'by', 'ok', 'running', 'given')
    assert_includes 0..60, records.last['seconds'], 'mutate gives a check with a bug three times as long'
    # A role may keep a test for itself, and only the record tells later what was in it.
    kept = File.join(File.realpath(@tmp), 'kept_test.rb')
    File.write(kept, CHECK.sub("require_relative 'price'", "require '#{@repo}/price'"))
    assert_evidence 0, 'run', *ruby(kept)
    assert_equal({ kept => File.read(kept) }, records.last['given'])

    File.write(File.join(@repo, 'price.rb'), "#{CODE}# unfinished\n")
    assert_match(/the worktree is not what #{@tip[0, 7]} holds/, assert_evidence(2, 'run', *ruby('price_test.rb')))
    git('checkout', '-q', '--', 'price.rb')
    File.write(File.join(@repo, 'helper.rb'), '# not committed')
    assert_evidence 2, 'run', *ruby('price_test.rb')
    assert_equal 2, records.size, 'a check of something else was recorded for this commit'
  end

  def test_an_end_without_an_error_is_not_enough_to_pass
    assert_evidence 2, 'run', *script("puts '0 runs, 0 assertions, 0 failures, 0 errors, 0 skips'")
    assert_evidence 2, 'run', *script("puts '2 runs, 0 assertions, 0 failures, 0 errors, 2 skips'")
    # As when a pipe hides how the tests ended.
    assert_evidence 2, 'run', *script("puts '2 runs, 2 assertions, 1 failures, 0 errors, 0 skips'")
    assert_evidence 2, 'run', '--', '/usr/bin/touch', 'made-by-the-check'
    assert_equal [false], records.map { |record| record['ok'] }.uniq
  end

  def test_a_check_that_hangs_is_stopped_with_everything_it_started
    alive = File.join(@tmp, 'alive')
    # The grandchild leaves the process group, as xctest does under swift test.
    child = "loop { File.write(ARGV[0], Time.now.to_f.to_s); sleep 0.05 }"
    out = assert_evidence(1, 'run', '--minutes', '0.02', *script("Process.wait(spawn(RbConfig.ruby, '-e', #{child.dump}, #{alive.dump}, pgroup: true))"))
    assert_match(/stopped at the time limit/, out)
    last = File.read(alive)
    sleep 0.3
    assert_equal last, File.read(alive), 'a child of the check still runs'
  end

  def test_mutate_tells_whether_a_test_notices
    dir = checkout
    out = assert_evidence(0, 'mutate', '--base', @base, *ruby('price_test.rb'), dir: dir)
    assert_match(/the old code of price\.rb: caught/, out)
    assert_match(/plant your own where it matters: price\.rb:1$/, out)
    assert_match(/\tok\tmutate\tthe old code of price\.rb: caught/, evidence('show', @tip).first)
    assert_untouched dir

    @tip = commit('Weaken the test', 'price_test.rb' => WEAK)
    dir = checkout
    out = assert_evidence(1, 'mutate', '--base', @base, *ruby('price_test.rb'), dir: dir)
    assert_match(/the old code of price\.rb: missed/, out)
    assert_match(/missed price\.rb:2 .* =>  /, out)
    assert_untouched dir
  end

  def test_the_same_change_gets_the_same_bugs_again
    planted = lambda do |commit|
      assert_evidence 0, 'mutate', '--base', @base, '--count', '2', *ruby('price_test.rb'), dir: checkout(commit)
      records(commit).find { |record| record['kind'] == 'mutate' }['bugs'].map { |bug| bug['new'] }
    end
    first = planted.call(@tip)
    assert_equal 2, first.size
    # Otherwise a role could commit until only easy bugs come up.
    assert_equal first, planted.call(commit('Add a note', 'note.md' => 'x', 'price_test.rb' => "#{CHECK}# more\n"))
  end

  def test_bugs_are_never_planted_where_somebody_works
    assert_match(/this worktree is on discount/, assert_evidence(2, 'mutate', '--base', @base, *ruby('price_test.rb')))
    out, code = plant(@repo, WEAK)
    assert_equal 2, code, out
    git('stash', '-q')
    git('switch', '-q', '--detach')
    git('stash', 'pop', '-q')
    assert_match(/this is the main worktree/, plant(@repo, WEAK).first)
    assert_equal WEAK, File.read(File.join(@repo, 'price.rb')), 'the edit of somebody at work is gone'
  end

  # A test that waits for something fails then, as if it had noticed the bug.
  def test_nothing_is_planted_while_the_machine_is_too_busy
    dir = checkout
    mutate = ->(minutes) { ['mutate', '--base', @base, '--minutes', minutes, *ruby('price_test.rb')] }
    load_is(9999)
    assert_match(/too busy/, assert_evidence(2, *mutate['0.02'], dir: dir))
    out, code = plant(dir, CODE.sub('10', '20'), minutes: '0.02')
    assert_equal [2, true, nil], [code, out.include?('too busy'), last('plant')]
    git('checkout', '-q', '--', 'price.rb', dir: dir)

    load_is(9999, 1)
    assert_match(/waits/, assert_evidence(0, *mutate['5'], dir: dir))
    load_is(1, 1, 9999)
    assert_evidence 0, *mutate['0.05'], dir: dir
    assert_equal 1, last('mutate')['bugs'].size, 'it went on when the load was high again'

    tool('uptime', 'echo up 1 day')
    assert_match(/does not tell how busy/, assert_evidence(2, *mutate['0.05'], dir: dir))
  end

  # Neither a file that no longer loads nor a check that never ends was noticed by a test.
  def test_only_a_failed_test_catches_a_bug
    dir = checkout
    assert_equal 2, plant(dir, 'def price(').last
    assert_equal 'broke', last('plant')['result']
    waits = "puts '1 runs, 1 assertions, 0 failures, 0 errors, 0 skips'; sleep 60 if File.read('price.rb').include?('sleep')"
    File.write(File.join(dir, 'price.rb'), '# sleep')
    assert_evidence 2, 'plant', '--note', 'never ends', '--minutes', '0.01', *script(waits), dir: dir
    assert_equal 'hung', last('plant')['result']
    # But one that had failed before that did notice it.
    File.write(File.join(dir, 'price.rb'), '# sleep')
    assert_evidence 0, 'plant', '--note', 'fails, then hangs', '--minutes', '0.01', *script("puts 'test a ... FAILED' if File.read('price.rb').include?('sleep'); STDOUT.flush; #{waits}"), dir: dir
    # What a failed test looks like can be told for a tool that is not known here.
    says = script("if File.read('price.rb').include?('sleep') then puts 'BAD a'; exit 1 end")
    [[2, 'broke', []], [0, 'caught', ['--failed', '^BAD (.+)', '--unconfined', 'reads a server']]].each do |status, result, options|
      File.write(File.join(dir, 'price.rb'), '# sleep')
      assert_evidence status, 'plant', '--note', 'another tool', *options, *says, dir: dir
      assert_equal result, last('plant')['result']
    end
    assert_equal 'no: reads a server', last('plant')['confined']
    assert_match(/say why/, assert_evidence(2, 'plant', '--note', 'x', '--unconfined', ' ', *says, dir: dir))
    # And a check that fails anyway notices nothing.
    out, code = plant(dir, WEAK, check: script("puts 'test a ... FAILED'; exit 1"))
    assert_equal 2, code
    assert_match(/fails without a bug/, out)
    assert_equal [false, false], last('plant').values_at('sound', 'ok')
    assert_untouched dir
  end

  def test_a_bug_that_does_not_compile_proves_nothing
    git('switch', '-q', 'main')
    base = commit('Start in Swift', 'Price.swift' => "func price() -> Int { 1 }\n")
    tip = commit('Change it', 'Price.swift' => "func price() -> Int {\n    if on == true { return 2 }\n    return 1\n}\n")
    assert_match(/--build is needed for Price\.swift/, assert_evidence(2, 'mutate', '--base', base, '--', '/usr/bin/true', dir: checkout(tip)))
    out = assert_evidence(2, 'mutate', '--base', base, '--build', 'git diff --quiet', '--', '/usr/bin/true', dir: checkout(tip))
    assert_match(/the old code of Price\.swift: unbuilt/, out)
    assert_match(/small bugs: \d+ unbuilt, of/, out)
    assert_match(/plant your own where it matters: Price\.swift:1,3$/, out)
    out, code = plant(checkout(tip), "func price() {}\n", path: 'Price.swift')
    assert_equal 2, code
    assert_match(/--build is needed for Price\.swift/, out)
    # Otherwise every bug would seem not to build.
    assert_match(/fails here without a bug/, assert_evidence(2, 'mutate', '--base', base, '--build', 'false', '--', '/usr/bin/true', dir: checkout(tip)))
    # A build that has nothing to compile does not tell whether it could.
    dir = checkout(tip)
    built = File.join(@tmp, 'built')
    { built => 60, File.join(dir, 'Price.swift') => 120 }.each { |path, age| FileUtils.touch(path, mtime: Time.now - age) }
    assert_match(/fails here without a bug/, assert_evidence(2, 'mutate', '--base', base, '--build', "! [ Price.swift -nt #{built} ]", '--', '/usr/bin/true', dir: dir))
  end

  # A bug may switch off what keeps a test away from the real files.
  def test_a_planted_bug_cannot_write_outside_the_worktree
    sandboxed = MAC && Open3.capture2e('/usr/bin/sandbox-exec', '-p', '(version 1)(allow default)', '/usr/bin/true').last.exitstatus == 71
    skip 'the sandbox around this test lets it write to the home folder' if sandboxed && HOME_IS_OPEN
    outside = File.join(Dir.home, ".evidence-test-outside-#{Process.pid}")
    git('switch', '-q', 'main')
    base = commit('Start', 'safe.rb' => "SAFE = nil\n")
    tip = commit('Keep to the worktree', 'safe.rb' => "SAFE = true\n", '.gitignore' => "x.tmp\n", 'safe_test.rb' => <<~RUBY)
      require_relative 'safe'
      File.write(SAFE ? 'x.tmp' : #{outside.dump}, 'x') rescue (puts '1 runs, 0 assertions, 0 failures, 1 errors, 0 skips'; exit 1)
    RUBY
    out, code = evidence('mutate', '--base', base, *ruby('safe_test.rb'), dir: checkout(tip))
    refute File.exist?(outside), 'a planted bug wrote outside the worktree'
    assert_equal 0, code, out
  ensure
    FileUtils.rm_f(outside) if outside
  end

  # Whoever reaches Docker can stop what the machine serves.
  def test_a_planted_bug_cannot_reach_the_services_of_a_linux_machine
    skip 'other systems confine it in another way' unless RUBY_PLATFORM.include?('linux')
    service = TCPServer.new('127.0.0.1', 0)
    look = <<~RUBY
      require 'socket'
      puts Dir.children('/run')
      TCPSocket.new('127.0.0.1', #{service.addr[1]}) rescue puts 'refused'
      Process.kill(0, #{Process.pid}) rescue puts 'alone'
    RUBY
    out, = Open3.capture2e(RbConfig.ruby, '-r', SCRIPT, '-e', 'exec(*Evidence.confinement(Dir.pwd), *ARGV)', RbConfig.ruby, '-e', look, chdir: @repo)
    assert_equal "refused\nalone\n", out
  end

  def test_plant_takes_the_edit_back_out_and_keeps_it
    dir = checkout
    out, code = plant(dir, CODE.sub('&& member', ''), note: '会員かどうかを見ない')
    assert_equal 0, code, out
    assert_untouched dir
    assert_match(/^-.*&& member/, last('plant')['patch'])

    File.write(File.join(dir, 'price_test.rb'), WEAK)
    out, code = plant(dir, CODE.sub('&& member', ''))
    assert_equal 2, code
    assert_match(/edit of one committed file/, out)
    assert_equal WEAK, File.read(File.join(dir, 'price_test.rb')), 'an edit is gone although nothing was tried'
  end

  # Passes without a bug, and waits to be killed with one.
  def kill_with_a_bug_in(dir, wait_if: "%w[price.rb tax.rb].any? { |path| File.read(path) != File.read(File.join(#{@repo.dump}, path)) }")
    started = File.join(@tmp, 'started')
    wait = "if #{wait_if} then File.write(#{started.dump}, ''); sleep 5 end"
    pid = spawn({ 'MUSE_TASK_SELF' => 'land-widget' }, RbConfig.ruby, SCRIPT, 'mutate', '--base', @base, *script(wait), chdir: dir, out: File::NULL, err: File::NULL)
    200.times { File.exist?(started) ? break : sleep(0.05) }
    Process.kill(:KILL, pid)
    Process.wait(pid)
    refute_empty git('status', '--porcelain', dir: dir), 'the bug was not in place, so this tests nothing'
  end

  # Claude Code ends a command that takes too long in this way.
  def test_an_interrupted_check_stops_and_its_bug_is_taken_out
    dir = checkout
    alive = File.join(@tmp, 'alive')
    File.write(File.join(dir, 'price.rb'), WEAK)
    check = "loop { File.write(#{alive.dump}, Time.now.to_f.to_s); sleep 0.05 }"
    pid = spawn(RbConfig.ruby, SCRIPT, 'plant', '--note', 'a bug', *script(check), chdir: dir, out: File::NULL, err: File::NULL)
    200.times { File.exist?(alive) ? break : sleep(0.05) }
    Process.kill(:TERM, pid)
    Process.wait(pid)
    assert_untouched dir
    last = File.read(alive)
    sleep 0.3
    assert_equal last, File.read(alive), 'the check still runs'
  end

  def test_bugs_left_by_a_killed_run_are_taken_out_first
    @base = commit('Add a tax', 'tax.rb' => "TAX = 8\n")
    @tip = commit('Raise the tax', 'tax.rb' => "TAX = 10\n", 'price.rb' => "#{CODE}# x\n")
    dir = checkout
    kill_with_a_bug_in(dir)
    # As if it had been killed in the middle of a write.
    File.write(File.join(dir, 'tax.rb'), 'TAX')
    assert_match(/took out the bug/, assert_evidence(0, 'run', *ruby('price_test.rb'), dir: dir))
    refute_match(/took out the bug/, assert_evidence(0, 'run', *ruby('price_test.rb'), dir: dir))
    assert_untouched dir
    assert_match(/STOPPED, or still running\tmutate/, evidence('show', dir: dir).first)
  end

  def test_a_killed_run_keeps_what_the_check_had_missed
    # Without a bug, with the old code, with the first small bug and in the second one.
    count = File.join(@tmp, 'count')
    kill_with_a_bug_in(checkout, wait_if: "File.write(#{count.dump}, 'x', mode: 'a') && File.size(#{count.dump}) == 4")
    assert_equal %w[missed missed], [last('mutate')['old'], *last('mutate')['bugs']].map { |bug| bug['result'] }
  end

  def test_what_changed_after_a_killed_run_is_left_alone
    @base = commit('Add a tax', 'tax.rb' => "TAX = 8\n")
    @tip = commit('Raise the tax', 'tax.rb' => "TAX = 10\n", 'price.rb' => "#{CODE}# x\n")
    dir = checkout
    kill_with_a_bug_in(dir)
    now = -> { %w[tax.rb price.rb].map { |path| File.read(File.join(dir, path)) } }
    File.write(File.join(dir, 'tax.rb'), "TAX = 0 # somebody else\n")
    assert_match(/tax\.rb changed after a bug was planted there/, assert_evidence(2, 'run', *ruby('price_test.rb'), dir: dir))
    assert_equal ["TAX = 0 # somebody else\n", "#{CODE}# x\n"], now.call
    # The file that is back belongs to its owner again, who may empty it.
    File.write(File.join(dir, 'price.rb'), '')
    assert_match(/tax\.rb changed after a bug was planted there/, assert_evidence(2, 'run', *ruby('price_test.rb'), dir: dir))
    assert_equal ["TAX = 0 # somebody else\n", ''], now.call
  end

  def test_the_card_tells_what_the_machine_did
    dir = prove
    # What does not even load says nothing about the tests, so it is not counted.
    assert_equal 2, plant(dir, 'def price(').last
    assert_equal <<~CARD, assert_ready
      **入れてよい** widget: 会員は 100 円を超えると 10 円引きになる

      - 入ると動く物: なし
      - 間違っていたら: 値段が 10 円ずれる。revert 1 回で戻る
      - 確かめた: 会員でない人の値段が変わらない事を、画面で見た
      - 見ていない: なし
      - 検査: 全テスト 3 件が通った。CI は動いていない
      - 見張り: 変更を元に戻すと、テストが落ちる。わざと #{last('mutate')['bugs'].size} 通りに壊すと、どれもテストが落ちる

      widget の main に、discount の #{@tip[0, 7]} を早送りして push してよいですか？
    CARD
  end

  def test_a_planned_check_has_to_pass_in_this_session
    dir = checkout
    evidence('mutate', '--base', @base, *ruby('price_test.rb'), dir: dir)
    refute_ready(/no check is planned/)
    assert_evidence 0, 'plan', '全テスト', dir: dir
    refute_ready(/全テスト was not run by this session/)
    evidence('run', '--label', '全テスト', *ruby('price_test.rb'), dir: dir, by: 'exec-widget')
    refute_ready(/全テスト was not run by this session/)
    evidence('run', '--label', '全テスト', *ruby('price_test.rb'), dir: dir)
    assert_ready
    evidence('run', '--label', '全テスト', '--', '/usr/bin/false', dir: dir)
    refute_ready(/全テスト failed the last time/)
    evidence('run', '--label', '全テスト', '--', '/no/such/check', dir: dir)
    refute_ready(/全テスト failed the last time/)
    evidence('run', '--label', '全テスト', *ruby('price_test.rb'), dir: dir)
    assert_ready(/全テスト 3 件（2 回落ちた後、別のコマンドで）が通った/)
    assert_match(/only a session that muse-task started/, evidence('card', review, by: '').first)
  end

  # A task runner that skips a test because nothing has changed ends well, too.
  def test_the_card_tells_when_nobody_counted_the_tests
    dir = prove
    assert_match(/全テスト: no test was counted, /, assert_evidence(0, 'run', '--label', '全テスト', '--', '/usr/bin/true', dir: dir))
    assert_evidence 0, 'plan', 'ビルド', dir: dir
    assert_evidence 0, 'run', '--label', 'ビルド', '--', '/usr/bin/true', dir: dir
    assert_ready(/^- 検査: 全テスト（件数は不明）、ビルドが通った/)
  end

  # Otherwise the check that failed could be left out without a word.
  def test_a_dropped_check_is_shown_with_the_reason
    prove
    assert_evidence 0, 'plan', 'Windows の全テスト'
    refute_ready(/Windows の全テスト was not run/)
    assert_evidence 2, 'plan', '--drop', 'Windows の全テスト'
    assert_evidence 0, 'plan', '--drop', 'Windows の全テスト', '--why', 'Windows のマシンが止まっている'
    assert_ready(/^- 見ていない: Windows の全テストは外した（Windows のマシンが止まっている）$/)

    @tip = commit('Answer the review', 'price_test.rb' => "#{CHECK}# more\n")
    checks({})
    refute_ready(/全テスト was not run by this session at #{@tip[0, 7]}/)
  end

  def test_a_missed_bug_does_not_go_away_by_trying_less
    @tip = commit('Weaken the test', 'price_test.rb' => WEAK, 'strong_test.rb' => CHECK)
    checks({})
    dir = checkout
    evidence('plan', '全テスト', dir: dir)
    evidence('run', '--label', '全テスト', *ruby('price_test.rb'), dir: dir)
    assert_evidence 1, 'mutate', '--base', @base, *ruby('price_test.rb'), dir: dir
    assert_evidence 1, 'mutate', '--base', @base, '--count', '1', *ruby('price_test.rb'), dir: dir
    assert_evidence 2, 'mutate', '--base', @base, '--count', '0', *ruby('price_test.rb'), dir: dir
    refute_ready(/見張り has to say why this is enough: 変更を元に戻しても、テストが落ちない。わざと (\d+) 通りに壊すと、\1 通りはテストが落ちない/)
    refute_ready(/見張り has to say/, 見張り: 'なし')
    assert_ready(/通りはテストが落ちない。値段は毎月の照合で分かる$/, 見張り: '値段は毎月の照合で分かる')

    assert_equal 1, plant(dir, CODE.sub('10', '20')).last
    refute_ready(/見張り has to say/)
    assert_evidence 0, 'mutate', '--base', @base, *ruby('strong_test.rb'), dir: dir
    refute_ready(/変更を元に戻すと、テストが落ちる。わざと \d+ 通りに壊すと、1 通りはテストが落ちない/)
    # A test that only the lander has is gone when the price changes the next time.
    kept = File.join(@tmp, 'kept_test.rb')
    File.write(kept, CHECK.sub("require_relative 'price'", "require './price'"))
    assert_equal 0, plant(dir, CODE.sub('10', '20'), check: ruby(kept)).last
    refute_ready(/1 通りはテストが落ちない/)
    assert_equal 0, plant(dir, CODE.sub('10', '20'), check: ruby('strong_test.rb')).last
    assert_ready(/どれもテストが落ちる/)
  end

  # Whatever evidence cannot break has to be explained: deleted code, and
  # languages that it does not know.
  def test_the_card_does_not_take_unknown_changes_for_none
    @tip = commit('Remove the old script', 'old.sh' => nil)
    checks({})
    prove
    refute_ready(/1 ファイルは壊して試していない \(old\.sh\)/)
  end

  def test_a_change_of_documents_needs_no_plan
    git('switch', '-q', '--detach', @base)
    git('switch', '-q', '-C', 'discount')
    @tip = commit('Explain the prices', 'README.md' => 'x')
    checks({})
    assert_ready(/^- 検査: 文書だけの変更で、動かした検査は無い。CI は動いていない\n- 見張り: 文書だけの変更$/)
  end

  def test_the_lander_has_to_say_it_briefly_and_completely
    prove
    refute_ready(/確かめた is empty/, 確かめた: '<一番大事な約束>')
    refute_ready(/入ると動く物 is empty/, 入ると動く物: nil)
    assert_ready(/あ{50}/, 変更: 'あ' * 50)
    refute_ready(/変更 has 51 characters; 50 fit/, 変更: 'あ' * 51)
    # asonas opens it from another folder.
    %w[price.rb /no/such/picture.png].each { |path| refute_ready(/画像 is not the absolute path of a file: #{path}/, 画像: path) }
    assert_ready(/^- 画像: #{SCRIPT}\n- 試すなら: アプリを開いて、; を押す\n- こちらで決めた事: 端数は切り捨てる\n- 見ていない/,
                 画像: SCRIPT, 試すなら: 'アプリを開いて、; を押す', こちらで決めた事: '端数は切り捨てる')
    refute_ready(/試すなら has 201 characters; 200 fit/, 試すなら: 'あ' * 201)
  end

  def test_the_card_reads_the_checks_on_github
    prove
    # Not to know is something else than to know that there are none.
    unread = File.join(@tmp, 'github', "repos_asonas_widget_commits_#{@tip}_check-runs")
    File.write(unread, '')
    refute_ready(/check-runs.*HTTP 502/)
    File.delete(unread)
    evidence('plan', 'CI: ios')
    refute_ready(/the check ios on GitHub is not there/)
    checks({ 'ios' => nil })
    refute_ready(/the check ios on GitHub is in_progress/)
    checks({ 'ios' => 'skipped', 'lint' => 'success' })
    refute_ready(/the check ios on GitHub is skipped/)
    checks({ 'ios' => 'success', 'lint' => 'success' }, { 'deploy' => 'failure' })
    refute_ready(/CI has not passed: deploy \(failure\)/)
    evidence('plan', '--drop', 'CI: deploy', '--why', '前から落ちている')
    assert_ready(/CI の deployは外した（前から落ちている）\n- 検査: 全テスト 3 件が通った。CI の 2 個も通った/)
  end

  def test_the_card_stops_when_something_has_moved
    prove
    assert_ready
    later = commit('Go on after the review', 'more.md' => 'x')
    refute_ready(/discount is at #{later[0, 7]} now, not at #{@tip[0, 7]}/)
    git('update-ref', 'refs/heads/discount', @tip)
    main_is(@tip)
    refute_ready(/main already holds #{@tip[0, 7]}/)
    git('switch', '-q', 'main')
    main_is(commit('Land something else', 'other.md' => 'x'))
    refute_ready(/main is at \h{7} now, and #{@tip[0, 7]} does not contain it/)
  end

  def test_the_card_refuses_a_commit_without_a_good_signature
    git('config', 'commit.gpgsign', 'false')
    @tip = commit('Forget to sign', 'price_test.rb' => "#{CHECK}# more\n")
    checks({})
    prove
    refute_ready(/not signed: #{@tip[0, 7]}/)
    # As in a sandbox that hides the keys.
    git('config', 'gpg.ssh.allowedSignersFile', '/no/such/file')
    refute_ready(/its key cannot be read here: #{git('rev-parse', '--short', "#{@tip}^")}/)
  end

  def test_the_card_names_the_pull_request
    prove
    pull = { 'state' => 'open', 'base' => { 'ref' => 'main' }, 'head' => { 'sha' => @tip } }
    github('pulls/12', pull)
    assert_ready(/widget の PR #12（#{@tip[0, 7]}）を main にマージしてよいですか？\n\z/, 場所: 'PR #12')
    github('pulls/12', pull.merge('state' => 'closed'))
    refute_ready(/PR #12 is closed/, 場所: 'PR #12')
    github('pulls/12', pull.merge('base' => { 'ref' => 'release' }))
    refute_ready(/PR #12 goes to release, not to main/, 場所: 'PR #12')
  end

  def test_a_question_does_not_claim_that_the_rest_is_ready
    question = { 判定: '判断が必要', 問い: '小計と合計のどちらで 100 円を数えますか？ 小計を勧めます。' }
    out, code = card(**question)
    assert_equal 0, code, out
    assert_match(/\A\*\*判断が必要\*\* widget/, out)
    assert_match(/^- 検査: 要る検査は、まだ揃っていない$/, out)
    assert_match(/小計を勧めます。$/, out)
    refute_match(/push してよいですか|全テスト/, out)
    prove
    assert_match(/^- 検査: 全テスト 3 件が通った/, card(**question).first)
  end

  def test_what_is_not_ready_tells_how_it_goes_on
    out, code = card(**waiting(場所: nil, 確かめた: nil))
    assert_equal [0, <<~CARD], [code, out]
      **まだ入れない** widget: 会員は 100 円を超えると 10 円引きになる

      - 理由: 合計が小数になる
      - 直し方: 1 円未満を切り捨てる
      - 次: 作った役が直している。済んだら確かめ直し、入れてよいかをここで聞く
      - asonas がする事: なし。直し方を変えたい時は番頭に伝える
    CARD
    %w[理由 直し方 次 asonas\ がする事].each do |line|
      assert_match(/this cannot be shown as まだ入れない:\n  #{line} is empty$/, card(**waiting(line.to_sym => nil)).first)
    end
    assert_match(/only what is 入れてよい can enter main/, verify(**waiting).first)
  end

  # Nothing may hide that asonas has to answer about the change ahead of this one.
  def test_a_change_behind_another_one_tells_what_that_one_needs_from_asonas
    behind = waiting(次: '返品の変更が入ったら、取り込んで確かめ直す', 'asonas がする事': '返品の変更に、Rex の widget のタブで答える')
    assert_match(/^- asonas がする事: 返品の変更に、Rex の widget のタブで答える。直し方を変えたい時は番頭に伝える$/, card(**behind).first)
    assert_match(/^- 直し方: なし\n- 次: .*\n- asonas がする事: 返品の変更に、Rex の widget のタブで答える$/, card(**behind, 直し方: 'なし').first)
  end

  def test_verify_holds_only_for_what_asonas_saw
    dir = prove
    assert_match(/no card was printed/, verify.first)
    assert_ready
    assert_equal 0, verify.last, verify.first
    evidence('run', '--label', '全テスト', *ruby('price_test.rb'), dir: dir)
    assert_equal 0, verify.last, 'running a check again is no reason to ask again'
    assert_match(/not seen this as it is now, so print it and ask again: 見ていない/, verify(見ていない: '返品の時の値段').first)
    evidence('run', '--label', '全テスト', '--', '/usr/bin/false', dir: dir)
    assert_match(/全テスト failed the last time/, verify.first)
    evidence('run', '--label', '全テスト', *ruby('price_test.rb'), dir: dir)

    # What was new on main is in the change already, but asonas has not seen that.
    git('switch', '-q', 'main')
    main_is(@base = git('commit-tree', '-S', '-p', @base, '-m', 'Same files', "#{@base}^{tree}"))
    git('switch', '-q', 'discount')
    git('merge', '-q', '--no-edit', '-S', @base)
    @tip = git('rev-parse', 'HEAD')
    checks({})
    prove
    assert_match(/no card was printed/, verify.first)
  end

  # The same commit may wait on another branch, or in another pull request.
  def test_verify_holds_only_for_the_place_in_the_question
    prove
    git('branch', 'discount-again')
    assert_ready
    assert_match(/print it and ask again: 場所$/, verify(場所: 'discount-again').first)
  end

  def test_verify_holds_only_for_the_checks_on_the_card
    dir = prove
    assert_ready
    checks({ 'build' => 'success' })
    assert_equal 0, verify.last, 'GitHub has only become surer since'

    evidence('run', '--label', '全テスト', '--', '/usr/bin/true', dir: dir)
    assert_match(/print it and ask again: 検査$/, verify.first)
    kept = File.join(@tmp, 'kept_test.rb')
    count = "puts '3 runs, 5 assertions, 0 failures, 0 errors, 0 skips'\n"
    sub = File.join(dir, 'sub').tap { |path| FileUtils.mkdir(path) }
    # One thing changes at a time, and never the count that the card tells.
    [[script(count), dir], [script(count), sub], [ruby(kept), sub, "# a kept test\n"], [ruby(kept), sub, "# less of it\n"]].each do |command, place, text|
      File.write(kept, "#{text}#{count}")
      evidence('run', '--label', '全テスト', *command, dir: place)
      assert_match(/print it and ask again: 検査$/, verify.first, "#{command.last} in #{place}")
      assert_ready(/^- 検査: 全テスト 3 件が通った/)
      assert_equal 0, verify.last, verify.first
    end
    # What was still open may be closed, but nothing that was shown may go.
    assert_evidence 0, 'plan', '画面の検査', dir: dir
    assert_evidence 0, 'run', '--label', '画面の検査', *ruby('price_test.rb'), dir: dir
    assert_equal 0, verify.last, verify.first
  end

  # The answer to a question may be to let the change in as it is, and that
  # answer is all that may be new since the question.
  def test_verify_accepts_the_answer_to_a_question
    dir = prove
    asked = { 見ていない: '本物の電車での通信' }
    answered = asked.merge('asonas の答え': '電車で見ないまま入れる')
    assert_match(/asonas の答え is there, but nobody has answered this question yet/, card(判定: '判断が必要', 問い: 'このまま入れてよいですか？', **answered).first)
    assert_equal 0, card(判定: '判断が必要', 問い: 'このまま入れてよいですか？', **asked).last
    assert_match(/asonas の答え is empty/, verify(**asked).first)
    out, code = verify(**answered)
    assert_equal 0, code, out
    assert_match(/go on only if the answer was to let this in/, out)
    { 変更: '20 円引きになる', 入ると動く物: '本番の DB を移行する', 間違っていたら: '戻せない', 見ていない: '返品の時の値段' }.each do |line, other|
      assert_match(/print it and ask again: #{line}$/, verify(**answered, line => other).first)
    end
    assert_equal 0, card(**waiting).last
    assert_match(/the last card was まだ入れない/, verify(**answered).first)

    assert_equal 0, card(判定: '判断が必要', 問い: 'このまま入れてよいですか？', **asked).last
    assert_equal 1, plant(dir, CODE.sub('> 100', '> 101')).last
    assert_match(/print it and ask again: 見張り$/, verify(**answered, 見張り: '1 円の違いで困る人はいない').first)
  end

  def test_only_noren_takes_a_change_in_unasked
    prove
    assert_ready(/^widget の main に、.*してよいですか？\n\z/, **unasked)
    assert_match(/go on only if the answer was to let this in/, verify(**unasked).first)
    in_noren
    assert_ready(/^Noren の main に、.*してよいですか？\n\z/)
    assert_match(/print it and ask again: 聞かない理由$/, verify(**unasked).first)
    # What is left of the template, or of a question, gives no reason.
    assert_ready(/してよいですか？\n\z/, **unasked(聞かない理由: 'なし'))
    assert_ready(/してよいですか？\n\z/, **unasked(問い: '端数は切り捨てでよいですか？'))

    out = assert_ready(/^- 聞かない理由: 値段の計算だけ.*\n\n聞かずに Noren の main に入れます。試しの 1 件目です。.*\n\z/m, **unasked)
    refute_match(/してよいですか/, out)
    assert_match(/That card asked nothing/, verify(**unasked).first)
  end

  def test_what_went_in_unasked_stays_listed
    in_noren
    prove
    assert_ready(/聞かずに/, **unasked)
    verify(**unasked)
    refute_match(/#{@tip[0, 7]}/, assert_evidence(0, 'unasked'))
    git('update-ref', 'refs/remotes/origin/main', @tip)
    # Somebody finds a fault in it afterwards.
    card(**waiting)
    assert_match(/\t#{@tip[0, 7]}\tまだ知らせていない\t会員は 100 円を超えると.*\t値段が 10 円ずれる/, assert_evidence(0, 'unasked'))
    assert_match(/\t#{@tip[0, 7]}\t知らせた\t/, assert_evidence(0, 'unasked', '--told', @tip[0, 7]))

    # Auto mode may refuse the push, and then asonas is asked after all.
    assert_ready(/してよいですか？\n\z/)
    assert_match(/go on only if the answer was to let this in/, verify.first)
    refute_match(/#{@tip[0, 7]}/, assert_evidence(0, 'unasked'))
  end

  def test_what_everybody_could_read_is_asked_about
    in_noren
    machine = Socket.gethostname[/\A[^.]+/]
    shown = ["#{Dir.home}/plan.md", machine, '192.168.7.20', '100.101.102.103', 'nas.asonas.ts.net', 'yk-20270101-000000-mac', 'git@git.widget.local', '-----BEGIN OPENSSH PRIVATE KEY']
    harmless = ['/Users/someone/plan.md', '127.0.0.1', '10.0.26100.0', 'nas.example.ts.net', 'asonas@mail.example', 'git@github.com', 'icon@2x.png', 'token = "private-error-token"']
    commit('Keep some notes', 'notes.md' => [*shown, *harmless, 'Ask 192.168.7.21.', 'token = "asonas1234asonas5678"', 'password=asonas12'].join("\n"))
    # What is gone at the tip stays in the history.
    commit('Forget the notes', 'notes.md' => nil)
    commit('Rename the script', 'old.sh' => nil, '192.168.7.22.sh' => "echo old\n")
    commit("Tell where: #{Dir.home}/why.md", 'icon.ico' => "\0")
    git('commit', '-q', '--amend', '--no-edit', '--author', 'asonas <asonas@widget.local>')
    @tip = git('rev-parse', 'HEAD')
    checks({})

    out, = card(判定: '判断が必要', 問い: 'このまま入れてよいですか？')
    [*shown, '192.168.7.21（', '192.168.7.22（', 'token = "aso…', 'password=aso…', "#{Dir.home}/why.md（commit の説明", 'asonas@widget.local', '中を読めないファイル（icon.ico'].each { |value| assert_includes out, value }
    [*harmless, 'asonas1234', 'asonas12'].each { |value| refute_includes out, value }
    prove
    assert_ready(/^- 私的かもしれない物: .*、ほか \d+ 件\n\n.*してよいですか？$/, **unasked(見張り: '絵は動きに関わらない'))
  end

  def test_everything_is_asked_about_until_asonas_has_allowed_it
    in_noren
    prove
    assert_ready(/聞かずに/, **unasked)
    allow('Reading github.com/asonas/Noren is allowed')
    assert_match(/print it and ask again: .*聞く理由/, verify(**unasked).first)
    assert_ready(/^- 聞く理由: .*例外が無い\n\n.*してよいですか？\n\z/, **unasked)
    File.delete(File.join(@tmp, 'settings.json'))
    assert_ready(/^- 聞く理由: .*例外が無い\n\n.*してよいですか？\n\z/, **unasked)
  end

  def test_everything_is_asked_about_after_ten_changes
    in_noren
    landed_unasked(9)
    prove
    assert_ready(/試しの 10 件目です/, **unasked)
    verify(**unasked)
    # In main on GitHub, before anything was fetched here.
    main_is(@tip)
    @tip = commit('Tell about the price', 'README.md' => "Members pay less.\n")
    checks({})
    assert_evidence 0, 'run', '--label', '全テスト', *ruby('price_test.rb'), dir: checkout
    assert_ready(/^- 聞く理由: .*10 件を入れ終えた\n\n.*してよいですか？\n\z/, **unasked)
  end

  def test_everything_is_asked_about_after_the_first_regret
    in_noren
    prove
    assert_ready(/聞かずに/, **unasked)
    assert_evidence 0, 'unasked', '--stop', '返品の値段が変わった'
    assert_match(/print it and ask again: .*聞く理由/, verify(**unasked).first)
    assert_ready(/^- 聞く理由: .*返品の値段が変わった\n\n.*してよいですか？\n\z/, **unasked)
  end

  def test_an_answer_does_not_cover_checks_that_were_still_missing
    assert_equal 0, card(判定: '判断が必要', 問い: 'このまま入れてよいですか？').last
    prove
    assert_match(/print it and ask again: 検査, 見張り$/, verify('asonas の答え': 'このまま入れる').first)
    assert_ready(/^- asonas の答え: このまま入れる$/, 'asonas の答え': 'このまま入れる')
    assert_equal 0, verify('asonas の答え': 'このまま入れる').last
    assert_match(/print it and ask again: asonas の答え$/, verify('asonas の答え': '別の答え').first)
  end
end
