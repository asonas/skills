# frozen_string_literal: true

require 'digest'
require 'fiddle'
require 'fileutils'
require 'json'
require 'open3'
require 'time'
require 'timeout'
require_relative 'evidence_output'

module Evidence
  module_function

  def git(*args, dir: Dir.pwd)
    # Reading must not touch the index, which a sandbox may keep read-only.
    out, err, status = Open3.capture3({ 'GIT_OPTIONAL_LOCKS' => '0' }, 'git', '-c', 'core.quotePath=false', '-C', dir, *args, binmode: true)
    raise Error, "git #{args.first}: #{err.strip}" unless status.success?

    out.force_encoding(Encoding::UTF_8)
  end

  def commit(name) = git('rev-parse', '--verify', "#{name}^{commit}").chomp

  def ancestor?(old, new) = Open3.capture2e('git', 'merge-base', '--is-ancestor', old, new).last.success?

  def windows? = Gem.win_platform?

  def mac? = RUBY_PLATFORM.include?('darwin')

  def clock = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # The session that runs this, as muse-task calls it.
  def session = ENV['MUSE_TASK_SELF'].to_s.empty? ? nil : ENV['MUSE_TASK_SELF']

  # All that a check on Windows starts. Git Bash leaves children whose parent has
  # ended, and taskkill finds only those that still have one.
  class Job
    STILL_ACTIVE = 259

    def initialize(pid)
      @job = call('CreateJobObjectW', nil, nil)
      query_set_quota_and_terminate = 0x1101
      process = call('OpenProcess', query_set_quota_and_terminate, 0, pid)
      begin
        call('AssignProcessToJobObject', @job, process)
      rescue Error
        raise unless ended?(process)
      ensure
        call('CloseHandle', process)
      end
    end

    def stop = call('TerminateJobObject', @job, 1)

    def close = call('CloseHandle', @job)

    private

    def ended?(process)
      code = Fiddle::Pointer.malloc(4, Fiddle::RUBY_FREE)
      call('GetExitCodeProcess', process, code)
      code[0, 4].unpack1('L') != STILL_ACTIVE
    end

    # Each of these functions returns a handle or a BOOL, of which only the low 32 bits count.
    def call(name, *args)
      types = args.map { |arg| arg.is_a?(Integer) ? Fiddle::TYPE_INT : Fiddle::TYPE_VOIDP }
      result = Fiddle::Function.new(Fiddle.dlopen('kernel32.dll')[name], types, Fiddle::TYPE_VOIDP).call(*args)
      raise Error, "#{name}: Windows error #{Fiddle.win32_last_error}" if (result.to_i & 0xffffffff).zero?

      result
    end
  end

  # Starting a check and stopping all of it.
  module Child
    Outcome = Struct.new(:exit, :seconds, :late, :output) do
      def ok? = exit&.zero? && !late
    end

    module_function

    def run(command, dir:, log:, limit:, within: [], failed: nil)
      first, *rest = within + command
      offset = File.size(log)
      started = Evidence.clock
      # The check gets the path conversion of Git Bash back, which the entry point turned off.
      env, group = Evidence.windows? ? [{ 'MSYS_NO_PATHCONV' => nil }, :new_pgroup] : [{}, :pgroup]
      pid = File.open(log, 'a') do |out|
        # A child on Windows starts to write where the file was left, not at its end.
        out.seek(0, IO::SEEK_END)
        Process.spawn(env, [first, first], *rest, chdir: dir, in: File::NULL, out: out, err: %i[child out], group => true)
      end
      late = false
      begin
        job = Job.new(pid) if Evidence.windows?
        Timeout.timeout(limit) { Process.wait(pid) }
      rescue Timeout::Error
        late = true
        job ? job.stop : stop(pid)
        Process.wait(pid)
      rescue Exception # An interrupted check must not go on by itself.
        job ? job.stop : stop(pid)
        raise
      ensure
        job&.close
      end
      exit = $?.exitstatus
      Outcome.new(exit, (Evidence.clock - started).round(1), late, Output.read(File.binread(log, nil, offset) || '', failed))
    rescue SystemCallError => e
      raise Error, "cannot run #{command.first}: #{e.message}"
    end

    # A stopped process starts no more children, so none is overlooked.
    def stop(pid)
      return Process.kill(:KILL, pid) if Evidence.windows?

      Process.kill(:STOP, pid)
      children(pid).each { |child| stop(child) }
      Process.kill(:KILL, pid)
    rescue Errno::ESRCH, Errno::EPERM
      nil
    end

    # swift test gives xctest a process group of its own, so the group does not
    # hold them all. On a Mac, ps cannot start inside Claude Code's sandbox, so
    # libproc has to name them there.
    def children(pid)
      return Dir.children('/proc').grep(/\A\d+\z/).map(&:to_i).select { |other| parent(other) == pid } unless Evidence.mac?

      @list ||= Fiddle::Function.new(Fiddle.dlopen('/usr/lib/libproc.dylib')['proc_listchildpids'],
                                     [Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP, Fiddle::TYPE_INT], Fiddle::TYPE_INT)
      buffer = Fiddle::Pointer.malloc(4096, Fiddle::RUBY_FREE)
      count = @list.call(pid, buffer, 4096)
      count.positive? ? buffer[0, 4 * count].unpack('l*') : []
    end

    def parent(pid)
      File.binread("/proc/#{pid}/status")[/^PPid:\s+(\d+)/, 1].to_i
    rescue Errno::ENOENT, Errno::ESRCH
      nil # It has ended since.
    end
  end

  # The records of a repository, shared by all its worktrees: one folder for
  # each commit, with a numbered log and record for each thing that was done.
  class Store
    KEEP_DAYS = 30

    attr_reader :path

    def initialize(dir)
      @path = File.join(Evidence.git('rev-parse', '--path-format=absolute', '--git-common-dir', dir: dir).chomp, 'evidence')
    end

    def records(commit)
      Dir[File.join(path, commit, '*.json')].map { |file| JSON.parse(File.read(file)) }.sort_by { |record| record['id'] }
    end

    # Claims the next number, so that two worktrees never share one, and writes
    # the record before the work starts: what gets killed stays visible.
    def start(commit, record)
      FileUtils.mkdir_p(File.join(path, commit))
      id = (1..).find do |number|
        File.open(log(commit, number), File::WRONLY | File::CREAT | File::EXCL).close
        true
      rescue Errno::EEXIST
        false
      end
      save({ 'id' => id, 'commit' => commit, 'by' => Evidence.session, 'at' => Time.now.iso8601, 'log' => log(commit, id) }.merge(record))
    end

    def save(record)
      file = record['log'].sub(/log\z/, 'json')
      File.write("#{file}.tmp", JSON.pretty_generate(record))
      File.rename("#{file}.tmp", file)
      record
    end

    def forget_old
      Dir[File.join(path, '*/')].each do |folder|
        commit = File.basename(folder)
        next unless commit.match?(/\A\h{40}\z/) && File.mtime(folder) < Time.now - (KEEP_DAYS * 86_400)

        # These are counted for as long as the trial goes on.
        FileUtils.rm_r(folder) if records(commit).none? { |record| record['unasked'] }
      end
    end

    private

    def log(commit, id) = File.join(path, commit, format('%04d.log', id))
  end

  # The worktree that the command was called in.
  class Tree
    attr_reader :top, :head, :dir, :store

    def initialize
      @top, @head, @dir, @own, common = git('rev-parse', '--path-format=absolute', '--show-toplevel', 'HEAD', '--show-prefix', '--git-dir', '--git-common-dir').split("\n")
      @linked = @own != common
      @store = Store.new(top)
      # A new worktree in the place of an old one is not the same.
      @key = Digest::SHA256.hexdigest("#{@own} #{File.stat(@own).ino}")[0, 12]
    end

    # Two checks in one worktree would see each other's planted bugs.
    def alone
      FileUtils.mkdir_p(store.path)
      File.open(File.join(store.path, "lock-#{@key}"), File::RDWR | File::CREAT) do |lock|
        raise Error, 'another evidence command is running in this worktree' unless lock.flock(File::LOCK_EX | File::LOCK_NB)

        warn 'evidence: took out the bug that a killed run had left here' if restore
        store.forget_old
        yield
      end
    end

    # owner/name, as GitHub knows the repository.
    def repository
      @repository ||= git('remote', 'get-url', 'origin')[%r{github\.com[:/]([^/]+/.+?)(?:\.git)?\s*\z}, 1] or raise Error, 'origin is not on GitHub'
    end

    def changes = git('status', '--porcelain=v1', '-z', '--untracked-files=normal', dir: top).split("\0").reject(&:empty?)

    def require_clean
      list = changes
      raise Error, "the worktree is not what #{head[0, 7]} holds:\n  #{list.first(10).join("\n  ")}" unless list.empty?
    end

    # Nobody commits by accident what is planted there, and no work waits there.
    def require_spare
      branch = git('branch', '--show-current', dir: top).chomp
      return if @linked && branch.empty?

      raise Error, "#{branch.empty? ? 'this is the main worktree' : "this worktree is on #{branch}"}, and bugs are planted only where nobody works: " \
                   "git worktree add --detach <path> #{head[0, 12]}, and run this there"
    end

    def run(command, label: nil, limit: 1800, within: [])
      record = store.start(head, { 'kind' => 'run', 'label' => label || command.join(' '), 'dir' => dir, 'command' => command, 'given' => given(command),
                                   'worktree' => top, 'ok' => false, 'running' => true })
      outcome = Child.run(command, dir: File.join(top, dir), log: record['log'], limit: limit, within: within)
      changed = changes
      changed << 'HEAD' if git('rev-parse', 'HEAD', dir: top).chomp != head
      ok = outcome.ok? && changed.empty? && outcome.output['tests'] != 0 && outcome.output['failed'].zero?
      store.save(record.merge('ok' => ok, 'running' => false, 'exit' => outcome.exit, 'late' => outcome.late, 'seconds' => outcome.seconds,
                              'changed' => changed, **outcome.output))
    rescue Error => e
      store.save(record.merge('running' => false, 'error' => e.message)) if record
      raise
    end

    # The files outside the worktree that a command names, such as a test that
    # a role keeps for itself => what was in them. Nothing else tells that later.
    def given(command)
      paths = command.drop(1).map { |word| File.absolute_path(word, File.join(top, dir)) }
      paths.select { |path| File.file?(path) && !path.start_with?("#{top}/") }.to_h do |path|
        text = File.binread(path).force_encoding(Encoding::UTF_8) if File.size(path) < 100_000
        [path, text&.valid_encoding? ? text : Digest::SHA256.file(path).hexdigest]
      end
    end

    # A committed text as it stands in a worktree, line endings included.
    def text_at(commit, path) = git('cat-file', '--filters', "#{commit}:#{path}", dir: top).b

    def text(path) = File.binread(File.join(top, path))

    # +files+ maps a path to the text with the bug. Whatever happens in the
    # block, the texts from before are back afterwards, unless this process is
    # killed; then the journal lets the next command here finish the job.
    def with_bug(files, before: files.to_h { |path, _| [path, text(path)] })
      write_journal(files.to_h { |path, bug| [path, [before.fetch(path), bug].map { |bytes| [bytes].pack('m0') }] })
      files.each { |path, bug| File.binwrite(File.join(top, path), bug) }
      yield
    ensure
      restore
    end

    private

    def git(...) = Evidence.git(...)

    def journal = File.join(store.path, "planted-#{@key}.json")

    def write_journal(files)
      File.write("#{journal}.tmp", JSON.generate(files))
      File.rename("#{journal}.tmp", journal)
    end

    # Puts back every file that it can, whatever happened to the others.
    def restore
      return false unless File.exist?(journal)

      left = JSON.parse(File.read(journal)).reject do |path, texts|
        before, bug = texts.map { |bytes| bytes.unpack1('m') }
        now = File.exist?(File.join(top, path)) ? text(path) : ''
        # A write that was cut short leaves the beginning of one of the two.
        next false unless before.start_with?(now) || bug.start_with?(now)

        File.binwrite(File.join(top, path), before) unless now == before
        true
      end
      return !File.delete(journal).zero? if left.empty?

      write_journal(left)
      raise Error, "#{left.keys.join(', ')} changed after a bug was planted there, so it is left alone. Check in a new worktree, and throw this one away."
    end
  end
end
