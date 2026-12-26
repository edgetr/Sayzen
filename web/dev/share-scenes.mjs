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
  await until(async () => /Shared, no one has joined yet/.test(await line(page)), "the note says it is shared", 1200);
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

// A meeting someone shared: their including the transcript later reaches the copy (a new revision, same text version).
{
  const { page, errors } = await open(browser, "screen=notes&account=shared");
  await until(async () => await page.getByText("Monday standup").first().isVisible(), "the shared meeting's copy");
  await page.getByText("Monday standup").first().click();
  await page.waitForTimeout(400);
  assert.equal(await page.locator("article .sz-transcript").count(), 0, "no transcript yet");
  const before = await page.evaluate(() => window.__mock.state.notes.state.notes.find(n => n.shared?.id === "s-standup").shared.version);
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
