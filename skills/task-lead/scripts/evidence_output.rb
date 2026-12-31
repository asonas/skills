# frozen_string_literal: true

module Evidence
  # What a test runner printed: how many tests ran, and which ones failed.
  # A check that ends badly without a failed test, for example because the code
  # no longer loads, says nothing about the tests.
  module Output
    # The totals include skipped tests. Every match adds to the count.
    SUMMARIES = [
      # XCTest
      /^Test Suite '(?:All|Selected) tests' (?:passed|failed)[^\n]*\n\s*Executed (?<total>\d+) tests?, with (?:(?<skipped>\d+) tests? skipped and )?(?<failed>\d+) failures?/,
      # cargo test
      /^test result: \w+\. (?<passed>\d+) passed; (?<failed>\d+) failed; (?<skipped>\d+) ignored/,
      # node --test
      /^(?:ℹ|#) tests (?<total>\d+)\n(?:ℹ|#) suites \d+\n(?:ℹ|#) pass \d+\n(?:ℹ|#) fail (?<failed>\d+)\n(?:ℹ|#) cancelled \d+\n(?:ℹ|#) skipped (?<skipped>\d+)/,
      # minitest
      /^(?<total>\d+) runs, \d+ assertions, (?<failed>\d+) failures, (?<errors>\d+) errors, (?<skipped>\d+) skips/,
      # test-unit
      /^(?<total>\d+) tests, \d+ assertions, (?<failed>\d+) failures, (?<errors>\d+) errors, \d+ pendings, (?<skipped>\d+) omissions/,
      # RSpec
      /^(?<total>\d+) examples?, (?<failed>\d+) failures?(?:, (?<skipped>\d+) pending)?/,
      # unittest
      /^Ran (?<total>\d+) tests? in [^\n]*\n+(?:OK|FAILED)(?: \((?:failures=(?<failed>\d+))?(?:, )?(?:errors=(?<errors>\d+))?(?:, )?(?:skipped=(?<skipped>\d+))?)?/,
      # dotnet test, in English
      /^(?:Passed|Failed|Skipped)!\s+- Failed:\s+(?<failed>\d+), Passed:\s+\d+, Skipped:\s+(?<skipped>\d+), Total:\s+(?<total>\d+)/,
      # Gradle, which prints this only when a test fails
      /^(?<total>\d+) tests? completed, (?<failed>\d+) failed(?:, (?<skipped>\d+) skipped)?/
    ].freeze
    # Swift Testing names the skipped tests one by one, and counts them in the total.
    SWIFT_TESTING = /^\S+ Test run with (?<total>\d+) tests?\b[^\n]* (?:passed|failed) after [\d.]+ seconds(?: with (?<failed>\d+) issues?\b)?/
    SWIFT_TESTING_SKIPPED = /^\S+ Test (?!run with )[^\n]+ skipped(?=[:.]|$)/
    # Vitest leaves out what is zero.
    VITEST = /^\s*Tests +(\d+ (?:failed|passed|skipped|todo)\b[^\n]*)$/

    FAILED = [
      /: error: -\[([^\]]+)\] : /,                                          # XCTest
      /^\S+ Test (?!run with )(.+?) (?:recorded an issue|failed after)\b/,  # Swift Testing
      /^test (.+?) \.\.\. FAILED$/,                                         # cargo test
      /^test at [^\n]*\n✖ (.+?) \([\d.]+ms\)$/,                             # node --test
      /^not ok \d+ - (?!.* # (?:SKIP|TODO))(.+)$/,                          # node --test, as TAP
      /^\s+\d+\) (?:Failure|Error):\n(\S+#[^\s:]+)/,                        # minitest
      /^(?:Failure|Error): (\S+\(\S+\)):/,                                  # test-unit
      /^rspec \S+ # (.+)$/,                                                 # RSpec
      /^(?:FAIL|ERROR): (\S+ \(\S+\))/,                                     # unittest
      /^ FAIL  (\S+ > .+)$/,                                                # Vitest
      /^(\S+ > .+) FAILED$/                                                 # Gradle
    ].freeze
    # node --test and unittest count a file that does not load as a failed test.
    NOT_LOADED = /\A\S+\.[cm]?[jt]sx?\z|_FailedTest/

    STARTED = /^Test Case '[^']+' started|^\S+ Test (?!run\b)[^\n]+ started\.|^running [1-9]\d* tests?$/
    CRASHED = /Fatal error: |unexpected signal|\(signal: \d+/

    module_function

    # 'tests' is how many ran, or nil when no known runner summed up. +pattern+
    # finds a failed test in the output of another runner.
    def read(output, pattern = nil)
      text = output.dup.force_encoding(Encoding::UTF_8).scrub.gsub(/\e\[[\d;]*m/, '')
      swift = sums(text, SWIFT_TESTING)
      swift.last['skipped'] = text.scan(SWIFT_TESTING_SKIPPED).size if swift.any?
      all = SUMMARIES.flat_map { |summary| sums(text, summary) } + swift + text.scan(VITEST).map { |(line)| in_words(line) }
      unloaded, names = [*FAILED, *pattern].flat_map { |failure| text.scan(failure).flatten }.uniq.partition { |name| name.match?(NOT_LOADED) }

      failed = [add(all, 'failed') + add(all, 'errors') - unloaded.size, names.size].max
      # A crash takes the summary with it, and the test that was running.
      failed = 1 if failed.zero? && text.match?(STARTED) && text.match?(CRASHED)
      ran = add(all, 'total') + add(all.reject { |sum| sum.key?('total') }, 'passed', 'failed', 'skipped') - add(all, 'skipped')
      { 'tests' => all.empty? ? nil : ran, 'skipped' => add(all, 'skipped'), 'failed' => failed, 'names' => names }
    end

    def sums(text, pattern) = text.to_enum(:scan, pattern).map { Regexp.last_match.named_captures.transform_values(&:to_i) }

    def in_words(line) = line.scan(/(\d+) (failed|passed|skipped)/).to_h { |count, word| [word, count.to_i] }

    def add(sums, *keys) = sums.sum { |sum| sum.values_at(*keys).sum(&:to_i) }
  end
end
