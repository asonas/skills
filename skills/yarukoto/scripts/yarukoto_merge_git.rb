# frozen_string_literal: true

require 'open3'

module Yarukoto
  # Run only in the parent. Resolve names once and preview the exact integration
  # without updating the checkout, refs or remote.
  class MergeGit
    SHA = /\A[0-9a-f]{40}\z/

    def self.snapshot(dir:, repo:, source:, through:)
      new(dir).snapshot(repo, source, through)
    end

    def initialize(dir)
      raise Error, 'expected an absolute checkout path' unless dir.is_a?(String) && dir.start_with?('/') && File.directory?(dir)

      @dir = File.realpath(dir)
    end

    def snapshot(repo, source, through)
      raise Error, 'invalid owner/repo' unless %r{\A[a-z0-9][a-z0-9-]*/(?!\.{1,2}\z)[a-z0-9_.-]+\z}i.match?(repo)
      raise Error, 'expected a full commit SHA' unless SHA.match?(through)
      raise Error, 'invalid source branch' unless %r{\A[\p{L}\p{N}_][\p{L}\p{N}._+/-]*\z}.match?(source)

      git('check-ref-format', "refs/heads/#{source}")
      check_checkout
      check_origin(repo)
      base, tip = heads(source)
      raise Error, 'through must be a commit on the source branch' unless git('merge-base', through, tip) == through

      common = git('merge-base', base, through)
      raise Error, 'already merged into main' if common == through

      ff = common == base
      tree = ff ? git('rev-parse', "#{through}^{tree}") : git('merge-tree', '--write-tree', base, through)
      raise Error, 'cannot determine the merge tree' unless SHA.match?(tree)

      commits = git('log', '--reverse', '--no-show-signature', '--no-notes', '--format=%H %s', "#{base}..#{through}")
        .scrub.lines(chomp: true).map { |line| line.gsub(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/, ' ') }
      stat = git('diff', '--shortstat', '--no-color', '--no-ext-diff', '--no-textconv', base, tree).strip
      unless git('ls-remote', '--exit-code', 'origin', 'refs/heads/main') == "#{base}\trefs/heads/main"
        raise Error, 'origin/main differs from local main'
      end
      check_checkout
      check_origin(repo)
      raise Error, 'branches changed during verification' unless heads(source) == [base, tip]

      { 'base' => base, 'tip' => tip, 'tree' => tree, 'ff' => ff, 'commits' => commits, 'stat' => stat }
    end

    private

    def heads(source)
      ['main', source].map { |branch| git('show-ref', '--verify', '--hash', "refs/heads/#{branch}") }
    end

    def check_checkout
      unless git('rev-parse', '--show-toplevel') == @dir && git('symbolic-ref', 'HEAD') == 'refs/heads/main'
        raise Error, 'expected the root of a main checkout'
      end
      metadata = git('rev-parse', '--absolute-git-dir')
      in_progress = %w[MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply sequencer]
      unless in_progress.none? { |path| File.exist?(File.join(metadata, path)) } &&
          git('status', '--porcelain', '--untracked-files=normal', '--ignore-submodules=none').empty?
        raise Error, 'main checkout is not clean'
      end
    end

    def check_origin(repo)
      pattern = %r{\A(?:git@github\.com:|ssh://git@github\.com/|https://github\.com/)#{Regexp.escape(repo)}(?:\.git)?/?\z}i
      # get-url expands insteadOf/pushInsteadOf. Multiple destinations fail
      # the anchored match even when one URL names the requested repository.
      [[], ['--push']].each do |options|
        raise Error, 'origin does not match owner/repo' unless pattern.match?(git('remote', 'get-url', '--all', *options, 'origin'))
      end
    end

    def git(*args)
      env = { 'GIT_TERMINAL_PROMPT' => '0', 'GIT_NO_REPLACE_OBJECTS' => '1',
              'GIT_OPTIONAL_LOCKS' => '0', 'LC_ALL' => 'C' }
      out, _, status = Open3.capture3(env, 'git', '-C', @dir, *args)
      raise Error, "cannot verify merge: git #{args.first} failed" unless status.success?

      out.chomp
    rescue SystemCallError => e
      raise Error, e.message
    end
  end
end
