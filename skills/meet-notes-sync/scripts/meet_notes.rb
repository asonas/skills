# frozen_string_literal: true

require 'json'
require 'date'
require 'yaml'

# Pure helpers for meet-notes-sync: naming, stream parsing, note building.
# Kept free of I/O on the Vault so tests can drive them with fixtures.
module MeetNotes
  # "<会議名> – 2026/12/02 12:58 JST – Notes by Gemini" or "<会議名> - 2026/12/01 09:07 JST - Gemini によるメモ"
  TITLE_RE = %r{\A(?<name>.+?)\s+[–-]\s+(?<y>\d{4})/(?<m>\d{2})/(?<d>\d{2})\s+(?<hh>\d{2}):(?<mm>\d{2})\s+\S+\s+[–-]\s+(?:Notes by Gemini|Gemini によるメモ)\z}
  DOC_ID_RE = %r{/document/d/([A-Za-z0-9_-]+)}
  SAVED_RE = /saved to (\S+?\.md)(?=\{|\s|\z)/

  Meeting = Struct.new(:name, :date, :time, keyword_init: true)

  module_function

  def parse_title(title)
    m = TITLE_RE.match(title.to_s.strip) or return nil
    Meeting.new(name: m[:name], date: "#{m[:y]}-#{m[:m]}-#{m[:d]}", time: "#{m[:hh]}#{m[:mm]}")
  end

  # Kikimimi uses YYYY-MM-DD_HHMM_<name>.md. The -gemini suffix keeps the
  # names unique in the Vault so bare wikilinks resolve to one file.
  def file_name(meeting)
    "#{meeting.date}_#{meeting.time}_#{sanitize(meeting.name)}-gemini.md"
  end

  def sanitize(name)
    name.gsub(%r{[/\\:*?"<>|#^\[\]]}, '-').gsub(/\s+/, ' ').strip
  end

  def doc_ids_in(text)
    text.to_s.scan(DOC_ID_RE).flatten.uniq
  end

  # Pairs each download_file_content call with its result in a
  # `claude -p --output-format stream-json` log. The result names the file
  # Claude Code saved the export to, so the bytes never pass through the model.
  def downloads(stream_lines)
    calls = {}
    found = []
    stream_lines.each do |line|
      event = JSON.parse(line) rescue next
      content = event.dig('message', 'content')
      next unless content.is_a?(Array)

      content.each do |part|
        if part['type'] == 'tool_use' && part['name'].to_s.end_with?('download_file_content')
          calls[part['id']] = part.dig('input', 'fileId')
        elsif part['type'] == 'tool_result' && calls.key?(part['tool_use_id'])
          text = result_text(part['content'])
          path = text[SAVED_RE, 1]
          meta = text[/\{.*\}\s*\z/m]
          title = (JSON.parse(meta)['title'] rescue nil) if meta
          found << { doc_id: calls[part['tool_use_id']], path: path, title: title } if path
        end
      end
    end
    found
  end

  def result_text(content)
    content.is_a?(Array) ? content.map { |c| c['text'].to_s }.join : content.to_s
  end

  # The final message of the fetch pass is a JSON array of
  # {doc_id, thread_id, subject}. Missing or malformed output only loses
  # the Gmail link, not the note.
  def threads(stream_lines)
    result = stream_lines.reverse_each.lazy.map { |l| JSON.parse(l) rescue nil }
                         .find { |e| e && e['type'] == 'result' }
    text = result && result['result'].to_s
    json = text && text[/\[.*\]/m]
    return {} unless json

    JSON.parse(json).each_with_object({}) { |t, h| h[t['doc_id']] = t if t.is_a?(Hash) && t['doc_id'] }
  rescue JSON::ParserError
    {}
  end

  # The mail threads the fetch pass saw, read from the tool results rather
  # than from the model's final summary: search_threads tells whether a
  # thread is in the inbox, and get_thread gives the document links in its
  # body. Threads search_threads did not list are left out, because their
  # inbox state is unknown.
  def mail_threads(stream_lines)
    calls = {}
    inbox = {}
    docs = Hash.new { |h, k| h[k] = [] }
    each_part(stream_lines) do |part|
      if part['type'] == 'tool_use'
        name = part['name'].to_s
        calls[part['id']] = [:search] if name.end_with?('Gmail__search_threads')
        calls[part['id']] = [:thread, part.dig('input', 'threadId')] if name.end_with?('Gmail__get_thread')
      elsif part['type'] == 'tool_result' && (call = calls[part['tool_use_id']])
        text = result_text(part['content'])
        if call[0] == :search
          searched_inbox(text).each { |id, in_inbox| inbox[id] = in_inbox }
        elsif call[1]
          docs[call[1]] |= doc_ids_in(text)
        end
      end
    end
    inbox.to_h { |id, in_inbox| [id, { inbox: in_inbox, doc_ids: docs[id] }] }
  end

  def searched_inbox(text)
    threads = JSON.parse(text)['threads'] || []
    threads.filter_map do |t|
      messages = t['messages'] or next
      [t['id'], messages.any? { |m| Array(m['labelIds']).include?('INBOX') }]
    end
  rescue JSON::ParserError
    []
  end

  # A thread is archived only when it is still in the inbox and every
  # document it links to is saved in the Vault. A mail whose document could
  # not be read stays in the inbox, so it is not lost from sight.
  def archivable(mail_threads, saved_doc_ids)
    saved = saved_doc_ids.to_a
    mail_threads.select { |_, t| t[:inbox] && t[:doc_ids].any? && (t[:doc_ids] - saved).empty? }.keys.sort
  end

  # Thread IDs whose unlabel_thread call returned without an error.
  def unlabeled(stream_lines)
    calls = {}
    done = []
    each_part(stream_lines) do |part|
      if part['type'] == 'tool_use' && part['name'].to_s.end_with?('Gmail__unlabel_thread')
        calls[part['id']] = part.dig('input', 'threadId')
      elsif part['type'] == 'tool_result' && calls.key?(part['tool_use_id']) && !part['is_error']
        done << calls[part['tool_use_id']]
      end
    end
    done.compact.uniq
  end

  # Yields the IDs not done yet until all are done or the attempts run out,
  # pausing between attempts. The block returns the IDs it finished.
  def retry_remaining(ids, attempts:, pause:)
    done = []
    attempts.times do |i|
      pause.call if i.positive?
      done |= yield(ids - done)
      break if (ids - done).empty?
    end
    done
  end

  def each_part(stream_lines, &block)
    stream_lines.each do |line|
      event = JSON.parse(line) rescue next
      content = event.dig('message', 'content')
      content.each(&block) if content.is_a?(Array)
    end
  end

  # Kikimimi recordings of the same meeting: same date and name, any start
  # time, with or without a -N suffix for split recordings.
  def kikimimi_matches(meeting, kikimimi_files)
    base = sanitize(meeting.name).unicode_normalize(:nfc)
    kikimimi_files.map { |f| File.basename(f, '.md').unicode_normalize(:nfc) }.select do |n|
      m = /\A(\d{4}-\d{2}-\d{2})_\d{4}_(.+?)(?:-\d+)?\z/.match(n)
      m && m[1] == meeting.date && m[2] == base
    end.sort
  end

  def known_doc_ids(note_texts)
    note_texts.filter_map { |t| front_matter(t)['gdoc_id'] }
  end

  def front_matter(text)
    m = /\A---\n(.*?)\n---\n/m.match(text.to_s) or return {}
    YAML.safe_load(m[1], permitted_classes: [Date, Time]) || {}
  rescue Psych::Exception
    {}
  end

  def build_note(meeting:, doc_id:, title:, body:, thread: nil, kikimimi: [], fetched:, reviewed: false)
    fm = {
      'type' => 'meet-notes',
      'source' => 'Google Meet (Notes by Gemini)',
      'title' => title,
      'meeting' => meeting.name,
      'date' => meeting.date,
      'start' => "#{meeting.time[0, 2]}:#{meeting.time[2, 2]}",
      'gdoc_id' => doc_id,
      'gdoc_url' => "https://docs.google.com/document/d/#{doc_id}/edit",
      'gmail_thread' => thread && thread['thread_id'],
      'kikimimi' => kikimimi.map { |n| "[[#{n}]]" },
      'fetched' => fetched,
      'yarukoto_reviewed' => reviewed
    }.compact
    "#{fm.to_yaml}---\n\n#{body}"
  end

  def mark_reviewed(text)
    text.sub(/^yarukoto_reviewed: false$/, 'yarukoto_reviewed: true')
  end
end
