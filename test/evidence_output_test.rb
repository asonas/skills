# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../skills/task-lead/scripts/evidence_output'

# The outputs are shortened from real ones. What is read wrongly here would
# count a bug as caught, or a check as passed, that was not.
class EvidenceOutputTest < Minitest::Test
  def assert_read(tests, skipped, failed, names, output)
    assert_equal({ 'tests' => tests, 'skipped' => skipped, 'failed' => failed, 'names' => names }, Evidence::Output.read(output), output)
  end

  def test_failed_tests_are_counted_and_named
    assert_read 1, 1, 1, ['KitTests.PostTests testFollow'], <<~TEXT
      /x/PostTests.swift:4: error: -[KitTests.PostTests testFollow] : XCTAssertTrue failed
      Test Case '-[KitTests.PostTests testFollow]' failed (0.153 seconds).
      Test Suite 'KitTests.xctest' failed at 2026-12-31 21:48:29.614.
      \t Executed 2 tests, with 1 test skipped and 1 failure (0 unexpected) in 0.153 (0.154) seconds
      Test Suite 'All tests' failed at 2026-12-31 21:48:29.614.
      \t Executed 2 tests, with 1 test skipped and 1 failure (0 unexpected) in 0.153 (0.154) seconds
      ✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.
    TEXT
    assert_read 1, 1, 1, ['reads()'], <<~TEXT
      ◇ Test reads() started.
      ✘ Test reads() recorded an issue at ReadTests.swift:5:3: Expectation failed: 1 == 2
      ✘ Test reads() failed after 0.001 seconds with 1 issue.
      ➜ Test waits() skipped: "later"
      ✘ Test run with 2 tests in 0 suites failed after 0.001 seconds with 1 issue.
    TEXT
    assert_read 2, 1, 1, ['tests::wrong'], <<~TEXT
      running 3 tests
      test tests::later ... ignored
      test tests::adds ... ok
      test tests::wrong ... FAILED

      test result: FAILED. 1 passed; 1 failed; 1 ignored; 0 measured; 0 filtered out; finished in 0.00s
    TEXT
    assert_read 2, 0, 1, ['adds wrongly'], <<~TEXT
      ✔ adds (0.321417ms)
      ✖ adds wrongly (0.395417ms)
      ℹ tests 2
      ℹ suites 0
      ℹ pass 1
      ℹ fail 1
      ℹ cancelled 0
      ℹ skipped 0

      ✖ failing tests:

      test at node/bad.test.mjs:4:1
      ✖ adds wrongly (0.395417ms)
    TEXT
    assert_read 3, 1, 2, ['A#test_b', 'A#test_c'], <<~TEXT
        1) Failure:
      A#test_b [rb/mt.rb:4]:
      Expected false to be truthy.

        2) Error:
      A#test_c:
      RuntimeError: x

      4 runs, 2 assertions, 1 failures, 1 errors, 1 skips
    TEXT
    assert_read 1, 0, 1, [], "1 runs, 0 assertions, 0 failures, 1 errors, 0 skips\n"
    assert_read 3, 1, 1, ['adds wrongly'], "ok 1 - adds\nnot ok 2 - adds wrongly\nnot ok 3 - later # TODO\n# tests 4\n# suites 0\n# pass 2\n# fail 1\n# cancelled 0\n# skipped 1\n"
    assert_read 2, 1, 1, ['a fails'], "3 examples, 1 failure, 1 pending\n\nFailed examples:\n\nrspec ./a_spec.rb:4 # a fails\n"
    assert_read 2, 1, 1, ['test_a (test_bad.B.test_a)'], "FAIL: test_a (test_bad.B.test_a)\nAssertionError: 1 != 2\n\nRan 3 tests in 0.000s\n\nFAILED (failures=1, skipped=1)\n"
    # As it comes with colours.
    assert_read 2, 1, 1, ['bad.test.ts > wrong'], "\e[41m\e[1m FAIL \e[22m\e[49m bad.test.ts\e[2m > \e[22mwrong\n\e[2m      Tests \e[22m \e[1m\e[31m1 failed\e[39m\e[22m | 1 passed | 1 skipped (3)\n"
    assert_read 424, 1, 1, [], <<~TEXT
      Failed!  - Failed:     1, Passed:   416, Skipped:     1, Total:   418, Duration: 2 s - Core.Tests.dll (net10.0)
      Passed!  - Failed:     0, Passed:     7, Skipped:     0, Total:     7, Duration: 6 s - Interop.Tests.dll (net10.0)
    TEXT
    assert_read 12, 0, 1, ['FooTest > adds'], "FooTest > adds FAILED\n    java.lang.AssertionError at FooTest.kt:12\n\n12 tests completed, 1 failed\n"
  end

  def test_all_bundles_of_one_run_are_added_up
    assert_read 694, 0, 0, [], <<~TEXT
      Test Suite 'All tests' passed at 2026-12-31 21:48:29.614.
      \t Executed 444 tests, with 0 failures (0 unexpected) in 9.153 (9.154) seconds
      Test Suite 'Selected tests' passed at 2026-12-31 21:49:29.614.
      \t Executed 250 tests, with 0 failures (0 unexpected) in 9.153 (9.154) seconds
    TEXT
  end

  def test_a_file_that_does_not_load_is_not_a_failed_test
    assert_read 1, 0, 0, [], "ℹ tests 1\nℹ suites 0\nℹ pass 0\nℹ fail 1\nℹ cancelled 0\nℹ skipped 0\n\ntest at node/load.test.mjs:1:1\n✖ node/load.test.mjs (38.80575ms)\n  'test failed'\n"
    assert_read 1, 0, 0, [], "ERROR: test_load (unittest.loader._FailedTest.test_load)\nImportError: Failed to import test module: test_load\n\nRan 1 test in 0.000s\n\nFAILED (errors=1)\n"
    assert_read 0, 0, 0, [], "An error occurred while loading ./load_spec.rb.\n\n0 examples, 0 failures, 1 error occurred outside of examples\n"
    assert_read nil, 0, 0, [], " FAIL  load.test.ts [ load.test.ts ]\nError: Transform failed with 1 error:\n Test Files  1 failed (1)\n      Tests  no tests\n"
    assert_read nil, 0, 0, [], "error: cannot find 'price' in scope\nerror: fatalError\n"
  end

  def test_a_crash_counts_only_while_a_test_runs
    crash = "ReadTests.swift:3: Fatal error: Index out of range\nerror: Exited with unexpected signal code 5\n"
    assert_read nil, 0, 1, [], "◇ Test reads() started.\n#{crash}"
    assert_read nil, 0, 1, [], "Test Case '-[KitTests.PostTests testFollow]' started.\n#{crash}"
    assert_read nil, 0, 1, [], "running 1 test\nCaused by:\n  process didn't exit successfully: `x` (signal: 6, SIGABRT: process abort signal)\n"
    assert_read nil, 0, 0, [], crash
  end

  def test_another_runner_is_read_with_a_pattern
    assert_equal ['adds'], Evidence::Output.read("not good: adds\n", /^not good: (.+)$/)['names']
  end
end
