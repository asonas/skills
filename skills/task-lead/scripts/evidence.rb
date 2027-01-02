# frozen_string_literal: true

require 'etc'
require 'optparse'
require 'tmpdir'

Encoding.default_external = Encoding::UTF_8

# Runs checks at one commit and keeps what happened, so that what asonas reads
# before a change enters main is what a machine did, not what somebody recalls.
module Evidence
  class Error < StandardError; end

  USAGE = <<~TEXT
    usage: evidence plan NAME...
           evidence plan --drop NAME --why TEXT
           evidence run [--label NAME] [--minutes N] -- COMMAND...
           evidence mutate --base COMMIT [--only PATH] [--count N] [--minutes N]
                           [--build COMMAND] [--failed REGEXP] [--unconfined REASON] -- COMMAND...
           evidence plant --note TEXT [--minutes N]
                          [--build COMMAND] [--failed REGEXP] [--unconfined REASON] -- COMMAND...
           evidence show [COMMIT]
           evidence card REVIEW
           evidence verify REVIEW
           evidence unasked [--told COMMIT,...] [--stop WHY]

    plan     records what the change needs, before you check it. A NAME is the --label of a
             run, or "CI: <name>" for a check on GitHub. The plan also holds for your later
             commits. asonas is shown what you drop, and why.
    run      runs COMMAND at HEAD in a clean worktree and records the result.
    mutate   finds out whether COMMAND notices when the change since COMMIT breaks. First it
             puts the old code back under the new tests, then it plants small bugs in the
             changed lines, one at a time. The same change gets the same bugs again.
    plant    does the same with a bug of your own: your uncommitted edit of one file. It
             takes the edit back out and keeps it in the record.
    show     lists what is recorded for COMMIT, HEAD by default.
    card     prints the message that asks asonas, from the Lander's review-<commit>.md, the
             records and GitHub, or says what is missing.
    verify   tells whether the last card still holds. Run it right before the change enters main.
    unasked  lists the changes that entered main here before asonas had seen their card, and
             whether asonas was told about them since, which --told records. A review with
             聞かない理由 gets a card that asks nothing only in asonas/Noren, ten times, and while
             asonas's auto mode settings hold the exception for it. --stop ends that at once.
    card and verify need GitHub and the keys of signatures, which a sandbox may hide.

    A bug is caught when a test fails, and missed when COMMAND passes. Other endings prove
    nothing. A missed bug stays missed until another check catches it. On the card, only the
    checks in the repository count: a test file from elsewhere is gone later.
    mutate and plant edit files, so they run only in a worktree with a detached HEAD, made
    for checking. If one is killed, the next command there takes its bug out first. They wait
    while the machine is overloaded: a test that fails for want of time has noticed nothing.
    --only   is a file or a folder from the top of the repository. Leave out what COMMAND does
             not build or load. The card tells asonas that nothing was tried there.
    --build  has to succeed with the bug in place; otherwise the bug does not count.
    --failed finds a failed test in the output. XCTest, Swift Testing, cargo test, node --test,
             Vitest, minitest, test-unit, RSpec, unittest, dotnet test and Gradle need none.
    Planted bugs run where they can write only to the worktree, to temporary folders and to
    the caches of build tools, reach only this machine, and cannot read the keychain. On a
    Mac, inside another sandbox such as Claude Code's, that one holds instead. On Linux this
    needs bubblewrap, and they reach only servers that they started themselves: neither Docker
    nor a database that already runs. --unconfined lifts it for checks that cannot run there,
    and is needed on Windows, where nothing confines them.
    On a Mac, a tool that starts a sandbox of its own fails with "sandbox_apply: Operation not
    permitted". swift build and swift test need --disable-sandbox.
    xcodebuild needs these for the build and for the test, and signs without a certificate:
      -IDEPackageSupportDisableManifestSandbox=1 -IDEPackageSupportDisablePluginExecutionSandbox=1
      'OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox'
      CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=

    Records are kept for 30 days in .git/evidence/<commit>, for all worktrees.
    Exit status: 0 passed or every settled bug was caught, 1 failed or a bug was missed,
    2 nothing was proved.
  TEXT

  # A bug larger than this is more likely unfinished work.
  PLANT_LINES = 30
end

require_relative 'evidence_findings'
require_relative 'evidence_mutants'
require_relative 'evidence_tree'

module Evidence
  # One check, and what becomes of it while files hold a bug.
  class Trial
    attr_reader :tree

    def initialize(tree, command, options)
      @tree = tree
      @command = command
      @build = [Evidence.windows? ? 'bash' : '/bin/bash', '-c', options[:build]] if options[:build]
      @failed = options[:failed]
      @unconfined = options[:unconfined]
      @outer = Evidence.sandboxed?
      @within = @unconfined || @outer ? [] : Evidence.confinement(tree.top)
    end

    # What makes it the same check the next time, and where it ran.
    def facts
      { 'dir' => tree.dir, 'command' => @command, 'failed' => @failed&.source, 'given' => tree.given(@command), 'build' => @build&.last,
        'confined' => @unconfined ? "no: #{@unconfined}" : (@outer ? 'by the sandbox around evidence' : 'by evidence') }
    end

    # The check without a bug.
    def sound(label)
      built = tree.run(@build, label: "build #{label}", within: @within) if @build
      built && !built['ok'] ? built : tree.run(@command, label: label, within: @within)
    end

    def with(files, log, title, limit:, **before)
      File.write(log, "\n=== #{title}\n", mode: 'a')
      tree.with_bug(files, **before) do
        next { 'result' => 'unbuilt' } if @build && !child(@build, log, [limit, 600].max).ok?

        outcome = child(@command, log, limit)
        { 'result' => judge(outcome), 'noticed_by' => outcome.output['names'].first(5) }
      end
    end

    private

    def judge(outcome)
      failed = outcome.output['failed'].positive?
      return failed ? 'broke' : 'missed' if outcome.ok?
      return 'caught' if failed

      outcome.late ? 'hung' : 'broke'
    end

    def child(command, log, limit)
      Child.run(command, dir: File.join(tree.top, tree.dir), log: log, limit: limit, within: @within, failed: @failed)
    end
  end

  module_function

  # A sandbox of macOS cannot start another one.
  def sandboxed?
    return false unless mac?

    check = Fiddle::Function.new(Fiddle.dlopen('/usr/lib/libSystem.B.dylib')['sandbox_check'],
                                 [Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP, Fiddle::TYPE_INT], Fiddle::TYPE_INT)
    check.call(Process.pid, nil, 0) == 1
  end

  # Where planted bugs run. A bug can switch off the very line that keeps a
  # test away from real files or a real server.
  def confinement(top)
    raise Error, 'Windows has nothing that confines planted bugs: if this check may run without, say why with --unconfined' if windows?

    caches = %w[Library/Caches/org.swift.swiftpm Library/org.swift.swiftpm .swiftpm .cargo/registry .npm/_cacache]
    writable = [top, File.realpath(Dir.tmpdir), *caches.map { |path| File.join(Dir.home, path) }]
    return bubblewrap([*writable, '/tmp', '/var/tmp']) unless mac?

    writable.push('/private/tmp', '/private/var/tmp', '/private/var/folders', '/dev')
    ['/usr/bin/sandbox-exec', '-p', <<~PROFILE]
      (version 1)
      (allow default)
      (deny file-write*)
      (allow file-write* #{writable.map { |path| "(subpath #{path.dump})" }.join(' ')})
      (deny network-outbound (remote ip "*:*"))
      (allow network-outbound (remote ip "localhost:*"))
      (deny mach-lookup (global-name "com.apple.SecurityServer") (global-name "com.apple.securityd.xpc") (global-name "com.apple.secd"))
    PROFILE
  end

  # Neither a read-only file system nor a network of its own keeps a bug away
  # from the sockets in /run, where Docker, systemd and the keyring listen, or
  # from the other programs of the same user, which it could stop.
  def bubblewrap(writable)
    ['bwrap', '--unshare-pid', '--die-with-parent', '--unshare-net', '--ro-bind', '/', '/', '--dev', '/dev', '--proc', '/proc', '--tmpfs', '/run',
     *writable.flat_map { |path| ['--bind-try', path, path] }, '--']
  end

  # Every file that the change adds, edits or deletes. A moved file counts as two.
  def changed_files(base, tip, dir:, only: 'ACDMRTUXB')
    git('diff', '--name-only', '--no-renames', '-z', "--diff-filter=#{only}", base, tip, dir: dir).split("\0")
  end

  def changed_lines(base, tip, path, dir:)
    git('--literal-pathspecs', 'diff', '--unified=0', '--no-color', '--no-ext-diff', '--no-renames', base, tip, '--', path, dir: dir).b
      .scan(/^@@ -\S+ \+(\d+)(?:,(\d+))? @@/n).flat_map { |first, count| (first.to_i...(first.to_i + (count || 1).to_i)).to_a }
  end

  def findings(store, commit)
    plans = store.records('*').select { |record| record['kind'] == 'plan' }.sort_by { |record| record.values_at('at', 'id') }
    Findings.new(store.records(commit), plans: plans, by: session)
  end

  def plan(argv)
    options = {}
    names = OptionParser.new do |parser|
      parser.on('--drop NAME') { |v| options[:drop] = v.strip }
      parser.on('--why TEXT') { |v| options[:why] = v.strip }
    end.parse(argv).map(&:strip)
    raise Error, 'only a session that muse-task started has a plan' unless session

    dropping = options.values_at(:drop, :why).none? { |text| text.to_s.empty? }
    raise Error, 'give the names of the checks, or --drop NAME --why TEXT' unless names.empty? ? dropping : options.empty?

    tree = Tree.new
    tree.store.start(tree.head, { 'kind' => 'plan', 'needs' => names, 'drops' => dropping ? { options[:drop] => options[:why] } : {}, 'ok' => true })
    found = findings(tree.store, tree.head)
    puts found.needed.map { |name| "needed\t#{name}" }, found.dropped.map { |name, why| "dropped\t#{name}: #{why}" }
    0
  end

  def run(argv)
    options = { minutes: 30.0 }
    command = parse(argv, options) do |parser|
      parser.on('--label NAME') { |v| options[:label] = v.strip }
    end
    tree = Tree.new
    tree.alone do
      tree.require_clean
      report(tree.run(command, label: options[:label], limit: options[:minutes] * 60))
    end
  end

  def mutate(argv)
    options = { count: 12, minutes: 10.0 }
    command = parse(argv, options) do |parser|
      parser.on('--base COMMIT') { |v| options[:base] = commit(v) }
      parser.on('--only PATH') { |v| options[:only] = v.delete_suffix('/') }
      parser.on('--count N', Integer) { |v| options[:count] = v }
      about_bugs(parser, options)
    end
    base = options[:base] or raise Error, '--base is needed'
    tree = Tree.new
    tree.alone do
      tree.require_spare
      tree.require_clean
      files = breakable(tree, base, options[:only])
      raise Error, 'no code has changed there in a language that mutate knows, so plant your own where it matters' if files.empty?

      require_build(files, options[:build])
      require_calm(options)
      trial = Trial.new(tree, command, options)
      # A build skips what has not changed, so a compiler that cannot run here would only show with the first bug.
      files.each { |path| File.utime(nil, nil, File.join(tree.top, path)) }
      before = trial.sound('before planting')
      raise Error, "the check fails here without a bug: #{before['log']}\nIf it needs more than planted bugs may reach, see --unconfined." unless before['ok']

      bugs, bare = small_bugs(tree, base, files)
      record = tree.store.start(tree.head, { 'kind' => 'mutate', 'base' => base, **trial.facts, 'only' => options[:only], 'files' => files, 'possible' => bugs.size,
                                             'bare' => bare, 'old' => nil, 'bugs' => [], 'sound' => false, 'running' => true, 'ok' => false })
      limit = (before['seconds'] * 3) + 20
      put_old_code_back(trial, record, limit: limit)
      plant_small_bugs(trial, bugs, record, options, limit: limit)
      finish(trial, record)
    end
  end

  # The files with changed code that is not a test.
  def breakable(tree, base, only)
    changed_files(base, 'HEAD', dir: tree.top, only: 'AM').select do |path|
      Mutants.code?(path) && !File.symlink?(File.join(tree.top, path)) && (only.nil? || "#{path}/".start_with?("#{only}/"))
    end
  end

  def require_build(files, build)
    compiled = files.find { |path| Mutants.compiled?(path) }
    raise Error, "--build is needed for #{compiled}: a bug that does not compile proves nothing" if compiled && !build
  end

  def require_calm(options)
    raise Error, "the machine was too busy for #{options[:minutes]} minutes, so nothing was planted: try again later" unless calm_by?(clock + (options[:minutes] * 60))
  end

  # A test that waits for something fails when the machine has no time for it,
  # and that would look like a bug that was noticed.
  def calm_by?(deadline)
    return true unless busy?

    warn 'evidence: waits, because the machine is too busy'
    sleep 1 while (still = busy?) && clock < deadline
    !still
  end

  # Far more than one build causes. Otherwise --build would make the next bug wait.
  # Windows keeps no such average.
  def busy?
    return false if windows?

    average = Open3.capture2({ 'LC_ALL' => 'C' }, 'uptime').first[/load averages?: ([\d.]+)/, 1] or raise Error, 'uptime does not tell how busy the machine is'
    average.to_f > 8 * Etc.nprocessors
  end

  # The bugs for the changed lines in their order, and the lines where none fits.
  def small_bugs(tree, base, files)
    bare = {}
    bugs = files.flat_map do |path|
      text = tree.text_at('HEAD', path).force_encoding(Encoding::UTF_8)
      next [] unless text.valid_encoding?

      sites = Mutants.sites(path, text).slice(*changed_lines(base, 'HEAD', path, dir: tree.top))
      bare[path] = sites.select { |_, fitting| fitting.empty? }.keys
      sites.values.flatten
    end
    [Mutants.in_order(bugs), bare.reject { |_, numbers| numbers.empty? }]
  end

  # Added files stay, since a build rarely does without them.
  def put_old_code_back(trial, record, limit:)
    tree = trial.tree
    old = (changed_files(record['base'], 'HEAD', dir: tree.top, only: 'M') & record['files']).to_h { |path| [path, tree.text_at(record['base'], path)] }
    return if old.empty?

    record['old'] = { 'files' => old.keys, **trial.with(old, record['log'], "the code of #{record['base'][0, 7]} in #{old.size} files", limit: limit) }
    tree.store.save(record)
  end

  def plant_small_bugs(trial, bugs, record, options, limit:)
    deadline = clock + (options[:minutes] * 60)
    bugs.each do |bug|
      break if clock > deadline || record['bugs'].count { |tried| tried['result'] != 'unbuilt' } >= options[:count] || !calm_by?(deadline)

      lines = trial.tree.text_at('HEAD', bug.path).force_encoding(Encoding::UTF_8).lines
      lines[bug.number - 1] = bug.new
      place = { 'path' => bug.path, 'line' => bug.number, 'old' => bug.old.strip, 'new' => bug.new.strip }
      record['bugs'] << place.merge(trial.with({ bug.path => lines.join }, record['log'], "#{bug.path}:#{bug.number}\n- #{bug.old.strip}\n+ #{bug.new.strip}", limit: limit))
      trial.tree.store.save(record)
    end
  end

  def plant(argv)
    options = { minutes: 10.0 }
    command = parse(argv, options) do |parser|
      parser.on('--note TEXT') { |v| options[:note] = v.strip }
      about_bugs(parser, options)
    end
    raise Error, '--note has to tell what the bug is' if options[:note].to_s.empty?

    tree = Tree.new
    tree.alone do
      tree.require_spare
      path = edited_file(tree)
      require_build([path], options[:build])
      require_calm(options)
      trial = Trial.new(tree, command, options)
      bug = tree.text(path)
      record = tree.store.start(tree.head, { 'kind' => 'plant', 'note' => options[:note], 'path' => path, 'bug' => [path, Digest::SHA256.hexdigest(bug)],
                                             'patch' => git('diff', '--', path, dir: tree.top).scrub, **trial.facts, 'result' => nil,
                                             'sound' => false, 'running' => true, 'ok' => false })
      record.merge!(trial.with({ path => bug }, record['log'], options[:note], limit: options[:minutes] * 60, before: { path => tree.text_at('HEAD', path) }))
      finish(trial, record)
    end
  end

  # The one file that holds the bug.
  def edited_file(tree)
    changes = tree.changes
    unless changes.size == 1 && changes.first.start_with?(' M ') && !File.symlink?(File.join(tree.top, changes.first[3..]))
      raise Error, "the bug has to be an unstaged edit of one committed file#{":\n  #{changes.join("\n  ")}" unless changes.empty?}"
    end

    lines = git('diff', '--numstat', dir: tree.top).split("\t").first(2).sum(&:to_i)
    raise Error, "#{lines} changed lines are too many for a bug" if lines > PLANT_LINES

    changes.first[3..]
  end

  # Without a bug the check has to pass again, or it failed for another reason.
  def finish(trial, record)
    trial.tree.store.save(record)
    after = trial.sound('after planting')
    trial.tree.store.save(record.merge!('running' => false, 'sound' => after['ok'], 'ok' => after['ok'] && status(record).zero?))
    raise Error, "the check now fails without a bug, so nothing that failed proves anything: #{after['log']}" unless after['ok']

    report(record)
  end

  def show(argv)
    raise Error, 'show takes one commit' if argv.size > 1

    records = Tree.new.store.records(commit(argv.first || 'HEAD'))
    puts records.empty? ? 'nothing is recorded' : records.map { |record| describe(record) }
    0
  end

  def card(argv) = review(argv).show

  def verify(argv) = review(argv).verify

  def unasked(argv)
    stop = nil
    told = []
    rest = OptionParser.new do |parser|
      parser.on('--told COMMITS', Array) { |v| told = v }
      parser.on('--stop WHY') { |v| stop = v.strip }
    end.parse(argv)
    raise Error, "unexpected #{rest.first}" unless rest.empty?
    raise Error, '--stop has to tell what went wrong' if stop&.empty?

    require_relative 'evidence_unasked'
    trial = Unasked.new(Tree.new)
    raise Error, 'every change is asked about here' unless trial.tried?

    told.each { |commit| trial.tell(commit) }
    trial.stop(stop) if stop
    puts trial.landed.map { |change| describe_unasked(change, trial.told?(change)) }
    puts trial.closed ? "every change is asked about now: #{trial.closed}" : 'the next change may go in unasked, too'
    puts "only asonas may start this, on this Mac alone, with these words in autoMode.allow of #{trial.settings}:", JSON.generate(trial.exception) unless trial.allowed?
    0
  end

  def review(argv)
    raise Error, 'name one review file' unless argv.size == 1

    require_relative 'evidence_card'
    Card.new(argv.first)
  end

  def describe(record)
    head = [record['id'], record['running'] ? 'STOPPED, or still running' : (record['ok'] ? 'ok' : 'NOT OK'), record['kind']].join("\t")
    case record['kind']
    when 'run' then "#{head}\t#{record['label']}: #{describe_run(record)}"
    when 'mutate' then "#{head}\t#{describe_bugs(record)}"
    when 'plant' then "#{head}\t#{record['note']}: #{record['result']}#{noticed_by(record)}"
    when 'plan' then "#{head}\t#{[*record['needs'], *record['drops'].map { |label, why| "without #{label}: #{why}" }].join(', ')}"
    else "#{head}\t#{record['verdict']}"
    end
  end

  def describe_unasked(change, told)
    what, *more = change['lines'].values_at('変更', '間違っていたら', 'こちらで決めた事')
    [change['at'][0, 10], change['commit'][0, 7], told ? '知らせた' : 'まだ知らせていない', what, *more.compact].join("\t")
  end

  def describe_run(record)
    return record['error'].to_s unless record['seconds']

    [record['tests'] ? "#{record['tests']} tests" : 'no test was counted', ("#{record['skipped']} skipped" if record['skipped'].positive?),
     ("#{record['failed']} failed" if record['failed'].positive?), ('no test ran' if record['tests']&.zero?),
     ('stopped at the time limit' if record['late']), ("exit #{record['exit']}" unless record['exit']&.zero?),
     ("changed #{record['changed'].join(', ')}" unless record['changed'].empty?), "#{record['seconds']}s"].compact.join(', ')
  end

  def describe_bugs(record)
    old = record['old']
    counts = record['bugs'].map { |bug| bug['result'] }.tally.sort_by { |result, _| Findings::RESULTS.index(result) }
    lines = ["the old code#{" of #{old['files'].join(', ')}" if old}: #{old ? "#{old['result']}#{noticed_by(old)}" : 'none, since every changed file is new'}",
             "small bugs: #{[*counts.map { |result, count| "#{count} #{result}" }, "of #{record['possible']} possible"].join(', ')}"]
    unsettled = record['bugs'].reject { |bug| %w[caught unbuilt].include?(bug['result']) }
    lines.concat(unsettled.map { |bug| "#{bug['result']} #{bug['path']}:#{bug['line']}  #{bug['old']}  =>  #{bug['new']}" })
    bare = record['bare'].map { |path, numbers| "#{path}:#{numbers.first(15).join(',')}#{',...' if numbers.size > 15}" }
    lines << "no small bug fits these changed lines, so plant your own where it matters: #{bare.join('  ')}" if bare.any?
    lines.join("\n\t\t\t")
  end

  def noticed_by(result) = result['noticed_by'].to_a.empty? ? '' : " by #{result['noticed_by'].join(', ')}"

  def report(record)
    puts describe(record), "\t\t\tlog #{record['log']}"
    return status(record) unless record['kind'] == 'run'
    return 0 if record['ok']

    puts record['names'].map { |name| "failed: #{name}" }, File.binread(record['log']).force_encoding(Encoding::UTF_8).scrub.lines.last(20)
    record['exit']&.zero? ? 2 : 1
  end

  # What planting proved, as an exit status.
  def status(record)
    results = record['kind'] == 'plant' ? [record['result']] : [record['old'], *record['bugs']].compact.map { |bug| bug['result'] }
    return 1 if results.include?('missed')

    results.include?('caught') ? 0 : 2
  end

  def about_bugs(parser, options)
    parser.on('--build COMMAND') { |v| options[:build] = v }
    parser.on('--failed REGEXP', Regexp) { |v| options[:failed] = v }
    parser.on('--unconfined REASON') do |v|
      raise Error, 'say why after --unconfined' if v.strip.empty?

      options[:unconfined] = v
    end
  end

  # The command that comes after "--". The options before it go to the block.
  def parse(argv, options)
    split = argv.index('--') or raise Error, 'put the command after --'
    rest = OptionParser.new do |parser|
      parser.on('--minutes N', Float) { |v| options[:minutes] = v }
      yield parser
    end.parse(argv[0...split])
    raise Error, "unexpected #{rest.first}" unless rest.empty?
    raise Error, '--minutes and --count have to be more than 0' unless options.values_at(:minutes, :count).compact.all?(&:positive?)

    command = argv[(split + 1)..]
    raise Error, 'put the command after --' if command.empty?

    command
  end

  def main(argv)
    # Without a locale the names in Japanese arrive as bare bytes.
    name, *rest = argv.map { |word| word.dup.force_encoding(Encoding::UTF_8) }
    case name
    when 'plan', 'run', 'mutate', 'plant', 'show', 'card', 'verify', 'unasked' then send(name, rest)
    when nil, 'help', '-h', '--help'
      puts USAGE
      name ? 0 : 2
    else
      raise Error, "unknown command #{name}\n#{USAGE}"
    end
  rescue Error, OptionParser::ParseError, SystemCallError => e
    warn "evidence: #{e.message}"
    2
  end
end

exit Evidence.main(ARGV) if $PROGRAM_NAME == __FILE__
