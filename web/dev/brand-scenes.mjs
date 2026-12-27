// Run from web with the local mock on PORT. Keep every request on a fixture origin.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { chromium } from "playwright";

const base = "http://localhost:" + (process.env.PORT || 5173);
const browser = await chromium.launch();
try {
  const page = await browser.newPage({ reducedMotion: "reduce" });
  page.setDefaultTimeout(5000);
  await page.route("**/*", route => route.request().url().startsWith(base + "/") ? route.continue() : route.abort());
  const button = name => page.getByRole("button", { name, exact: true });
  const dialog = page.getByRole("dialog");
  for (const [platform, device, shell] of [["windows", "PC", "PowerShell"], ["macos", "Mac", "Terminal"]]) {
    const open = screen => page.goto(base + "/dev/app.html?platform=" + platform + "&screen=" + screen);
    await open("settings/account");
    await page.getByText(new RegExp("encrypted on this " + device)).waitFor();
    await open("settings/account&account=in");
    await page.getByRole("button", { name: new RegExp("Signing out keeps every note on this " + device) }).focus();
    await page.getByRole("tooltip", { includeHidden: true }).waitFor();

    await open("notes/n-review&account=in");
    await button("Share").click();
    const transcript = dialog.getByRole("switch", { name: "Include the transcript" });
    await transcript.waitFor();
    assert.equal(await transcript.getAttribute("aria-checked"), "false");
    assert.doesNotMatch(await dialog.innerText(), /this (Mac|PC)/);
    await page.keyboard.press("Escape");
    await dialog.waitFor({ state: "hidden" });
    await button("More").click();
    await page.getByRole("menuitem", { name: "Delete note" }).click();
    await dialog.getByText(new RegExp("removed from this " + device)).waitFor();
    await page.keyboard.press("Escape");
    await dialog.waitFor({ state: "hidden" });

    await open("agents&empty=1");
    await button("Sign in").click();
    await page.getByText("Sign-in opened in " + shell, { exact: true }).waitFor();
    await button("Install").click();
    await page.getByText("Install opened in " + shell, { exact: true }).waitFor();

    for (const screen of ["home", "notes/n-plan"]) {
      await open(screen);
      if (screen === "home") await page.locator("main textarea").first().waitFor();
      else await page.getByRole("textbox", { name: "Ask Sayzen about this note" }).waitFor();
      await page.evaluate(async screen => {
        const turn = { said: "Check the agenda", reply: "", pending: true, steps: [] };
        if (screen === "home") {
          const home = await window.sayzen.invoke("get_assistant_home");
          window.__mock.emit("assistant-home-changed", {
            ...home, approvalWaiting: true, chat: { id: "test", thinking: true, turns: [turn] },
          });
        } else {
          const note = await window.sayzen.invoke("notes_get", { id: "n-plan" });
          window.__mock.emit("notes-chat-changed", { ...note, chat: [turn], thinking: true, approval_waiting: true });
        }
      }, screen);
      await page.getByText(/Waiting for your answer (in the island )?at the top of the screen/).waitFor();
    }

    for (const feature of ["meetings", "annotate"]) {
      await open("settings/" + feature + "&" + (feature === "meetings" ? "meeting" : "annotate") + "=recording");
      const stop = button(feature === "meetings" ? "Stop recording" : "Stop");
      await stop.waitFor();
      await page.evaluate(async feature => {
        const command = feature + "_status";
        const status = await window.sayzen.invoke(command);
        let fail = true;
        window.__mock.register({ [command]: () => {
          if (fail) { fail = false; throw { message: "Unavailable" }; }
          return { ...status, meeting: null, annotate: null };
        } });
        window.__mock.emit(feature + "-changed", {});
      }, feature);
      await page.getByRole("alert").getByText(/Can’t check/).waitFor();
      assert.equal(await stop.count(), 0);
      if (feature === "annotate") assert.equal(await button("Start").count(), 0);
      await button("Try again").press("Enter");
      await button("Try again").waitFor({ state: "hidden" });
      assert.equal(await stop.count(), 0);
      if (feature === "annotate") await button("Start").waitFor();
    }

    await open("settings/annotate&annotate=recording");
    await button("Stop").click();
    await page.getByText("Preparing your annotation…").waitFor();
    await page.getByText(/Review your annotation in the island/).waitFor();
    await page.evaluate(async () => {
      const status = await window.sayzen.invoke("annotate_status");
      window.__mock.register({ annotate_status: () => ({ ...status, annotate: { state: "failed" } }) });
      window.__mock.emit("annotate-changed", {});
    });
    await page.getByText(/annotation error/).waitFor();
    console.log(platform, "account, sharing, deletion, agent setup and annotation passed");
  }

  const site = await browser.newPage();
  const origin = "https://site.invalid";
  const files = new Map([
    ["/", "index"], ["/privacy", "privacy"], ["/download", "download"],
    ["/docs/beta/tools", "docs/beta/tools"], ["/docs/features/built-in-commands", "docs/features/built-in-commands"],
    ["/docs/support", "docs/support"],
  ]);
  await site.route("**/*", async route => {
    const url = new URL(route.request().url());
    const file = files.get(url.pathname);
    if (url.origin !== origin || !file) return route.abort();
    await route.fulfill({ contentType: "text/html", body: await readFile(new URL("../../site/" + file + ".html", import.meta.url)) });
  });
  site.setDefaultTimeout(4000);
  for (const path of files.keys()) {
    await site.goto(origin + path);
    const get = (selector, attribute) => site.locator(selector).getAttribute(attribute);
    assert.equal(await get('meta[property="og:site_name"]', "content"), "Sayzen");
    const canonical = await get('link[rel="canonical"]', "href");
    assert.equal(new URL(canonical).pathname, path);
    assert.equal(await get('meta[property="og:url"]', "content"), canonical);
    if (path === "/privacy" || path === "/docs/features/built-in-commands") {
      const text = await site.locator("main").innerText();
      assert.match(text, /Analyze image can send the (copied )?picture to your provider without another prompt/);
    }
    if (path === "/docs/beta/tools") await site.locator("#permissions").waitFor();
    assert.equal(await get('link[rel="apple-touch-icon"]', "href"), "/apple-touch-icon.png");
  }
  await page.goto(base + "/dev/app.html?screen=settings/privacy");
  const pane = await page.getByRole("main").getByRole("heading", { level: 1 }).innerText();
  const menu = JSON.parse(await readFile(new URL("../../i18n/en/menu.json", import.meta.url)));
  for (const message of [menu.computer_driver.permission, menu.computer.image, menu.computer.access]) {
    assert.ok(message.includes("Settings › " + pane));
  }
  const help = await site.locator("main").innerText();
  assert.ok(help.includes("Settings › " + pane));
  assert.ok(help.includes("Settings › About"));
  console.log("Website identity and support paths passed");
} finally {
  await browser.close();
}
