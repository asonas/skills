# frozen_string_literal: true

require 'socket'

module Evidence
  # What a public repository would show to everybody from now on, since a later
  # commit takes nothing out of the history. Only asonas can say whether such a
  # value may be seen. GitHub itself refuses the tokens of known services.
  module Exposure
    ADDRESS = /(?<![\d.])(?:10\.\d{1,3}|192\.168|172\.(?:1[6-9]|2\d|3[01])|100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7]))(?:\.\d{1,3}){2}(?!\.?\d)/
    SECRET = %r{(?:token|secret|passw(?:or)?d|api[_-]?key|bearer)["']?[ ]*[:= ][ ]*["']?(?=[\w+/=.-]*\d)(?=[\w+/=.-]*[a-z])[\w+/=.-]{8,}}i
    VALUES = [
      %r{[/\\](?:Users|home)[/\\]+#{Regexp.escape(File.basename(Dir.home))}\b[^\s"'`<>()]*}i,
      /\b#{Regexp.escape(Socket.gethostname[/\A[^.]+/])}\b/i,
      # An item of yarukoto, which also names the Mac it was made on.
      /\byk-\d{8}-\d{6}-[\w-]+/,
      ADDRESS,
      /\b(?!\S*example)[\w.-]+\.ts\.net\b/i,
      /-----BEGIN [A-Z ]*PRIVATE KEY/
    ].freeze
    # Not the "@2x.png" of a picture.
    MAIL = /[\w.%+-]+@(?!\dx\.)(?:[\w-]+\.)+[a-z]{2,}\b/i
    NOBODY = /\A(?:git@github\.com\z|noreply@)|[@.](?:example(?:\.\w+)?|test|invalid|localhost)\z|@users\.noreply\.github\.com\z/i

    module_function

    def found(base, tip, dir:)
      # Who wrote to main before is known already.
      authors = git('log', '--format=%ae%n%ce', base, dir: dir).split.uniq
      git('rev-list', '--reverse', "#{base}..#{tip}", dir: dir).split.flat_map do |commit|
        message = git('show', '--no-patch', '--format=%an <%ae>%n%cn <%ce>%n%B', commit, dir: dir)
        [['commit の説明', message], *added(commit, dir: dir)].flat_map do |place, text|
          values(text, authors).uniq.map { |value| "#{value[0, 60]}（#{place}、#{commit[0, 7]}）" }
        end
      end
    end

    def values(text, authors)
      return ['中を読めないファイル'] unless text

      # A card is kept in more places than a secret should be.
      VALUES.flat_map { |kind| text.scan(kind) } + text.scan(SECRET).map { |secret| "#{secret[0, 12]}…" } + text.scan(MAIL).grep_v(NOBODY) - authors
    end

    # Each file => the lines that the commit adds there, or nil for a file that
    # git cannot show as text.
    def added(commit, dir:)
      patch = git('show', '--format=', '--cc', '--no-renames', '--no-color', '--no-ext-diff', '--no-textconv', commit, dir: dir)
      patch.split(/^diff --/).drop(1).map do |file|
        next [file[%r{ b/(.+)$}, 1] || file[/\A\w+ (.+)$/, 1], nil] if file.match?(/^Binary files (?:.* and b.* )?differ$/)

        [file[%r{^\+\+\+ b/(.+)$}, 1], file.lines.grep(/\A\+/).map { |line| line.sub(/\A\++/, ' ') }.join]
      end
    end

    def git(...) = Evidence.git(...).scrub
  end
end
