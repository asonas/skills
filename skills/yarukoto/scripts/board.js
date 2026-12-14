'use strict';

const $ = id => document.getElementById(id);
const labels = { doing: 'やってる', waiting: '待ち', todo: 'やる', proposed: '提案',
  habit: '習慣', 'read-later': 'あとで読む', snoozed: '寝かせ中', done: '完了', dropped: '取り消し' };
const areas = { all: 'すべて', work: '仕事', personal: '個人', unsorted: '未分類' };
const tasks = ['doing', 'waiting', 'todo', 'proposed'];
const closed = ['done', 'dropped'];
const editor = $('editor');
let snapshot = { items: [], today: '' };
let area = 'all';
let sequence = 0;
let timer;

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

async function api(path, body) {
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

async function reload() {
  const ticket = ++sequence;
  try {
    const data = await api('/api/items');
    if (ticket !== sequence) return;
    $('error').textContent = '';
    if (JSON.stringify(data) === JSON.stringify(snapshot)) return;
    snapshot = data;
    $('today').dateTime = data.today;
    $('today').textContent = new Date(data.today + 'T00:00:00').toLocaleDateString('ja-JP',
      { month: 'long', day: 'numeric', weekday: 'short' });
    render();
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

async function changeStatus(item, next, controls) {
  const inputs = controls.querySelectorAll('button, select');
  inputs.forEach(node => { node.disabled = true; });
  try {
    const done = next === 'done';
    await api(itemPath(item) + (done ? '/done' : '/status'), done ? {} : { status: next });
    notify(done ? '完了を記録しました' : '「' + labels[next] + '」に移動しました');
    await reload();
  } catch (error) {
    controls.querySelector('select').value = item.status;
    $('error').textContent = error.message;
    notify('状態を変更できませんでした');
  } finally {
    inputs.forEach(node => { node.disabled = false; });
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

function card(item) {
  const node = el('article', null, 'card');
  node.dataset.id = item.id;
  const top = el('div', null, 'card-top');
  const tag = el('span', null, 'tag');
  tag.dataset.area = item.area;
  tag.append(icon(item.area), areas[item.area]);
  top.append(tag);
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
  if (item.summary) node.append(el('p', item.summary, 'summary'));
  if (item.status === 'snoozed' && item.wake) {
    const { at, mail, calendar, slack, note } = item.wake;
    const conditions = [at, mail && 'メール: ' + mail, calendar && '予定: ' + calendar, slack && 'Slack: ' + slack, note];
    node.append(el('p', conditions.filter(Boolean).join(' / '), 'wake'));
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
  return node;
}

function band(key, items) {
  const section = el('section', null, tasks.includes(key) ? 'band' : 'band list');
  section.dataset.band = key;
  const header = el('div', null, 'band-top');
  const heading = el('h2');
  heading.append(icon(key), labels[key], el('span', items.length, 'count'));
  header.append(heading);
  const add = () => openAdd(key);
  const canAdd = !closed.includes(key) && key !== 'snoozed';
  if (canAdd && items.length) header.append(button('add', labels[key] + 'に追加', add));
  section.append(header);
  if (!items.length && canAdd) {
    const placeholder = button('add', labels[key] + 'に追加', add, 'placeholder');
    placeholder.append('追加');
    section.append(placeholder);
  } else if (!items.length) {
    section.append(el('p', 'まだありません', 'empty'));
  }
  for (const item of items) section.append(card(item));
  return section;
}

function render() {
  const items = snapshot.items.filter(item => $('closed').checked || !closed.includes(item.status));
  for (const filter of $('filters').children) {
    filter.hidden = filter.dataset.area === 'unsorted' && area !== 'unsorted' && !items.some(i => i.area === 'unsorted');
    filter.setAttribute('aria-pressed', String(filter.dataset.area === area));
  }
  const query = $('query').value.trim().toLocaleLowerCase();
  const keys = [...tasks, 'habit', 'read-later', 'snoozed'];
  if ($('closed').checked) keys.push(...closed);
  const groups = new Map(keys.map(key => [key, []]));
  for (const item of items) {
    if (area !== 'all' && item.area !== area) continue;
    if (query && ![item.title, item.summary, item.repo, item.url, ...item.watch]
      .some(text => text && String(text).toLocaleLowerCase().includes(query))) continue;
    const key = closed.includes(item.status) || item.status === 'snoozed' || item.kind === 'task' ? item.status : item.kind;
    groups.get(key)?.push(item);
  }
  const board = document.createDocumentFragment();
  for (const [key, rows] of groups) {
    if (!query || rows.length) board.append(band(key, rows));
  }
  if (!board.childElementCount) board.append(el('p', '一致するやることはありません', 'empty'));
  $('board').replaceChildren(board);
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
  try {
    const data = await api(itemPath(item));
    if (ticket === opening) showEditor(data);
  } catch (error) {
    if (ticket === opening) $(editor.open ? 'form-error' : 'error').textContent = error.message;
  }
}

function closeEditor() {
  ++opening;
  editor.close();
}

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
  $('form-error').textContent = '';
  try {
    await api(editing ? itemPath(editing) : '/api/items', data);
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
});

$('kind').addEventListener('change', updateKind);
$('dismiss').addEventListener('click', closeEditor);
$('cancel').addEventListener('click', closeEditor);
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
window.addEventListener('focus', reload);
setInterval(reload, 30000);
reload();
