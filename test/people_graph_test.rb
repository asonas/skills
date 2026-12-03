# frozen_string_literal: true

require 'minitest/autorun'
require 'json'
require 'tmpdir'
require 'fileutils'
require 'open3'
require_relative '../skills/people-graph/scripts/people_graph'

# All people here are invented. Streams copy the shapes the connectors
# return to `claude -p --output-format stream-json`.
module PGFixtures
  D = 'example.co.jp'
  ME = "hanako-sato@#{D}"
  TARO = "taro-yamada@#{D}"
  JIRO = "jiro-yamada@#{D}"
  KEN = "ken-suzuki@#{D}"
  CONFIG = { 'domain' => D, 'subdir' => 'companies/example', 'hub' => '架空株式会社', 'esa_team' => 'example-team',
             'slack_channel_prefixes' => ['example-'], 'meet_notes_dir' => 'companies/example/meet-notes',
             'kikimimi_dir' => 'Kikimimi',
             'teams' => { '開発部' => { 'parent' => nil, 'members' => [ME] },
                          '第一グループ' => { 'parent' => '開発部', 'members' => [TARO] } } }.freeze

  module_function

  def stream(*pairs)
    pairs.each_with_index.flat_map do |(name, input, content), i|
      [{ type: 'assistant', message: { content: [{ type: 'tool_use', id: "tu#{i}", name: name, input: input }] } },
       { type: 'user', message: { content: [{ type: 'tool_result', tool_use_id: "tu#{i}", content: content }] } }]
    end.map(&:to_json) + [{ type: 'result', result: 'done', total_cost_usd: 0.01, duration_ms: 1200, is_error: false }.to_json]
  end

  def blocks(text)
    [{ type: 'text', text: text }]
  end

  def att(email, status = 'accepted', **extra)
    { 'email' => email, 'responseStatus' => status }.merge(extra.transform_keys(&:to_s))
  end

  def event(id, date, attendees, summary: '打ち合わせ', recurring: nil, status: 'confirmed')
    { 'id' => id, 'recurringEventId' => recurring, 'summary' => summary, 'status' => status, 'eventType' => 'default',
      'start' => "#{date}T10:00:00+09:00", 'organizer' => attendees.first['email'],
      'attendees' => attendees.map { |a| { 'self' => a['email'] == ME }.merge(a) } }
  end

  def member(id, email, real, display: '', title: '')
    "User ID: #{id}\nUsername: @#{email.split('@').first}\nDisplay Name: #{display}\nReal Name: #{real}\nEmail: #{email}\nBot: No\nTitle: #{title}\n"
  end

  def members_text(list, more: nil)
    body = list.each_with_index.map { |m, i| "## Member #{i + 1}\n#{m}" }.join("\n")
    info = more ? "There are more members available. To view the next page, use cursor: `#{more}`\n" : "No more members available.\n"
    JSON.generate(members: "# Channel Members (#{list.size})\n\n#{body}", pagination_info: info)
  end

  def base_snap(events)
    {
      events: events,
      profiles: {
        'U1' => { 'user_id' => 'U1', 'email' => ME, 'real_name' => 'Hanako Sato / 佐藤 花子', 'display_name' => 'hanako',
                  'username' => 'hanako-sato', 'title' => '開発本部 / 開発部 / 第一グループ / 100200', 'icon' => 'https://img.example/me.png' },
        'U2' => { 'user_id' => 'U2', 'email' => TARO, 'real_name' => 'Taro Yamada / 山田 太郎', 'display_name' => 'taro',
                  'username' => 'taro-yamada', 'title' => '開発本部 / 開発部 / 第一グループ / 100200', 'icon' => 'https://img.example/t.png' }
      },
      attempted_emails: [ME, TARO]
    }
  end
end

class PeopleGraphParseTest < Minitest::Test
  include PGFixtures

  def test_tool_results_pair_uses_and_accept_string_array_and_saved_file
    Dir.mktmpdir do |dir|
      saved = File.join(dir, 'out.txt')
      File.write(saved, JSON.generate([{ type: 'text', text: '{"events":[]}' }]))
      lines = stream(['mcp__x__list_events', { 'a' => 1 }, '{"events":[]}'],
                     ['mcp__x__other', {}, blocks('{"ok":true}')],
                     ['mcp__x__big', {}, "Error: result exceeds maximum allowed tokens. Output has been saved to #{saved}.\nFormat: JSON"])
      results = PeopleGraph.tool_results(lines)
      assert_equal ['{"events":[]}', '{"ok":true}', '{"events":[]}'], results.map { |r| r[:text] }
      assert_equal({ 'a' => 1 }, results.first[:input])
      assert_equal 0.01, PeopleGraph.run_summary(lines)[:cost_usd]
    end
  end

  def test_calendar_is_incomplete_when_a_page_token_was_not_followed
    page1 = JSON.generate(events: [event('e1', '2026-12-01', [att(ME), att(TARO)])], nextPageToken: 'P2')
    page2 = JSON.generate(events: [event('e2', '2026-12-02', [att(ME), att(TARO)])])
    full = PeopleGraph.calendar(PeopleGraph.tool_results(stream(['c__list_events', {}, page1], ['c__list_events', { 'pageToken' => 'P2' }, page2])))
    assert full[:complete]
    assert_equal %w[e1 e2], full[:events].map { |e| e['id'] }
    cut = PeopleGraph.calendar(PeopleGraph.tool_results(stream(['c__list_events', {}, page1])))
    refute cut[:complete]
  end

  def test_members_are_complete_only_after_the_last_page
    first = members_text([member('U2', TARO, 'Taro Yamada / 山田 太郎')], more: 'CUR')
    last = members_text([member('U3', KEN, 'Ken Suzuki / 鈴木健')])
    both = PeopleGraph.slack_members(PeopleGraph.tool_results(stream(
      ['s__slack_list_channel_members', { 'channel_id' => 'C1' }, blocks(first)],
      ['s__slack_list_channel_members', { 'channel_id' => 'C1', 'cursor' => 'CUR' }, blocks(last)]
    )))
    assert both['C1']['complete']
    assert_equal [TARO, KEN], both['C1']['members'].map { |m| m['email'] }
    assert_equal 'Taro Yamada / 山田 太郎', both['C1']['members'].first['real_name']
    partial = PeopleGraph.slack_members(PeopleGraph.tool_results(stream(['s__slack_list_channel_members', { 'channel_id' => 'C1' }, blocks(first)])))
    refute partial['C1']['complete']
  end

  def test_channel_list_types_and_completeness
    text = JSON.generate(result: "## My Channels (showing 2 of 2 total)\n\n### #team-dev\n- **ID:** C1\n- **Type:** Public Channel\n\n" \
                                 "### DM with taro\n- **ID:** D1\n- **Type:** Direct Message\n- **User ID:** U2\n")
    data = PeopleGraph.slack_channels(PeopleGraph.tool_results(stream(['s__slack_list_user_channels', {}, blocks(text)])))
    assert data[:complete]
    assert_equal [%w[C1 team-dev public], %w[D1 DM\ with\ taro im]], data[:channels].map { |c| [c['id'], c['name'], c['type']] }
    assert_equal 'U2', data[:channels].last['user_id']
  end

  def test_profile_search_accepts_only_the_exact_email
    near = JSON.generate(results: "## Users (1 results)\n### Result 1 of 1\nName: taro2\nUser ID: U9\nEmail: taro-yamada2@#{D}\n" \
                                  "Profile Pic: [Photo](https://img.example/9.png)\n")
    exact = JSON.generate(results: "## Users (1 results)\n### Result 1 of 1\nName: taro\nUser ID: U2\nEmail: #{TARO}\n" \
                                   "Profile Pic: [Photo](https://img.example/2.png)\n")
    data = PeopleGraph.slack_profiles(PeopleGraph.tool_results(stream(
      ['s__slack_search_users', { 'keywords' => ['taro-yamada'] }, blocks(near)],
      ['s__slack_search_users', { 'keywords' => ['taro-yamada'] }, blocks(exact)]
    )))
    assert_equal ['U2'], data[:profiles].keys
    assert_equal 'https://img.example/2.png', data[:profiles]['U2']['icon']
    assert_equal ['taro-yamada'], data[:searched]
  end
end

class PeopleGraphBuildTest < Minitest::Test
  include PGFixtures

  def build(events, **extra)
    PeopleGraph.build(base_snap(events).merge(extra), CONFIG, today: '2026-12-03')
  end

  def test_non_people_declined_and_oversized_events_are_ignored
    big = (1..5).map { |i| att("p#{i}@#{D}") }
    graph = PeopleGraph.build(base_snap([
      event('a', '2026-12-01', [att(ME), att("room@resource.calendar.google.com", resource: true), att("c_hr@#{D}"), att('x@other.example')]),
      event('b', '2026-12-01', [att(ME, 'declined'), att(TARO)]),
      event('c', '2026-12-01', [att(ME)] + big)
    ]), CONFIG.merge('max_attendees' => 4), today: '2026-12-03')
    assert_equal [ME], graph[:persons].keys
  end

  def test_counts_split_past_and_upcoming_and_detect_one_on_one
    graph = build([event('a', '2026-12-01', [att(ME), att(TARO)]),
                   event('b', '2026-12-05', [att(ME, 'needsAction'), att(TARO), att(KEN)])])
    taro = graph[:persons][TARO]
    assert_equal [1, 1, true], [taro['past'], taro['upcoming'], taro['one_on_one']]
    refute graph[:persons][KEN]['one_on_one'] if graph[:persons][KEN]
  end

  def test_surname_alias_needs_a_space_and_a_unique_surname
    snap = base_snap([event('a', '2026-12-01', [att(ME), att(TARO), att(JIRO), att(KEN)])])
    snap[:profiles]['U3'] = { 'user_id' => 'U3', 'email' => JIRO, 'real_name' => '山田 次郎' }
    snap[:profiles]['U4'] = { 'user_id' => 'U4', 'email' => KEN, 'real_name' => '鈴木健' }
    snap[:attempted_emails] += [JIRO, KEN]
    graph = PeopleGraph.build(snap, CONFIG, today: '2026-12-03')
    refute_includes graph[:persons][TARO]['aliases'], '山田さん'
    assert_includes graph[:persons][TARO]['aliases'], '山田 太郎'
    assert_equal '山田太郎', graph[:persons][TARO]['title']
    assert_equal ['ken-suzuki'], graph[:persons][KEN]['aliases']
    assert_includes graph[:persons][ME]['aliases'], '佐藤さん'
  end

  def test_japanese_name_drops_romaji_mixed_into_the_same_field
    assert_equal '山田 太郎', PeopleGraph.japanese_name("taro-yamada　山田　太郎")
    assert_equal '山田 太郎', PeopleGraph.japanese_name('Taro Yamada / 山田 太郎')
    assert_nil PeopleGraph.japanese_name('Taro Yamada')
  end

  def test_japanese_name_ignores_asides_and_fragments_that_are_not_names
    assert_nil PeopleGraph.japanese_name('taro-yamada（12/10,11は不在）')
    assert_nil PeopleGraph.japanese_name('yamadataro_12/3午前休')
    assert_nil PeopleGraph.japanese_name('t-yamada(在宅の日)')
    assert_nil PeopleGraph.japanese_name('休職者_山田太郎')
    assert_equal '山田 太郎', PeopleGraph.japanese_name('山田 太郎（12/10不在）')
    assert_equal '山田太郎', PeopleGraph.japanese_name('山田太郎(12/3不在　17時まで)')
    assert_equal '山田太郎', PeopleGraph.japanese_name('山田太郎（12/10')
    assert_equal '山田太郎', PeopleGraph.japanese_name('山田太郎-taro-yamada(17時まで)')
    assert_equal '山田 太郎', PeopleGraph.japanese_name('山田　太郎taro-yamada')
    assert_equal '山田太郎', PeopleGraph.japanese_name('taro-yamada（12/10,11は不在）', '山田太郎')
  end

  def test_unusable_slack_names_fall_back_to_esa_then_romaji_then_the_mail_name
    profiles = {
      'U2' => { 'user_id' => 'U2', 'email' => TARO, 'real_name' => 'taro-yamada', 'display_name' => 'taro-yamada（12/10,11は不在）' },
      'U3' => { 'user_id' => 'U3', 'email' => KEN, 'search_name' => 'k-suzuki(在宅の日)' },
      'U4' => { 'user_id' => 'U4', 'email' => JIRO, 'real_name' => '休職者_山田次郎 （8/1から休み）' }
    }
    events = [event('a', '2026-12-01', [att(ME), att(TARO), att(KEN), att(JIRO)])]
    snap = base_snap(events)
    snap[:profiles] = snap[:profiles].slice('U1').merge(profiles)
    snap[:esa] = { 'taro' => { 'name' => '山田太郎', 'email' => TARO } }
    snap[:attempted_emails] = [ME, TARO, KEN, JIRO]
    persons = PeopleGraph.build(snap, CONFIG, today: '2026-12-03')[:persons]
    assert_equal '山田太郎', persons[TARO]['title']
    assert_equal 'ken-suzuki', persons[KEN]['title']
    assert_equal 'jiro-yamada', persons[JIRO]['title']
  end

  def test_unknown_name_is_deferred_until_a_lookup_was_tried
    events = [event('a', '2026-12-01', [att(ME), att(KEN)])]
    assert_equal [KEN], build(events)[:deferred]
    graph = build(events, attempted_emails: [ME, TARO, KEN])
    assert_equal 'ken-suzuki', graph[:persons][KEN]['title']
  end

  def test_teams_come_from_the_config_not_from_the_free_text_slack_title
    graph = build([event('a', '2026-12-01', [att(ME), att(TARO)])])
    assert_equal ['開発部', '開発部/第一グループ'], graph[:teams].keys.sort
    assert_equal '開発部', graph[:teams]['開発部/第一グループ']['parent']
    assert_equal [TARO], graph[:teams]['開発部/第一グループ']['members']
    assert_equal ['開発部/第一グループ'], graph[:persons][TARO]['teams']
    assert_equal '開発本部 開発部 第一グループ', graph[:persons][TARO]['department']
  end

  def test_department_keeps_only_leading_organization_pieces
    examples = {
      '架空推進本部サンプル開発部テストグループ経営支援/ #times-taro-test/社員番号0000001' => '架空推進本部 サンプル開発部 テストグループ',
      '架空推進本部 / サンプル開発部 / 技術Gr.' => '架空推進本部 サンプル開発部 技術Gr.',
      '架空推進本部/サンプル開発部/基盤グループ/推進チームEM-社員番号:0000002' => '架空推進本部 サンプル開発部 基盤グループ 推進チーム',
      '架空推進本部 サンプル開発部 品質グループ 品質管理 QA（ERP 架空チーム）' => '架空推進本部 サンプル開発部 品質グループ',
      '人事ソリューション部 営業推進G' => '人事ソリューション部 営業推進G',
      '架空福祉事業本部　架空第7グループ' => '架空福祉事業本部 架空第7グループ',
      'スクラムマスター（本業：焙煎士）' => '',
      '架空推進本部人事/#times_test 3階にいます' => '架空推進本部',
      '架空開発部 0000003' => '架空開発部',
      '機能長@架空-領域' => '',
      '架空推進本部長' => '架空推進本部',
      '架空開発本部 架空マーケティングGr. グループ長' => '架空開発本部 架空マーケティングGr.',
      '架空事業部本部架空推進部' => '架空事業部',
      '架空統括部／架空事業部|架空課｜架空室_技術Gr 架空・品質センター' => '架空統括部 架空事業部 架空課 架空室 技術Gr 架空・品質センター',
      '架空ＡＢＣ部(補足)架空チーム' => '',
      '架空ｶﾅ部(補足)架空チーム' => '架空ｶﾅ部',
      '架空第７グループ（補足）架空チーム' => '架空第７グループ',
      '自由記述 架空部' => '',
      '架空部 自由記述 架空課' => '架空部',
      'ENG 架空部' => '',
      '架空部①架空課' => '架空部',
      '架空部#架空課' => '架空部',
      '架空部@架空課' => '架空部',
      '架空部:架空課' => '架空部',
      '架空部：架空課' => '架空部',
      '架空部-架空課' => '架空部',
      '架空社員番号部' => '',
      '架空http部' => '',
      '架空1234部' => '',
      '架空１２３４部' => '',
      '架空部 架空１２３４課' => '',
      '' => '',
      nil => ''
    }
    examples.each do |input, expected|
      assert_equal expected, PeopleGraph.department(input), input.inspect
    end
  end

  def test_recurring_series_with_two_events_becomes_a_meeting
    graph = build([event('s_20261201', '2026-12-01', [att(ME), att(TARO)], summary: '定例', recurring: 's_R20261101T010000'),
                   event('s_20261208', '2026-12-08', [att(ME), att(TARO), att(KEN)], summary: '定例', recurring: 's'),
                   event('once', '2026-12-02', [att(ME), att(TARO)], recurring: 'other')])
    assert_equal ['s'], graph[:meetings].keys
    m = graph[:meetings]['s']
    assert_equal [KEN, ME, TARO].sort, m['attendees']
    assert_equal [1, 1, 'accepted'], [m['past_count'], m['upcoming_count'], m['my_status']]
    assert_equal({ 's' => 2, 'other' => 1 }, graph[:persons][TARO]['series'])
  end

  def test_dm_partner_becomes_a_person_but_channel_member_alone_does_not
    members = { 'C1' => { 'complete' => true, 'members' => [{ 'email' => ME, 'user_id' => 'U1' }, { 'email' => KEN, 'user_id' => 'U4' }] } }
    channels = [{ 'id' => 'C1', 'name' => 'team-dev', 'type' => 'public' }, { 'id' => 'D1', 'type' => 'im', 'user_id' => 'U2' }]
    graph = build([], members: members, channels: channels, self_email: ME)
    assert graph[:persons][TARO]['slack_dm']
    refute graph[:persons].key?(KEN)
  end
end

class PeopleGraphSyncTest < Minitest::Test
  include PGFixtures

  def setup
    @root = Dir.mktmpdir('people-graph-')
    @events = [event('s1', '2026-12-01', [att(ME), att(TARO)], summary: '定例', recurring: 's'),
               event('s2', '2026-12-08', [att(ME), att(TARO)], summary: '定例', recurring: 's')]
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def sync(events = @events, today: '2026-12-03', basenames: [])
    graph = PeopleGraph.build(base_snap(events), CONFIG, today: today)
    PeopleGraph.sync(graph, root: @root, vault_basenames: basenames, today: today)
  end

  def path(kind, name)
    File.join(@root, 'companies/example', kind, "#{name}.md")
  end

  def test_notes_link_to_each_other_and_carry_emails
    sync
    taro = File.read(path('people', '山田太郎'))
    assert_includes taro, '[[佐藤花子]] と一緒の会議: 過去30日 1 回、今後30日 1 回'
    assert_includes taro, '[[定例]]（2 回）'
    assert_includes taro, '[[第一グループ]]'
    assert_includes taro, "email: \"#{TARO}\""
    assert_includes taro, 'slack_icon: "https://img.example/t.png"'
    assert_includes taro, 'image: "https://img.example/t.png"'
    meeting = File.read(path('meetings', '定例'))
    assert_includes meeting, "attendees: [\"#{ME}\", \"#{TARO}\"]"
    assert_includes meeting, '- [[山田太郎]]'
    assert_includes File.read(path('teams', '開発部')), '- 会社: [[架空株式会社]]'
    assert_includes File.read(path('people', '佐藤花子')), '- 会社: [[架空株式会社]]'
    assert_includes File.read(path('teams', '第一グループ')), '- 上位: [[開発部]]'
    assert_includes File.read(path('people', '佐藤花子')), 'self: true'
  end

  def test_second_run_with_same_input_writes_nothing
    sync
    before = Dir.glob("#{@root}/**/*.md").to_h { |p| [p, File.read(p)] }
    stats = sync(today: '2026-12-03')
    assert_equal 0, stats.values.sum { |s| s[:created] + s[:updated] }
    assert_equal before, Dir.glob("#{@root}/**/*.md").to_h { |p| [p, File.read(p)] }
  end

  def test_old_note_gets_clean_department_and_image_without_losing_handwritten_content
    file = path('people', '山田太郎')
    FileUtils.mkdir_p(File.dirname(file))
    File.write(file, <<~NOTE)
      ---
      email: "#{TARO}"
      source: people-graph
      department: "架空開発部 / 社員番号0000001"
      rating: 5
      ---
      #{PeopleGraph::START}
      以前の自動生成部分
      #{PeopleGraph::FINISH}

      ## メモ
      手で書いた。
    NOTE
    snap = base_snap(@events)
    snap[:profiles]['U2']['title'] = '架空開発部 / 社員番号0000001'
    graph = PeopleGraph.build(snap, CONFIG, today: '2026-12-03')
    PeopleGraph.sync(graph, root: @root, vault_basenames: [], today: '2026-12-03')
    after = File.read(file)
    fm = PeopleGraph.frontmatter_values(PeopleGraph.split_note(after).first)
    assert_equal '架空開発部', fm['department']
    assert_equal 'https://img.example/t.png', fm['image']
    assert_equal fm['slack_icon'], fm['image']
    assert_equal 5, fm['rating']
    assert_includes after, "## メモ\n手で書いた。\n"
    refute_includes after, '社員番号'
  end

  def test_empty_icon_omits_image_and_removes_an_old_image
    snap = base_snap(@events)
    snap[:profiles]['U2']['icon'] = ''
    graph = PeopleGraph.build(snap, CONFIG, today: '2026-12-03')
    2.times do |i|
      PeopleGraph.sync(graph, root: @root, vault_basenames: [], today: '2026-12-03')
      file = path('people', '山田太郎')
      text = File.read(file)
      fm = PeopleGraph.frontmatter_values(PeopleGraph.split_note(text).first)
      refute fm.key?('image')
      File.write(file, text.sub("---\n", "---\nimage: \"https://img.example/old.png\"\n")) if i.zero?
    end
  end

  def test_hand_written_parts_survive_and_updated_moves_only_on_change
    sync
    file = path('people', '山田太郎')
    # Obsidian's property editor appends new keys at the end of the frontmatter.
    text = File.read(file).sub(/^(updated: .*\n)/, "\\1rating: 5\n").sub("## メモ\n", "## メモ\n手で書いた。\n")
    File.write(file, text)
    sync(today: '2026-12-04')
    assert_includes File.read(file), 'updated: 2026-12-03'
    sync(@events + [event('x', '2026-12-10', [att(ME), att(TARO)])], today: '2026-12-05')
    after = File.read(file)
    assert_includes after, "## メモ\n手で書いた。\n"
    assert_includes after, 'rating: 5'
    assert_includes after, 'updated: 2026-12-05'
    assert_includes after, '今後30日 2 回'
  end

  def test_person_missing_from_the_graph_is_untouched
    sync
    file = path('people', '山田太郎')
    before = File.read(file)
    stats = sync([event('z', '2026-12-01', [att(ME), att(KEN)])].tap { |e| e }, today: '2026-12-04')
    assert_equal before, File.read(file)
    assert_equal 1, stats[:person][:untouched]
  end

  def run_with_title(title, fetched_at, departments, today: '2026-12-20')
    snap = base_snap(@events)
    snap[:profiles]['U2'].merge!('title' => title, 'fetched_at' => fetched_at)
    graph = PeopleGraph.build(snap, CONFIG, today: today)
    stats = PeopleGraph.sync(graph, root: @root, vault_basenames: [], today: today, departments: departments)
    [graph[:departments], stats]
  end

  def taro_note
    text = File.read(path('people', '山田太郎'))
    [PeopleGraph.frontmatter_values(PeopleGraph.split_note(text).first), text]
  end

  def test_transfer_closes_the_previous_department_and_keeps_handwritten_parts
    state, = run_with_title('開発本部 / 開発部 / 第一グループ', '2026-11-20T09:00:00+09:00', {})
    file = path('people', '山田太郎')
    File.write(file, File.read(file).sub(/^(updated: .*\n)/, "\\1rating: 5\n").sub("## メモ\n", "## メモ\n手で書いた。\n"))
    state, = run_with_title('開発本部 / 開発部 / 第一グループ', '2026-12-01T09:00:00+09:00', state)
    state, = run_with_title('営業本部 / 営業企画部', '2026-12-15T09:00:00+09:00', state)
    fm, text = taro_note
    assert_equal '営業本部 営業企画部', fm['department']
    assert_equal ['2026-11-20〜2026-12-01 開発本部 開発部 第一グループ', '2026-12-15〜 営業本部 営業企画部'], fm['department_history']
    assert_includes text, "  - 2026-12-15〜: 営業本部 営業企画部\n  - 2026-11-20〜2026-12-01: 開発本部 開発部 第一グループ"
    assert_includes text, '実際の異動日ではなく、最初の日より前の所属は分からない'
    assert_includes text, "## メモ\n手で書いた。\n"
    assert_equal 5, fm['rating']
    refute_includes JSON.generate(state), '/'
  end

  def test_same_department_continues_and_rerun_changes_nothing
    state, = run_with_title('開発本部 / 開発部', '2026-11-20T09:00:00+09:00', {})
    # A different raw title (a new suffix) with the same department name is not a transfer.
    state, = run_with_title('開発本部 / 開発部 / 社員番号0000002', '2026-12-10T09:00:00+09:00', state)
    fm, before = taro_note
    assert_equal ['2026-11-20〜 開発本部 開発部'], fm['department_history']
    assert_equal '2026-12-10', state[TARO]['periods'].last['last']
    again, stats = run_with_title('開発本部 / 開発部 / 社員番号0000002', '2026-12-10T09:00:00+09:00', state, today: '2026-12-21')
    assert_equal state[TARO], again[TARO]
    assert_equal 0, stats[:person][:updated] + stats[:person][:created]
    assert_equal before, taro_note.last
  end

  def test_empty_title_is_unknown_and_keeps_the_last_department
    state, = run_with_title('開発本部 / 開発部', '2026-11-20T09:00:00+09:00', {})
    state, = run_with_title('', '2026-12-10T09:00:00+09:00', state)
    fm, text = taro_note
    assert_equal '開発本部 開発部', fm['department']
    assert_equal ['2026-11-20〜 開発本部 開発部'], fm['department_history']
    assert_includes text, '2026-12-10 以降、所属欄から部署名を取れていない'
    # A title the rule rejects counts as unknown too.
    state, = run_with_title('趣味はキャンプ', '2026-12-12T09:00:00+09:00', state)
    assert_equal 1, state[TARO]['periods'].size
    assert_equal '2026-12-10', state[TARO]['unknown_since']
    state, = run_with_title('開発本部 / 開発部', '2026-12-18T09:00:00+09:00', state)
    fm, text = taro_note
    assert_equal ['2026-11-20〜 開発本部 開発部'], fm['department_history']
    refute_includes text, '取れていない'
    assert_equal '2026-12-18', state[TARO]['periods'].last['last']
  end

  def test_rule_or_spacing_change_with_the_same_title_is_not_a_transfer
    title = '開発本部 / 開発部 / 第一グループ経営支援'
    state, = run_with_title(title, '2026-11-20T09:00:00+09:00', {})
    # Pretend an older rule produced another name from the same title.
    state[TARO]['periods'].last['name'] = '開発本部 開発部 第一グループ経営支援'
    state, = run_with_title(title, '2026-11-20T09:00:00+09:00', state)
    assert_equal [{ 'name' => '開発本部 開発部 第一グループ', 'first' => '2026-11-20', 'last' => '2026-11-20' }],
                 state[TARO]['periods']
    # Full-width spaces and doubled separators normalize to the same title.
    state, = run_with_title('開発本部　/　開発部 /  第一グループ経営支援', '2026-12-01T09:00:00+09:00', state)
    assert_equal 1, state[TARO]['periods'].size
    assert_equal ['2026-11-20〜 開発本部 開発部 第一グループ'], taro_note.first['department_history']
  end

  def test_older_observation_is_ignored
    entry = PeopleGraph.observe_department(nil, 'A部', 'A部', '2026-12-10')
    assert_equal entry, PeopleGraph.observe_department(entry, 'B部', 'B部', '2026-12-01')
  end

  def test_lost_state_is_rebuilt_from_the_note
    state, = run_with_title('開発本部 / 開発部', '2026-11-20T09:00:00+09:00', {})
    run_with_title('営業本部 / 営業企画部', '2026-12-15T09:00:00+09:00', state)
    state, = run_with_title('営業本部 / 営業企画部', '2026-12-16T09:00:00+09:00', {})
    assert_equal ['2026-11-20〜2026-11-20 開発本部 開発部', '2026-12-15〜 営業本部 営業企画部'],
                 taro_note.first['department_history']
    assert_equal '2026-12-16', state[TARO]['periods'].last['last']
  end

  def test_existing_note_keeps_its_filename_and_new_names_avoid_vault_clashes
    sync(basenames: ['山田太郎'])
    assert File.exist?(path('people', '山田太郎 (taro-yamada)'))
    sync(today: '2026-12-04')
    assert_equal ['山田太郎 (taro-yamada).md'], Dir.children(File.join(@root, 'companies/example/people')).grep(/山田/)
  end
end

class PeopleGraphRecordTest < Minitest::Test
  include PGFixtures

  def setup
    @root = Dir.mktmpdir('people-graph-records-')
    @vault = Dir.mktmpdir('people-graph-vault-')
    @events = [event('s_20261201T010000Z', '2026-12-01', [att(ME), att(TARO)], summary: '定例', recurring: 's_R20261201T010000'),
               event('s_20261208T010000Z', '2026-12-08', [att(ME), att(TARO)], summary: '定例', recurring: 's_R20261201T010000'),
               event('x1', '2026-12-02', [att(ME), att(TARO)], summary: '相談会')]
  end

  def teardown
    FileUtils.remove_entry(@root)
    FileUtils.remove_entry(@vault)
  end

  def eid(id)
    [("#{id} #{ME}")].pack('m0').tr('+/', '-_').delete('=')
  end

  def meet(name, meeting:, date:, start:, invited:, event_id: nil, kikimimi: [], dir: CONFIG['meet_notes_dir'])
    list = kikimimi.map { |k| "\n- \"[[#{k}]]\"" }.join
    attach = event_id ? "添付ファイル [#{meeting}](https://calendar.google.com/calendar/event?eid=#{eid(event_id)})\n" : ''
    write("#{dir}/#{name}.md", <<~MD)
      ---
      type: meet-notes
      meeting: #{meeting}
      date: '#{date}'
      start: '#{start}'
      kikimimi:#{list.empty? ? ' []' : list}
      ---

      招待済み #{invited.map { |e| "[#{e.split('@').first}](mailto:#{e})" }.join(' ')}

      #{attach}
      - [ ] 担当: [別の人](mailto:#{KEN})
    MD
  end

  def kikimimi(name, event: nil, start: nil, started: '2026-12-01T10:01:00+09:00', dir: CONFIG['kikimimi_dir'])
    fields = { 'source' => 'kikimimi', 'title' => event || '無題', 'started' => started, 'event' => event, 'event_start' => start }
    write("#{dir}/#{name}.md", "---\n#{fields.compact.map { |k, v| "#{k}: \"#{v}\"\n" }.join}---\n\n# #{name}\n")
  end

  def write(rel, text)
    path = File.join(@vault, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, text)
  end

  def sync(events = @events, cache: {}, config: CONFIG)
    graph = PeopleGraph.build(base_snap(events), config, today: '2026-12-03')
    stats = PeopleGraph.sync(graph, root: @root, vault_basenames: [], today: '2026-12-03',
                                    records: PeopleGraph.read_records(@vault, config), record_cache: cache)
    [graph, stats]
  end

  def note(kind, name)
    File.read(File.join(@root, 'companies/example', kind, "#{name}.md"))
  end

  def vault_files
    Dir.glob("#{@vault}/**/*.md").to_h { |p| [p, File.read(p)] }
  end

  def test_meet_notes_link_invitees_and_eid_attendees_to_people_and_the_meeting
    # TARO is not invited in the note; the calendar event behind the eid adds him.
    meet('2026-12-01_1000_定例-gemini', meeting: '定例', date: '2026-12-01', start: '10:00', invited: [ME],
                                         event_id: 's_20261201T010000Z')
    graph, = sync
    line = '  - 2026-12-01 10:00 定例: [[companies/example/meet-notes/2026-12-01_1000_定例-gemini|Gemini のメモ]]'
    assert_includes note('people', '山田太郎'), line
    assert_includes note('people', '佐藤花子'), line
    assert_includes note('meetings', '定例'), line
    assert_includes note('people', '山田太郎'), '- 会議の記録（新しい順。全 1 件）:'
    assert_equal 1, graph[:record_stats][:linked]
  end

  def test_meet_notes_mailto_links_without_a_calendar_event
    meet('2026-12-05_1500_雑談-gemini', meeting: '雑談', date: '2026-12-05', start: '15:00', invited: [ME, TARO])
    sync
    assert_includes note('people', '山田太郎'),
                    '  - 2026-12-05 15:00 雑談: [[companies/example/meet-notes/2026-12-05_1500_雑談-gemini|Gemini のメモ]]'
  end

  def test_kikimimi_matches_the_calendar_by_event_and_start
    kikimimi('2026-12-02_1000_相談会', event: '相談会', start: '2026-12-02T01:00:00Z', started: '2026-12-02T10:02:00+09:00')
    kikimimi('2026-12-08_1000_定例', event: '定例', start: '2026-12-08T10:00:00+09:00', started: '2026-12-08T10:00:30+09:00')
    sync
    taro = note('people', '山田太郎')
    assert_includes taro, '  - 2026-12-08 10:00 定例: [[Kikimimi/2026-12-08_1000_定例|文字起こし]]'
    assert_includes taro, '  - 2026-12-02 10:00 相談会: [[Kikimimi/2026-12-02_1000_相談会|文字起こし]]'
    assert_operator taro.index('2026-12-08 10:00 定例'), :<, taro.index('2026-12-02 10:00 相談会')
    meeting = note('meetings', '定例')
    assert_includes meeting, '[[Kikimimi/2026-12-08_1000_定例|文字起こし]]'
    refute_includes meeting, '相談会'
  end

  def test_record_folders_and_note_folder_come_from_the_config
    config = CONFIG.merge('subdir' => 'work/acme', 'meet_notes_dir' => 'work/acme/gemini', 'kikimimi_dir' => 'transcripts')
    meet('2026-12-01_1000_定例-gemini', meeting: '定例', date: '2026-12-01', start: '10:00', invited: [ME, TARO],
                                       dir: 'work/acme/gemini')
    kikimimi('2026-12-02_1000_相談会', event: '相談会', start: '2026-12-02T10:00:00+09:00', dir: 'transcripts')
    kikimimi('2026-12-08_1000_定例', event: '定例', start: '2026-12-08T10:00:00+09:00')
    sync(config: config)
    taro = File.read(File.join(@root, 'work/acme/people/山田太郎.md'))
    assert_includes taro, '[[work/acme/gemini/2026-12-01_1000_定例-gemini|Gemini のメモ]]'
    assert_includes taro, '[[transcripts/2026-12-02_1000_相談会|文字起こし]]'
    refute_includes taro, 'Kikimimi/'
    refute File.exist?(File.join(@root, 'companies/example'))
  end

  def test_kikimimi_without_a_matching_event_is_not_linked
    kikimimi('2026-11-10_1400_面接', event: 'Example社 面接', start: '2026-11-10T14:00:00+09:00')
    kikimimi('2026-12-02_1100_相談会', event: '相談会', start: '2026-12-02T11:00:00+09:00')
    kikimimi('2026-11-18_2100_メモ')
    graph, = sync
    refute_includes note('people', '山田太郎'), '会議の記録'
    refute_includes note('people', '佐藤花子'), 'Kikimimi/'
    assert_equal 0, graph[:record_stats][:linked]
    assert_equal({ 'no_calendar_match' => ['Kikimimi/2026-11-10_1400_面接', 'Kikimimi/2026-12-02_1100_相談会'],
                   'no_event' => ['Kikimimi/2026-11-18_2100_メモ'] }, graph[:record_stats][:unlinked])
    assert_empty graph[:records]
  end

  def test_meet_notes_and_its_kikimimi_share_one_line
    meet('2026-12-01_1000_定例-gemini', meeting: '定例', date: '2026-12-01', start: '09:58', invited: [ME, TARO],
                                         event_id: 's_20261201T010000Z', kikimimi: ['2026-12-01_1000_定例', '2026-12-01_1030_定例'])
    kikimimi('2026-12-01_1000_定例', event: '定例', start: '2026-12-01T10:00:00+09:00', started: '2026-12-01T10:00:30+09:00')
    kikimimi('2026-12-01_1030_定例', started: '2026-12-01T10:30:00+09:00')
    sync
    assert_includes note('meetings', '定例'),
                    '  - 2026-12-01 10:00 定例: [[companies/example/meet-notes/2026-12-01_1000_定例-gemini|Gemini のメモ]], ' \
                    '[[Kikimimi/2026-12-01_1000_定例|文字起こし 10:00]], [[Kikimimi/2026-12-01_1030_定例|文字起こし 10:30]]'
  end

  def test_kikimimi_whose_event_differs_from_its_meet_notes_is_not_linked
    meet('2026-12-01_1000_定例-gemini', meeting: '定例', date: '2026-12-01', start: '10:00', invited: [ME, TARO],
                                         event_id: 's_20261201T010000Z', kikimimi: ['2026-12-02_1000_相談会'])
    kikimimi('2026-12-02_1000_相談会', event: '相談会', start: '2026-12-02T10:00:00+09:00')
    graph, = sync
    refute_includes note('people', '山田太郎'), 'Kikimimi/'
    assert_equal({ 'conflict' => ['Kikimimi/2026-12-02_1000_相談会'] }, graph[:record_stats][:unlinked])
  end

  def test_matches_survive_the_event_leaving_the_calendar_window
    kikimimi('2026-12-02_1000_相談会', event: '相談会', start: '2026-12-02T10:00:00+09:00')
    graph, = sync
    cache = graph[:records]
    assert_equal ['x1'], cache.values.map { |m| m['event_id'] }
    graph, = sync(@events.first(2), cache: cache)
    assert_includes note('people', '山田太郎'), '[[Kikimimi/2026-12-02_1000_相談会|文字起こし]]'
    assert_equal cache, graph[:records]
    # A changed event_start no longer fits the stored match.
    kikimimi('2026-12-02_1000_相談会', event: '相談会', start: '2026-12-02T11:00:00+09:00')
    graph, = sync(@events.first(2), cache: cache)
    assert_empty graph[:records]
  end

  def test_long_lists_show_only_the_latest
    meet('a-gemini', meeting: '雑談', date: '2026-12-04', start: '15:00', invited: [ME, TARO])
    meet('b-gemini', meeting: '雑談', date: '2026-12-05', start: '15:00', invited: [ME, TARO])
    sync(config: CONFIG.merge('record_limit' => 1))
    taro = note('people', '山田太郎')
    assert_includes taro, '- 会議の記録（新しい順。直近 1 件、全 2 件）:'
    assert_includes taro, 'b-gemini'
    refute_includes taro, 'a-gemini'
  end

  def test_rerun_changes_neither_the_graph_notes_nor_the_records
    meet('2026-12-01_1000_定例-gemini', meeting: '定例', date: '2026-12-01', start: '10:00', invited: [ME, TARO],
                                         event_id: 's_20261201T010000Z', kikimimi: ['2026-12-01_1000_定例'])
    kikimimi('2026-12-01_1000_定例', event: '定例', start: '2026-12-01T10:00:00+09:00')
    records = vault_files
    graph, = sync
    path = File.join(@root, 'companies/example/people/山田太郎.md')
    File.write(path, File.read(path).sub("## メモ\n", "## メモ\n手書き\n").sub(/^updated: .*\n/) { "#{$&}rating: 3\n" })
    before = Dir.glob("#{@root}/**/*.md").to_h { |p| [p, File.read(p)] }
    graph2, stats = sync(cache: graph[:records])
    assert_equal 0, stats.values.sum { |s| s[:created] + s[:updated] }
    assert_equal before, Dir.glob("#{@root}/**/*.md").to_h { |p| [p, File.read(p)] }
    assert_equal records, vault_files
    assert_equal graph[:records], graph2[:records]
    assert_includes File.read(path), "手書き"
    assert_includes File.read(path), "rating: 3"
  end
end

class PeopleGraphCLITest < Minitest::Test
  include PGFixtures
  SCRIPT = File.expand_path('../skills/people-graph/scripts/people-graph', __dir__)

  def setup
    @root = Dir.mktmpdir('people-graph-cli-')
    @bin = File.join(@root, 'bin')
    FileUtils.mkdir_p(@bin)
    events = [event('e1', '2026-12-01', [att(ME), att(TARO)]), event('e2', '2026-12-02', [att(ME), att(TARO)])]
    File.write(File.join(@root, 'events.json'), JSON.generate(events))
    profile = JSON.generate(results: "### Result 1 of 1\nName: taro\nUser ID: U2\nEmail: #{TARO}\nProfile Pic: [Photo](https://img.example/2.png)\n")
    read = JSON.generate(result: "User ID: U2\nUsername: taro-yamada\nDisplay Name: taro\nReal Name: 山田 太郎\nTitle: 架空本部 / 架空開発部\nEmail: #{TARO}\nBot: No\n")
    me = JSON.generate(result: "User ID: U1\nUsername: hanako-sato\nDisplay Name: hanako\nReal Name: 佐藤 花子\nEmail: #{ME}\nBot: No\n")
    File.write(File.join(@root, 'profiles.jsonl'), stream(['mcp__claude_ai_Slack__slack_read_user_profile', {}, blocks(me)],
                                                          ['mcp__claude_ai_Slack__slack_search_users', { 'keywords' => ['taro-yamada'] }, blocks(profile)],
                                                          ['mcp__claude_ai_Slack__slack_read_user_profile', { 'user_id' => 'U2' }, blocks(read)]).join("\n"))
    File.write(File.join(@bin, 'claude'), <<~RUBY)
      #!#{RbConfig.ruby}
      require 'json'
      root = #{@root.inspect}
      prompt = ARGV[ARGV.index('-p') + 1]
      File.open(File.join(root, 'prompts.txt'), 'a') { |f| f.puts(prompt) }
      unless prompt.include?('list_events')
        print File.read(File.join(root, 'profiles.jsonl'))
        exit
      end
      exit 3 if ENV['FAIL']
      events = JSON.parse(File.read(File.join(root, 'events.json')))
      prompt.scan(/startTime=(\\d{4}-\\d{2}-\\d{2})T00:00:00, endTime=(\\S+)/).each_with_index do |(day, stop), i|
        next if day == ENV['SKIP_DAY']
        page = { events: events.select { |e| e['start'].start_with?(day) } }
        puts JSON.generate(type: 'assistant', message: { content: [{ type: 'tool_use', id: "c\#{i}", name: 'mcp__claude_ai_Google_Calendar__list_events', input: { 'startTime' => "\#{day}T00:00:00", 'endTime' => stop } }] })
        puts JSON.generate(type: 'user', message: { content: [{ type: 'tool_result', tool_use_id: "c\#{i}", content: JSON.generate(page) }] })
      end
      puts JSON.generate(type: 'result', result: 'done', total_cost_usd: 0.01, duration_ms: 1000, is_error: false)
    RUBY
    FileUtils.chmod(0o755, File.join(@bin, 'claude'))
    File.write(File.join(@root, 'config.json'), JSON.generate(CONFIG))
    @env = { 'PEOPLE_GRAPH_CLAUDE' => File.join(@bin, 'claude'), 'PEOPLE_GRAPH_STATE' => File.join(@root, 'state'),
             'PEOPLE_GRAPH_LOG_DIR' => File.join(@root, 'logs'), 'PEOPLE_GRAPH_CONFIG' => File.join(@root, 'config.json'),
             'PEOPLE_GRAPH_TODAY' => '2026-12-03', 'PEOPLE_GRAPH_VAULT' => File.join(@root, 'vault') }
    FileUtils.mkdir_p(File.join(@root, 'vault'))
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def run_cli(*args, env: {})
    Open3.capture3(@env.merge(env), RbConfig.ruby, SCRIPT, *args)
  end

  def test_run_with_out_writes_only_under_out
    out = File.join(@root, 'out')
    _, err, st = run_cli('run', '--out', out, '--sources', 'calendar,profiles')
    assert st.success?, err
    assert File.exist?(File.join(out, 'companies/example/people/山田太郎.md'))
    assert_empty Dir.glob(File.join(@root, 'vault', '**', '*.md'))
    refute File.exist?(File.join(@root, 'state/departments.json'))
    assert_match(/calendar: ok cost=\$0\.0900/, err)
  end

  def test_build_with_out_reads_but_does_not_save_departments
    run_cli('fetch', '--sources', 'calendar,profiles')
    departments = File.join(@root, 'state/departments.json')
    before = JSON.generate(TARO => { 'periods' => [{ 'name' => '架空本部 架空企画部', 'first' => '2026-11-01', 'last' => '2026-11-01' }],
                                       'digest' => '0000000000000000' })
    File.write(departments, before)
    out = File.join(@root, 'out')
    2.times do
      _, err, st = run_cli('build', '--out', out)
      assert st.success?, err
    end
    assert_equal before, File.read(departments)
    note = File.read(File.join(out, 'companies/example/people/山田太郎.md'))
    assert_includes note, '2026-11-01〜'
  end

  def test_run_without_out_saves_departments
    _, err, st = run_cli('run', '--sources', 'calendar,profiles')
    assert st.success?, err
    assert File.exist?(File.join(@root, 'vault/companies/example/people/山田太郎.md'))
    saved = JSON.parse(File.read(File.join(@root, 'state/departments.json')))
    assert_equal ['架空本部 架空開発部'], saved.dig(TARO, 'periods').map { |p| p['name'] }
  end

  def test_records_state_is_saved_only_without_out
    kiki = File.join(@root, 'vault/Kikimimi/2026-12-01_1000_打ち合わせ.md')
    FileUtils.mkdir_p(File.dirname(kiki))
    File.write(kiki, "---\nsource: kikimimi\nevent: \"打ち合わせ\"\nevent_start: \"2026-12-01T10:00:00+09:00\"\n---\n")
    run_cli('fetch', '--sources', 'calendar,profiles')
    records = File.join(@root, 'state/records.json')
    out = File.join(@root, 'out')
    _, err, st = run_cli('build', '--out', out)
    assert st.success?, err
    assert_match(/records: linked=1/, err)
    refute File.exist?(records)
    assert_includes File.read(File.join(out, 'companies/example/people/山田太郎.md')),
                    '[[Kikimimi/2026-12-01_1000_打ち合わせ|文字起こし]]'
    _, err, st = run_cli('build')
    assert st.success?, err
    assert_equal ['e1'], JSON.parse(File.read(records)).values.map { |m| m['event_id'] }
  end

  def test_missing_required_keys_stop_every_command_before_claude
    File.write(File.join(@root, 'config.json'), JSON.generate(CONFIG.except('hub', 'esa_team').merge('subdir' => ' ')))
    [%w[run], %w[run --skip-fetch], %w[fetch --sources calendar], %w[build]].each do |args|
      _, err, st = run_cli(*args)
      refute st.success?, args.join(' ')
      assert_match(/missing or empty required keys: subdir, hub, esa_team/, err)
      assert_includes err, File.join(@root, 'config.json')
    end
    refute File.exist?(File.join(@root, 'prompts.txt'))
    assert_empty Dir.glob(File.join(@root, 'vault', '**', '*.md'))
  end

  def test_missing_config_file_names_every_required_key
    _, err, st = run_cli('build', env: { 'PEOPLE_GRAPH_CONFIG' => File.join(@root, 'none.json') })
    refute st.success?
    assert_match(/domain, subdir, hub, esa_team, slack_channel_prefixes, meet_notes_dir, kikimimi_dir/, err)
  end

  def test_prompts_use_the_configured_esa_team_and_channel_prefixes
    FileUtils.mkdir_p(File.join(@root, 'state/sources'))
    channels = [{ 'id' => 'C1', 'name' => 'example-dev', 'type' => 'public' },
                { 'id' => 'C2', 'name' => 'other-dev', 'type' => 'public' }]
    File.write(File.join(@root, 'state/sources/slack_channels.json'), JSON.generate('channels' => channels))
    run_cli('fetch', '--sources', 'esa_members,slack_members')
    prompts = File.read(File.join(@root, 'prompts.txt'))
    assert_includes prompts, 'teamName=example-team,'
    assert_includes prompts, '対象: C1'
    refute_includes prompts, 'C2'
  end

  def test_failed_pass_keeps_the_previous_snapshot
    run_cli('fetch', '--sources', 'calendar')
    snapshot = File.join(@root, 'state/sources/calendar.json')
    before = File.read(snapshot)
    _, err, = run_cli('fetch', '--sources', 'calendar', env: { 'FAIL' => '1' })
    assert_match(/calendar: failed/, err)
    assert_equal before, File.read(snapshot)
  end

  def test_calendar_fails_when_a_day_was_not_fetched
    _, err, = run_cli('fetch', '--sources', 'calendar', env: { 'SKIP_DAY' => '2026-12-10' })
    assert_match(/calendar: failed \(days not fetched: 2026-12-10\)/, err)
    refute File.exist?(File.join(@root, 'state/sources/calendar.json'))
  end

  def test_plist_runs_on_weekday_mornings
    outp, = run_cli('plist')
    assert_includes outp, '<string>as.asonas.people-graph</string>'
    assert_equal 5, outp.scan('<key>Hour</key><integer>8</integer>').size
  end
end
