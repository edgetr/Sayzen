// Plays Meetings against the simulated engines and checks what the pages send back: the island (sim-island.html) when
// a call starts, while it records, while its notes are written and when they are ready; Settings › Meetings
// (dev/mock/meetings.js); and a meeting's note in Notes with its transcript (dev/mock/notes.js). Writes screenshots to
// dev/shots/meetings/. Requires `npx vite` (PORT=… if it is not on 5173).
//   node dev/meeting-scenes.mjs            THEME=light|dark  ACCENT=iris|ultramarine|clay|graphite|rose
import { chromium } from "playwright";
import assert from "node:assert/strict";
import fs from "node:fs";
import "./glass-looks.js";

const out = "dev/shots/meetings";
fs.mkdirSync(out, { recursive: true });
const base = `http://localhost:${process.env.PORT || 5173}/dev`;
const themes = process.env.THEME ? [process.env.THEME] : ["dark", "light"];
const accent = process.env.ACCENT || "iris";
const results = [];
const glassLook = globalThis.SAYZEN_GLASS_LOOKS.clear;

for (const theme of themes) {
  const browser = await chromium.launch();
  const shot = (page, name) => page.screenshot({ path: `${out}/${theme}-${accent}-${name}.png` });

  // The island.
  {
    const page = await browser.newPage({ viewport: { width: 576, height: 360 }, deviceScaleFactor: 2 });
    const errors = [];
    page.on("pageerror", error => errors.push(error.message));
    await page.goto(`${base}/sim-island.html`, { waitUntil: "networkidle" });
    await page.waitForFunction(() => window.__sim && window.SayzenOverlayAdapter);
    const lastCall = command => page.evaluate(name => [...window.__sim.calls].reverse().find(c => c.command === name) ?? null, command);
    const apply = meeting => page.evaluate(value => window.__sim.apply(value), {
      mode: "command", phase: "idle", turnId: "m", voice: null, waveform: [], amplitude: 0, transcript: "", answer: "", error: "", handoff: null,
      offersPaste: false, agentsWorking: [], theme, accent, glassLook, notchWidth: 185, notchHeight: 32, ...meeting,
    });
    const call = { service: "zoom", serviceName: "Zoom", appName: "zoom.us", site: false, title: "Design review" };

    await apply({ meeting: { ...call, state: "offer" } });
    await page.waitForTimeout(800); await shot(page, "island-1-offer");
    assert.match(await page.locator(".sz-card").innerText(), /Record this meeting\?/, "the offer asks");
    assert.match(await page.locator(".sz-card").innerText(), /know they’re being recorded/, "and reminds to tell the others");
    assert.equal(await page.locator(".sz-card kbd").count(), 0, "the offer takes no keys: Return and Esc stay with the call");
    for (const [name, choice] of [[/^Record$/, "record"], [/Not now/, "not_now"], [/Always for Zoom/, "always"], [/^Never$/, "never"]]) {
      await page.getByRole("button", { name }).click();
      assert.deepEqual((await lastCall("meeting_respond"))?.args, { choice }, `${choice} reaches native`);
    }
    results.push(`${theme}: offer`);

    const startedAtMs = Date.now() - 23 * 60_000 - 14_000;
    await apply({ meeting: { ...call, state: "recording", startedAtMs, turns: 12 } });
    await page.waitForTimeout(900); await shot(page, "island-2-recording");
    assert.equal(await page.locator(".sz-meeting-marker").count(), 1, "recording is a marker at the notch");
    assert.match(await page.locator(".sz-meeting-marker").innerText(), /Recording[\s\S]*23:1\d/i, "it says Recording, with the time");
    assert.notEqual(await lastCall("island_marker"), null, "native learns the marker's size, to open its card on hover");
    await apply({ meeting: { ...call, state: "recording", startedAtMs }, agentsExpanded: true });
    await page.waitForTimeout(800); await shot(page, "island-3-card");
    await page.getByRole("button", { name: /^Stop$/ }).click();
    assert.notEqual(await lastCall("meeting_stop"), null, "Stop reaches native");
    results.push(`${theme}: recording, Stop`);

    await apply({ meeting: { ...call, state: "writing", startedAtMs, endedBy: "stopped" } });
    await page.waitForTimeout(800); await shot(page, "island-4-writing");
    assert.match(await page.locator(".sz-meeting-marker").innerText(), /Writing notes/i, "then it writes the notes");
    await apply({ meeting: { ...call, state: "done", startedAtMs, endedBy: "call_ended", noteId: "n1" } });
    await page.waitForTimeout(900); await shot(page, "island-5-done");
    assert.match(await page.locator(".sz-card").innerText(), /The call ended, so Sayzen stopped recording\. The meeting’s notes are in Notes\./, "it says why it stopped, and where the notes are");
    await page.getByRole("button", { name: /Open notes/ }).click();
    assert.notEqual(await lastCall("meeting_open_note"), null, "Open notes reaches native");
    await apply({ meeting: { ...call, state: "done", endedBy: "stopped", message: "nothing_heard" } });
    await page.waitForTimeout(600);
    assert.match(await page.locator(".sz-card").innerText(), /Sayzen didn’t detect speech, so there’s no note\./, "an unheard call makes no note, and says so");
    assert.equal(await page.getByRole("button", { name: /Open notes/ }).count(), 0, "with nothing to open");
    await apply({ meeting: { ...call, state: "done", endedBy: "stopped" } });
    await page.getByText("There’s no meeting note to open.").waitFor();
    await apply({ meeting: { ...call, state: "done", message: "note_failed", noteId: "n1" } });
    await page.getByText(/The transcript is in Notes/).waitFor();
    assert.equal(await page.getByRole("button", { name: /Open notes/ }).count(), 1);
    await apply({ meeting: { service: "meet", serviceName: "Google Meet", appName: "Safari", site: true, state: "offer" } });
    await page.waitForTimeout(700); await shot(page, "island-6-offer-site");
    assert.match(await page.locator(".sz-meta").innerText(), /Google Meet in Safari/i, "a site's call names its browser");
    await apply({ meeting: { ...call, state: "done", startedAtMs, endedBy: "stopped", message: "note_failed", unsaved: 1 } });
    await page.waitForTimeout(900); await shot(page, "island-7-note-failed");
    assert.match(await page.locator(".sz-card").innerText(), /couldn’t be saved\. Try again before quitting/, "the save warning gives a deadline");
    await page.getByRole("button", { name: /Try again/ }).click();
    assert.notEqual(await lastCall("meeting_retry"), null, "Try again reaches native");
    results.push(`${theme}: notes written`);
    assert.deepEqual(errors, []);
    await page.close();
  }

  // A recording never goes out of sight: whatever else takes the island (an answer, an approval, a retained assistant
  // task, a conversation, agents at work) keeps Recording, the time and Stop under it.
  {
    const page = await browser.newPage({ viewport: { width: 576, height: 520 }, deviceScaleFactor: 2 });
    const errors = [];
    page.on("pageerror", error => errors.push(error.message));
    await page.goto(`${base}/sim-island.html`, { waitUntil: "networkidle" });
    await page.waitForFunction(() => window.__sim && window.SayzenOverlayAdapter);
    const lastCall = command => page.evaluate(name => [...window.__sim.calls].reverse().find(c => c.command === name) ?? null, command);
    const clearCalls = () => page.evaluate(() => { window.__sim.calls.length = 0; });
    const base_ = { mode: "command", phase: "idle", turnId: "r", voice: null, waveform: [], amplitude: 0, transcript: "", answer: "", error: "", handoff: null,
      offersPaste: false, agentsWorking: [], assistantTasks: [], theme, accent, glassLook, notchWidth: 185, notchHeight: 32 };
    const apply = extra => page.evaluate(value => window.__sim.apply(value), { ...base_, ...extra });
    const startedAtMs = Date.now() - 23 * 60_000 - 14_000;
    const meeting = { service: "zoom", serviceName: "Zoom", appName: "zoom.us", site: false, title: "Design review", state: "recording", startedAtMs, turns: 12 };
    const strip = page.locator(".sz-meeting-strip");
    const recordingShown = async (what, { stop = true } = {}) => {
      assert.equal(await strip.count(), 1, `${what}: the recording's line is there`);
      assert.match(await strip.innerText(), /Recording[\s\S]*2\d:\d\d/i, `${what}: it says Recording, with the time`);
      if (stop) {
        await clearCalls();
        await strip.getByRole("button", { name: /^Stop$/ }).click();
        assert.notEqual(await lastCall("meeting_stop"), null, `${what}: Stop reaches native`);
      }
    };

    // An answer to a Commands question asked during the call.
    await apply({ turnId: "r1", phase: "answer", transcript: "what's on my calendar this afternoon",
      answer: "You have the **design review at 16:30** with Selin and Mert, then a call with Deniz at 18:00. Nothing else today.", meeting });
    await page.waitForTimeout(2600); await shot(page, "island-8-recording-under-answer");
    assert.match(await page.locator(".sz-answer").innerText(), /design review at 16:30/, "the answer shows");
    await recordingShown("an answer");
    // A long answer scrolls inside the island's 480 points; the recording's line stays in it.
    await apply({ turnId: "r1b", phase: "answer", transcript: "summarise the thread", answer: Array.from({ length: 30 }, (_, i) => `Point ${i + 1}: the launch moves with the marker fix.`).join("\n\n"), meeting });
    await page.waitForTimeout(2600);
    const height = (await page.evaluate(() => [...window.__sim.calls].reverse().find(c => c.command === "resize_command_modal")))?.args.height;
    assert.ok(height <= 480, `the island fits its window (${height})`);
    const stripBox = await strip.boundingBox();
    assert.ok(stripBox && stripBox.y + stripBox.height <= 480 - 20, "the recording's line is inside it");
    await shot(page, "island-8b-recording-under-long-answer");

    // An approval asked during the call.
    await apply({ turnId: "r2", meeting });
    await page.evaluate(() => window.__sim.emit("command-tool-approval-requested", {
      requestId: "a1", serverId: "system", serverName: "System", toolName: "run_command", toolTitle: "Run a command", arguments: { command: "git status", folder: "~/Sayzen" }, timeoutMs: 60_000,
    }));
    await page.waitForTimeout(1000); await shot(page, "island-9-recording-under-approval");
    assert.match(await page.locator(".sz-card").first().innerText(), /git status/, "the approval shows exactly what it allows");
    await recordingShown("an approval");
    await page.getByRole("button", { name: /Don.t allow/ }).click();

    // A retained assistant task: its card while the pointer rests on the island, and the marker otherwise.
    const tasks = [{ id: "w1", number: 1, title: "Summarise the launch thread", status: "done", reply: "Selin wants the launch on Friday; Mert is checking the marker bug first." }];
    await apply({ turnId: "r3", meeting, assistantTasks: tasks, agentsExpanded: true });
    await page.waitForTimeout(1000); await shot(page, "island-10-recording-under-task");
    await recordingShown("an assistant task");
    await clearCalls();
    await apply({ turnId: "r3", meeting, assistantTasks: tasks, agentsExpanded: false });
    await page.waitForTimeout(1000); await shot(page, "island-11-recording-under-task-marker");
    await recordingShown("the task's marker", { stop: false });
    assert.equal(await strip.getByRole("button").count(), 0, "on the marker (which lets clicks through) Stop waits for the pointer to open the island");
    const marker = await lastCall("island_marker");
    assert.ok(marker && marker.args.height >= 52 + 18, "resting on the recording's line opens the island too");

    // A hands-free conversation.
    await apply({ turnId: "r4", meeting, conversation: { id: "c1", phase: "listening", speaking: false, thinking: true, heard: [{ id: "h1", text: "remind me to send the deck after this call", pending: false }],
      steps: [], reply: "", error: null, levels: [], turns: 1 } });
    await page.waitForTimeout(1000); await shot(page, "island-12-recording-under-conversation");
    await recordingShown("a conversation (which takes clicks, so Stop is right there)");

    // Agents at work, expanded.
    await apply({ turnId: "r5", meeting, agentsWorking: [{ taskId: "t1", agent: "claude", agentName: "Claude Code", title: "Fix the marker bug", project: "/Users/me/Sayzen", startedAtMs: Date.now() - 4 * 60_000 }], agentsExpanded: true });
    await page.waitForTimeout(1000);
    // The meeting's own card is what opens over agents; it has Stop itself and needs no second line.
    assert.equal(await strip.count(), 0, "the meeting's own card isn't given a second recording line");
    assert.equal(await page.getByRole("button", { name: /^Stop$/ }).count(), 1);
    results.push(`${theme}: recording stays visible under answers, approvals, tasks and conversations`);
    assert.deepEqual(errors, []);
    await page.close();
  }

  // Both displays, the notch and the external display's glass, with an answer over a recording.
  {
    const page = await browser.newPage({ viewport: { width: 1400, height: 900 }, deviceScaleFactor: 1 });
    const errors = [];
    page.on("pageerror", error => errors.push(error.message));
    await page.goto(`${base}/displays.html?meeting=answer&theme=${theme}&accent=${accent}`, { waitUntil: "networkidle" });
    await page.waitForTimeout(2500); await shot(page, "displays-recording-under-answer");
    const strips = await page.evaluate(() => [...document.querySelectorAll("iframe")].map(frame => frame.contentDocument.querySelectorAll(".sz-meeting-strip").length));
    assert.deepEqual(strips, [1, 1], "on both displays");
    assert.deepEqual(errors, []);
    await page.close();
  }

  // Settings › Meetings, recording now; Stop writes the notes.
  {
    const page = await browser.newPage({ viewport: { width: 1280, height: 900 }, deviceScaleFactor: 2 });
    const errors = [];
    page.on("pageerror", error => errors.push(error.message));
    await page.goto(`${base}/app.html?screen=settings/meetings&meeting=recording&theme=${theme}&accent=${accent}`, { waitUntil: "networkidle" });
    await page.waitForSelector("text=Recognise meetings");
    await page.waitForTimeout(500); await shot(page, "settings-1-recording");
    assert.equal(await page.locator("select").count(), 8, "every meeting app has its choice");
    assert.equal(await page.getByRole("button", { name: "Stop recording" }).count(), 1, "a recording can be stopped here");
    await page.locator("select").first().selectOption("never");
    await page.waitForTimeout(300);
    const intent = await page.evaluate(() => window.__mock.calls.filter(c => c.command === "update_settings_intent").at(-1)?.args.intent);
    assert.deepEqual(intent, { type: "set_meeting_policy", service: "zoom", policy: "never" }, "a choice goes to the engine as set_meeting_policy");
    await page.getByRole("button", { name: "Stop recording" }).click();
    await page.waitForSelector("text=Writing the notes for the Zoom call");
    results.push(`${theme}: settings`);
    assert.deepEqual(errors, []);
    await page.close();
  }

  // Settings › Meetings with a note that couldn't be saved: Try again saves it.
  {
    const page = await browser.newPage({ viewport: { width: 1280, height: 900 }, deviceScaleFactor: 2 });
    const errors = [];
    page.on("pageerror", error => errors.push(error.message));
    await page.goto(`${base}/app.html?screen=settings/meetings&meeting=unsaved&theme=${theme}&accent=${accent}`, { waitUntil: "networkidle" });
    await page.waitForSelector("text=A meeting’s notes couldn’t be saved");
    await page.waitForTimeout(400); await shot(page, "settings-2-unsaved");
    await page.getByRole("button", { name: "Try again" }).click();
    await page.waitForSelector("text=A meeting’s notes couldn’t be saved", { state: "detached" });
    results.push(`${theme}: settings, try again`);
    assert.deepEqual(errors, []);
    await page.close();
  }

  // A meeting's note: the facts under the title, the transcript folded, opened and searched; the list finds it by what
  // was said.
  {
    const page = await browser.newPage({ viewport: { width: 1280, height: 900 }, deviceScaleFactor: 2 });
    const errors = [];
    page.on("pageerror", error => errors.push(error.message));
    await page.goto(`${base}/app.html?screen=notes/n-review&theme=${theme}&accent=${accent}`, { waitUntil: "networkidle" });
    await page.waitForSelector(".sz-note-editor h2");
    await page.waitForTimeout(400);
    assert.match(await page.locator("article").innerText(), /ZOOM|Zoom/, "the app is named");
    assert.match(await page.locator("article").innerText(), /With Selin Kaya, Mert Demir/, "and who was invited");
    await shot(page, "notes-1-meeting");
    assert.equal(await page.locator(".sz-transcript li").count(), 0, "a folded transcript draws no turns");
    await page.locator(".sz-transcript summary").click();
    await page.waitForTimeout(300);
    assert.equal(await page.locator(".sz-transcript li").count(), 9, "the transcript shows every turn");
    await page.locator(".sz-transcript").scrollIntoViewIfNeeded();
    await shot(page, "notes-2-transcript");
    await page.locator(".sz-transcript input").fill("codex");
    await page.waitForTimeout(200);
    assert.equal(await page.locator(".sz-transcript li").count(), 1, "finding in the transcript keeps the turns that say it");
    await page.locator("aside input").fill("flickers external");
    await page.waitForTimeout(700);
    assert.equal(await page.locator("aside li").count(), 1, "the notes search finds a meeting by what was said in it");
    assert.match(await page.locator("aside li").innerText(), /Meeting/i, "the list says Meeting in words");
    await shot(page, "notes-3-search");
    results.push(`${theme}: meeting note`);
    assert.deepEqual(errors, []);
    await page.close();
  }
  await browser.close();
}
console.log(`${results.length} checks passed — ${results.join(", ")}`);
