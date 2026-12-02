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
end
