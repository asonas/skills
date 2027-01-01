# frozen_string_literal: true

require_relative 'evidence_exposure'
require_relative 'evidence_unasked'

module Evidence
  # The message that asks asonas whether a change may enter main. What a
  # machine can know comes from the records and from GitHub, and only that may
  # call the change ready. The rest are the short lines of the Lander's review.
  class Card
    READY = '入れてよい'
    ASK = '判断が必要'
    NOT_YET = 'まだ入れない'
    FIRST = %w[変更 場所 入ると動く物 間違っていたら 確かめた 見ていない].freeze
    TO_DO = 'asonas がする事'
    NEEDED = { READY => FIRST, ASK => [*FIRST, '問い'], NOT_YET => ['変更', '理由', '直し方', '次', TO_DO] }.freeze
    # What asonas said to the question of the last card.
    ANSWER = 'asonas の答え'
    # Why this may enter main before asonas has seen the card.
    UNASKED = '聞かない理由'
    OPTIONAL = ['画像', '試すなら', 'こちらで決めた事', ANSWER, UNASKED].freeze
    # asonas decides within seconds, so a line has to be taken in at one look.
    LIMITS = Hash.new(90).merge('変更' => 50, '問い' => 150, '試すなら' => 200).freeze
    NONE = /\A(?:なし|無し|無い|ない)。?\z/
    # Left as it is in the template.
    BLANK = /\A(?:<.*>)?\z/
    ON_GITHUB = /\ACI: /

    def initialize(path)
      @tip = File.basename(path)[/\Areview-(\h{40})\.md\z/, 1] or raise Error, 'the review has to be named review-<40-digit commit>.md'
      raise Error, 'only a session that muse-task started can ask asonas' unless Evidence.session

      @said = File.read(path).scan(/^- ([^:：\n]+)[:：][ 　]*(.*?)[ 　]*$/).reverse.to_h
      @verdict = @said['判定']
      raise Error, "判定 has to be one of #{NEEDED.keys.join(', ')}" unless NEEDED.key?(@verdict)

      @tree = Tree.new
      @findings = Evidence.findings(@tree.store, @tip)
      @faults = []
      # What this session ran itself with success, or nil while something is missing.
      @passed = []
    end

    def show
      lines = self.lines
      puts text(lines)
      @tree.store.start(@tip, { 'kind' => 'card', 'verdict' => @verdict, 'main' => @main, 'place' => @said['場所'], 'lines' => lines, 'passed' => @passed, 'ok' => true })
      0
    end

    # Right before the change enters main: is it still what asonas said yes to?
    def verify
      raise Error, "only what is #{READY} can enter main" unless @verdict == READY

      now = lines
      last = @findings.shown or raise Error, "no card was printed for #{short}"
      raise Error, "the last card was #{last['verdict']}" if last['verdict'] == NOT_YET
      raise Error, 'main has moved since the last card, so print it and ask again' unless last['main'] == @main

      asked = last['verdict'] == ASK
      raise Error, "#{ANSWER} is empty, and the last card asked for a decision" if asked && blank?(ANSWER)

      # The line about the checks may change: GitHub can have finished since.
      expected = asked ? ['検査', ANSWER] : ['検査']
      differ = ((now.keys | last['lines'].keys) - expected).reject { |key| now[key] == last['lines'][key] }
      differ.unshift('検査') unless last['passed'] && (last['passed'] - @passed).empty?
      differ.unshift('場所') unless last['place'] == @said['場所']
      raise Error, "asonas has not seen this as it is now, so print it and ask again: #{differ.join(', ')}" unless differ.empty?

      @tree.store.start(@tip, { 'kind' => 'verify', 'verdict' => @verdict, 'unasked' => @unasked, 'lines' => now, 'ok' => true })
      puts "#{short} is what the last card showed, and main is still at #{@main[0, 7]}."
      puts @unasked ? 'That card asked nothing: bring this in now, and tell asonas afterwards.' : 'That card asked: go on only if the answer was to let this in.'
      0
    end

    private

    def text(lines)
      question = case @verdict
                 when READY then @unasked ? unasked : ready_question
                 when ASK then @said['問い']
                 end
      ["**#{@verdict}** #{name}: #{lines['変更']}", '', *lines.except('変更').map { |key, line| "- #{key}: #{line}" }, *(['', question] if question)].join("\n")
    end

    # What asonas gets to see, in the order that decides.
    def lines
      check_words
      stop_on_faults
      return waiting if @verdict == NOT_YET

      shown = @said.slice('変更', '入ると動く物', '間違っていたら', '確かめた')
      OPTIONAL.each { |key| shown[key] = @said[key] unless blank?(key) }
      shown['見ていない'] = unseen
      shown.merge!(facts)
      doubts = self.doubts
      @unasked = [@verdict == READY, trial.tried?, given(UNASKED), !given('問い'), doubts.empty?].all?
      @unasked ? shown : shown.except(UNASKED).merge(doubts)
    end

    # What asonas has to see first, where a change may go in unasked.
    def doubts
      return {} unless @main && trial.tried?

      found = Exposure.found(@main, @tip, dir: @tree.top)
      warn "evidence: everybody would see these:\n  #{found.join("\n  ")}" if found.size > 3
      { '私的かもしれない物' => ([*found.first(3), *("ほか #{found.size - 3} 件" if found.size > 3)].join('、') if found.any?),
        '聞く理由' => ("聞かずに入れる試しは止まっている。#{trial.closed}" if trial.closed && given(UNASKED)) }.compact
    end

    def trial = @trial ||= Unasked.new(@tree, @main)

    # Nothing is asked here, so the card has to tell how the change goes on
    # without an answer, and where to object to a fix that was not asked about.
    def waiting
      shown = @said.slice(*NEEDED[NOT_YET])
      return shown if @said['直し方'].match?(NONE)

      shown.merge(TO_DO => "#{@said[TO_DO].delete_suffix('。')}。直し方を変えたい時は番頭に伝える")
    end

    # What the machine knows. A question may come before everything is checked.
    def facts
      check_place
      found = { '検査' => "#{own_checks}。#{ci}", '見張り' => guard } if @main
      return found if @faults.empty?

      stop_on_faults if @verdict == READY
      warn "evidence: not ready yet:\n  #{@faults.join("\n  ")}"
      @passed = nil
      { '検査' => '要る検査は、まだ揃っていない' }
    end

    def unasked
      "聞かずに #{name} の main に入れます。試しの #{trial.landed.size + 1} 件目です。先に聞いてほしかった時は、番頭に伝えてください。"
    end

    def ready_question
      return "#{name} の PR ##{request}（#{short}）を main にマージしてよいですか？" if request

      "#{name} の main に、#{@said['場所']} の #{short} を早送りして push してよいですか？"
    end

    def blank?(key) = @said[key].to_s.match?(BLANK)

    def given(key) = (@said[key] unless blank?(key) || @said[key].match?(NONE))

    def short = @tip[0, 7]

    def git(...) = Evidence.git(...)

    def stop_on_faults
      raise Error, "this cannot be shown as #{@verdict}:\n  #{@faults.join("\n  ")}" unless @faults.empty?
    end

    def check_words
      @faults.concat(NEEDED[@verdict].select { |key| blank?(key) }.map { |key| "#{key} is empty" })
      [*NEEDED[@verdict], *(OPTIONAL - ['画像']), '見張り'].each do |key|
        size = @said[key].to_s.size
        @faults << "#{key} has #{size} characters; #{LIMITS[key]} fit" if size > LIMITS[key]
      end
      @faults << "#{ANSWER} is there, but nobody has answered this question yet" if @verdict == ASK && !blank?(ANSWER)
      seen = blank?('画像') || (File.absolute_path?(@said['画像']) && File.file?(@said['画像']))
      @faults << "画像 is not the absolute path of a file: #{@said['画像']}" unless seen
    end

    def repository = @tree.repository

    def name = repository.split('/').last

    def request = @said['場所'][/\APR #(\d+)\z/, 1]

    # Nothing may have moved since the evidence was gathered. Finds the tip of
    # main, unless the change has to take in what is new there.
    def check_place
      now = request ? pull_request : git('rev-parse', '--verify', "refs/heads/#{@said['場所']}").chomp
      @faults << "#{@said['場所']} is at #{now.to_s[0, 7]} now, not at #{short}: judge that commit" unless now == @tip
      main = github('git/ref/heads/main').dig('object', 'sha')
      return @faults << "main already holds #{short}" if ancestor?(@tip, main)
      return @faults << "main is at #{main[0, 7]} now, and #{short} does not contain it: the change needs main merged in, and new checks" unless ancestor?(main, @tip)

      signatures = git('log', '--format=%h %G?', "#{main}..#{@tip}").lines.map(&:split).reject { |_, state| state == 'G' }
      unsigned = signatures.filter_map { |commit, state| commit if state == 'N' }
      @faults << "not signed: #{unsigned.join(', ')}" if unsigned.any?
      @faults << "a signature is not good, or its key cannot be read here: #{(signatures.map(&:first) - unsigned).join(', ')}" if signatures.size > unsigned.size
      @main = main
    end

    def pull_request
      found = github("pulls/#{request}")
      @faults << "PR ##{request} is #{found['state']}" unless found['state'] == 'open'
      @faults << "PR ##{request} goes to #{found.dig('base', 'ref')}, not to main" unless found.dig('base', 'ref') == 'main'
      found.dig('head', 'sha')
    end

    def ancestor?(...) = Evidence.ancestor?(...)

    def changed = @changed ||= Evidence.changed_files(@main, @tip, dir: @tree.top)

    # Only what this session ran itself counts: another worktree may hold
    # leftovers that make a check pass.
    def own_checks
      return '文書だけの変更で、動かした検査は無い' if @findings.needed.empty? && changed.all? { |path| Mutants.doc?(path) }

      @faults << 'no check is planned: evidence plan NAME...' if @findings.needed.empty?
      @passed = @findings.needed.grep_v(ON_GITHUB).filter_map do |label|
        problem = @findings.problem(label)
        # Another check could be told in the same words.
        next [own_check(label), *@findings.runs(label).last.values_at('command', 'dir', 'given')] unless problem

        @faults << "#{label} #{problem} at #{short}: evidence run --label '#{label}'"
        nil
      end
      @passed.empty? ? '手元で動かした検査は無い' : "#{@passed.map(&:first).join('、')}が通った"
    end

    def own_check(label)
      *before, last = @findings.runs(label)
      failed = before.reject { |run| run['ok'] }
      notes = []
      # Only a check that is called a test claims that some test ran.
      notes << '件数は不明' if last['tests'].nil? && label.match?(/テスト|test/i)
      notes << "#{last['skipped']} 件は飛ばした" if last['skipped'].positive?
      notes << "#{failed.size} 回落ちた後#{'、別のコマンドで' if failed.any? { |run| run['command'] != last['command'] }}" if failed.any?
      "#{label}#{" #{last['tests']} 件" if last['tests']}#{"（#{notes.join('、')}）" if notes.any?}"
    end

    def ci
      found = checks_on_github
      needed = @findings.needed.grep(ON_GITHUB).map { |label| label.sub(ON_GITHUB, '') }
      needed.each do |check|
        results = found[check] || ['not there']
        @faults << "the check #{check} on GitHub is #{results.uniq.join(', ')} at #{short}" unless results.all?('success')
      end
      given_up = @findings.dropped.keys.map { |label| label.sub(ON_GITHUB, '') }
      open = found.except(*needed, *given_up).reject { |_, results| (results - %w[success skipped neutral]).empty? }
      @faults << "CI has not passed: #{open.map { |check, results| "#{check} (#{results.uniq.join(', ')})" }.join(', ')}" if open.any?
      passed = found.count { |_, results| results.all?('success') }
      passed.zero? ? 'CI は動いていない' : "CI の #{passed} 個も通った"
    end

    # The name of each check at this commit => what became of it. Two workflows
    # may use the same name.
    def checks_on_github
      runs = github("commits/#{@tip}/check-runs?per_page=100", never_pushed: { 'total_count' => 0, 'check_runs' => [] })
      statuses = github("commits/#{@tip}/status?per_page=100")
      raise Error, 'GitHub has more than 100 checks here, which this does not read' if [runs, statuses].any? { |all| all['total_count'] > 100 }

      results = runs['check_runs'].map { |run| [run['name'], run['conclusion'] || run['status']] } + statuses['statuses'].map { |status| status.values_at('context', 'state') }
      results.group_by(&:first).transform_values { |same| same.map(&:last) }
    end

    # Whether a test fails when this change breaks, whoever tried it.
    def guard
      code = changed.reject { |path| Mutants.doc?(path) || Mutants.test?(path) }
      return changed.all? { |path| Mutants.doc?(path) } ? '文書だけの変更' : 'テストと文書だけの変更' if code.empty?

      old = @findings.old_code(@main).map(&:result)
      results = @findings.bugs.map(&:result).tally
      missed = results.fetch('missed', 0)
      settled = missed + results.fetch('caught', 0)
      untried = code - @findings.tried(@main)

      facts = []
      facts << '変更を元に戻すと、テストが落ちる' if old.include?('caught')
      facts << '変更を元に戻しても、テストが落ちない' if old.include?('missed')
      facts << "わざと #{settled} 通りに壊すと、#{missed.zero? ? 'どれもテストが落ちる' : "#{missed} 通りはテストが落ちない"}" if settled.positive?
      facts << (untried == code ? '壊して試していない' : "#{untried.size} ファイルは壊して試していない") if untried.any?
      weak = missed.positive? || untried.any? || old.include?('missed')
      reason = given('見張り')
      @faults << "見張り has to say why this is enough: #{facts.join('。')}#{" (#{untried.first(5).join(', ')})" if untried.any?}" if weak && !reason
      [*facts, *reason].join('。')
    end

    # What the Lander has not seen, and what it decided not to check after all.
    def unseen
      given_up = @findings.dropped.map { |label, why| "#{label.sub(ON_GITHUB, 'CI の ')}は外した（#{why}）" }
      [*(@said['見ていない'] unless given_up.any? && @said['見ていない'].match?(NONE)), *given_up].join('。')
    end

    def github(path, never_pushed: nil)
      out, err, status = Open3.capture3('gh', 'api', "repos/#{repository}/#{path}")
      return JSON.parse(out) if status.success?
      return never_pushed if never_pushed && err.include?('HTTP 422')

      raise Error, "gh api #{path}: #{err.strip}"
    end
  end
end
