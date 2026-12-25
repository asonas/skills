# frozen_string_literal: true

require_relative 'yarukoto_quick_picker'

module Yarukoto
  # The picker and Claude take turns in the same foreground terminal. Hiding
  # Quick Terminal leaves the process, the input buffer and the hooks intact.
  module Quick
    module_function

    def run(argv)
      raise Error, 'unexpected arguments' unless argv.empty?
      raise Error, '端末から本人が起動してください。' if ENV['YARUKOTO_TALK'] || Yarukoto.agent_env?
      block = ENV['REX_BLOCK']
      raise Error, 'Rex の端末から開いてください。' if block.to_s.empty? || !$stdin.tty? || !$stdout.tty?
      raise Error, 'この Mac が担当する区分がありません。' if Yarukoto.my_areas.empty?
      picker = QuickPicker.new
      while (row = picker.run { candidates })
        begin
          discuss(row, block)
        rescue Error, SystemCallError => e
          warn "#{e.message}\nEnter で一覧に戻ります。"
          break unless $stdin.gets
        end
      end
    rescue Interrupt
      nil
    end

    def candidates
      known = Yarukoto.leads
      raise Error, 'リードの状態を確認できません。' unless known
      Talk.queue(known: known, assign_numbers: false)
    end

    def start(row, block)
      parent = Yarukoto.muse_task('parent').strip
      raise Error, '親方の端末と別の端末を使ってください。' if parent == block
      state, info = Talk.process(parent)
      raise Error, '親方の端末を確認できません。' unless state == 'open'
      cwd = Talk.parent_cwd(info)
      known = Yarukoto.leads
      raise Error, 'リードの状態を確認できません。' unless known
      Talk.locked do
        Talk.records.each do |r|
          next unless r['queue'] && !r['closed_at'] && !r['finished_at']
          case Talk.process(r['block']).first
          when 'open' then raise Error, 'ほかの相談が開いています。先にその相談を終了してください。'
          when 'unreachable' then raise Error, '開いている相談の状態を確認できません。'
          end
        end
        selection = row.slice('id', 'question', 'lead')
        t = Talk.new_session(parent, row['id']).merge('block' => block, 'selection' => selection)
        Yarukoto.locked do
          if Talk.queue(t, known: known).empty?
            raise Error, '質問が変わりました。最新の一覧から選び直してください。'
          end
          Talk.save(t)
        end
        [t, cwd]
      end
    end

    def discuss(row, block)
      talk, cwd = start(row, block)
      puts '選んだ1件を Claude と話します。/exit で一覧に戻ります。'
      ok = system(Talk.claude_env(talk['id']), 'claude', '--permission-mode', 'auto', '-n', '相談', '--session-id', talk['id'],
                  *Talk.claude_options(Talk.hook_settings, talk), chdir: cwd)
      raise Error, 'Claude が正常に終了しませんでした。' unless ok
    ensure
      if talk
        Talk.locked do
          latest = Talk.current_for(talk['id'])
          latest['closed_at'] = Talk.now
          latest['pending'] = nil
          Talk.save(latest)
        end
      end
    end
  end
end
