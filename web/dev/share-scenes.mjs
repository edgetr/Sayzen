// Plays sharing a note in the Notes screen against the simulated engine and sharing server (dev/mock/account.js),
// checks what reaches each, and writes screenshots to dev/shots/share/. Requires `npx vite` (PORT=… if not on 5173).
//   node dev/share-scenes.mjs            THEME=light|dark
import { chromium } from "playwright";
import assert from "node:assert/strict";
import fs from "node:fs";

const out = "dev/shots/share";
fs.mkdirSync(out, { recursive: true });
const base = `http://localhost:${process.env.PORT || 5173}/dev/app.html`;
const theme = process.env.THEME || "light";
const results = [];

async function open(browser, query) {
  const page = await browser.newPage({ viewport: { width: 1280, height: 860 }, deviceScaleFactor: 2 });
  const errors = [];
  page.on("pageerror", error => errors.push(error.message));
  await page.goto(`${base}?theme=${theme}&${query}`, { waitUntil: "networkidle" });
  await page.waitForSelector("h1");
  await page.waitForTimeout(500);
  return { page, errors };
}
const calls = (page, command) => page.evaluate(name => window.__mock.calls.filter(call => call.command === name), command);
const line = page => page.locator("article > p").first().innerText().catch(() => "");
async function until(check, what, ms = 4000) {
  for (let waited = 0; waited < ms; waited += 100) { if (await check().catch(() => false)) return; await new Promise(resolve => setTimeout(resolve, 100)); }
  throw new Error(`timed out: ${what}`);
}
const browser = await chromium.launch();

// Share, type, stop sharing: the open note takes each change of sharing at once, and nothing typed is lost.
{
  const { page, errors } = await open(browser, "screen=notes/n-groceries&account=in");
  await page.getByRole("button", { name: "Share", exact: true }).click();
  await page.getByRole("button", { name: "Share this note" }).click();
  // The link's own event ("sharing"), not the list's sync a moment later, tells the open note it is shared now.
  await until(async () => /Shared, only you have access/.test(await line(page)), "the note says it is shared", 1200);
  assert.ok(await page.getByText("Invite by email").first().isVisible(), "the dialog moves on to inviting");
  const linked = await page.evaluate(() => window.__mock.calls.map(call => call.command));
  assert.ok(!linked.slice(linked.indexOf("notes_link_shared")).includes("notes_sync_shared"), "shown before any sync of the copy");
  await page.screenshot({ path: `${out}/${theme}-01-shared.png` });
  await page.getByRole("button", { name: "Done" }).click();

  // Typing after sharing reaches the shared note.
  const atEnd = async () => { await page.evaluate(() => document.querySelector(".sz-note-editor").editor.commands.focus("end")); await page.waitForTimeout(150); };
  await atEnd(); await page.keyboard.press("Enter");
  await page.keyboard.type("Typed after sharing", { delay: 15 });
  await until(async () => (await page.evaluate(() => window.__mock.state.sharedServer.read([...window.__mock.state.notes.state.notes].find(n => n.id === "n-groceries").shared.id)?.markdown ?? "")).includes("Typed after sharing"), "the shared note has it");
  results.push("share: the open note switches at once; typing after it reaches the shared note");

  // Stop sharing: the note is local again at once, editable, with everything typed.
  await page.getByRole("button", { name: "Share", exact: true }).click();
  await page.getByRole("button", { name: "Stop sharing" }).click();
  await page.getByRole("button", { name: "Stop sharing" }).last().click();
  await until(async () => !/Shared/.test(await line(page)), "the note says nothing of sharing", 1500);
  assert.equal(await page.locator(".sz-note-editor").getAttribute("contenteditable"), "true", "still editable");
  assert.match(await page.locator(".sz-note-editor").innerText(), /Typed after sharing/);
  await atEnd(); await page.keyboard.type(", and after", { delay: 15 });
  await page.waitForTimeout(900);
  const saved = (await calls(page, "notes_update")).at(-1).args.body;
  assert.match(saved, /Typed after sharing[\s\S]*and after/, "a save after stopping keeps both");
  await page.screenshot({ path: `${out}/${theme}-02-stopped.png` });
  results.push("stop sharing: the note is local again at once, with everything typed");
  assert.deepEqual(errors, []);
  await page.close();
}

// A failed membership read must not look like an unoccupied note. Retrying only reads.
{
  const { page, errors } = await open(browser, "screen=notes/n-review&account=shared");
  await page.evaluate(() => {
    const mock = window.__SAYZEN_SHARED_MOCK__;
    const watch = mock.watch.bind(mock);
    mock.watch = (path, args, update) => {
      if (path !== "notes:get") return watch(path, args, update);
      window.failRead = () => update(undefined, { code: "server", message: "Offline" });
      mock.watch = watch;
      return () => {};
    };
  });
  await page.locator('[data-note="n-plan"]').click();
  await page.getByText("Checking who has access…").waitFor();
  await page.evaluate(() => window.failRead());
  await page.getByText(/Access list unavailable/).waitFor();
  await page.getByRole("button", { name: "Share", exact: true }).press("Enter");
  const dialog = page.getByRole("dialog");
  await dialog.getByRole("button", { name: "Try again" }).press("Enter");
  await dialog.getByRole("button", { name: "Remove mert@example.com" }).waitFor();
  await page.getByText("Shared with 1 person").waitFor();
  await dialog.getByRole("combobox", { name: "Role for mert@example.com" }).selectOption("viewer");
  await dialog.getByRole("button", { name: "Remove mert@example.com" }).click();
  await page.getByText("Shared, only you have access").waitFor();
  assert.doesNotMatch(await line(page), /is here/);
  assert.deepEqual(errors, []);
  results.push("membership pending, unavailable, then confirmed in both the sheet and note");
  await page.close();
}

// Dismissing the sheet abandons the unsubmitted transcript choice.
{
  const { page, errors } = await open(browser, "screen=notes/n-review&account=in");
  const button = name => page.getByRole("button", { name, exact: true });
  const transcript = page.getByRole("switch", { name: "Include the transcript" });
  await button("Share").press("Enter");
  await transcript.press("Space");
  assert.equal(await transcript.getAttribute("aria-checked"), "true");
  await page.keyboard.press("Escape");
  await page.getByRole("dialog").waitFor({ state: "hidden" });
  await button("Share").press("Enter");
  assert.equal(await transcript.getAttribute("aria-checked"), "false");
  await button("Share this note").click();
  await button("Done").waitFor();
  const shared = await page.evaluate(() => {
    const { notes, sharedServer } = window.__mock.state;
    return sharedServer.read(notes.find("n-review").shared.id).meeting;
  });
  assert.equal(shared.transcript, undefined);
  assert.equal(shared.audio, undefined);
  assert.equal(shared.durationMs, 42 * 60_000);
  assert.deepEqual(errors, []);
  results.push("cancelled transcript consent stays out of the next share");
  await page.close();
}

// A meeting someone shared: their including the transcript later reaches the copy (a new revision, same text version).
{
  const { page, errors } = await open(browser, "screen=notes&account=shared");
  await until(async () => await page.getByText("Monday standup").first().isVisible(), "the shared meeting's copy");
  await page.getByText("Monday standup").first().click();
  await page.waitForTimeout(400);
  assert.equal(await page.locator("article .sz-transcript").count(), 0, "no transcript yet");
  const before = await page.evaluate(() => window.__mock.state.notes.state.notes.find(n => n.shared?.id === "s-standup").shared.version);
  const span = await page.evaluate(() => {
    const { started_at, duration_ms } = window.__mock.state.notes.state.notes.find(n => n.shared?.id === "s-standup").meeting;
    return new Intl.DateTimeFormat("en", { dateStyle: "medium", timeStyle: "short", hourCycle: "h23" }).formatRange(started_at, started_at + duration_ms);
  });
  await page.getByText(span, { exact: true }).waitFor();
  await page.evaluate(() => window.__mock.state.sharedServer.includeTranscript("s-standup"));
  await until(async () => (await page.evaluate(() => window.__mock.state.notes.state.notes.find(n => n.shared?.id === "s-standup").meeting?.transcript?.length ?? 0)) === 2, "the copy takes the transcript", 4000);
  const copy = await page.evaluate(() => window.__mock.state.notes.state.notes.find(n => n.shared?.id === "s-standup").shared);
  assert.equal(copy.version, before, "the text's version didn't move"); assert.equal(copy.revision, 1);
  await until(async () => await page.locator("article .sz-transcript").count() === 1, "the open note shows it", 2000);
  await page.locator("article .sz-transcript summary").click();
  assert.match(await page.locator("article .sz-transcript").innerText(), /The Windows build is green\./);
  // Someone else's meeting: their microphone's turns are theirs, named, never the person's "You".
  const speakers = async () => page.locator("article .sz-transcript li span.sz-label").allInnerTexts();
  assert.deepEqual(await speakers(), ["Selin Kaya", "Others"], "the one who recorded it is named, the rest are Others");
  await page.screenshot({ path: `${out}/${theme}-03-transcript.png`, fullPage: true });
  results.push("a transcript included later reaches the copy, naming who recorded it");
  // Selin stops sharing: the copy stays, unlinked, and is still hers.
  await page.evaluate(() => window.__mock.state.sharedServer.stopSharing("s-standup"));
  const kept = () => page.evaluate(() => window.__mock.state.notes.state.notes.find(n => n.title === "Monday standup"));
  await until(async () => (await kept()).shared === null, "the copy is unlinked", 4000);
  assert.deepEqual((await kept()).shared_by, { name: "Selin Kaya", email: "selin@example.com" }, "who shared it stays with the copy");
  await page.waitForTimeout(600);
  if (!(await page.locator("article .sz-transcript[open]").count())) await page.locator("article .sz-transcript summary").click();
  assert.deepEqual(await speakers(), ["Selin Kaya", "Others"], "once sharing ended, it is still Selin's meeting");
  await page.screenshot({ path: `${out}/${theme}-03b-transcript-unshared.png`, fullPage: true });
  results.push("once sharing ends, the kept copy still names who recorded it");
  assert.deepEqual(errors, []);
  await page.close();
}

// A note with a picture isn't shared without it: the dialog says so, and nothing is linked.
{
  const { page, errors } = await open(browser, "screen=notes/n-empty&account=in");
  await page.evaluate(() => { const n = window.__mock.state.notes.find("n-groceries"); n.body = "The ![Critical chart](https://example.com/chart.png) is below."; });
  await page.locator("aside button", { hasText: "Groceries" }).click();
  await page.waitForTimeout(400);
  await page.getByRole("button", { name: "Share", exact: true }).click();
  await page.getByRole("button", { name: "Share this note" }).click();
  await until(() => page.getByRole("alert").first().isVisible(), "the dialog says why");
  assert.match(await page.getByRole("alert").first().innerText(), /picture/);
  assert.equal((await calls(page, "notes_link_shared")).length, 0, "nothing linked");
  await page.screenshot({ path: `${out}/${theme}-04-picture.png` });
  results.push("a note with a picture isn't shared, and the dialog says why");
  assert.deepEqual(errors, []);
  await page.close();
}

await browser.close();
console.log(results.map(text => `ok  ${text}`).join("\n"));
console.log(`screenshots in ${out}/`);
