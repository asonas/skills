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
    File.write(File.join(bin, 'hc'), "#!/bin/sh\necho '{\"terminals\":[],\"labels\":{}}'\n")
    FileUtils.chmod(0o755, File.join(bin, 'hc'))
    File.write(File.join(bin, 'claude'), "#!/bin/sh\nexit 99\n")
    FileUtils.chmod(0o755, File.join(bin, 'claude'))
    @env = { 'PATH' => "#{bin}:#{ENV.fetch('PATH')}", 'YARUKOTO_DIR' => @store,
             'YARUKOTO_STATE' => File.join(@root, 'state'), 'CLAUDECODE' => nil,
             'HC_TERMINAL_ID' => nil, 'VAULT_HOST' => 'test-mac' }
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

  def start(env = {}, unsetenv_others: false)
    @stderr = File.open(File.join(@root, 'server.log'), 'w+')
    child_env = unsetenv_others ? env.merge('YARUKOTO_CLAUDE' => @env.fetch('YARUKOTO_CLAUDE')) : @env.merge(env)
    @stdin, @stdout, @process = Open3.popen2(child_env, RbConfig.ruby, SCRIPT, 'board', '--port', '0', err: @stderr, unsetenv_others: unsetenv_others)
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
    JSON.parse(response.body)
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
    assert_equal 'done', payload['items'].find { |item| item['id'] == done }['state']
    assert_nil payload['items'].find { |item| item['id'] == done }['summary']
    cli('set', id, 'status=waiting')
    File.write(File.join(@store, 'yk-broken.md'), 'broken')
    assert_equal 'waiting', JSON.parse(request.body)['items'].find { |item| item['id'] == id }['state']
    html = request('/')
    assert_equal '200', html.code
    assert_includes html.body.force_encoding(Encoding::UTF_8), 'やることを入力'
    refute_includes html.body, 'innerHTML'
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
    # The plist PATH reaches the real hc, which would notify the real oyakata; the fake hc comes first.
    env = env.merge('PATH' => "#{File.join(@root, 'bin')}:#{env.fetch('PATH')}", 'VAULT_HOST' => 'test-mac',
                    'HOME' => Dir.home, 'YARUKOTO_DIR' => @store, 'YARUKOTO_STATE' => File.join(@root, 'state'))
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
    assert_equal 1, Dir.glob(File.join(@store, 'yk-*.md')).size
  end

  def test_agent_add_stays_a_proposal_and_cannot_be_accepted
    start({ 'CLAUDECODE' => '1' })
    item = post('/api/items', { title: '提案', status: 'doing' })
    assert_equal %w[agent proposed], stored(item['id']).values_at('from', 'status')
    %w[status done].each do |action|
      assert_equal '400', request("/api/items/#{item['id']}/#{action}", body: { status: 'todo' }).code
    end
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
    assert_equal 'todo', post("/api/items/#{id}/status", { status: 'todo' })['status']
    refute stored(id).key?('wake')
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
end
