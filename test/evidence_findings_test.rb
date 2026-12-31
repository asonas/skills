# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../skills/task-lead/scripts/evidence_findings'

# What asonas reads must not get better because a role ran something again,
# tried less, or was interrupted. So these go through every order of events
# up to a few steps, instead of the ones that somebody thought of.
class EvidenceFindingsTest < Minitest::Test
  Findings = Evidence::Findings
  ME = 'land-widget'

  def every(events, up_to:) = (1..up_to).lazy.flat_map { |size| events.repeated_permutation(size).lazy }

  def findings(records, plans: []) = Findings.new(records, plans: plans, by: ME)

  def run_of(label, by: ME, **state) = { 'kind' => 'run', 'by' => by, 'label' => label, 'ok' => false, 'running' => false }.merge(state.transform_keys(&:to_s))

  # The same bug, tried by one of two checks.
  def try(check, result, sound: true)
    bug = { 'path' => 'price.rb', 'line' => 2, 'old' => 'a > b', 'new' => 'a <= b', 'result' => result }
    { 'kind' => 'mutate', 'base' => 'base', 'dir' => '', 'command' => [check], 'failed' => nil, 'given' => {}, 'sound' => sound, 'old' => nil, 'bugs' => [bug] }
  end

  def result(records) = findings(records).bugs.first&.result

  def test_a_check_counts_as_this_session_ended_it_the_last_time
    passed = run_of('all', ok: true)
    others = [run_of('all'), run_of('all', running: true), run_of('all', ok: true, by: 'exec-widget'), run_of('other', ok: true)]
    every([passed, *others], up_to: 5).each do |records|
      last = records.reverse.find { |record| record['by'] == ME && record['label'] == 'all' }
      problem = findings(records).problem('all')
      last.equal?(passed) ? assert_nil(problem) : refute_nil(problem, records.inspect)
    end
  end

  def test_a_planned_check_never_goes_away_silently
    plan = ->(needs, drops = {}, by: ME) { { 'kind' => 'plan', 'by' => by, 'needs' => needs, 'drops' => drops } }
    events = [plan[['all']], plan[%w[all other]], plan[[], { 'all' => 'why' }], plan[['all'], by: 'exec-widget'], plan[[], { 'all' => 'why' }, by: 'exec-widget']]
    every(events, up_to: 5).each do |plans|
      found = findings([], plans: plans)
      last = plans.reverse.find { |record| record['by'] == ME && (record['needs'].include?('all') || record['drops'].key?('all')) }
      assert_equal [last ? last['needs'].include?('all') : false, last&.dig('drops', 'all')], [found.needed.include?('all'), found.dropped['all']], plans.inspect
    end
  end

  def test_a_missed_bug_stays_missed_until_another_check_catches_it
    weak = [nil, 'hung', 'broke', 'unbuilt'].map { |outcome| try('weak', outcome) } << try('weak', 'caught', sound: false)
    settling = [try('weak', 'caught'), try('weak', 'missed'), try('strong', 'caught'), try('strong', 'missed')]
    every([*weak, *settling], up_to: 4).each do |records|
      tries = records.map { |record| [record['command'].first, record['sound'] ? record['bugs'].first['result'] : 'broke'] }
      catchers = tries.filter_map { |check, outcome| check if outcome == 'caught' && !tries.include?([check, 'missed']) }
      expected = if catchers.any? then 'caught'
                 elsif tries.any? { |_, outcome| outcome == 'missed' } then 'missed'
                 end
      found = result(records)
      assert_equal [expected], [(found if Findings::SETTLED.include?(found))], tries.inspect
      # In whatever order they came, and whatever happened after that without telling anything.
      assert_equal [found], [result(records.reverse)], tries.inspect
      weak.each { |more| assert_equal found, result([*records, more]), tries.inspect } if expected
    end
  end

  # It is not there any more when somebody breaks the change later.
  def test_a_check_outside_the_repository_does_not_count_as_one_of_its_tests
    old = { 'files' => ['price.rb'], 'result' => 'caught' }
    outside = ->(outcome) { try('ruby', outcome).merge('given' => { '/state/check.rb' => 'puts 1' }, 'old' => old) }
    assert_equal 'missed', result([try('ruby', 'missed'), outside['caught']])
    assert_equal 'caught', result([try('ruby', 'caught'), outside['missed']])
    alone = findings([outside['caught']])
    assert_equal [[], [], []], [alone.bugs, alone.old_code('base'), alone.tried('base')]
  end

  def test_old_code_in_several_files_does_not_speak_for_each_of_them
    with_old = ->(files, base = 'base') { try('all', nil).merge('base' => base, 'bugs' => [], 'old' => { 'files' => files, 'result' => 'caught' }) }
    assert_empty findings([with_old[%w[a.rb b.rb]]]).tried('base')
    assert_equal ['a.rb'], findings([with_old[%w[a.rb]]]).tried('base')
    assert_empty findings([with_old[%w[a.rb], 'an older main']]).tried('base')
  end

  def test_without_a_session_nothing_counts
    assert_equal [[], 'was not run by this session'],
                 Findings.new([run_of('all', ok: true, by: nil)], plans: [{ 'by' => nil, 'needs' => ['all'], 'drops' => {} }], by: nil).then { |found| [found.needed, found.problem('all')] }
  end
end
