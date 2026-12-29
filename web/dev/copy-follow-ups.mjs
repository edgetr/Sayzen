// With Vite running in web/: PORT=5173 node dev/copy-follow-ups.mjs
// Only synthetic meetings. Inspect the local bridge request, never the system clipboard.
import assert from "node:assert/strict";
import { chromium } from "playwright";

const origin = `http://127.0.0.1:${process.env.PORT || 5173}`;
const browser = await chromium.launch();
const page = await browser.newPage({ viewport: { width: 1024, height: 700 } });
page.setDefaultTimeout(6000);
const errors = [];
page.on("pageerror", error => errors.push(error.message));
const trigger = page.getByRole("button", { name: "Copy follow-ups…" });
const dialog = page.getByRole("dialog", { name: "Copy follow-ups" });
const boxes = dialog.getByRole("checkbox");
const confirm = dialog.getByRole("button", { name: /^Copy/ });
const key = value => page.keyboard.press(value);
const calls = () => page.evaluate(() => window.__mock.calls.filter(call => call.command === "notes_copy_follow_ups").length);
const closed = () => dialog.waitFor({ state: "detached" });
const labels = ["Mira: Send the draft by Friday", "İpek: Gözden geçir 👋", "Confirm A & B < v2"];
const expected = ["Follow-ups from Sayzen", ...labels.map(text => "- [ ] " + text)].join("\n");

try {
  await page.route("**/*", route => new URL(route.request().url()).origin === origin ? route.continue() : route.abort());
  await page.goto(origin + "/dev/app.html?screen=notes/n-review", { waitUntil: "networkidle" });
  await page.evaluate(labels => {
    const { state, note, find, changed } = window.__mock.state.notes;
    const review = find("n-review");
    review.body = ["Private prose", "", "- [ ] " + labels[0], "- [x] Done", "- [ ] " + labels[1],
      "- [ ] Duplicate", "- [ ] " + labels[2], "- [ ] Duplicate", "- [ ] @Petal `<b>literal</b>`",
      "- [ ] Review [this](https://example.com/secret)\n  tomorrow"].join("\n");
    review.updated_at++;
    review.meeting.transcript[0].text = "- [ ] Private transcript";
    state.notes.push(note("other", "Other meeting", "- [ ] Other", "meeting", 1),
      note("long", "Large meeting", "- [ ] " + "a".repeat(32768) + "\n- [ ] Good", "meeting", 3),
      note("kept", "Shared copy", "- [ ] Private", "meeting", 2, { shared_by: { name: "Other" } }));
    const handler = window.webkit.messageHandlers.sayzen;
    const send = handler.postMessage;
    handler.postMessage = request => {
      if (request.command === "notes_copy_follow_ups") window.testCopy = request.args;
      send(request);
    };
    changed(review.id, "sayzen");
  }, labels);
  await page.getByRole("button", { name: "7 open follow-ups" }).waitFor();
  await trigger.press("Enter");
  await boxes.first().waitFor();
  // The hint stands alone even when a task itself names another app.
  assert.deepEqual(await dialog.locator("p").allTextContents(), ["Copy the selected tasks as a checklist. Changes won’t sync back."]);
  assert.equal(await boxes.count(), 7);
  assert(await confirm.isDisabled());
  await key("Space");
  await key("Escape");
  await closed();
  assert(await trigger.evaluate(node => node === document.activeElement));
  assert.equal(await calls(), 0);
  await key("Enter");
  await boxes.first().waitFor();
  assert(await confirm.isDisabled());
  for (const action of ["Space", "Tab", "Space", "Tab", "Tab", "Space"]) await key(action);
  assert.equal(await confirm.textContent(), "Copy 3 tasks");
  assert.equal(await calls(), 0);
  for (let i = 0; i < 5; i++) await key("Tab");
  assert(await confirm.evaluate(node => node === document.activeElement));
  await key("Enter");
  await page.getByText("Copied 3 follow-ups").waitFor();
  await closed();
  assert.equal(await calls(), 1);
  const request = await page.evaluate(() => window.testCopy);
  assert.deepEqual(request, { id: "n-review", updated_at: await page.evaluate(() => window.__mock.state.notes.find("n-review").updated_at), text: expected });
  assert.equal(await page.locator("article input[type=checkbox]:checked").count(), 1);

  await trigger.click();
  for (const i of [6, 5, 4]) await boxes.nth(i).check();
  assert(!await boxes.nth(2).isChecked());
  assert.equal(await dialog.locator("b, a").count(), 0);
  await confirm.click();
  await closed();
  assert.equal(await page.evaluate(() => window.testCopy.text),
    "Follow-ups from Sayzen\n- [ ] Duplicate\n- [ ] @Petal <b>literal</b>\n- [ ] Review this tomorrow");
  assert.equal(await page.evaluate(() => window.__mock.calls.some(({ command }) =>
    ["notes_update", "notes_ask", "open_external", "clipboard_write_text"].includes(command))), false);

  // A draft arriving during review must survive and invalidate the old selection.
  await trigger.click();
  await boxes.first().check();
  await page.locator(".sz-note-editor").evaluate(el => el.editor.commands.insertContentAt(1, "Draft "));
  await confirm.click();
  await closed();
  await page.waitForFunction(() => window.__mock.state.notes.find("n-review").body.startsWith("Draft "));
  assert.equal(await calls(), 2);

  // Simulate a change event, navigation while open, a retained copy, deletion and oversize refusal.
  await trigger.click();
  await boxes.first().check();
  await page.evaluate(() => {
    const { find, changed } = window.__mock.state.notes;
    const review = find("n-review");
    review.body = "- [ ] Replacement"; review.updated_at++; changed(review.id, "sayzen");
  });
  await closed();
  await page.locator("article").getByText("Replacement", { exact: true }).waitFor();
  await trigger.click();
  await boxes.first().check();
  await page.locator("aside [data-note=kept]").evaluate(node => node.click());
  await closed();
  await page.locator("article").getByText("Private", { exact: true }).waitFor();
  assert.equal(await trigger.count(), 0);
  await page.locator("aside [data-note=other]").click();
  await trigger.click();
  assert(await confirm.isDisabled());
  await boxes.first().check();
  await page.evaluate(() => window.sayzen.invoke("notes_delete", { id: "other" }));
  await closed();
  assert.equal(await calls(), 2);
  await page.locator("aside [data-note=long]").click();
  await trigger.click();
  await boxes.first().check();
  await dialog.getByRole("alert").filter({ hasText: /Over 32 KB/ }).waitFor();
  assert(await confirm.isDisabled());
  await key("Escape");
  await closed();
  assert.equal(await calls(), 2);
  assert.deepEqual(errors, []);
  console.log("Passed keyboard selection, cancellation, plain text, duplicates, draft, edit, navigation, retained copy, deletion and oversize refusal.");
} finally {
  await browser.close();
}
