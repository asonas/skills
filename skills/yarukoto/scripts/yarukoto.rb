# frozen_string_literal: true

# Keeps asonas's yarukoto items (tasks, habits, read-later) as one Markdown
# file per item, with the details in YAML frontmatter, under <vault>/yarukoto.
# Any caller may add items: asonas, Muse, other Herdr panes, agents and the
# oyakata parent session. The rules that callers must not have to remember
# (IDs, the schema, who may skip the proposal step, locking) live here.

require 'date'
require 'fileutils'
require 'json'
require 'open3'
require 'optparse'
require 'socket'
require 'time'
require 'yaml'

# Muse and other SSH callers may run without a locale, where Ruby would read
# the Japanese item files as US-ASCII and arguments as binary.
Encoding.default_external = Encoding::UTF_8
Encoding.default_internal = nil

module Yarukoto
  KINDS = %w[task habit read-later].freeze
  STATUSES = %w[proposed todo doing waiting done dropped].freeze
  CYCLES = %w[daily weekly].freeze
  SOURCES = %w[asonas muse herdr agent oyakata].freeze
  OWNERS = %w[asonas].freeze
  # Each area has its own oyakata on the machine that holds its
  # repositories. Unsorted items are sorted by the personal parent, which
  # stays awake on the home server.
  AREAS = %w[work personal].freeze
  UNSORTED = 'unsorted'
  SORTING_AREA = 'personal'
  SETTABLE = %w[title status area repo lead url cycle due owner things_id].freeze
  KEY_ORDER = %w[id kind area title status from owner terminal repo lead url cycle last_done due things_id created updated].freeze
  # yk-<date>-<time>-<machine>[-n]. Older items have no machine part.
  ID_PATTERN = /\Ayk-\d{8}-\d{6}(?:-[a-z0-9]+)*\z/
  PARENT_LABEL = 'oyakata.parent=1'
  CONFIG_FILE = 'yarukoto-config.md'
  NOTES_HEADING = '## やりとり'
  SKILL_DIR = File.expand_path('..', __dir__)

  class Error < StandardError; end

  module_function

  def store_dir
    dir = ENV['YARUKOTO_DIR'].to_s
    return dir unless dir.empty?

    resolver = File.join(SKILL_DIR, '..', 'obsidian-vault', 'scripts', 'resolve-vault.rb')
    out, err, status = Open3.capture3(RbConfig.ruby, resolver, 'asonas')
    raise Error, "cannot resolve the asonas vault: #{err.strip}" unless status.success?

    File.join(out.strip, 'yarukoto')
  end

  def state_dir
    dir = ENV['YARUKOTO_STATE'].to_s
    dir.empty? ? File.join(Dir.home, '.local/state/yarukoto') : dir
  end

  # Writers are asonas, Muse, agents and the parent loop at once, so every
  # read-modify-write holds one lock. The lock lives outside the vault so
  # Obsidian Sync never sees it.
  def locked
    FileUtils.mkdir_p(state_dir)
    File.open(File.join(state_dir, 'lock'), File::RDWR | File::CREAT, 0o600) do |f|
      f.flock(File::LOCK_EX)
      yield
    end
  end

  def now
    Time.now.iso8601
  end

  def today
    Date.today
  end

  def agent_env?
    ENV['CLAUDECODE'] == '1' || ENV.keys.any? { |k| k.start_with?('CODEX_') }
  end

  def hc(*args)
    out, _err, status = Open3.capture3('hc', *args)
    status.success? ? out : nil
  rescue SystemCallError
    nil
  end

  def terminal_labels(terminal)
    out = hc('get', terminal, '--json')
    return {} unless out

    labels = JSON.parse(out)['labels']
    labels.is_a?(Hash) ? labels : {}
  rescue JSON::ParserError
    {}
  end

  # Items reach every machine through Obsidian Sync, but locks and Herdr
  # labels stay on one machine. Two parents would pick up the same task
  # before Sync shows the other's claim, so each area's parent runs on one
  # machine, named in the store, and IDs carry the machine that created them.
  def host
    name = ENV['VAULT_HOST'].to_s
    name = Socket.gethostname.split('.').first.to_s if name.empty?
    name = name.downcase.gsub(/[^a-z0-9]+/, '-').gsub(/\A-+|-+\z/, '')
    raise Error, "cannot tell this machine's name; set VAULT_HOST" if name.empty?

    name
  end

  def config
    path = File.join(store_dir, CONFIG_FILE)
    return {} unless File.file?(path)

    parse(File.read(path)).first
  end

  # area => machine name, for the areas that have a parent.
  def parent_hosts
    hosts = config['oyakata_hosts']
    return {} unless hosts.is_a?(Hash)

    hosts.to_h { |area, name| [area.to_s, name.to_s] }.select { |area, name| AREAS.include?(area) && !name.empty? }
  end

  def my_areas
    parent_hosts.select { |_, name| name == host }.keys
  end

  def area_of(data)
    AREAS.include?(data['area']) ? data['area'] : UNSORTED
  end

  def handling_area(data)
    area = area_of(data)
    area == UNSORTED ? SORTING_AREA : area
  end

  # The repository owner decides the area when the config lists it, so
  # callers never have to know which organisations are work.
  def classify(repo)
    owner = repo.to_s.split('/').first.to_s.downcase
    owners = config['repo_owners']
    return UNSORTED if owner.empty? || !owners.is_a?(Hash)

    AREAS.find { |area| Array(owners[area]).map { |o| o.to_s.downcase }.include?(owner) } || UNSORTED
  end

  def in_parent_terminal?
    terminal = ENV['HC_TERMINAL_ID'].to_s
    !terminal.empty? && !my_areas.empty? && terminal_labels(terminal)['oyakata.parent'] == '1'
  end

  # A parent touches only the items of its own areas.
  def check_parent_handles(id, data)
    return if my_areas.include?(handling_area(data))

    raise Error, "#{id} is a #{area_of(data)} item; its parent runs on #{parent_hosts[handling_area(data)] || 'no machine yet'}"
  end

  def acting_as_parent?
    agent_env? && in_parent_terminal?
  end

  # The source is the caller's own claim, except that agents are always
  # recorded as agents, and only the terminal labelled as the parent, on the
  # parent machine, may say it is oyakata.
  def source(claimed)
    claimed = claimed&.strip
    raise Error, "unknown source: #{claimed} (#{SOURCES.join(', ')})" if claimed && !SOURCES.include?(claimed)

    if claimed == 'oyakata'
      unless in_parent_terminal?
        raise Error, 'only the oyakata parent terminal on a parent machine may record oyakata as the source'
      end

      return 'oyakata'
    end
    if agent_env?
      warn "yarukoto: recorded as agent (running inside an agent)" if claimed && claimed != 'agent'
      return 'agent'
    end
    claimed || 'asonas'
  end

  def path_for(id)
    raise Error, "invalid id: #{id}" unless ID_PATTERN.match?(id.to_s)

    File.join(store_dir, "#{id}.md")
  end

  def load(id)
    path = path_for(id)
    raise Error, "no such item: #{id}" unless File.file?(path)

    parse(File.read(path))
  end

  def parse(text)
    raise Error, 'item has no frontmatter' unless text.start_with?("---\n")

    _, front, body = text.split(/^---[ \t]*$\n?/, 3)
    # Obsidian writes unquoted dates and lists (tags) when asonas edits by hand.
    data = YAML.safe_load(front.to_s, permitted_classes: [Date, Time]) || {}
    raise Error, 'frontmatter is not a mapping' unless data.is_a?(Hash)

    values = data.transform_values do |v|
      case v
      when nil, Array, Hash then v
      when Date, Time then v.iso8601
      else v.to_s
      end
    end
    [values, body.to_s]
  end

  def render(data, body)
    blank = ->(v) { v.nil? || (v.respond_to?(:empty?) && v.empty?) }
    ordered = KEY_ORDER.filter_map { |k| [k, data[k]] unless blank.(data[k]) }.to_h
    data.each { |k, v| ordered[k] = v unless ordered.key?(k) || blank.(v) }
    "#{YAML.dump(ordered)}---\n#{body}"
  end

  def write(id, data, body)
    path = path_for(id)
    tmp = File.join(File.dirname(path), ".#{id}.md.#{Process.pid}.tmp")
    File.write(tmp, render(data, body))
    File.rename(tmp, path)
  end

  def create_file
    dir = store_dir
    FileUtils.mkdir_p(dir)
    base = "#{Time.now.strftime('yk-%Y%m%d-%H%M%S')}-#{host}"
    (1..99).each do |n|
      id = n == 1 ? base : "#{base}-#{n}"
      File.open(File.join(dir, "#{id}.md"), File::WRONLY | File::CREAT | File::EXCL) { return id }
    rescue Errno::EEXIST
      next
    end
    raise Error, "too many items created at #{base}"
  end

  # Habits are never finished; they are done for the current day or week.
  def effective_status(data)
    return data['status'] unless data['kind'] == 'habit'
    return data['status'] if %w[proposed dropped].include?(data['status'])

    last = data['last_done'] && Date.parse(data['last_done']) rescue nil
    done = last && if data['cycle'] == 'weekly'
                     last.cwyear == today.cwyear && last.cweek == today.cweek
                   else
                     last == today
                   end
    done ? 'done' : 'todo'
  end

  def nudge(event, id, data)
    return if data['from'] == 'oyakata'

    elsewhere = parent_hosts[handling_area(data)]
    if elsewhere && elsewhere != host
      return warn("yarukoto: the #{handling_area(data)} parent runs on #{elsewhere}; it picks this up on its next round")
    end

    out = hc('ls', '--json', '--label', PARENT_LABEL)
    return warn('yarukoto: warning: could not list the parent session; not notified') unless out

    targets = JSON.parse(out).fetch('terminals', []).map { |t| t['address'] }.compact
    return warn('yarukoto: no parent session is running; oyakata picks this up when it starts') if targets.empty?
    return warn("yarukoto: warning: #{targets.size} parent sessions with #{PARENT_LABEL}; not notified") if targets.size > 1
    return if targets.first == ENV['HC_TERMINAL_ID']

    line = "[yarukoto] #{event} #{id} kind=#{data['kind']} status=#{data['status']} from=#{data['from']}"
    warn('yarukoto: warning: hc send failed; not notified') unless hc('send', targets.first, line)
  rescue JSON::ParserError
    warn('yarukoto: warning: invalid hc ls response; not notified')
  end

  def add(argv)
    opts = { kind: 'task' }
    parser = OptionParser.new do |o|
      o.on('--kind KIND') { |v| opts[:kind] = v }
      o.on('--area AREA', 'work or personal; inferred from --repo when omitted') { |v| opts[:area] = v }
      o.on('--from SOURCE') { |v| opts[:from] = v }
      o.on('--owner OWNER') { |v| opts[:owner] = v }
      o.on('--repo REPO') { |v| opts[:repo] = v }
      o.on('--url URL') { |v| opts[:url] = v }
      o.on('--cycle CYCLE') { |v| opts[:cycle] = v }
      o.on('--due DATE') { |v| opts[:due] = v }
      o.on('--body TEXT', 'Details; - reads standard input') { |v| opts[:body] = v }
    end
    rest = parser.parse(argv)
    raise Error, 'add needs exactly one title' unless rest.size == 1 && !rest.first.strip.empty?
    raise Error, "unknown kind: #{opts[:kind]} (#{KINDS.join(', ')})" unless KINDS.include?(opts[:kind])
    raise Error, "unknown owner: #{opts[:owner]}" if opts[:owner] && !OWNERS.include?(opts[:owner])

    cycle = opts[:cycle] || (opts[:kind] == 'habit' ? 'daily' : nil)
    raise Error, "unknown cycle: #{cycle} (#{CYCLES.join(', ')})" if cycle && !CYCLES.include?(cycle)
    raise Error, '--cycle is only for habits' if cycle && opts[:kind] != 'habit'
    Date.iso8601(opts[:due]) if opts[:due]
    raise Error, "unknown area: #{opts[:area]} (#{AREAS.join(', ')})" if opts[:area] && !AREAS.include?(opts[:area])

    from = source(opts[:from])
    body = opts[:body] == '-' ? $stdin.read : opts[:body].to_s
    terminal = ENV['HC_TERMINAL_ID'].to_s
    data = {
      'kind' => opts[:kind], 'area' => opts[:area] || classify(opts[:repo]), 'title' => rest.first.strip,
      'status' => from == 'agent' ? 'proposed' : 'todo', 'from' => from,
      'owner' => opts[:owner],
      'terminal' => terminal.empty? ? nil : terminal,
      'repo' => opts[:repo], 'url' => opts[:url], 'cycle' => cycle, 'due' => opts[:due],
      'created' => now, 'updated' => now
    }
    id = nil
    locked do
      id = create_file
      data['id'] = id
      text = body.strip.empty? ? '' : "#{body.strip}\n\n"
      write(id, data, "\n#{text}#{NOTES_HEADING}\n")
    rescue StandardError
      FileUtils.rm_f(path_for(id)) if id
      raise
    end
    puts "id: #{id}", "area: #{data['area']}", "status: #{data['status']}", "path: #{path_for(id)}"
    nudge('new', id, data)
  rescue Date::Error
    raise Error, "invalid date: #{opts[:due]} (YYYY-MM-DD)"
  end

  def list(argv)
    opts = { all: false }
    OptionParser.new do |o|
      o.on('--status LIST') { |v| opts[:status] = v.split(',') }
      o.on('--kind KIND') { |v| opts[:kind] = v }
      o.on('--area LIST', 'work, personal, unsorted') { |v| opts[:area] = v.split(',') }
      o.on('--all', 'Include finished items') { opts[:all] = true }
      o.on('--json') { opts[:json] = true }
    end.parse!(argv)
    dir = store_dir
    items = Dir.glob(File.join(dir, 'yk-*.md')).sort.filter_map do |path|
      data, = parse(File.read(path))
      data.merge('state' => effective_status(data), 'area' => area_of(data))
    rescue Error, Psych::Exception
      warn "yarukoto: warning: skipped unreadable item #{File.basename(path)}"
      nil
    end
    items.select! { |d| d['kind'] == opts[:kind] } if opts[:kind]
    items.select! { |d| opts[:area].include?(d['area']) } if opts[:area]
    if opts[:status]
      items.select! { |d| opts[:status].include?(d['state']) }
    elsif !opts[:all]
      items.reject! { |d| %w[done dropped].include?(d['status']) }
    end
    if opts[:json]
      puts JSON.pretty_generate(items)
    else
      items.each { |d| puts [d['id'], d['kind'], d['state'], d['area'], d['title'], d['repo'] || d['url'] || d['cycle']].compact.join("\t") }
    end
  end

  def show(argv)
    raise Error, 'show needs one id' unless argv.size == 1

    print File.read(path_for(argv.first)) if load(argv.first)
  end

  def set(argv)
    id, *pairs = argv
    raise Error, 'set needs an id and key=value pairs' if pairs.empty?

    changes = pairs.to_h do |pair|
      key, value = pair.split('=', 2)
      raise Error, "not key=value: #{pair}" if value.nil?
      raise Error, "cannot set #{key} (#{SETTABLE.join(', ')})" unless SETTABLE.include?(key)
      raise Error, "unknown status: #{value} (#{STATUSES.join(', ')})" if key == 'status' && !STATUSES.include?(value)
      raise Error, "unknown cycle: #{value}" if key == 'cycle' && !value.empty? && !CYCLES.include?(value)
      raise Error, "unknown owner: #{value}" if key == 'owner' && !value.empty? && !OWNERS.include?(value)
      raise Error, 'title cannot be empty' if key == 'title' && value.strip.empty?
      raise Error, "unknown area: #{value} (#{AREAS.join(', ')})" if key == 'area' && !AREAS.include?(value)

      [key, value]
    end
    locked do
      data, body = load(id)
      check_parent_handles(id, data) if acting_as_parent?
      if changes['status'] && changes['status'] != 'proposed' && data['status'] == 'proposed' && agent_env? && !in_parent_terminal?
        raise Error, 'agents cannot accept proposals; asonas or oyakata does'
      end
      data.merge!(changes)
      data['updated'] = now
      write(id, data, body)
      puts "#{id}: #{changes.map { |k, v| "#{k}=#{v}" }.join(' ')}"
    end
  end

  def done(argv)
    raise Error, 'done needs one id' unless argv.size == 1

    id = argv.first
    locked do
      data, body = load(id)
      check_parent_handles(id, data) if acting_as_parent?
      if data['kind'] == 'habit'
        data['last_done'] = today.iso8601
      else
        data['status'] = 'done'
      end
      data['updated'] = now
      write(id, data, body)
      puts "#{id}: done"
    end
  end

  def note(argv)
    opts = {}
    rest = OptionParser.new { |o| o.on('--from SOURCE') { |v| opts[:from] = v } }.parse(argv)
    raise Error, 'note needs an id and one text' unless rest.size == 2 && !rest[1].strip.empty?

    id, text = rest
    from = source(opts[:from])
    data = nil
    locked do
      data, body = load(id)
      check_parent_handles(id, data) if from == 'oyakata'
      body = "#{body.chomp}\n\n#{NOTES_HEADING}\n" unless body.include?(NOTES_HEADING)
      stamp = Time.now.strftime('%Y-%m-%d %H:%M')
      lines = text.strip.lines.map(&:chomp)
      entry = "- #{stamp} #{from}: #{lines.first}\n" + lines.drop(1).map { |l| "  #{l}\n" }.join
      data['updated'] = now
      write(id, data, "#{body.chomp}\n#{entry}")
    end
    puts "#{id}: noted"
    nudge('note', id, data.merge('from' => from))
  end

  # Without --claim, succeeds only on a parent machine (of --area when
  # given), so oyakata can check it before every round.
  def parent(argv)
    claim = false
    area = nil
    rest = OptionParser.new do |o|
      o.on('--area AREA') { |v| area = v }
      o.on('--claim', 'Make this machine the parent of --area') { claim = true }
    end.parse(argv)
    raise Error, 'parent takes only --area and --claim' unless rest.empty?
    raise Error, "unknown area: #{area} (#{AREAS.join(', ')})" if area && !AREAS.include?(area)
    raise Error, 'parent --claim needs --area' if claim && !area

    claim_area(area) if claim
    hosts = parent_hosts
    AREAS.each { |a| puts "#{a}: #{hosts[a] || '(not set)'}" }
    mine = area ? [area] & my_areas : my_areas
    puts "this machine: #{host}", "this machine runs: #{mine.empty? ? '(none)' : mine.join(', ')}"
    return unless mine.empty?

    if area ? !hosts[area] : hosts.empty?
      raise Error, "no parent machine is set#{area && " for #{area}"}; run yarukoto parent --claim --area AREA on the machine that runs oyakata"
    end
    raise Error, "this machine is not a parent; #{hosts.map { |a, h| "#{a} runs on #{h}" }.join(', ')}"
  end

  CONFIG_NOTE = <<~TEXT

    oyakata_hosts: the machine that runs oyakata for each area. Set with yarukoto parent --claim --area AREA.
    repo_owners: repository owners (GitHub user or organisation) whose items belong to each area. Edit by hand.
    things_areas: area => Things area name; defaults are work: 仕事 and personal: 個人. Edit by hand.
    Items whose area cannot be told are added as unsorted, and the personal parent sorts them.
  TEXT

  def claim_area(area)
    locked do
      cfg = config
      cfg.delete('oyakata_host')
      cfg['oyakata_hosts'] = (cfg['oyakata_hosts'].is_a?(Hash) ? cfg['oyakata_hosts'] : {}).merge(area => host)
      cfg['repo_owners'] = { 'work' => [], 'personal' => ['asonas'] } unless cfg['repo_owners'].is_a?(Hash)
      dir = store_dir
      FileUtils.mkdir_p(dir)
      tmp = File.join(dir, ".#{CONFIG_FILE}.#{Process.pid}.tmp")
      File.write(tmp, "#{YAML.dump(cfg)}---\n#{CONFIG_NOTE}")
      File.rename(tmp, File.join(dir, CONFIG_FILE))
    end
  end

  THINGS_SCRIPT = <<~'APPLESCRIPT'
    on isoDate(s)
      set d to current date
      set day of d to 1
      set year of d to (text 1 thru 4 of s) as integer
      set month of d to (text 6 thru 7 of s) as integer
      set day of d to (text 9 thru 10 of s) as integer
      set time of d to 0
      return d
    end isoDate

    on dateText(d)
      if d is missing value then return ""
      set m to "0" & ((month of d as integer) as text)
      set n to "0" & ((day of d) as text)
      return ((year of d) as text) & "-" & (text -2 thru -1 of m) & "-" & (text -2 thru -1 of n)
    end dateText

    on run argv
      set op to item 1 of argv
      tell application id "com.culturedcode.ThingsMac"
        if op is "create" then
          set areaName to item 2 of argv
          if not (exists area areaName) then make new area with properties {name:areaName}
          set t to make new to do with properties {name:item 3 of argv, notes:item 4 of argv}
          set area of t to area areaName
          if item 5 of argv is not "" then set due date of t to my isoDate(item 5 of argv)
          return id of t
        end if
        set tid to item 2 of argv
        if op is "status" then
          if not (exists to do id tid) then return "missing"
          if tid is in (id of to dos of list id "TMTrashListSource") then return "missing"
          set t to to do id tid
          set state to "open"
          if status of t is completed then set state to "completed"
          if status of t is canceled then set state to "canceled"
          return state & tab & name of t & tab & my dateText(due date of t)
        end if
        set t to to do id tid
        if op is "update" then
          set name of t to item 3 of argv
          if item 4 of argv is "" then
            set due date of t to missing value
          else
            set due date of t to my isoDate(item 4 of argv)
          end if
        else if op is "complete" then
          set status of t to completed
        else if op is "cancel" then
          set status of t to canceled
        end if
        return ""
      end tell
    end run
  APPLESCRIPT

  def things_call(op, *args)
    out, err, status = Open3.capture3('osascript', '-', op, *args, stdin_data: THINGS_SCRIPT)
    raise Error, "osascript #{op} failed: #{err.strip}" unless status.success?

    out.chomp
  rescue SystemCallError => e
    raise Error, "osascript #{op} failed: #{e.message}"
  end

  def things_sync(argv)
    dry = false
    area = nil
    rest = OptionParser.new do |o|
      o.on('--dry-run') { dry = true }
      o.on('--area AREA') { |v| area = v }
    end.parse(argv)
    raise Error, 'things-sync takes only --dry-run and --area' unless rest.empty?

    areas = area ? my_areas & [area] : my_areas
    raise Error, 'this machine runs no area requested for things-sync' if areas.empty?

    FileUtils.mkdir_p(state_dir)
    File.open(File.join(state_dir, 'things-sync.lock'), File::RDWR | File::CREAT, 0o600) do |lock|
      unless lock.flock(File::LOCK_EX | File::LOCK_NB)
        warn 'yarukoto: things-sync is already running'
        return
      end
      names = { 'work' => '仕事', 'personal' => '個人' }
      overrides = config['things_areas']
      names.merge!(overrides) if overrides.is_a?(Hash)
      failed = false
      Dir.glob(File.join(store_dir, 'yk-*.md')).sort.each do |path|
        begin
          data, body = parse(File.read(path))
        rescue Error, Psych::Exception, SystemCallError
          warn "yarukoto: warning: skipped unreadable item #{File.basename(path)}"
          next
        end
        next unless data['owner'] == 'asonas' && data['kind'] == 'task' && areas.include?(area_of(data))

        id = File.basename(path, '.md')
        begin
          sync_thing(id, data, body, names, dry)
        rescue Error, Psych::Exception, SystemCallError => e
          warn "yarukoto: warning: #{id}: #{e.message}"
          failed = true
        end
      end
      raise Error, 'things-sync failed for one or more items' if failed
    end
  end

  def sync_thing(id, data, body, names, dry)
    return if data['status'] == 'proposed'

    tid = data['things_id'].to_s
    open = %w[todo waiting doing].include?(data['status'])
    if tid.empty?
      return unless open
      return puts("#{id}: would create in Things") if dry

      notes = body.split(NOTES_HEADING, 2).first.lines.map(&:chomp).reject { |l| l.strip.empty? }.first(5).join("\n")
      notes += "\n\nobsidian://open?vault=asonas&file=yarukoto/#{id}"
      tid = things_call('create', names.fetch(area_of(data)), data['title'], notes, data['due'].to_s)
      raise Error, 'osascript create returned no id' if tid.empty?

      locked do
        current, text = load(id)
        current['things_id'] = tid
        current['updated'] = now
        write(id, current, text)
      end
      return puts("#{id}: created in Things (#{tid})")
    end

    state, title, due = things_call('status', tid).split("\t", 3)
    if state == 'missing'
      return warn("yarukoto: warning: #{id}: Things to do #{tid} not found")
    end
    if open && %w[completed canceled].include?(state)
      target = state == 'completed' ? 'done' : 'dropped'
      return puts("#{id}: would set #{target} from Things") if dry

      locked do
        current, text = load(id)
        next unless current['things_id'] == tid && current['owner'] == 'asonas' && current['kind'] == 'task' && current['area'] == data['area'] && %w[todo waiting doing].include?(current['status'])

        text = "#{text.chomp}\n\n#{NOTES_HEADING}\n" unless text.include?(NOTES_HEADING)
        message = state == 'completed' ? 'Things で完了' : 'Things で取り消し'
        current['status'] = target
        current['updated'] = now
        write(id, current, "#{text.chomp}\n- #{Time.now.strftime('%Y-%m-%d %H:%M')} asonas: #{message}\n")
      end
      puts "#{id}: #{target} from Things"
    elsif state == 'open'
      op, args = if open && (title != data['title'] || due.to_s != data['due'].to_s)
                   ['update', [tid, data['title'], data['due'].to_s]]
                 elsif data['status'] == 'done'
                   ['complete', [tid]]
                 elsif data['status'] == 'dropped'
                   ['cancel', [tid]]
                 end
      return unless op
      return puts("#{id}: would #{op} in Things") if dry

      things_call(op, *args)
      puts "#{id}: #{op} in Things"
    end
  end

  USAGE = <<~TEXT
    Usage:
      yarukoto add [--kind task|habit|read-later] [--area work|personal] [--from SOURCE]
                   [--repo R] [--url U] [--cycle daily|weekly] [--due YYYY-MM-DD]
                   [--owner asonas] [--body TEXT|-] <title>
      yarukoto ls [--kind K] [--area a1,a2] [--status s1,s2] [--all] [--json]
      yarukoto show <id>
      yarukoto set <id> key=value...      keys: #{SETTABLE.join(', ')}; key= removes
      yarukoto done <id>                  habits: done for today or this week
      yarukoto note [--from SOURCE] <id> <text>
      yarukoto parent [--area A] [--claim]  fails unless this machine runs oyakata
      yarukoto things-sync [--dry-run] [--area A]  sync owned tasks in this machine's areas

    Without --area, the area comes from the --repo owner (repo_owners in
    yarukoto-config.md); otherwise the item is unsorted and the personal
    parent sorts it.
    Sources: #{SOURCES.join(', ')}. Inside an agent the source is always agent,
    and the item starts as proposed until asonas or oyakata accepts it.
    Items live in <asonas vault>/yarukoto (YARUKOTO_DIR overrides). IDs carry
    the machine name (VAULT_HOST overrides the host name).
  TEXT

  def main(argv)
    command, *rest = argv.map { |arg| arg.dup.force_encoding(Encoding::UTF_8) }
    case command
    when 'add' then add(rest)
    when 'ls' then list(rest)
    when 'show' then show(rest)
    when 'set' then set(rest)
    when 'done' then done(rest)
    when 'note' then note(rest)
    when 'parent' then parent(rest)
    when 'things-sync' then things_sync(rest)
    when '-h', '--help', 'help' then puts USAGE
    else
      warn USAGE
      exit 2
    end
  rescue Error, OptionParser::ParseError => e
    warn "yarukoto: #{e.message}"
    exit 1
  end
end

Yarukoto.main(ARGV) if $PROGRAM_NAME == __FILE__
