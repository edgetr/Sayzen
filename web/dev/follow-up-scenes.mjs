// With Vite running in web/: PORT=5173 node dev/follow-up-scenes.mjs
// Only generated notes and the in-memory account. No recording, provider or live sync.
import assert from "node:assert/strict";
import { chromium } from "playwright";

const browser = await chromium.launch();
const origin = `http://127.0.0.1:${process.env.PORT || 5173}`;
const page = await browser.newPage({ viewport: { width: 1120, height: 720 } });
const errors = [];
page.on("pageerror", error => errors.push(error.message));
page.setDefaultTimeout(6000);
await page.route("**/*", route => new URL(route.request().url()).origin === origin ? route.continue() : route.abort());
const side = page.locator("aside");
const rows = side.locator("[data-note]");
const item = text => side.getByText(text, { exact: true });
const boxes = page.locator("article input[type=checkbox]");
const waitForBox = index => page.waitForFunction(i => document.activeElement === document.querySelectorAll("article input[type=checkbox]")[i], index);
const body = id => page.evaluate(id => window.__mock.state.notes.find(id).body, id);
const saves = () => page.evaluate(() => window.__mock.calls.filter(call => call.command === "notes_update").length);

try {
  await page.goto(`${origin}/dev/app.html?screen=notes/n-review&account=shared`, { waitUntil: "networkidle" });
  await item("Monday standup").waitFor();
  await page.evaluate(() => {
    const { state, note, changed, find } = window.__mock.state.notes;
    const viewer = state.notes.find(value => value.shared?.id === "s-standup");
    viewer.body = "- [ ] Read only"; viewer.updated_at++;
    const review = find("n-review");
    review.meeting.transcript[0].text = "- [ ] Transcript only";
    state.notes.push(
      note("pair", "Weekly", "Keep this prose.\n\n- [ ] 同じ\n- [ ] 同じ\n- [x] Done", "meeting", 10),
      note("pending", "Pending", "Writing the notes…", "meeting", 11),
    );
    window.__mock.delay = 20;
    changed(null, "person");
  });
  await item("Weekly").waitFor();
  await page.getByRole("button", { name: "2 open follow-ups" }).click();
  await waitForBox(0);
  await page.getByRole("tab", { name: "Follow-ups" }).click();
  await item("Read only").waitFor();
  assert.equal(await rows.count(), 5, "no regular note, transcript, pending placeholder or completed rows");
  assert.equal(await saves(), 0);

  // Leave immediately after typing. The departing editor must flush the prose.
  await page.locator(".sz-note-editor").evaluate(el => el.editor.commands.insertContentAt(1, "Draft "));
  await item("同じ").nth(1).click();
  await waitForBox(1);
  await page.waitForFunction(() => window.__mock.state.notes.find("n-review").body.includes("Draft "));
  assert.equal(await saves(), 1);
  await page.keyboard.press("Space");
  await item("同じ").nth(1).waitFor({ state: "detached" });
  await item("同じ").first().waitFor();
  assert.equal((await body("pair")).trim(), "Keep this prose.\n\n- [ ] 同じ\n- [x] 同じ\n- [x] Done");
  assert.equal(await saves(), 2);
  await item("Show completed").click();
  await item("同じ").nth(1).click();
  await waitForBox(1);
  await page.keyboard.press("Space");
  await page.waitForFunction(() => window.__mock.state.notes.find("pair").body.includes("- [ ] 同じ\n- [ ] 同じ"));
  await item("Hide completed").click();

  await item("Read only").click();
  await waitForBox(0);
  assert.equal(await page.locator(".sz-note-editor").getAttribute("contenteditable"), "false");
  await page.keyboard.press("Space");
  assert.equal(await boxes.first().isChecked(), false);

  // A stale row can open the meeting but must not focus its replacement.
  await page.evaluate(() => {
    const pair = window.__mock.state.notes.find("pair");
    pair.body = "- [ ] Replacement"; pair.updated_at++;
  });
  await item("同じ").nth(1).click();
  await page.getByText(/The note changed/).waitFor();
  assert.equal(await page.locator("input[type=checkbox]:focus").count(), 0);
  // The stale selection itself refreshes the list, even without a change event.
  await item("Replacement").waitFor();
  assert.equal(await item("同じ").count(), 0);
  assert.equal(await saves(), 3, "no write on the viewer or stale jump");

  // A summary arrives after the list opened, then a failed write is retried.
  await page.evaluate(() => {
    const { find, changed } = window.__mock.state.notes;
    const pending = find("pending");
    pending.body = "## Düzenleme\n\n- [ ] Görüş"; pending.updated_at++;
    changed("pending", "sayzen");
    const handler = window.webkit.messageHandlers.sayzen;
    const send = handler.postMessage;
    handler.postMessage = request => {
      if (request.command !== "notes_update") return send(request);
      handler.postMessage = send;
      window.__sayzenReject(request.id, { kind: "notes", code: "notes_unavailable", message: "Simulated failure" });
    };
  });
  const search = side.getByRole("searchbox", { name: "Search follow-ups" });
  await search.fill("pending gorus");
  await item("Görüş").waitFor();
  assert.equal(await rows.count(), 1);
  await search.fill("");
  await item("Görüş").click();
  await waitForBox(0);
  await page.keyboard.press("Space");
  await page.getByText(/Changes not saved/).waitFor();
  assert.equal((await body("pending")).includes("[ ]"), true);
  await item("Görüş").waitFor();
  await page.getByRole("button", { name: "Retry save" }).click();
  await item("Görüş").waitFor({ state: "detached" });
  assert.match(await body("pending"), /\[x\] Görüş/);
  await page.evaluate(() => window.sayzen.invoke("notes_delete", { id: "pair" }));
  await item("Replacement").waitFor({ state: "detached" });
  assert.equal(await saves(), 4);

  // Reading a note with the list put away must not restart a paged search or read hidden meetings.
  await page.evaluate(() => {
    const { note, state, changed } = window.__mock.state.notes;
    const tasks = Array.from({ length: 42 }, (_, i) => "- [ ] Agenda item " + (i + 1));
    state.notes.push(note("agenda", "Planning", tasks.join("\n"), "meeting", 5));
    changed(null, "person");
  });
  await search.fill("agenda");
  await item("Show more").click();
  await item("Agenda item 38").click();
  await waitForBox(37);
  const scrollTop = () => side.locator("[data-note-scroller]").evaluate(el => el.scrollTop);
  const top = await scrollTop();
  assert.ok(top > 0);
  const reads = () => page.evaluate(() => window.__mock.calls.filter(c => c.command === "notes_meeting_bodies").length);
  const before = await reads();
  await page.getByRole("button", { name: /Hide the list/ }).click();
  await page.evaluate(async () => {
    const { find, changed } = window.__mock.state.notes;
    find("pending").updated_at++;
    changed("pending", "person");
    // Let the change's list read and the resulting render finish.
    await window.sayzen.invoke("notes_list");
    await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
  });
  assert.equal(await reads(), before);
  await page.getByRole("button", { name: /Show the list/ }).click();
  await item("Agenda item 38").waitFor();
  assert.equal(await search.inputValue(), "agenda");
  assert.equal(await scrollTop(), top);
  await search.fill("");
  assert.equal(await scrollTop(), 0);
  assert.equal(await rows.count(), 30);
  assert.deepEqual(errors, []);
  console.log("Passed meeting isolation, draft navigation, duplicate completion and reopening, viewer, stale row, partial summary, failed save, retry and deletion.");
} finally {
  await browser.close();
}
