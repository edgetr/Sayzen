import { buildNotes } from './notes.mjs';

const $ = id => document.getElementById(id);
const { strings:t, demo, selection } = await window.command('init');
for (const node of document.querySelectorAll('[data-i]')) node.textContent = t[node.dataset.i];
$('title').textContent = demo ? t.demo : t.live;
$('intro').textContent = demo ? t.practice : t.intro;
$('link').placeholder = t.url;
$('link').hidden = demo;
$('join').textContent = demo ? t.try : t.join;
$('scratch').placeholder = t.placeholder;
let notice = t.notice;
$('message').value = notice;
$('local').hidden = !!selection;
$('options').hidden = !selection;
$('provider').textContent = t.provider + ' ' + selection;
function options() {
  const ai = !!selection && $('ai').checked;
  $('public').hidden = !ai;
  const providers = [...new Set(selection?.split(' / ').map(name => name.split(' ')[0]))].join(' and ');
  const updated = ai ? t.aiNotice.replace('{providers}', providers) + ($('replies').checked ? ' ' + t.chatNotice : '') : t.notice;
  if ($('message').value === notice) $('message').value = updated;
  notice = updated;
}
$('ai').onchange = options;
$('replies').onchange = () => {
  if (phase === 'active') window.command('replies', $('replies').checked);
  else options();
};
options();
$('message').setAttribute('aria-label', t.chat);
$('filter').setAttribute('aria-label', t.all);
const turns = new Map(), pinned = new Set(), dismissed = new Set();
let notes = buildNotes([]), last = null, until = null, phase = 'entry';
const categories = ['decisions','actions','questions'];
const stamp = n => [Math.floor(n / 60), Math.floor(n % 60)].map(v => String(v).padStart(2,'0')).join(':');
const node = (tag, text) => {
  const el = document.createElement(tag);
  el.textContent = text;
  return el;
};
function button(label, onClick) {
  const b = node('button', label);
  b.onclick = onClick;
  return b;
}
function highlights() {
  const groups = [['pinned', Array.from(pinned)]];
  for (const key of categories) {
    groups.push([key, notes[key].filter(id => !pinned.has(id) && !dismissed.has(id))]);
  }
  return groups.filter(([,ids]) => ids.length);
}
function source(turn) { return stamp(turn.start) + '  ' + turn.speaker; }

// Reuse visible rows while a caption evolves. Replacing the entire list on each
// partial caption loses text selections, keyboard focus and clicks in progress.
function renderRows(parent, entries) {
  const old = new Map(Array.from(parent.children, el => [el.dataset.key, el]));
  let pos = 0;
  for (const {key, make, text} of entries) {
    const row = old.get(key) ?? make();
    old.delete(key);
    row.dataset.key = key;
    if (text != null) {
      const p = row.querySelector('p');
      if (p.textContent !== text) p.textContent = text;
    }
    const next = parent.children[pos++];
    if (next !== row) parent.insertBefore(row, next ?? null);
  }
  for (const row of old.values()) row.remove();
}

function jump(id) {
  $('filter').value = '';
  until = Math.min(turns.size, Number(id) + 5);
  drawTranscript();
  const target = $('turn-' + id);
  target?.focus({preventScroll:true});
  target?.scrollIntoView({block:'center'});
}

function highlight(id) {
  const row = node('article','');
  const quote = button('', () => jump(id));
  quote.className = 'quote';
  quote.append(node('small', source(turns.get(id))), node('p',''));
  const remove = button('×', () => {
    if (!pinned.delete(id)) dismissed.add(id);
    else $('turn-' + id)?.remove();
    draw();
  });
  remove.setAttribute('aria-label', pinned.has(id) ? t.unpin : t.remove);
  row.append(quote, remove);
  return row;
}

const displayLimits = new Map();
function drawHighlights() {
  const entries = [];
  for (const [key, ids] of highlights()) {
    entries.push({key, make:() => node('h3', t[key])});
    const limit = displayLimits.get(key) ?? 12;
    for (const id of ids.slice(-limit).reverse()) {
      entries.push({key:key + id, text:turns.get(id).text, make:() => highlight(id)});
    }
    if (ids.length > limit) entries.push({key:key + '-more', make:() => button(t.earlier, () => {
      displayLimits.set(key, (displayLimits.get(key) ?? 12) + 12);
      drawHighlights();
    })});
  }
  if (!entries.length) entries.push({key:'empty', make:() => node('small', t.empty)});
  renderRows($('ideas'), entries);
}

function transcriptRow(id) {
  const row = node('article', '');
  row.id = 'turn-' + id;
  row.tabIndex = -1;
  const content = node('div', '');
  content.append(node('small', source(turns.get(id))), node('p',''));
  const pin = button('', () => {
    if (!pinned.delete(id)) pinned.add(id);
    stylePin();
    drawHighlights();
  });
  function stylePin() {
    pin.textContent = pinned.has(id) ? '−' : '+';
    pin.setAttribute('aria-label', pinned.has(id) ? t.unpin : t.keep);
  }
  stylePin();
  row.append(content, pin);
  return row;
}

function drawTranscript() {
  const stream = $('transcript');
  const pane = stream.parentElement;
  const follow = until == null && pane.scrollTop + pane.clientHeight >= pane.scrollHeight - 32;
  const choice = $('filter').value;
  const ids = choice ? notes.speakers.find(item => item.name === choice)?.ids ?? [] : null;
  const length = ids?.length ?? turns.size;
  const end = Math.min(length, until ?? length);
  const begin = Math.max(0, end - 50);
  $('history').hidden = length <= 50 && until == null;
  $('prev').disabled = !begin;
  $('prev').onclick = () => { until = begin; drawTranscript(); pane.scrollTop = 0; };
  $('next').onclick = () => { until = null; drawTranscript(); pane.scrollTop = pane.scrollHeight; };
  const entries = [];
  for (let i = begin; i < end; i++) {
    const id = ids ? ids[i] : String(i + 1);
    entries.push({key:id, text:turns.get(id).text, make:() => transcriptRow(id)});
  }
  renderRows(stream, entries);
  if (follow) pane.scrollTop = pane.scrollHeight;
}
function draw() {
  const filter = $('filter');
  const names = notes.speakers.map(item => item.name);
  if (filter.length !== names.length + 1 || names.some((name,i) => filter.options[i+1].value !== name)) {
    const selected = filter.value;
    filter.replaceChildren(new Option(t.all,''), ...names.map(name => new Option(name,name)));
    filter.value = names.includes(selected) ? selected : '';
  }
  drawHighlights();
  drawTranscript();
}
$('filter').onchange = () => { until = null; drawTranscript(); };
function plainText(includeTranscript) {
  const lines = [$('title').textContent, $('status').textContent, '', $('scratch').value];
  if ($('recap').textContent) lines.push('', t.recap, $('recap').textContent);
  for (const [key, ids] of highlights()) {
    lines.push('', t[key]);
    for (const id of ids) {
      const turn = turns.get(id);
      lines.push(source(turn), turn.text);
    }
  }
  if (includeTranscript) {
    lines.push('', t.transcript);
    for (const turn of turns.values()) lines.push(source(turn), turn.text);
  }
  return lines.join('\n');
}
for (const key of ['copy','copyAll']) $(key).onclick = async () => {
  try {
    await navigator.clipboard.writeText(plainText(key === 'copyAll'));
    $('feedback').textContent = t.copied;
    setTimeout(() => $('feedback').textContent = '', 2000);
  } catch { $('feedback').textContent = t.copyFailed; }
};
$('join').onclick = () => window.command('join', $('link').value);
$('start').onclick = () => window.command('start', {ai:!!selection && $('ai').checked, replies:$('replies').checked});
$('leave').onclick = () => window.command('leave');
$('message').oninput = () => { $('send').disabled = !$('message').value.trim(); $('sent').textContent = ''; };
$('send').onclick = async () => {
  const input = $('message');
  if (!input.value.trim()) return;
  $('send').disabled = input.disabled = true;
  $('sent').textContent = '';
  const ok = await window.command('send', input.value);
  if (ok) input.value = '';
  $('sent').textContent = ok ? (demo ? t.simulated : t.submitted) : t.uncertain;
  input.disabled = false;
  $('send').disabled = !input.value.trim();
};
let clock, recentTimeout;
window.update = ({state, status, patch, elapsed, active = []}) => {
  const focused = document.activeElement;
  if (state === 'starting') {
    $('ai').disabled = $('replies').disabled = true;
  } else if (state === 'ready') {
    $('ai').disabled = $('replies').disabled = false;
  }
  if (phase !== 'active' && state === 'active') {
    $('setup').hidden = true;
    $('summary').hidden = !selection || !$('ai').checked;
    $('options').hidden = $('summary').hidden || !$('replies').checked;
    $('replies').disabled = false;
    if ($('message').value === notice) $('message').value = '';
    $('composer').open = !!$('message').value;
  }
  phase = state;
  if ($('status').textContent !== t[status]) $('status').textContent = t[status] || '';
  $('entry').hidden = phase !== 'entry';
  $('leave').hidden = ['entry','ended'].includes(phase);
  document.body.dataset.phase = phase;
  $('controls').hidden = !['ready','starting','active'].includes(phase);
  $('start').hidden = phase === 'active';
  $('start').disabled = phase === 'starting';
  if (phase === 'active') $('work').hidden = false;
  $('send').disabled = $('message').disabled || !$('message').value.trim();
  // Join, consent and Leave can disappear or become disabled during a transition.
  // Keep the next Tab near the meeting controls without interrupting note-taking.
  if (focused?.closest('[hidden]') || focused?.matches(':disabled')) $('status').focus();
  if (elapsed != null) {
    $('clock').textContent = stamp(elapsed);
    if (phase === 'active' && !clock) {
      const origin = performance.now() - elapsed * 1000;
      clock = setInterval(() => $('clock').textContent = stamp((performance.now() - origin) / 1000), 1000);
    } else if (phase === 'ended') clearInterval(clock);
  }
  if (patch?.length) {
    for (const turn of patch) turns.set(turn.id, turn);
    notes = buildNotes([...turns.values()]);
    last = turns.get(String(turns.size));
    draw();
  }
  const recent = last && elapsed - last.end < 5 ? last.speaker : '';
  const speaker = phase === 'active' ? active.join(', ') || recent : '';
  $('speaker').textContent = active.length ? t.speaking : t.speaker;
  if ($('name').textContent !== speaker) $('name').textContent = speaker;
  $('current').hidden = !speaker;
  clearTimeout(recentTimeout);
  if (speaker && !active.length) {
    recentTimeout = setTimeout(() => { $('current').hidden = true; }, (5 - elapsed + last.end) * 1000);
  }
};
draw();

window.assistantUpdate = ({reply, recapStatus, recap, sources}) => {
  if (reply != null) $('reply').textContent = t[reply] || '';
  if (reply === 'noChat') {
    $('replies').checked = false;
    $('instruction').hidden = true;
    $('replies').parentElement.hidden = true;
  }
  if (recapStatus != null) $('recapStatus').textContent = t[recapStatus] || '';
  if (recap) {
    $('recap').textContent = recap;
    $('sources').hidden = !sources.length;
    $('sources').querySelector('div').replaceChildren(...sources.map(({id, speaker, text}) => {
      const quote = button(speaker + ' · ' + text, () => jump(id));
      quote.className = 'quote';
      return quote;
    }));
  }
};
