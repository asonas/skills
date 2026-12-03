# frozen_string_literal: true

# Pure functions for people-graph: parsing the stream-json of headless
# `claude -p` passes, building the graph of coworkers, teams and recurring
# meetings, and writing one Obsidian note per node. Nothing here talks to
# the network or to Claude; the CLI in `people-graph` does that.
require 'date'
require 'digest'
require 'fileutils'
require 'json'
require 'set'
require 'time'
require 'yaml'

module PeopleGraph
  DEFAULTS = {
    'past_days' => 30,
    'future_days' => 30,
    'max_attendees' => 50,
    'max_member_pages' => 5,
    'esa_members_ttl_days' => 7,
    'profile_ttl_days' => 30,
    'profile_limit' => 60,
    'record_limit' => 10
  }.freeze
  # Values that depend on the workplace or the Vault have no default, so a
  # missing one stops the run instead of writing to a guessed place.
  REQUIRED = {
    'domain' => String, 'subdir' => String, 'hub' => String, 'esa_team' => String,
    'slack_channel_prefixes' => Array, 'meet_notes_dir' => String, 'kikimimi_dir' => String
  }.freeze
  START = '<!-- people-graph:start -->'
  FINISH = '<!-- people-graph:end -->'
  CJK = /[\p{Han}\p{Hiragana}\p{Katakana}]/
  KINDS = { person: 'people', team: 'teams', meeting: 'meetings' }.freeze
  KEY_FIELD = { person: 'email', team: 'team_path', meeting: 'series_id' }.freeze
  MANAGED = {
    person: %w[type name email aliases slack_id slack_name slack_icon image department department_history teams one_on_one
               meetings_past meetings_upcoming slack_channels slack_dm slack_group_dm self source updated],
    team: %w[type name team_path parent members source updated],
    meeting: %w[type name series_id organizer attendees my_status past_count upcoming_count source updated]
  }.freeze

  module_function

  # Required keys that are absent, empty or of the wrong type.
  def missing_config(config)
    REQUIRED.filter_map do |key, type|
      value = config[key]
      ok = value.is_a?(type) &&
           (type == Array ? value.all? { |v| v.is_a?(String) && !v.empty? } : !value.strip.empty?)
      key unless ok
    end
  end

  # ---- stream ----

  def tool_results(lines)
    uses = {}
    out = []
    lines.each do |line|
      event = line.is_a?(Hash) ? line : (JSON.parse(line) rescue nil)
      content = event.is_a?(Hash) && event['message'].is_a?(Hash) ? event['message']['content'] : nil
      next unless content.is_a?(Array)

      content.each do |c|
        next unless c.is_a?(Hash)

        if c['type'] == 'tool_use'
          uses[c['id']] = c
        elsif c['type'] == 'tool_result'
          use = uses[c['tool_use_id']]
          next if use.nil? || use['name'] == 'ToolSearch'

          out << { name: use['name'], input: use['input'] || {}, text: result_text(c['content']), error: c['is_error'] == true }
        end
      end
    end
    out
  end

  def blocks_text(content)
    return content.map { |x| x.is_a?(Hash) ? x['text'].to_s : x.to_s }.join if content.is_a?(Array)

    content.to_s
  end

  # Large tool outputs come back as a pointer to a file Claude Code saved.
  def result_text(content)
    text = blocks_text(content)
    return text if parse_json(text)

    path = text[%r{saved to (/[^\s"'`)\]]+)}, 1].to_s.sub(/[.,;:]+\z/, '')
    return text unless File.file?(path)

    saved = File.read(path)
    data = parse_json(saved)
    data.is_a?(Array) && data.all? { |x| x.is_a?(Hash) && x.key?('text') } ? blocks_text(data) : saved
  end

  def parse_json(text)
    JSON.parse(text)
  rescue JSON::ParserError, TypeError
    nil
  end

  def run_summary(lines)
    result = lines.reverse_each.lazy.map { |l| l.is_a?(Hash) ? l : (JSON.parse(l) rescue nil) }
                  .find { |e| e.is_a?(Hash) && e['type'] == 'result' }
    return { cost_usd: nil, duration_ms: nil, is_error: nil } unless result

    { cost_usd: result['total_cost_usd'], duration_ms: result['duration_ms'], is_error: result['is_error'] }
  end

  def calls(results, tool)
    results.select { |r| r[:name].to_s.end_with?("__#{tool}") }
  end

  # The Slack connector returns JSON whose string fields hold Markdown-like text.
  def slack_text(text, *keys)
    data = parse_json(text)
    return text unless data.is_a?(Hash)

    keys.map { |k| data[k].to_s }.join("\n")
  end

  def fields(text)
    text.each_line.with_object({}) do |line, h|
      h[Regexp.last_match(1)] ||= Regexp.last_match(2).strip if line.chomp =~ /\A(?:- \*\*)?([A-Za-z][A-Za-z ]*?)(?::\*\*|:)\s?(.*)\z/
    end
  end

  # ---- parsers ----

  def calendar(results)
    pages = calls(results, 'list_events')
    complete = !pages.empty?
    used_tokens = pages.map { |p| p[:input]['pageToken'] }.compact
    events = {}
    pages.each do |page|
      data = parse_json(page[:text])
      unless !page[:error] && data.is_a?(Hash) && !data.key?('error')
        complete = false
        next
      end
      token = data['nextPageToken']
      complete = false if token && !used_tokens.include?(token)
      Array(data['events']).each do |ev|
        start = ev['start'].is_a?(Hash) ? (ev['start']['dateTime'] || ev['start']['date']) : ev['start']
        events[ev['id']] = {
          'id' => ev['id'], 'recurringEventId' => ev['recurringEventId'], 'summary' => ev['summary'].to_s,
          'status' => ev['status'], 'eventType' => ev['eventType'], 'start' => start,
          'organizer' => (ev['organizer'].is_a?(Hash) ? ev['organizer']['email'] : ev['organizer']).to_s.downcase,
          'attendees' => Array(ev['attendees']).map do |a|
            { 'email' => a['email'].to_s.downcase, 'responseStatus' => a['responseStatus'], 'self' => a['self'] == true,
              'organizer' => a['organizer'] == true, 'resource' => a['resource'] == true }
          end
        }
      end
    end
    { events: events.values.sort_by { |e| [e['start'].to_s, e['id'].to_s] }, complete: complete }
  end

  def slack_channels(results)
    pages = calls(results, 'slack_list_user_channels')
    channels = {}
    total = nil
    ok = !pages.empty?
    pages.each do |page|
      text = slack_text(page[:text], 'result')
      ok = false if page[:error]
      total = [total.to_i, Regexp.last_match(2).to_i].max if text =~ /showing (\d+) of (\d+) total/
      text.split(/^### /).drop(1).each do |section|
        head, body = section.split("\n", 2)
        f = fields(body.to_s)
        next unless f['ID']

        type = case f['Type']
               when /Private/ then 'private'
               when /Group/ then 'mpim'
               when /Direct/ then 'im'
               else 'public'
               end
        name = head.strip.sub(/\A#/, '')
        channels[f['ID']] = { 'id' => f['ID'], 'name' => name, 'type' => type, 'user_id' => f['User ID'] }.compact
      end
    end
    complete = ok && !total.nil? && channels.size >= total
    { channels: channels.values, complete: complete }
  end

  def parse_members(text)
    text.split(/^## Member \d+\s*$/).drop(1).map do |chunk|
      f = fields(chunk)
      {
        'user_id' => f['User ID'], 'username' => f['Username'].to_s.sub(/\A@/, ''),
        'display_name' => f['Display Name'].to_s, 'real_name' => f['Real Name'].to_s,
        'email' => f['Email'].to_s.downcase, 'bot' => f['Bot'] == 'Yes', 'title' => f['Title'].to_s
      }
    end.select { |m| m['user_id'] }
  end

  def slack_members(results)
    out = {}
    calls(results, 'slack_list_channel_members').each do |page|
      id = page[:input]['channel_id']
      entry = (out[id] ||= { 'members' => [], 'complete' => false, 'cursors' => [] })
      text = slack_text(page[:text], 'members', 'pagination_info')
      entry['members'].concat(parse_members(text))
      entry['bad'] = true if page[:error]
      entry['last'] = text
      entry['cursors'] << page[:input]['cursor'] if page[:input]['cursor']
    end
    out.transform_values do |e|
      done = e['last'].include?('No more members available') && !e['bad']
      { 'members' => e['members'].uniq { |m| m['user_id'] }, 'complete' => done }
    end
  end

  # Search hits count only when their Email equals the searched address.
  def slack_profiles(results)
    profiles = {}
    searched = []
    calls(results, 'slack_search_users').each do |page|
      keyword = Array(page[:input]['keywords']).first.to_s.downcase
      next if page[:error] || keyword.empty?

      searched << keyword
      slack_text(page[:text], 'results').split(/^### Result/).drop(1).each do |chunk|
        f = fields(chunk)
        email = f['Email'].to_s.downcase
        next unless f['User ID'] && email.split('@').first == keyword

        icon = chunk[/Profile Pic:\s*\[[^\]]*\]\((https?:[^)\s]+)\)/, 1]
        p = (profiles[f['User ID']] ||= { 'user_id' => f['User ID'] })
        p['email'] = email
        p['icon'] = icon.to_s
        p['title'] ||= f['Title'].to_s
        p['search_name'] = f['Name'].to_s
      end
    end
    read = []
    self_id = nil
    calls(results, 'slack_read_user_profile').each do |page|
      next if page[:error]

      f = fields(slack_text(page[:text], 'result'))
      next unless f['User ID']

      read << f['User ID']
      self_id = f['User ID'] if page[:input]['user_id'].to_s.empty?
      p = (profiles[f['User ID']] ||= { 'user_id' => f['User ID'] })
      p.merge!('username' => f['Username'].to_s.sub(/\A@/, ''), 'display_name' => f['Display Name'].to_s,
               'real_name' => f['Real Name'].to_s, 'title' => f['Title'].to_s, 'bot' => f['Bot'] == 'Yes')
      p['email'] = f['Email'].to_s.downcase unless f['Email'].to_s.empty?
    end
    { profiles: profiles, searched: searched.uniq, read: read.uniq, self_id: self_id }
  end

  def esa_members(results)
    pages = calls(results, 'esa_get_team_members')
    members = {}
    complete = false
    bad = pages.empty?
    pages.each do |page|
      data = parse_json(page[:text])
      unless !page[:error] && data.is_a?(Hash) && data['members'].is_a?(Array)
        bad = true
        next
      end
      complete = true if data['next_page'].nil?
      data['members'].each do |m|
        next if m['bot']

        members[m['screen_name']] = { 'name' => m['name'].to_s, 'email' => m['email'].to_s.downcase }
      end
    end
    { members: members, complete: complete && !bad }
  end

  # ---- names ----

  ASIDE = /[(（【\[「][^()（）【】\[\]「」]*[)）】\]」]/
  NAME_TOKEN = /\A[\p{Han}\p{Hiragana}\p{Katakana}ー々〆ヵヶ・]+\z/
  ROMAJI_NAME = /\A[A-Za-z][A-Za-z .'\-]*\z/

  # Slack names often carry an aside such as "（12/10不在）" or "_12/3午前休".
  # Asides are removed before splitting on "/", so a fragment of one is
  # never taken for a name, and a candidate whose tokens are not made of
  # name characters falls through to the next source.
  def japanese_name(*candidates)
    candidates.compact.each do |c|
      text = c.to_s
      text = text.gsub(ASIDE, ' ') while text.match?(ASIDE)
      text.sub(/[(（【\[「].*\z/m, '').split('/').each do |part|
        # Some profiles put romaji and kanji in one field ("taro-yamada　山田　太郎").
        tokens = part.split(/[[:space:]]+/).select { |t| t.match?(CJK) }
        next if tokens.empty?

        tokens = tokens.map { |t| t.gsub(/\A[A-Za-z.\-]+|[A-Za-z.\-]+\z/, '') }
        return tokens.join(' ') if tokens.all? { |t| t.match?(NAME_TOKEN) }
      end
    end
    nil
  end

  def romaji_name(*candidates)
    candidates.map { |v| v.to_s.strip }.find { |v| v.match?(ROMAJI_NAME) }
  end

  def sanitize(name)
    name.to_s.gsub(%r{[\[\]#|^:/\\*?"<>]}, '').gsub(/[[:cntrl:]]/, '').gsub(/[[:space:]]+/, ' ').strip[0, 80].to_s.strip
  end

  def department(text)
    pieces = []
    text.to_s.split(/[(（]/, 2).first.to_s.split(%r{[[:space:]／/|｜_]+}).each do |token|
      until token.empty?
        piece = token[/\A[\p{Han}\p{Hiragana}\p{Katakana}ー・A-Za-z\p{Nd}]*?(?:事業本部|本部|統括部|事業部|部|グループ|Gr\.|Gr|(?<=[\p{Han}\p{Hiragana}\p{Katakana}])G|課|室|チーム|センター)/]
        return safe_department(pieces) if piece.nil? || piece.match?(/\A(?:事業本部|本部|統括部|事業部|部|グループ|Gr\.?|G|課|室|チーム|センター)\z/)

        pieces << piece
        token = token[piece.length..]
      end
    end
    safe_department(pieces)
  end

  def safe_department(pieces)
    result = pieces.join(' ')
    result.match?(/社員番号|#|@|http|:|：|\p{Nd}{4}/) ? '' : result
  end

  # ---- department history ----
  #
  # One entry per email in STATE/departments.json:
  #   {"periods" => [{"name", "first", "last"}, ...], "digest" => ..., "unknown_since" => ...}
  # The last period is the current department. Dates are the days the Slack
  # title was fetched, not transfer dates. "digest" hashes the normalized raw
  # title so that the title itself (which may hold an employee number) is
  # not kept.

  HISTORY_ITEM = /\A(\d{4}-\d{2}-\d{2})〜(\d{4}-\d{2}-\d{2})? (.+)\z/

  def normalize_text(text)
    text.to_s.unicode_normalize(:nfkc).gsub(/[[:space:]]+/, ' ').strip
  end

  def department_key(name)
    normalize_text(name).delete(' ').downcase
  end

  def title_digest(raw)
    Digest::SHA256.hexdigest(normalize_text(raw))[0, 16]
  end

  # A changed department is recorded only when the raw title changed too.
  # The same title giving a different name means the extraction rule
  # changed, so the current period is renamed instead.
  def observe_department(entry, name, raw, seen)
    entry = JSON.parse(JSON.generate(entry || {}))
    periods = (entry['periods'] ||= [])
    current = periods.last
    seen = seen.to_s
    return entry if current && seen < current['last']

    if name.to_s.empty?
      entry['unknown_since'] ||= seen if current
      return entry
    end
    digest = title_digest(raw)
    entry.delete('unknown_since')
    if current.nil?
      periods << { 'name' => name, 'first' => seen, 'last' => seen }
    elsif entry['digest'] == digest || department_key(current['name']) == department_key(name)
      current.merge!('name' => name, 'last' => seen)
    else
      periods << { 'name' => name, 'first' => seen, 'last' => seen }
    end
    entry['digest'] = digest
    entry
  end

  def history_items(entry)
    periods = Array(entry && entry['periods'])
    periods.each_with_index.map do |p, i|
      i == periods.size - 1 ? "#{p['first']}〜 #{p['name']}" : "#{p['first']}〜#{p['last']} #{p['name']}"
    end
  end

  # Rebuilds an entry from a note's department_history when the state file
  # is missing. The open period's last day is not in the note, so its first
  # day stands in for it.
  def entry_from_history(items)
    periods = Array(items).filter_map do |item|
      m = HISTORY_ITEM.match(item.to_s) or next
      { 'name' => m[3], 'first' => m[1], 'last' => m[2] || m[1] }
    end
    periods.empty? ? nil : { 'periods' => periods }
  end

  def observed_date(time, fallback)
    time.to_s.empty? ? fallback : Time.parse(time.to_s).localtime.to_date
  rescue ArgumentError
    fallback
  end

  # ---- graph ----

  def human?(email, domain)
    local, host = email.to_s.downcase.split('@', 2)
    host == domain && !local.to_s.empty? && !local.start_with?('c_')
  end

  def event_date(event)
    Date.parse(event['start'].to_s[0, 10])
  rescue ArgumentError
    nil
  end

  def series_key(event)
    id = event['recurringEventId'].to_s
    id.empty? ? nil : id.sub(/_R\d{8}(T\d{6}Z?)?\z/, '')
  end

  # Slack's title field is free text (hobbies, times channels), so teams are
  # not inferred from it. asonas lists them in the config instead:
  #   "teams": {"開発チーム": {"parent": null, "members": ["a@..."]},
  #             "チームA": {"parent": "開発チーム", "members": [...]}}
  # The team name is the key; team_path joins the parent chain with "/".
  def config_teams(config)
    defs = config['teams'] || {}
    path = lambda do |name, seen = []|
      parent = defs.dig(name, 'parent')
      parent && defs.key?(parent) && !seen.include?(parent) ? "#{path.call(parent, seen + [name])}/#{name}" : name
    end
    defs.to_h do |name, d|
      parent = d['parent'] && defs.key?(d['parent']) ? path.call(d['parent']) : nil
      [path.call(name), { 'team_path' => path.call(name), 'title' => sanitize(name), 'parent' => parent,
                          'members' => Array(d['members']).map(&:downcase).uniq.sort }]
    end
  end

  def used_events(events, self_email, config)
    domain = config['domain']
    events.filter_map do |ev|
      next if ev['status'] == 'cancelled'
      next unless ev['eventType'].nil? || ev['eventType'].to_s.casecmp?('default')

      me = Array(ev['attendees']).find { |a| a['self'] || a['email'] == self_email }
      next if me.nil? || me['responseStatus'] == 'declined'

      humans = Array(ev['attendees']).reject { |a| a['resource'] }.map { |a| a['email'] }.select { |e| human?(e, domain) }.uniq
      next if humans.size > config['max_attendees']

      date = event_date(ev)
      next unless date

      ev.merge('humans' => humans, 'date' => date, 'my_status' => me['responseStatus'])
    end
  end

  def self_email_of(snap)
    return snap[:self_email].downcase if snap[:self_email]

    Array(snap[:events]).each do |ev|
      me = Array(ev['attendees']).find { |a| a['self'] }
      return me['email'] if me
    end
    nil
  end

  # snap: {events:, channels:, members: {cid => {members:, complete:}}, profiles: {uid => p},
  #        attempted_emails: [], esa: {screen => {name, email}}, self_email:}
  def build(snap, config, today:)
    c = DEFAULTS.merge(config || {})
    today = Date.parse(today.to_s)
    self_email = self_email_of(snap)
    raise ArgumentError, 'self email is unknown' unless self_email

    used = used_events(Array(snap[:events]), self_email, c)
    profiles = snap[:profiles] || {}
    by_email = {}
    (snap[:members] || {}).each_value do |entry|
      Array(entry['members']).each do |m|
        by_email[m['email']] ||= m.merge('title_seen' => snap[:members_fetched_at]) unless m['email'].to_s.empty?
      end
    end
    profiles.each_value do |p|
      next if p['email'].to_s.empty?

      known = p.reject { |_, v| v.nil? || v == '' }
      # The fetch also dates an empty title, unless a member list supplies one.
      known['title_seen'] = p['fetched_at'] if known.key?('title') || by_email.dig(p['email'], 'title').to_s.empty?
      by_email[p['email']] = (by_email[p['email']] || {}).merge(known)
    end
    esa_by_email = (snap[:esa] || {}).values.to_h { |m| [m['email'], m] }
    attempted = Set.new(snap[:attempted_emails] || [])

    people = Hash.new { |h, k| h[k] = { 'email' => k, 'past' => 0, 'upcoming' => 0, 'one_on_one' => false, 'series' => Hash.new(0) } }
    series = {}
    used.each do |ev|
      key = series_key(ev)
      if key
        s = (series[key] ||= { 'events' => [] })
        s['events'] << ev
      end
      others = ev['humans'] - [self_email]
      others.each do |email|
        p = people[email]
        ev['date'] < today ? p['past'] += 1 : p['upcoming'] += 1
        p['one_on_one'] = true if ev['humans'].size == 2
        p['series'][key] += 1 if key
      end
    end

    channels = Array(snap[:channels])
    members = snap[:members] || {}
    member_emails = ->(cid) { Array(members.dig(cid, 'members')).reject { |m| m['bot'] }.map { |m| m['email'] } }
    channels.each do |ch|
      case ch['type']
      when 'im'
        p = profiles[ch['user_id']]
        next if p.nil? || p['bot'] || !human?(p['email'], c['domain']) || p['email'] == self_email

        people[p['email']]['slack_dm'] = true
      when 'mpim'
        next unless members.dig(ch['id'], 'complete')

        emails = member_emails.call(ch['id'])
        next unless emails.include?(self_email)

        (emails - [self_email]).select { |e| human?(e, c['domain']) }.each { |e| people[e]['slack_group_dm'] = true }
      end
    end
    shared = Hash.new { |h, k| h[k] = [] }
    channels.select { |ch| %w[public private].include?(ch['type']) }.each do |ch|
      next unless members.dig(ch['id'], 'complete')

      emails = member_emails.call(ch['id'])
      next unless emails.include?(self_email)

      emails.each { |e| shared[e] << ch['name'] }
    end

    meetings = {}
    series.each do |key, s|
      evs = s['events'].sort_by { |e| [e['start'].to_s, e['id'].to_s] }
      next if evs.size < 2

      latest = evs.last
      past = evs.select { |e| e['date'] < today }
      status_from = past.last || evs.first
      meetings[key] = {
        'series_id' => key, 'title' => latest['summary'].to_s, 'organizer' => latest['organizer'].to_s,
        'attendees' => evs.flat_map { |e| e['humans'] }.uniq.sort, 'my_status' => status_from['my_status'].to_s,
        'past_count' => past.size, 'upcoming_count' => evs.size - past.size
      }
    end

    describe = lambda do |email|
      s = by_email[email] || {}
      esa = esa_by_email[email] || {}
      jp = japanese_name(s['real_name'], s['display_name'], s['search_name'], esa['name'])
      name = jp
      if name.nil? && (s.any? || esa.any? || attempted.include?(email))
        name = romaji_name(s['real_name'], esa['name']) || email.split('@').first
      end
      { 'name' => name, 'spaced' => jp, 'slack' => s }
    end

    persons = {}
    deferred = []
    ([self_email] + people.keys.sort).uniq.each do |email|
      d = describe.call(email)
      if d['name'].nil?
        deferred << email
        next
      end
      p = email == self_email ? { 'email' => email, 'self' => true } : people[email]
      s = d['slack']
      persons[email] = p.merge(
        'title' => sanitize(d['name'].gsub(/[[:space:]]+/, '')), 'spaced' => d['spaced'],
        'slack_id' => s['user_id'].to_s, 'slack_username' => s['username'].to_s,
        'slack_name' => s['display_name'].to_s.empty? ? s['username'].to_s : s['display_name'].to_s,
        'slack_icon' => s['icon'].to_s, 'department' => department(s['title']), 'title_raw' => s['title'].to_s,
        'title_seen' => observed_date(s['title_seen'], today),
        'slack_channels' => shared[email].uniq.sort, 'slack_dm' => p['slack_dm'] == true,
        'slack_group_dm' => p['slack_group_dm'] == true
      )
      persons[email]['slack_channels'] = [] if email == self_email
    end

    surnames = Hash.new(0)
    persons.each_value do |p|
      p['surname'] = p['spaced']&.include?(' ') ? p['spaced'].split(' ').first : nil
      surnames[p['surname']] += 1 if p['surname']
    end
    persons.each_value do |p|
      list = []
      list << "#{p['surname']}さん" if p['surname'] && surnames[p['surname']] == 1
      list << p['spaced'] if p['spaced'] && p['spaced'] != p['title']
      list << p['email'].split('@').first
      list << p['slack_username'] unless p['slack_username'].empty?
      list << p['slack_name'] if p['slack_name'].match?(/\A[\w.\-]+\z/)
      p['aliases'] = list.reject { |a| a == p['title'] }.uniq
    end

    teams = config_teams(c)
    persons.each_value do |p|
      p['teams'] = teams.select { |_, t| t['members'].include?(p['email']) }.keys.sort
    end

    events = Array(snap[:events]).reject { |ev| ev['status'] == 'cancelled' }.to_h { |ev| [ev['id'], ev] }
    { self: self_email, persons: persons, teams: teams, meetings: meetings, deferred: deferred.sort, config: c,
      events: events }
  end

  # ---- meeting records ----
  #
  # Records are notes other tools write into the Vault: Gemini's meeting
  # notes (meet-notes-sync) and Kikimimi transcripts. They are only read.
  # A record is linked only when its meeting is certain: the invitees a
  # Gemini note lists, or the one calendar event that its eid, or
  # Kikimimi's event and event_start, points to. Kikimimi also holds
  # interviews from before joining, which match no work event and stay
  # unlinked.

  def read_records(vault, config)
    c = DEFAULTS.merge(config || {})
    return [] unless vault && File.directory?(vault)

    notes = lambda do |dir|
      Dir.glob(File.join(vault, dir, '*.md')).sort.map do |file|
        raw, body = split_note(File.read(file))
        [file.delete_prefix("#{vault}/").delete_suffix('.md'), frontmatter_values(raw), body.to_s]
      end
    end
    meets = notes.call(c['meet_notes_dir']).filter_map do |path, fm, body|
      next unless fm['type'] == 'meet-notes'

      invited = body.each_line.find { |l| l.lstrip.start_with?('招待済み') }.to_s
      eid = body[%r{calendar\.google\.com/calendar/event\?eid=([A-Za-z0-9_\-+/=%]+)}, 1]
      { 'kind' => 'meet', 'path' => path, 'title' => fm['meeting'].to_s,
        'when' => fm['date'].to_s.empty? ? '' : "#{fm['date']}T#{fm['start']}", 'event_id' => eid_event_id(eid),
        'emails' => invited.scan(/\]\(mailto:([^)\s]+)\)/).flatten.map(&:downcase).uniq.sort,
        'kikimimi' => Array(fm['kikimimi']).filter_map { |l| l.to_s[/\A\[\[([^\]|#]+)/, 1]&.strip } }
    end
    kikimimi = notes.call(c['kikimimi_dir']).filter_map do |path, fm, _|
      next unless fm['source'] == 'kikimimi'

      { 'kind' => 'kikimimi', 'path' => path, 'title' => (fm['event'] || fm['title']).to_s,
        'when' => clock(fm['started']), 'event' => fm['event'].to_s, 'event_start' => clock(fm['event_start']) }
    end
    meets + kikimimi
  end

  # The eid is base64 of "<event id> <calendar address>" without padding.
  def eid_event_id(eid)
    return nil if eid.to_s.empty?

    s = eid.to_s.gsub('%3D', '=').delete('=').tr('-_', '+/')
    id = (s + ('=' * ((4 - (s.size % 4)) % 4))).unpack1('m').force_encoding('UTF-8').scrub.split(' ').first.to_s
    id.match?(/\A[A-Za-z0-9_]+\z/) ? id : nil
  end

  # ISO 8601 with the offset written in the source, or '' when unparsable.
  def clock(value)
    return '' if value.to_s.empty?

    (value.is_a?(Time) ? value : Time.iso8601(value.to_s)).iso8601
  rescue ArgumentError
    ''
  end

  def event_humans(ev, domain)
    Array(ev['attendees']).reject { |a| a['resource'] }.map { |a| a['email'].to_s.downcase }
                          .select { |e| human?(e, domain) }.uniq.sort
  end

  def instance_series(id)
    id.to_s.match?(/_\d{8}(T\d{6}Z?)?\z/) ? id.sub(/_\d{8}(T\d{6}Z?)?\z/, '') : nil
  end

  def kikimimi_candidates(record, events)
    return [] if record['event'].empty? || record['event_start'].empty?

    want = normalize_text(record['event'])
    at = Time.iso8601(record['event_start'])
    events.values.select do |ev|
      ev['start'].to_s.include?('T') && normalize_text(ev['summary']) == want && !clock(ev['start']).empty? &&
        Time.iso8601(clock(ev['start'])) == at
    end
  end

  # Resolves every record to the calendar event it belongs to. cache is
  # STATE/records.json from the last run: the snapshot covers only the
  # last 30 days, so a match found once is kept while the record's own
  # keys (eid, or event and event_start) stay the same.
  def resolve_records(records, events, cache, domain)
    from_event = lambda do |ev|
      { 'event_id' => ev['id'], 'series' => series_key(ev), 'title' => ev['summary'].to_s,
        'when' => clock(ev['start']), 'emails' => event_humans(ev, domain) }
    end
    new_cache = {}
    resolved = {}
    records.each do |r|
      sig = r['kind'] == 'meet' ? "eid:#{r['event_id']}" : "event:#{normalize_text(r['event'])}|#{r['event_start']}"
      cached = cache[r['path']] if cache[r['path']].is_a?(Hash) && cache[r['path']]['sig'] == sig
      match = nil
      reason = nil
      if r['kind'] == 'meet'
        ev = events[r['event_id']] if r['event_id']
        match = ev ? from_event.call(ev) : cached&.except('sig')
      else
        found = kikimimi_candidates(r, events)
        if found.size == 1
          match = from_event.call(found.first)
        elsif found.size > 1
          reason = 'ambiguous'
        elsif cached
          match = cached.except('sig')
        else
          reason = r['event'].empty? || r['event_start'].empty? ? 'no_event' : 'no_calendar_match'
        end
      end
      new_cache[r['path']] = match.merge('sig' => sig) if match
      resolved[r['path']] = { 'record' => r, 'match' => match, 'reason' => reason }
    end
    [resolved, new_cache]
  end

  # Groups records into meeting occurrences and attaches them to the
  # people and recurring meetings of the graph. Sets graph[:records]
  # (the cache to save) and graph[:record_stats].
  def link_records(graph, records, cache)
    domain = graph[:config]['domain']
    resolved, new_cache = resolve_records(records, graph[:events] || {}, cache || {}, domain)
    kiki_by_name = resolved.values.select { |x| x['record']['kind'] == 'kikimimi' }
                           .to_h { |x| [File.basename(x['record']['path']), x] }
    refs = Hash.new { |h, k| h[k] = [] }
    resolved.each_value do |x|
      next unless x['record']['kind'] == 'meet'

      x['record']['kikimimi'].each { |name| refs[kiki_by_name[name]['record']['path']] << x if kiki_by_name[name] }
    end

    occurrences = {}
    unlinked = Hash.new { |h, k| h[k] = [] }
    resolved.each do |path, x|
      r = x['record']
      own = x['match']
      emails = r['kind'] == 'meet' ? r['emails'].dup : []
      group = nil
      base = own
      if r['kind'] == 'kikimimi' && !refs[path].empty?
        ids = (refs[path].map { |m| m['match']&.dig('event_id') || m['record']['event_id'] } + [own&.dig('event_id')]).compact.uniq
        if refs[path].size > 1 || ids.size > 1
          unlinked['conflict'] << path
          next
        end
        meet = refs[path].first
        emails |= meet['record']['emails']
        base ||= meet['match']
        group = meet['match']&.dig('event_id') || meet['record']['event_id'] || meet['record']['path']
        x['reason'] = nil
      end
      if x['reason']
        unlinked[x['reason']] << path
        next
      end
      emails |= base['emails'] if base
      event_id = base&.dig('event_id') || (r['kind'] == 'meet' ? r['event_id'] : nil)
      group ||= event_id || path
      occ = (occurrences[group] ||= { 'key' => group, 'title' => '', 'when' => '', 'records' => [], 'emails' => [], 'series' => nil })
      occ['title'] = base['title'] if base && !base['title'].to_s.empty?
      occ['title'] = r['title'] if occ['title'].empty?
      occ['when'] = base['when'] if base && !base['when'].to_s.empty?
      occ['when'] = r['when'] if occ['when'].empty?
      occ['series'] ||= base&.dig('series') || instance_series(event_id)
      occ['emails'] |= emails
      occ['records'] << r
    end

    graph[:persons].each_value { |p| p['records'] = [] }
    graph[:meetings].each_value { |m| m['records'] = [] }
    linked = 0
    occurrences.each_value do |occ|
      people = occ['emails'].select { |e| graph[:persons].key?(e) }
      meeting = graph[:meetings][occ['series']]
      if people.empty? && meeting.nil?
        occ['records'].each { |r| unlinked['no_note'] << r['path'] }
        next
      end
      linked += occ['records'].size
      people.each { |e| graph[:persons][e]['records'] << occ }
      meeting['records'] << occ if meeting
    end
    order = ->(list) { list.sort_by { |o| [o['when'], o['key']] }.reverse }
    graph[:persons].each_value { |p| p['records'] = order.call(p['records']) }
    graph[:meetings].each_value { |m| m['records'] = order.call(m['records']) }
    graph[:records] = new_cache
    graph[:record_stats] = { linked: linked, unlinked: unlinked.transform_values(&:sort) }
  end

  def record_lines(list, limit)
    return [] if list.to_a.empty?

    shown = list.first(limit)
    head = shown.size < list.size ? "新しい順。直近 #{shown.size} 件、全 #{list.size} 件" : "新しい順。全 #{list.size} 件"
    ["- 会議の記録（#{head}）:"] + shown.map do |occ|
      kiki = occ['records'].count { |r| r['kind'] == 'kikimimi' }
      links = occ['records'].sort_by { |r| [r['kind'] == 'meet' ? 0 : 1, r['when'], r['path']] }.map do |r|
        label = r['kind'] == 'meet' ? 'Gemini のメモ' : '文字起こし'
        label += " #{r['when'][11, 5]}" if r['kind'] == 'kikimimi' && kiki > 1 && !r['when'].empty?
        "[[#{r['path']}|#{label}]]"
      end
      title = occ['title'].gsub(/[\[\]|]/, '').gsub(/[[:space:]]+/, ' ').strip
      head = [occ['when'][0, 10], occ['when'][11, 5], title].compact.reject(&:empty?).join(' ')
      "  - #{head}: #{links.join(', ')}"
    end
  end

  # ---- notes ----

  def split_note(text)
    return [nil, text] unless text.start_with?("---\n")

    close = text.index(/^---\s*$/, 4)
    return [nil, text] unless close

    after = text.index("\n", close)
    [text[4...close], after ? text[(after + 1)..] : '']
  end

  def frontmatter_blocks(raw)
    blocks = []
    raw.to_s.each_line do |line|
      if line =~ /\A([^\s#-][^:]*):/
        blocks << [Regexp.last_match(1).strip, +line]
      elsif blocks.any?
        blocks.last[1] << line
      end
    end
    blocks
  end

  def frontmatter_values(raw)
    data = YAML.safe_load(raw.to_s, permitted_classes: [Date, Time], aliases: false)
    data.is_a?(Hash) ? data : {}
  rescue Psych::Exception
    {}
  end

  def yaml_value(value)
    case value
    when Array then "[#{value.map { |v| yaml_value(v) }.join(', ')}]"
    when true, false, Integer then value.to_s
    when Date then value.iso8601
    when nil then '""'
    else JSON.generate(value.to_s)
    end
  end

  def render(kind, fm, lines, existing)
    old_raw, old_body = existing ? split_note(existing) : [nil, nil]
    managed = MANAGED.fetch(kind)
    head = managed.filter_map do |key|
      next if key == 'self' && fm['self'] != true

      "#{key}: #{yaml_value(fm[key])}\n" if fm.key?(key)
    end
    kept = frontmatter_blocks(old_raw).reject { |key, _| managed.include?(key) }.map(&:last)
    block = "#{START}\n#{lines.join("\n")}\n#{FINISH}"
    body = if old_body.nil?
             "\n#{block}\n\n## メモ\n"
           elsif (s = old_body.index(START)) && (f = old_body.index(FINISH, s))
             old_body[0...s] + block + old_body[(f + FINISH.size)..]
           else
             "\n#{block}\n#{old_body}"
           end
    "---\n#{head.join}#{kept.join}---\n#{body}"
  end

  def existing_notes(root, subdir)
    KINDS.to_h do |kind, dir|
      found = {}
      Dir.glob(File.join(root, subdir, dir, '*.md')).sort.each do |path|
        raw, = split_note(File.read(path))
        key = frontmatter_values(raw)[KEY_FIELD[kind]]
        found[key.to_s] ||= path if key && frontmatter_values(raw)['source'] == 'people-graph'
      end
      [kind, found]
    end
  end

  def assign_names(graph, existing, vault_basenames)
    taken = Set.new(vault_basenames.map { |b| b.to_s.downcase })
    existing.each_value { |m| m.each_value { |path| taken << File.basename(path, '.md').downcase } }
    names = KINDS.keys.to_h { |k| [k, {}] }
    hub = graph[:config]['hub']
    nodes = {
      person: graph[:persons].sort_by { |k, _| [k == graph[:self] ? 0 : 1, k] }
                             .map { |k, p| [k, p['title'], p['email'].split('@').first] },
      team: graph[:teams].sort.map { |k, t| [k, t['title'], t['parent'] ? t['parent'].split('/').last : hub] },
      meeting: graph[:meetings].sort.map { |k, m| [k, sanitize(m['title']), m['organizer'].split('@').first] }
    }
    nodes.each do |kind, list|
      list.each do |key, _, _|
        names[kind][key] = File.basename(existing[kind][key], '.md') if existing[kind][key]
      end
    end
    nodes.each do |kind, list|
      list.each do |key, title, qualifier|
        next if names[kind][key]

        title = key.to_s if title.to_s.empty?
        name = taken.include?(title.downcase) ? sanitize("#{title} (#{qualifier})") : title
        n = 2
        while taken.include?(name.downcase)
          name = sanitize("#{title} (#{qualifier} #{n})")
          n += 1
        end
        taken << name.downcase
        names[kind][key] = name
      end
    end
    names
  end

  def link(name)
    "[[#{name}]]"
  end

  def person_note(p, graph, names)
    c = graph[:config]
    me = names[:person][graph[:self]]
    team_names = p['teams'].map { |t| names[:team][t] }
    fm = {
      'type' => 'person', 'name' => p['title'], 'email' => p['email'], 'aliases' => p['aliases'],
      'slack_id' => p['slack_id'], 'slack_name' => p['slack_name'], 'slack_icon' => p['slack_icon'],
      'department' => p['department'], 'teams' => team_names, 'source' => 'people-graph'
    }
    fm['image'] = p['slack_icon'] unless p['slack_icon'].to_s.empty?
    entry = p['department_entry']
    history = history_items(entry)
    unless history.empty?
      fm['department'] = entry['periods'].last['name']
      fm['department_history'] = history
    end
    lines = ['## 関係（自動）']
    lines.concat(department_lines(entry, history))
    if p['self']
      fm['self'] = true
      lines << "- 所属: #{team_names.map { |t| link(t) }.join(', ')}" unless team_names.empty?
      lines << "- 会社: #{link(c['hub'])}"
      lines.concat(record_lines(p['records'], c['record_limit']))
      return [fm, lines]
    end
    fm.merge!('one_on_one' => p['one_on_one'], 'meetings_past' => p['past'], 'meetings_upcoming' => p['upcoming'],
              'slack_channels' => p['slack_channels'], 'slack_dm' => p['slack_dm'], 'slack_group_dm' => p['slack_group_dm'])
    lines << "- #{link(me)} と一緒の会議: 過去#{c['past_days']}日 #{p['past']} 回、今後#{c['future_days']}日 #{p['upcoming']} 回"
    lines << "- 1on1: #{p['one_on_one'] ? 'あり' : 'なし'}"
    lines << "- 所属: #{team_names.map { |t| link(t) }.join(', ')}" unless team_names.empty?
    regular = p['series'].select { |k, _| names[:meeting][k] }.sort_by { |k, n| [-n, names[:meeting][k]] }
    lines << "- 定例: #{regular.map { |k, n| "#{link(names[:meeting][k])}（#{n} 回）" }.join(', ')}" unless regular.empty?
    lines << "- Slack の共通チャンネル: #{p['slack_channels'].map { |ch| "##{ch}" }.join(', ')}" unless p['slack_channels'].empty?
    lines << '- Slack の DM: あり' if p['slack_dm']
    lines << '- Slack のグループ DM: あり' if p['slack_group_dm']
    lines.concat(record_lines(p['records'], c['record_limit']))
    [fm, lines]
  end

  def department_lines(entry, history)
    return [] if history.empty?

    lines = ['- 部署の記録（people-graph が Slack の所属欄を取得した日。実際の異動日ではなく、最初の日より前の所属は分からない）:']
    if entry['unknown_since']
      lines << "  - #{entry['unknown_since']} 以降、所属欄から部署名を取れていない。下の最新の部署は最後に分かったもの"
    end
    lines + history.reverse.map { |item| "  - #{item.sub(' ', ': ')}" }
  end

  def team_note(t, graph, names)
    fm = { 'type' => 'team', 'name' => t['title'], 'team_path' => t['team_path'],
           'parent' => t['parent'] ? names[:team][t['parent']] : '', 'members' => t['members'], 'source' => 'people-graph' }
    lines = ['## メンバー（自動）']
    lines << (t['parent'] ? "- 上位: #{link(names[:team][t['parent']])}" : "- 会社: #{link(graph[:config]['hub'])}")
    t['members'].filter_map { |e| names[:person][e] }.sort.each { |n| lines << "- #{link(n)}" }
    [fm, lines]
  end

  def meeting_note(m, graph, names)
    fm = { 'type' => 'meeting', 'name' => m['title'], 'series_id' => m['series_id'], 'organizer' => m['organizer'],
           'attendees' => m['attendees'], 'my_status' => m['my_status'], 'past_count' => m['past_count'],
           'upcoming_count' => m['upcoming_count'], 'source' => 'people-graph' }
    lines = ['## 参加者（自動）', "- 自分の参加状態: #{m['my_status']}", "- 回数: 過去 #{m['past_count']} 回、今後 #{m['upcoming_count']} 回"]
    m['attendees'].filter_map { |e| names[:person][e] }.sort.each { |n| lines << "- #{link(n)}" }
    lines.concat(record_lines(m['records'], graph[:config]['record_limit']))
    [fm, lines]
  end

  def write_note(path, kind, fm, lines, today)
    existing = File.exist?(path) ? File.read(path) : nil
    if existing
      old = frontmatter_values(split_note(existing).first)['updated']
      fm = fm.merge('updated' => old.is_a?(Date) ? old : (Date.parse(old.to_s) rescue today))
      return :unchanged if render(kind, fm, lines, existing) == existing
    end
    text = render(kind, fm.merge('updated' => today), lines, existing)
    FileUtils.mkdir_p(File.dirname(path))
    tmp = "#{path}.#{Process.pid}.tmp"
    File.write(tmp, text)
    File.rename(tmp, path)
    existing ? :updated : :created
  end

  # Updates each person's department entry and stores the whole map in
  # graph[:departments], which the CLI saves for the next run. Entries of
  # people not in the graph are kept as they were.
  def track_departments(graph, departments, existing_people)
    result = departments.dup
    graph[:persons].each do |email, p|
      entry = result[email]
      if entry.nil? && existing_people[email]
        raw, = split_note(File.read(existing_people[email]))
        entry = entry_from_history(frontmatter_values(raw)['department_history'])
      end
      entry = observe_department(entry, p['department'], p['title_raw'], p['title_seen'])
      result[email] = entry unless entry['periods'].empty?
      p['department_entry'] = entry
    end
    graph[:departments] = result
  end

  def sync(graph, root:, vault_basenames:, today:, departments: {}, records: [], record_cache: {})
    today = Date.parse(today.to_s)
    subdir = graph[:config]['subdir']
    existing = existing_notes(root, subdir)
    track_departments(graph, departments || {}, existing[:person])
    link_records(graph, records || [], record_cache || {})
    names = assign_names(graph, existing, vault_basenames)
    stats = KINDS.keys.to_h { |k| [k, Hash.new(0)] }
    { person: [graph[:persons], :person_note], team: [graph[:teams], :team_note],
      meeting: [graph[:meetings], :meeting_note] }.each do |kind, (nodes, builder)|
      nodes.each do |key, node|
        path = existing[kind][key] || File.join(root, subdir, KINDS[kind], "#{names[kind][key]}.md")
        fm, lines = send(builder, node, graph, names)
        stats[kind][write_note(path, kind, fm, lines, today)] += 1
      end
      stats[kind][:untouched] = existing[kind].keys.count { |k| !nodes.key?(k) }
    end
    stats[:person][:deferred] = graph[:deferred].size
    stats
  end
end
