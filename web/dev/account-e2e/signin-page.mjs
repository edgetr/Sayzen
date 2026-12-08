// Development only: completes Clerk's hosted sign-in in a headless browser, for the account's end-to-end test
// (Tests/SayzenTests/AccountEndToEndTests.swift). Usage: node signin-page.mjs <authorize URL> <name>
//
// The person is a Clerk test user, sayzen-e2e-<name>+clerk_test@example.com: Clerk never emails a +clerk_test address
// and its verification code is always 424242 (development instances only). The user is made (or given a fresh random
// password) through Clerk's Backend API with the development secret key from ~/.config/sayzen/clerk-dev.json, which is
// read here and never printed. The browser follows the authorize URL, signs in, allows the consent screen, and lands on
// Sayzen's own loopback, which the test is listening on.
import { randomBytes } from "node:crypto";
import { readFileSync } from "node:fs";
import { homedir } from "node:os";
import { chromium } from "playwright";

const [authorize, name] = process.argv.slice(2);
if (!authorize || !/^[a-z]+$/.test(name ?? "")) { console.error("usage: signin-page.mjs <authorize URL> <name>"); process.exit(2); }
const clerk = JSON.parse(readFileSync(`${homedir()}/.config/sayzen/clerk-dev.json`, "utf8"));
if (!String(clerk.secret_key).startsWith("sk_test_")) { console.error("Only a development instance's key is used here."); process.exit(2); }
const api = (path, init = {}) => fetch(`https://api.clerk.com/v1${path}`, { ...init, headers: { Authorization: `Bearer ${clerk.secret_key}`, "Content-Type": "application/json" } });

const email = `sayzen-e2e-${name}+clerk_test@example.com`;
const password = `E2e-${randomBytes(18).toString("base64url")}`;
const found = await (await api(`/users?email_address=${encodeURIComponent(email)}`)).json();
const user = found[0]
  ? await (await api(`/users/${found[0].id}`, { method: "PATCH", body: JSON.stringify({ password, skip_password_checks: true }) })).json()
  : await (await api("/users", { method: "POST", body: JSON.stringify({ email_address: [email], password, skip_password_checks: true, first_name: name[0].toUpperCase() + name.slice(1) }) })).json();
if (!user.id) { console.error("Clerk didn't make the test user:", JSON.stringify(user.errors?.map(error => error.code))); process.exit(1); }

const browser = await chromium.launch({ headless: true });
const page = await browser.newPage();
let done = false;
page.on("framenavigated", frame => { if (frame === page.mainFrame() && frame.url().startsWith("http://127.0.0.1")) done = true; });
await page.goto(authorize);
for (let step = 0; step < 20 && !done; step++) {
  await page.waitForTimeout(1500);
  if (done) break;
  const identifier = page.locator('input[name="identifier"]');
  const secret = page.locator('input[name="password"]');
  const code = page.locator('input[autocomplete="one-time-code"], input[name="code"]');
  const allow = page.getByRole("button", { name: /^(allow|accept|authorize|continue)$/i });
  if (await identifier.isVisible().catch(() => false)) {
    await identifier.fill(email);
    if (await secret.isVisible().catch(() => false)) await secret.fill(password);
    await page.keyboard.press("Enter");
  } else if (await secret.isVisible().catch(() => false)) {
    await secret.fill(password); await page.keyboard.press("Enter");
  } else if (await code.first().isVisible().catch(() => false)) {
    await code.first().click(); await page.keyboard.type("424242");
  } else if (await allow.first().isVisible().catch(() => false)) {
    await allow.first().click();
  }
}
if (!done) {
  const text = (await page.locator("body").innerText().catch(() => "")).replace(/\s+/g, " ").slice(0, 300);
  console.error(`The hosted sign-in didn't come back to the loopback. It shows: ${text}`);
  await page.screenshot({ path: `/tmp/sayzen-e2e-signin-${name}.png` }).catch(() => {});
}
await browser.close();
if (!done) process.exit(1);
console.log(JSON.stringify({ signed_in: email }));
