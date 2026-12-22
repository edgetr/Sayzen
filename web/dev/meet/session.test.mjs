import { test } from 'node:test';
import assert from 'node:assert/strict';
import { launch } from './session.mjs';
import { meetingURL, guestName } from './guest.mjs';

test('only canonical Google Meet codes leave the notebook', () => {
  const url = 'https://meet.google.com/abc-defg-hij';
  assert.equal(meetingURL(url + '?authuser=3#junk'), url);
  for (const invalid of ['http://meet.google.com/abc-defg-hij',url+'/other',url+'@evil.com',
    'https://meet.google.com.evil.com/abc-defg-hij','https://user@meet.google.com/abc-defg-hij',
    'https://meet.google.com/lookup/abc','file:///tmp/a']) assert.equal(meetingURL(invalid), null);
});

async function start(t) {
  const s = await launch({headless:true, manual:true});
  t.after(() => s.browser.close());
  s.page.setDefaultTimeout(5000);
  await s.page.click('#join');
  await s.page.waitForSelector('#start');
  return s;
}

test('isolated guest, permission denial, consent, chat, corrections, pins and automatic end', async t => {
  const s = await start(t);
  const { page, guest } = s;
  const room = guest.page;
  assert.equal(await room.inputValue('input'), guestName);
  assert.equal(await room.evaluate(() => typeof window.command), 'undefined');
  assert.deepEqual(await room.evaluate(async () => Promise.all(['microphone','camera'].map(async name =>
    (await navigator.permissions.query({name})).state))), ['denied','denied']);
  assert.equal(guest.reader, undefined);
  assert.equal(await room.textContent('#messages'), '');
  await page.fill('#message','Test message');
  await page.click('#send');
  await room.waitForFunction(() => document.querySelector('#messages').textContent === 'Test message');
  assert.equal(await s.command('send','hidden\u202etext'),false);
  await room.fill('textarea','existing draft');
  assert.equal(await s.command('send','Overwrite?'),false);
  assert.equal(await room.inputValue('textarea'),'existing draft');
  await page.click('#start');
  await page.waitForSelector('#work');
  await room.evaluate(() => { window.line = speak('Alex', 'I will send the plan on Monday.'); });
  await page.waitForSelector('.quote');
  await room.evaluate(() => { window.line.textContent = 'I will send the plan on Friday.'; });
  await page.getByText(/Friday/).first().waitFor();
  assert.equal(await page.locator('#transcript article').count(),1);
  await page.click('#transcript button');
  await room.evaluate(() => { speak('Sam', 'What about <img src=x onerror=alert()> tomorrow?'); });
  await page.waitForSelector('#turn-2');
  assert.equal(await page.locator('#transcript img').count(),0);
  assert.match(await page.innerText('#current'),/Sam/);
  await page.selectOption('#filter','Sam');
  assert.equal(await page.locator('#transcript article').count(),1);
  await page.click('.quote');
  assert.equal(await page.evaluate(() => document.activeElement.id),'turn-1');
  await room.click('#leave');
  await page.locator('#leave').waitFor({state:'hidden'});
  assert.match(await page.innerText('#ideas'), /Friday/);
  assert.equal(await s.command('send','afterwards'),false);
  assert.equal(room.isClosed(),true);
});

test('stop closes the guest and retains the transcript while preventing another join', async t => {
  const s = await start(t);
  const room = s.guest.page;
  await s.command('start');
  await room.evaluate(() => { speak('Lee','We agreed to use paper.'); });
  await s.page.waitForSelector('#turn-1');
  await s.page.click('#leave');
  await s.page.locator('#leave').waitFor({state:'hidden'});
  await s.command('join','');
  assert.equal(s.state,'ended');
  assert.equal(room.isClosed(),true);
  assert.match(await s.page.innerText('#transcript'),/paper/);
});

test('a rolling caption keeps earlier words, dismissal and focus survive revisions, last words survive Stop', async t => {
  const s = await start(t);
  await s.command('start');
  const room = s.guest.page;
  await room.evaluate(() => { window.line = speak('Eva','I will share the new design with'); });
  await s.page.waitForSelector('.quote');
  await s.page.click('#ideas article > button:last-child');
  await s.page.focus('#turn-1 button');
  await room.evaluate(() => { window.line.textContent = 'the new design with the group.'; });
  await s.page.getByText('I will share the new design with the group.').waitFor();
  assert.equal(await s.page.locator('.quote').count(),0);
  assert.equal(await s.page.evaluate(() => document.activeElement.closest('article')?.id),'turn-1');
  await room.evaluate(() => { speak('Jo','That works for me.'); });
  await s.command('leave');
  assert.match(await s.page.innerText('#transcript'),/That works for me/);
});

test('active-speaker labels do not reassign delayed captions, chat or private notes', async t => {
  const s = await start(t);
  const {page, guest} = s;
  await s.command('start');
  await page.fill('#scratch','Private draft');
  await guest.page.evaluate(() => {
    const label = document.createElement('div');
    label.dataset.participantId = 'p1';
    label.setAttribute('aria-label','Nina is speaking');
    document.body.append(label);
    speak('River','We decided to wait until Friday.');
  });
  await page.waitForSelector('#turn-1');
  assert.match(await page.innerText('#current'), /Nina/);
  assert.match(await page.innerText('#turn-1'), /River/);
  assert.equal(await guest.page.textContent('#messages'),'');
  await page.evaluate(() => {
    Object.defineProperty(navigator, 'clipboard', {value:{writeText: async text => {window.copied = text;}}});
  });
  await page.click('#copyAll');
  const copy = await page.evaluate(() => window.copied);
  assert.match(copy,/Private draft/);
  assert.match(copy,/River/);
  assert.doesNotMatch(copy,/Nina/);
  await s.command('leave');
});

test('a continuing monologue outlives the visible block without dropping or repeating words', async t => {
  const s = await start(t);
  await s.command('start');
  const text = Array.from({length:600}, (_,i) => 'Here is the comment number ' + i + '.').join(' ');
  await s.guest.page.evaluate(words => { window.line = speak('Ravi', words); },text);
  await s.page.locator('#transcript').getByText(/number 599/).waitFor();
  await s.guest.page.evaluate(() => { window.line.textContent += ' Now we can wrap up.'; });
  await s.page.locator('#transcript').getByText(/wrap up/).waitFor();
  const actual = (await s.page.locator('#transcript p').allTextContents()).join(' ');
  assert.equal(actual,text + ' Now we can wrap up.');
  assert.equal(s.state,'active');
  await s.command('leave');
});
