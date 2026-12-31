# frozen_string_literal: true

module Evidence
  # What the records of one commit show together. Running something again, or
  # trying less, never makes the picture better: a check counts as it ended the
  # last time, and a bug that a check missed stays missed.
  class Findings
    Bug = Struct.new(:title, :files, :result)
    Try = Struct.new(:bug, :check, :result, :title, :files)

    # What can become of a bug. Only the first two tell something about the tests.
    # caught: a test failed. missed: the check passed. hung: it did not end in
    # time. broke: it ended badly without a failed test. unbuilt: --build failed.
    RESULTS = %w[caught missed hung broke unbuilt].freeze
    SETTLED = %w[caught missed].freeze

    # The checks that the session decided on, and those that it gave up => why.
    attr_reader :needed, :dropped

    # +by+ is the session whose own runs count, and +plans+ is what it decided
    # to check, at this commit and at earlier ones.
    def initialize(records, plans:, by:)
      # A check that a role keeps outside the repository is gone when somebody breaks the change later.
      @lasting = records.select { |record| record['given'].to_h.empty? }
      @own = by ? records.select { |record| record['by'] == by } : []
      @needed = []
      @dropped = {}
      plans.each do |plan|
        next unless by && plan['by'] == by

        @needed = (@needed | plan['needs']) - plan['drops'].keys
        @dropped = @dropped.except(*plan['needs']).merge(plan['drops'])
      end
    end

    # Why the check does not count as passed, or nil.
    def problem(label)
      last = runs(label).last
      return 'was not run by this session' unless last
      return 'is still running, or was stopped,' if last['running']

      'failed the last time' unless last['ok']
    end

    # Every run of the check by this session, oldest first.
    def runs(label) = @own.select { |record| record['kind'] == 'run' && record['label'] == label }

    # The last card that this session printed.
    def shown = @own.reverse.find { |record| record['kind'] == 'card' }

    # The small bugs, and the bugs that somebody chose.
    def bugs
      settled(@lasting.flat_map do |record|
        case record['kind']
        when 'mutate'
          record['bugs'].map do |bug|
            try(record, bug.values_at('path', 'line', 'old', 'new'), bug['result'], "#{bug['path']}:#{bug['line']}  #{bug['old']}  =>  #{bug['new']}", [bug['path']])
          end
        when 'plant' then [try(record, record['bug'], record['result'], record['note'], [record['path']])]
        else []
        end
      end)
    end

    # The code of +base+, put back under the new tests.
    def old_code(base)
      with_old = @lasting.select { |record| record['kind'] == 'mutate' && record['base'] == base && record['old'] }
      settled(with_old.map { |record| try(record, record['old']['files'], record['old']['result'], 'the old code', record['old']['files']) })
    end

    # The files where a check noticed a bug, or was seen to miss one. When old
    # code in several files is noticed, one of them may be the only reason.
    def tried(base)
      alone = old_code(base).select { |old| old.files.size == 1 }
      (bugs + alone).select { |bug| SETTLED.include?(bug.result) }.flat_map(&:files).uniq
    end

    private

    # A failure tells something only if the check passed again without the bug.
    def try(record, bug, result, title, files)
      result = 'broke' if result == 'caught' && !record['sound']
      Try.new(bug, record.values_at('dir', 'command', 'failed'), result, title, files)
    end

    # The same check on the same code should answer the same each time. If it
    # did not, the miss is what may happen again. But another check may well
    # notice what the first one cannot see.
    def settled(tries)
      tries.select(&:result).group_by(&:bug).map do |_, same|
        answers = same.group_by(&:check).values.map { |again| ((%w[missed] | RESULTS) & again.map(&:result)).first }
        Bug.new(same.last.title, same.last.files, (RESULTS & answers).first)
      end
    end
  end
end
