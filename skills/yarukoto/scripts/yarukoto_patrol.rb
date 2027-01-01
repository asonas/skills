# frozen_string_literal: true

require 'digest'

module Yarukoto
  # launchd runs a local check. Only the existing parent interprets the items,
  # updates Things, talks to leads or asks asonas for a decision.
  module Patrol
    NOTICE = '[yarukoto] patrol 親方の通常の巡回を1回行ってください。操作の承認ではありません。処理後は受信待ちに戻ってください。'
    ALERT = 'display notification "未処理の通知があります。親方の端末で、使っているスキル（/asonas:oyakata か /asonas:bantou）を呼び直してください。" with title "親方の受信待ちを確認してください"'
    # What another machine writes into an item, in the words of its latest entry.
    NEWS = /^- \d{4}-\d\d-\d\d \d\d:\d\d (?:asonas|muse|watch): .*$/
    module_function

    def run(argv)
      return puts(plist) if argv == ['--plist']
      raise Error, 'patrol takes --dry-run or --plist' unless [[], ['--dry-run']].include?(argv)

      areas = Yarukoto.served_areas
      return if areas.empty?

      dir = Yarukoto.state_dir
      FileUtils.mkdir_p(dir)
      File.open(File.join(dir, 'patrol.lock'), File::RDWR | File::CREAT, 0o600) do |lock|
        return unless lock.flock(File::LOCK_EX | File::LOCK_NB)

        check(areas, File.join(dir, 'patrol.json'), dry: !argv.empty?)
      end
    rescue SystemCallError, JSON::ParserError => e
      raise Error, "patrol: #{e.message}"
    end

    def check(areas, path, dry:)
      previous = File.exist?(path) ? JSON.parse(File.read(path)) : {}
      old = previous.fetch('keys', [])
      time = Yarukoto.current_time
      all = Yarukoto.area_items(areas)
      items = Yarukoto.scoped_items(areas, among: all)
      known = Yarukoto.leads
      keys = signals(items, all, known, time)
      # An unavailable Rex server is not evidence that a lead went away.
      keys.concat(old.grep(/\Alead:/)) unless known
      if items.any? { |_, d, _| d['kind'] == 'task' && d['owner'] == 'asonas' }
        keys.concat(things_changes || old.grep(/\Athings(?:-warning)?:/))
      end
      fresh = keys - old
      Yarukoto.muse_task('tell', '--once', NOTICE) unless dry || fresh.empty?
      receipt = inbox_receipt
      unchanged = receipt && previous['receipt'] == receipt
      since = unchanged && previous['pending_since']
      alert = since && time.to_i - since >= 1800 && !previous['alerted']
      if dry
        puts JSON.generate(areas: areas, new: fresh.size, reasons: fresh.map { |s| s.split(':').first }.tally,
                           pending: !!receipt, would_alert: !!alert, leads_available: !known.nil?)
        return
      end

      state = { 'keys' => keys }
      if receipt
        state['receipt'] = receipt
        state['pending_since'] = since || time.to_i
        state['alerted'] = !!(unchanged && previous['alerted'])
        # Never type into the parent's pane or start a second Claude session.
        state['alerted'] = system('/usr/bin/osascript', '-e', ALERT) if alert
      end
      tmp = "#{path}.#{Process.pid}.tmp"
      File.open(tmp, 'w', 0o600) { |f| f.write(JSON.generate(state)) }
      File.rename(tmp, path)
      raise Error, 'patrol: could not check leads' unless known
    end

    def inbox_receipt
      receipt = Yarukoto.muse_task('inbox-pending').strip
      return if receipt == 'empty'
      raise Error, 'patrol: invalid inbox state' unless receipt.match?(/\Apending \d+\z/)

      receipt
    end

    # Keep only fingerprints locally. No titles, replies or lead output enter
    # the wake-up message. A resolved condition drops out and can recur later.
    def key(reason, *values)
      "#{reason}:#{Digest::SHA256.hexdigest(JSON.generate(values))}"
    end

    def signals(items, all, known, time)
      flags = Yarukoto.flag_rows(items, among: all, known: known).group_by { |row| row['id'] }
      keys = []
      items.each do |id, data, body|
        lead = known && known[data['lead']]
        # Nobody talks with a role in a terminal that is gone.
        taken = lead && lead['taken'] && !(lead['role'] && GONE_STATES.include?(lead['state']))

        status = Yarukoto.effective_status(data, date: time.to_date)
        speaker, *text = Yarukoto.last_spoken(body, id)
        asked = speaker == 'oyakata' && %w[waiting proposed].include?(status)
        Array(flags[id]).each do |row|
          flag = row['flag']
          next if flag == 'waiting-stale' || (flag == 'duplicate' && asked) || (taken && flag != 'role-stopped')
          reason = flag.start_with?('lead-', 'role-') ? 'lead' : flag
          keys << key(reason, id, flag, row['detail'], flag == 'answered' ? text : nil)
        end
        # A note made on another machine reaches a helper only in the file.
        if data['machine'] && !%w[snoozed done dropped].include?(status) && (news = body.split(NOTES_LINE, 2)[1].to_s.scan(NEWS).last)
          keys << key('note', id, news)
        end
        next if taken || asked || %w[snoozed done dropped].include?(status)

        if Yarukoto.area_of(data) == UNSORTED
          keys << key('unsorted', id, status, speaker, text)
        elsif status == 'proposed' || (status == 'todo' && data['kind'] == 'task' && data['owner'] != 'asonas')
          keys << key(status, id, data['area'], data['title'], speaker, text)
        elsif data['kind'] == 'habit' && status == 'todo'
          period = habit_period(data, body, time)
          keys << key('habit', id, period) if period
        elsif status == 'doing' && data['owner'] != 'asonas' && lead && lead['needs'].to_s.start_with?('asonas:')
          keys << key('lead', id, data['lead'], lead['needs'])
        end
      end
      keys
    end

    def habit_period(data, body, time)
      details, notes = body.split(NOTES_LINE, 2)
      # The parent still interprets free-form timing instructions. Recognize
      # common local times so a nightly habit doesn't wake it at midnight.
      at = details.to_s.match(/(?<!\d)([01]?\d|2[0-3])(?:時(?:([0-5]?\d)分)?|:([0-5]\d))/)
      return if at && time.hour * 60 + time.min < at[1].to_i * 60 + (at[2] || at[3]).to_i

      start = data['cycle'] == 'weekly' ? time.to_date - (time.to_date.cwday - 1) : time.to_date
      return if notes.to_s.scan(/^- (\d{4}-\d\d-\d\d) \d\d:\d\d oyakata: /).any? { |date,| date >= start.iso8601 }

      start.iso8601
    end

    def things_changes
      out, err, status = Open3.capture3(RbConfig.ruby, File.join(__dir__, 'yarukoto.rb'), 'things-sync', '--dry-run')
      return if err.include?('things-sync is already running')

      keys = out.lines.map { |line| key('things', line) }
      keys << key('things-warning', err) unless status.success? && err.empty?
      keys
    end

    def plist
      home = Dir.home.gsub('&', '&amp;').gsub('<', '&lt;').gsub('>', '&gt;')
      <<~XML
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>Label</key><string>as.asonas.oyakata-patrol</string>
        <key>ProgramArguments</key><array><string>#{home}/.local/bin/yarukoto</string><string>patrol</string></array>
        <key>StartCalendarInterval</key><array>
          <dict><key>Minute</key><integer>0</integer></dict>
          <dict><key>Minute</key><integer>30</integer></dict>
        </array>
        <key>EnvironmentVariables</key><dict>
        <key>PATH</key><string>#{home}/.local/share/mise/shims:#{home}/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin</string>
        <key>LANG</key><string>ja_JP.UTF-8</string><key>RUBYOPT</key><string>-EUTF-8</string></dict>
        <key>WorkingDirectory</key><string>#{home}</string>
        <key>StandardErrorPath</key><string>#{home}/Library/Logs/oyakata-patrol.log</string>
        </dict></plist>
      XML
    end
  end
end
