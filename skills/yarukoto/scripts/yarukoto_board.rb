# frozen_string_literal: true

require 'stringio'
require 'timeout'

module Yarukoto
  module Board
    module_function

    def item(data, body)
      keys = %w[id kind title status due url repo owner cycle last_done from wake]
      keys.to_h { |key| [key, data[key]] }.merge(
        'area' => Yarukoto.area_of(data), 'state' => Yarukoto.effective_status(data),
        'watch' => Array(data['watch']),
        'summary' => body.split(Yarukoto::NOTES_HEADING, 2).first.to_s.lines.map(&:strip).find { |line| !line.empty? }
      )
    end

    def items
      Dir.glob(File.join(Yarukoto.store_dir, 'yk-*.md')).sort.filter_map do |path|
        item(*Yarukoto.parse(File.read(path)))
      rescue Yarukoto::Error, Psych::Exception, SystemCallError
        warn "yarukoto: warning: skipped unreadable item #{File.basename(path)}"
        nil
      end
    end

    def quiet
      previous = $stdout
      $stdout = StringIO.new
      yield
    ensure
      $stdout = previous
    end

    def add(data)
      %w[title kind area status due url cycle].each do |key|
        raise Yarukoto::Error, "#{key} must be a string" if data.key?(key) && !data[key].is_a?(String)
      end
      status = data.fetch('status', 'todo')
      raise Yarukoto::Error, 'invalid initial status' unless %w[todo doing waiting proposed].include?(status)

      args = ['--from', 'asonas']
      %w[kind area due url cycle].each do |key|
        args.concat(["--#{key}", data[key]]) if data[key] && !data[key].empty?
      end
      id = Yarukoto.add(args + ['--', data.fetch('title', '')])
      created, = Yarukoto.load(id)
      # Agents keep the proposal produced by add, regardless of the requested status.
      if created['from'] != 'agent' && created['status'] != status
        Yarukoto.set([id, "status=#{status}"])
      end
      item(*Yarukoto.load(id))
    end

    def route(method, path, data)
      return [200, 'text/html; charset=utf-8', File.read(File.join(__dir__, 'board.html'))] if method == 'GET' && path == '/'
      return [200, 'application/json', { today: Yarukoto.today.iso8601, items: items }] if method == 'GET' && path == '/api/items'

      if method == 'POST'
        result = quiet do
          Yarukoto.source('asonas')
          if path == '/api/items'
            add(data)
          elsif (match = %r{\A/api/items/([^/]+)/(status|done)\z}.match(path))
            id, action = match.captures
            current, = Yarukoto.load(id)
            if action == 'done' || (data['status'] == 'done' && current['kind'] == 'habit')
              # done itself predates proposal protection; preserve set's acceptance rule here.
              if current['status'] == 'proposed' && Yarukoto.agent_env? && !Yarukoto.in_parent_terminal?
                raise Yarukoto::Error, 'agents cannot accept proposals; asonas or oyakata does'
              end
              Yarukoto.done([id])
            else
              raise Yarukoto::Error, 'status must be a string' unless data['status'].is_a?(String)

              Yarukoto.set([id, "status=#{data['status']}"])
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
      reason = { 200 => 'OK', 400 => 'Bad Request', 403 => 'Forbidden', 404 => 'Not Found', 415 => 'Unsupported Media Type' }.fetch(code)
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
      loop do
        break if stopping
        next unless IO.select([server], nil, nil, 0.2)

        client = server.accept_nonblock(exception: false)
        next if client == :wait_readable
        begin
          response = begin
            handler = Timeout.timeout(5) { request(client, port) }
            handler.respond_to?(:call) ? handler.call : handler
          rescue Yarukoto::Error, OptionParser::ParseError, Date::Error, JSON::ParserError, Timeout::Error, EncodingError => e
            [400, 'application/json', { error: e.message }]
          end
          respond(client, response)
        rescue SystemCallError, IOError
          # A disconnected browser must not stop the accept loop.
        ensure
          client.close
        end
      end
    ensure
      server&.close unless server&.closed?
      previous&.each { |signal, handler| Signal.trap(signal, handler) }
    end
  end
end
