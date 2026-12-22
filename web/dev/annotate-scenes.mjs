// Plays Annotate against the simulated engines and checks what the pages send back: the island (sim-island.html) while
// the screen records (Pen, Stop, Discard, the time), while it is written up, its result (frames, Send, Copy, Save as
// note, Close), the send card for Claude Code and for Codex (clicked: Return and Esc stay with the app), and why it failed;
// Settings › Annotate (dev/mock/annotate.js); and an annotation saved to Notes with its frames. Writes screenshots to
// dev/shots/annotate/. Requires `npx vite` (PORT=… if it is not on 5173).
//   node dev/annotate-scenes.mjs            THEME=light|dark  ACCENT=iris|ultramarine|clay|graphite|rose
import { chromium } from "playwright";
import assert from "node:assert/strict";
import fs from "node:fs";
import "./glass-looks.js";

const out = "dev/shots/annotate";
fs.mkdirSync(out, { recursive: true });
const base = `http://localhost:${process.env.PORT || 5173}/dev`;
const themes = process.env.THEME ? [process.env.THEME] : ["dark", "light"];
const accent = process.env.ACCENT || "iris";
const results = [];
const glassLook = globalThis.SAYZEN_GLASS_LOOKS.clear;

const said = [
  { speaker: "you", start: 1.2, end: 5.8, text: "This button here is the wrong colour, it should be the accent like the others." },
  { speaker: "you", start: 8.1, end: 12.4, text: "And when I click it, the panel jumps up instead of sliding." },
];
const pixel = "data:image/jpeg;base64,/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8UHRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/wAALCAABAAEBAREA/8QAFAABAAAAAAAAAAAAAAAAAAAACf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAIAQEAAD8AKp//2Q==";
const result = (state, extra = {}) => ({
  id: "a1", state, durationMs: 21_400, summaryEngine: "provider", strokes: 2,
  summary: "The Save button should use the accent colour like the others, and its panel should slide instead of jumping.",
  turns: said, transcript: "[0:01] This button here is the wrong colour, it should be the accent like the others.\n[0:08] And when I click it, the panel jumps up instead of sliding.",
  frames: [{ id: "f1", timeMs: 6_100, reason: "ink", thumbnail: pixel }, { id: "f2", timeMs: 12_400, reason: "pause", thumbnail: pixel }],
  agents: [{ id: "claude", name: "Claude Code", connected: true }, { id: "codex", name: "Codex", connected: true }],
  defaultAgent: "claude", ...extra,
});
const confirmation = agent => ({
  agent, agentName: agent === "codex" ? "Codex" : "Claude Code", title: "Save button colour",
  brief: "The user recorded their screen while drawing on it and talking.\n\nSummary: The Save button should use the accent colour.\n\n2 pictures of the screen are attached, in this order:\n1. at 0:06, drawn on\n2. at 0:12, pause in the talk",
  folder: "/Users/you/Code/sayzen-web", modelLabel: agent === "codex" ? "GPT-6" : "Opus 5.5",
  projects: [{ name: "sayzen-web", path: "/Users/you/Code/sayzen-web" }, { name: "api", path: "/Users/you/Code/api" }],
  pictures: 2,
});

for (const theme of themes) {
  const browser = await chromium.launch();
  const shot = (page, name) => page.screenshot({ path: `${out}/${theme}-${accent}-${name}.png` });

  // The island.
  {
    const page = await browser.newPage({ viewport: { width: 576, height: 520 }, deviceScaleFactor: 2 });
    const errors = [];
    page.on("pageerror", error => errors.push(error.message));
    await page.goto(`${base}/sim-island.html`, { waitUntil: "networkidle" });
    await page.waitForFunction(() => window.__sim && window.SayzenOverlayAdapter);
    const lastCall = command => page.evaluate(name => [...window.__sim.calls].reverse().find(c => c.command === name) ?? null, command);
    const apply = annotate => page.evaluate(value => window.__sim.apply(value), {
      mode: "command", phase: "idle", turnId: "a", voice: null, waveform: [], amplitude: 0, transcript: "", answer: "", error: "", handoff: null,
      offersPaste: false, agentsWorking: [], theme, accent, glassLook, notchWidth: 185, notchHeight: 32, annotate,
    });
    const answer = value => page.evaluate(v => window.__sim.answer("annotate_result", v), value);

    const startedAtMs = Date.now() - 42_000;
    await apply({ state: "recording", startedAtMs, maxMs: 180_000, pen: false, strokes: 1, penKeys: ["Fn"], revision: 0 });
    await page.waitForTimeout(900); await shot(page, "island-1-recording");
    const bar = page.locator(".sz-annotate-bar");
    assert.equal(await bar.count(), 1, "recording is a bar at the notch");
    assert.match(await bar.innerText(), /Annotating[\s\S]*Hold Fn and drag to draw[\s\S]*0:4\d \/ 3:00/i, "it says Annotating, how to draw, and the time against the limit");
    await page.getByRole("button", { name: /^Pen$/ }).click();
    assert.deepEqual((await lastCall("annotate_pen"))?.args, { on: true }, "Pen turns the pen on");
    await page.getByRole("button", { name: /^Stop$/ }).click();
    assert.notEqual(await lastCall("annotate_stop"), null, "Stop reaches native");
    await page.getByRole("button", { name: /^Discard$/ }).click();
    assert.notEqual(await lastCall("annotate_discard"), null, "Discard reaches native");
    assert.equal(await page.locator(".sz-annotate-bar [class*=dot]").count(), 0, "no status dots");
    await apply({ state: "recording", startedAtMs, maxMs: 180_000, pen: true, strokes: 2, penKeys: ["Fn"], revision: 0 });
    await page.waitForTimeout(500); await shot(page, "island-2-pen");
    assert.match(await bar.innerText(), /Drawing/i, "with the pen on, it says Drawing, in words");
    assert.equal(await page.locator(".sz-mini.on").count(), 1, "and Pen shows it is on");
    results.push(`${theme}: recording bar`);

    await apply({ state: "processing", maxMs: 180_000, revision: 0 });
    await page.waitForTimeout(700); await shot(page, "island-3-processing");
    assert.match(await page.locator(".sz-compact").innerText(), /Writing it up/i, "then it writes it up");

    await answer(result("ready"));
    await apply({ state: "ready", resultId: "a1", frames: 2, durationMs: 21_400, maxMs: 180_000, revision: 1 });
    await page.waitForSelector(".sz-frame img");
    await page.waitForTimeout(700); await shot(page, "island-4-result");
    const card = page.locator(".sz-card");
    assert.match(await card.innerText(), /accent colour/, "the result says what was asked");
    assert.equal(await page.locator(".sz-frame").count(), 2, "with every frame picked");
    assert.match(await card.innerText(), /0:06 drawn on/i, "and when and why each frame was picked");
    await page.getByRole("button", { name: /Send to Claude Code/ }).click();
    assert.deepEqual((await lastCall("annotate_prepare"))?.args, { agent: "claude" }, "Send opens the send card for the default agent");
    await page.getByRole("button", { name: /^Copy$/ }).click();
    assert.notEqual(await lastCall("annotate_copy"), null, "Copy reaches native");
    await page.getByRole("button", { name: /Save as note/ }).click();
    assert.notEqual(await lastCall("annotate_save_note"), null, "Save as note reaches native");
    await page.locator(".sz-frame").first().hover();
    await page.getByRole("button", { name: "Remove frame 1" }).click();
    assert.deepEqual((await lastCall("annotate_remove_frame"))?.args, { id: "f1" }, "a frame can be taken out before anything goes");
    results.push(`${theme}: result`);

    await answer(result("confirm", { confirmation: confirmation("claude"), revision: 2 }));
    await apply({ state: "confirm", resultId: "a1", frames: 2, durationMs: 21_400, maxMs: 180_000, revision: 2 });
    await page.waitForSelector(".sz-brief");
    await page.waitForTimeout(700); await shot(page, "island-5-send");
    assert.match(await page.locator(".sz-brief").innerText(), /2 pictures of the screen are attached/, "the send card shows the brief exactly");
    assert.match(await card.innerText(), /These words and 2 pictures go to Claude Code/, "and says what travels");
    assert.equal(await page.locator(".sz-frame").count(), 2, "with every picture that goes");
    // Like every confirmation but the held-key question's own, the send card is clicked: Return and Esc stay with the
    // app in front, so a key typed there sends nothing.
    assert.deepEqual((await lastCall("set_island_confirmation"))?.args, { active: false }, "the keys stay with the app in front");
    assert.equal(await card.locator("kbd").count(), 0, "its buttons show no keys");
    await page.evaluate(() => { window.__sim.emit("island-confirm", { requestId: "a1" }); window.__sim.emit("island-confirm"); });
    await page.waitForTimeout(100);
    assert.equal(await lastCall("annotate_send"), null, "Return sends nothing");
    await card.getByRole("button", { name: /^Send$/ }).click();
    assert.deepEqual((await lastCall("annotate_send"))?.args, { result: "a1", revision: 2 }, "Send sends, naming the card it answers");
    await card.getByRole("button", { name: /^Back$/ }).click();
    assert.notEqual(await lastCall("annotate_back"), null, "Back goes back");
    await page.locator(".sz-annotate-choices select").nth(1).selectOption("/Users/you/Code/api");
    assert.deepEqual((await lastCall("annotate_prepare"))?.args, { agent: "claude", project: "/Users/you/Code/api" }, "another project makes the card again");
    results.push(`${theme}: send card`);

    await answer(result("confirm", { confirmation: confirmation("codex") }));
    await apply({ state: "confirm", resultId: "a1", frames: 2, durationMs: 21_400, maxMs: 180_000, revision: 3 });
    await page.waitForTimeout(700); await shot(page, "island-6-send-codex");
    assert.match(await card.innerText(), /These words and 2 pictures go to Codex/);
    assert.equal(await page.locator(".sz-frame").count(), 2);

    await apply({ state: "failed", failure: "screen_permission", maxMs: 180_000, revision: 0 });
    await page.waitForTimeout(700); await shot(page, "island-7-failed");
    assert.match(await card.innerText(), /Screen Recording/, "without Screen Recording it says where to allow it");
    results.push(`${theme}: failed`);
    assert.deepEqual(errors, []);
    await page.close();
  }

  // Settings › Annotate, recording now.
  {
    const page = await browser.newPage({ viewport: { width: 1280, height: 900 }, deviceScaleFactor: 2 });
    const errors = [];
    page.on("pageerror", error => errors.push(error.message));
    await page.goto(`${base}/app.html?screen=settings/annotate&annotate=recording&theme=${theme}&accent=${accent}`, { waitUntil: "networkidle" });
    await page.waitForSelector("text=Longest recording");
    await page.waitForTimeout(500); await shot(page, "settings-1-recording");
    assert.match(await page.locator("main").innerText(), /Say “Annotate my screen” in Commands/);
    await page.locator("select").first().selectOption("300");
    await page.waitForTimeout(300);
    const intent = await page.evaluate(() => window.__mock.calls.filter(c => c.command === "update_settings_intent").at(-1)?.args.intent);
    assert.deepEqual(intent, { type: "set_annotate_length", seconds: 300 }, "the longest recording goes to the engine");
    await page.getByRole("button", { name: "Stop" }).click();
    await page.waitForTimeout(300);
    assert.notEqual(await page.evaluate(() => window.__mock.calls.find(c => c.command === "annotate_stop") ?? null), null, "Stop reaches the engine");
    results.push(`${theme}: settings`);
    await page.goto(`${base}/app.html?screen=settings/dictation&theme=${theme}&accent=${accent}`, { waitUntil: "networkidle" });
    const shortcuts = page.getByRole("button", { name: /^Change .* shortcut$/ });
    await shortcuts.first().waitFor();
    assert.deepEqual(await shortcuts.evaluateAll(items => items.map(item => item.getAttribute("aria-label"))),
      ["Dictation", "Hands-free dictation", "Commands", "Hands-free Commands"].map(label => "Change " + label + " shortcut"));
    await shortcuts.last().scrollIntoViewIfNeeded();
    await page.waitForTimeout(300); await shot(page, "settings-2-shortcuts");
    assert.deepEqual(errors, []);
    await page.close();
  }

  // An annotation saved to Notes: its text, then its frames, opened from their sealed file.
  {
    const page = await browser.newPage({ viewport: { width: 1280, height: 900 }, deviceScaleFactor: 2 });
    const errors = [];
    page.on("pageerror", error => errors.push(error.message));
    await page.goto(`${base}/app.html?screen=notes/n-annotation&theme=${theme}&accent=${accent}`, { waitUntil: "networkidle" });
    await page.waitForSelector("text=3 frames");
    await page.waitForSelector("article section img");
    await page.locator("article section").scrollIntoViewIfNeeded();
    await page.waitForTimeout(400); await shot(page, "notes-1-annotation");
    assert.equal(await page.locator("article section img").count(), 3, "every frame is shown under the note");
    await page.locator("article section button").first().click();
    await page.waitForTimeout(300); await shot(page, "notes-2-frame");
    assert.equal(await page.locator("[role=dialog] img").count(), 1, "a frame opens large");
    results.push(`${theme}: note`);
    assert.deepEqual(errors, []);
    await page.close();
  }
  await browser.close();
}
console.log(`${results.length} checks passed — ${results.join(", ")}`);
