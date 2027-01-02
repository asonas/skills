# frozen_string_literal: true

require 'json'

module ObsidianVault
  module_function

  def resolve(name = 'asonas', path: ENV['OBSIDIAN_VAULT'], headless: RUBY_PLATFORM.include?('linux') && !ENV.key?('OBSIDIAN_CONFIG'))
    matches = headless ? synced(name) : opened(name)
    abort "Expected one registered vault named #{name}; found #{matches.size}" unless matches.size == 1

    registered = matches.first
    unless File.absolute_path?(registered) && File.directory?(File.join(registered, '.obsidian'))
      abort "Registered vault is missing or invalid: #{registered}"
    end
    resolved = File.realpath(registered)
    if path && (path.empty? || !File.directory?(path) || File.realpath(path) != resolved)
      abort "Explicit vault path does not match registered vault #{name}: #{path}"
    end
    resolved
  end

  # The app knows a vault only by the name of its folder.
  def opened(name)
    config = ENV.fetch('OBSIDIAN_CONFIG') {
      dir = Gem.win_platform? ? ENV.fetch('APPDATA') : File.expand_path('~/Library/Application Support')
      File.join(dir, 'obsidian/obsidian.json')
    }
    begin
      data = JSON.parse(File.read(config))
      vaults = data.fetch('vaults')
    rescue JSON::ParserError, KeyError, SystemCallError => error
      abort "Cannot read Obsidian registration: #{error.message}"
    end
    abort 'Invalid Obsidian vault registry' unless vaults.is_a?(Hash)
    vaults.values.filter_map do |entry|
      entry['path'] if entry.is_a?(Hash) && entry['path'].is_a?(String) && File.basename(entry['path']) == name
    end
  end

  # Obsidian Headless knows a vault by its name in Obsidian Sync.
  def synced(name)
    settings = ENV['XDG_CONFIG_HOME'].to_s
    settings = File.expand_path('~/.config') if settings.empty?
    vaults = Dir.glob(File.join(settings, 'obsidian-headless/sync/*/config.json')).map { |config| JSON.parse(File.read(config)) }
    vaults.select { |vault| vault['vaultName'] == name }.map { |vault| vault.fetch('vaultPath') }
  rescue JSON::ParserError, KeyError, SystemCallError => error
    # An error of JSON quotes what it has read.
    abort "Cannot read the settings of Obsidian Headless: #{error.class}. They hold the key of the vault, so do not print them."
  end
end

if $PROGRAM_NAME == __FILE__
  abort 'usage: resolve-vault.rb [vault-name]' if ARGV.size > 1
  puts ObsidianVault.resolve(ARGV.fetch(0, 'asonas'))
end
