# frozen_string_literal: true

module YarukotoMergeFixture
  def make_checkout
    @dir = File.join(@root, 'checkout')
    Dir.mkdir(@dir)
    # Exercise ls-remote against a local bare repo. Never use the network,
    # personal Git configuration, hooks or credentials.
    ssh = File.join(@root, 'ssh')
    File.write(ssh, "#!/bin/sh\nexec git upload-pack \"$TEST_REMOTE\"\n")
    File.chmod(0o700, ssh)
    @env.merge!('GIT_CONFIG_GLOBAL' => File::NULL, 'GIT_CONFIG_NOSYSTEM' => '1',
                'GIT_ALLOW_PROTOCOL' => 'file:ssh', 'GIT_SSH_COMMAND' => ssh, 'GIT_SSH_VARIANT' => 'ssh',
                'TEST_REMOTE' => File.join(@root, 'remote.git'))
    git('init', '-b', 'main')
    git('config', 'user.name', 'Synthetic')
    git('config', 'user.email', 'synthetic@example.invalid')
    @base = commit('base')
    git('clone', '--local', '--bare', '.', @env['TEST_REMOTE'])
    git('remote', 'add', 'origin', 'git@github.com:owner/repo.git')
    git('switch', '-c', 'feature/test')
    @through = commit('included')
    @tip = commit('excluded')
    git('switch', 'main')
  end

  def git(*args)
    out, err, status = Open3.capture3(@env, 'git', '-C', @dir, *args)
    raise err unless status.success?

    out.chomp
  end

  def commit(name, file = 'feature')
    File.write(File.join(@dir, file), "#{name}\n")
    git('add', file)
    git('commit', '-m', name)
    git('rev-parse', 'HEAD')
  end
end
