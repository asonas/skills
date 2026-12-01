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
  SETTABLE = %w[title status repo lead url cycle due].freeze
  KEY_ORDER = %w[id kind title status from terminal repo lead url cycle last_done due created updated].freeze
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
  # before Sync shows the other's claim, so the parent runs on one machine,
  # named in the store, and IDs carry the machine that created them.
  def host
    name = ENV['YARUKOTO_HOST'].to_s
    name = Socket.gethostname.split('.').first.to_s if name.empty?
    name = name.downcase.gsub(/[^a-z0-9]+/, '-').gsub(/\A-+|-+\z/, '')
    raise Error, "cannot tell this machine's name; set YARUKOTO_HOST" if name.empty?

    name
  end

  def parent_host
    path = File.join(store_dir, CONFIG_FILE)
    return nil unless File.file?(path)

    data, = parse(File.read(path))
    name = data['oyakata_host'].to_s
    name.empty? ? nil : name
  end

  def in_parent_terminal?
    terminal = ENV['HC_TERMINAL_ID'].to_s
    !terminal.empty? && parent_host == host && terminal_labels(terminal)['oyakata.parent'] == '1'
  end

  # The source is the caller's own claim, except that agents are always
  # recorded as agents, and only the terminal labelled as the parent, on the
  # parent machine, may say it is oyakata.
  def source(claimed)
    claimed = claimed&.strip
    raise Error, "unknown source: #{claimed} (#{SOURCES.join(', ')})" if claimed && !SOURCES.include?(claimed)

    if claimed == 'oyakata'
      unless in_parent_terminal?
        raise Error, 'only the oyakata parent terminal on the parent machine may record oyakata as the source'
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
      o.on('--from SOURCE') { |v| opts[:from] = v }
      o.on('--repo REPO') { |v| opts[:repo] = v }
      o.on('--url URL') { |v| opts[:url] = v }
      o.on('--cycle CYCLE') { |v| opts[:cycle] = v }
      o.on('--due DATE') { |v| opts[:due] = v }
      o.on('--body TEXT', 'Details; - reads standard input') { |v| opts[:body] = v }
    end
    rest = parser.parse(argv)
    raise Error, 'add needs exactly one title' unless rest.size == 1 && !rest.first.strip.empty?
    raise Error, "unknown kind: #{opts[:kind]} (#{KINDS.join(', ')})" unless KINDS.include?(opts[:kind])

    cycle = opts[:cycle] || (opts[:kind] == 'habit' ? 'daily' : nil)
    raise Error, "unknown cycle: #{cycle} (#{CYCLES.join(', ')})" if cycle && !CYCLES.include?(cycle)
    raise Error, '--cycle is only for habits' if cycle && opts[:kind] != 'habit'
    Date.iso8601(opts[:due]) if opts[:due]

    from = source(opts[:from])
    body = opts[:body] == '-' ? $stdin.read : opts[:body].to_s
    terminal = ENV['HC_TERMINAL_ID'].to_s
    data = {
      'kind' => opts[:kind], 'title' => rest.first.strip,
      'status' => from == 'agent' ? 'proposed' : 'todo', 'from' => from,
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
    puts "id: #{id}", "status: #{data['status']}", "path: #{path_for(id)}"
    nudge('new', id, data)
  rescue Date::Error
    raise Error, "invalid date: #{opts[:due]} (YYYY-MM-DD)"
  end

  def list(argv)
    opts = { all: false }
    OptionParser.new do |o|
      o.on('--status LIST') { |v| opts[:status] = v.split(',') }
      o.on('--kind KIND') { |v| opts[:kind] = v }
      o.on('--all', 'Include finished items') { opts[:all] = true }
      o.on('--json') { opts[:json] = true }
    end.parse!(argv)
    dir = store_dir
    items = Dir.glob(File.join(dir, 'yk-*.md')).sort.filter_map do |path|
      data, = parse(File.read(path))
      data.merge('state' => effective_status(data))
    rescue Error, Psych::Exception
      warn "yarukoto: warning: skipped unreadable item #{File.basename(path)}"
      nil
    end
    items.select! { |d| d['kind'] == opts[:kind] } if opts[:kind]
    if opts[:status]
      items.select! { |d| opts[:status].include?(d['state']) }
    elsif !opts[:all]
      items.reject! { |d| %w[done dropped].include?(d['status']) }
    end
    if opts[:json]
      puts JSON.pretty_generate(items)
    else
      items.each { |d| puts [d['id'], d['kind'], d['state'], d['title'], d['repo'] || d['url'] || d['cycle']].compact.join("\t") }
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
      raise Error, 'title cannot be empty' if key == 'title' && value.strip.empty?

      [key, value]
    end
    locked do
      data, body = load(id)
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

  # Without --claim, succeeds only on the parent machine, so oyakata can
  # check it before every round.
  def parent(argv)
    claim = false
    rest = OptionParser.new { |o| o.on('--claim', 'Make this machine the parent') { claim = true } }.parse(argv)
    raise Error, 'parent takes no arguments besides --claim' unless rest.empty?

    if claim
      locked do
        dir = store_dir
        FileUtils.mkdir_p(dir)
        tmp = File.join(dir, ".#{CONFIG_FILE}.#{Process.pid}.tmp")
        note = "\nThe machine that runs the oyakata parent session. Only this machine picks up tasks.\n"
        File.write(tmp, "#{YAML.dump('oyakata_host' => host)}---\n#{note}")
        File.rename(tmp, File.join(dir, CONFIG_FILE))
      end
    end
    configured = parent_host
    puts "parent: #{configured || '(not set)'}", "this machine: #{host}"
    raise Error, 'no parent machine is set; run yarukoto parent --claim on the machine that runs oyakata' unless configured
    raise Error, "this machine is not the parent; oyakata runs on #{configured}" unless configured == host
  end

  USAGE = <<~TEXT
    Usage:
      yarukoto add [--kind task|habit|read-later] [--from SOURCE] [--repo R] [--url U]
                   [--cycle daily|weekly] [--due YYYY-MM-DD] [--body TEXT|-] <title>
      yarukoto ls [--kind K] [--status s1,s2] [--all] [--json]
      yarukoto show <id>
      yarukoto set <id> key=value...      keys: #{SETTABLE.join(', ')}; key= removes
      yarukoto done <id>                  habits: done for today or this week
      yarukoto note [--from SOURCE] <id> <text>
      yarukoto parent [--claim]           fails unless this machine runs oyakata

    Sources: #{SOURCES.join(', ')}. Inside an agent the source is always agent,
    and the item starts as proposed until asonas or oyakata accepts it.
    Items live in <asonas vault>/yarukoto (YARUKOTO_DIR overrides). IDs carry
    the machine name (YARUKOTO_HOST overrides the host name).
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
