require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'json'
require 'open3'

class VaultResolutionTest < Minitest::Test
  ROOT = File.expand_path(ENV.fetch('SKILLS_ROOT', File.expand_path('../skills', __dir__)))
  SCRIPT = File.join(ROOT, 'obsidian-vault/scripts/resolve-vault.rb')

  def setup
    @root = Dir.mktmpdir('vault-resolution-')
    @old = File.join(@root, 'Documents/asonas')
    @current = File.join(@root, 'Obsidian/asonas')
    [@old, @current].each { |path| FileUtils.mkdir_p(File.join(path, '.obsidian')) }
    @config = File.join(@root, 'obsidian.json')
    register(@current)
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def register(*paths)
    File.write(@config, JSON.generate('vaults' => paths.each_with_index.to_h { |path, index| [index.to_s, { 'path' => path }] }))
  end

  def resolve(override = nil)
    Open3.capture3({ 'OBSIDIAN_CONFIG' => @config, 'OBSIDIAN_VAULT' => override }, RbConfig.ruby, SCRIPT, 'asonas')
  end

  def sync(id, **settings)
    dir = File.join(@root, 'obsidian-headless/sync', id)
    FileUtils.mkdir_p(dir)
    File.write(File.join(dir, 'config.json'), JSON.generate(settings))
  end

  # Linux does this without being asked to.
  def resolve_headless
    call = RUBY_PLATFORM.include?('linux') ? [SCRIPT, 'asonas'] : ['-r', SCRIPT, '-e', "puts ObsidianVault.resolve('asonas', headless: true)"]
    Open3.capture3({ 'XDG_CONFIG_HOME' => @root, 'OBSIDIAN_CONFIG' => nil, 'OBSIDIAN_VAULT' => nil }, RbConfig.ruby, *call)
  end

  def test_registered_vault_wins_even_when_old_vault_still_exists
    stdout, stderr, status = resolve
    assert status.success?, stderr
    assert_equal "#{File.realpath(@current)}\n", stdout
    stdout, stderr, status = resolve(@old)
    refute status.success?
    assert_empty stdout
    assert_includes stderr, 'does not match'
  end

  def test_ambiguous_or_unknown_vault_stops_without_a_path
    [[@old, @current], []].each do |paths|
      register(*paths)
      stdout, stderr, status = resolve
      refute status.success?
      assert_empty stdout
      assert_includes stderr, 'Expected one registered vault'
    end
  end

  def test_invalid_registration_stops_without_creating_a_directory
    FileUtils.remove_entry(@current)
    stdout, stderr, status = resolve
    refute status.success?
    assert_empty stdout
    assert_includes stderr, 'missing'
    refute File.exist?(@current)
    File.write(@config, '{broken')
    stdout, stderr, status = resolve
    refute status.success?
    assert_empty stdout
    assert_includes stderr, 'Cannot read Obsidian registration'
  end

  # As on a server, where no app runs.
  def test_headless_vault_is_found_by_its_name_in_obsidian_sync
    on_server = File.dirname(@current)
    FileUtils.mkdir_p(File.join(on_server, '.obsidian'))
    sync('1', 'vaultName' => 'asonas', 'vaultPath' => on_server)
    sync('2', 'vaultName' => 'asonas-old', 'vaultPath' => @old)
    stdout, stderr, status = resolve_headless
    assert status.success?, stderr
    assert_equal "#{File.realpath(on_server)}\n", stdout

    sync('2', 'vaultName' => 'asonas', 'vaultPath' => @old)
    stdout, stderr, status = resolve_headless
    refute status.success?
    assert_empty stdout
    assert_includes stderr, 'Expected one registered vault'
  end

  def test_settings_that_hold_the_key_of_the_vault_are_never_printed
    sync('1', 'vaultName' => 'asonas', 'vaultPath' => @current)
    File.write(File.join(@root, 'obsidian-headless/sync/1/config.json'), '{"encryptionKey": synthetic-key}')
    stdout, stderr, status = resolve_headless
    refute status.success?
    assert_empty stdout
    assert_includes stderr, 'Cannot read the settings of Obsidian Headless'
    refute_includes stderr, 'synthetic-key'
  end

  def test_importers_reject_a_stale_vault_before_accessing_external_data
    [['books-highlights/books-highlights.rb', '--book', 'Synthetic book'],
     ['raindrop-sync/raindrop-sync.rb', '--dry-run']].each do |script, *args|
      stdout, stderr, status = Open3.capture3(
        { 'OBSIDIAN_CONFIG' => @config, 'OBSIDIAN_VAULT' => @old },
        RbConfig.ruby, File.join(ROOT, script), *args
      )
      refute status.success?
      assert_empty stdout
      assert_includes stderr, 'does not match'
      assert_equal ['.obsidian'], Dir.children(@old)
      assert_equal ['.obsidian'], Dir.children(@current)
    end
  end
end
