// With Vite running in web/: PORT=5173 node dev/copy-follow-ups.mjs
// Dispatch only isolated Copy events. Never use a clipboard shortcut or the system pasteboard.
import assert from "node:assert/strict";
import { chromium } from "playwright";

const origin = `http://127.0.0.1:${process.env.PORT || 5173}`;
const browser = await chromium.launch();
const page = await browser.newPage();
const errors = [];
page.on("pageerror", error => errors.push(error.message));
page.setDefaultTimeout(6000);
await page.route("**/*", route => new URL(route.request().url()).origin === origin ? route.continue() : route.abort());
const editor = page.locator(".sz-note-editor");
const labels = ["Mira: Send the draft by Friday", "İpek: Gözden geçir 👋", "Confirm A & B < v2"];
const tasks = rows => rows.map(row => "- [ ] " + row).join("\n");

async function open(id) {
  await page.locator(`aside [data-note="${id}"]`).click();
  await page.waitForFunction(id => {
    const el = document.querySelector(".sz-note-editor");
    return el?.editor?.isInitialized && el.querySelector("h1")?.textContent === id;
  }, id);
}

async function check(count, options = {}) {
  const result = await editor.evaluate((el, { start = 0, end = start, left = 0, right = 0, reverse, stale, draft, mismatch, keyboard }) => {
    const ed = el.editor;
    if (draft) ed.commands.insertContentAt(1, "Draft ");
    const rows = [];
    ed.state.doc.descendants((node, pos, parent) => {
      if (node.type.name === "paragraph" && parent?.type.name === "taskItem")
        rows.push({ from: pos + 1, to: pos + 1 + node.content.size });
    });
    if (!keyboard) {
      const from = rows[start].from + left, to = rows[end].to - right;
      ed.view.focus();
      ed.commands.setTextSelection(reverse ? { from: to, to: from } : { from, to });
    }
    if (stale) window.__mock.state.notes.changed("valid", "sayzen");
    if (mismatch) window.getSelection().collapseToStart();
    const before = ed.state;
    const { dom, text } = ed.view.serializeForClipboard(before.selection.content());
    const transfer = new DataTransfer();
    const event = new ClipboardEvent("copy", { clipboardData: transfer, bubbles: true, cancelable: true });
    const calls = window.__mock.calls.length;
    el.dispatchEvent(event);
    return { handled: event.defaultPrevented, types: transfer.types, html: transfer.getData("text/html"),
      plain: transfer.getData("text/plain"), originalHTML: dom.innerHTML, text,
      unchanged: ed.state === before && calls === window.__mock.calls.length };
  }, options);
  assert(result.handled && result.unchanged);
  assert.deepEqual(result.types, ["text/html", "text/plain"]);
  assert.equal(result.plain, result.text);
  const expected = count ? result.originalHTML.replace(">", ` class="sz-open-tasks-v1-${count}">`) : result.originalHTML;
  assert.equal(result.html, expected);
  return result.plain;
}

try {
  await page.goto(`${origin}/dev/app.html?screen=notes/n-review`, { waitUntil: "networkidle" });
  await page.evaluate(({ simple, many, limit }) => {
    const { state, note, changed } = window.__mock.state.notes;
    const add = (id, body, extra = {}) => state.notes.push(note(id, id, `# ${id}\n\n${body}\n\nEnd`, "meeting", 1, extra));
    add("valid", simple + "\n- [x] Done");
    add("mixed", "- [ ] A\n\nProse\n\n- [ ] B");
    add("complex", "- [ ] **Bold**\n- [ ] [Link](https://example.org)\n- [ ] Parent\n  - [ ] Child\n\n> - [ ] Quote");
    add("invalid", "- [ ] A\u001fB\n- [ ] A\u0085B\n- [ ] A\u007fB\n- [ ] A\u0001B\n- [ ] A\u009fB");
    add("multiline", "- [ ] Two  \n  lines\n- [ ] A\n- [ ] \n- [ ] B");
    add("large", many);
    add("bytes", limit);
    add("ordinary", simple, { kind: "note" });
    add("retained", simple, { shared_by: { name: "Other" } });
    add("shared", simple, { shared: { id: "shared", role: "owner", account: "offline" } });
    window.__mock.delay = 10;
    changed(null, "person");
  }, { simple: tasks([...labels, "Same", "Same"]), many: tasks(Array(101).fill("A")),
    limit: tasks(["👋".repeat(8192), "👋".repeat(8192) + "x"]) });

  await open("valid");
  assert.equal(await check(1), labels[0]);
  assert.equal(await check(3, { end: 2, reverse: true }), labels.join("\n\n\n\n"));
  assert.equal(await check(2, { start: 3, end: 4 }), "Same\n\n\n\nSame");
  await check(0, { end: 2, left: 1 });
  await check(0, { end: 2, right: 1 });
  await check(0, { end: 5 });
  await check(0, { start: 5 });
  await check(0, { mismatch: true });
  await check(1);
  await page.keyboard.press("ArrowLeft");
  for (let i = 0; i < labels[0].length; i++) await page.keyboard.press("Shift+ArrowRight");
  await page.waitForFunction(label => window.getSelection()?.toString() === label, labels[0]);
  assert.equal(await check(1, { keyboard: true }), labels[0]);
  await check(0, { stale: true });

  await open("mixed");
  await check(0, { end: 1 });
  for (const id of ["complex", "invalid"]) {
    await open(id);
    for (let start = 0; start < 5; start++) await check(0, { start });
  }
  await open("multiline");
  await check(0);
  await check(0, { start: 1, end: 3 });
  await open("large");
  await check(100, { end: 99 });
  await check(0, { end: 100 });
  await open("bytes");
  await check(1);
  await check(0, { start: 1 });
  for (const id of ["ordinary", "retained", "shared"]) {
    await open(id);
    await check(0);
  }
  await open("valid");
  await check(0, { draft: true });
  await page.waitForFunction(() => window.__mock.state.notes.find("valid").body.includes("Draft "));
  await page.waitForFunction(() => document.querySelector('aside [data-note="valid"]').textContent.includes("Draft"));
  await check(1);
  assert.deepEqual(errors, []);
  console.log("Passed: isolated editor Copy, exact formats, keyboard selection, boundaries, privacy and save lifecycle.");
} finally {
  await browser.close();
}
