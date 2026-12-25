# frozen_string_literal: true

require 'minitest/autorun'
require 'json'
require_relative '../skills/meet-notes-sync/scripts/meet_notes'

class MeetNotesSyncTest < Minitest::Test
  TITLE = 'おいでませ山田さん – 2026/12/02 12:58 JST – Notes by Gemini'

  def test_title_gives_kikimimi_style_name_with_gemini_suffix
    m = MeetNotes.parse_title(TITLE)
    assert_equal '2026-12-02_1258_おいでませ山田さん-gemini.md', MeetNotes.file_name(m)
  end

  def test_japanese_title_variant_is_parsed
    m = MeetNotes.parse_title('入社オリエンテーションDay1 - 2026/12/01 09:07 JST - Gemini によるメモ')
    assert_equal '2026-12-01_0907_入社オリエンテーションDay1-gemini.md', MeetNotes.file_name(m)
  end

  def test_unrelated_title_is_rejected
    assert_nil MeetNotes.parse_title('週次定例の議事録')
  end

  def test_slash_in_meeting_name_cannot_escape_the_folder
    m = MeetNotes.parse_title('A/B 定例 – 2026/12/03 10:00 JST – Notes by Gemini')
    refute_includes MeetNotes.file_name(m), '/'
  end

  def test_doc_id_comes_from_html_link
    html = '<a href="https://docs.google.com/document/d/1abc_DEF-9/edit?usp=meet_tnfm_email&amp;tab=t.0">会議メモを開く</a>'
    assert_equal ['1abc_DEF-9'], MeetNotes.doc_ids_in(html)
  end

  def test_download_is_paired_with_its_saved_file
    lines = [
      { type: 'assistant', message: { content: [
        { type: 'tool_use', id: 'tu1', name: 'mcp__claude_ai_Google_Drive__download_file_content', input: { fileId: 'DOC1' } },
        { type: 'tool_use', id: 'tu2', name: 'mcp__claude_ai_Gmail__get_thread', input: {} }
      ] } },
      { type: 'user', message: { content: [
        { type: 'tool_result', tool_use_id: 'tu2', content: 'saved to /tmp/not-a-download.md' },
        { type: 'tool_result', tool_use_id: 'tu1', content: [{ type: 'text', text:
          "[Resource] Binary content (text/markdown, 91.9KB) saved to /tmp/x/blob-1.md{\"id\":\"DOC1\",\"title\":\"#{TITLE}\",\"content\":\"(file sent separately)\"}" }] }
      ] } }
    ].map(&:to_json)
    assert_equal [{ doc_id: 'DOC1', path: '/tmp/x/blob-1.md', title: TITLE }], MeetNotes.downloads(lines)
  end

  def test_thread_map_from_final_result
    lines = [{ type: 'result', result: "結果です\n[{\"doc_id\":\"DOC1\",\"thread_id\":\"T1\",\"subject\":\"s\"}]" }.to_json]
    assert_equal 'T1', MeetNotes.threads(lines)['DOC1']['thread_id']
    assert_equal({}, MeetNotes.threads([{ type: 'result', result: 'なし' }.to_json]))
  end

  def test_kikimimi_match_ignores_start_time_and_split_suffix
    m = MeetNotes.parse_title('入社オリエンテーションDay1 – 2026/12/01 12:58 JST – Notes by Gemini')
    files = %w[2026-12-01_0945_入社オリエンテーションDay1-1.md 2026-12-01_1256_入社オリエンテーションDay1.md
               2026-12-02_0903_入社オリエンテーションDay1.md 2026-12-01_1300_別の会議.md]
    assert_equal %w[2026-12-01_0945_入社オリエンテーションDay1-1 2026-12-01_1256_入社オリエンテーションDay1],
                 MeetNotes.kikimimi_matches(m, files)
  end

  # macOS returns file names in NFD, where で is て plus a combining mark.
  def test_kikimimi_match_survives_nfd_file_names
    m = MeetNotes.parse_title(TITLE)
    files = ['2026-12-02_1300_おいでませ山田さん.md'.unicode_normalize(:nfd)]
    assert_equal ['2026-12-02_1300_おいでませ山田さん'], MeetNotes.kikimimi_matches(m, files)
  end

  def test_note_keeps_body_verbatim_and_dedups_by_doc_id
    body = "## **おいでませ**\n\n本文 *そのまま*\n"
    note = MeetNotes.build_note(meeting: MeetNotes.parse_title(TITLE), doc_id: 'DOC1', title: TITLE, body: body,
                                thread: { 'thread_id' => 'T1' }, kikimimi: ['2026-12-02_1300_おいでませ山田さん'],
                                fetched: '2026-12-02T15:07:00+09:00')
    assert note.end_with?("---\n\n#{body}")
    fm = MeetNotes.front_matter(note)
    assert_equal ['[[2026-12-02_1300_おいでませ山田さん]]'], fm['kikimimi']
    assert_equal false, fm['yarukoto_reviewed']
    assert_equal ['DOC1'], MeetNotes.known_doc_ids([note, 'no front matter'])
    assert_equal true, MeetNotes.front_matter(MeetNotes.mark_reviewed(note))['yarukoto_reviewed']
  end

  def tool_use(id, name, input = {})
    { type: 'assistant', message: { content: [{ type: 'tool_use', id: id, name: "mcp__claude_ai_Gmail__#{name}", input: input }] } }.to_json
  end

  def tool_result(id, text, error: false)
    { type: 'user', message: { content: [{ type: 'tool_result', tool_use_id: id, is_error: error, content: [{ type: 'text', text: text }] }] } }.to_json
  end

  def mail(id, labels)
    { id: id, messages: [{ id: id, labelIds: labels }] }
  end

  def fetch_stream
    search = { threads: [mail('T1', %w[UNREAD INBOX]), mail('T2', %w[INBOX]), mail('T3', %w[CATEGORY_UPDATES]),
                         mail('T4', %w[INBOX]), { id: 'T5' }] }
    [
      tool_use('s', 'search_threads', query: 'from:gemini-notes@google.com newer_than:4d'),
      tool_result('s', search.to_json),
      tool_use('g1', 'get_thread', threadId: 'T1'),
      tool_result('g1', '{"htmlBody":"<a href=\"https://docs.google.com/document/d/DOC1/edit\">会議メモを開く</a>"}'),
      tool_use('g2', 'get_thread', threadId: 'T2'),
      tool_result('g2', '<a href="https://docs.google.com/document/d/DOC2/edit">'),
      tool_use('g3', 'get_thread', threadId: 'T3'),
      tool_result('g3', '<a href="https://docs.google.com/document/d/DOC3/edit">'),
      tool_use('g4', 'get_thread', threadId: 'T4'),
      tool_result('g4', '本文にリンクが無い')
    ]
  end

  def test_mail_threads_pairs_inbox_state_with_document_links
    threads = MeetNotes.mail_threads(fetch_stream)
    assert_equal({ inbox: true, doc_ids: ['DOC1'] }, threads['T1'])
    assert_equal({ inbox: false, doc_ids: ['DOC3'] }, threads['T3'])
    refute threads.key?('T5'), 'a thread without messages has an unknown inbox state'
  end

  # T2 の文書は保存できていない、T3 は受信トレイに無い、T4 はリンクが無い。どれもアーカイブしない。
  def test_only_inbox_threads_with_every_document_saved_are_archivable
    threads = MeetNotes.mail_threads(fetch_stream)
    assert_equal ['T1'], MeetNotes.archivable(threads, %w[DOC1 DOC3])
    assert_equal [], MeetNotes.archivable(threads, [])
  end

  def test_unlabeled_counts_only_calls_that_succeeded
    lines = [
      tool_use('u1', 'unlabel_thread', threadId: 'T1', labelIds: ['INBOX']), tool_result('u1', '{}'),
      tool_use('u2', 'unlabel_thread', threadId: 'T2', labelIds: ['INBOX']), tool_result('u2', 'not found', error: true)
    ]
    assert_equal ['T1'], MeetNotes.unlabeled(lines)
  end

  def test_retry_passes_only_remaining_ids_and_stops_when_all_are_done
    results = [[], ['T1'], ['T2']]
    asked = []
    pauses = 0
    done = MeetNotes.retry_remaining(%w[T1 T2], attempts: 5, pause: -> { pauses += 1 }) do |rest|
      asked << rest
      results.shift
    end
    assert_equal %w[T1 T2], done
    assert_equal [%w[T1 T2], %w[T1 T2], %w[T2]], asked
    assert_equal 2, pauses
  end

  def test_retry_gives_up_after_the_last_attempt
    count = 0
    done = MeetNotes.retry_remaining(%w[T1], attempts: 3, pause: -> {}) { count += 1; [] }
    assert_equal [], done
    assert_equal 3, count
  end
end
