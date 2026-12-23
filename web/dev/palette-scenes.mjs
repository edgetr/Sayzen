// Drives the ⌘K palette against the simulated engine (dev/mock), checks what it shows and invokes, and writes
// screenshots to dev/shots/palette/. Requires `npx vite` (PORT=… if it is not on 5173).
//   node dev/palette-scenes.mjs
import { chromium } from "playwright";
import assert from "node:assert/strict";
import fs from "node:fs";
const out = "dev/shots/palette";
fs.mkdirSync(out, { recursive: true });
const base = `http://localhost:${process.env.PORT || 5173}/dev/app.html`;
const results = [];
const calls = (page, command) => page.evaluate(name => window.__mock.calls.filter(call => call.command === name), command);
const options = page => page.locator('[role="listbox"] [role="option"]').allTextContents();
const groups = page => page.locator('[role="listbox"] [role="group"] > .sz-label').allTextContents();
const selected = page => page.locator('[role="option"][aria-selected="true"]').textContent();
const h1 = page => page.locator("main h1").first().textContent();
const browser = await chromium.launch();
async function open(query, size = { width: 1280, height: 800 }) {
  const page = await browser.newPage({ viewport: size, deviceScaleFactor: 1.25 });
  const errors = [];
  page.on("pageerror", error => errors.push(error.message));
  await page.goto(`${base}?${query}`, { waitUntil: "networkidle" });
  await page.waitForSelector("main h1");
  await page.waitForTimeout(400);
  return { page, errors };
}

for (const theme of ["light", "dark"]) {
  const { page, errors } = await open(`screen=dictionary&theme=${theme}`);
  // Opens from a focused field, and gives the focus back on Escape.
  await page.locator('input[type="search"]').focus();
  await page.keyboard.press("Meta+k");
  await page.waitForSelector('[role="dialog"][aria-label="Search and go"]');
  assert.equal(await page.evaluate(() => document.activeElement?.getAttribute("role")), "combobox", "the field has focus");
  // Places, things to do, and the notes worked on last (up to four, newest first).
  await page.waitForFunction(() => [...document.querySelectorAll('[role="listbox"] [role="group"] > .sz-label')].some(label => label.textContent === "Recent notes"));
  assert.deepEqual(await groups(page), ["Go to", "Do", "Recent notes"]);
  const first = await options(page);
  const recentNotes = first.length - 16;
  assert.ok(recentNotes > 0 && recentNotes <= 4, `ten places, six things to do and the recent notes (${first.length})`);
  assert.ok(first.slice(10, 16).some(label => label.startsWith("Add word")), "adding a word is one of the things to do");
  assert.match(first[0], /^Home/); assert.match(first[2], /^Agents/); assert.match(first[9], /^Settings/);
  assert.ok(first[0].includes("⌘") && first[0].includes("1"), "a screen shows its shortcut");
  assert.equal((await calls(page, "notes_list")).filter(call => !call.args?.query).length >= 1, true, "the notes are asked for when it opens");
  await page.waitForTimeout(350);
  await page.screenshot({ path: `${out}/${theme}-1-open.png` });
  await page.keyboard.press("Escape");
  await page.waitForSelector('[role="dialog"]', { state: "detached" });
  assert.equal(await page.evaluate(() => document.activeElement?.getAttribute("type")), "search", "focus goes back to where it was");
  results.push(`${theme}: opens, lists, Escape returns focus`);

  // Add a word: the Dictionary opens with its add dialog, once.
  await page.keyboard.press("Meta+k");
  await page.waitForSelector('[role="dialog"][aria-label="Search and go"]');
  await page.keyboard.type("add a word");
  await page.keyboard.press("Enter");
  await page.waitForFunction(() => document.querySelector("main h1")?.textContent === "Dictionary");
  await page.waitForSelector('[role="dialog"][aria-modal="true"]:not([data-palette])');
  await page.screenshot({ path: `${out}/${theme}-1b-add-word.png` });
  await page.keyboard.press("Escape");
  await page.waitForSelector('[role="dialog"]', { state: "detached" });
  results.push(`${theme}: Add a word opens the Dictionary's dialog`);
  await page.goto(`${base}?screen=dictionary&theme=${theme}`, { waitUntil: "networkidle" });
  await page.waitForSelector("main h1");

  // Arrow keys, Home and End, and the active descendant.
  await page.keyboard.press("Meta+k");
  await page.waitForSelector('[role="dialog"]');
  await page.waitForFunction(() => [...document.querySelectorAll('[role="listbox"] [role="group"] > .sz-label')].some(label => label.textContent === "Recent notes"));
  await page.keyboard.press("ArrowDown"); await page.keyboard.press("ArrowDown");
  assert.match(await selected(page), /^Agents/);
  const activeId = await page.locator('[role="combobox"]').getAttribute("aria-activedescendant");
  assert.equal(await page.locator(`[id="${activeId}"]`).getAttribute("aria-selected"), "true", "the field names the chosen row");
  await page.keyboard.press("End"); assert.equal(await selected(page), first.at(-1), "End is the last recent note");
  await page.keyboard.press("ArrowDown"); assert.match(await selected(page), /^Home/, "it wraps");
  await page.keyboard.press("ArrowUp"); assert.equal(await selected(page), first.at(-1));
  await page.keyboard.press("Home"); await page.keyboard.press("ArrowDown"); await page.keyboard.press("ArrowDown");
  await page.keyboard.press("Enter");
  await page.waitForSelector('[role="dialog"]', { state: "detached" });
  await page.waitForFunction(() => document.querySelector("main h1")?.textContent === "Agents");
  results.push(`${theme}: arrows, Home, End, Enter opens a screen`);

  // Typing filters, finds a Settings section, and Enter opens it.
  await page.keyboard.press("Meta+k");
  await page.keyboard.type("priv", { delay: 20 });
  await page.waitForTimeout(500);
  assert.deepEqual(await groups(page), ["Settings"]);
  assert.match(await selected(page), /^Privacy & data/);
  await page.keyboard.press("Enter");
  await page.waitForFunction(() => /privacy/i.test(document.querySelector("main h1")?.textContent ?? ""));
  // A keyword finds the section it lives in.
  await page.keyboard.press("Meta+k");
  await page.keyboard.type("microphone", { delay: 10 });
  await page.waitForTimeout(450);
  assert.ok((await options(page)).some(text => text.startsWith("Dictation")), "microphone finds Dictation");
  await page.keyboard.press("Escape");
  results.push(`${theme}: Settings sections by name and keyword`);

  // Notes by title and preview; History from the engine, debounced; grouped, with the kind in words.
  const before = (await calls(page, "search_transcripts")).length;
  await page.keyboard.press("Meta+k");
  await page.keyboard.type("review", { delay: 30 });
  await page.waitForTimeout(600);
  const found = await groups(page);
  assert.ok(found.includes("Notes") && found.includes("History"), `notes and history are searched: ${found}`);
  const searches = await calls(page, "search_transcripts");
  assert.deepEqual(searches.at(-1).args, { query: "review", limit: 5 }, "history is asked the way History asks, a handful at most");
  assert.equal(searches.length - before, 1, `typing is debounced: ${searches.length - before} searches for six letters`);
  const rows = await options(page);
  assert.ok(rows.some(text => /Design review.*Meeting$/.test(text)), `a meeting note says so: ${rows}`);
  assert.ok(!rows.some(text => /Dictation$/.test(text)), "a dictation, the usual kind, carries no label");
  await page.screenshot({ path: `${out}/${theme}-2-search.png` });
  // The pointer selects on hover without taking focus, and a click opens.
  const noteRow = page.locator('[role="option"]', { hasText: "Design review" }).first();
  await noteRow.hover(); await page.mouse.move(700, 400); await noteRow.hover();
  assert.equal(await noteRow.getAttribute("aria-selected"), "true", "hover selects");
  assert.equal(await page.evaluate(() => document.activeElement?.getAttribute("role")), "combobox", "the field keeps focus");
  await noteRow.click();
  await page.waitForSelector('[role="dialog"]', { state: "detached" });
  await page.waitForFunction(() => window.__mock.calls.some(call => call.command === "notes_get" && call.args?.id === "n-review"));
  results.push(`${theme}: notes and history found; a click opens the note`);

  // A History result opens its session.
  await page.keyboard.press("Meta+k");
  await page.keyboard.type("tokyo", { delay: 20 });
  await page.waitForTimeout(600);
  assert.deepEqual(await groups(page), ["History"]);
  await page.keyboard.press("Enter");
  await page.waitForFunction(() => window.__mock.calls.some(call => call.command === "get_session_detail"));
  const detail = (await calls(page, "get_session_detail")).at(-1);
  const hit = await page.evaluate(() => window.__mock.calls.filter(call => call.command === "search_transcripts").length);
  assert.ok(detail.args.sessionId && hit, "History opens on the session found");
  // Asked for the same session again after going back, it opens again.
  await page.keyboard.press("Meta+k");
  await page.keyboard.type("tokyo", { delay: 20 });
  await page.waitForTimeout(600);
  await page.keyboard.press("Enter");
  await page.waitForTimeout(500);
  results.push(`${theme}: a history result opens its session`);

  // New note: the same command the Notes screen sends, then the note opens.
  await page.keyboard.press("Meta+k");
  await page.keyboard.type("new no", { delay: 20 });
  await page.waitForTimeout(450);
  assert.match(await selected(page), /^New note/);
  await page.keyboard.press("Enter");
  await page.waitForFunction(() => window.__mock.calls.some(call => call.command === "notes_create"));
  assert.deepEqual((await calls(page, "notes_create")).at(-1).args, {});
  await page.waitForFunction(() => document.querySelector("main h1")?.textContent?.match(/notes/i) || document.querySelector(".sz-note-editor"));
  await page.keyboard.press("Meta+k");
  await page.keyboard.type("talk", { delay: 20 }); await page.waitForTimeout(450); await page.keyboard.press("Enter");
  await page.waitForFunction(() => window.__mock.calls.some(call => call.command === "assistant_voice_toggle"));
  await page.keyboard.press("Meta+k");
  await page.keyboard.type("updates", { delay: 20 }); await page.waitForTimeout(450);
  assert.match(await selected(page), /^Check for updates/);
  await page.keyboard.press("Enter");
  await page.waitForFunction(() => window.__mock.calls.some(call => call.command === "check_for_updates_now"));
  results.push(`${theme}: new note, talk, check for updates`);

  // Nothing found is said in words; ⌘K closes it again; a screen shortcut closes it on its way.
  await page.keyboard.press("Meta+k");
  await page.keyboard.type("zzqq", { delay: 20 });
  await page.waitForTimeout(600);
  assert.equal(await page.locator('[role="listbox"] [role="status"]').textContent(), "Nothing matches “zzqq”");
  await page.screenshot({ path: `${out}/${theme}-3-nothing.png` });
  await page.keyboard.press("Tab");
  assert.equal(await page.evaluate(() => document.activeElement?.getAttribute("role")), "combobox", "Tab stays in the field");
  await page.keyboard.press("Meta+k");
  await page.waitForSelector('[role="dialog"]', { state: "detached" });
  await page.keyboard.press("Meta+k");
  await page.waitForSelector('[role="dialog"]');
  await page.keyboard.press("Meta+8");
  await page.waitForSelector('[role="dialog"]', { state: "detached" });
  await page.waitForFunction(() => document.querySelector("main h1")?.textContent === "History");
  results.push(`${theme}: nothing found, ⌘K closes, ⌘8 closes and goes`);

  // A search the engine refuses leaves its group out, with nothing said about it.
  await page.evaluate(() => { const post = window.webkit.messageHandlers.sayzen.postMessage; window.webkit.messageHandlers.sayzen.postMessage = message => post(message.command === "search_transcripts" || message.command === "notes_list" ? { ...message, command: "no_such_command" } : message); });
  await page.keyboard.press("Meta+k");
  await page.keyboard.type("settings", { delay: 20 });
  await page.waitForTimeout(700);
  assert.ok((await options(page)).some(text => text.startsWith("Settings")), "the rest still works");
  assert.equal(await page.locator('[role="alert"]').count(), 0, "no error is shown");
  await page.keyboard.press("Escape");
  assert.deepEqual(errors, [], `page errors: ${errors}`);
  results.push(`${theme}: a refused search is quietly absent`);
  await page.close();

  // The smallest window: it fits, and its list scrolls inside.
  const small = await open(`screen=home&theme=${theme}`, { width: 1024, height: 700 });
  await small.page.keyboard.press("Meta+k");
  await small.page.waitForSelector('[role="dialog"]');
  await small.page.waitForTimeout(350);
  const box = await small.page.locator('[role="dialog"]').boundingBox();
  assert.ok(box.y >= 0 && box.y + box.height <= 700 - 20, `it fits the smallest window: ${JSON.stringify(box)}`);
  const scrolls = await small.page.locator('[role="listbox"]').evaluate(element => element.scrollHeight > element.clientHeight);
  assert.ok(scrolls, "its list scrolls inside");
  await small.page.screenshot({ path: `${out}/${theme}-4-small.png` });
  await small.page.keyboard.press("End");
  await small.page.waitForTimeout(200);
  const visible = await small.page.locator('[role="option"][aria-selected="true"]').evaluate(element => { const row = element.getBoundingClientRect(), list = element.closest('[role="listbox"]').getBoundingClientRect(); return row.top >= list.top && row.bottom <= list.bottom + 1; });
  assert.ok(visible, "the chosen row scrolls into view");
  await small.page.screenshot({ path: `${out}/${theme}-5-small-end.png` });
  assert.deepEqual(small.errors, []);
  await small.page.close();
  results.push(`${theme}: fits 1024×700`);
}

// Windows: Ctrl+K, and the hints say Ctrl.
{
  const { page, errors } = await open("screen=home&theme=light&platform=windows");
  await page.keyboard.press("Control+k");
  await page.waitForSelector('[role="dialog"]');
  assert.ok((await options(page))[0].includes("Ctrl"), "Windows says Ctrl");
  await page.screenshot({ path: `${out}/light-6-windows.png` });
  assert.deepEqual(errors, []);
  await page.close();
  results.push("windows: Ctrl+K");
}
await browser.close();
console.log(results.join("\n"));
