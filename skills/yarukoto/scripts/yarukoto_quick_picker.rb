# frozen_string_literal: true

require 'io/console'
require 'io/wait'

module Yarukoto
  class QuickPicker
    # Use the terminal's palette, so the picker follows the active Rex theme.
    COLORS = {
      heading: '1;95', count: '30;103', empty: '92', warning: '93',
      selection: '30;106', number: '96', preview: '1;93',
      help: '37', command: '1;96',
      accept: '30;102', move: '30;106', search: '30;103', refresh: '30;104',
      cancel: '30;105', quit: '30;101'
    }.freeze

    def initialize(input: $stdin, output: $stdout, color: ENV['NO_COLOR'].to_s.empty?)
      @input = input
      @output = output
      @color = color
    end

    def run(on_select: nil)
      raise '返事待ちの一覧は端末で開いてください' unless @input.tty? && @output.tty?

      rows = yield
      index = 0
      query = +''
      previous = nil
      notice = nil
      @input.raw do
        begin
          @output.write("\e[?1049h\e[?25l\e[?2004h\e[?1004h")
          loop do
            visible = filter(rows, query)
            index = index.clamp(0, [visible.size - 1, 0].max)
            size = @output.winsize
            draw(size, visible, rows.size, index, query, previous, notice)
            key = read_key(size)
            return if [nil, "\u0003", "\u0004"].include?(key)
            notice = nil unless [:resize, :ignore].include?(key)
            # Rex can keep this terminal hidden for hours. Recheck the queue
            # on focus, retaining the highlighted ID and unfinished search.
            if key == :focus || (key == 'r' && !previous)
              selected = visible[index]
              rows = yield
              index = filter(rows, query).index { |row| row['id'] == selected&.fetch('id') } || 0
              next
            end
            if previous
              case key
              when "\e" then query, previous = previous, nil
              when "\r", "\n" then previous = nil
              when "\u007f", "\b" then query = query.sub(/\X\z/, '')
              when String then query << clean(key) unless key.match?(/\p{Cc}/)
              when Array then query << key.last
              end
              index = 0
              next
            end

            case key
            when 'q' then return
            when 'k', :up then index -= 1
            when 'j', :down then index += 1
            when "\r", "\n"
              selected = visible[index]
              next unless selected
              return selected unless on_select

              # A number can be reused once all questions have been answered.
              rows = yield
              query = +''
              index = rows.index { |row| row['id'] == selected['id'] } || 0
              notice = if rows[index] == selected
                on_select.call(selected)
              else
                '質問が変わりました。最新の一覧から選び直してください。'
              end
            when '/' then previous, query = query, +''
            when "\e" then query, index = +'', 0
            end
          end
        ensure
          @output.write("\e[0m\e[?1004l\e[?2004l\e[?25h\e[?1049l")
          @output.flush
        end
      end
    end

    private

    def read_key(size)
      until @input.wait_readable(0.25)
        return :resize if size != @output.winsize
      end
      key = @input.getc
      return key unless key == "\e" && @input.wait_readable(0.05)
      return :ignore unless ['[', 'O'].include?(@input.getc)

      sequence = +''
      while @input.wait_readable(0.05) && (char = @input.getc)
        sequence << char
        break if char.match?(/[@-~]/) || sequence.size > 32
      end
      case sequence
      when 'I' then :focus
      when 'O' then :ignore
      when 'A' then :up
      when 'B' then :down
      when '200~'
        # Pasted newlines must never select a question.
        text = +''
        while (char = @input.getc)
          text << char
          return [:paste, clean(text.delete_suffix("\e[201~"))] if text.end_with?("\e[201~")
        end
      else :ignore
      end
    end

    def clean(text)
      text.to_s.scrub.gsub(/[\p{Cc}\p{Zl}\p{Zp}\u202a-\u202e\u2066-\u2069]/, ' ')
    end

    def filter(rows, query)
      return rows if query.empty?

      needle = query.downcase
      rows.select do |row|
        row.values_at('title', 'question', 'lead', 'number').any? { |value| clean(value).downcase.include?(needle) }
      end
    end

    # Budget two cells for wide and ambiguous characters. Never split a grapheme.
    def wrap(text, width, limit = 1)
      lines = [+'']
      used = 0
      clean(text).scan(/\X/) do |char|
        cells = char.match?(/\A[ -~\uff61-\uff9f]\z/) ? 1 : 2
        if used + cells > width
          break if lines.size >= limit || cells > width
          lines << +''
          used = 0
        end
        lines.last << char
        used += cells
      end
      lines
    end

    def paint(text, style)
      return text if text.empty? || !style
      code = if @color
        COLORS.fetch(style)
      else
        { heading: '1', selection: '7' }[style]
      end
      code ? "\e[#{code}m#{text}\e[0m" : text
    end

    # Clip first, so terminal escape sequences never count towards the width.
    def line(width, *parts)
      clipped = wrap(parts.map(&:first).join, width).first
      parts.map { |text, style| paint(clipped.slice!(0, text.length), style) }.join
    end

    def shortcuts(width, editing, empty, filtered)
      keys = if editing
        [['Enter', '絞り込み', :accept], ['Esc', '戻る', :cancel]]
      elsif empty
        [['r', '更新', :refresh], ['q', '終了', :quit], ['/', '検索', :search], ['Esc', '解除', :cancel]]
      else
        list = [['Enter', '親方へ', :accept], ['j/k', '移動', :move], ['/', '検索', :search],
                ['r', '更新', :refresh], ['q', '終了', :quit]]
        list << ['Esc', '解除', :cancel] if filtered
        list
      end
      line(width, *keys.flat_map { |key, label, style| [[" #{key} ", style], [" #{label}  "]] })
    end

    def draw(size, rows, total, index, query, editing, notice)
      height, columns = size
      width = [columns - 1, 1].max
      count = query.empty? ? "全 #{total} 件" : "#{rows.size} / #{total} 件"
      lines = [line(width, ['返事待ち', :heading], ['   '], [" #{count} ", :count])]
      lines << line(width, [notice, :command]) if notice
      if editing || !query.empty?
        lines << line(width, ['検索  ', :preview], [query], [editing ? '_' : '', :command])
      end
      roomy = height >= 13
      lines << '' if roomy
      if rows.empty?
        message = total.zero? ? '今は返事待ちの質問がありません。' : '一致する質問がありません。'
        lines << line(width, [message, total.zero? ? :empty : :warning])
      else
        space = height - lines.size - (roomy ? 4 : 1)
        preview = (space / 3).clamp(0, 3)
        capacity = [space - preview, 1].max
        start = (index - capacity / 2).clamp(0, [rows.size - capacity, 0].max)
        rows.slice(start, capacity).each_with_index do |row, offset|
          selected = start + offset == index
          number = "##{row.fetch('number')}"
          lines << if selected
            line(width, ["> #{number}  #{row['title']} ", :selection])
          else
            line(width, ["  #{number}", :number], ["  #{row['title']}"])
          end
        end
        if preview.positive?
          lines << '' if roomy
          question = clean(rows[index]['question']).strip
          unless question.empty?
            detail = wrap("質問  #{question}", width, preview)
            detail.first.sub!(/\A質問/) { |label| paint(label, :preview) }
            lines.concat(detail)
          end
        end
      end
      if roomy
        lines << ''
        lines << line(width, ['回答は親方の端末で。Enter では何も送信しません。', :help])
      end
      lines << shortcuts(width, editing, rows.empty?, !query.empty?)
      @output.write("\e[H", lines.take([height, 1].max).join("\e[K\r\n"), "\e[J")
      @output.flush
    end
  end
end
