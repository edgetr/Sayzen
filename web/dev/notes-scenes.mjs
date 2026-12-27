// Plays the Notes screen against the simulated engine (dev/mock/notes.js), checks what it sends back, and writes
// screenshots to dev/shots/notes/. Requires `npx vite` (PORT=… if it is not on 5173).
//   node dev/notes-scenes.mjs            THEME=light|dark  ACCENT=iris|ultramarine|clay|graphite|rose
import { chromium } from "playwright";
import assert from "node:assert/strict";
import fs from "node:fs";

const out = "dev/shots/notes";
fs.mkdirSync(out, { recursive: true });
const base = `http://localhost:${process.env.PORT || 5173}/dev/app.html`;
const themes = process.env.THEME ? [process.env.THEME] : ["light", "dark"];
const accent = process.env.ACCENT || "iris";
const results = [];

async function open(browser, query, theme) {
  const page = await browser.newPage({ viewport: { width: 1280, height: 800 }, deviceScaleFactor: 2 });
  const errors = [];
  page.on("pageerror", error => errors.push(error.message));
  await page.goto(`${base}?screen=notes&theme=${theme}&accent=${accent}${query ? `&${query}` : ""}`, { waitUntil: "networkidle" });
  await page.waitForSelector("h1");
  await page.waitForTimeout(500);
  return { page, errors };
}
const calls = (page, command) => page.evaluate(name => window.__mock.calls.filter(call => call.command === name), command);
const shot = (page, theme, name) => page.screenshot({ path: `${out}/${theme}-${accent}-${name}.png` });

for (const theme of themes) {
  const browser = await chromium.launch();

  // A note with its chat, then the list searched.
  {
    const { page, errors } = await open(browser, "", theme);
    await page.waitForSelector(".sz-note-editor h2");
    assert.equal(await page.locator(".sz-note-editor ul[data-type=taskList] li").count(), 3, "the checklist reads as a checklist");
    assert.equal(await page.locator(".sz-note-editor pre code").count(), 1, "code stays code");
    await shot(page, theme, "01-note"); results.push(`${theme}: note`);

    // Markdown typed turns into what it means, and is saved as Markdown.
    // At the end of the note (after its code block), typed as a person types.
    await page.evaluate(() => document.querySelector(".sz-note-editor").editor.commands.focus("end"));
    await page.waitForTimeout(150);
    await page.keyboard.press("ArrowDown");
    await page.keyboard.type("## Typed heading", { delay: 25 });
    await page.keyboard.press("Enter");
    await page.keyboard.type("[ ] a new checkbox", { delay: 25 });
    await page.waitForTimeout(900);
    const saves = await calls(page, "notes_update");
    assert.ok(saves.length > 0, "typing saves on its own");
    const body = saves.at(-1).args.body;
    assert.match(body, /\n## Typed heading\n/); assert.match(body, /\n- \[ \] a new checkbox/);
    assert.equal(await page.locator(".sz-note-editor h2", { hasText: "Typed heading" }).count(), 1, "# makes a heading as it is typed");
    assert.equal(typeof saves.at(-1).args.base_updated_at, "number", "a save says which version it changes");
    results.push(`${theme}: markdown in and out`);

    // A table survives: shown as a table, and written back as one.
    {
      const table = "| Owner | Task |\n| --- | --- |\n| Ege | Ship notes |\n| Mert | Windows |";
      const markdown = await page.evaluate(source => {
        const editor = document.querySelector(".sz-note-editor").editor;
        editor.commands.setContent(`Before\n\n${source}\n\nAfter`, { contentType: "markdown" });
        return editor.getMarkdown();
      }, table);
      assert.equal(await page.locator(".sz-note-editor table tr").count(), 3, "the table shows as a table");
      for (const cell of ["Owner", "Ship notes", "Mert", "Windows", "Before", "After"]) assert.ok(markdown.includes(cell), `${cell} survives`);
      assert.match(markdown, /\|\s*Ege\s*\|\s*Ship notes\s*\|/);
      results.push(`${theme}: tables kept`);
    }

    // Asking: Sayzen edits the note, says so, and Undo takes it back.
    await page.locator("textarea").fill("Add a summary section");
    await page.keyboard.press("Enter");
    await page.waitForTimeout(700);
    await shot(page, theme, "02-asking"); results.push(`${theme}: asking`);
    await page.waitForSelector("text=Added a Summary section", { timeout: 6000 });
    await page.waitForTimeout(400);
    assert.equal(await page.locator(".sz-note-editor h2", { hasText: "Summary" }).count(), 1, "Sayzen's edit shows in the editor");
    await shot(page, theme, "03-edited"); results.push(`${theme}: edited with Undo`);
    await page.getByRole("button", { name: "Undo" }).click();
    await page.waitForTimeout(500);
    assert.equal(await page.locator(".sz-note-editor h2", { hasText: "Summary" }).count(), 0, "Undo takes the edit back");

    // The microphone dictates into the ask box.
    await page.getByRole("button", { name: "Dictate" }).click();
    await page.waitForTimeout(800);
    assert.equal(await page.locator("textarea").getAttribute("placeholder"), "Listening");
    await shot(page, theme, "04-dictating");
    await page.waitForTimeout(3000);
    assert.equal(await page.locator("textarea").inputValue(), "Add a short summary at the top", "dictated words land in the ask box");
    results.push(`${theme}: dictation into the ask box`);

    await page.locator("input[type=search]").fill("selin");
    await page.waitForTimeout(500);
    assert.equal(await page.locator("aside li").count(), 1, "search narrows the list");
    await shot(page, theme, "05-search");
    assert.deepEqual(errors, []);
    await page.close();
  }

  // At the compact window size the title shares its row with Share and More.
  {
    const { page, errors } = await open(browser, "platform=windows", theme);
    await page.setViewportSize({ width: 900, height: 600 });
    await page.locator('[data-note="n-review"]').click();
    const title = page.getByRole("textbox", { name: "Title" });
    await page.waitForFunction(() => document.querySelector("article input")?.value === "Design review");
    await page.evaluate(() => document.fonts.ready);
    assert.ok(await title.evaluate(field => field.scrollWidth <= field.clientWidth), "the meeting title fits");
    const long = "Design review with the whole team and follow-up decisions for the next quarter";
    await title.fill(long);
    assert.equal(await title.evaluate(field => getComputedStyle(field).textOverflow), "clip");
    await title.press("End");
    await title.press("!");
    await title.press("Tab");
    assert.ok(await page.getByRole("button", { name: "Share", exact: true }).evaluate(button => button === document.activeElement));
    assert.equal(await title.evaluate(field => getComputedStyle(field).textOverflow), "ellipsis");
    assert.equal(await title.inputValue(), long + "!");
    await page.keyboard.press("Tab");
    assert.ok(await page.getByRole("button", { name: "More", exact: true }).evaluate(button => button === document.activeElement));
    results.push(`${theme}: compact note title, native editing and action order`);
    assert.deepEqual(errors, []);
    await page.close();
  }

  // No notes yet.
  {
    const { page, errors } = await open(browser, "notes=empty", theme);
    await page.waitForSelector("text=No notes yet");
    await shot(page, theme, "06-empty");
    await page.getByRole("button", { name: "New note" }).first().click();
    await page.waitForTimeout(600);
    assert.equal(await page.evaluate(() => document.activeElement?.getAttribute("aria-label")), "Title", "a new note starts at its title");
    await shot(page, theme, "07-new"); results.push(`${theme}: empty, then a new note`);
    assert.deepEqual(errors, []);
    await page.close();
  }

  // A long note: the ask box stays at the foot of the window as the note scrolls.
  {
    const { page, errors } = await open(browser, "notes=long", theme);
    await page.waitForSelector(".sz-note-editor h2");
    await page.evaluate(() => document.querySelector("main").scrollTo({ top: 1600 }));
    await page.waitForTimeout(300);
    const box = await page.locator("textarea").boundingBox();
    assert.ok(box && box.y + box.height < 800 && box.y > 600, "the ask box stays in view");
    await shot(page, theme, "08-long"); results.push(`${theme}: long note`);
    assert.deepEqual(errors, []);
    await page.close();
  }

  // A library of 400 notes: the rows near the top are drawn first, the rest by themselves or as soon as the list is
  // scrolled to them, and the scrollbar is true from the start.
  {
    const { page, errors } = await open(browser, "", theme);
    const rows = page.locator("aside li button"), scroller = page.locator("[data-note-scroller]");
    const [first, total] = await page.evaluate(() => {
      // No idle time yet, so only the scroll can draw more rows.
      window.__idle = window.requestIdleCallback; window.requestIdleCallback = () => 0;
      const { state, note } = window.__mock.state.notes;
      for (let i = 0; i < 400; i++) state.notes.push(note(`many-${i}`, `Filed ${i}`, i % 3 ? `Text of ${i}` : "", i % 4 ? "note" : "sayzen", 60 * 24 * 30 + i));
      window.__mock.emit("notes-changed", { id: "many-0", source: "person" });
      return new Promise(resolve => {
        const watch = new MutationObserver(() => {
          const drawn = document.querySelectorAll("aside li button").length;
          if (drawn > 20) { watch.disconnect(); resolve([{ drawn, height: document.querySelector("[data-note-scroller]").scrollHeight }, state.notes.length]); }
        });
        watch.observe(document.body, { childList: true, subtree: true });
      });
    });
    assert.ok(first.drawn < 100, "a long list starts with the rows near the top");
    // A jump to the end shows the last note without waiting for the rows between.
    await scroller.evaluate(element => element.scrollTo({ top: element.scrollHeight }));
    await page.getByRole("button", { name: /^Filed 399/ }).waitFor({ timeout: 1000 });
    // Wherever the list is scrolled to, up from the end or by a jump into the middle, rows fill what is in view.
    for (const part of [0.9, 0.75, 0.4, 0.55, 0.1, 1]) {
      await scroller.evaluate((element, part) => element.scrollTo({ top: part * (element.scrollHeight - element.clientHeight) }), part);
      await page.waitForFunction(() => {
        const view = document.querySelector("[data-note-scroller]").getBoundingClientRect();
        const gap = [...document.querySelectorAll("aside li")].find(row => !row.querySelector("button"))?.getBoundingClientRect();
        return !gap || gap.bottom <= view.top || gap.top >= view.bottom;
      }, null, { timeout: 1000 });
    }
    assert.equal(await rows.evaluateAll(all => new Set(all.map(row => row.querySelector("span span").textContent)).size), await rows.count(), "no note is there twice");
    assert.ok(Math.abs(await scroller.evaluate(element => element.scrollHeight) - first.height) <= 2, "the list keeps its height");
    // Left alone, the list completes itself, for the keyboard and VoiceOver.
    await page.evaluate(() => { window.requestIdleCallback = window.__idle; });
    await page.getByRole("button", { name: "Hide the list" }).click();
    await page.getByRole("button", { name: "Home", exact: true }).click();
    await page.getByRole("heading", { name: "Home" }).waitFor();
    await page.getByRole("button", { name: "Notes", exact: true }).click();
    await page.getByRole("button", { name: "Show the list" }).click();
    await page.waitForFunction(count => document.querySelectorAll("aside li button").length === count, total);
    assert.ok(Math.abs(await scroller.evaluate(element => element.scrollHeight) - first.height) <= 2, "and still has it when complete");
    await page.getByRole("button", { name: /^Filed 399/ }).click();
    await page.waitForFunction(() => document.querySelector("article input")?.value === "Filed 399");
    await page.locator("aside input").fill("Filed 27");
    await page.waitForFunction(() => { const found = [...document.querySelectorAll("aside li button")]; return found.length > 0 && found.every(row => row.textContent.includes("27")); });
    assert.equal(await page.locator("article input").inputValue(), "Filed 399", "the open note stays while searching");
    results.push(`${theme}: 400 notes by scroll, by themselves and by search`);
    assert.deepEqual(errors, []);
    await page.close();
  }

  // The keyboard alone, with no idle time and no rows drawn by the scroll: Shift+Tab from the note enters a list of 400 by its true last row and Tab
  // from the search field by its first, and every row follows in order, the person's own notes before shared ones.
  {
    const { page, errors } = await open(browser, "", theme);
    await page.evaluate(() => {
      window.requestIdleCallback = () => 0;
      window.IntersectionObserver = class { observe() {} unobserve() {} disconnect() {} }; // nor rows drawn by the scroll
      const { state, note } = window.__mock.state.notes;
      const shared = { id: "", role: "editor", account: "someone", deployment: "https://example.com" };
      for (let i = 0; i < 400; i++) state.notes.push(note(`many-${i}`, `Filed ${i}`, i % 3 ? `Text of ${i}` : "", "note", 60 * 24 * 30 + i));
      for (let i = 0; i < 90; i++) state.notes.push(note(`theirs-${i}`, `Theirs ${i}`, i % 2 ? `Text of ${i}` : "", "note", i, { shared: { ...shared, id: `s-${i}` } }));
      window.__mock.emit("notes-changed", { id: "many-0", source: "person" });
    });
    await page.getByRole("button", { name: /^Theirs 0/ }).waitFor();
    const order = await page.evaluate(() => {
      const all = [...window.__mock.state.notes.state.notes].sort((a, b) => b.updated_at - a.updated_at);
      return [...all.filter(note => !note.shared), ...all.filter(note => note.shared)].map(note => note.title || "Untitled");
    });
    const focused = () => page.evaluate(() => document.activeElement.closest("aside li") ? document.activeElement.querySelector("span span").textContent : null);
    const walk = async (key, count = Infinity) => {
      const seen = [];
      for (;;) {
        await page.keyboard.press(key);
        const row = await focused();
        if (row === null) return seen;
        seen.push(row);
        if (seen.length >= count) return seen;
      }
    };
    const drawn = () => page.locator("aside li button").count();
    const field = page.locator("aside input"), title = page.getByRole("textbox", { name: "Title" });
    const early = await drawn();
    assert.ok(early < 200, "most rows wait");

    // Backwards from the note, over the shared notes and into the person's own.
    await title.focus();
    assert.deepEqual(await walk("Shift+Tab", 200), order.slice(-200).reverse(), "Shift+Tab: the last row, then the ones before it");
    assert.ok(await drawn() < order.length, "without drawing the whole list");
    const gaps = await page.evaluate(() => [...document.querySelectorAll("aside li")].filter(row => !row.querySelector("button")).map(row => [row.getAttribute("aria-hidden"), row.tabIndex, row.childElementCount]));
    assert.ok(gaps.every(([hidden, tab, inside]) => hidden === "true" && tab === -1 && inside === 0), "what stands for missing rows can't be focused");

    // New notes at the top, then all the missing rows: the focus stays on its row and in place.
    const held = await page.evaluateHandle(() => document.activeElement);
    const same = () => page.evaluate(row => row === document.activeElement && row.isConnected, held);
    await page.evaluate(() => {
      const { state, note } = window.__mock.state.notes;
      for (let i = 0; i < 60; i++) state.notes.push(note(`new-${i}`, `Newer ${i}`, "", "note", -60 + i));
      window.__mock.emit("notes-changed", { id: "new-0", source: "person" });
    });
    await page.getByRole("button", { name: /^Newer 0/ }).waitFor();
    assert.ok(await same(), "the focused row outlives new notes");
    order.unshift(...Array.from({ length: 60 }, (_, i) => `Newer ${i}`));
    assert.deepEqual(await walk("Shift+Tab"), order.slice(0, -200).reverse(), "Shift+Tab goes on to the first row");
    assert.ok(await field.evaluate(input => input === document.activeElement || input.parentElement.contains(document.activeElement)), "and leaves for the search field");

    // A row near the top, with more new notes than the list has drawn there: they push it among the missing rows.
    await field.focus(); await walk("Tab", 5);
    const high = await page.evaluateHandle(() => document.activeElement);
    await page.evaluate(() => {
      const { state, note } = window.__mock.state.notes;
      for (let i = 0; i < 700; i++) state.notes.push(note(`newest-${i}`, `Newest ${i}`, "", "note", -900 + i));
      window.__mock.emit("notes-changed", { id: "newest-0", source: "person" });
    });
    await page.getByRole("button", { name: /^Newest 0/ }).waitFor();
    order.unshift(...Array.from({ length: 700 }, (_, i) => `Newest ${i}`));
    assert.ok(await drawn() < order.length, "some rows wait again");
    assert.ok(await page.evaluate(row => row === document.activeElement && row.isConnected, high), "a focused row pushed down keeps the focus");
    assert.deepEqual(await walk("Tab", 30), order.slice(705, 735), "and Tab goes on from it");

    // Forwards through every row, and on to the note.
    await field.focus();
    assert.deepEqual(await walk("Tab"), order, "Tab: every row in order");
    assert.ok(await title.evaluate(input => input === document.activeElement), "and on to the note");

    // A search that finds many, half of them without text, then all notes again.
    const settle = () => page.waitForTimeout(400);
    await field.fill("Filed"); await settle();
    await title.focus();
    const found = Array.from({ length: 400 }, (_, i) => `Filed ${i}`);
    assert.deepEqual(await walk("Shift+Tab", 60), found.slice(-60).reverse(), "a search's results from their end");
    await field.fill("Filed 27"); await settle();
    const few = found.filter(name => name.includes("27"));
    assert.deepEqual(await walk("Tab"), few, "a shorter result");
    await field.fill(""); await settle();
    await title.focus();
    assert.deepEqual(await walk("Shift+Tab", 100), order.slice(-100).reverse(), "and all notes again");
    assert.deepEqual(errors, []);
    await page.close();
  }

  // The same list left to complete itself while a row in it is focused: the row keeps the focus and its place.
  {
    const { page, errors } = await open(browser, "", theme);
    await page.evaluate(() => {
      window.__waiting = []; window.__idle = window.requestIdleCallback; window.requestIdleCallback = work => window.__waiting.push(work);
      window.cancelIdleCallback = id => { window.__waiting[id - 1] = null; };
      const { state, note } = window.__mock.state.notes;
      for (let i = 0; i < 400; i++) state.notes.push(note(`many-${i}`, `Filed ${i}`, i % 3 ? `Text of ${i}` : "", "note", 60 * 24 * 30 + i));
      window.__mock.emit("notes-changed", { id: "many-0", source: "person" });
    });
    await page.getByRole("button", { name: /^Filed 0/ }).waitFor();
    await page.getByRole("textbox", { name: "Title" }).focus();
    for (let i = 0; i < 5; i++) await page.keyboard.press("Shift+Tab");
    const place = () => page.evaluate(() => [document.activeElement.textContent, Math.round(document.activeElement.getBoundingClientRect().top)]);
    const before = await place();
    assert.match(before[0], /^Filed 395/);
    await page.waitForFunction(count => {
      for (const work of window.__waiting.splice(0, window.__waiting.length, ...window.__waiting.map(() => null))) work?.();
      return document.querySelectorAll("aside li button").length === count;
    }, await page.evaluate(() => window.__mock.state.notes.state.notes.length));
    assert.deepEqual(await place(), before, "completing the list moves neither the focus nor the row");
    results.push(`${theme}: 400 notes by Tab and Shift+Tab, without idle time`);
    assert.deepEqual(errors, []);
    await page.close();
  }

  // Where the rows drawn from both ends meet, none is lost: by size alone, after one idle step, from the end by the
  // keyboard, and by a search. The focused row stays focused as the list goes from partly drawn to whole.
  {
    const { page, errors } = await open(browser, "", theme);
    await page.evaluate(() => {
      window.__waiting = new Map(); let next = 1;
      window.requestIdleCallback = work => { window.__waiting.set(next, work); return next++; };
      window.cancelIdleCallback = id => { window.__waiting.delete(id); };
      window.__Observer = window.IntersectionObserver;
      window.__idleStep = () => { const works = [...window.__waiting.values()]; window.__waiting.clear(); works.forEach(work => work()); };
    });
    const field = page.locator("aside input"), title = page.getByRole("textbox", { name: "Title" });
    const names = count => Array.from({ length: count }, (_, i) => `Filed ${i}`);
    // A fresh list of this many notes: Notes is left and opened again.
    const fresh = async count => {
      await page.getByRole("button", { name: "Home", exact: true }).click();
      await page.getByRole("heading", { name: "Home" }).waitFor();
      await page.getByRole("button", { name: "Notes", exact: true }).click();
      await page.locator("aside li button").first().waitFor();
      await page.evaluate(count => {
        const { state, note } = window.__mock.state.notes;
        state.notes = Array.from({ length: count }, (_, i) => note(`many-${i}`, `Filed ${i}`, i % 3 ? `Text of ${i}` : "", "note", 100 + i));
        window.__mock.emit("notes-changed", { id: "many-0", source: "person" });
      }, count);
      await page.waitForFunction(count => document.querySelector("aside li button")?.getAttribute("aria-current") && document.querySelector("aside li").ariaSetSize === String(count), count);
    };
    const list = () => page.evaluate(() => ({
      rows: [...document.querySelectorAll("aside li button")].map(row => row.querySelector("span span").textContent),
      missing: [...document.querySelectorAll("aside li")].some(row => !row.querySelector("button")),
    }));
    const whole = async (count, message) => assert.deepEqual(await list(), { rows: names(count), missing: false }, message);

    for (const count of [39, 40, 41, 50, 59, 60]) { await fresh(count); await whole(count, `${count} notes are all there at once`); }
    for (const count of [61, 120, 121, 130, 140, 141]) {
      await fresh(count);
      const { rows, missing } = await list();
      assert.ok(missing && rows.length < count && rows[0] === "Filed 0" && rows.at(-1) === `Filed ${count - 1}`, `${count} notes: both ends, and room for the rest`);
      await title.focus(); await page.keyboard.press("Shift+Tab");
      const held = await page.evaluateHandle(() => document.activeElement);
      await page.evaluate(() => window.__idleStep());
      if (count > 140) await page.evaluate(() => new Promise(done => setTimeout(done, 100))).then(() => page.evaluate(() => window.__idleStep()));
      await page.waitForFunction(count => document.querySelectorAll("aside li button").length === count, count);
      await whole(count, `${count} notes are all there after an idle step`);
      assert.ok(await held.evaluate(row => row === document.activeElement && row.textContent.startsWith(`Filed ${document.querySelectorAll("aside li").length - 1}`)), "the last row keeps the focus");
    }
    // Met from the end: only the keyboard draws rows here.
    await page.evaluate(() => { window.IntersectionObserver = class { observe() {} unobserve() {} disconnect() {} }; });
    await fresh(130); await title.focus();
    for (let i = 129; i >= 0; i--) {
      await page.keyboard.press("Shift+Tab");
      assert.equal(await page.evaluate(() => document.activeElement.querySelector("span span")?.textContent), `Filed ${i}`, "one row back at a time");
    }
    await whole(130, "130 notes met from the end");
    await page.evaluate(() => { window.IntersectionObserver = window.__Observer; });
    // Search in 130 notes: 49 results (fewer than both ends hold), 12, 130 and all again keep every row.
    await fresh(130);
    for (const query of ["Filed 1", "Filed 12", "Filed", ""]) {
      await field.fill(query); await page.waitForTimeout(400);
      const expected = names(130).filter(name => query.split(" ").every(word => name.includes(word)));
      await title.focus();
      const seen = [];
      for (;;) { await page.keyboard.press("Shift+Tab"); const row = await page.evaluate(() => document.activeElement.closest("aside li") && document.activeElement.querySelector("span span").textContent); if (!row) break; seen.push(row); }
      assert.deepEqual(seen, expected.reverse(), `every row for "${query}"`);
    }
    results.push(`${theme}: rows from both ends meet without losing any`);
    assert.deepEqual(errors, []);
    await page.close();
  }

  // Without a key, writing works and the ask box says what asking needs.
  {
    const { page, errors } = await open(browser, "notes=nokey", theme);
    await page.waitForSelector("text=Asking Sayzen needs an API key");
    await shot(page, theme, "09-nokey"); results.push(`${theme}: no key`);
    assert.deepEqual(errors, []);
    await page.close();
  }
  await browser.close();
}

console.log(results.map(line => `ok  ${line}`).join("\n"));
console.log(`screenshots in ${out}/`);
