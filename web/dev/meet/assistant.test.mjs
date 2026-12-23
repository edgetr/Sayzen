import { test } from 'node:test';
import assert from 'node:assert/strict';
import { setTimeout as delay } from 'node:timers/promises';
import { Assistant, addressed } from './assistant.mjs';

const turn = (id,text) => ({id:String(id),text,speaker:'Lena',start:id,end:id+1});
const chat = text => ({text, sender:'Maya'});
function setup(t, options = {}) {
  const calls = [], sent = [], shown = [];
  const ai = new Assistant({
    generate:async input => { calls.push(input); return 'Friday.'; },
    show:data => shown.push(data), send:async text => { sent.push(text); return true; },
    cooldown:0, settle:8, ...options,
  });
  t.after(() => ai.close());
  return {ai, calls, sent, shown};
}

test('require a direct address and a spoken request', () => {
  assert.equal(addressed('Hey, Say Zen, what was the date?',true),'what was the date?');
  assert.equal(addressed('@Sayzen Notetaker recap',false),'recap');
  for (const text of ['Ask Sayzen what it heard','Sayzen is taking notes.','Sayzen will join later.',
    'Sayzen,','Sayzenator, what time?','↳ Sayzen, who decided?', 'Sayzen ' + 'a'.repeat(501)]) {
    assert.equal(addressed(text,true),'');
  }
});

test('settle partial speech, cancel withdrawn requests and suppress repeats', async t => {
  const {ai,calls,sent} = setup(t);
  ai.ingest([turn(1,'Hey Sayzen, what was')]);
  ai.ingest([turn(1,'Hey Sayzen, what was decided?'), turn(2,'Sayzen, can you help?')]);
  ai.ingest([turn(2,'Maybe later.'), {...turn(3,'Sayzen, recap'),speaker:'Sayzen Notetaker'}]);
  await delay(25);
  ai.ingest([turn(1,'Hey Sayzen, what was decided today?')]);
  await delay(25);
  assert.deepEqual(calls.map(x => [x.asker,x.question]),[['Lena','what was decided?']]);
  assert.deepEqual(sent,['↳ Friday.']);
});

test('discard replies after a revision, pause or departure', async t => {
  for (const action of ['revise','pause','leave']) {
    const deferred = Promise.withResolvers();
    const {ai,sent} = setup(t, {generate:() => deferred.promise});
    ai.ingest([turn(1,'Hey Sayzen, who agreed?')]);
    await delay(20);
    assert.ok(ai.reply);
    if (action === 'revise') ai.ingest([turn(1,'Hey, who agreed?')]);
    if (action === 'pause') { ai.setReplies(false); ai.setReplies(true); }
    if (action === 'leave') ai.stop();
    deferred.resolve('Maya.');
    await delay(1);
    assert.deepEqual(sent,[]);
  }
});

test('bounded queue, unsafe output and provider errors do not send or retry', async t => {
  for (const answer of ['Check example.org','a'.repeat(501),'\u202e!','']) {
    const {ai,sent,shown} = setup(t,{generate:async () => { if (!answer) throw Error(); return answer; }});
    ai.ingest([],Array(10).fill(chat('@Sayzen help')));
    assert.equal(ai.queue.length,3);
    await delay(5);
    assert.equal(ai.attempts,4);
    assert.deepEqual(sent,[]);
    assert.ok(shown.some(update => update.reply === 'replyFailed'));
  }
});

test('only changed excerpts trigger periodic and final recaps, even across a pending response', async t => {
  const deferred = Promise.withResolvers();
  let count = 0;
  const {ai,shown} = setup(t, {interval:5,generate:async ({excerpts}) => {
    if (++count === 1) await deferred.promise;
    return excerpts[0].text;
  }});
  ai.ingest([turn(1,'Old date')]);
  await delay(20);
  assert.equal(count,1);
  ai.stop();
  ai.finish([turn(1,'Friday')]);
  deferred.resolve();
  await delay(5);
  assert.deepEqual(shown.filter(item => item.recap).map(item => item.recap),['Friday']);
  assert.equal(count,2);
  assert.equal(ai.turns.size,0);
  const second = setup(t,{interval:5});
  second.ai.ingest([turn(1,'We agreed to wait.')]);
  await delay(20);
  second.ai.stop();
  second.ai.finish([]);
  assert.equal(second.calls.length,1);
});

test('a changed source cancels a pending answer even if the question is unchanged', async t => {
  const deferred = Promise.withResolvers();
  const {ai,sent} = setup(t, {generate:() => deferred.promise});
  ai.ingest([turn(1,'We agreed to ship Friday.')], [chat('@Sayzen when do we ship?')]);
  ai.ingest([turn(1,'We agreed to ship Thursday.')]);
  deferred.resolve('Friday.');
  await delay(1);
  assert.deepEqual(sent,[]);
});

test('retain earlier turns while the guest drains its final corrections', async t => {
  const {ai,calls} = setup(t);
  ai.ingest([turn(1,'We will ship Friday.')]);
  const pending = ai.summarize();
  ai.stop();
  await pending;
  ai.finish([turn(2,'I will send the script tomorrow.')]);
  assert.deepEqual(calls[1].excerpts.map(x => x.id),['1','2']);
});
