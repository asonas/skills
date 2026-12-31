# frozen_string_literal: true
require 'minitest/autorun'
require 'tmpdir'
require 'fileutils'
require 'open3'
require 'json'
require 'rbconfig'
require_relative '../skills/yarukoto/scripts/yarukoto'

class YarukotoBoardQuestionTest < Minitest::Test
  SCRIPT = File.expand_path('../skills/yarukoto/scripts/yarukoto.rb', __dir__)
  NOW = '2026-12-10T12:00:00+09:00'
  RECENT = '2026-12-10T11:00:00+09:00'
  def setup
    @root = Dir.mktmpdir('yarukoto-board-question-')
    @store = File.join(@root, 'store')
    bin = File.join(@root, 'bin')
    FileUtils.mkdir_p([@store, bin])
    fake(bin, 'muse-task', <<~'RUBY')
      puts File.read(File.join(ENV.fetch('FAKE_ROOT'), 'leads.json'))
    RUBY
    @env = { 'YARUKOTO_DIR' => @store, 'YARUKOTO_STATE' => File.join(@root, 'state'), 'VAULT_HOST' => 'test',
             'YARUKOTO_NOW' => NOW, 'YARUKOTO_MUSE_TASK' => File.join(bin, 'muse-task'), 'FAKE_ROOT' => @root,
             'MUSE_TASK_STATE' => File.join(@root, 'muse'), 'PATH' => "#{bin}:#{ENV.fetch('PATH')}",
             'CLAUDECODE' => nil, 'REX_BLOCK' => nil, 'MUSE_TASK_SELF' => nil }
    File.write(File.join(@store, 'yarukoto-config.md'),
               YAML.dump('oyakata_hosts' => { 'work' => 'test', 'personal' => 'test' }) + "---\n")
    @count = 0
    leads
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def board_rows(env = {})
    code = "require #{SCRIPT.inspect}; require #{File.join(File.dirname(SCRIPT), 'yarukoto_board').inspect}; puts JSON.generate(Yarukoto::Board.items)"
    out, err, status = Open3.capture3(@env.merge(env), RbConfig.ruby, '-e', code)
    assert status.success?, err
    JSON.parse(out)
  end

  def fake(bin, name, body)
    path = File.join(bin, name)
    File.write(path, "#!#{RbConfig.ruby}\n" + body)
    FileUtils.chmod(0o755, path)
  end

  def lead(name, state: 'working', taken: false, result: 'no-result', needs: nil, updated_at: RECENT, started: RECENT)
    { name: name, state: state, result: result, repo: '/repo', started: started, taken: taken,
      doing: updated_at && 'work', needs: needs, updated_at: updated_at }
  end

  def leads(*rows)
    File.write(File.join(@root, 'leads.json'), JSON.generate(rows))
  end

  # notes are [source, text] pairs under the conversation heading.
  def item(status, title: nil, notes: [], **fields)
    @count += 1
    id = format('yk-20261210-1000%02d-test', @count)
    data = { 'id' => id, 'kind' => 'task', 'area' => 'work', 'title' => title || "item #{@count}", 'status' => status,
             'from' => 'asonas', 'updated' => RECENT }.merge(fields.transform_keys(&:to_s))
    entries = notes.map { |source, text| "- 2026-12-10 10:00 #{source}: #{text}\n" }.join
    File.write(File.join(@store, "#{id}.md"), Yarukoto.render(data, "\n## やりとり\n#{entries}"))
    id
  end

  def yk(*args, env: {})
    out, err, status = Open3.capture3(@env.merge(env), RbConfig.ruby, SCRIPT, *args)
    assert_equal 0, status.exitstatus, err
    [out, err]
  end

  DEFAULT_EXPECTED = { label: "", remainder: "", decision: [], rest: [], recommended: nil, plain: false }.freeze
  CASES = [
    ["改行した選択肢",
     "畳んでよいか決めてほしい。\n背景: 多い。\nA: 畳む。\nB: 開く。\n推奨: A。短い。\n答えると: 作る。\n答えなければ: 今のまま。",
     { title: "畳んでよいか決めてほしい。", decision: [["A:", "畳む。"], ["B:", "開く。"], ["推奨:", "A。短い。"]], rest: [["背景:", "多い。"], ["答えると:", "作る。"], ["答えなければ:", "今のまま。"]], recommended: "A" }],
    ["一段落と推奨内の印",
     "判断を求める: 送るか決めてほしい。選択肢: (A) 足して送る。(B) 今送る。(C) 送らない。推奨: (A)。(B) は早いが粗い。変化（2026-12-25）: 直した。背景: 頼まれた。下書き: ~/a/b.md",
     { label: "判断を求める:", title: "送るか決めてほしい。", decision: [["選択肢:", ""], ["(A)", "足して送る。"], ["(B)", "今送る。"], ["(C)", "送らない。"], ["推奨:", "(A)。(B) は早いが粗い。"]], rest: [["変化（2026-12-25）:", "直した。"], ["背景:", "頼まれた。"], ["下書き:", "~/a/b.md"]], recommended: "A" }],
    ["短い質問",
     "push してよいか",
     { title: "push してよいか" }],
    ["選択肢なし",
     "いつ見られるか教えてほしい。\n背景: 壊れた。\n答えると: 用意する。",
     { title: "いつ見られるか教えてほしい。", rest: [["背景:", "壊れた。"], ["答えると:", "用意する。"]] }],
    ["欠番",
     "選ぶ\nA: 一\nC: 三",
     { title: "選ぶ", remainder: "A: 一\nC: 三" }],
    ["印の重複",
     "選ぶ\nA: 一\nA: 二\nB: 三",
     { title: "選ぶ", remainder: "A: 一\nA: 二\nB: 三" }],
    ["否定の推奨",
     "背景: 多い。\nA: 一\nB: 二\n推奨: A ではなく B。",
     { label: "背景:", title: "多い。", decision: [["A:", "一"], ["B:", "二"], ["推奨:", "A ではなく B。"]] }],
    ["複数案の推奨",
     "選ぶ\nA: 一\nB: 二\n推奨: A、B のどちらか。",
     { title: "選ぶ", decision: [["A:", "一"], ["B:", "二"], ["推奨:", "A、B のどちらか。"]] }],
    ["全角の推奨印",
     "選ぶ\nA（推奨）: 一\nB: 二",
     { title: "選ぶ", decision: [["A（推奨）:", "一"], ["B:", "二"]] }],
    ["半角の推奨印",
     "選ぶ\nA(推奨): 一\nB: 二",
     { title: "選ぶ", decision: [["A(推奨):", "一"], ["B:", "二"]] }],
    ["推奨見出しの重複",
     "選ぶ\n推奨: A。一\n推奨: B。二\nA: 一\nB: 二",
     { title: "選ぶ", rest: [["推奨:", "A。一"], ["推奨:", "B。二"], ["A:", "一"], ["B:", "二"]] }],
    ["選択肢見出しの組を選ぶ",
     "背景: 今は 2 方式。\nA: 旧\nB: 新\n選択肢:\n(A) 移す\n(B) 残す",
     { label: "背景:", title: "今は 2 方式。", remainder: "A: 旧\nB: 新", decision: [["選択肢:", ""], ["(A)", "移す"], ["(B)", "残す"]] }],
    ["二組で分割しない",
     "選ぶ\nA: 一\nB: 二\n答えると:\nA: 三\nB: 四",
     { title: "選ぶ", remainder: "A: 一\nB: 二", rest: [["答えると:", "A: 三\nB: 四"]] }],
    ["見出しだけの部分を移動",
     "決めてほしい。\n背景: 多い。\n次の中から選んでほしい:\nA: 一\nB: 二",
     { title: "決めてほしい。", decision: [["次の中から選んでほしい:", ""], ["A:", "一"], ["B:", "二"]], rest: [["背景:", "多い。"]] }],
    ["最初が見出しだけ",
     "次の中から選んでほしい:\nA: 一\nB: 二",
     { title: "次の中から選んでほしい:", decision: [["A:", "一"], ["B:", "二"]] }],
    ["選択肢内の理由",
     "選ぶ\nA: 畳む。理由: 短い。\nB: 開く。",
     { title: "選ぶ", decision: [["A:", "畳む。理由: 短い。"], ["B:", "開く。"]] }],
    ["箇条書きの印",
     "選ぶ\n- A: 一\n- B: 二\n- 背景: 三",
     { title: "選ぶ", decision: [["- A:", "一"], ["- B:", "二"]], rest: [["- 背景:", "三"]] }],
    ["最初が選択肢",
     "(A) 一\n(B) 二",
     { title: "(A) 一", remainder: "(B) 二" }],
    ["時刻とURL",
     "10：30 に始める。詳しくは https://example.com/x にある。",
     { title: "10：30 に始める。詳しくは https://example.com/x にある。" }],
    ["決める事を移動",
     "背景: 多い。判断を求める: 畳むか。",
     { label: "判断を求める:", title: "畳むか。", rest: [["背景:", "多い。"]] }],
    ["行中の重複した印",
     "畳むか。選択肢: (A) 畳む (B) 開く (C) 混ぜる 推奨: (A)",
     { title: "畳むか。", decision: [["選択肢:", "(A) 畳む (B) 開く (C) 混ぜる 推奨: (A)"]] }],
    ["行中の選択肢",
     "畳むか。(A) 畳む。(B) 開く。推奨: (B)。",
     { title: "畳むか。", decision: [["(A)", "畳む。"], ["(B)", "開く。"], ["推奨:", "(B)。"]], recommended: "B" }],
    ["残りの段落と字下げ",
     "畳むか。\n補足の文。\n\nもう 1 行。\n背景: 多い。\n  - 1 件目\n  - 2 件目\nA. 畳む\nB. 開く",
     { title: "畳むか。", remainder: "補足の文。\n\nもう 1 行。", decision: [["A.", "畳む"], ["B.", "開く"]], rest: [["背景:", "多い。\n  - 1 件目\n  - 2 件目"]] }],
    ["選択肢内の重複",
     "選択肢: (A) 今。(B) 後で、(A) と同じ。",
     { label: "選択肢:", title: "(A) 今。(B) 後で、(A) と同じ。" }],
    ["空の質問",
     "",
     { title: "" }],
    ["長いパスの長文",
     "一。長いパス /Users/example/Library/Application Support/backup.json。URL https://example.com/a?b=c。四。",
     { title: "一。長いパス /Users/example/Library/Application Support/backup.json。URL https://example.com/a?b=c。四。", plain: true }],
    ["空行と文字列のマークアップ",
     "一\n\n  字下げ\n<b>太字</b> と **強調**",
     { title: "一", remainder: "字下げ\n<b>太字</b> と **強調**" }],
  ].freeze

  HARNESS = <<~'JS'

    const fs = require('node:fs'), vm = require('node:vm');
    const stub = new Proxy(function() {}, {
      get: (t, k) => k === Symbol.iterator ? function*() {} :
          k === Symbol.toPrimitive         ? () => '' :
          k === 'then'                     ? undefined :
                                             stub,
      apply: () => stub,
      construct: () => stub,
      set: () => true
    });
    class Element {
      constructor(tag) {
        this.tagName = tag;
        this.children = [];
        this.dataset = {};
        this.attrs = {};
        this.className = '';
        this.hidden = false;
        this.classList = {
          add: (c) => this.className += ' ' + c,
          contains: c => this.className.split(' ').includes(c),
          toggle: (c, on) => {
            this.className =
                this.className.split(' ').filter(x => x !== c).concat(on ? [c] : []).join(' ');
          }
        };
      }
      append(...nodes) {
        this.children.push(...nodes);
        for (const n of nodes)
          if (typeof n === 'object') n.parentElement = this;
      }
      replaceChildren(...nodes) {
        this.children = [];
        this.append(...nodes);
      }
      set textContent(s) {
        this.children = [String(s)];
      }
      get textContent() {
        return this.children.map(n => typeof n === 'string' ? n : n.textContent).join('');
      }
      get childElementCount() {
        return this.children.filter(n => typeof n === 'object').length;
      }
      setAttribute(k, v) {
        this.attrs[k] = String(v);
        if (k === 'class') this.className = v;
      }
      getAttribute(k) {
        return this.attrs[k];
      }
      removeAttribute(k) {
        delete this.attrs[k];
      }
      addEventListener() {}
      closest() {
        return this.parentElement;
      }
      querySelectorAll(q) {
        const out = [];
        const matches = n => q.split(',').some(t => {
          t = t.trim();
          return t.startsWith('.') ? n.className.split(' ').includes(t.slice(1)) :
              t.startsWith('#')    ? n.id === t.slice(1) :
                                     n.tagName === t;
        });
        const walk = n => {
          for (const c of n.children)
            if (typeof c === 'object') {
              if (matches(c)) out.push(c);
              walk(c);
            }
        };
        walk(this);
        return out;
      }
      querySelector(q) {
        return this.querySelectorAll(q)[0] || null;
      }
    }
    const doc = new Proxy(stub, {
      get: (t, k) => k === 'createElement' ? (tag) => new Element(tag) :
          k === 'createElementNS'          ? (ns, tag) => new Element(tag) :
          k === 'getElementById' ? (id) => id === 'board' ? {querySelectorAll: () => []} : stub :
                                   stub
    });
    const ctx = {
      document: doc,
      window: stub,
      matchMedia: () => stub,
      ResizeObserver: stub,
      localStorage: stub,
      sessionStorage: {getItem: () => null},
      fetch: () => new Promise(() => {}),
      setInterval() {},
      setTimeout() {},
      clearTimeout() {},
      console,
      URL,
      Option: function(label, value) {
        const n = new Element('option');
        n.textContent = label;
        n.value = value;
        return n;
      },
      Blob,
      JSON
    };
    vm.createContext(ctx);
    const api = vm.runInContext(
        fs.readFileSync(process.argv[1], 'utf8') +
            '\n;({questionParts,questionLayout,card,destination})',
        ctx);
    const inputs = JSON.parse(fs.readFileSync(0, 'utf8'));
    const count = s => [...s.replace(/\s/g, '')].sort().join('');
    function check(t, name) {
      // Preserve every source character and its order through literal DOM rendering.
      const parts = api.questionParts(t), l = api.questionLayout(t);
      const fail = m => {
        throw Error(name + ': ' + m);
      };
      if (parts.map(p => t.slice(p.start, p.end)).join('') !== t ||
          parts.some((p, i) => p.start !== (i ? parts[i - 1].end : 0)))
        fail('ranges');
      const node = api.card({
        id: 'example',
        kind: 'task',
        status: 'waiting',
        area: 'work',
        title: '架空',
        ask: {question: t, number: 3},
        ask_full: t
      });
      const title = node.querySelector('.question-text'),
            detail = node.querySelector('.question-detail');
      if (!t &&
          (title.textContent !== '質問が書かれていません' ||
           detail.querySelectorAll('.question-decision,.question-rest').length))
        fail('empty question');
      if (t.includes('<b>') && !node.textContent.includes('<b>')) fail('literal HTML');
      if (t.includes('**') && !node.textContent.includes('**')) fail('literal Markdown');
      let shown = title.textContent;
      for (const c of detail.children)
        if (c.className === 'question-decision' || c.className === 'question-rest')
          shown += c.textContent;
      for (const c of detail.querySelectorAll('.recommended')) shown = shown.replace(c.textContent, '');
      if (t && count(shown) !== count(t)) fail('rendered character counts ' + JSON.stringify(shown));
      const plain = shown.replace(/\s/g, '');
      for (const p of parts)
        if (!plain.includes(p.text.replace(/\s/g, ''))) fail('split part ' + p.text);
      for (const list of [l.rest, [...l.decision, ...l.rest].filter(p => p.kind === 'option')])
        if (list.some((p, i) => i && list[i - 1].start >= p.start)) fail('order');
      for (const li of detail.querySelectorAll('li'))
        if (li.querySelectorAll('button,a').length) fail('interactive option');
      const toggle = node.querySelector('.question-toggle');
      if (toggle.getAttribute('aria-labelledby') !== title.id ||
          toggle.getAttribute('aria-controls') !== detail.id)
        fail('aria');
      if (detail.querySelectorAll('b,strong').length) fail('interpreted markup');
      const pair = ps =>
          ps.map(p => [(p.marker || '').trim(), p.text.slice((p.marker || '').length).trim()]);
      return {
        label: l.label.trim(),
        title: l.title,
        remainder: l.remainder,
        decision: pair(l.decision),
        rest: pair(l.rest),
        recommended: l.recommended || null,
        plain: l.plain
      };
    }
    const results = inputs.map(([name, t]) => check(t, name));
    let seed = 7;
    const rnd = n => (seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0) % n;
    const bits = [
      '判断を求める: ',
      '選択肢: ',
      '推奨: ',
      '背景: ',
      'A: ',
      'B: ',
      'C：',
      '(A) ',
      '(B)',
      '（C）',
      '- ',
      '・',
      '\n',
      '\n\n',
      '  ',
      '。',
      '？',
      '! ',
      '、',
      '（',
      '）',
      '文',
      'https://example.com/a?b=c',
      '10：30',
      '<b>太字</b>',
      '**強調**'
    ];
    for (let n = 0; n < 2000; n++)
      check(Array.from({length: 1 + rnd(24)}, () => bits[rnd(bits.length)]).join(''), 'random ' + n);
    const long = ('長い文を書く。背景: 多い。' +
                  'x'.repeat(50) + '\nA: 一\n')
                     .repeat(600);
    let start = performance.now();
    api.questionLayout(long);
    const ms = performance.now() - start;
    if (ms > 50) throw Error('40000 chars: ' + ms + 'ms');
    const destinations = [
      ['https://github.com/example/recorder/issues/12', 'example/recorder Issue #12'],
      ['https://github.com/example/recorder/pull/34', 'example/recorder PR #34'],
      ['https://github.com/example/recorder/', 'github.com/example/recorder'],
      ['https://example.com/path/to?q=value', 'example.com/path/to?q=value']
    ];
    for (const [href, expected] of destinations) {
      if (api.destination({href}) !== expected) throw Error('destination: ' + href);
    }
    process.stdout.write(JSON.stringify(results));
JS

  def test_layout_table_and_rendering_properties
    output, error, status = Open3.capture3('node', '-e', HARNESS, File.join(File.dirname(SCRIPT), 'board.js'), stdin_data: JSON.generate(CASES.map { |name, text, _| [name, text] }))
    assert status.success?, error
    JSON.parse(output).zip(CASES).each do |actual, (name, _, expected)|
      DEFAULT_EXPECTED.merge(expected).each do |key, value|
        value.nil? ? assert_nil(actual[key.to_s], "#{name}: #{key}") : assert_equal(value, actual[key.to_s], "#{name}: #{key}")
      end
    end
  rescue Errno::ENOENT
    skip 'node is unavailable'
  end

  def note(id, text, from)
    code = 'Yarukoto.record_note(ARGV[0], ARGV[1], ARGV[2], out: nil)'
    _, error, status = Open3.capture3(@env, RbConfig.ruby, '-r', SCRIPT, '-e', code, id, text, from)
    assert status.success?, error
  end

  def test_written_multiline_question_and_answer
    id = item('waiting')
    text = "質問の一行目\n背景: 多い。\n\n  字下げ\nA: 一\nB: 二"
    note(id, text, 'oyakata')
    note(id, 'agent record', 'agent')
    note(id, 'watch record', 'watch')
    questions = JSON.parse(yk('asks', '--json').first)
    row = board_rows.find { |r| r['id'] == id }
    assert_equal text, row['ask_full']
    assert_equal %w[lead number question], row['ask'].keys.sort
    assert_equal text.lines.first.chomp, row['ask']['question']
    assert_includes JSON.generate(questions), row['ask']['question']
    note(id, '答え', 'asonas')
    row = board_rows.find { |r| r['id'] == id }
    assert_nil row['ask']
    refute row.key?('ask_full')
  end

  def test_lead_full_question
    id = item('doing', lead: 'sample')
    leads(lead('sample', needs: 'asonas: push してよいか'))
    row = board_rows.find { |r| r['id'] == id }
    assert_equal 'push してよいか', row['ask']['question']
    assert_equal row['ask']['question'], row['ask_full']
  end
end
