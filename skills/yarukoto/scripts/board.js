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
let restoreFocus;
const expandedQuestions = new Map();
const expandedBands = new Map(closed.map(key => [key, true]));
const wideLayout = matchMedia('(min-width: 1400px)');
const singleLayout = matchMedia('(max-width: 860px)');
const mobileHeader = matchMedia('(max-width: 700px)');
let openMenu = null;
let bandNodes = new Map();
let lanes = [];
let hasLoaded = false;
let composing = false;
// ask_full carries the complete note while ask.question remains the numbering key.
const questionText = item => item.ask_full || item.ask?.question || '質問が書かれていません';
const questionValue = item => [item.ask.number, item.ask.question, item.ask_full];
const sameQuestion = (value, item) => JSON.stringify(value) === JSON.stringify(questionValue(item));

function focusPosition() {
  const active = document.activeElement;
  if (!$('board').contains(active)) return null;
  const row = active.closest('[data-id]');
  return { id: row?.dataset.id, band: (active.closest('[data-band]') || active.closest('[data-fold]'))?.dataset.band || active.closest('[data-fold]')?.dataset.fold,
    action: active.dataset.action, next: [...$('board').querySelectorAll('.question')]
      .map(node => node.dataset.id).slice([...$('board').querySelectorAll('.question')].indexOf(row) + 1) };
}

function restorePosition(position) {
  if (!position || editor.open || document.activeElement === $('query')) return;
  const rows = [...$('board').querySelectorAll('[data-id]')];
  const scopes = position.id ? rows.filter(row => row.dataset.id === position.id) :
    [...$('board').querySelectorAll('[data-band]')].filter(row => row.dataset.band === position.band);
  if (!position.id) scopes.push(...[...$('board').querySelectorAll('[data-fold]')].filter(row => row.dataset.fold === position.band));
  const target = scopes.flatMap(scope => [...scope.querySelectorAll('[data-action]')])
    .find(node => node.dataset.action === position.action && !node.disabled && !node.closest('[hidden]'));
  const next = (position.next || []).map(id => rows.find(row => row.dataset.id === id && row.classList.contains('question')))
    .find(Boolean);
  (target || next?.querySelector('.question-toggle') || $('board').querySelector('h2'))?.focus({ preventScroll: true });
}

function safeReason(error) {
  return error.status ? error.message :
    '接続を確認して、もう一度お試しください。';
}

function showLoadError(error) {
  const retry = el('button', '再読み込み');
  retry.type = 'button';
  retry.addEventListener('click', reload);
  const message = el('div', null, 'error-message');
  message.append(el('strong', 'ボードを読み込めませんでした'), el('p', safeReason(error)));
  $('error').replaceChildren(message, retry);
  if (!hasLoaded) $('board').replaceChildren();
}

function closeMenu(returnFocus = false) {
  if (!openMenu) return;
  const { trigger, panel } = openMenu;
  panel.hidden = true;
  trigger.setAttribute('aria-expanded', 'false');
  openMenu = null;
  if (returnFocus) trigger.focus({ preventScroll: true });
}

function placeMenu() {
  if (!openMenu) return;
  const { trigger, panel } = openMenu;
  const rect = trigger.getBoundingClientRect();
  panel.style.maxHeight = Math.max(44, innerHeight - 16) + 'px';
  panel.style.left = Math.max(8, Math.min(rect.right - panel.offsetWidth, innerWidth - panel.offsetWidth - 8)) + 'px';
  panel.style.top = Math.max(8, Math.min(rect.bottom, innerHeight - panel.offsetHeight - 8)) + 'px';
}

function toggleMenu(trigger, panel) {
  const wasOpen = openMenu?.trigger === trigger;
  closeMenu();
  if (wasOpen) return;
  panel.hidden = false;
  trigger.setAttribute('aria-expanded', 'true');
  openMenu = { trigger, panel };
  placeMenu();
}

function measurePreviews() {
  for (const preview of $('board').querySelectorAll('.question-text')) {
    const hint = preview.parentElement.querySelector('.full-hint');
    const row = preview.closest('.question');
    hint.hidden = row.classList.contains('expanded') || (!row.dataset.continued && preview.scrollHeight <= preview.clientHeight + 1);
  }
}
const previewObserver = new ResizeObserver(measurePreviews);

function placeBands() {
  if (!lanes.length) return;
  const active = document.activeElement;
  const x = scrollX, y = scrollY;
  const [left, middle, right] = lanes;
  const move = (container, keys) => {
    for (const key of keys) {
      const node = bandNodes.get(key);
      if (node) container.append(node);
    }
  };
  move(left, ['asks', 'folds']);
  if (singleLayout.matches) move(left, ['todo', 'doing', 'proposed', 'waiting']);
  else if (wideLayout.matches) {
    move(middle, ['todo', 'proposed']);
    move(right, ['doing', 'waiting']);
  } else move(middle, ['todo', 'doing', 'proposed', 'waiting']);
  for (const lane of lanes) lane.hidden = !lane.childElementCount;
  $('board').classList.toggle('no-left', left.hidden);
  $('board').classList.toggle('three-columns', wideLayout.matches);
  if (active && active !== document.body && active.isConnected) active.focus({ preventScroll: true });
  window.scrollTo(x, y);
  measurePreviews();
}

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
    sessionStorage.setItem(viewKey, JSON.stringify({ area, query, closed: $('closed').checked, y: window.scrollY, questions: [...expandedQuestions], bands: [...expandedBands], focus: focusPosition(), menu: openMenu?.trigger.closest('[data-id]')?.dataset.id }));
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
    hasLoaded = true;
    $('today').dateTime = data.today;
    const date = new Date(data.today + 'T00:00:00');
    $('today').textContent = (date.getMonth() + 1) + '/' + date.getDate() +
      '（' + date.toLocaleDateString('ja-JP', { weekday: 'short' }) + '）';
    render();
    if (restoreY != null) {
      window.scrollTo(0, restoreY);
      restoreY = null;
    }
  } catch (error) {
    if (ticket === sequence) showLoadError(error);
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
    action.dataset.action = 'status-primary';
    action.append(start ? '開始' : '完了');
    group.append(action);
  }
  const picker = el('label', null, 'picker');
  picker.append('状態');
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
  select.dataset.action = 'status';
  picker.append(select);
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
  label.textContent = days > 0 ? days + ' 日過ぎ（' + date + '）' : days === 0 ? '今日（' + date + '）' : days === -1 ? '明日（' + date + '）' : date;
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

function itemMeta(item, includeCategory = true) {
  const meta = el('div', null, 'meta');
  if (/^\d{4}-\d{2}-\d{2}$/.test(item.due)) meta.append(dateLabel(item.due));
  if (includeCategory) {
    if (item.status === 'doing') {
      const owner = el('span', null, 'owner');
      if (item.owner === 'asonas') owner.append(icon('personal'));
      owner.append(item.owner === 'asonas' ? '自分' : '担当不明');
      meta.append(owner);
    }
    meta.append(el('span', areas[item.area] || areas.unsorted));
    if (item.repo) meta.append(el('span', item.repo));
  }
  let index = 0;
  for (const value of new Set([item.url, ...(item.watch || [])])) {
    const anchor = value && link(value);
    if (anchor) {
      anchor.dataset.action = 'link-' + index++;
      meta.append(anchor);
    }
  }
  return meta;
}

// Classify only explicit headings; never infer meaning from prose.
function questionKind(label) {
  if (/^(判断を求める|決めてほしい(?:事|こと)|決める(?:事|こと)|質問)$/.test(label)) return 'decision';
  if (/^(選択肢|候補)$/.test(label)) return 'options';
  if (/^(推奨|おすすめ)$/.test(label)) return 'recommendation';
  return 'other';
}

// Scan each line once and retain exact source ranges for lossless rendering.
function questionParts(text) {
  text = String(text || '');
  if (!text) return [];
  const heading = /([^\s。:：、「」()（）]{2,12}(?:（[^）\n]*）|\([^）)\n]*\))?)(?::(?=\s|$)|：(?!\d))/uy;
  const option = /(?:[（(]([A-Z])[）)]|([A-Z])(?:案|（推奨）|\(推奨\))?(?::(?=\s|$)|：(?!\d)|\.(?=\s|$)|\)))/uy;
  const candidates = [];
  let scope = 'decision', optionLine = false;
  let offset = 0;
  for (const line of text.split('\n')) {
    const prefix = line.match(/^[ \t]*(?:- |・)?/)[0];
    optionLine = false;
    let sentence = false;
    for (let i = prefix.length; i < line.length; i++) {
      const lineStart = i === prefix.length;
      heading.lastIndex = i;
      const h = (lineStart || (sentence && !optionLine)) && heading.exec(line);
      if (h) {
        const label = h[1].replace(/[（(].*$/, '');
        scope = questionKind(label);
        candidates.push({start: offset + (lineStart ? 0 : i), label, marker: (lineStart ? prefix : '') + h[0], kind: 'heading'});
        i += h[0].length - 1; sentence = false; continue;
      }
      option.lastIndex = i;
      const allowed = lineStart || (!optionLine && (scope === 'options' ? /[\s。？！?!、，,；;]/.test(line[i - 1] || '') : scope === 'decision' && sentence));
      const o = allowed && option.exec(line);
      if (o) {
        candidates.push({start: offset + (lineStart ? 0 : i), letter: o[1] || o[2], marker: (lineStart ? prefix : '') + o[0], kind: 'option'});
        if (lineStart) optionLine = true;
        i += o[0].length - 1; sentence = false; continue;
      }
      if (!/\s/.test(line[i])) sentence = /[。？！]/.test(line[i]) || (/[?!]/.test(line[i]) && /\s/.test(line[i + 1] || ''));
    }
    offset += line.length + 1;
  }
  const groups = [];
  let group = [];
  for (const c of candidates) {
    if (c.kind === 'heading') { if (group.length) groups.push(group); group = []; }
    else group.push(c);
  }
  if (group.length) groups.push(group);
  let valid = groups.filter(g => g.length >= 2 && g.every((c, i) => c.letter === String.fromCharCode(65 + i)));
  if (valid.length > 1) valid = valid.filter(g => {
    const previous = candidates.slice(0, candidates.indexOf(g[0])).filter(c => c.kind === 'heading').at(-1);
    return previous && questionKind(previous.label) === 'options';
  });
  const accepted = new Set(valid.length === 1 ? valid[0] : []);
  const beginsWithOption = candidates[0]?.kind === 'option' && !text.slice(0, candidates[0].start).trim();
  const cuts = candidates.filter(c => c.kind === 'heading' || (!beginsWithOption && accepted.has(c)));
  if (!cuts.length || cuts[0].start !== 0) cuts.unshift({start: 0, kind: 'text', marker: ''});
  return cuts.map((c, i) => ({...c, end: cuts[i + 1]?.start ?? text.length, text: text.slice(c.start, cuts[i + 1]?.start ?? text.length)}));
}

// Promote only explicit decision material; leave supporting evidence in source order.
function questionLayout(text) {
  const parts = questionParts(text);
  const decisions = parts.filter(p => questionKind(p.label) === 'decision');
  const recommendations = parts.filter(p => questionKind(p.label) === 'recommendation');
  const choices = parts.filter(p => questionKind(p.label) === 'options');
  const ambiguous = decisions.length > 1 || recommendations.length > 1 || choices.length > 1;
  const first = (!ambiguous && decisions[0]) || parts[0];
  const options = parts.filter(p => p.kind === 'option');
  const promoted = new Set();
  if (!ambiguous) {
    for (const part of [...choices, ...options, ...recommendations]) {
      if (part !== first) promoted.add(part);
    }
    const before = parts[parts.indexOf(options[0]) - 1];
    if (before && before !== first && before.kind === 'heading' && !before.text.slice(before.marker.length).trim()) {
      const following = [...promoted];
      promoted.clear();
      for (const part of following) {
        if (part === options[0]) promoted.add(before);
        promoted.add(part);
      }
    }
  }
  const body = first ? first.text.slice((first.marker || '').length).trim() : '';
  const lines = body.split('\n');
  const title = lines.shift() || (first?.marker || '').trim();
  const label = body ? first?.marker || '' : '';
  const recommendation = recommendations.length === 1 ? recommendations[0].text.slice(recommendations[0].marker.length).trim() : '';
  const match = recommendation.match(/^(?:[（(]([A-Z])[）)]|([A-Z]))(?:案)?(?=[。．.(（\n]|$)/u);
  const decision = [...promoted];
  const rest = parts.filter(part => part !== first && !promoted.has(part));
  return {label, decision, rest, title, remainder: lines.join('\n').trim(), plain: (title.match(/[。？！]/g) || []).length >= 3,
    recommended: !ambiguous && match && options.some(p => p.letter === (match[1] || match[2])) ? match[1] || match[2] : null};
}

// Build decision and supporting sections from literal text, omitting empty containers.
function questionDetail(layout) {
  const decision = el('div', null, 'question-decision');
  const rest = el('div', null, 'question-rest');
  if (layout.remainder) decision.append(el('p', layout.remainder, 'question-paragraph'));
  let list = null;
  for (const part of [...layout.decision, ...layout.rest]) {
    const container = layout.decision.includes(part) ? decision : rest;
    if (part.kind === 'option') {
      if (!list) { list = el('ul', null, 'question-options'); list.setAttribute('role', 'list'); container.append(list); }
      const row = el('li', null, 'question-option');
      const body = el('span', null, 'option-body');
      if (layout.recommended === part.letter && !part.marker.includes('推奨')) body.append(el('span', '推奨', 'recommended'), '　');
      body.append(part.text.slice(part.marker.length).trim());
      row.append(el('span', part.marker, 'option-mark'), body); list.append(row);
    } else {
      list = null;
      const section = el('div', null, 'question-part' + (questionKind(part.label) === 'recommendation' ? ' recommendation' : ''));
      if (part.marker) section.append(el('p', part.marker, 'question-label'));
      const content = part.text.slice((part.marker || '').length).trim();
      if (content) section.append(el('p', content));
      container.append(section);
    }
  }
  return [decision, rest].filter(node => node.children.length);
}

// Keep destination labels readable without changing other cards' links.
function destination(anchor) {
  const url = new URL(anchor.href);
  const github = url.hostname === 'github.com' && url.pathname.match(/^\/([^/]+\/[^/]+)\/(issues|pull)\/(\d+)/);
  return github ? github[1] + (github[2] === 'pull' ? ' PR #' : ' Issue #') + github[3] : url.host + url.pathname.replace(/\/$/, '') + url.search;
}

function setQuestionOpen(node, item, opened, remember = true) {
  const toggle = node.querySelector('.question-toggle');
  toggle.setAttribute('aria-expanded', String(opened));
  node.querySelector('.question-detail').hidden = !opened;
  node.classList.toggle('expanded', opened);
  if (opened) {
    if (remember) {
      expandedQuestions.delete(item.id);
      expandedQuestions.set(item.id, questionValue(item));
    }
    node.removeAttribute('draggable');
  } else {
    if (remember) expandedQuestions.delete(item.id);
    node.draggable = true;
  }
  measurePreviews();
}

function card(item) {
  const question = inAsks(item);
  const node = el('article', null, question ? 'card question' : 'card');
  node.dataset.id = item.id;
  const edit = button('edit', question ? '項目を編集' : '編集', () => openEdit(item), 'edit-action');
  edit.append(question ? '項目を編集' : '編集');
  edit.dataset.action = 'edit';
  edit.setAttribute('aria-haspopup', 'dialog');
  if (question) {
    const toggle = el('button', null, 'question-toggle');
    toggle.type = 'button';
    toggle.dataset.action = 'question';
    const detail = el('div', null, 'question-detail');
    detail.id = 'question-' + item.id;
    detail.hidden = true;
    toggle.setAttribute('aria-controls', detail.id);
    const meta = el('span', null, 'question-meta');
    if (item.ask.number != null) meta.append(el('span', '質問 ' + item.ask.number, 'question-number'));
    meta.append(el('span', areas[item.area] || areas.unsorted));
    if (item.repo) meta.append(el('span', item.repo));
    if (item.status === 'doing') meta.append(el('span', 'やってる'));
    const layout = questionLayout(questionText(item));
    const head = el('div', null, 'question-head');
    const preview = el('p', null, 'question-text' + (layout.plain ? ' plain' : ''));
    preview.id = 'question-text-' + item.id;
    if (layout.label) preview.append(el('span', layout.label, 'question-label'), ' ');
    preview.append(layout.title);
    toggle.setAttribute('aria-labelledby', preview.id);
    const hint = el('span', '全文を表示', 'full-hint');
    const caption = el('p', null, 'question-caption');
    caption.append(el('span', '項目: ' + item.title, 'question-title'), hint);
    toggle.append(icon('arrow'));
    const flip = () => setQuestionOpen(node, item, toggle.getAttribute('aria-expanded') !== 'true');
    toggle.addEventListener('click', event => { event.stopPropagation(); flip(); });
    head.addEventListener('click', () => { if (!window.getSelection()?.toString()) flip(); });
    head.append(meta, preview, caption, toggle);
    detail.append(...questionDetail(layout));
    node.dataset.continued = detail.children.length ? 'true' : '';
    const metadata = itemMeta(item, false);
    for (const anchor of metadata.querySelectorAll('a')) {
      anchor.textContent = destination(anchor);
    }
    if (metadata.children.length) detail.append(metadata);
    const controls = el('div', null, 'question-actions');
    controls.append(edit, actions(item));
    detail.append(controls);
    node.append(head, detail);
    setQuestionOpen(node, item, expandedQuestions.has(item.id), false);
  } else {
    const title = el('button', item.title, 'title');
    title.type = 'button';
    title.dataset.action = 'title';
    title.setAttribute('aria-haspopup', 'dialog');
    title.addEventListener('click', () => openEdit(item));
    const menu = el('div', null, 'menu');
    menu.id = 'menu-' + item.id;
    menu.hidden = true;
    menu.append(edit, actions(item));
    const more = button('more', '「' + item.title + '」の操作', () => toggleMenu(more, menu));
    more.dataset.action = 'more';
    more.classList.add('card-more');
    more.setAttribute('aria-expanded', 'false');
    more.setAttribute('aria-controls', menu.id);
    node.append(title, more, menu, itemMeta(item));
    if (item.kind === 'habit') {
      node.append(el('p', (item.cycle === 'weekly' ? '毎週' : '毎日') +
        (item.state === 'done' ? (item.cycle === 'weekly' ? ' · 今週は完了' : ' · 今日は完了') : ''), 'wake'));
    }
  }
  if (item.ask_unknown) node.append(el('p', item.ask_unknown === 'listing' ?
    'リードの質問を確認できません' : 'リードの質問は別のマシンで確認できます', 'wake'));
  if (item.status === 'snoozed' && item.wake) {
    const { at, mail, calendar, slack, note } = item.wake;
    node.append(el('p', [at, mail && 'メール: ' + mail, calendar && '予定: ' + calendar,
      slack && 'Slack: ' + slack, note].filter(Boolean).join(' / '), 'wake'));
  }
  if (item.kind === 'task') {
    if (!question) node.draggable = true;
    let blockedDrag = false;
    node.addEventListener('pointerdown', event => {
      blockedDrag = Boolean(event.target.closest('a, select, .menu, .card-more, .edit-action, .actions'));
    });
    node.addEventListener('dragstart', event => {
      if (blockedDrag || pendingStatuses.has(item.id) || node.classList.contains('expanded') ||
          event.target.closest('a, select, .menu')) {
        event.preventDefault();
        return;
      }
      dragging = { item, controls: node.querySelector('.actions') };
      closeMenu();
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
  const error = statusErrors.get(item.id);
  if (error && error.status === item.status) node.append(el('p', error.message, 'status-error'));
  else statusErrors.delete(item.id);
  return node;
}

function band(key, items, unknown = 0, folded = false) {
  const section = el('section', null, 'band' + (key === 'asks' ? ' asks' : ''));
  section.dataset.band = key;
  const header = el('div', null, 'band-top');
  if (folded) header.dataset.fold = key;
  const heading = el('h2');
  heading.id = 'heading-' + key;
  section.setAttribute('aria-labelledby', heading.id);
  heading.tabIndex = -1;
  heading.dataset.action = 'heading';
  const content = el('div', null, 'band-content');
  content.id = 'band-' + key;
  const canAdd = !closed.includes(key) && !['snoozed', 'asks'].includes(key);
  const label = [icon(key), labels[key], el('span', items.length, 'count')];
  if (folded) {
    const toggle = el('button', null, 'band-toggle');
    toggle.type = 'button';
    toggle.dataset.action = 'band-toggle';
    toggle.append(...label, icon('arrow'));
    toggle.setAttribute('aria-controls', content.id);
    const setOpen = opened => {
      content.hidden = !opened;
      toggle.setAttribute('aria-expanded', String(opened));
    };
    const searching = Boolean($('query').value.trim());
    setOpen(searching || expandedBands.get(key) === true);
    toggle.addEventListener('click', () => {
      if (searching) return;
      const opened = content.hidden;
      expandedBands.set(key, opened);
      setOpen(opened);
    });
    heading.append(toggle);
  } else heading.append(...label);
  header.append(heading);
  if (key === 'asks' && items.length) header.append(el('span', '質問を開いて、端末で回答', 'asks-hint'));
  if (canAdd) {
    const add = button('add', labels[key] + 'に追加', () => openAdd(key), 'band-add');
    add.append('追加');
    add.dataset.action = 'add';
    if (folded) {
      const contentHeader = el('div', null, 'fold-content-top');
      contentHeader.append(el('h3', labels[key]), add);
      content.append(contentHeader);
    } else header.append(add);
  }
  if (folded && !canAdd) {
    const contentHeader = el('div', null, 'fold-content-top');
    contentHeader.append(el('h3', labels[key]));
    content.prepend(contentHeader);
  }
  section.append(header, content);
  if (!items.length && key === 'asks') {
    section.classList.add('empty-asks');
    content.append(el('p', unknown ? '確認できた判断待ちはありません。確認できないリードが ' + unknown + ' 件あります' : '判断待ちはありません', 'wake'));
  } else if (!items.length) section.classList.add('empty-band');
  for (const item of items) content.append(card(item));
  if (key === 'asks' && items.length && unknown) content.append(el('p', '確認できないリードが ' + unknown + ' 件あります', 'wake'));
  if (key === 'asks' || tasks.includes(key) || closed.includes(key)) {
    const automatic = () => dragging && (key === 'asks' || (inAsks(dragging.item) && dragging.item.status === key));
    const accepts = () => dragging && dragging.item.status !== key;
    section.addEventListener('dragover', event => {
      if (automatic()) { event.preventDefault(); return; }
      if (!accepts()) return;
      event.preventDefault();
      event.dataTransfer.dropEffect = 'move';
      section.classList.add('drop-target');
    });
    section.addEventListener('dragleave', event => {
      if (!section.contains(event.relatedTarget)) section.classList.remove('drop-target');
    });
    section.addEventListener('drop', event => {
      if (automatic()) {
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
  if (dragging) return;
  const position = focusPosition() || restoreFocus;
  restoreFocus = null;
  const x = scrollX, y = scrollY;
  const menuId = openMenu?.trigger.closest('[data-id]')?.dataset.id || position?.menu;
  if (menuId) closeMenu();
  previewObserver.disconnect();
  for (const [id, value] of expandedQuestions) {
    const item = snapshot.items.find(row => row.id === id);
    if (!item || (!item.ask_unknown && (!inAsks(item) || !sameQuestion(value, item))) ||
        (inAsks(item) && !sameQuestion(value, item))) expandedQuestions.delete(id);
  }
  const items = snapshot.items.filter(item => $('closed').checked || !closed.includes(item.status));
  for (const filter of $('filters').children) filter.setAttribute('aria-pressed', String(filter.dataset.area === area));
  const query = $('query').value.trim().toLocaleLowerCase();
  const keys = [...(snapshot.items.every(item => Object.hasOwn(item, 'ask')) ? ['asks'] : []), ...tasks, 'habit', 'read-later', 'snoozed', ...($('closed').checked ? closed : [])];
  const groups = new Map(keys.map(key => [key, []]));
  let unknown = 0;
  for (const item of items) {
    if (area !== 'all' && item.area !== area) continue;
    if (query && ![item.ask_full, item.ask?.question, item.title, item.summary, item.repo, item.url, ...(item.watch || [])]
      .some(text => text && String(text).toLocaleLowerCase().includes(query))) continue;
    if (item.ask_unknown) unknown++;
    const key = inAsks(item) ? 'asks' : closed.includes(item.status) || item.status === 'snoozed' || item.kind === 'task' ? item.status : item.kind;
    groups.get(key)?.push(item);
  }
  bandNodes = new Map();
  const folds = el('div', null, 'folds');
  const foldButtons = el('div', null, 'fold-buttons');
  folds.append(foldButtons);
  for (const [key, rows] of groups) {
    if (query && !rows.length && !(key === 'asks' && unknown)) continue;
    const folded = !['asks', ...tasks].includes(key);
    const section = band(key, rows, unknown, folded);
    if (folded) {
      foldButtons.append(section.querySelector('.band-top'));
      folds.append(section);
    }
    else bandNodes.set(key, section);
  }
  if (foldButtons.childElementCount) bandNodes.set('folds', folds);
  lanes = Array.from({ length: 3 }, () => el('div', null, 'lane'));
  $('board').replaceChildren(...lanes);
  placeBands();
  if (!bandNodes.size) {
    const empty = el('div', null, 'search-empty');
    const heading = el('h2', '「' + $('query').value.trim() + '」に一致する項目はありません');
    heading.tabIndex = -1;
    const clear = el('button', '検索をクリア');
    clear.type = 'button';
    clear.addEventListener('click', () => { $('query').value = ''; render(); $('query').focus(); });
    empty.append(icon('search'), heading, clear);
    $('board').replaceChildren(empty);
  }
  if (menuId) {
    const row = [...$('board').querySelectorAll('[data-id]')].find(row => row.dataset.id === menuId);
    if (row?.querySelector('.card-more')) toggleMenu(row.querySelector('.card-more'), row.querySelector('.menu'));
  }
  restorePosition(position);
  for (const preview of $('board').querySelectorAll('.question-text')) previewObserver.observe(preview);
  window.scrollTo(x, y);
  measurePreviews();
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
  $('heading').textContent = editing ? '項目を編集' : 'やることを追加';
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
    if (ticket === opening) {
      if (editor.open) $('form-error').textContent = '項目を編集できませんでした。' + safeReason(error);
      else $('error').replaceChildren(el('strong', '項目を編集できませんでした'),
        el('p', '項目の詳細を取得できませんでした。' + safeReason(error)));
    }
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
  if (saving || composing) event.preventDefault();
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
    restoreFocus = view.focus;
    for (const [id, value] of view.questions || []) expandedQuestions.set(id, value);
    for (const [key, value] of view.bands || []) expandedBands.set(key, value);
    if (view.menu) restoreFocus = { ...restoreFocus, menu: view.menu };
  }
} catch {}
$('closed').addEventListener('change', () => {
  try { localStorage.setItem('yarukoto-closed', String($('closed').checked)); } catch {}
  render();
});
function setSearchOpen(opened) {
  $('search-field').classList.toggle('search-open', opened);
  $('search-toggle').setAttribute('aria-expanded', String(opened));
  $('search-toggle').setAttribute('aria-label', opened ?
    ($('query').value ? '検索欄へ移動' : '検索欄を畳む') : '検索欄を表示');
}

function showSearch() {
  setSearchOpen(true);
  $('query').focus();
}

function updateHeader() {
  const active = document.activeElement;
  const label = $('closed').closest('label');
  (mobileHeader.matches ? $('header-menu') : $('closed-slot')).append(label);
  if (!mobileHeader.matches && openMenu?.trigger === $('header-more')) closeMenu();
  $('closed-label').textContent = mobileHeader.matches ?
    '完了・取り消し: ' + ($('closed').checked ? '表示' : '非表示') : '完了・取り消しも表示';
  if (active === $('closed')) active.focus({ preventScroll: true });
}
$('query').addEventListener('input', () => {
  setSearchOpen(Boolean($('query').value) || $('search-field').classList.contains('search-open'));
  render();
});
$('search-toggle').addEventListener('click', () => {
  if (!$('query').value && $('search-field').classList.contains('search-open')) {
    setSearchOpen(false);
    $('search-toggle').focus();
  } else {
    showSearch();
  }
});
$('header-more').addEventListener('click', () => toggleMenu($('header-more'), $('header-menu')));
$('closed').addEventListener('change', updateHeader);
document.addEventListener('click', event => {
  if (openMenu && !openMenu.panel.contains(event.target) && !openMenu.trigger.contains(event.target)) closeMenu();
});
document.addEventListener('focusin', event => {
  if (openMenu && !openMenu.panel.contains(event.target) && !openMenu.trigger.contains(event.target)) closeMenu();
});
document.addEventListener('keydown', event => {
  if (composing || event.isComposing || event.defaultPrevented) return;
  if (event.key === 'Escape') {
    if (event.target === $('query')) return;
    if (openMenu) {
      event.preventDefault();
      closeMenu(true);
      return;
    }
    if (editor.open) return;
    const focused = document.activeElement.closest('.question.expanded');
    const id = focused?.dataset.id || [...expandedQuestions.keys()].reverse().find(id =>
      [...$('board').querySelectorAll('.question.expanded')].some(row => row.dataset.id === id));
    const row = [...$('board').querySelectorAll('.question')].find(row => row.dataset.id === id);
    if (row) {
      event.preventDefault();
      setQuestionOpen(row, snapshot.items.find(item => item.id === id), false);
      row.querySelector('.question-toggle').focus({ preventScroll: true });
    }
  } else if (editor.open) {
    if (event.key === 'Enter' && (event.metaKey || event.ctrlKey)) $('form').requestSubmit();
  } else if (event.key === '/' && !event.metaKey && !event.ctrlKey && !event.altKey && !event.shiftKey &&
      !event.target.closest('input, textarea, select, [contenteditable]')) {
    event.preventDefault();
    showSearch();
  }
});
document.addEventListener('compositionstart', () => { composing = true; });
document.addEventListener('compositionend', () => { composing = false; });
for (const media of [wideLayout, singleLayout]) media.addEventListener('change', placeBands);
mobileHeader.addEventListener('change', updateHeader);
window.addEventListener('resize', placeMenu);
window.addEventListener('scroll', placeMenu, true);
updateHeader();
if ($('query').value) setSearchOpen(true);
window.addEventListener('beforeunload', event => {
  if (!pendingStatuses.size && !saving) return;
  event.preventDefault();
  event.returnValue = true;
});
window.addEventListener('focus', reload);
setInterval(reload, 30000);
reload();
