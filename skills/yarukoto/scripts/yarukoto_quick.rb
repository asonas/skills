# frozen_string_literal: true

require_relative 'yarukoto_quick_picker'

module Yarukoto
  # Keep old Quick Terminal launch commands working. The parent owns the
  # conversation, including its input buffer. Never forward a selection.
  module Quick
    module_function

    def run(argv)
      raise Error, 'unexpected arguments' unless argv.empty?
      raise Error, '端末から本人が起動してください。' if ENV['YARUKOTO_TALK'] || Yarukoto.agent_env?
      raise Error, 'Rex の端末から開いてください。' if ENV['REX_BLOCK'].to_s.empty? || !$stdin.tty? || !$stdout.tty?
      raise Error, 'この Mac が担当する区分がありません。' if Yarukoto.served_areas.empty?

      QuickPicker.new.run(on_select: method(:focus_parent)) { Yarukoto.pending_asks }
    rescue Interrupt
      nil
    end

    def focus_parent(row)
      number = row.fetch('number')
      parent = Yarukoto.parent_terminal
      return "##{number}　親方の端末が登録されていません。" unless parent&.match?(/\Ablock:[a-zA-Z0-9-]+\z/)
      return "##{number}　q で一覧を閉じて、ここで答えてください。" if parent == ENV['REX_BLOCK']

      _, _, status = Open3.capture3('rex', 'block', 'focus', parent, '-s', parent)
      raise Error unless status.success?

      "##{number}　親方の端末で番号を添えて答えてください。"
    rescue Error, SystemCallError
      "##{number}　親方の端末に移動できません。親方のタブを開いてください。"
    end
  end
end
