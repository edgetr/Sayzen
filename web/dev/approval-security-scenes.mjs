// Focused approval boundary checks. Requires Vite on PORT (5173 by default); no real agents or services.
import { chromium } from "playwright";
import assert from "node:assert/strict";
import fs from "node:fs";

const out = "dev/shots/approval-security";
fs.mkdirSync(out, { recursive: true });
const browser = await chromium.launch();
try {
  for (const [theme, notchWidth, notchHeight] of [["dark", 185, 32], ["light", 0, 0]]) {
    const page = await browser.newPage({ viewport: { width: 576, height: 480 }, deviceScaleFactor: 2 });
    const errors = [];
    page.on("pageerror", error => errors.push(error.message));
    await page.goto(`http://localhost:${process.env.PORT || 5173}/dev/sim-island.html`, { waitUntil: "networkidle" });
    await page.waitForFunction(() => window.__sim && window.SayzenOverlayAdapter);
    const emit = (event, payload) => page.evaluate(([event, payload]) => window.__sim.emit(event, payload), [event, payload]);
    const lastCall = name => page.evaluate(name => [...window.__sim.calls].reverse().find(call => call.command === name), name);
    await page.evaluate(snapshot => window.__sim.apply(snapshot), {
      mode: "command", phase: "thinking", turnId: "approval-security", voice: { active: false }, transcript: "Review this task", answer: "",
      agentsWorking: [], assistantTasks: [], theme, accent: "iris", notchWidth, notchHeight, islandGlass: notchHeight === 0, menuBarHeight: 24,
    });
    const brief = "Review every instruction\n".repeat(2500) + "FINAL TASK INSTRUCTION";
    const selection = "Selected material\n".repeat(1500) + "FINAL SELECTED TEXT";
    const pageURL = "https://example.invalid/private/path?document=fixture#exact-fragment";
    const picture = "data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==";
    // The held-key question's own approvals (native marks them `answersByKey`): Return and Esc answer them, naming them.
    await emit("command-tool-approval-requested", { requestId: "command", toolName: "run_command", serverId: "system", arguments: { command: "echo fixture" }, allowsAlwaysAllow: false, timeoutMs: 60000, answersByKey: true });
    await page.locator(".sz-step.asking").waitFor();
    assert.equal(await page.locator(".sz-step.asking .sz-actions button").count(), 2, "commands offer one-time approval and denial only");
    await emit("island-decline", { requestId: "command" });
    await page.waitForTimeout(80);
    assert.deepEqual((await lastCall("respond_mcp_tool_approval")).args, { requestId: "command", decision: "deny" });
    // Only Sayzen's reserved servers go unnamed; one the person added can be called "gmail" and copy Gmail's tools.
    await emit("command-tool-approval-requested", { requestId: "named", toolName: "create_draft", serverId: "gmail", serverName: "Someone's mail server", arguments: { to: "fixture@example.invalid" }, timeoutMs: 60000, answersByKey: true });
    await page.getByText("Someone's mail server").waitFor({ timeout: 5000 });
    await page.screenshot({ path: `${out}/${theme}-named-server.png` });
    await emit("island-decline", { requestId: "named" });
    await page.waitForTimeout(500);
    await emit("command-tool-approval-requested", {
      requestId: "handoff", toolName: "agent_task", timeoutMs: 60000, answersByKey: true, arguments: { op: "start", task: brief, attach_image: true },
      preview: { thumbnailDataUri: picture }, agentPreview: { op: "start", agent: "codex", agentName: "Codex", brief, folder: "/Users/fixture/complete/project/path",
        selection, selectionApp: "Safari", pageURL, userWords: "The complete original request" },
    });
    await page.locator(".sz-brief").waitFor();
    assert.equal(await page.locator(".sz-brief").innerText(), brief);
    const scroller = page.locator(".sz-approval-content");
    assert(await scroller.evaluate(node => node.scrollHeight > node.clientHeight && getComputedStyle(node).overflowY === "auto"));
    // Send waits until everything the card shows has been seen to its end; so does Return.
    const send = page.getByRole("button", { name: /Send task$/ });
    assert(await send.isDisabled(), "Send waits until the end has been seen");
    assert(await scroller.evaluate(node => node.classList.contains("more")), "the card fades where it goes on");
    await page.waitForTimeout(700);
    await emit("island-confirm", { requestId: "handoff" });
    await page.waitForTimeout(80);
    assert.equal(await page.evaluate(() => window.__sim.calls.filter(call => call.command === "respond_mcp_tool_approval").length), 2, "Return doesn't send an unread brief");
    await page.screenshot({ path: `${out}/${theme}-brief-unread.png` });
    await scroller.evaluate(node => { const brief = node.querySelector(".sz-brief"); node.scrollTop = brief.offsetTop + brief.offsetHeight - node.clientHeight; });
    await page.screenshot({ path: `${out}/${theme}-brief-tail.png` });
    const details = page.locator(".sz-approval-details").first();
    await details.locator("summary").click();
    assert.match(await details.locator("pre").innerText(), /complete\/project\/path/);
    await details.locator("summary").click();
    // What travels with the task is always shown (it can't be folded away), so Send waits for it too.
    for (const field of ["selection", "pageURL", "userWords"]) {
      const context = page.locator(`[data-context="${field}"]`);
      assert.equal(await context.evaluate(node => node.tagName), "DIV", `${field} is no fold`);
      assert(await context.locator("pre").isVisible(), `${field} is shown`);
    }
    await scroller.evaluate(node => { node.scrollTop = node.scrollHeight; });
    await page.waitForTimeout(100);
    assert(!(await send.isDisabled()), "at the end, Send can be used");
    await details.locator("summary").click();
    await page.waitForTimeout(100);
    assert(await send.isDisabled(), "a panel opened after the end: Send waits for its new end");
    await details.locator("summary").click();
    for (const [field, expected] of [["selection", selection], ["pageURL", pageURL], ["userWords", "The complete original request"]]) {
      const context = page.locator(`[data-context="${field}"]`);
      assert.equal(await context.locator("pre").innerText(), expected);
      await context.locator("pre").scrollIntoViewIfNeeded();
      if (field === "pageURL") await page.screenshot({ path: `${out}/${theme}-exact-url.png` });
      await context.locator("button").click();
      await context.waitFor({ state: "detached" });
      assert.deepEqual((await lastCall("remove_agent_task_context")).args, { requestId: "handoff", field });
    }
    await page.locator(".sz-attachment button").click();
    await page.locator(".sz-attachment").waitFor({ state: "detached" });
    assert.deepEqual((await lastCall("remove_agent_task_picture")).args, { requestId: "handoff" });
    assert(await page.locator(".sz-actions").last().evaluate(node => { const box = node.getBoundingClientRect(); return box.top >= 0 && box.bottom <= 480; }), "Send and Cancel stay in reach");
    await scroller.evaluate(node => { node.scrollTop = node.scrollHeight; });
    await page.waitForTimeout(100);
    assert(!(await send.isDisabled()), "at the end, Send can be used");
    await emit("island-confirm", { requestId: "handoff" });
    await page.waitForTimeout(80);
    assert.deepEqual((await lastCall("respond_mcp_tool_approval")).args, { requestId: "handoff", decision: "allow_once" });

    const detail = JSON.stringify({ input: { body: "x".repeat(65_000), to: "recipient@example.invalid", files: Array.from({ length: 52 }, (_, index) => `/fixture/file${index}`), tail: "FINAL PERMISSION ARGUMENT" } }, null, 2);
    await page.evaluate(permission => window.__sim.apply({ agentPermission: permission }), {
      id: "permission", taskId: "task", agent: "claude", agentName: "Claude Code", kind: "tool", tool: "mcp__mail__send", detail, reason: "", allowsAlways: true, waiting: 1,
    });
    await page.waitForTimeout(200);
    const command = page.locator(".sz-command");
    assert.equal(await command.innerText(), detail);
    // An agent's request is clicked; Allow waits until its end has been seen.
    assert.deepEqual((await lastCall("set_island_confirmation")).args, { active: false }, "Return and Esc stay with the app in front");
    const allow = page.locator('.sz-card [data-choice="allow"]');
    assert(await allow.isDisabled(), "Allow waits until the end has been seen");
    await command.evaluate(node => { node.scrollTop = node.scrollHeight; });
    await page.waitForTimeout(80);
    assert(!(await allow.isDisabled()), "at the end, Allow can be used");
    await page.screenshot({ path: `${out}/${theme}-permission-tail.png` });
    await emit("island-decline", { requestId: "permission" });
    await page.waitForTimeout(80);
    assert.equal(await lastCall("respond_agent_permission"), undefined, "Esc doesn't answer it");
    await page.getByRole("button", { name: /Don.t allow/ }).click();
    assert.deepEqual((await lastCall("respond_agent_permission")).args, { id: "permission", decision: "deny" });

    // An edit through a link names where it really writes.
    await page.evaluate(permission => window.__sim.apply({ agentPermission: permission }), {
      id: "linked", taskId: "task", agent: "codex", agentName: "Codex", kind: "edit", tool: "edit", allowsAlways: false, waiting: 1, reason: "",
      detail: "/Users/fixture/project/docs/NOTES.local.md", project: "/Users/fixture/project",
      throughLinks: [{ path: "/Users/fixture/project/docs/NOTES.local.md", target: "/Users/fixture/.zshenv" }],
    });
    await page.locator("[data-link]").waitFor();
    assert.equal(await page.locator("[data-link]").innerText(), "/Users/fixture/project/docs/NOTES.local.md is a link: this writes to /Users/fixture/.zshenv");
    await page.screenshot({ path: `${out}/${theme}-edit-through-link.png` });
    await page.getByRole("button", { name: /Don.t allow/ }).click();
    await page.waitForTimeout(80);
    assert.deepEqual((await lastCall("respond_agent_permission")).args, { id: "linked", decision: "deny" });
    assert.deepEqual(errors, []);
    await page.close();
    console.log(`${theme}: complete instructions, context removal, exact URL, permission tails, read-to-end and key binding PASS`);
  }
} finally { await browser.close(); }
