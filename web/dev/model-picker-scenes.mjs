// Drives the model pickers in Settings against the simulated engine (dev/mock), checks what they show and save, and
// writes screenshots to dev/shots/model-picker/. Requires `npx vite` (PORT=… if it is not on 5173).
//   node dev/model-picker-scenes.mjs
import { chromium } from "playwright";
import assert from "node:assert/strict";
import fs from "node:fs";
const out = "dev/shots/model-picker";
fs.mkdirSync(out, { recursive: true });
const base = `http://localhost:${process.env.PORT || 5173}/dev/app.html`;
const browser = await chromium.launch();
const rows = page => page.locator('[role="menu"] button').allTextContents();
const focused = page => page.evaluate(() => document.activeElement?.textContent);
const newest = ["Fable 5.2", "Opus 5.6", "Sonnet 5.6", "Haiku 5.5"];
async function open(query, size = { width: 1280, height: 800 }) {
  const page = await browser.newPage({ viewport: size, deviceScaleFactor: 2 });
  const errors = [];
  page.on("pageerror", error => errors.push(error.message));
  await page.goto(`${base}?${query}`, { waitUntil: "networkidle" });
  await page.waitForSelector("main h1");
  await page.waitForTimeout(400);
  return { page, errors };
}

for (const theme of ["light", "dark"]) {
  const { page, errors } = await open(`screen=settings/ai&theme=${theme}`);
  const trigger = page.locator('button[aria-haspopup="menu"][aria-label*="model"]').first();
  await trigger.scrollIntoViewIfNeeded();
  await page.screenshot({ path: `${out}/${theme}-1-closed.png` });
  await trigger.click();
  await page.waitForSelector('[role="menu"]');
  assert.deepEqual(await rows(page), [...newest, "See more"], "the newest of each family, then See more");
  await page.waitForTimeout(250);
  await page.screenshot({ path: `${out}/${theme}-2-open.png` });

  // By keyboard: End reaches See more, Enter brings the older ones in and moves onto the first.
  await page.keyboard.press("End");
  assert.equal(await focused(page), "See more");
  await page.keyboard.press("Enter");
  const all = await rows(page);
  assert.ok(all.length > 5 && !all.includes("See more") && all.includes("Opus 5.5"), `the older ones follow (${all})`);
  assert.equal(await focused(page), all[4], "focus moves to the first older model");
  await page.waitForTimeout(150);
  await page.screenshot({ path: `${out}/${theme}-3-more.png` });
  await page.keyboard.press("Escape");
  await page.waitForSelector('[role="menu"]', { state: "detached" });
  assert.ok(await trigger.evaluate(node => node === document.activeElement), "Escape gives the focus back");

  // An older model, once chosen, stays selected and in sight above See more.
  await trigger.click();
  await page.getByRole("menuitem", { name: "See more" }).click();
  await page.getByRole("menuitemradio", { name: "Opus 5.5" }).click();
  await page.waitForFunction(() => [...document.querySelectorAll('button[aria-haspopup="menu"]')].some(node => node.textContent === "Opus 5.5"));
  await page.waitForSelector('[role="menu"]', { state: "detached" });
  await trigger.click();
  assert.deepEqual(await rows(page), [...newest, "Opus 5.5", "See more"]);
  assert.equal(await page.locator('[role="menuitemradio"][aria-checked="true"]').textContent(), "Opus 5.5");
  await page.waitForTimeout(250);
  await page.screenshot({ path: `${out}/${theme}-4-older-chosen.png` });
  await page.mouse.click(5, 400);
  await page.waitForSelector('[role="menu"]', { state: "detached" });
  assert.deepEqual(errors, []);
  await page.close();

  const assistant = await open(`screen=settings/assistant&theme=${theme}`, { width: 1000, height: 700 });
  await assistant.page.screenshot({ path: `${out}/${theme}-5-assistant.png` });
  const last = assistant.page.locator('button[aria-haspopup="menu"][aria-label*="model"]').last();
  await last.click();
  await assistant.page.waitForTimeout(250);
  const box = await assistant.page.locator('[role="menu"]').boundingBox();
  assert.ok(box.y >= 0 && box.y + box.height <= 700 && box.x + box.width <= 1000, "the list stays inside the window");
  await assistant.page.screenshot({ path: `${out}/${theme}-6-assistant-open.png` });
  assert.deepEqual(assistant.errors, []);
  await assistant.page.close();
}
await browser.close();
console.log("model pickers: all checks passed");
