// node --test dev/meet/evidence.test.mjs   (from web/; no dependencies, every conversation is made up)
import assert from 'node:assert/strict';
import { test } from 'node:test';
import { evidence, LIMIT } from './evidence.mjs';

/** "Maya: text" lines, three seconds each with a second between them; ids are t1, t2, … */
const talk = (...lines) => lines.map((line, index) => {
  const [, speaker, text] = line.match(/^([^:]*): ?(.*)$/s);
  return { id: `t${index + 1}`, speaker, text, start: index * 4, end: index * 4 + 3 };
});
const chatter = count => Array.from({ length: count }, (_, index) =>
  `${['Maya', 'Omar', 'Lena'][index % 3]}: Point number ${index} covers the garden layout and the paths around it.`);
const ids = found => found.map(item => item.id);
const size = found => JSON.stringify(found).length;

/** True of every answer, whatever goes in. */
function check(turns, question) {
  const found = evidence(turns, question);
  const order = [...new Set(turns.map(turn => turn.id))];
  const latest = new Map(turns.map(turn => [turn.id, turn]));
  assert.ok(size(found) < LIMIT, `${size(found)} characters`);
  assert.deepEqual(ids(found), order.filter(id => ids(found).includes(id)), 'chronological, each turn once');
  for (const item of found) {
    assert.deepEqual(Object.keys(item), ['id', 'speaker', 'text']);
    const said = latest.get(item.id).text.replace(/\s+/g, ' ').trim();
    for (const part of item.text.split(/(?:^| )…(?: |$)/).filter(Boolean)) assert.ok(said.includes(part), part);
  }
  return found;
}

test('a short meeting is passed on whole', () => {
  const turns = talk('Maya: Hello.', 'Omar: Hi there.', 'Maya: Should we use the big room?', 'Omar: Sounds good.');
  assert.deepEqual(check(turns, ''), turns.map(({ id, speaker, text }) => ({ id, speaker, text })));
  assert.deepEqual(evidence([]), []);
  assert.deepEqual(evidence([], 'What did we decide?'), []);
});

test('a summary has the findings, with replies, and ordinary turns from the whole meeting', () => {
  const lines = chatter(600);
  lines[100] = 'Maya: Should we plant the maple tree?';
  lines[101] = 'Omar: Yes. Agreed.';
  lines[300] = "Lena: I'll order the gravel tomorrow.";
  lines[550] = 'Omar: Who looks after the pond?';
  const found = ids(check(talk(...lines)));
  for (const id of ['t101', 't102', 't301', 't551']) assert.ok(found.includes(id), id);
  for (let from = 0; from < 600; from += 150) {
    const count = found.filter(id => Number(id.slice(1)) > from && Number(id.slice(1)) <= from + 150).length;
    assert.ok(count >= 4, `${count} turns from ${from}`);
  }
});

test('many findings leave room for the rest of the talk, and come from everywhere', () => {
  const lines = chatter(900).map((line, index) => (index % 2 ? line : `Maya: We decided to move bench ${index} to the south side.`));
  const found = check(talk(...lines));
  assert.ok(found.some(item => item.text.startsWith('Point')));
  const decided = found.filter(item => item.text.startsWith('We decided')).map(item => Number(item.id.slice(1)));
  assert.ok(Math.min(...decided) < 200 && Math.max(...decided) > 700);
});

test('a question gets what matches it, however old, and what was just said', () => {
  const lines = chatter(600);
  lines[40] = 'Lena: The prices for oak went up to forty euros.';
  lines[41] = 'Omar: That is more than last year.';
  const turns = talk(...lines);
  const found = ids(check(turns, 'Sayzen, what is the pricing for oak?'));
  assert.ok(found.includes('t41'));
  assert.ok(found.includes('t600'));
});

test('a question can name a speaker or a kind of note', () => {
  const lines = chatter(600);
  lines[200] = 'Priya Nair: The fence is my main worry.';
  lines[250] = 'Maya: We agreed to use cedar.';
  assert.ok(ids(check(talk(...lines), 'What did Priya say?')).includes('t201'));
  assert.ok(ids(check(talk(...lines), 'What did we decide?')).includes('t251'));
});

test('a question nothing matches falls back to the whole meeting', () => {
  const found = check(talk(...chatter(600)), 'What did I miss?').map(item => Number(item.id.slice(1)));
  assert.ok(found[0] < 50 && found.at(-1) === 600 && found.length > 20);
});

test('a statement never comes without its correction', () => {
  const corrections = ['Maya: Scratch that.', 'Omar: We never agreed on that.', "Omar: Actually, that's not final.", 'Lena: I disagree.'];
  for (const correction of corrections) {
    for (const question of ['', 'When do we open the greenhouse?']) {
      const lines = chatter(400);
      lines.splice(200, 3, 'Maya: We decided to open the greenhouse on Friday.', 'Lena: Okay.', correction);
      const found = ids(check(talk(...lines), question));
      if (question) assert.ok(found.includes('t201'));
      if (found.includes('t201')) assert.ok(found.includes('t203'), correction);
    }
  }
});

test('only the last version of a caption is used', () => {
  const [first, second] = talk('Maya: We open on Friday.', 'Omar: Fine.');
  assert.equal(check([first, second, { ...first, text: 'We open on Monday.' }])[0].text, 'We open on Monday.');
  // The same words under a new id replace the draft they overlap.
  const revised = { ...first, id: 'new', text: 'We open on Friday morning.' };
  assert.deepEqual(ids(check([first, revised, second])), ['new', 't2']);
});

test('from a long speech only the parts that matter are quoted, and the cuts show', () => {
  const filler = 'The path bends around the shed and then runs along the wall for a while. '.repeat(120);
  const text = `${filler}The fountain costs nine hundred euros. ${filler}`;
  const after = talk(...chatter(30)).map(turn => ({ ...turn, start: turn.start + 900, end: turn.end + 900 }));
  const found = check([{ id: 'a', speaker: 'Maya', text, start: 0, end: 900 }, ...after], 'What does the fountain cost?');
  assert.ok(found[0].text.length < 1000);
  assert.match(found[0].text, /^… .*fountain costs nine hundred euros.* …$/);
});

test('whatever the captions hold, the limit does', () => {
  const texts = ['"\\'.repeat(3000), '\u0001'.repeat(2000), '😀'.repeat(3000), 'word'.repeat(5000), 'Actually, no. '.repeat(900), 'We decided to go. '.repeat(900), '   ', '. . .'];
  const turns = Array.from({ length: 400 }, (_, index) => ({
    id: `id-${index}`, speaker: index % 5 ? '"Quoted" \\ Name' : '', text: texts[index % texts.length], start: index * 4, end: index * 4 + 3,
  }));
  for (const question of ['', 'word', '"\\', 'What did we decide?', 'x '.repeat(5000)]) check(turns, question);
});

test('the same meeting always gives the same evidence, and is left as it was', () => {
  const turns = talk(...chatter(300));
  const before = structuredClone(turns);
  assert.deepEqual(evidence(turns, 'garden'), evidence(turns, 'garden'));
  assert.deepEqual(turns, before);
});
