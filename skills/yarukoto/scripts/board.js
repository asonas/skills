'use strict';

const $ = id => document.getElementById(id);
const labels = { asks: 'あなたの判断待ち', doing: 'やってる', waiting: '待ち', todo: 'やる', proposed: '提案',
  habit: '習慣', 'read-later': 'あとで読む', snoozed: '寝かせ中', done: '完了', dropped: '取り消し' };
const areas = { all: 'すべて', work: '仕事', personal: '個人', unsorted: '未分類' };
// Left to right in the order a task moves: proposed, accepted, started, then waiting on someone.
const tasks = ['proposed', 'todo', 'doing', 'waiting'];
const closed = ['done', 'dropped'];
const editor = $('editor');
const loadedAssets = document.documentElement.dataset.assets;
const viewKey = 'yarukoto-reload';
let snapshot = { items: [], today: '' };
let area = 'all';
let sequence = 0;
let timer;
const pendingStatuses = new Map();
const statusErrors = new Map();
let writeQueue = Promise.resolve();
let pendingOpens = 0;
let updatePending = false;
let restoreY;
// The card being dragged. A re-render would remove it and the browser would never send dragend.
let dragging = null;

function el(tag, text, className) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (text != null) node.textContent = text;
  return node;
}

function icon(name) {
  const ns = 'http://www.w3.org/2000/svg';
  const svg = document.createElementNS(ns, 'svg');
  const use = document.createElementNS(ns, 'use');
  svg.setAttribute('viewBox', '0 0 24 24');
  svg.setAttribute('class', 'icon');
  svg.setAttribute('aria-hidden', 'true');
  use.setAttribute('href', '#' + name);
  svg.append(use);
  return svg;
}

function button(name, label, onClick, className = 'icon-button') {
  const node = el('button', null, className);
  node.type = 'button';
  node.setAttribute('aria-label', label);
  node.title = label;
  node.append(icon(name));
  node.addEventListener('click', onClick);
  return node;
}

function notify(message) {
  clearTimeout(timer);
  $('notice').textContent = message;
  timer = setTimeout(() => { $('notice').textContent = ''; }, 2400);
}

const itemPath = item => '/api/items/' + encodeURIComponent(item.id);

// Writes already serialize on disk. Queue them here too, so a burst of clicks
// cannot take every browser connection away from the next editor request.
function api(path, body) {
  if (!body) return fetchJSON(path);
  const send = () => fetchJSON(path, body);
  // Report each failure to its own caller and keep later writes moving.
  writeQueue = writeQueue.then(send, send);
  return writeQueue;
}

async function fetchJSON(path, body) {
  const payload = JSON.stringify(body);
  if (body && new Blob([payload]).size > 65536) throw new Error('送信する内容が大きすぎます。本文を短くしてください。');
  const response = await fetch(path, body ? {
    method: 'POST', headers: { 'Content-Type': 'application/json' }, body: payload
  } : {});
  const data = await response.json();
  if (!response.ok) {
    const error = new Error(data.error || '読み込みに失敗しました。');
    error.status = response.status;
    throw error;
  }
  return data;
}

// Only carry the list view across an automatic reload, never an editor draft.
function applyUpdate() {
  if (!updatePending || editor.open || pendingOpens || pendingStatuses.size || dragging) return;
  if ($('error').textContent || document.activeElement?.matches('#query, select')) return;
  const query = $('query').value;
  try {
    sessionStorage.setItem(viewKey, JSON.stringify({ area, query, closed: $('closed').checked, y: window.scrollY }));
  } catch {
    if (query) return;
  }
  updatePending = false;
  ++sequence;
  location.reload();
  return true;
}

async function reload() {
  const ticket = ++sequence;
  try {
    const { asset_revision, ...data } = await api('/api/items');
    if (ticket !== sequence) return;
    $('error').textContent = '';
    updatePending = loadedAssets != null && asset_revision && asset_revision !== loadedAssets;
    if (applyUpdate()) return;
    if (dragging || JSON.stringify(data) === JSON.stringify(snapshot)) return;
    snapshot = data;
    $('today').dateTime = data.today;
    $('today').textContent = new Date(data.today + 'T00:00:00').toLocaleDateString('ja-JP',
      { month: 'long', day: 'numeric', weekday: 'short' });
    render();
    if (restoreY != null) {
      window.scrollTo(0, restoreY);
      restoreY = null;
    }
  } catch (error) {
    if (ticket === sequence) $('error').textContent = error.message;
  }
}

function statusOptions(select, value, states) {
  // Only the CLI can snooze an item because it requires a wake condition.
  if (value === 'snoozed') states = [...states, value];
  select.replaceChildren(...states.map(state => new Option(labels[state], state)));
  select.value = value;
}

// A filter or a different request can replace these controls during the POST.
function disableStatus(id, controls) {
  const inputs = controls.querySelectorAll('button, select');
  inputs.forEach(node => { node.disabled = true; });
  pendingStatuses.set(id, inputs);
}

async function changeStatus(item, next, controls) {
  if (pendingStatuses.has(item.id)) return;
  if (statusErrors.delete(item.id)) controls.closest('.card')?.querySelector('.status-error')?.remove();
  disableStatus(item.id, controls);
  try {
    const done = next === 'done';
    await api(itemPath(item) + (done ? '/done' : '/status'), done ? {} : { status: next });
    if (next !== 'waiting') notify(done ? '完了を記録しました' : '「' + labels[next] + '」に移動しました');
    await reload();
    if (next === 'waiting') notify(askMoved(item.id) ? askMessage : '「待ち」に移動しました');
  } catch (error) {
    statusErrors.set(item.id, { status: item.status, message: error.message });
    render();
    notify('状態を変更できませんでした');
  } finally {
    pendingStatuses.get(item.id).forEach(node => { node.disabled = false; });
    pendingStatuses.delete(item.id);
    applyUpdate();
  }
}

function actions(item) {
  const group = el('div', null, 'actions');
  const habit = item.kind === 'habit';
  const complete = habit && item.state === 'done';
  const start = item.kind === 'task' && ['todo', 'waiting', 'proposed'].includes(item.status);
  if (!closed.includes(item.status) && !complete) {
    const label = start ? '開始する' : habit ? '今期の完了を記録' : '完了にする';
    const action = button(start ? 'play' : 'check', label,
      () => changeStatus(item, start ? 'doing' : 'done', group), 'action');
    action.append(start ? '開始' : '完了');
    group.append(action);
  }
  const picker = el('div', null, 'picker');
  if (complete) {
    picker.classList.add('complete');
    picker.append(icon('check'), item.cycle === 'weekly' ? '今週は完了' : '今日は完了');
  } else if (!group.childElementCount) {
    picker.append(labels[item.status]);
  }
  const select = el('select', null, 'status');
  select.setAttribute('aria-label', '「' + item.title + '」の状態');
  select.title = '状態を変更（' + labels[item.status] + '）';
  statusOptions(select, item.status, [...tasks, ...closed]);
  select.addEventListener('change', () => changeStatus(item, select.value, group));
  picker.append(icon('down'), select);
  group.append(picker);
  if (pendingStatuses.has(item.id)) disableStatus(item.id, group);
  return group;
}

function dateLabel(due) {
  const days = (Date.parse(snapshot.today) - Date.parse(due)) / 86400000;
  const [year, month, day] = due.split('-').map(Number);
  const date = (year === Number(snapshot.today.slice(0, 4)) ? '' : year + '/') + month + '/' + day;
  const label = el('time', null, days > 0 ? 'overdue' : days === 0 ? 'today' : '');
  label.title = '期日 ' + due;
  label.dateTime = due;
  label.append(icon('calendar'), days === 0 ? '今日' : days === -1 ? '明日' : date);
  if (days > 0) label.append('（' + days + '日過ぎ）');
  return label;
}

function link(value) {
  let url;
  try { url = new URL(value); } catch { return null; }
  if (!['http:', 'https:'].includes(url.protocol)) return null;
  const match = url.hostname === 'github.com' && url.pathname.match(/^\/[^/]+\/[^/]+\/(issues|pull)\/(\d+)/);
  const label = match ? (match[1] === 'issues' ? 'Issue #' : 'PR #') + match[2] : url.hostname;
  const node = el('a');
  node.href = node.title = url.href;
  node.target = '_blank';
  node.rel = 'noopener noreferrer';
  node.append(icon('link'), label);
  return node;
}

const inAsks = item => item.kind === 'task' && ['waiting', 'doing'].includes(item.status) && item.ask != null;
const askMoved = id => inAsks(snapshot.items.find(item => item.id === id) || {});
const askMessage = '返事の記録がまだないので「あなたの判断待ち」に出ます';

function card(item) {
  const node = el('article', null, 'card');
  node.dataset.id = item.id;
  const top = el('div', null, 'card-top');
  const tag = el('span', null, 'tag');
  tag.dataset.area = item.area;
  tag.append(icon(item.area), areas[item.area]);
  top.append(tag);
  if (inAsks(item) && item.status === 'doing') top.append(el('span', 'やってる', 'ask-status'));
  if (item.kind === 'habit') top.append(item.cycle === 'weekly' ? '毎週' : '毎日');
  if (item.kind === 'read-later' && item.status === 'snoozed') top.append(labels[item.kind]);
  else if (item.kind !== 'task' && item.status !== 'todo' && !closed.includes(item.status)) top.append(labels[item.status]);
  if (item.repo) top.append(el('span', item.repo, 'repo'));
  const edit = button('edit', '「' + item.title + '」を編集', () => openEdit(item));
  edit.setAttribute('aria-haspopup', 'dialog');
  top.append(edit);
  const title = el('button', item.title, 'title');
  title.setAttribute('aria-haspopup', 'dialog');
  title.title = item.id;
  title.addEventListener('click', () => openEdit(item));
  node.append(top, title);
  if (inAsks(item)) {
    const question = el('p', null, 'ask-question');
    question.title = item.ask.question;
    if (item.ask.number != null) {
      const number = el('span', item.ask.number, 'count');
      number.setAttribute('aria-label', '番号 ' + item.ask.number);
      question.append(number, ' ');
    }
    question.append(item.ask.question || '質問が書かれていません');
    node.append(question);
  }
  if (item.ask_unknown) node.append(el('p', item.ask_unknown === 'listing' ?
    'リードの質問を確認できません' : 'リードの質問は別のマシンで確認できます', 'wake'));
  if (item.summary) node.append(el('p', item.summary, 'summary'));
  if (item.status === 'snoozed' && item.wake) {
    const { at, mail, calendar, slack, note } = item.wake;
    const conditions = [at, mail && 'メール: ' + mail, calendar && '予定: ' + calendar, slack && 'Slack: ' + slack, note];
    node.append(el('p', conditions.filter(Boolean).join(' / '), 'wake'));
  }

  // Only tasks move between bands. Habits and reading items are grouped by kind, not status.
  if (item.kind === 'task') {
    node.draggable = true;
    node.addEventListener('dragstart', event => {
      if (pendingStatuses.has(item.id)) {
        event.preventDefault();
        return;
      }
      dragging = { item, controls: node.querySelector('.actions') };
      event.dataTransfer.effectAllowed = 'move';
      event.dataTransfer.setData('text/plain', item.title);
      node.classList.add('dragging');
    });
    node.addEventListener('dragend', () => {
      node.classList.remove('dragging');
      document.querySelectorAll('.drop-target').forEach(band => band.classList.remove('drop-target'));
      dragging = null;
      applyUpdate();
    });
  }

  const footer = el('div', null, 'card-bottom');
  const meta = el('div', null, 'meta');
  if (/^\d{4}-\d{2}-\d{2}$/.test(item.due)) meta.append(dateLabel(item.due));
  for (const value of new Set([item.url, ...item.watch])) {
    const anchor = value && link(value);
    if (anchor) meta.append(anchor);
  }
  if (meta.childElementCount) footer.append(meta);
  footer.append(actions(item));
  node.append(footer);
  const error = statusErrors.get(item.id);
  if (error && error.status === item.status) node.append(el('p', error.message, 'status-error'));
  else statusErrors.delete(item.id);
  return node;
}

function band(key, items, unknown = 0) {
  const section = el('section', null, tasks.includes(key) || key === 'asks' ? 'band' : 'band list');
  section.dataset.band = key;
  const header = el('div', null, 'band-top');
  const heading = el('h2');
  heading.append(icon(key), labels[key], el('span', items.length, 'count'));
  header.append(heading);
  const add = () => openAdd(key);
  const canAdd = !closed.includes(key) && key !== 'snoozed' && key !== 'asks';
  if (canAdd && items.length) header.append(button('add', labels[key] + 'に追加', add));
  section.append(header);
  if (!items.length && canAdd) {
    const placeholder = button('add', labels[key] + 'に追加', add, 'placeholder');
    placeholder.append('追加');
    section.append(placeholder);
  } else if (!items.length) {
    section.append(el('p', key === 'asks' ? '判断待ちはありません' +
      (unknown ? '（確認できないリードが ' + unknown + ' 件）' : '') : 'まだありません', 'empty'));
  }
  for (const item of items) section.append(card(item));
  if (key === 'asks' && items.length && unknown) section.append(el('p', '確認できないリードが ' + unknown + ' 件あります', 'wake'));
  if (key === 'asks' || tasks.includes(key) || closed.includes(key)) {
    const accepts = () => dragging && dragging.item.status !== key;
    section.addEventListener('dragover', event => {
      if (dragging && (key === 'asks' || (inAsks(dragging.item) && dragging.item.status === key))) {
        event.preventDefault();
        return;
      }
      if (!accepts()) return;
      event.preventDefault();
      event.dataTransfer.dropEffect = 'move';
      section.classList.add('drop-target');
    });
    section.addEventListener('dragleave', event => {
      if (!section.contains(event.relatedTarget)) section.classList.remove('drop-target');
    });
    section.addEventListener('drop', event => {
      if (dragging && (key === 'asks' || (inAsks(dragging.item) && dragging.item.status === key))) {
        event.preventDefault();
        if (key !== 'asks') notify('返事が記録されるまで「あなたの判断待ち」に出ます');
        else if (!inAsks(dragging.item)) notify('この欄は自動で決まります。ドラッグでは入れられません');
        return;
      }
      if (!accepts()) return;
      event.preventDefault();
      section.classList.remove('drop-target');
      const { item, controls } = dragging;
      dragging = null;
      changeStatus(item, key, controls);
    });
  }
  return section;
}

function render() {
  const items = snapshot.items.filter(item => $('closed').checked || !closed.includes(item.status));
  for (const filter of $('filters').children) {
    filter.hidden = filter.dataset.area === 'unsorted' && area !== 'unsorted' && !items.some(i => i.area === 'unsorted');
    filter.setAttribute('aria-pressed', String(filter.dataset.area === area));
  }
  const query = $('query').value.trim().toLocaleLowerCase();
  let unknown = 0;
  const keys = [...(snapshot.items.every(item => Object.hasOwn(item, 'ask')) ? ['asks'] : []), ...tasks, 'habit', 'read-later', 'snoozed'];
  if ($('closed').checked) keys.push(...closed);
  const groups = new Map(keys.map(key => [key, []]));
  for (const item of items) {
    if (area !== 'all' && item.area !== area) continue;
    if (query && ![item.ask?.question, item.title, item.summary, item.repo, item.url, ...item.watch]
      .some(text => text && String(text).toLocaleLowerCase().includes(query))) continue;
    if (item.ask_unknown) unknown++;
    const key = inAsks(item) ? 'asks' : closed.includes(item.status) || item.status === 'snoozed' || item.kind === 'task' ? item.status : item.kind;
    groups.get(key)?.push(item);
  }
  const board = document.createDocumentFragment();
  for (const [key, rows] of groups) {
    if (!query || rows.length || (key === 'asks' && unknown)) board.append(band(key, rows, unknown));
  }
  if (!board.childElementCount) board.append(el('p', '一致するやることはありません', 'empty'));
  $('board').replaceChildren(board);
}

// Inline Markdown: `code`, **bold**, [text](http…) and bare http(s) URLs. Everything else stays text.
function inline(text) {
  const nodes = [];
  const pattern = /`([^`]+)`|\*\*([^*]+)\*\*|\[([^\]]+)\]\((https?:\/\/[^\s)]+)\)|(https?:\/\/[^\s<>「」、。）)]+)/g;
  let last = 0;
  for (const match of text.matchAll(pattern)) {
    if (match.index > last) nodes.push(text.slice(last, match.index));
    if (match[1] != null) nodes.push(el('code', match[1]));
    else if (match[2] != null) nodes.push(el('strong', match[2]));
    else {
      const anchor = el('a', match[3] ?? match[5]);
      anchor.href = match[4] ?? match[5];
      anchor.target = '_blank';
      anchor.rel = 'noopener noreferrer';
      nodes.push(anchor);
    }
    last = match.index + match[0].length;
  }
  if (last < text.length) nodes.push(text.slice(last));
  return nodes;
}

// Agents write a body as one line of labelled statements: "理由: …。完了の条件: …。やり方: …".
// The view starts a paragraph at each label, so the statements can be told apart. The text is not changed.
const fieldLabel = /^([^\s。:：、「」（）()]{2,12})[:：]\s+(.*)$/;
const fieldBoundary = /(?<=。)\s*(?=[^\s。:：、「」（）()]{2,12}[:：]\s)/;

// Block Markdown for reading an item's body: headings, lists, quotes, fenced code and paragraphs.
// A line break inside a paragraph is kept, because bodies are also written one statement per line.
function markdown(source) {
  const root = document.createDocumentFragment();
  const lines = source.replace(/\r\n?/g, '\n').split('\n');
  let paragraph = null;
  let list = null;
  const close = () => { paragraph = null; list = null; };
  for (let index = 0; index < lines.length; index++) {
    const line = lines[index];
    const fence = line.match(/^\s*(```|~~~)/);
    if (fence) {
      close();
      const code = [];
      while (++index < lines.length && !lines[index].trimStart().startsWith(fence[1])) code.push(lines[index]);
      root.append(el('pre', code.join('\n')));
      continue;
    }
    if (!line.trim()) { close(); continue; }
    const heading = line.match(/^(#{1,6})\s+(.*)$/);
    if (heading) {
      close();
      const node = el('h' + Math.min(heading[1].length + 2, 6));
      node.append(...inline(heading[2]));
      root.append(node);
      continue;
    }
    const item = line.match(/^(\s*)([-*+]|\d+[.)])\s+(.*)$/);
    if (item) {
      const tag = /\d/.test(item[2]) ? 'ol' : 'ul';
      const depth = Math.floor(item[1].replace(/\t/g, '  ').length / 2);
      if (!list || list.tag !== tag) {
        list = { tag, node: el(tag) };
        root.append(list.node);
      }
      const node = el('li');
      if (depth) node.style.marginInlineStart = depth * 1.2 + 'em';
      const check = item[3].match(/^\[([ xX])\]\s+(.*)$/);
      if (check) {
        const box = el('input');
        box.type = 'checkbox';
        box.checked = check[1] !== ' ';
        box.disabled = true;
        node.append(box, ' ');
      }
      node.append(...inline(check ? check[2] : item[3]));
      list.node.append(node);
      paragraph = null;
      continue;
    }
    const quote = line.match(/^>\s?(.*)$/);
    const parts = quote ? [] : line.trim().split(fieldBoundary);
    if (parts.length > 1 || fieldLabel.test(parts[0] || '')) {
      close();
      for (const part of parts) {
        const field = part.match(fieldLabel);
        const node = el('p', null, field ? 'field' : '');
        if (field) node.append(el('strong', field[1]));
        node.append(...inline(field ? field[2] : part));
        root.append(node);
      }
      continue;
    }
    const tag = quote ? 'blockquote' : 'p';
    if (!paragraph || paragraph.localName !== tag) {
      list = null;
      paragraph = el(tag);
      root.append(paragraph);
    } else {
      paragraph.append(el('br'));
    }
    paragraph.append(...inline(quote ? quote[1] : line.trim()));
  }
  return root;
}

function showBody(reading) {
  $('body-view').replaceChildren(reading ? markdown($('body').value) : '');
  $('body-view').hidden = !reading;
  $('body').hidden = reading;
  $('body-toggle').hidden = !reading && !$('body').value.trim();
  $('body-toggle').textContent = reading ? '編集' : '表示';
}

let editing = null;
let initial = {};
let opening = 0;
let saving = false;

function updateKind() {
  const kind = $('kind').value;
  $('cycle-field').hidden = kind !== 'habit';
  $('status-field').hidden = kind === 'habit' || (!editing && kind !== 'task');
}

function values() {
  const result = { title: $('title').value.trim(), body: $('body').value, area: $('area').value,
    due: $('due').value, url: $('url').value.trim() };
  if (!editing) result.kind = $('kind').value;
  if (!$('status-field').hidden) result.status = $('status').value;
  if (!$('cycle-field').hidden) result.cycle = $('cycle').value;
  return result;
}

function showEditor(item) {
  editing = item.id ? item : null;
  $('heading').textContent = editing ? 'やることを編集' : 'やることを追加';
  $('save').textContent = editing ? '保存' : '追加';
  $('form-error').textContent = '';
  $('refresh').hidden = true;
  $('kind').value = item.kind;
  $('kind').disabled = Boolean(editing);
  $('area').value = item.area;
  $('cycle').value = item.cycle || 'daily';
  statusOptions($('status'), item.status, editing ? [...tasks, ...closed] : tasks);
  for (const key of ['title', 'body', 'due', 'url']) $(key).value = item[key] || '';
  updateKind();
  initial = values();
  showBody(Boolean($('body').value.trim()));
  openChat(editing);
  if (!editor.open) editor.showModal();
  editor.scrollTop = 0;
  $('title').focus();
}

function openAdd(key) {
  ++opening;
  showEditor({
    kind: tasks.includes(key) ? 'task' : key,
    status: tasks.includes(key) ? key : 'todo',
    area: area === 'all' ? 'work' : area
  });
}

async function openEdit(item) {
  const ticket = ++opening;
  pendingOpens++;
  try {
    const data = await api(itemPath(item));
    if (ticket === opening) showEditor(data);
  } catch (error) {
    if (ticket === opening) $(editor.open ? 'form-error' : 'error').textContent = error.message;
  } finally {
    pendingOpens--;
  }
}

function closeEditor() {
  ++opening;
  editor.close();
}

// Conversation with Claude about the item open in the editor.
let chatItem = null;
let chatPoll;
const chatPath = item => itemPath(item) + '/chat';
const editBlock = /```yarukoto-edit\s*\n([\s\S]*?)\n```/;

function openChat(item) {
  clearTimeout(chatPoll);
  chatItem = item;
  $('chat').hidden = !item;
  $('chat-log').replaceChildren();
  $('chat-status').textContent = '';
  $('chat-input').value = '';
  if (item) loadChat(item);
}

async function loadChat(item) {
  clearTimeout(chatPoll);
  try {
    const data = await fetchJSON(chatPath(item));
    if (chatItem !== item || !editor.open) return;
    renderChat(data);
    if (data.running) chatPoll = setTimeout(() => loadChat(item), 2000);
  } catch (error) {
    if (chatItem === item) $('chat-status').textContent = error.message;
  }
}

function proposal(text) {
  const match = editBlock.exec(text);
  if (!match) return null;
  try {
    const value = JSON.parse(match[1]);
    const result = {};
    for (const key of ['title', 'body']) if (typeof value[key] === 'string') result[key] = value[key];
    return Object.keys(result).length ? result : null;
  } catch {
    return null;
  }
}

function renderChat(data) {
  const log = $('chat-log');
  log.replaceChildren(...data.turns.map(turn => {
    const row = el('li', null, 'turn ' + turn.role);
    const who = { user: 'あなた', assistant: 'Claude', error: 'エラー' }[turn.role] || turn.role;
    row.append(el('span', who, 'who'));
    const text = turn.role === 'assistant' ? turn.text.replace(editBlock, '').trim() : turn.text;
    row.append(turn.role === 'assistant' ? markdown(text) : el('p', text));
    if (turn.role === 'assistant') {
      const tools = el('div', null, 'turn-actions');
      const edit = proposal(turn.text);
      if (edit) {
        const apply = el('button', '編集画面に反映');
        apply.type = 'button';
        apply.addEventListener('click', () => {
          if (edit.title != null) $('title').value = edit.title;
          if (edit.body != null) {
            $('body').value = edit.body;
            showBody(false);
          }
          notify('案を反映しました。保存すると項目が変わります');
        });
        tools.append(apply);
      }
      const keep = el('button', 'やりとりに残す');
      keep.type = 'button';
      keep.addEventListener('click', () => recordChat(text));
      tools.append(keep);
      row.append(tools);
    }
    return row;
  }));
  $('chat-send').disabled = data.running;
  $('chat-status').textContent = data.running ? 'Claude が調べています…' : '';
  const last = data.turns.at(-1);
  if (!data.running && last?.role === 'user') $('chat-status').textContent = '返事がありません。もう一度送ってください。';
  log.lastElementChild?.scrollIntoView({ block: 'nearest' });
}

async function sendChat() {
  const item = chatItem;
  const message = $('chat-input').value.trim();
  if (!item || !message || $('chat-send').disabled) return;
  $('chat-send').disabled = true;
  try {
    renderChat(await fetchJSON(chatPath(item), { message }));
    $('chat-input').value = '';
    chatPoll = setTimeout(() => loadChat(item), 2000);
  } catch (error) {
    $('chat-status').textContent = error.message;
    $('chat-send').disabled = false;
  }
}

async function recordChat(text) {
  const item = chatItem;
  if (!item || !confirm('この返事を項目のやりとりに残しますか？')) return;
  try {
    await api(chatPath(item) + '/note', { text });
    notify('やりとりに残しました');
  } catch (error) {
    $('chat-status').textContent = error.message;
  }
}

$('chat-send').addEventListener('click', sendChat);
$('chat-input').addEventListener('keydown', event => {
  if (event.key === 'Enter' && (event.metaKey || event.ctrlKey) && !event.isComposing) {
    event.preventDefault();
    sendChat();
  }
});
editor.addEventListener('close', () => { clearTimeout(chatPoll); chatItem = null; });

function setSaving(busy) {
  saving = busy;
  for (const id of ['fields', 'save', 'cancel', 'dismiss', 'refresh']) $(id).disabled = busy;
  $('save').textContent = busy ? '保存中…' : editing ? '保存' : '追加';
}

$('form').addEventListener('submit', async event => {
  event.preventDefault();
  if (saving) return;
  const data = values();
  if (!data.title) {
    $('form-error').textContent = '題名を入力してください。';
    $('title').focus();
    return;
  }
  if (editing) {
    for (const key in data) if (data[key] === initial[key]) delete data[key];
    if (!Object.keys(data).length) return closeEditor();
    data.revision = editing.revision;
  }
  if (data.url) {
    try {
      const url = new URL(data.url);
      if (!['http:', 'https:'].includes(url.protocol)) throw new Error();
      data.url = url.href;
    } catch {
      $('form-error').textContent = 'http または https で始まるURLを入力してください。';
      $('url').focus();
      return;
    }
  }
  setSaving(true);
  let savedId;
  $('form-error').textContent = '';
  try {
    const saved = await api(editing ? itemPath(editing) : '/api/items', data);
    savedId = saved.id;
  } catch (error) {
    $('form-error').textContent = error.message;
    $('refresh').hidden = error.status !== 409;
    return;
  } finally {
    setSaving(false);
  }
  closeEditor();
  notify(editing ? '変更を保存しました' : '追加しました');
  await reload();
  if (data.status === 'waiting' && askMoved(savedId)) notify(askMessage);
});

$('kind').addEventListener('change', updateKind);
$('body-toggle').addEventListener('click', () => {
  const reading = $('body-view').hidden;
  showBody(reading);
  if (!reading) $('body').focus();
});
$('body').addEventListener('input', () => { $('body-toggle').hidden = !$('body').value.trim(); });
$('dismiss').addEventListener('click', closeEditor);
$('cancel').addEventListener('click', closeEditor);
editor.addEventListener('close', applyUpdate);
editor.addEventListener('cancel', event => {
  if (saving) event.preventDefault();
  else ++opening;
});
$('refresh').addEventListener('click', () => {
  if (confirm('入力中の変更を破棄して、最新版を読み込みますか？')) openEdit(editing);
});
$('new-item').addEventListener('click', () => openAdd('todo'));

for (const [key, label] of Object.entries(areas)) {
  const filter = button(key, label, () => { area = key; render(); }, 'filter');
  filter.dataset.area = key;
  filter.append(label);
  $('filters').append(filter);
}
try { $('closed').checked = localStorage.getItem('yarukoto-closed') === 'true'; } catch {}
try {
  const view = JSON.parse(sessionStorage.getItem(viewKey));
  sessionStorage.removeItem(viewKey);
  if (view && Object.hasOwn(areas, view.area)) {
    area = view.area;
    $('query').value = view.query;
    $('closed').checked = view.closed;
    restoreY = view.y;
  }
} catch {}
$('closed').addEventListener('change', () => {
  try { localStorage.setItem('yarukoto-closed', String($('closed').checked)); } catch {}
  render();
});
$('query').addEventListener('input', render);
document.addEventListener('keydown', event => {
  if (event.isComposing || event.defaultPrevented) return;
  if (editor.open) {
    if (event.key === 'Enter' && (event.metaKey || event.ctrlKey)) $('form').requestSubmit();
  } else if (event.key === '/' && event.target !== $('query') && !event.metaKey && !event.ctrlKey) {
    event.preventDefault();
    $('query').focus();
  }
});
window.addEventListener('beforeunload', event => {
  if (!pendingStatuses.size && !saving) return;
  event.preventDefault();
  event.returnValue = true;
});
window.addEventListener('focus', reload);
setInterval(reload, 30000);
reload();
