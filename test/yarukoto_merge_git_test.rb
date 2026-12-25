# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'open3'
require 'json'
require_relative 'yarukoto_merge_fixture'

class YarukotoMergeGitTest < Minitest::Test
  SCRIPTS = File.expand_path('../skills/yarukoto/scripts', __dir__)

  include YarukotoMergeFixture

  def setup
    @root = Dir.mktmpdir
    @env = {}
    make_checkout
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def snapshot(repo: 'owner/repo', source: 'feature/test', through: @through, error: nil)
    script = <<~'RUBY'
      begin
        dir, repo, source, through = ARGV
        puts JSON.generate(Yarukoto::MergeGit.snapshot(dir:, repo:, source:, through:))
      rescue Yarukoto::Error => e
        warn e.message
        exit 1
      end
    RUBY
    out, err, status = Open3.capture3(@env, RbConfig.ruby, '-I', SCRIPTS, '-ryarukoto', '-ryarukoto_merge_git',
      '-e', script, @dir, repo, source, through)
    if error
      refute status.success?
      assert_includes err, error
    else
      assert status.success?, err
      JSON.parse(out)
    end
  end

  def test_prefix_of_branch_includes_only_the_selected_commits
    result = snapshot(repo: 'Owner/Repo')
    assert_equal [@base, @tip, true], result.values_at('base', 'tip', 'ff')
    assert_equal ["#{@through} included"], result['commits']
    assert_equal git('rev-parse', "#{@through}^{tree}"), result['tree']
    assert_includes result['stat'], '1 file changed'
    assert_equal result, snapshot
    assert_equal @base, git('rev-parse', 'HEAD')
    assert_empty git('status', '--porcelain')
    git('branch', '-f', 'feature/test', @through)
    refute_equal result, snapshot
  end

  def test_non_fast_forward_previews_the_combined_tree_and_refuses_conflicts
    commit('main-only', 'other')
    snapshot(error: 'origin/main differs')
    @env['TEST_REMOTE'] = File.join(@root, 'updated.git')
    git('clone', '--local', '--bare', '.', @env['TEST_REMOTE'])
    result = snapshot
    refute result['ff']
    assert_equal 'included', git('show', "#{result['tree']}:feature")
    assert_equal 'main-only', git('show', "#{result['tree']}:other")
    assert_equal ["#{@through} included"], result['commits']
    assert_includes result['stat'], '1 file changed'
    commit('conflicting')
    snapshot(error: 'merge-tree failed')
    assert_empty git('status', '--porcelain')
  end

  def test_branch_move_during_remote_check_invalidates_snapshot
    File.write(@env['GIT_SSH_COMMAND'], <<~'SH')
      #!/bin/sh
      git -C "$TEST_DIR" branch -f feature/test "$TEST_SHA" || exit 1
      exec git upload-pack "$TEST_REMOTE"
    SH
    @env.merge!('TEST_DIR' => @dir, 'TEST_SHA' => @through)
    snapshot(error: 'branches changed during verification')
  end

  def test_local_edits_during_remote_check_invalidate_snapshot
    File.write(@env['GIT_SSH_COMMAND'], <<~'SH')
      #!/bin/sh
      echo editing > "$TEST_DIR/feature"
      exec git upload-pack "$TEST_REMOTE"
    SH
    @env['TEST_DIR'] = @dir
    snapshot(error: 'not clean')
  end

  def test_origin_must_match_for_all_fetch_and_push_destinations
    snapshot(repo: 'other/repo', error: 'origin does not match')
    git('remote', 'set-url', '--push', 'origin', 'https://github.com/owner/repo')
    assert snapshot['ff']
    git('remote', 'set-url', '--add', '--push', 'origin', 'git@github.com:owner/repo.git')
    snapshot(error: 'origin does not match')
    git('remote', 'set-url', '--delete', '--push', 'origin', '^git@')
    git('remote', 'set-url', '--push', 'origin', 'https://github.com/other/repo')
    snapshot(error: 'origin does not match')
    git('remote', 'set-url', '--push', 'origin', 'git@github.com:owner/repo.git')
    git('remote', 'set-url', '--add', 'origin', 'git@github.com:other/repo.git')
    snapshot(error: 'origin does not match')
  end

  def test_dirty_checkout_or_unrelated_branch_cannot_supply_permission
    snapshot(source: '--help', error: 'invalid source')
    snapshot(through: @through[0, 8], error: 'full commit SHA')
    snapshot(through: @base, error: 'already merged')
    snapshot(source: 'main', error: 'source branch')
    File.write(File.join(@dir, 'untracked'), 'dirty')
    snapshot(error: 'not clean')
    git('switch', 'feature/test')
    snapshot(error: 'main checkout')
  end
end
