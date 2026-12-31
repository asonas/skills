# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'open3'
require 'net/http'
require 'json'
require 'yaml'
require 'date'
require 'timeout'
require 'rbconfig'
require 'socket'

class YarukotoBoardTest < Minitest::Test
  SCRIPT = File.expand_path('../skills/yarukoto/scripts/yarukoto.rb', __dir__)

  def setup
    @root = Dir.mktmpdir('yarukoto-board-')
    @store = File.join(@root, 'store')
    bin = File.join(@root, 'bin')
    FileUtils.mkdir_p(bin)
    File.write(File.join(bin, 'claude'), "#!/bin/sh\nexit 99\n")
    FileUtils.chmod(0o755, File.join(bin, 'claude'))
    @env = { 'PATH' => "#{bin}:#{ENV.fetch('PATH')}", 'YARUKOTO_DIR' => @store,
             'YARUKOTO_STATE' => File.join(@root, 'state'), 'CLAUDECODE' => nil,
             'REX_BLOCK' => nil, 'MUSE_TASK_SELF' => nil, 'MUSE_TASK_STATE' => File.join(@root, 'muse'), 'VAULT_HOST' => 'test-mac' }
    @env['YARUKOTO_CLAUDE'] = File.join(bin, 'claude')
    ENV.each_key { |key| @env[key] = nil if key.start_with?('CODEX_') }
  end

  def stop
    return unless @process

    begin
      Process.kill('TERM', @process.pid) if @process.alive?
    rescue Errno::ESRCH
      # The child may have exited just before the signal.
    end
    Timeout.timeout(8) { @process.value }
    assert_equal 0, @process.value.exitstatus, File.read(@stderr.path)
  ensure
    @stdin&.close
    @stdout&.close
    @stderr&.close
    @process = nil
  end

  def teardown
    stop
    FileUtils.remove_entry(@root)
  end

  def start(env = {}, unsetenv_others: false, script: SCRIPT)
    @stderr = File.open(File.join(@root, 'server.log'), 'w+')
    child_env = unsetenv_others ? env.merge('YARUKOTO_CLAUDE' => @env.fetch('YARUKOTO_CLAUDE')) : @env.merge(env)
    @stdin, @stdout, @process = Open3.popen2(child_env, RbConfig.ruby, script, 'board', '--port', '0', err: @stderr, unsetenv_others: unsetenv_others)
    line = Timeout.timeout(8) { @stdout.gets }
    assert_match(%r{\Ayarukoto board: http://127\.0\.0\.1:\d+/\n\z}, line, File.read(@stderr.path))
    @uri = URI(line.split.last)
  end

  def cli(*args)
    out, err, status = Open3.capture3(@env, RbConfig.ruby, SCRIPT, *args)
    assert status.success?, err
    out
  end

  def seed(*args)
    cli('add', *args)[/^id: (\S+)/, 1]
  end

  def stored(id)
    YAML.safe_load(cli('show', id).split(/^---$\n/, 3)[1])
  end

  def request(path = '/api/items', body: nil, headers: {})
    req = body.nil? ? Net::HTTP::Get.new(path) : Net::HTTP::Post.new(path)
    req['Content-Type'] = 'application/json' unless body.nil?
    headers.each { |key, value| req[key] = value }
    req.body = body.is_a?(String) ? body : JSON.generate(body) unless body.nil?
    Net::HTTP.new(@uri.host, @uri.port, nil).start { |http| http.request(req) }
  end

  def post(path, body = {})
    response = request(path, body: body)
    assert_equal '200', response.code, response.body
    parsed = JSON.parse(response.body)
    refute parsed.key?('ask')
    parsed
  end

  def detail(id)
    response = request("/api/items/#{id}")
    assert_equal '200', response.code, response.body
    parsed = JSON.parse(response.body)
    refute parsed.key?('ask')
    parsed
  end

  def test_reads_all_items_from_disk_and_serves_page
    id = seed('--area', 'work', '--body', "\n  最初の行  \n次の行\n## やりとり\n会話", '作業')
    done = seed('完了')
    cli('done', done)
    start
    payload = JSON.parse(request.body)
    assert_equal Date.today.iso8601, payload['today']
    row = payload['items'].find { |item| item['id'] == id }
    assert_equal %w[todo work 最初の行], row.values_at('state', 'area', 'summary')
    assert_equal [], row['watch']
    refute row.key?('body')
    assert_equal 'done', payload['items'].find { |item| item['id'] == done }['state']
    assert_nil payload['items'].find { |item| item['id'] == done }['summary']
    cli('set', id, 'status=waiting')
    File.write(File.join(@store, 'yk-broken.md'), 'broken')
    assert_equal 'waiting', JSON.parse(request.body)['items'].find { |item| item['id'] == id }['state']
    html = request('/')
    assert_equal '200', html.code
    assert_includes html.body.force_encoding(Encoding::UTF_8), 'やることを入力'
    assert_includes html.body, 'name="color-scheme" content="only light"'
    refute_includes html.body, 'innerHTML'
    script = request('/board.js')
    assert_equal 'text/javascript', script.content_type
    refute_includes script.body, 'innerHTML'
    styles = request('/board.css')
    assert_equal 'text/css', styles.content_type
    assert_includes styles.body, 'color-scheme: only light'
    refute_includes styles.body, 'prefers-color-scheme: dark'
    assert_equal '404', request('/yarukoto.rb').code
  end

  def test_page_and_list_follow_asset_content_without_restarting
    dir = File.join(@root, 'scripts')
    FileUtils.cp_r(File.dirname(SCRIPT), dir)
    start(script: File.join(dir, 'yarukoto.rb'))
    revision = -> { JSON.parse(request.body).fetch('asset_revision') }
    original = revision.call
    assert_match(/\A[0-9a-f]{64}\z/, original)
    assert_includes request('/').body, %(data-assets="#{original}")
    seed('新しい項目')
    FileUtils.touch(File.join(dir, 'board.js'))
    assert_equal original, revision.call

    %w[board.html board.css board.js].each do |name|
      path = File.join(dir, name)
      source = File.binread(path)
      File.binwrite(path, source + "\n")
      changed = revision.call
      refute_equal original, changed
      assert_includes request('/').body, %(data-assets="#{changed}")
      File.binwrite(path, source)
      assert_equal original, revision.call
    end

    # During a checkout, a file can briefly disappear. Keep serving items.
    File.unlink(File.join(dir, 'board.css'))
    list = JSON.parse(request.body)
    assert_nil list.fetch('asset_revision')
    assert_equal ['新しい項目'], list.fetch('items').map { |item| item['title'] }
  end

  def test_edit_updates_the_original_markdown_in_the_registered_vault
    vault = File.join(@root, 'asonas')
    FileUtils.mkdir_p(File.join(vault, '.obsidian'))
    config = File.join(@root, 'obsidian.json')
    File.write(config, JSON.generate(vaults: { demo: { path: vault } }))
    @env.merge!('YARUKOTO_DIR' => nil, 'OBSIDIAN_CONFIG' => config, 'OBSIDIAN_VAULT' => vault)
    id = seed('--body', '変更前の本文', '変更前の題名')
    cli('note', id, '記録を残す')
    path = File.join(vault, 'yarukoto', "#{id}.md")
    original = File.read(path)
    start
    post("/api/items/#{id}", { revision: detail(id)['revision'], title: '修正した題名', body: '修正した本文' })
    saved = File.read(path)
    assert_includes saved, 'title: 修正した題名'
    assert_includes saved, "\n修正した本文\n\n## やりとり\n"
    assert_equal original.split("\n## やりとり\n", 2).last, saved.split("\n## やりとり\n", 2).last
    assert_equal [path], Dir.glob(File.join(vault, 'yarukoto', '*.md'))
  end

  def test_edit_replaces_the_request_and_preserves_concurrent_notes_and_metadata
    id = seed('--repo', 'sample/code', '--owner', 'asonas', '--watch', 'https://example.org/a',
              '--body', "最初の行\n\n- 詳細\n- 本文中の ## やりとり は見出しではない", '元の題名')
    cli('set', id, 'things_id=abc', 'lead=leader')
    cli('note', id, "非公開の記録\n2行目")
    start
    original = detail(id)
    assert_equal "最初の行\n\n- 詳細\n- 本文中の ## やりとり は見出しではない", original['body']
    refute_includes original.to_s, '非公開の記録'
    cli('note', id, '編集中の追記')
    before = cli('show', id).split("\n## やりとり\n", 2).last
    changes = { revision: original.fetch('revision'), title: '  A=B を調べる  ', body: "詳細を修正\n\n  - 確認",
                status: 'waiting', area: 'personal', due: '2026-12-31', url: 'https://example.org/?a=b' }
    saved = post("/api/items/#{id}", changes)
    assert_equal '詳細を修正', saved['summary']
    assert_equal "詳細を修正\n\n  - 確認", detail(id)['body']
    assert_equal ['A=B を調べる', 'personal', 'waiting', '2026-12-31', 'https://example.org/?a=b'],
                 stored(id).values_at('title', 'area', 'status', 'due', 'url')
    assert_equal ['sample/code', 'asonas', ['https://example.org/a'], 'abc', 'leader', 'asonas'],
                 stored(id).values_at('repo', 'owner', 'watch', 'things_id', 'lead', 'from')
    assert_equal before, cli('show', id).split("\n## やりとり\n", 2).last
    post("/api/items/#{id}", { revision: detail(id)['revision'], area: 'unsorted', body: '', due: '', url: '' })
    assert_equal 'unsorted', stored(id)['area']
    refute stored(id).key?('due')
    refute stored(id).key?('url')
    assert_equal '', detail(id)['body']
    assert_equal before, cli('show', id).split("\n## やりとり\n", 2).last
  end

  def test_edit_detects_another_writer_even_when_timestamps_match
    id = seed('--body', '変更前', '作業')
    start
    original = detail(id)
    path = File.join(@store, "#{id}.md")
    File.write(path, File.read(path).sub('変更前', '他の端末で編集'))
    response = request("/api/items/#{id}", body: { revision: original['revision'], body: 'こちらの編集', title: '変更' })
    assert_equal '409', response.code
    assert_equal %w[作業 他の端末で編集], detail(id).values_at('title', 'body')
  end

  def test_simultaneous_edits_from_one_revision_only_save_one_version
    id = seed('作業')
    start
    revision = detail(id).fetch('revision')
    edits = %w[先 後].map do |text|
      Thread.new { request("/api/items/#{id}", body: { revision: revision, title: text, body: "本文#{text}" }) }
    end
    responses = Timeout.timeout(5) { edits.map(&:value) }
    assert_equal %w[200 409], responses.map(&:code).sort
    saved = JSON.parse(responses.find { |response| response.code == '200' }.body)
    assert_equal "本文#{saved['title']}", saved['body']
    assert_equal saved, detail(id)
  end

  def test_body_only_edit_preserves_markdown_and_handles_missing_notes_heading
    start
    created = post('/api/items', { title: '旧形式', area: 'unsorted' })
    assert_equal 'unsorted', created['area']
    id = created['id']
    path = File.join(@store, "#{id}.md")
    File.write(path, File.read(path).sub("## やりとり\n", "本文だけ\n"))
    original = detail(id)
    assert_equal '本文だけ', original['body']
    text = "    先頭の字下げ\n\n本文の改行  \n次の行"
    saved = post("/api/items/#{id}", { revision: original['revision'], body: text })
    assert_equal text, saved['body']
    assert_equal text, detail(id)['body']
    cli('note', id, '追記')
    assert_equal 1, File.read(path).scan(/^## やりとり$/).size
    assert_equal text, detail(id)['body']
  end

  def test_unreadable_or_removed_item_never_overwrites_the_file_or_stops_the_board
    id = seed('変更前')
    start
    changes = { revision: detail(id)['revision'], title: '変更後' }
    path = File.join(@store, "#{id}.md")
    File.write(path, "---\nbroken: [\n---\n")
    assert_equal '400', request("/api/items/#{id}", body: changes).code
    assert_equal "---\nbroken: [\n---\n", File.read(path)
    File.unlink(path)
    assert_equal '400', request("/api/items/#{id}", body: changes).code
    refute File.exist?(path)
    assert_equal '200', request.code
  end

  def test_edit_rejects_invalid_or_protected_changes_without_partial_writes
    id = seed('--area', 'work', '変更しない')
    start
    before = cli('show', id)
    revision = detail(id).fetch('revision')
    [{ title: '  ' }, { title: 42 }, { area: 'other' }, { body: [] }, { body: "本文\n## やりとり\n偽の記録" },
     { due: '2025-02-29' }, { due: '20251010' }, { url: 'javascript:void(0)' }, { status: 'bad' },
     { cycle: 'weekly' }, { kind: 'habit' }, { from: 'oyakata' }, { id: 'x' }, { lead: 'x' }, { last_done: 'x' }].each do |change|
      response = request("/api/items/#{id}", body: { revision: revision, title: '変更' }.merge(change))
      assert_equal '400', response.code, change.inspect
    end
    assert_equal '400', request("/api/items/#{id}", body: { title: '変更' }).code
    assert_equal '400', request('/api/items/bad-id').code
    assert_equal '400', request("/api/items/#{id}", body: { revision: revision }).code
    assert_equal '403', request("/api/items/#{id}", body: { revision: revision, title: '変更' },
                                 headers: { 'Origin' => 'https://example.org' }).code
    assert_equal before, cli('show', id)
  end

  def test_edit_habit_and_read_later_without_losing_completion_or_body
    start
    habit = post('/api/items', { kind: 'habit', title: '走る', cycle: 'weekly', body: '-' })
    path = "/api/items/#{habit['id']}"
    assert_equal '400', request(path, body: { revision: detail(habit['id'])['revision'], status: 'done' }).code
    post("#{path}/done")
    saved = post(path, { revision: detail(habit['id'])['revision'], cycle: 'daily' })
    assert_equal ['daily', Date.today.iso8601, 'todo', 'done'], saved.values_at('cycle', 'last_done', 'status', 'state')
    assert_equal '-', detail(habit['id'])['body']
    book = post('/api/items', { kind: 'read-later', title: '本', body: "先頭\n次の行", url: 'https://example.org' })
    post("/api/items/#{book['id']}", { revision: detail(book['id'])['revision'], url: 'https://example.org/book' })
    assert_equal ["先頭\n次の行", 'https://example.org/book'], detail(book['id']).values_at('body', 'url')
  end

  def board_plist
    xml = Timeout.timeout(5) { cli('board', '--plist') }
    out, err, status = Open3.capture3('plutil', '-lint', '-', stdin_data: xml)
    assert status.success?, out + err
    out, err, status = Open3.capture3('plutil', '-convert', 'json', '-o', '-', '-', stdin_data: xml)
    assert status.success?, err
    JSON.parse(out)
  end

  def test_launchd_plist
    plist = board_plist
    assert_equal 'as.asonas.yarukoto-board', plist['Label']
    assert_equal [File.join(Dir.home, '.local/bin/yarukoto'), 'board'], plist['ProgramArguments']
    assert_equal true, plist['RunAtLoad']
    assert_equal({ 'SuccessfulExit' => false }, plist['KeepAlive'])
    refute plist.key?('StartCalendarInterval')
    %w[StandardOutPath StandardErrorPath].each do |key|
      assert_equal File.join(Dir.home, 'Library/Logs/yarukoto-board/launchd.log'), plist[key]
    end
    assert_equal Dir.home, plist['WorkingDirectory']
    env = plist.fetch('EnvironmentVariables')
    assert_equal %w[LANG PATH RUBYOPT], env.keys.sort
    refute env.key?('CLAUDECODE')
    refute env.keys.any? { |key| key.start_with?('CODEX_') }
  end

  def test_launchd_environment_adds_as_asonas
    env = board_plist.fetch('EnvironmentVariables')
    # Without its own state directory this would notify the real oyakata.
    env = env.merge('PATH' => "#{File.join(@root, 'bin')}:#{env.fetch('PATH')}", 'VAULT_HOST' => 'test-mac',
                    'HOME' => Dir.home, 'YARUKOTO_DIR' => @store, 'YARUKOTO_STATE' => File.join(@root, 'state'),
                    'MUSE_TASK_STATE' => File.join(@root, 'muse'))
    start(env, unsetenv_others: true)
    item = post('/api/items', { title: 'ログイン後の作業' })
    assert_equal %w[asonas todo], stored(item['id']).values_at('from', 'status')
  end

  def test_busy_port_exits_successfully
    server = TCPServer.new('127.0.0.1', 0)
    port = server.addr[1]
    out, err, status = Timeout.timeout(5) do
      Open3.capture3(@env, RbConfig.ruby, SCRIPT, 'board', '--port', port.to_s)
    end
    assert_equal 0, status.exitstatus, err
    assert_empty out
    assert_includes err, "yarukoto board: port #{port} is already in use; not starting"
  ensure
    server&.close
  end

  def test_status_done_and_bad_input_survival
    id = seed('作業')
    habit = seed('--kind', 'habit', '--cycle', 'weekly', '習慣')
    start
    assert_equal 'doing', post("/api/items/#{id}/status", { status: 'doing' })['status']
    assert_equal 'doing', stored(id)['status']
    assert_equal '400', request("/api/items/#{id}/status", body: { status: 'bogus' }).code
    assert_equal '200', request.code
    post("/api/items/#{habit}/done")
    assert_equal Date.today.iso8601, stored(habit)['last_done']
    post("/api/items/#{id}/done")
    assert_equal 'done', stored(id)['status']
    assert_equal '400', request('/api/items', body: '{').code
    assert_equal '400', request('/api/items', body: []).code
    assert_equal '400', request('/api/items', body: { title: 'x', due: 'tomorrow' }).code
    assert_equal '400', request('/api/items', body: { title: 1 }).code
    assert_equal '200', request.code
  end

  def test_add_uses_existing_creation_rules_and_keeps_option_like_title
    start
    item = post('/api/items', { title: '--repo x', kind: 'task', area: 'personal', due: '2026-12-24', status: 'doing' })
    assert_equal ['--repo x', 'asonas', 'personal', '2026-12-24', 'doing'], stored(item['id']).values_at('title', 'from', 'area', 'due', 'status')
    assert_equal 'asonas', item['from']
    assert_equal '400', request('/api/items', body: { title: 'x', status: 'done' }).code
    assert_equal '400', request('/api/items', body: { title: 'x', body: '  ## やりとり' }).code
    assert_equal 1, Dir.glob(File.join(@store, 'yk-*.md')).size
  end

  def test_agent_add_stays_a_proposal_and_cannot_be_accepted
    start({ 'CLAUDECODE' => '1' })
    item = post('/api/items', { title: '提案', status: 'doing' })
    assert_equal %w[agent proposed], stored(item['id']).values_at('from', 'status')
    %w[status done].each do |action|
      assert_equal '400', request("/api/items/#{item['id']}/#{action}", body: { status: 'todo' }).code
    end
    path = "/api/items/#{item['id']}"
    revision = detail(item['id']).fetch('revision')
    assert_equal '400', request(path, body: { revision: revision, title: '承認', status: 'doing' }).code
    assert_equal '提案', stored(item['id'])['title']
    updated = post(path, { revision: revision, title: '修正した提案' })
    assert_equal %w[agent proposed 修正した提案], updated.values_at('from', 'status', 'title')
  end

  def test_localhost_security
    start
    assert_equal '403', request(headers: { 'Host' => 'evil.example' }).code
    assert_equal '200', request(headers: { 'Host' => "localhost:#{@uri.port}" }).code
    assert_equal '403', request('/api/items', body: { title: 'x' }, headers: { 'Origin' => 'https://evil.example' }).code
    assert_equal '415', request('/api/items', body: '{}', headers: { 'Content-Type' => 'text/plain' }).code
    response = request('/api/items', body: { title: 'x' }, headers: { 'Origin' => "http://localhost:#{@uri.port}" })
    assert_equal '200', response.code
    assert_includes File.read(File.join(File.dirname(SCRIPT), 'yarukoto_board.rb')), "TCPServer.new('127.0.0.1', port)"
  end

  def test_snoozed_items_are_listed_and_can_only_be_woken_from_board
    id = seed('--area', 'personal', 'Results')
    cli('snooze', id, '--mail', 'from:@mymc.clinic')
    start
    rows = JSON.parse(request('/api/items').body).fetch('items')
    row = rows.find { |d| d['id'] == id }
    assert_equal 'snoozed', row['status']
    assert_equal 'from:@mymc.clinic', row.dig('wake', 'mail')
    assert_equal '400', request("/api/items/#{id}/status", body: { status: 'snoozed' }).code
    assert_equal '400', request('/api/items', body: { title: 'x', status: 'snoozed' }).code
    edited = post("/api/items/#{id}", { revision: detail(id)['revision'], title: 'Updated results' })
    assert_equal 'snoozed', edited['status']
    assert_equal row['wake'], stored(id)['wake']
    assert_equal 'todo', post("/api/items/#{id}/status", { status: 'todo' })['status']
    refute stored(id).key?('wake')
  end

  def test_can_open_another_item_while_done_waits_for_the_write_lock
    first = seed('完了する項目')
    other = seed('--body', '別の本文', '開く項目')
    start
    writer = TCPSocket.new(@uri.host, @uri.port)
    File.open(File.join(@env.fetch('YARUKOTO_STATE'), 'lock'), 'r+') do |lock|
      lock.flock(File::LOCK_EX)
      writer.write("POST /api/items/#{first}/done HTTP/1.1\r\nHost: #{@uri.host}:#{@uri.port}\r\n" \
                   "Content-Type: application/json\r\nContent-Length: 2\r\n\r\n{}")
      # The second response must arrive before we allow the first write to finish.
      item = Timeout.timeout(2) { detail(other) }
      assert_equal ['開く項目', '別の本文'], item.values_at('title', 'body')
      response = Timeout.timeout(2) { request('/api/items') }
      assert_equal '200', response.code
      assert_includes JSON.parse(response.body)['items'].map { |row| row['id'] }, other
      assert_nil IO.select([writer], nil, nil, 0)
    end
    assert_match(/HTTP\/1.1 200/, Timeout.timeout(2) { writer.gets })
    assert_equal 'done', stored(first)['status']
  ensure
    writer&.close
  end

  def test_partial_request_body_does_not_block_reading_the_list
    id = seed('作業')
    start
    client = TCPSocket.new(@uri.host, @uri.port)
    client.write("POST /api/items/#{id}/done HTTP/1.1\r\nHost: #{@uri.host}:#{@uri.port}\r\n" \
                 "Content-Type: application/json\r\nContent-Length: 2\r\n\r\n{")
    list = Timeout.timeout(2) { JSON.parse(request.body).fetch('items') }
    assert_equal ['todo'], list.map { |item| item['status'] }
    client.write('}')
    assert_match(/HTTP\/1.1 200/, Timeout.timeout(2) { client.gets })
    assert_equal 'done', stored(id)['status']
  ensure
    client&.close
  end

  def test_browser_preconnection_does_not_block_loading_the_editor
    id = seed('作業')
    start
    idle = TCPSocket.new(@uri.host, @uri.port)
    assert_equal '作業', detail(id)['title']
    # The first socket is still usable rather than having timed out to unblock the second.
    idle.write("GET /board.css HTTP/1.1\r\nHost: #{@uri.host}:#{@uri.port}\r\n\r\n")
    assert_match(/HTTP\/1.1 200/, idle.gets)
  ensure
    idle&.close
  end

  def test_bounded_http_parser_recovers_from_malformed_requests
    start
    ["GET / HTTP/1.1\r\nHost: 127.0.0.1:#{@uri.port}\r\nX: #{'a' * 17_000}\r\n\r\n",
     "POST /api/items HTTP/1.1\r\nHost: 127.0.0.1:#{@uri.port}\r\nContent-Type: application/json\r\nContent-Length: 65537\r\n\r\n",
     "POST /api/items HTTP/1.1\r\nHost: 127.0.0.1:#{@uri.port}\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n"].each do |raw|
      socket = TCPSocket.new(@uri.host, @uri.port)
      socket.write(raw)
      socket.close_write
      assert_match(/HTTP\/1.1 400/, socket.gets)
      socket.close
      assert_equal '200', request.code
    end
  end

  def fake_chat_claude
    path = File.join(@root, 'bin', 'chat-claude')
    reply = File.join(@root, 'chat-reply.json')
    File.write(reply, JSON.generate('result' => "完了の条件を決めましょう。\n```yarukoto-edit\n{\"title\": \"新しい題名\"}\n```",
                                    'session_id' => 's-1', 'is_error' => false))
    File.write(path, <<~SH)
      #!/bin/sh
      printf '%s\\0' "$@" "--END--" >> "#{@root}/claude-args"
      sleep 0.3
      cat "#{reply}"
    SH
    FileUtils.chmod(0o755, path)
    path
  end

  def chat_until_answered(id)
    Timeout.timeout(8) do
      loop do
        data = JSON.parse(request("/api/items/#{id}/chat").body)
        return data unless data['running']

        sleep 0.1
      end
    end
  end

  def test_chat_runs_claude_read_only_and_resumes_the_session
    id = seed('--area', 'work', '--body', '本文の依頼', '相談する項目')
    start({ 'YARUKOTO_CLAUDE' => fake_chat_claude })
    first = post("/api/items/#{id}/chat", { 'message' => 'これは済んでいる？' })
    assert first['running']
    assert_equal '409', request("/api/items/#{id}/chat", body: { 'message' => '続き' }).code
    data = chat_until_answered(id)
    assert_equal %w[user assistant], data['turns'].map { |t| t['role'] }
    assert_includes data['turns'].last['text'], 'yarukoto-edit'
    post("/api/items/#{id}/chat", { 'message' => '題名を直して' })
    chat_until_answered(id)

    args = File.read(File.join(@root, 'claude-args')).split("\0").slice_after('--END--').map { |a| a[0...-1] }
    assert_equal 2, args.size
    first_args, second_args = args
    assert_includes first_args[1], '相談する項目'
    assert_includes first_args[1], '本文の依頼'
    refute_includes first_args, '--resume'
    assert_equal 's-1', second_args[second_args.index('--resume') + 1]
    assert_equal '題名を直して', second_args[1]
    allowed = first_args[first_args.index('--allowedTools') + 1]
    refute_match(/\bBash\b|\bEdit\b|\bWrite\b/, allowed)
    assert_includes first_args[first_args.index('--disallowedTools') + 1], 'Bash'
    # The user's default permission mode may auto-approve tools outside the list.
    assert_equal 'dontAsk', first_args[first_args.index('--permission-mode') + 1]
    assert_equal '本文の依頼', detail(id)['body'], 'chatting must not change the item'
    refute Dir.exist?(File.join(@store, 'chat'))
  end

  def test_chat_note_records_a_reply_and_rejects_foreign_origins
    id = seed('記録する項目')
    start
    assert_equal '403', request("/api/items/#{id}/chat/note", body: { 'text' => 'x' },
                                                               headers: { 'Origin' => 'https://evil.example' }).code
    assert_equal '400', request("/api/items/#{id}/chat", body: { 'message' => '  ' }).code
    assert_equal '400', request('/api/items/..%2Fx/chat').code
    post("/api/items/#{id}/chat/note", { 'text' => "要点: 来週までに決める\n二行目" })
    assert_includes cli('show', id), 'asonas: 要点: 来週までに決める'
  end

  def test_chat_reports_a_failed_claude_run
    id = seed('失敗する項目')
    start
    post("/api/items/#{id}/chat", { 'message' => '調べて' })
    data = chat_until_answered(id)
    assert_equal 'error', data['turns'].last['role']
  end
end
