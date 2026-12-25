# frozen_string_literal: true

require 'digest'
require_relative 'yarukoto_merge_git'

module Yarukoto
  # Only the parent prepares a plan. Neither an item synced from the Vault
  # nor the consultation agent supplies Git arguments at approval time.
  module MergePlan
    module_function

    OPS = %w[merge merge-push].freeze
    PREFIX = 'main へのマージ案　'

    def snapshot(plan)
      MergeGit.snapshot(**plan.slice('dir', 'repo', 'source', 'through').transform_keys(&:to_sym))
    end

    def path(id)
      raise Error, 'invalid item id' unless ID_PATTERN.match?(id.to_s)

      File.join(Yarukoto.state_dir, 'talks', 'merges', "#{id}.json")
    end

    def revision(data, body)
      Digest::SHA256.hexdigest(Yarukoto.render(data.except('updated'), body.chomp))
    end

    def check_lead(plan)
      return if plan['lead'].to_s.empty?

      known = Yarukoto.leads
      raise Error, 'cannot verify the lead' unless known
      raise Error, 'asonas is working with this lead directly' if known.dig(plan['lead'], 'taken')
    end

    def propose(argv)
      raise Error, 'only the parent may propose a merge' if ENV['YARUKOTO_TALK'] || !Yarukoto.in_parent_terminal?

      plan = { 'id' => SecureRandom.hex(8), 'push' => false }
      required = %w[dir source through impact exclude checks]
      rest = OptionParser.new do |o|
        required.each { |key| o.on("--#{key} VALUE") { |v| plan[key] = v } }
        o.on('--push') { plan['push'] = true }
      end.parse(argv)
      raise Error, 'expected exactly one item id' unless rest.size == 1
      required.each do |key|
        v = plan[key].to_s
        raise Error, "expected one nonempty line for --#{key}" if v.strip.empty? || v.match?(/[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]/)
      end
      id = rest.first
      data, body = Yarukoto.locked { Yarukoto.load(id) }
      Yarukoto.check_parent_handles(id, data)
      unless data['kind'] == 'task' && data['owner'] != 'asonas' && %w[todo doing waiting].include?(data['status'])
        raise Error, 'expected an accepted task handled by the parent'
      end
      plan['item'] = id
      plan['repo'] = data['repo'].to_s.downcase
      plan['lead'] = data['lead']
      check_lead(plan)
      plan['git'] = snapshot(plan)
      action = plan['push'] ? 'マージして push してよいですか？' : '手元でマージしてよいですか？（push なし）'
      plan['question'] = "#{PREFIX}#{plan['repo']} の #{plan['source']} を #{plan['through'][0, 12]} まで#{action}"
      question = [plan['question'], details(plan)].join("\n")
      Talk.locked do
        latest = Talk.overview.dig(id, :conclusion)
        raise Error, 'read the latest talk result first' if latest && !latest['received_at']

        Yarukoto.set([id, 'status=waiting'], out: nil) do |current, text|
          raise Error, 'item changed during Git checks' unless [current, text] == [data, body]

          updated = Yarukoto.append_note(text, question, 'oyakata')
          plan['revision'] = revision(current.merge('status' => 'waiting'), updated)
          file = path(id)
          FileUtils.mkdir_p(File.dirname(file), mode: 0o700)
          tmp = "#{file}.#{Process.pid}.tmp"
          File.open(tmp, 'w', 0o600) { |f| f.write(JSON.generate(plan)) }
          File.rename(tmp, file)
          updated
        end
      end
      puts question
    end

    def details(plan)
      git = plan.fetch('git')
      method = git['ff'] ? 'fast-forward' : '署名付きマージコミットを作成'
      lines = ["#{plan['repo']}　#{plan['source']} → main（#{method}）",
               "現在の main　#{git['base']}", "取り込む末尾　#{plan['through']}",
               "対象 #{git['commits'].size} 件　#{git['stat']}", *git['commits'].map { |v| "  #{v}" }]
      lines << "ブランチ先端 #{git['tip']} までの後続コミットは含めません。" if git['tip'] != plan['through']
      lines << "対象外　#{plan['exclude']}" << "確認結果　#{plan['checks']}" << "影響　#{plan['impact']}"
      lines.join("\n")
    end

    def current(c, answered: false)
      file = path(c['item'])
      return unless File.file?(file)

      plan = JSON.parse(File.read(file))
      return unless plan['item'] == c['item'] && plan['question'] == c['question']

      data, body = Yarukoto.load(c['item'])
      Yarukoto.check_parent_handles(c['item'], data)
      if answered
        # Only the exact note written for this conclusion may have been
        # appended since the question was shown.
        body, stamp, tail = body.rpartition(/\n- \d{4}-\d\d-\d\d \d\d:\d\d talk: /)
        return if stamp.empty? || tail.chomp != Talk.answer_text(c).gsub("\n", "\n  ")
      end
      plan if plan['revision'] == revision(data, body)
    rescue JSON::ParserError, SystemCallError, Error
      nil
    end

    def permission(c, op)
      plan = current(c)
      raise Error, 'マージ案が変わりました。質問を開き直してください。' unless plan && plan['id'] == c['plan_id']
      raise Error, 'push is outside this plan' if op == 'merge-push' && !plan['push']

      { 'op' => op, 'repo' => plan['repo'], 'target' => 'main', 'plan' => plan, 'used_at' => nil }
    end

    def action(p)
      p['op'] == 'merge-push' ? 'main にマージして origin/main に push' : '手元の main にマージのみ。push なし'
    end

    def prompt(p)
      [details(p['plan']), "許可する操作　#{action(p)}"].join("\n")
    end

    def confirmation(p)
      options = ['詳細を聞く', '後で', '見送る']
      options.unshift('マージだけ') if p['op'] == 'merge-push'
      ["マージの確認（今回の1回だけ）", prompt(p),
       "承認する場合は「はい」（yes / hai）。ほかに「#{options.join('」「')}」も選べます。"].join("\n")
    end

    def pending(t)
      t.dig('pending', 'permits', 0, 'plan')
    end

    def affirmative?(text)
      %w[はい yes hai].include?(text.unicode_normalize(:nfkc).strip.downcase.sub(/[。.!！]+\z/, ''))
    end

    def lookup(id, label)
      raise Error, 'only the parent terminal may use a permit' if ENV['YARUKOTO_TALK'] || !Yarukoto.in_parent_terminal?

      t, c = Talk.latest_for(id)
      raise Error, 'read the latest talk result first' unless c && c['received_at']
      p = c['permits'].find { |v| v['plan'] && Talk.permit_label(v) == label }
      raise Error, 'no such merge permit' unless p && !c['withdrawn_at']
      raise Error, 'permit used or invalidated' if p['used_at'] || p['invalidated_at']

      [t, c, p]
    end

    def use(id, label)
      _, answer, permit = Talk.locked { lookup(id, label) }
      plan = permit['plan']
      # Never wait for the remote with a lock held. A correction, withdrawal
      # or another consumption can arrive while ls-remote is running.
      failure = begin
        if Yarukoto.locked { current(answer, answered: true) } != plan
          'item or plan changed'
        elsif snapshot(plan) != plan['git']
          'Git state changed'
        else
          check_lead(plan)
          nil
        end
      rescue Error => e
        e.message
      end
      Talk.locked do
        Yarukoto.locked do
          t, c, p = lookup(id, label)
          raise Error, 'approval changed' unless c['id'] == answer['id'] && p == permit
          failure ||= 'item or plan changed' unless current(c, answered: true) == plan
          p[failure ? 'invalidated_at' : 'used_at'] = Talk.now
          Talk.save(t)
        end
      end
      raise Error, "#{failure}; merge permit invalidated, propose again" if failure

      puts "permit used: #{label}", prompt(permit), "checkout: #{plan['dir']}", "expected tree: #{plan['git']['tree']}"
    end
  end
end
