# frozen_string_literal: true

require 'digest/sha2'
require 'timeout'
require_relative 'board_chat'

module Yarukoto
  module Board
    ASSETS = {
      '/' => ['board.html', 'text/html'],
      '/board.css' => ['board.css', 'text/css'],
      '/board.js' => ['board.js', 'text/javascript']
    }.freeze
    EDITABLE = %w[title area status due url cycle body].freeze
    REQUEST_TIMEOUT = 5
    MAX_PENDING = 16
    MAX_WORKERS = 8
    WRITE_LOCK = Mutex.new
    LEADS_LOCK = Mutex.new
    class Conflict < Yarukoto::Error; end

    module_function

    def item(data, body)
      keys = %w[id kind title status due url repo owner cycle last_done from wake]
      keys.to_h { |key| [key, data[key]] }.merge(
        'area' => Yarukoto.area_of(data), 'state' => Yarukoto.effective_status(data),
        'watch' => Array(data['watch']),
        'summary' => body.split(Yarukoto::NOTES_LINE, 2).first.to_s.lines.map(&:strip).find { |line| !line.empty? }
      )
    end

    # Only the editor needs the full request; the list exposes one open question line.
    def detail(data, body)
      request = body.partition(Yarukoto::NOTES_LINE).first.sub(/\A\n/, '').sub(/\n\n?\z/, '')
      row = item(data, body).merge('body' => request)
      # Sync and several local writers can change a file within the same second.
      row['revision'] = Digest::SHA256.hexdigest(JSON.generate(row.values_at('kind', *EDITABLE)))
      row
    end

    def items
      rows = Dir.glob(File.join(Yarukoto.store_dir, 'yk-*.md')).sort.filter_map do |path|
        data, body = Yarukoto.parse(File.read(path))
        data['id'] = File.basename(path, '.md')
        [data, body]
      rescue Yarukoto::Error, Psych::Exception, SystemCallError
        warn "yarukoto: warning: skipped unreadable item #{File.basename(path)}"
        nil
      end
      local = begin
        Yarukoto.my_areas
      rescue Yarukoto::Error, Psych::Exception, SystemCallError
        []
      end
      known = cached_leads if rows.any? { |data, _| local.include?(Yarukoto.handling_area(data)) &&
        Yarukoto.lead_question_task?(data) }
      numbers = begin
        Yarukoto.read_ask_numbers.last
      rescue JSON::ParserError, SystemCallError
        {}
      end
      rows.map do |data, body|
        here = local.include?(Yarukoto.handling_area(data))
        question = Yarukoto.open_question(data, body, here ? known : nil)
        row = item(data, body).merge('ask' => question && {
          'question' => question[0], 'lead' => question[1],
          'number' => here ? numbers[data['id']] : nil
        })
        row['ask_full'] = Yarukoto.open_question_full(data, body, question) if question
        unknown = Yarukoto.open_question_unknown(data, known, local)
        row['ask_unknown'] = unknown if unknown
        row
      end
    end

    def cached_leads
      LEADS_LOCK.synchronize do
        age = @leads_at ? Process.clock_gettime(Process::CLOCK_MONOTONIC) - @leads_at : Float::INFINITY
        if age > 15 && !@leads_thread
          @leads_thread = Thread.new do
            value = begin
              Yarukoto.leads
            rescue StandardError
              nil
            end
            LEADS_LOCK.synchronize do
              @leads_value = value
              @leads_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
              @leads_thread = nil
              @leads_ready.broadcast
            end
          end
        end
        @leads_ready ||= ConditionVariable.new
        if age > 90
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 3
          while @leads_thread && (remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)) > 0
            @leads_ready.wait(LEADS_LOCK, remaining)
          end
          return nil if @leads_thread
        end
        @leads_value
      end
    end

    def fields(data, allowed)
      values = data.to_h do |key, value|
        raise Yarukoto::Error, "unknown field: #{key}" unless allowed.include?(key)
        raise Yarukoto::Error, "#{key} must be a string" unless value.is_a?(String)

        [key, key == 'body' ? value : value.strip]
      end
      raise Yarukoto::Error, '題名を入力してください。' if values['title'] == ''
      if values['body']&.strip&.match?(Yarukoto::NOTES_LINE)
        raise Yarukoto::Error, '「## やりとり」は記録用の見出しのため、本文には使えません。'
      end
      due = values['due']
      raise Date::Error if !due.to_s.empty? && Date.iso8601(due).iso8601 != due

      Yarukoto.watch_url(values['url']) unless values['url'].to_s.empty?
      values
    rescue Date::Error
      raise Yarukoto::Error, '期日を確認してください。'
    end

    def edit(id, data)
      revision = data['revision']
      changes = fields(data.except('revision'), EDITABLE)
      raise Yarukoto::Error, 'revision and changes required' unless revision.is_a?(String) && !changes.empty?

      request = changes.delete('body')
      pairs = changes.map { |key, value| "#{key}=#{value}" }
      result = Yarukoto.set([id, *pairs], out: nil) do |current, body|
        if detail(current, body)['revision'] != revision
          raise Conflict, '編集中にほかの変更がありました。最新の内容を確認してください。'
        end
        if changes.key?('cycle') && (current['kind'] != 'habit' || changes['cycle'].empty?)
          raise Yarukoto::Error, '習慣の繰り返しを確認してください。'
        end
        if current['kind'] == 'habit' && changes['status'] == 'done'
          raise Yarukoto::Error, '習慣の完了は一覧から記録してください。'
        end
        next body unless request

        _, heading, notes = body.partition(Yarukoto::NOTES_LINE)
        heading.empty? ? Yarukoto.compose_body(request) : Yarukoto.compose_body(request, heading + notes)
      end
      detail(*result)
    end

    def add(data)
      data = fields(data, EDITABLE + ['kind'])
      status = data.fetch('status', 'todo')
      raise Yarukoto::Error, 'invalid initial status' unless %w[todo doing waiting proposed].include?(status)

      args = ['--from', 'asonas']
      %w[kind area due url cycle].each do |key|
        next if key == 'area' && data[key] == Yarukoto::UNSORTED

        args.concat(["--#{key}", data[key]]) if data[key] && !data[key].empty?
      end
      id = Yarukoto.add(args + ['--', data.fetch('title', '')], body: data['body'], out: nil)
      created, = Yarukoto.load(id)
      # Agents keep the proposal produced by add, regardless of the requested status.
      if created['from'] != 'agent' && created['status'] != status
        Yarukoto.set([id, "status=#{status}"], out: nil)
      end
      item(*Yarukoto.load(id))
    end

    # Hash the HTML we actually serve, even if a checkout replaces it mid-request.
    def asset_revision(html = nil)
      revision = Digest::SHA256.new
      ASSETS.each do |path, (file, _)|
        contents = path == '/' && html ? html : File.binread(File.join(__dir__, file))
        return if contents.empty?

        revision << Digest::SHA256.digest(contents)
      end
      revision.hexdigest
    rescue SystemCallError
      # A checkout can briefly remove an asset. Try again on the next poll.
      nil
    end

    def route(method, path, data)
      if method == 'GET' && ASSETS.key?(path)
        file, type = ASSETS.fetch(path)
        source = File.read(File.join(__dir__, file))
        source.sub!('{{asset_revision}}', asset_revision(source).to_s) if path == '/'
        return [200, "#{type}; charset=utf-8", source]
      end
      if method == 'GET' && path == '/api/items'
        return [200, 'application/json', { today: Yarukoto.today.iso8601, items: items, asset_revision: asset_revision }]
      end

      member = %r{\A/api/items/([^/]+)\z}.match(path)
      return [200, 'application/json', detail(*Yarukoto.load(member[1]))] if method == 'GET' && member

      chat = %r{\A/api/items/([^/]+)/chat(/note)?\z}.match(path)
      if chat
        id, note = chat.captures
        return [200, 'application/json', BoardChat.show(id)] if method == 'GET' && !note
        return [200, 'application/json', BoardChat.send_message(id, data['message'])] if method == 'POST' && !note
        if method == 'POST'
          return [200, 'application/json', WRITE_LOCK.synchronize { BoardChat.record(id, data['text']) }]
        end
      end

      if method == 'POST'
        # Keep multi-step writes together. Readers see atomically replaced Markdown files.
        result = WRITE_LOCK.synchronize do
          Yarukoto.source('asonas')
          if path == '/api/items'
            add(data)
          elsif member
            edit(member[1], data)
          elsif (match = %r{\A/api/items/([^/]+)/(status|done)\z}.match(path))
            id, action = match.captures
            current, = Yarukoto.load(id)
            if action == 'done' || (data['status'] == 'done' && current['kind'] == 'habit')
              # done itself predates proposal protection; preserve set's acceptance rule here.
              if current['status'] == 'proposed' && Yarukoto.agent_env? && !Yarukoto.in_parent_terminal?
                raise Yarukoto::Error, 'agents cannot accept proposals; asonas or oyakata does'
              end
              Yarukoto.done([id], out: nil)
            else
              raise Yarukoto::Error, 'status must be a string' unless data['status'].is_a?(String)

              Yarukoto.set([id, "status=#{data['status']}"], out: nil)
            end
            item(*Yarukoto.load(id))
          end
        end
        return [200, 'application/json', result] if result
      end
      [404, 'application/json', { error: 'not found' }]
    end

    def request(client, port)
      headers = {}
      size = 0
      line = client.gets(8193)
      raise Yarukoto::Error, 'invalid request line' unless line && line.bytesize <= 8192 && line.end_with?("\r\n")

      method, path, version = line.strip.split(' ')
      raise Yarukoto::Error, 'invalid HTTP version' unless version == 'HTTP/1.1'

      loop do
        line = client.gets(8193)
        size += line.to_s.bytesize
        raise Yarukoto::Error, 'invalid or oversized headers' unless line && size <= 16_384 && line.end_with?("\r\n")
        break if line == "\r\n"

        key, value = line.chomp.split(':', 2)
        raise Yarukoto::Error, 'invalid or duplicate header' unless value && !headers.key?(key.downcase)

        headers[key.downcase] = value.strip
      end
      hosts = ["127.0.0.1:#{port}", "localhost:#{port}"]
      return [403, 'application/json', { error: 'forbidden host' }] unless hosts.include?(headers['host'])
      if method == 'POST'
        return [403, 'application/json', { error: 'forbidden origin' }] if headers['origin'] && !hosts.map { |host| "http://#{host}" }.include?(headers['origin'])
        return [415, 'application/json', { error: 'application/json required' }] unless headers['content-type'].to_s.split(';').first.to_s.strip.downcase == 'application/json'
      end
      raise Yarukoto::Error, 'transfer encoding is unsupported' if headers['transfer-encoding']

      length = headers.fetch('content-length', '0')
      raise Yarukoto::Error, 'invalid body length' unless /\A\d+\z/.match?(length) && length.to_i <= 65_536

      body = length.to_i.zero? ? '' : client.read(length.to_i)
      raise Yarukoto::Error, 'incomplete body' unless body && body.bytesize == length.to_i

      data = method == 'POST' && !body.empty? ? JSON.parse(body) : {}
      raise Yarukoto::Error, 'JSON object required' unless data.is_a?(Hash)

      -> { route(method, path, data) }
    end

    def respond(client, response)
      code, type, body = response
      body = JSON.generate(body) unless body.is_a?(String)
      reason = { 200 => 'OK', 400 => 'Bad Request', 403 => 'Forbidden', 404 => 'Not Found', 409 => 'Conflict', 415 => 'Unsupported Media Type' }.fetch(code)
      client.write("HTTP/1.1 #{code} #{reason}\r\nContent-Type: #{type}\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\n\r\n#{body}")
    end

    def plist
      escape = ->(s) { s.gsub('&', '&amp;').gsub('<', '&lt;').gsub('>', '&gt;') }
      home = escape.call(Dir.home)
      <<~XML
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>Label</key><string>as.asonas.yarukoto-board</string>
        <key>ProgramArguments</key><array><string>#{home}/.local/bin/yarukoto</string><string>board</string></array>
        <key>RunAtLoad</key><true/>
        <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
        <key>EnvironmentVariables</key><dict>
        <key>PATH</key><string>#{home}/.local/share/mise/shims:#{home}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
        <key>LANG</key><string>ja_JP.UTF-8</string><key>RUBYOPT</key><string>-EUTF-8</string></dict>
        <key>WorkingDirectory</key><string>#{home}</string>
        <key>StandardOutPath</key><string>#{home}/Library/Logs/yarukoto-board/launchd.log</string>
        <key>StandardErrorPath</key><string>#{home}/Library/Logs/yarukoto-board/launchd.log</string>
        </dict></plist>
      XML
    end

    def serve(client, port, remaining)
      response = begin
        handler = Timeout.timeout(remaining) { request(client, port) }
        handler.respond_to?(:call) ? handler.call : handler
      rescue Conflict => e
        [409, 'application/json', { error: e.message }]
      rescue Psych::Exception, SystemCallError
        [400, 'application/json', { error: '項目の読み書きに失敗しました。ファイルを確認してください。' }]
      rescue Yarukoto::Error, OptionParser::ParseError, Date::Error, JSON::ParserError, Timeout::Error, EncodingError => e
        [400, 'application/json', { error: e.message }]
      end
      Timeout.timeout(REQUEST_TIMEOUT) { respond(client, response) }
    rescue SystemCallError, IOError, Timeout::Error
      # A disconnected browser must not stop the accept loop.
    ensure
      client.close
    end

    def run(argv)
      port = 4848
      print_plist = false
      rest = OptionParser.new do |o|
        o.on('--port N', Integer) { |value| port = value }
        o.on('--plist') { print_plist = true }
      end.parse(argv)
      return puts(plist) if print_plist

      raise Yarukoto::Error, 'board takes only --port 0..65535' unless rest.empty? && (0..65_535).cover?(port)

      begin
        server = TCPServer.new('127.0.0.1', port)
      rescue Errno::EADDRINUSE
        warn "yarukoto board: port #{port} is already in use; not starting"
        return
      end
      port = server.addr[1]
      stopping = false
      previous = %w[INT TERM].to_h { |signal| [signal, Signal.trap(signal) { stopping = true }] }
      puts "yarukoto board: http://127.0.0.1:#{port}/"
      $stdout.flush
      # Browser preconnections don't need a worker until their first byte arrives.
      pending = {}
      workers = []
      until stopping
        workers.keep_if(&:alive?)
        if workers.size >= MAX_WORKERS
          workers.first.join(0.05)
          next
        end
        ready = IO.select([server, *pending.keys], nil, nil, 0.2)&.first || []
        pending.delete_if do |client, deadline|
          remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
          if remaining <= 0
            client.close
          elsif ready.include?(client) && workers.size < MAX_WORKERS
            workers << Thread.new(client, remaining) { |socket, timeout| serve(socket, port, timeout) }
          else
            next false
          end
          true
        end
        next unless ready.include?(server)

        client = server.accept_nonblock(exception: false)
        next if client == :wait_readable

        pending.shift.first.close if pending.size >= MAX_PENDING
        pending[client] = Process.clock_gettime(Process::CLOCK_MONOTONIC) + REQUEST_TIMEOUT
      end
    ensure
      pending&.each_key(&:close)
      server&.close unless server&.closed?
      workers&.each(&:join)
      previous&.each { |signal, handler| Signal.trap(signal, handler) }
    end
  end
end
