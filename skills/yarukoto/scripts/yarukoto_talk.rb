# frozen_string_literal: true

module Yarukoto
  # Consultations from earlier versions remain readable. Only the parent
  # acknowledges receipt. A historical reply never authorizes an operation.
  module Talk
    module_function

    def confirmed?(id, first_line)
      c = overview.dig(id, :conclusion)
      return false unless c && !c['withdrawn_at']

      expected = note_text(c['text']).lines.first.to_s.chomp
      expected += " ^#{c['id']}" if c['id']
      first_line == expected
    end

    def note_text(text)
      text.to_s.strip.gsub("\t", ' ')
    end

    def overview
      records.flat_map { |t| Array(t['conclusions']).map { |c| [c['item'] || t['item'], c] } }.group_by(&:first).transform_values do |entries|
        { conclusion: entries.map(&:last).max_by { |c| timestamp(c['confirmed_at']) } }
      end
    end

    def timestamp(value)
      Time.parse(value.to_s)
    rescue ArgumentError
      Time.at(0)
    end

    def records
      Dir.glob(File.join(Yarukoto.state_dir, 'talks', '*.json')).filter_map do |path|
        JSON.parse(File.read(path))
      rescue JSON::ParserError, SystemCallError => e
        warn "yarukoto: #{path}: #{e.message}"
        nil
      end
    end

    def locked
      dir = File.join(Yarukoto.state_dir, 'talks')
      FileUtils.mkdir_p(dir, mode: 0o700)
      File.chmod(0o700, dir)
      File.open(File.join(dir, 'lock'), File::RDWR | File::CREAT, 0o600) do |file|
        file.flock(File::LOCK_EX)
        yield
      end
    end

    def save(talk)
      raise Error, 'invalid historical record' unless talk['id'].to_s.match?(/\A[\w-]+\z/)

      path = File.join(Yarukoto.state_dir, 'talks', "#{talk.fetch('id')}.json")
      tmp = "#{path}.#{Process.pid}.tmp"
      File.open(tmp, 'w', 0o600) { |f| f.write(JSON.generate(talk)) }
      File.rename(tmp, path)
    end

    def result(id)
      locked do
        entries = records.flat_map { |t| Array(t['conclusions']).map { |c| [t, c] } }
        talk, c = entries.select { |t, entry| (entry['item'] || t['item']) == id }
          .max_by { |_, entry| timestamp(entry['confirmed_at']) }
        raise Error, "no conclusion confirmed on this machine for #{id}" unless c

        puts '過去の相談記録です。実行の承認には使えません。'
        puts '訂正' if c['replaces']
        previous = c
        visited = []
        while previous['replaces'] && !visited.include?(previous['replaces'])
          visited << previous['replaces']
          _, previous = entries.find { |_, entry| entry['id'] == previous['replaces'] }
          break unless previous

          puts '前の答え:', previous['text']
        end
        puts '取り消し' if c['withdrawn_at']
        puts c['confirmed_at']
        puts c['title'] unless c['title'].to_s.empty?
        puts "質問: #{c['question']}" unless c['question'].to_s.empty?
        puts 'asonas の原文:', c['text']
        Array(c['utterances']).each do |u|
          next if u['seen'].to_s.empty?
          puts '直前に見えていた文（AI が書いた物。答えではない）:', u['seen']
        end
        if !c['received_at'] && Yarukoto.in_parent_terminal?
          c['received_at'] = Time.now.utc.iso8601(6)
          save(talk)
        end
      end
    end

    def run(argv)
      command, *rest = argv
      case command
      when 'result'
        raise Error, 'expected exactly one item id' unless rest.size == 1
        result(rest.first)
      when 'quick'
        require_relative 'yarukoto_quick'
        Quick.run(rest)
      when nil, /\A#?\d+\z/, ID_PATTERN
        raise Error, 'unexpected arguments' unless rest.empty?
        rows = Yarukoto.pending_asks
        if command
          rows.select! { |row| row['id'] == command || row['number'].to_s == command.delete_prefix('#') }
          raise Error, 'この質問は返事待ちの一覧にありません。' if rows.empty?
        end
        rows.each { |row| puts Yarukoto.tsv(row.values_at('number', 'title', 'question')) }
        puts rows.empty? ? '返事待ち 0 件' : '返事は親方の端末に直接書いてください。'
      else
        raise Error, '相談と承認は親方の端末で直接行ってください。返事待ちは yarukoto asks で確認できます。'
      end
    end
  end
end
