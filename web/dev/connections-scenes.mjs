// Settings › Connections against the simulated engine (dev/mock, ?connect=elsewhere): a connector added by address
// that signs in on another site is asked about first, naming both sites, and only Continue sends the yes back
// (OAuth.signInByAddress). Writes screenshots to dev/shots/connections/. Requires `npx vite` (PORT=… if not 5173).
//   node dev/connections-scenes.mjs
import { chromium } from "playwright";
import assert from "node:assert/strict";
import fs from "node:fs";

const out = "dev/shots/connections";
fs.mkdirSync(out, { recursive: true });
const base = `http://localhost:${process.env.PORT || 5173}/dev/app.html`;
const calls = page => page.evaluate(() => window.__mock.calls.filter(call => call.command === "connect_by_address").map(call => call.args));
const browser = await chromium.launch();
try {
  for (const theme of ["light", "dark"]) {
    const page = await browser.newPage({ viewport: { width: 1180, height: 800 }, deviceScaleFactor: 2 });
    const errors = [];
    page.on("pageerror", error => errors.push(error.message));
    await page.goto(`${base}?screen=settings/connections&connect=elsewhere&google=expired&theme=${theme}`, { waitUntil: "networkidle" });
    // Both lists use product marks, including the macOS fallbacks in the mock. Only custom servers share one.
    const icons = page.locator("[data-connection-icon] img");
    await icons.first().waitFor();
    const loaded = await icons.evaluateAll(images => Promise.all(images.map(async image => {
      await image.decode();
      return { id: image.parentElement.dataset.connectionIcon, src: image.currentSrc };
    })));
    const catalog = loaded.filter(icon => icon.id !== "mcp");
    assert.equal(catalog.length, 20);
    assert.equal(new Set(catalog.map(icon => icon.src)).size, catalog.length);
    assert.ok(loaded.some(icon => icon.id === "mcp"));
    const gmail = page.locator("li", { has: page.getByRole("heading", { name: "Gmail", exact: true }) });
    await gmail.getByRole("button", { name: "Sign in again to Gmail", exact: true }).click();
    await gmail.getByText("you@gmail.com").waitFor();
    const calendar = page.locator("li", { has: page.getByRole("heading", { name: "Calendar", exact: true }) });
    const allow = calendar.getByRole("button", { name: "Allow access to Calendar", exact: true });
    await allow.click();
    await allow.waitFor({ state: "detached" });
    await page.getByRole("button", { name: "Connect Figma", exact: true }).click();
    await page.getByRole("button", { name: "Cancel sign-in for Figma", exact: true }).click();
    await page.getByRole("button", { name: "Add your own" }).click();
    await page.getByRole("menuitem", { name: "Add by address" }).click();
    const dialog = page.getByRole("dialog");
    await dialog.getByPlaceholder("My connection").fill("Team tools");
    await dialog.getByPlaceholder("https://example.com/mcp").fill("https://tools.example.com/mcp");
    await dialog.getByRole("button", { name: "Connect" }).click();

    // The question, in plain words, with both sites; nothing was trusted yet.
    await dialog.getByRole("heading", { name: "Sign in on another site?" }).waitFor();
    const text = await dialog.innerText();
    assert.match(text, /This connection is at tools\.example\.com, but it signs you in through auth\.example\.net\./);
    assert.match(text, /Continue only if you trust tools\.example\.com with your auth\.example\.net account\./);
    assert.deepEqual((await calls(page)).map(args => args.trusted_sign_in ?? null), [null], "the first try names no yes");
    assert.equal(await page.evaluate(() => document.activeElement?.textContent), "Cancel", "Cancel has the focus, not Continue");
    await page.waitForTimeout(250);
    await page.screenshot({ path: `${out}/elsewhere-${theme}.png` });

    // Continue sends back exactly the issuer and hosts shown; then the sign-in goes on and the connector is added.
    await dialog.getByRole("button", { name: "Continue" }).click();
    await page.getByText("Team tools is connected").waitFor({ timeout: 8000 });
    const sent = await calls(page);
    assert.equal(sent.length, 2);
    assert.deepEqual(sent[1].trusted_sign_in, { issuer: "https://auth.example.net", hosts: ["auth.example.net"] });
    assert.equal(sent[1].operation, sent[0].operation, "the same attempt, so Cancel still reaches it");

    // Signing in again asks again, in a dialog of its own; Cancel sends nothing more.
    const row = page.locator("li", { has: page.getByRole("heading", { name: "Team tools" }) });
    await row.getByRole("button", { name: "More for Team tools" }).click();
    await page.getByRole("menuitem", { name: "Sign in again" }).click();
    await page.getByRole("dialog").getByRole("heading", { name: "Sign in on another site?" }).waitFor();
    await page.waitForTimeout(250);
    await page.screenshot({ path: `${out}/elsewhere-again-${theme}.png` });
    await page.getByRole("dialog").getByRole("button", { name: "Cancel" }).click();
    await page.waitForTimeout(300);
    assert.equal((await calls(page)).length, 3, "Cancel sends no yes");
    assert.deepEqual(errors, []);
    await page.close();
    console.log(`connections ${theme}: ok`);
  }
} finally {
  await browser.close();
}
