// Development only: the Notes screen's sharing, as two people use it, for the account's end-to-end test
// (Tests/SayzenTests/AccountEndToEndTests.swift runs `node ui.mjs <page URL> <deployment URL> <people JSON>`).
//
// Two headless Chromium pages load the real pages (dev/app.html with ?account=relay): the real SharedNotesProvider,
// RelaySocket, Convex client, Share dialog, invitations and synced editor. Their account_token and account_relay_*
// commands come over standard input and output to the test's native relays (the same lines coedit.mjs sends), which
// open the real connections to the deployment and swap in each person's id_token. Alice shares a note and invites Bob;
// Bob accepts; both type at once; both editors must end with the same text. The pages themselves must make no request to
// the deployment (only the relay does).
import { createInterface } from "node:readline";
import { chromium } from "playwright";

const [base, deployment, raw] = process.argv.slice(2);
const people = JSON.parse(raw);
const log = [];
const note = text => { log.push(text); process.stderr.write(`[ui] ${text}\n`); };
let next = 1;
const waiting = new Map();
const pages = {};
const out = message => process.stdout.write(JSON.stringify(message) + "\n");
const ask = message => new Promise((resolve, reject) => { const req = next++; waiting.set(req, { resolve, reject }); out({ ...message, req }); });
createInterface({ input: process.stdin }).on("line", line => {
  const message = JSON.parse(line);
  if (message.op === "event") {
    const { op: _, user, ...payload } = message;
    const owner = message.socket % 2 === 1 ? "bob" : "alice";
    pages[owner]?.evaluate(event => window.__mock.emit("account-relay", event), payload).catch(() => {});
    return;
  }
  const request = waiting.get(message.req);
  if (!request) return;
  waiting.delete(message.req);
  if (message.error) request.reject(new Error(message.error)); else request.resolve(message);
});

const direct = [];
async function open(browser, user, query) {
  const context = await browser.newContext({ viewport: { width: 1280, height: 860 } });
  const page = await context.newPage();
  page.on("request", request => { if (new URL(request.url()).host === new URL(deployment).host) direct.push(`${user}: ${request.url()}`); });
  page.on("pageerror", error => note(`${user} page error: ${error.message}`));
  await page.exposeFunction("__sayzenRelayInvoke", async (op, args) => {
    if (op === "send" || op === "close") { out({ op, user, ...args }); return null; }
    const reply = await ask({ op, user, ...args });
    return op === "token" ? { token: reply.token } : { socket: reply.socket };
  });
  await page.addInitScript(([user, person]) => { window.__SAYZEN_RELAY__ = { user: person, invoke: (op, args) => window.__sayzenRelayInvoke(op, args) }; void user; }, [user, people[user]]);
  pages[user] = page;
  await page.goto(`${base}/dev/app.html?account=relay&theme=light&${query}`);
  return page;
}
const editorText = page => page.locator(".sz-note-editor").first().innerText();
async function until(check, what, seconds = 30) {
  for (let i = 0; i < seconds * 4; i++) { if (await check().catch(() => false)) return; await new Promise(resolve => setTimeout(resolve, 250)); }
  throw new Error(`timed out: ${what}`);
}

const browser = await chromium.launch({ headless: true });
try {
  const alice = await open(browser, "alice", "screen=notes/n-groceries");
  await until(() => alice.getByText("Groceries", { exact: true }).first().isVisible(), "alice's notes");
  await alice.getByRole("button", { name: "Share", exact: true }).click();
  await alice.getByRole("button", { name: "Share this note" }).click();
  await until(() => alice.getByText("Invite by email").first().isVisible(), "alice's note shared");
  note("alice shared Groceries from the dialog");
  await alice.locator('input[type="email"]').fill(people.bob.email);
  await alice.getByRole("button", { name: "Invite", exact: true }).click();
  await until(() => alice.getByText(people.bob.email).first().isVisible(), "the invitation listed");
  note(`alice invited ${people.bob.email}`);
  await alice.getByRole("button", { name: "Done" }).click();
  // Typing right after sharing goes into the shared text (the open note switched to the synced editor at once).
  await until(async () => /Shared/.test(await alice.locator("article p").first().innerText()), "alice's note says it is shared");
  await alice.evaluate(() => document.querySelector(".sz-note-editor").editor.commands.focus("end"));
  await alice.waitForTimeout(150);
  await alice.keyboard.press("Enter"); await alice.keyboard.type("Typed after sharing.", { delay: 15 });
  note("alice typed after sharing");

  const bob = await open(browser, "bob", "notes=empty&screen=notes");
  await until(() => bob.getByRole("button", { name: "Accept" }).first().isVisible(), "bob's invitation");
  await bob.getByRole("button", { name: "Accept" }).first().click();
  note("bob accepted in Notes");
  await until(async () => (await editorText(bob)).includes("oat milk") && (await editorText(bob)).includes("Typed after sharing."), "bob's copy opens with the shared text, typed after sharing too");
  note(`bob's editor: ${(await editorText(bob)).replace(/\s+/g, " ")}`);
  await until(async () => /is here/.test(await alice.locator("article").first().innerText()), "alice sees bob is here", 40);
  note(`alice's line: ${await alice.locator("article p").first().innerText()}`);

  // Both type at once, at the end of the note.
  await Promise.all([
    (async () => { await alice.locator(".sz-note-editor li p").last().click(); await alice.keyboard.press("End"); await alice.keyboard.press("Enter"); await alice.keyboard.type("Alice typed this.", { delay: 15 }); })(),
    (async () => { await bob.locator(".sz-note-editor li p").first().click(); await bob.keyboard.press("Home"); await bob.keyboard.type("Bob typed this. ", { delay: 15 }); })(),
  ]);
  await until(async () => {
    const [a, b] = [await editorText(alice), await editorText(bob)];
    return a === b && a.includes("Alice typed this.") && a.includes("Bob typed this.");
  }, "both editors converge", 40);
  const text = await editorText(alice);
  note(`converged: ${text.replace(/\s+/g, " ")}`);
  await alice.screenshot({ path: "/tmp/sayzen-e2e-ui-alice.png" });
  await bob.screenshot({ path: "/tmp/sayzen-e2e-ui-bob.png" });

  // Sayzen adds a line on Alice's Mac (notes_append, the native path) while Bob keeps typing: both stay, and both
  // editors converge.
  const sharedId = await alice.evaluate(() => window.__mock.state.notes.state.notes.find(n => n.shared)?.shared.id);
  await Promise.all([
    (async () => { await bob.evaluate(() => document.querySelector(".sz-note-editor").editor.commands.focus("end")); await bob.waitForTimeout(150); await bob.keyboard.press("Enter"); await bob.keyboard.type("Bob kept typing.", { delay: 25 }); })(),
    (async () => { await new Promise(resolve => setTimeout(resolve, 300)); await ask({ op: "native", user: "alice", path: "notes:appendText", args: { id: sharedId, markdown: "Sayzen added this." } }); })(),
  ]);
  await until(async () => {
    const [a, b] = [await editorText(alice), await editorText(bob)];
    return a === b && a.includes("Bob kept typing.") && a.includes("Sayzen added this.") && a.includes("Alice typed this.");
  }, "both editors converge with Bob's typing and Sayzen's line", 40);
  note(`after Sayzen's addition: ${(await editorText(alice)).replace(/\s+/g, " ")}`);

  // The copy on Bob's "Mac" (the engine's notes_sync_shared) follows the shared text a moment later.
  await until(async () => (await bob.evaluate(() => window.__mock.state.notes.state.notes.find(n => n.shared)?.body ?? "")).includes("Alice typed this."), "bob's local copy", 20);
  note("bob's local copy has both edits");

  // Alice stops sharing; Bob's editor says the note is gone from the server, and his copy stays.
  await alice.getByRole("button", { name: "Share", exact: true }).click();
  await alice.getByRole("button", { name: "Stop sharing" }).click();
  await alice.getByRole("button", { name: "Stop sharing" }).last().click();
  await until(async () => (await bob.evaluate(() => window.__mock.state.notes.state.notes.filter(n => n.shared).length)) === 0, "bob's copy unlinked", 30);
  const kept = await bob.evaluate(() => window.__mock.state.notes.state.notes.map(n => n.body).join("\n"));
  if (!kept.includes("Alice typed this.")) throw new Error("bob's copy didn't stay");
  await until(() => bob.getByRole("button", { name: "New note" }).first().isVisible(), "bob's window still works");
  note("alice stopped sharing; bob's copy stayed");
  out({ op: "done", ok: true, text, direct, log });
} catch (error) {
  for (const [user, page] of Object.entries(pages)) await page.screenshot({ path: `/tmp/sayzen-e2e-ui-failed-${user}.png` }).catch(() => {});
  out({ op: "done", ok: false, error: String(error?.message ?? error), direct, log });
}
await browser.close();
setTimeout(() => process.exit(0), 200);
