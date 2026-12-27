// Run with the local mock engine from web/ using PORT=5173 node dev/failure-scenes.mjs.
// All faults are at the page's message handler. No files, audio devices or accounts are used.
import assert from "node:assert/strict";
import { chromium } from "playwright";

const base = "http://localhost:" + (process.env.PORT || 5173);
const browser = await chromium.launch();
try {
  const page = await browser.newPage({ reducedMotion: "reduce" });
  page.setDefaultTimeout(5000);
  const errors = [];
  page.on("pageerror", error => errors.push(error.message));
  await page.route("**/*", route => route.request().url().startsWith(base + "/") ? route.continue() : route.abort());
  const open = screen => page.goto(base + "/dev/app.html?screen=" + screen);
  const button = name => page.getByRole("button", { name, exact: true });
  const title = page.getByRole("textbox", { name: "Title", exact: true });
  const saved = () => page.evaluate(() => window.sayzen.invoke("notes_get", { id: "n-plan" }));
  const inject = (command, ...faults) => page.evaluate(({ command, faults }) => {
    const handler = window.webkit.messageHandlers.sayzen;
    const post = handler.postMessage;
    const resolve = window.__sayzenResolve;
    const drop = new Set();
    let held;
    const attempts = [];
    window.attempts = attempts;
    window.commits = 0;
    window.stopCounting?.();
    window.stopCounting = window.sayzen.listen("notes-changed", event => { if (event.source === "person") window.commits++; });
    const reject = (id, code) => window.__sayzenReject(id, { kind: "system", code, message: "Private fixture diagnostic" });
    window.__sayzenResolve = (id, value) => {
      if (id === held) { window.resume = () => reject(id, "timeout"); return; }
      if (drop.delete(id)) return reject(id, "timeout");
      resolve(id, value);
    };
    handler.postMessage = message => {
      if (message.command !== command) return post(message);
      attempts.push(message.args);
      const fault = faults.shift();
      if (fault === "partial") {
        drop.add(message.id);
        return post({ ...message, args: { ...message.args, snippetTriggers: [] } });
      }
      if (fault === "holdReply") { held = message.id; return post(message); }
      if (fault === "holdTimeout") { window.resume = () => reject(message.id, "timeout"); return; }
      if (fault === "hold") { window.resume = () => post(message); return; }
      if (fault === "malformed") return resolve(message.id, "invalid!");
      if (fault === "drop") drop.add(message.id);
      else if (fault) return reject(message.id, fault);
      post(message);
    };
  }, { command, faults });

  await open("notes/n-plan");
  await title.waitFor();
  const original = await saved();
  await inject("notes_update", "notes_unavailable", "notes_unavailable");
  await title.fill("Friday ferry");
  await page.locator("[data-note-body]").fill("Keep the boarding passes.");
  const retry = button("Retry save");
  await retry.waitFor();
  // The fixture starts with a Markdown heading. Preserve its actual serialization across retries.
  const markdown = await page.evaluate(() => window.attempts[0].body);
  assert.match(markdown, /Keep the boarding passes\./);
  await page.locator('[data-note="n-groceries"]').click();
  await page.waitForFunction(() => document.querySelector("article input")?.value === "Groceries");
  await page.locator('[data-note="n-plan"]').click();
  await retry.waitFor();
  assert.equal(await title.inputValue(), "Friday ferry");
  assert.equal((await page.locator("[data-note-body]").innerText()).trimEnd(), "Keep the boarding passes.");
  assert.equal((await saved()).updated_at, original.updated_at);
  await retry.press("Enter");
  await page.waitForFunction(() => window.attempts.length === 2);
  assert.equal(await page.evaluate(() => window.commits), 0);
  await retry.press("Enter");
  await retry.waitFor({ state: "hidden" });
  assert.equal((await saved()).body, markdown);
  assert.equal((await saved()).title, "Friday ferry");
  assert.equal(await page.evaluate(() => window.commits), 1);
  console.log("Local note survives a second rejection and switching notes, then commits once");

  await open("notes/n-plan");
  await title.waitFor();
  await inject("notes_update", "drop");
  await title.fill("Friday ferry");
  await page.waitForFunction(() => window.commits === 1 && window.__mock.calls.filter(c => c.command === "notes_get").length >= 2);
  await page.locator('[data-note="n-groceries"]').click();
  await page.locator('[data-note="n-plan"]').click();
  await page.waitForFunction(() => document.querySelector("article input")?.value === "Friday ferry");
  assert.equal(await page.evaluate(() => window.attempts.length), 1);
  assert.equal(await page.evaluate(() => window.commits), 1);
  assert.equal(await retry.count(), 0);
  console.log("Lost reply reconciles on a fresh read without repeating the save");

  await inject("notes_update", "hold");
  await title.fill("First revision");
  await page.waitForFunction(() => !!window.resume);
  await title.fill("Newer revision");
  await page.evaluate(() => window.resume());
  await page.waitForFunction(() => window.commits === 2);
  assert.equal((await saved()).title, "Newer revision");
  assert.equal(await title.inputValue(), "Newer revision");
  console.log("Late success preserves later typing");

  await open("notes/n-plan");
  await title.waitFor();
  await inject("notes_create", "drop");
  await page.evaluate(() => {
    const note = window.__mock.state.notes.find("n-plan");
    note.title = "Other edit";
    note.versions.push({ at: ++note.updated_at });
  });
  await title.fill("Keep this version");
  await page.waitForFunction(() => document.querySelector("article input")?.value === "Other edit");
  const copies = await page.evaluate(async () => (await window.sayzen.invoke("notes_list")).filter(n => n.title.includes("Keep this version")));
  assert.equal(copies.length, 1);
  assert.equal(await page.evaluate(() => window.attempts.length), 1);
  console.log("Lost conflict-copy reply preserves the original and exactly one draft");

  for (const scenario of ["after commit", "before commit", "independent match"]) {
    await open("notes/n-plan");
    await title.waitFor();
    const initial = await saved();
    await inject("notes_create", scenario === "after commit" ? "holdReply" : "holdTimeout");
    await page.evaluate(scenario => {
      const store = window.__mock.state.notes;
      const note = store.find("n-plan");
      if (scenario === "independent match") {
        store.state.notes.push(store.note("independent", "Friday (your version)", note.body, "note", 10));
      }
      note.title = "Other edit";
      note.body = "Preserve this original";
      note.versions.push({ at: ++note.updated_at });
    }, scenario);
    await title.fill("Friday");
    await page.waitForFunction(() => !!window.resume);
    if (scenario === "before commit") await title.fill("Saturday");
    else await page.locator("[data-note-body]").fill("Newer text");
    await page.evaluate(() => window.resume());

    const check = button("Check draft");
    const separate = button("Save as new note");
    const readCopies = () => page.evaluate(async () => {
      const list = await window.sayzen.invoke("notes_list");
      return Promise.all(list.filter(n => n.title.endsWith("(your version)")).map(n => window.sayzen.invoke("notes_get", { id: n.id })));
    });
    await separate.waitFor();
    for (let i = 0; i < 2; i++) {
      await check.press("Enter");
      await page.waitForFunction(() => !document.querySelector("article [aria-busy=true]"));
    }
    await page.locator('[data-note="n-groceries"]').click();
    await page.waitForFunction(() => document.querySelector("article input")?.value === "Groceries");
    await page.locator('[data-note="n-plan"]').click();
    await check.click();
    await separate.waitFor();
    assert.equal(await page.evaluate(() => window.attempts.length), 1);
    const earlier = await readCopies();
    assert.equal(earlier.length, scenario === "before commit" ? 0 : 1);
    if (earlier.length) assert.equal(earlier[0].body, initial.body);
    await separate.evaluate(button => { button.click(); button.click(); });
    await page.waitForFunction(() => document.querySelector("article input")?.value === "Other edit");
    assert.equal((await saved()).body, "Preserve this original");
    const copies = await readCopies();
    assert.equal(copies.length, earlier.length + 1);
    if (earlier.length) assert.deepEqual(copies.find(n => n.id === earlier[0].id), earlier[0]);
    const latest = copies.find(n => n.id !== earlier[0]?.id);
    if (scenario === "before commit") {
      assert.equal(latest.title, "Saturday (your version)");
      assert.equal(latest.body, initial.body);
    } else assert.match(latest.body, /Newer text/);
    assert.equal(await page.evaluate(() => window.attempts.length), 2);
    await title.fill("Normal edit");
    await page.waitForFunction(() => window.__mock.state.notes.find("n-plan").title === "Normal edit");
    assert.equal((await saved()).body, "Preserve this original");
    assert.equal(await check.count(), 0);
    console.log("Conflict timeout, " + scenario + ": checks are read-only, explicit recovery saves once and editing resumes");
  }

  await open("dictionary");
  await button("More").click();
  await inject("get_snippets", "unavailable", "unavailable");
  await page.getByRole("menuitem", { name: /Wispr Flow/ }).click();
  const dialog = page.getByRole("dialog");
  const again = dialog.getByRole("button", { name: "Try again" });
  await again.click();
  await page.waitForFunction(() => window.attempts.length === 2);
  await again.click();
  await dialog.getByRole("checkbox").first().waitFor();
  const counts = () => page.evaluate(async () => [(await window.sayzen.invoke("get_dictionary")).length, (await window.sayzen.invoke("get_snippets")).length]);
  const [words, snippets] = await counts();
  await inject("import_wisprflow", "partial");
  await button("Import 4 items").click();
  await button("Import 1 item").waitFor();
  assert.deepEqual(await counts(), [words + 3, snippets]);
  await button("Import 1 item").click();
  await dialog.waitFor({ state: "hidden" });
  assert.deepEqual(await counts(), [words + 3, snippets + 1]);
  assert.deepEqual(await page.evaluate(() => window.attempts[1].dictionaryPhrases), []);
  console.log("Failed destination reads block import and a partial commit retries only the missing snippet");

  await open("history");
  await page.locator("[data-session]").first().click();
  await inject("get_audio_data", "unavailable", "malformed");
  await page.evaluate(() => { HTMLMediaElement.prototype.play = async function () { this.dispatchEvent(new Event("play")); }; });
  await button("Play recording").click();
  await button("Try again").click();
  await page.waitForFunction(() => window.attempts.length === 2);
  await button("Try again").click();
  await button("Pause").waitFor();
  assert.equal(await page.evaluate(() => window.attempts.length), 3);
  console.log("Unavailable and malformed audio recover in the same player without real playback");

  await open("history");
  await page.getByRole("main").getByRole("searchbox").fill("billing");
  await page.locator("[data-session] mark").first().click();
  const reply = page.locator("#agent-reply");
  await reply.waitFor();
  await inject("reply_agent_task_from_history", "drop", "timeout");
  const send = button("Send reply");
  await reply.fill("Check the ferry");
  await send.click();
  await page.waitForFunction(() => document.querySelector("#agent-reply").value === "");
  await reply.fill("Check another ferry");
  await send.click();
  await button("I checked the task").waitFor();
  assert(await send.isDisabled());
  await reply.press("Control+Enter");
  assert.equal(await page.evaluate(() => window.attempts.length), 2);
  assert.equal(await reply.inputValue(), "Check another ferry");
  const messages = () => page.evaluate(async () => {
    const { entries } = await window.sayzen.invoke("get_session_detail", { sessionId: window.attempts[0].sessionId });
    return entries.filter(e => e.role === "user" && e.content.startsWith("Check ")).map(e => e.content);
  });
  assert.deepEqual(await messages(), ["Check the ferry"]);
  await button("I checked the task").click();
  await send.click();
  await page.waitForFunction(() => document.querySelector("#agent-reply").value === "");
  assert.deepEqual(await messages(), ["Check the ferry", "Check another ferry"]);
  console.log("History checks a dropped reply and blocks resubmission of an unresolved one");

  await open("notes/n-groceries&account=in");
  await button("Share").click();
  await inject("notes_link_shared", "notes_unavailable");
  await button("Share this note").click();
  const check = button("Check shared note");
  await check.waitFor();
  assert.equal(await page.getByText("Private fixture diagnostic").count(), 0);
  await check.click();
  await page.waitForFunction(() => window.__mock.state.notes.state.notes.some(note => note.shared));
  if (await check.isVisible()) await check.click();
  await page.getByText(/Shared, no one has joined yet/).waitFor();
  assert.equal(await page.evaluate(async () => (await window.__SAYZEN_SHARED_MOCK__.query("notes:list", {})).length), 1);
  assert.equal(await page.evaluate(async () => (await window.sayzen.invoke("notes_list")).filter(note => note.shared).length), 1);
  assert.equal(await page.evaluate(() => window.attempts.length), 1);
  console.log("A failed local link opens the synced copy without sharing a second time");

  await open("notes/n-groceries&account=in");
  await button("Share").click();
  await page.evaluate(() => {
    const server = window.__SAYZEN_SHARED_MOCK__;
    const mutate = server.mutation;
    server.mutation = async (path, args) => {
      const result = await mutate(path, args);
      if (path === "notes:share") throw new Error("Private fixture diagnostic");
      return result;
    };
  });
  await button("Share this note").click();
  await check.click();
  await button("I checked Notes").waitFor();
  assert.equal(await button("Share this note").count(), 0);
  assert.equal(await page.evaluate(async () => (await window.__SAYZEN_SHARED_MOCK__.query("notes:list", {})).length), 1);
  assert.equal(await page.getByText("Private fixture diagnostic").count(), 0);
  console.log("An unknown share outcome offers a read-only check");

  await open("settings/account");
  await button("Sign in").waitFor();
  await inject("account_status", "unavailable", "unavailable");
  await page.evaluate(() => window.__mock.emit("account-changed", null));
  await button("Try again").click();
  await page.waitForFunction(() => window.attempts.length === 2);
  await button("Try again").click();
  await button("Sign in").waitFor();
  assert.equal(await page.evaluate(() => window.__mock.calls.filter(call => call.command === "account_sign_in").length), 0);
  assert.equal(await page.getByText("Private fixture diagnostic").count(), 0);
  console.log("Account refresh recovers without starting sign-in");
  const site = await browser.newPage({ viewport: { width: 390, height: 844 } });
  await site.route("**/*", route => {
    const file = new URL(route.request().url()).pathname.slice(1);
    return ["index.html", "privacy.html", "docs.html", "style.css", "styles.css", "theme.js"].includes(file)
      ? route.fulfill({ path: "../site/" + file }) : route.abort();
  });
  for (const file of ["index.html", "privacy.html", "docs.html"]) {
    await site.goto("https://site.invalid/" + file);
    assert.equal(await site.locator("button:visible").count(), 0);
    assert(await site.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
    if (file === "docs.html") assert(await site.locator(".side a").first().isVisible());
    else assert(await site.locator('#menu a[href="/docs"]').isVisible());
    if (file === "index.html") assert.equal(await site.locator(".choices a:visible").count(), 4);
  }
  console.log("With interactive scripts blocked, mobile navigation and feature links remain available");
  assert.deepEqual(errors, []);
} finally {
  await browser.close();
}
