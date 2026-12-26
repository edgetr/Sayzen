// Run with Vite serving the mock engine: PORT=5173 node dev/history-scenes.mjs
import assert from "node:assert/strict";
import { chromium } from "playwright";

const browser = await chromium.launch();
try {
  const page = await browser.newPage({ viewport: { width: 1024, height: 700 } });
  const errors = [];
  page.on("pageerror", error => errors.push(error.message));
  const base = `http://localhost:${process.env.PORT || 5173}/dev/app.html?screen=history`;
  const main = page.getByRole("main");
  const field = main.getByRole("searchbox");
  const rows = main.locator("[data-session]");
  const retry = main.getByRole("button", { name: "Try again" });
  const failOnce = command => page.evaluate(name => {
    const handler = window.webkit.messageHandlers.sayzen;
    const post = handler.postMessage;
    handler.postMessage = message => {
      if (message.command !== name) return post(message);
      handler.postMessage = post;
      post({ ...message, command: "unavailable" });
    };
  }, command);

  for (const theme of ["light", "dark"]) {
    await page.goto(`${base}&theme=${theme}`);
    await rows.nth(24).waitFor();
    await field.focus();
    await page.evaluate(() => window.__mock.emit("dictation-text", { text: "ISLAND" }));
    await rows.first().locator("mark").waitFor();
    assert.equal(await field.inputValue(), "ISLAND");
    assert.equal(await rows.first().locator("mark").textContent(), "island", "the hit is in a reply");
    await rows.first().press("Enter");
    await main.getByText(/Started Polish the island/).waitFor();
    assert.equal(await main.getByRole("button", { name: "History", exact: true }).evaluate(el => el === document.activeElement), true);
    await page.keyboard.press("Enter");
    await rows.first().waitFor();
    assert.equal(await rows.first().evaluate(el => el === document.activeElement), true, "Back restores focus");

    await failOnce("search_transcripts");
    await field.fill("Tokyo");
    assert.equal(await rows.count(), 0, "old results go away during debounce");
    await retry.click();
    await rows.first().locator("mark").waitFor();
    assert.equal(await rows.first().locator("mark").textContent(), "Tokyo");
    await main.getByRole("tab", { name: "Dictation" }).click();
    await main.getByText(/Nothing matches/).waitFor();
    await field.fill("z".repeat(300));
    await main.getByRole("button", { name: "Clear search" }).waitFor();
    assert.equal(await main.evaluate(el => el.scrollWidth <= el.clientWidth), true);
    await main.getByRole("button", { name: "Clear search" }).click();
    assert.equal(await field.evaluate(el => el === document.activeElement), true);

    await failOnce("get_history");
    await main.getByRole("tab", { name: "Commands" }).click();
    await retry.waitFor();
    assert.equal(await rows.count(), 0, "a failed category load never shows the previous category");
    await retry.click();
    await rows.first().waitFor();

    await main.getByRole("tab", { name: "All" }).click();
    const more = main.getByRole("button", { name: "Show more" });
    await more.waitFor();
    await failOnce("get_history");
    await more.click();
    await retry.waitFor();
    assert.equal(await rows.count(), 25, "keep the first page after a failure");
    await retry.click();
    await rows.nth(49).waitFor();
    assert.equal(await rows.count(), 50);
    await rows.nth(40).focus();
    const scroll = await main.evaluate(el => el.scrollTop);
    await page.keyboard.press("Enter");
    await main.getByRole("button", { name: "History", exact: true }).click();
    await rows.nth(40).waitFor();
    assert.ok(scroll > 0 && await main.evaluate(el => el.scrollTop) === scroll);

    await page.keyboard.press("Meta+k");
    await page.getByRole("combobox").fill("island");
    await page.locator('[role="option"] mark').first().waitFor();
    await failOnce("search_transcripts");
    await page.getByRole("combobox").fill("zzqq");
    await page.getByText("Couldn’t search History").waitFor();
    await page.keyboard.press("Escape");
    await page.goto(`${base}&theme=${theme}&empty=1`);
    await main.getByText(/Saved dictations/).waitFor();
    console.log(`${theme}: test dictation, matches, focus, retries, filters, pagination, palette and empty history`);
  }
  assert.deepEqual(errors, []);
} finally {
  await browser.close();
}
