// Chooses the turns the Assistant model reads: what the note rules found, what matches a question, and a spread of the
// rest. Always real words under their real ids, in the order they were said. Captions are other people's text: whoever
// builds the prompt has to present this as quotes, never as instructions.
import { buildNotes } from './notes.mjs';

/** JSON.stringify(evidence(…)).length stays under this. */
export const LIMIT = 5500;
const RECENT = 1300;
const FINDINGS = 3600;
const PIECE = 300;

// A turn is never quoted without the correction that followed it.
const CORRECTION = /\b(?:(?:scratch|strike|scrap|forget) that|never ?mind|no,? wait|wait,? no|actually|on second thought|correction|instead|disagree|let's not|take (?:that|it) back|(?:not|never)\b.{0,24}\b(?:agreed?|decided?|final|settled|right|true))\b|n't\b.{0,24}\b(?:agreed?|decided?|final|settled|right|true)\b/i;
const COMMON = new Set(`a about after all also am an and any anyone are as at be been but by can could did do does for from
get give had has have he hey hi how i if in into is it its just know like me my of ok okay on or our out please said
say sayzen she should so some tell than that the their them there they this to up us was we well were what when where
which who why will with would you your zen`.split(/\s+/));
const ASKS_FOR = {
  decisions: /\b(?:decid\w*|decisions?|agreed?|agreements?|settled?)\b/i,
  actions: /\b(?:actions?|tasks?|to-?dos?|next steps?|follow[- ]?ups?|promised?|assigned|(?:has|have|needs?|going) to)\b/i,
  questions: /\b(?:open questions?|questions?|unanswered|unresolved)\b/i,
};

/** Words that carry meaning, with endings off so "pricing", "prices" and "price" meet. */
const termsOf = text => new Set((text.toLowerCase().replace(/\u2019/g, "'").match(/[\p{L}\p{N}]+/gu) ?? [])
  .filter(word => word.length > 1 && !COMMON.has(word))
  .map(word => (word.length > 4 ? word.replace(/(?:ing|ed|es|s|e)$/, '') : word.replace(/(?<=..)s$/, ''))));

/** Any first part of the result is spread evenly over the whole list. */
function spread(list) {
  const bits = Math.ceil(Math.log2(Math.max(1, list.length)));
  const out = [];
  for (let i = 0; i < 2 ** bits; i++) {
    let at = 0;
    for (let bit = 0; bit < bits; bit++) if (i & (1 << bit)) at |= 1 << (bits - 1 - bit);
    if (at < list.length) out.push(list[at]);
  }
  return out;
}

/** The turns as last heard, with long ones cut at sentences so one speech can't fill the whole context. */
function piecesOf(turns) {
  const current = new Set(buildNotes(turns).speakers.flatMap(speaker => speaker.ids));
  const latest = new Map(turns.map(turn => [turn.id, turn]));
  const pieces = [];
  for (const { id, speaker, text, start, end } of latest.values()) {
    if (!current.has(id)) continue;
    const words = String(text).replace(/\s+/g, ' ').trim();
    const parts = words.length <= PIECE ? [words]
      : words.match(/.{1,300}(?:(?<=[.?!…]["')\]]*)(?= |$)|$)|.{1,300}(?= )|.{1,300}/gu).map(part => part.trim()).filter(Boolean);
    const step = (end - start) / parts.length;
    parts.forEach((part, index) => pieces.push({
      turn: id, speaker: String(speaker ?? '').trim().slice(0, 150), text: part, first: index === 0,
      id: String(pieces.length), start: start + step * index, end: start + step * (index + 1),
    }));
  }
  return pieces;
}

/** Pieces that share words with the question or are the kind of thing it asks for, best first, the later of equals first. */
function relevant(pieces, found, question) {
  const asked = [...termsOf(question)];
  const holds = pieces.map(piece => {
    const terms = termsOf(piece.speaker + ' ' + piece.text);
    return asked.filter(term => terms.has(term));
  });
  const uses = new Map();
  for (const term of holds.flat()) uses.set(term, (uses.get(term) ?? 0) + 1);
  const scores = holds.map(terms => terms.reduce((sum, term) => sum + Math.log(1 + pieces.length / uses.get(term)), 0));
  for (const kind of Object.keys(ASKS_FOR)) {
    if (ASKS_FOR[kind].test(question)) for (const index of found[kind]) scores[index] += 1;
  }
  return pieces.map((_, index) => index).filter(index => scores[index] > 0).sort((a, b) => scores[b] - scores[a] || b - a);
}

/**
 * What the model should read: for the whole meeting without a question, or to answer one.
 *
 * @param {{id: string, speaker: string, text: string, start: number, end: number}[]} turns in order; the last one with an id counts
 * @param {string} question
 * @returns {{id: string, speaker: string, text: string}[]} "…" marks words left out of a long turn
 */
export function evidence(turns, question = '') {
  const pieces = piecesOf(turns);
  const notes = buildNotes(pieces);
  const found = Object.fromEntries(Object.keys(ASKS_FOR).map(kind => [kind, notes[kind].map(Number)]));
  const isFinding = new Set(Object.values(found).flat());
  const chosen = new Set(), openTurns = new Set();
  let used = 2;

  /** A piece with what it can't be read without: the reply to a finding, and any correction that follows. */
  function together(index) {
    const group = [index];
    const reply = isFinding.has(index) ? index + 1 : index;
    for (let next = index + 1, last = index; next < pieces.length && next <= last + 3 && group.length < 8; next++) {
      if (next > reply && !CORRECTION.test(pieces[next].text)) continue;
      group.push(next);
      last = next;
    }
    return group;
  }
  function take(order, limit = LIMIT) {
    for (const index of order) {
      if (limit - used < 40) return;
      if (chosen.has(index)) continue;
      const group = together(index).filter(item => !chosen.has(item));
      const added = new Set();
      let cost = 0;
      for (const item of group) {
        const { turn, speaker, text } = pieces[item];
        // Room for the comma between turns, or for the marks around and between parts of one.
        cost += openTurns.has(turn) || added.has(turn) ? JSON.stringify(text).length + 1 : JSON.stringify({ id: turn, speaker, text }).length + 5;
        added.add(turn);
      }
      if (used + cost >= limit) continue;
      used += cost;
      for (const item of group) chosen.add(item);
      for (const turn of added) openTurns.add(turn);
    }
  }

  const all = pieces.map((_, index) => index);
  const lists = Object.values(found).map(spread);
  const findings = Array.from({ length: Math.max(...lists.map(list => list.length)) }, (_, turn) => lists.map(list => list[turn]))
    .flat().filter(index => index !== undefined);
  const matches = question ? relevant(pieces, found, String(question).slice(0, 1000)) : [];

  if (question) take(all.slice(-12).reverse(), RECENT);
  take(matches);
  if (matches.length) take(findings);
  else {
    take(findings, FINDINGS);
    take(spread(all.filter(index => pieces[index].text.split(' ').length > 3)));
    take(spread(all));
  }

  const lastPiece = new Map(pieces.map(({ turn }, index) => [turn, index]));
  const result = [];
  let previous = -2;
  for (const index of [...chosen].sort((a, b) => a - b)) {
    const { turn, speaker, text, first } = pieces[index];
    if (result.at(-1)?.id !== turn) result.push({ id: turn, speaker, text: (first ? '' : '… ') + text });
    else result.at(-1).text += (index === previous + 1 ? ' ' : ' … ') + text;
    previous = index;
  }
  // A turn that goes on past what was chosen says so.
  for (const item of result) {
    const end = lastPiece.get(item.id);
    if (!chosen.has(end)) item.text += ' …';
  }
  return result;
}
