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
      for (let i = 0; i < 400; i++) state.notes.push(note(`many-${i}`, `Filed ${i}`, i % 3 ? `Text of ${i}` : "", "note", 60 * 24 * 30 + i));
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
    assert.equal(await rows.count(), total, "every note is there");
    assert.ok(Math.abs(await scroller.evaluate(element => element.scrollHeight) - first.height) < 12, "the list keeps its height");
    // Left alone, the list completes itself, for the keyboard and VoiceOver.
    await page.evaluate(() => { window.requestIdleCallback = window.__idle; });
    await page.getByRole("button", { name: "Hide the list" }).click();
    await page.getByRole("button", { name: "Home", exact: true }).click();
    await page.getByRole("heading", { name: "Home" }).waitFor();
    await page.getByRole("button", { name: "Notes", exact: true }).click();
    await page.getByRole("button", { name: "Show the list" }).click();
    await page.waitForFunction(count => document.querySelectorAll("aside li button").length === count, total);
    await page.getByRole("button", { name: /^Filed 399/ }).click();
    await page.waitForFunction(() => document.querySelector("article input")?.value === "Filed 399");
    await page.locator("aside input").fill("Filed 27");
    await page.waitForFunction(() => { const found = [...document.querySelectorAll("aside li button")]; return found.length > 0 && found.every(row => row.textContent.includes("27")); });
    assert.equal(await page.locator("article input").inputValue(), "Filed 399", "the open note stays while searching");
    results.push(`${theme}: 400 notes by scroll, by themselves and by search`);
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
