// With Vite running, use PORT=5173 node dev/interaction-scenes.mjs from web/.
// Only the simulated engine and intercepted local site files are used.
import assert from "node:assert/strict";
import { chromium } from "playwright";

const browser = await chromium.launch();
const base = `http://localhost:${process.env.PORT || 5173}/dev/app.html`;
try {
  const page = await browser.newPage({ reducedMotion: "reduce" });
  page.setDefaultTimeout(5000);
  const key = value => page.keyboard.press(value);
  const focused = locator => locator.evaluate(el => document.activeElement === el);
  const main = page.getByRole("main");
  const more = main.getByRole("button", { name: "More", exact: true });
  await page.goto(base + "?screen=dictionary");
  await more.press("ArrowUp");
  const items = page.getByRole("menuitem");
  assert(await focused(items.last()));
  await key("ArrowDown");
  assert(await focused(items.first()));
  await key("Escape");
  assert(await focused(more));
  await key("Enter");
  assert(await focused(items.first()));
  await key("Tab");
  const add = main.getByRole("button", { name: "Add word" });
  assert(await focused(add));
  assert.equal(await more.getAttribute("aria-expanded"), "false");

  await key("Enter");
  const sheet = page.getByRole("dialog");
  const word = sheet.locator("input").first();
  await word.fill("Ferry");
  await key("Meta+8");
  await key("Control+,");
  await page.evaluate(() => {
    window.__mock.state.openScreen = "history";
    window.__mock.emit("open-screen-requested");
  });
  await page.waitForFunction(() => window.__mock.state.openScreen === null);
  assert.equal(await word.inputValue(), "Ferry");
  assert(await focused(word));
  await key("Escape");
  assert(await focused(add));
  const preview = page.getByRole("dialog", { name: "Import from Wispr Flow" });
  for (let pass = 0; pass < 2; pass++) {
    await key("Shift+Tab");
    assert(await focused(more));
    await key("ArrowDown");
    assert(await focused(page.getByRole("menuitem", { name: /Wispr Flow/ })));
    await key("Enter");
    await preview.getByRole("checkbox").first().waitFor();
    assert(await focused(preview.getByRole("button", { name: "Cancel" })), "loading a fresh preview keeps focus inside");
    await key("Shift+Tab");
    assert(await focused(preview.getByRole("checkbox").last()));
    await key("Escape");
    assert(await focused(more));
    await key("Tab");
  }
  console.log("Wispr Flow preview keeps focus through close and reopen");
  await key("Control+8");
  await main.getByRole("heading", { name: "History", exact: true }).waitFor();
  console.log("Menu focus and draft survive keyboard and engine navigation");

  await page.evaluate(() => {
    const bridge = window.webkit.messageHandlers.sayzen;
    const post = bridge.postMessage;
    let failures = 0;
    bridge.postMessage = message => {
      if (message.command !== "get_snippets" || failures === 2) return post(message);
      const error = { kind: "system", code: "invalid", message: "Unavailable " + ++failures };
      queueMicrotask(() => window.__sayzenReject(message.id, error));
    };
  });
  await key("Control+5");
  const retry = main.getByRole("button", { name: "Try again", exact: true });
  await retry.press("Enter");
  await main.getByText("Unavailable 2").waitFor();
  assert(await focused(retry));
  await key("Enter");
  await main.locator("h1:focus").waitFor();
  assert.equal(await retry.count(), 0);
  console.log("Retry holds focus on a second failure and returns to the recovered page");

  await page.addInitScript(() => {
    if (new URLSearchParams(location.search).has("onboarding")) localStorage.setItem("sayzen:onboarding-step", "assistant");
  });
  for (const params of ["screen=commands", "screen=history", "screen=insights", "screen=settings/connections", "onboarding=1"]) {
    await page.goto(base + "?" + params);
    const tabs = page.getByRole("tab");
    await tabs.first().focus();
    for (const [press, index] of [["ArrowRight", 1], ["Home", 0], ["ArrowLeft", -1], ["ArrowRight", 0], ["End", -1]]) {
      await key(press);
      assert(await focused(tabs.nth(index)), params + " " + press);
      assert.equal(await tabs.nth(index).getAttribute("aria-selected"), "true");
      assert.equal(await tabs.evaluateAll(nodes => nodes.filter(node => node.tabIndex === 0).length), 1);
    }
    await key("Tab");
    assert.equal(await page.locator('[role="tab"]:focus').count(), 0);
  }
  console.log("Arrows, wrap, Home, End and Tab track the selected panel");

  await page.goto(base + "?screen=insights");
  await main.getByRole("tab", { selected: true }).press("Tab");
  const chart = main.getByRole("slider");
  assert(await focused(chart));
  for (const [press, index] of [["End", 29], ["ArrowLeft", 28], ["Home", 0]]) {
    await key(press);
    const row = await main.getByRole("row").nth(index).locator("th,td").allTextContents();
    assert.equal(await chart.getAttribute("aria-valuetext"), row.join(", "));
  }
  await key("Shift+Tab");
  assert(await focused(main.getByRole("tab", { selected: true })));
  console.log("Daily values by keyboard match the accessible table");

  await page.goto(base + "?screen=notes&platform=windows");
  const searchNotes = main.getByRole("searchbox");
  await searchNotes.waitFor();
  assert.equal(await page.getByRole("button", { name: "Notes", exact: true }).getAttribute("aria-keyshortcuts"), "Control+2");
  const toggleList = main.getByRole("button", { name: /the list/ });
  const initialNotes = await main.locator("[data-note]").count();
  await searchNotes.press("Control+Backslash");
  assert(await focused(toggleList));
  await key("Enter");
  await searchNotes.press("Tab");
  await key("Tab");
  await key("Enter");
  await page.waitForFunction(() => document.activeElement.hasAttribute("aria-current"));
  await more.press("ArrowDown");
  await key("Enter");
  assert(await focused(sheet.getByRole("button", { name: "Cancel" })));
  assert(await sheet.getAttribute("aria-describedby"));
  await key("Tab");
  await key("Enter");
  await page.waitForFunction(() => document.activeElement.matches("[data-note][aria-current]"));
  assert.equal(await main.locator("[data-note]").count(), initialNotes - 1);
  console.log("Hiding the Notes list and deleting its selection restore keyboard focus");

  await page.goto(base + "?screen=settings/dictation");
  const shortcut = main.getByRole("button", { name: /^Change Dictation shortcut/ });
  await shortcut.press("Enter");
  await page.waitForFunction(() => window.__mock.calls.some(call => call.command === "start_hotkey_capture"));
  await key("Escape");
  await sheet.waitFor({ state: "hidden" });
  assert(await focused(shortcut));
  console.log("Escape closes the shortcut editor during capture");

  await page.goto(base + "?screen=settings/account&account=in");
  await main.getByRole("button", { name: "Sign out" }).press("Enter");
  const signIn = main.getByRole("button", { name: "Sign in", exact: true });
  await signIn.waitFor();
  assert(await focused(signIn));
  await key("Enter");
  const cancelSignIn = main.getByRole("button", { name: "Cancel", exact: true });
  await cancelSignIn.waitFor();
  assert(await focused(cancelSignIn));
  await key("Enter");
  await signIn.waitFor();
  assert(await focused(signIn));
  console.log("Account actions pass focus to the next available action");

  await page.goto(base + "?screen=settings/connections");
  const handles = main.locator(".cursor-grab");
  const order = () => main.locator("li[draggable] h3").allTextContents();
  const writes = () => page.evaluate(() => window.__mock.calls.filter(call => call.command === "reorder_connections").length);
  await handles.nth(2).waitFor();
  const initial = await order();
  for (const outcome of ["escape", "outside", "drop"]) {
    const start = await handles.first().boundingBox();
    const end = await handles.nth(2).boundingBox();
    await page.mouse.move(start.x + 10, start.y + 15);
    await page.mouse.down();
    await page.mouse.move(start.x + 10, start.y + 34, { steps: 5 });
    await page.mouse.move(end.x + 10, end.y + 20, { steps: 8 });
    assert.notDeepEqual(await order(), initial);
    if (outcome === "escape") await key("Escape");
    if (outcome === "outside") await page.mouse.move(30, 30);
    await page.mouse.up();
    await main.locator("li[draggable=true]").waitFor({ state: "detached" });
    if (outcome === "drop") {
      await page.waitForFunction(first => document.querySelector("main li[draggable] h3")?.textContent !== first, initial[0]);
      assert.notDeepEqual(await order(), initial);
      assert.equal(await writes(), 1);
    } else {
      assert.deepEqual(await order(), initial);
      assert.equal(await writes(), 0);
    }
  }
  console.log("Only dropping inside the connections list saves the preview order");

  // Hold each send while the person starts writing something else.
  for (const [screen, command] of [
    ["home", "assistant_chat_send"], ["notes", "notes_ask"],
    ["history", "reply_agent_task_from_history"], ["agents", "reply_agent_task_from_history"],
  ]) {
    await page.goto(base + "?screen=" + screen);
    if (screen === "agents") await main.getByRole("button", { name: "Reply", exact: true }).first().click();
    if (screen === "history") {
      await main.getByRole("tab", { name: "All", exact: true }).click();
      await main.locator("[data-session]").nth(24).waitFor();
      await main.getByRole("searchbox").fill("island");
      await main.locator("[data-session]").filter({ has: page.locator("mark") }).first().click();
    }
    const input = main.locator(screen === "agents" ? "input" : "textarea").first();
    await input.fill("Ferry");
    await page.evaluate(name => {
      const bridge = window.webkit.messageHandlers.sayzen;
      const post = bridge.postMessage;
      window.pendingSends = [];
      bridge.postMessage = message => {
        if (message.command === name) window.pendingSends.push(message);
        else post(message);
      };
      window.completeSend = () => new Promise(resolve => {
        const finish = window.__sayzenResolve;
        window.__sayzenResolve = (id, value) => {
          finish(id, value);
          if (id === message.id) requestAnimationFrame(() => requestAnimationFrame(() => resolve()));
        };
        const message = window.pendingSends[0];
        if (name === "reply_agent_task_from_history") window.__sayzenResolve(message.id, null);
        else post(message);
      });
    }, command);
    if (screen === "history") {
      await key("Meta+Enter");
      await key("Control+Enter");
    } else await key("Enter");
    await page.waitForFunction(() => window.pendingSends.length > 0);
    assert.equal(await page.evaluate(() => window.pendingSends.length), 1);
    await input.fill("Next task");
    const title = main.locator("article input").first();
    if (screen === "notes") await title.focus();
    await page.evaluate(() => window.completeSend());
    assert.equal(await input.inputValue(), "Next task", screen);
    if (screen === "notes") assert(await focused(title));
  }
  console.log("A delayed send preserves the next draft and focus in all four composers");

  // Direct palette jumps replace the detail while History stays mounted.
  await page.goto(base + "?screen=history");
  await main.getByRole("searchbox").waitFor();
  const reply = main.locator("#agent-reply");
  const jump = async (query, title) => {
    await key("Meta+k");
    await page.getByRole("combobox", { name: "Search and go" }).fill(query);
    await page.getByRole("group", { name: "History", exact: true }).getByRole("option").first().click();
    await main.getByRole("heading", { name: title, exact: true }).first().waitFor();
    await reply.waitFor();
  };
  const first = () => jump("billing", "Command");
  const second = () => jump("island", "Assistant");
  await first();
  await reply.fill("First draft");
  await second();
  assert.equal(await reply.inputValue(), "");
  await reply.fill("Second draft");
  await first();
  assert.equal(await reply.inputValue(), "First draft");
  await page.evaluate(() => {
    const bridge = window.webkit.messageHandlers.sayzen;
    const post = bridge.postMessage;
    bridge.postMessage = message => {
      if (message.command !== "reply_agent_task_from_history") return post(message);
      window.finishReply = success => {
        delete window.finishReply;
        if (success) window.__sayzenResolve(message.id, null);
        else window.__sayzenReject(message.id, { message: "Unavailable" });
      };
    };
  });
  for (const success of [false, true]) {
    await reply.press("Control+Enter");
    await page.waitForFunction(() => !!window.finishReply);
    await second();
    await page.evaluate(ok => window.finishReply(ok), success);
    assert.equal(await reply.inputValue(), "Second draft");
    assert.equal(await main.locator("h1").innerText(), "Assistant");
    await first();
    assert.equal(await reply.inputValue(), success ? "" : "First draft");
  }
  await second();
  await page.evaluate(() => window.__mock.emit("account-changed", null));
  await page.waitForFunction(() => document.querySelector("#agent-reply")?.value === "");
  await first();
  await reply.fill("Remove this session");
  await reply.press("Control+Enter");
  await page.waitForFunction(() => !!window.finishReply);
  await more.click();
  await page.getByRole("menuitem", { name: "Delete", exact: true }).click();
  await sheet.getByRole("button", { name: "Delete", exact: true }).click();
  await main.getByRole("searchbox").waitFor();
  await second();
  await reply.fill("Still here");
  await page.evaluate(() => window.finishReply(false));
  assert.equal(await reply.inputValue(), "Still here");
  assert.equal(await page.evaluate(async () => (await window.sayzen.invoke("search_transcripts", { query: "billing", limit: 5 })).length), 0);
  console.log("Palette jumps, failed sends, deletion and account changes keep drafts isolated");

  // The signed-in sync consumer already has a cached list. Hold the refresh until
  // Notes mounts, then deliver it without another change event.
  await page.goto(base + "?screen=home&account=in");
  await page.waitForFunction(() => window.__mock.calls.some(call => call.command === "notes_list"));
  await page.evaluate(async () => {
    const bridge = window.webkit.messageHandlers.sayzen;
    const post = bridge.postMessage;
    bridge.postMessage = message => {
      if (message.command !== "notes_list") return post(message);
      bridge.postMessage = post;
      window.releaseList = () => post(message);
    };
    await window.sayzen.invoke("notes_create", { title: "Ferry schedule" });
  });
  await page.waitForFunction(() => !!window.releaseList);
  await page.getByRole("button", { name: "Notes", exact: true }).click();
  await main.getByText("Groceries", { exact: true }).waitFor();
  await page.evaluate(() => window.releaseList());
  await main.getByText("Ferry schedule", { exact: true }).waitFor();
  console.log("Notes joins a list refresh already in progress");

  const mobile = await browser.newPage({ viewport: { width: 390, height: 844 }, hasTouch: true });
  const files = new Set(["index.html", "privacy.html", "docs.html", "site.js", "landing.js", "style.css", "styles.css", "theme.js"]);
  await mobile.route("**/*", route => {
    const file = new URL(route.request().url()).pathname.slice(1);
    return files.has(file) ? route.fulfill({ path: "../site/" + file }) : route.abort();
  });
  for (const file of ["index.html", "privacy.html"]) {
    await mobile.goto("https://site.invalid/" + file);
    const toggle = mobile.locator("#toggle");
    await toggle.press("Enter");
    await mobile.keyboard.press("Tab");
    assert(await focused(mobile.locator("#menu a").first()));
    await mobile.keyboard.press("ArrowUp");
    assert(await focused(mobile.locator("#menu a").last()));
    await mobile.keyboard.press("ArrowDown");
    assert(await focused(mobile.locator("#menu a").first()));
    await mobile.keyboard.press("Escape");
    assert(await focused(toggle));
  }
  await mobile.goto("https://site.invalid/docs.html");
  await mobile.setViewportSize({ width: 320, height: 760 });
  assert(await mobile.evaluate(() => document.documentElement.scrollWidth <= innerWidth));
  const accent = mobile.locator("[data-accent-trigger]");
  await accent.press("Enter");
  assert(await focused(mobile.getByRole("menuitemradio", { checked: true })));
  await mobile.keyboard.press("Escape");
  assert(await focused(accent));
  const topics = mobile.locator(".topics-toggle");
  await topics.tap();
  await topics.evaluate(button => button.blur());
  await mobile.keyboard.press("Escape");
  assert.equal(await topics.getAttribute("aria-expanded"), "false");
  assert(await focused(topics));
  await mobile.locator("[data-accent-trigger]").tap();
  await mobile.locator(".accent-menu").waitFor();
  await mobile.locator("[data-toggle-theme]").tap();
  assert(await mobile.locator(".accent-menu").isHidden());
  console.log("Mobile navigation and appearance popovers");
} finally {
  await browser.close();
}
