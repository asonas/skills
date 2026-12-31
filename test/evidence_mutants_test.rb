# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../skills/task-lead/scripts/evidence_mutants'

# A line that gets no bug looks as safe as one whose bugs were all caught, so
# these are the lines that are easy to skip or to damage.
class EvidenceMutantsTest < Minitest::Test
  Mutants = Evidence::Mutants

  # The number of each line with logic => what the bugs make of it.
  def bugs(path, text) = Mutants.sites(path, text).transform_values { |sites| sites.map { |site| site.new.strip } }

  def test_a_comment_sign_inside_a_string_does_not_hide_the_rest_of_the_line
    found = bugs('age.rb', <<~'RUBY')
      def label(seconds)
        return "#{seconds / 60}分前" if seconds < HOUR # if it is not < DAY
        puts "run if #{seconds} is left"
      end
    RUBY
    assert_equal ["return \"\#{seconds / 60}分前\" if seconds >= HOUR # if it is not < DAY",
                  "return \"\#{seconds / 60}分前\" if seconds <= HOUR # if it is not < DAY"], found[2]
    assert_empty found[3]
    refute_includes found, 4
    assert_equal ["const url = 'https://a.example' + (a !== b ? 'y' : 'z'); // true", "const url = 'https://a.example' - (a === b ? 'y' : 'z'); // true"].sort,
                 bugs('a.ts', "const url = 'https://a.example' + (a === b ? 'y' : 'z'); // true\n")[1].sort
  end

  def test_operators_are_swapped_for_what_they_are_not
    { 'a == b' => 'a != b', 'a != b' => 'a == b', 'a === b' => 'a !== b', 'a !== b' => 'a === b', 'a && b' => 'a || b', 'a || b' => 'a && b',
      'a + b' => 'a - b', 'a - b' => 'a + b', 'true' => 'false', 'false' => 'true', 'a >= b' => 'a < b', 'a > b' => 'a <= b' }.each do |old, new|
      assert_equal "let c = #{new}", bugs('a.ts', "let c = #{old}\n")[1].first
    end
    assert_equal ['pass', 'c = not_a or False', 'c = not_a and True'], bugs('a.py', "c = not_a or True\n")[1].sort.reverse
    assert_empty bugs('a.rb', "c = a <=> b\n")[1].reject { |new| new == '# dropped' }
  end

  def test_conditions_are_reversed_in_every_language
    { 'a.rb' => ['go if ready?', 'go if !(ready?)'], 'a.py' => ['if ready:', 'if not (ready):'], 'a.swift' => ['guard isReady else { return }', 'guard !(isReady) else { return }'],
      'a.ts' => ['if (ready) return;', 'if (!(ready)) return;'], 'a.rs' => ['if ready {', 'if !(ready) {'] }.each do |path, (line, reversed)|
      assert_equal [reversed], bugs(path, "#{line}\n")[1], path
    end
    # Reversing these does not compile.
    assert_empty bugs('a.swift', "if let name = names.first {\n")[1]
  end

  def test_a_statement_is_dropped_with_its_line_ending
    assert_equal [["    // dropped\r\n"], ['    pass']], [['a.ts', "    send(n);\r\n"], ['a.py', '    send(n)']].map { |path, line| Mutants.sites(path, line)[1].map(&:new) }
    # What comes after these needs them.
    ['return send(n);', 'const sent = send(n);', 'if (send(n)) {'].each { |line| refute_includes bugs('a.ts', "#{line}\n")[1], '// dropped' }
  end

  def test_only_the_marked_rust_item_is_skipped
    text = <<~RUST
      #[cfg(test)]
      use crate::fake::Clock;
      let far = a == b;
      #[cfg(test)]
      mod helpers {
          fn x() -> bool {
              true
          }
      }
      let late = c == d;
    RUST
    assert_equal [3, 10], bugs('a.rs', text).keys
  end

  def test_text_and_comments_over_several_lines_are_not_code
    assert_equal [5], bugs('a.swift', "/* if a == b\n   if c == d */\nlet text = \"\"\"\n\"\"\"\nlet same = a == b\n").keys
    found = Mutants.sites('a.swift', "let text = \"\"\"\n  a == b\n  \"\"\"\nlet same = a == b\n")
    assert_equal [4], found.keys
    assert_equal [[4, "let same = a != b\n"]], found[4].map { |site| [site.number, site.new] }
    assert_equal [3], bugs('a.ts', "const text = `\n  a == b`;\nconst same = a == b;\n").keys
    assert_equal [1, 2], bugs('a.rb', "x = `ls\nls`\n").keys
  end

  # Somebody has to judge each bug that is missed, and these are often harmless.
  def test_moving_a_boundary_by_one_comes_last
    sites = Mutants.sites('a.rb', "x = a < b\ny = c > d\nz = e == f\n").values.flatten
    order = Mutants.in_order(sites)
    assert_equal [false, true], order.map(&:boundary).chunk_while { |a, b| a == b }.map(&:first)
    assert_equal 3, order.first(3).map(&:number).uniq.size, 'the first bugs are not spread over the lines'
    assert_equal order, Mutants.in_order(sites.reverse)
  end

  def test_tests_and_documents_are_told_from_code
    tests = %w[test_price.py tests/a.swift Core.Tests/A.cs AppTests/x.swift conftest.py a_test.rb a.test.ts spec/a_spec.rb]
    code = %w[lib/contest.rb latest.ts testing.py attestation.swift]
    assert_equal [tests, []], [tests, code].map { |paths| paths.select { |path| Mutants.test?(path) } }
    assert_equal code, [*tests, *code, 'old.sh', 'README.md'].select { |path| Mutants.code?(path) }
    assert_equal %w[latest.ts attestation.swift], code.select { |path| Mutants.compiled?(path) }
    assert_equal %w[README.md docs/a.md LICENSE], %w[README.md docs/a.md LICENSE requirements.txt license.rb].select { |path| Mutants.doc?(path) }
  end
end
