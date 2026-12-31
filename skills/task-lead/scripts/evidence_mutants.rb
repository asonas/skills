# frozen_string_literal: true

require 'digest'

module Evidence
  # Small bugs, one line each. Most of them reverse or remove what the line
  # does. Moving a boundary by one is often harmless, and somebody has to judge
  # every bug that the tests miss, so those come last.
  module Mutants
    Site = Struct.new(:path, :number, :old, :new, :boundary)

    STYLES = {
      '.swift' => :brace, '.rs' => :brace,
      '.kt' => :paren, '.cs' => :paren, '.ts' => :paren, '.tsx' => :paren, '.js' => :paren, '.jsx' => :paren, '.mjs' => :paren,
      '.rb' => :ruby, '.py' => :python
    }.freeze
    # A bug that does not compile proves nothing about the tests.
    COMPILED = %w[.swift .rs .kt .cs .ts .tsx].freeze
    DOCS = %r{\.(?:md|markdown|rst|adoc)\z|(?:\A|/)(?:LICENSE|NOTICE|CHANGELOG)[^/]*\z}
    TESTS = %r{(?:\A|/)(?:tests?|specs?|__tests__|\w*\.?Tests)/|(?:Tests?|_test|_spec|\.test|\.spec)\.\w+\z|(?:\A|/)(?:test_\w+|conftest)\.py\z}

    SWAPS = [
      [/(?<![=!<>])===?(?!=)/, ->(m) { "!#{m[1..]}" }],
      [/(?<![=!<>])!==?(?!=)/, ->(m) { "=#{m[1..]}" }],
      [/(?<= )(?:<=?|>=?)(?= )/, { '<' => '>=', '<=' => '>', '>' => '<=', '>=' => '<' }],
      [/(?<= )(?:&&|\|\|)(?= )/, { '&&' => '||', '||' => '&&' }],
      [/(?<= )[+-](?= )/, { '+' => '-', '-' => '+' }],
      [/\b(?:true|false)\b/, { 'true' => 'false', 'false' => 'true' }]
    ].freeze
    PYTHON_SWAPS = [
      [/\b(?:True|False)\b/, { 'True' => 'False', 'False' => 'True' }],
      [/(?<= )(?:and|or)(?= )/, { 'and' => 'or', 'or' => 'and' }]
    ].freeze
    BOUNDARIES = [[/(?<= )(?:<=?|>=?)(?= )/, { '<' => '<=', '<=' => '<', '>' => '>=', '>=' => '>' }]].freeze

    NEGATIONS = {
      brace: /\A(\s*(?:\}\s*else\s+)?(?:guard|if|while)\s+)((?!(?:let|var|case|await|try)\b|#)[^{,]+?)(\s+else\s*\{.*|\s*\{.*)\z/m,
      paren: /\A(\s*(?:\}\s*else\s+)?(?:if|while)\s*\()(.+)(\)\s*(?:\{|return\b|throw\b|continue\b|break\b).*)\z/m,
      ruby: /\A(.*?(?<![\w.:@])(?:els)?(?:if|unless|while|until)\s+)(.+?)((?:\s+(?:then|do))?\s*)\z/m,
      python: /\A(\s*(?:el)?if\s+)(.+)(:\s*)\z/m
    }.freeze

    KEYWORDS = %w[return let var const val case default guard if else elif elsif for while until unless switch match when
                  func fn def fun struct class enum trait impl extension protocol interface module type import use using
                  public private fileprivate internal protected static final override open async mut pub init throw raise
                  defer do catch rescue export function begin end yield break continue pass].join('|')
    # One call or one assignment that fits on the line.
    STATEMENT = /\A\s*(?:(?:try|await)[?!]?\s+)*(?!(?:#{KEYWORDS})\b)[A-Za-z_@][\w.?!]*(?:\[[^\]]*\])?(?:\s*[+-]?=(?![=>])[^={]+|\([^{}]*\)|\.[\w.]+\([^{}]*\))\s*;?\s*\z/
    DROPPED = { brace: '// dropped', paren: '// dropped', ruby: '# dropped', python: 'pass' }.freeze
    NOT_LOGIC = /\A\s*(?:@testable\s+)?(?:import|package|namespace|using|use|require|require_relative|from|class)\b|
                 \A[^[:alnum:]]*(?:end|else|do|begin|ensure|then|try|finally)?[^[:alnum:]]*\z/x

    module_function

    def code?(path) = STYLES.key?(File.extname(path)) && !test?(path)

    def test?(path) = path.match?(TESTS)

    def doc?(path) = path.match?(DOCS)

    def compiled?(path) = COMPILED.include?(File.extname(path))

    # The number of each line with logic => the bugs that fit there.
    def sites(path, text)
      style = STYLES.fetch(File.extname(path))
      lines = text.lines
      closing = nil
      lines.each_with_index.with_object({}) do |(line, index), found|
        if closing
          closing = nil if line.match?(closing)
          next
        end
        next if (closing = opens(line, style, lines[index + 1].to_s))

        code = without_comment(line, style)
        found[index + 1] = changed(path, index + 1, line, code, style) unless code.match?(NOT_LOGIC)
      end
    end

    # Different lines first, and the same bugs again after the tests or other
    # lines changed, so that running it again cannot pick easier ones.
    def in_order(sites)
      seen = Hash.new(0)
      keyed = sites.map do |site|
        text = [site.path, site.old, site.new].join("\0")
        [Digest::SHA256.hexdigest("#{text}\0#{seen[text] += 1}"), site]
      end
      keyed.group_by { |_, site| [site.boundary, site.path, site.number] }.values
           .flat_map { |group| group.sort_by(&:first).each_with_index.map { |(digest, site), rank| [site.boundary ? 1 : 0, rank, digest, site] } }
           .sort_by { |last, rank, digest, _| [last, rank, digest] }.map(&:last)
    end

    # What ends the string, the comment or the tests that start here and span lines.
    def opens(line, style, following)
      return /"""/ if line.scan('"""').size.odd?
      return /`/ if style == :paren && line.count('`').odd?
      return %r{\*/} if %i[brace paren].include?(style) && line.include?('/*') && !line.include?('*/')

      # As rustfmt leaves it: one more line, or a block that ends where it began.
      following.match?(/\{\s*\z/) ? /\A#{line[/\A\s*/]}\}/ : // if line.match?(/\A\s*#\[cfg\(test\)\]\s*\z/)
    end

    def changed(path, number, line, code, style)
      reversed = swaps(style == :python ? SWAPS + PYTHON_SWAPS : SWAPS, line, code, style)
      reversed << "#{line[/\A\s*/]}#{DROPPED[style]}#{line[/\r?\n?\z/]}" if code.match?(STATEMENT)
      # Only a line without a comment is negated, so that the rest of it is code.
      if code == line && (match = NEGATIONS[style].match(line)) && outside_string?(match[1], style)
        reversed << "#{match[1]}#{style == :python ? 'not ' : '!'}(#{match[2]})#{match[3]}"
      end
      moved = swaps(BOUNDARIES, line, code, style)
      (reversed.map { |new| [new, false] } + moved.map { |new| [new, true] }).uniq(&:first).reject { |new, _| new == line }
                                                                             .map { |new, boundary| Site.new(path, number, line, new, boundary) }
    end

    # A marker inside a string does not start a comment: "#{total}", "https://".
    def without_comment(line, style)
      string = style == :brace ? /"(?:\\.|[^"\\])*"/ : /"(?:\\.|[^"\\])*"|'(?:\\.|[^'\\])*'/
      line[/\A(?:#{string}|(?!#{%i[ruby python].include?(style) ? '#' : '//'}).)*/m]
    end

    def outside_string?(before, style) = before.count('"').even? && (style == :brace || before.count("'").even?)

    def swaps(patterns, line, code, style)
      patterns.flat_map do |pattern, change|
        code.to_enum(:scan, pattern).map { Regexp.last_match }.filter_map do |match|
          match.pre_match + change[match[0]] + line[match.end(0)..] if outside_string?(match.pre_match, style)
        end
      end
    end
  end
end
