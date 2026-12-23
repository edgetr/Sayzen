// Installed in the meeting document only after the person starts taking notes.
// Keep DOM references and row identities here. No connection to the notebook or native APIs.
export function observeCaptions(leaveButton) {
  const rows = new WeakMap();
  const pending = new Map();
  let serial = 0, overflow = false, region, scheduled = false, wake;
  const tidy = value => value?.replace(/\s+/gu, ' ').trim() || '';
  // A caption can slide up by several words while its DOM row stays put.
  // Only stitch a substantial verbatim overlap. A correction to the middle
  // of a visible line should instead replace that line in place.
  function extend(row, text, at) {
    const previous = row.visible;
    if (text.startsWith(previous)) return row.prefix;
    const a = previous.split(' '), b = text.split(' ');
    for (let n = Math.min(a.length - 1, b.length, 80); n >= 3; n--) {
      if (a[a.length - n] === b[0] && a.slice(-n).join(' ') === b.slice(0,n).join(' ')) {
        return row.prefix + a.slice(0,-n).join(' ') + ' ';
      }
    }
    if (at - row.at <= 5000) return row.prefix;
    const existing = new Set(a);
    return b.filter(word => existing.has(word)).length >= Math.min(a.length,b.length)*0.6 ? row.prefix : null;
  }
  // Keep a short revisable tail. Freeze older sentences under their original
  // ids so a long monologue neither consumes the queue nor loses its beginning.
  function publish(row, text) {
    if (pending.size >= 64 && !pending.has(row.id)) { overflow = true; return; }
    const {id, speaker, start, at} = row;
    pending.set(id, {id, speaker, start, at, text});
  }
  function split(row) {
    const discard = Math.min(row.cut, row.prefix.length);
    row.prefix = row.prefix.slice(discard);
    row.cut -= discard;
    let rest = (row.prefix + row.visible).slice(row.cut);
    while (rest.length > 1200 && !overflow) {
      const sentence = rest.slice(0, 1000).search(/[.?!] [^.!?]*$/);
      let end = sentence >= 300 ? sentence + 2 : rest.lastIndexOf(' ', 1000) + 1;
      if (!end) end = 1000;
      publish(row, rest.slice(0,end).trim());
      row.cut += end;
      rest = rest.slice(end);
      row.id = String(++serial);
      row.start = row.at;
    }
    if (rest.trim() && !overflow) publish(row, rest.trim());
  }
  const observer = new MutationObserver(() => {
    if (!scheduled) {
      scheduled = true;
      setTimeout(read, 80);
    }
  });
  function read() {
    scheduled = false;
    if (!region?.isConnected) {
      observer.disconnect();
      region = document.querySelector('[role="region"][aria-label*="captions" i], [aria-label="Captions" i][aria-live]');
      if (!region) return;
      observer.observe(region, {subtree:true, characterData:true, childList:true});
    }
    // English captions have a speaker header (often with an avatar) and a sibling text block.
    // Avoid generated class names and never treat the whole meeting or chat as captions.
    const heads = region.querySelectorAll('img, [data-speaker-name]');
    for (const head of Array.from(heads).slice(-24)) {
      let header = head.closest('[data-speaker-name]') || head.parentElement;
      if (!header.textContent && !header.hasAttribute('data-speaker-name') && header.parentElement !== region) {
        header = header.parentElement;
      }
      const content = header?.nextElementSibling;
      const name = tidy(header?.getAttribute('data-speaker-name') || header?.textContent);
      const text = tidy(content?.textContent);
      if (text.length > 1_000_000) { overflow = true; continue; }
      if (!name || !text || name.length > 150 || content.querySelector('img, button, [data-speaker-name]')) continue;
      let row = rows.get(header);
      if (row?.speaker === name && row.visible === text) continue;
      const now = performance.now();
      const prefix = row?.speaker === name ? extend(row, text, now) : null;
      if (prefix === null) {
        row = {id:String(++serial), speaker:name, start:now, cut:0};
        rows.set(header, row);
      }
      row.at = now;
      row.prefix = prefix ?? '';
      row.visible = text;
      split(row);
    }
    if (pending.size) wake?.();
  }
  read();
  return async wait => {
    if (scheduled || !region?.isConnected) read();
    if (wait && !pending.size) {
      await new Promise(resolve => {
        const timer = setTimeout(resolve, 1200);
        wake = () => { clearTimeout(timer); resolve(); };
      });
      wake = undefined;
    }
    if (!wait) wake?.();
    const changes = Array.from(pending.values());
    pending.clear();
    // English activity labels are optional. Never use activity to assign words.
    const active = [];
    for (const tile of document.querySelectorAll('[data-participant-id][aria-label$=" is speaking" i], [data-participant-id] [aria-label$=" is speaking" i]')) {
      const label = tidy(tile.getAttribute('aria-label')).replace(/ is speaking$/i, '');
      if (label && label.length <= 150 && !active.includes(label) && tile.checkVisibility()) active.push(label);
      if (active.length === 3) break;
    }
    return {changes, now:performance.now(), overflow, active, inCall:leaveButton.isConnected && leaveButton.checkVisibility()};
  };
}

// Only transfer changes to the isolated notebook. The DOM can revise a previous speaker's
// words even while a different person is talking.
export class Timeline {
  turns = new Map();
  bytes = 0;
  apply({changes, now}, elapsed) {
    const patch = [];
    for (const row of changes) {
      const previous = this.turns.get(row.id);
      const turn = {
        speaker:row.speaker, text:row.text, id:row.id,
        start:previous?.start ?? Math.max(0, elapsed - (now - row.start) / 1000),
        end:Math.max(0, elapsed - (now - row.at) / 1000),
      };
      const bytes = Buffer.byteLength(turn.text) + Buffer.byteLength(turn.speaker);
      const size = this.bytes + bytes - (previous?.bytes || 0);
      if (size > 8_000_000 || (!previous && this.turns.size >= 20_000)) return {patch, full:true};
      this.bytes = size;
      this.turns.set(turn.id, {start:turn.start, bytes});
      patch.push(turn);
    }
    return {patch, full:false};
  }
}
