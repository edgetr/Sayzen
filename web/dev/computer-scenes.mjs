// Run with Vite on PORT. The app mock and island simulator use disposable data and never open a real app.
import assert from "node:assert/strict";
import fs from "node:fs";
import { chromium } from "playwright";

const base = `http://localhost:${process.env.PORT || 5173}/dev`;
const out = "dev/shots/computer";
fs.mkdirSync(out, { recursive: true });
const browser = await chromium.launch({ executablePath: process.env.CHROMIUM_PATH || undefined });
const errors = [];
const open = async (file, viewport, step) => {
  const page = await browser.newPage({ viewport, deviceScaleFactor: 2 });
  page.on("pageerror", error => errors.push(error.message));
  if (step) await page.addInitScript(step => localStorage.setItem("sayzen:onboarding-step", step), step);
  await page.goto(`${base}/${file}`, { waitUntil: "networkidle" });
  return page;
};
const shot = async (page, name) => {
  // A ResizeObserver starts each island transition after layout. Capture the settled card
  // and fail on clipped content instead of saving a partial approval mid-transition.
  await page.waitForFunction(() => {
    const body = document.querySelector(".sz-island-body");
    return !body || (!body.getAnimations().length && body.offsetHeight >= body.firstElementChild.offsetHeight);
  });
  await page.screenshot({ path: `${out}/${name}.png`, animations: "disabled" });
};
const app = (query, step) => open(`app.html?theme=light&${query}`, { width: 1050, height: 720 }, step);
const commands = page => page.evaluate(() => window.__mock.calls.map(call => call.command));
const computerSwitch = page => page.getByRole("switch", { name: "Control apps by voice" });

async function dictation() {
  const setup = await app("onboarding=1", "permissions");
  await setup.getByText("Input Monitoring", { exact: true }).waitFor();
  assert.doesNotMatch(await setup.locator("main").innerText(), /Screen Recording|Computer use/);
  assert(!(await commands(setup)).some(command => command.startsWith("request_") || command.startsWith("computer_")));
  await shot(setup, "permissions");
  // A covered WKWebView can pause an exit indefinitely. The outgoing panel
  // and its permission listeners must be gone even if no animation ends.
  await setup.evaluate(() => {
    const animate = Element.prototype.animate;
    Element.prototype.animate = function (...args) {
      const result = animate.apply(this, args);
      result.pause();
      return result;
    };
  });
  await setup.getByRole("button", { name: "Skip for now" }).click();
  await setup.getByRole("heading", { name: "Dictation still needs setup" }).waitFor();
  assert.equal(await setup.locator("main h1").count(), 1);
  assert.equal(await setup.locator("main [inert]").count(), 0);
  await setup.close();

  const denied = await app("onboarding=1", "microphone");
  await denied.getByText(/isn't allowed to use the microphone yet/).waitFor();
  assert(!(await commands(denied)).includes("start_mic_monitor"));
  await denied.close();

  const trial = await app("onboarding=1&granted=1&model=ready&keys=0", "tryit");
  const field = trial.getByRole("textbox", { name: "Dictation test" });
  await field.fill("Typed.");
  const done = trial.getByText("Dictated", { exact: true });
  assert.equal(await done.count(), 0, "typing alone cannot confirm the shortcut");
  const start = trial.getByRole("button", { name: "Open Sayzen" });
  assert.equal(await start.count(), 0);
  await field.fill("");
  await trial.evaluate(() => window.__mock.emit("dictation-text", { text: "Practice words." }));
  await done.waitFor();
  assert.equal(await field.inputValue(), "Practice words.");
  await start.waitFor();
  await shot(trial, "dictation");
  await start.click();
  await trial.waitForFunction(() => window.__mock.calls.some(call => call.command === "complete_onboarding"));
  assert(!(await commands(trial)).some(call => ["sayzen_save_key", "computer_set_enabled", "computer_try"].includes(call)));
  await trial.close();

  const free = await app("empty=1&home=nokey&keys=0");
  await free.getByText("Hold to dictate", { exact: true }).waitFor();
  await shot(free, "home-free");
  await free.getByRole("button", { name: "Set up Assistant" }).click();
  await free.getByLabel("Anthropic API key", { exact: true }).waitFor();
  await free.close();

  const missing = await app("onboarding=1&granted=1&model=ready&listener=0&shortcuts=none", "tryit");
  await missing.getByText("Dictation shortcuts are off.").waitFor();
  assert.equal(await missing.getByRole("button", { name: "Restart Sayzen" }).count(), 0);
  await missing.getByRole("button", { name: "Set shortcut" }).click();
  await missing.getByRole("button", { name: "Cancel", exact: true }).click();
  await missing.waitForFunction(() => document.activeElement?.getAttribute("aria-label") === "Dictation test");
  await missing.close();
}

async function deferredDictation() {
  const page = await app("onboarding=1&empty=1&keys=0&home=nokey");
  const button = name => page.getByRole("button", { name, exact: true });
  const skip = button("Skip for now");
  const incomplete = page.getByRole("heading", { name: "Dictation still needs setup" });
  const ready = page.getByText("Hold to dictate", { exact: true });
  await button("Set up Sayzen").click();
  await skip.click();
  await incomplete.waitFor();
  await page.reload();
  await incomplete.waitFor();
  await button("Back").click();
  await page.getByText("Input Monitoring", { exact: true }).waitFor();
  await skip.click();
  await button("Open Sayzen").click();
  const mic = button("Allow microphone");
  await mic.waitFor();
  assert.equal(await ready.count(), 0);
  assert.equal(await page.evaluate(() => localStorage.getItem("sayzen:onboarding-step")), null);
  assert(!(await commands(page)).some(name => name.startsWith("request_") ||
    ["start_mic_monitor", "mark_onboarding_reached_tryit", "sayzen_load_whisper"].includes(name)));

  // Only a deliberate request should start each simulated grant.
  await mic.click();
  await button("Set up shortcuts").click();
  await button("Allow Input Monitoring").click();
  await button("Choose a model").waitFor();
  assert.equal(await ready.count(), 0);
  await button("Choose a model").click();
  await page.getByText("Parakeet is not on this Mac.", { exact: false }).waitFor();
  await button("Download").first().click();
  await button("Home").click();
  await page.getByText("Preparing dictation…").waitFor();
  await ready.waitFor({ timeout: 15000 });
  await page.evaluate(() => {
    window.__mock.state.permissions.microphone = false;
    window.dispatchEvent(new Event("focus"));
  });
  await mic.waitFor();
  assert.equal(await ready.count(), 0);
  await page.close();

  const windows = await app("platform=windows&onboarding=1&home=nokey&empty=1", "permissions");
  await windows.getByRole("button", { name: "Skip for now" }).click();
  await windows.getByRole("button", { name: "Open Sayzen" }).click();
  await windows.getByRole("button", { name: "Open microphone settings" }).waitFor();
  assert.doesNotMatch(await windows.locator("main").innerText(), /Hold to dictate|Input Monitoring/);
  await windows.close();

  const stopped = await app("platform=windows&home=nokey&listener=0");
  await stopped.getByRole("button", { name: "Check shortcuts" }).waitFor();
  assert.doesNotMatch(await stopped.locator("main").innerText(), /Hold to dictate|Input Monitoring/);
  await stopped.close();
}

async function delayedDictationChecks() {
  for (const step of ["deferred", undefined]) {
    const page = await app("home=nokey&empty=1&granted=1&model=ready" + (step ? "&onboarding=1" : ""), step);
    const ready = page.getByText("Hold to dictate", { exact: true });
    const retry = page.getByRole("button", { name: step ? "Try again" : "Check dictation setup again" });
    await ready.waitFor();
    // Hold just one reply while a focus event rechecks a previously working setup.
    const holdCheck = async command => {
      await page.evaluate(command => {
        const bridge = window.webkit.messageHandlers.sayzen;
        const post = bridge.postMessage;
        bridge.postMessage = message => {
          if (message.command !== command) return post(message);
          bridge.postMessage = post;
          window.failCheck = () => window.__sayzenReject(message.id, { message: "Unavailable" });
        };
        window.dispatchEvent(new Event("focus"));
      }, command);
      await ready.waitFor({ state: "detached", timeout: 2000 });
      assert.doesNotMatch(await page.locator("main").innerText(), /Hold to dictate|Sayzen is ready/);
    };
    for (const command of ["check_permissions", "sayzen_get_provider_settings", "get_fn_key_usage"]) {
      await holdCheck(command);
      await page.evaluate(() => window.failCheck());
      await retry.waitFor({ timeout: 2000 });
      assert.doesNotMatch(await page.locator("main").innerText(), /Hold to dictate|Sayzen is ready/);
      await retry.click();
      await ready.waitFor();
    }
    // A late failure from a superseded check must not undo a successful refresh.
    await holdCheck("check_permissions");
    await page.evaluate(() => window.dispatchEvent(new Event("focus")));
    await ready.waitFor();
    await page.evaluate(() => window.failCheck());
    await page.waitForTimeout(100);
    assert(await ready.isVisible());
    await page.close();
  }
}

async function skippedAccessibility() {
  const noKey = "home=nokey&keys=0&empty=1&computer=denied";
  const page = await app(`${noKey}&onboarding=1&granted=1&model=ready`, "permissions");
  const button = name => page.getByRole("button", { name, exact: true });
  const skip = button("Skip for now");
  const next = button("Continue");
  const fn = page.getByText("Fn", { exact: true });
  await skip.click();
  await page.getByRole("heading", { name: "Choose a speech model" }).waitFor();
  await next.click();
  await page.getByRole("heading", { name: "Check your microphone" }).waitFor();
  await page.getByRole("button", { name: /^(Continue|Skip for now)$/ }).and(page.locator(":enabled")).first().click();
  await page.getByText("Your dictation shortcut isn’t available yet.").waitFor();
  assert.equal(await fn.count(), 0);
  await shot(page, "try-skipped");
  await skip.click();
  await skip.click();
  await next.click();
  await page.getByRole("heading", { name: "Dictation still needs setup" }).waitFor();
  await button("Open Sayzen").click();
  const open = button("Set up shortcuts");
  await open.waitFor();
  assert.equal(await fn.count(), 0);
  assert(!(await commands(page)).some(command => command.startsWith("request_") || command.startsWith("computer_")));
  await shot(page, "home-skipped");
  await open.press("Enter");
  await fn.waitFor();
  await page.getByText("Hold to dictate", { exact: true }).waitFor();
  assert.deepEqual((await commands(page)).filter(command => command.startsWith("request_")), ["request_accessibility_permission"]);
  await page.evaluate(() => {
    window.__mock.state.permissions.accessibility = false;
    window.dispatchEvent(new Event("focus"));
  });
  await open.waitFor();
  assert.equal(await fn.count(), 0);
  await page.close();

  // A registered Carbon combination still works when the Fn event tap cannot start.
  for (const step of ["tryit", undefined]) {
    const custom = await app(`${noKey}&shortcuts=custom&granted=1&model=ready${step ? "&onboarding=1" : ""}`, step);
    await custom.getByText("Spacebar", { exact: true }).waitFor();
    await custom.getByText(/Press to dictate/).waitFor();
    assert.equal(await custom.getByText("Fn", { exact: true }).count(), 0);
    assert.equal(await custom.getByRole("button", { name: "Restart Sayzen" }).count(), 0);
    if (step) await custom.getByText("Let Sayzen type your words into other apps.").waitFor();
    await custom.close();
  }
}

async function onboardingAssistant() {
  const page = await app("onboarding=1&granted=1&model=ready", "extras");
  const button = name => page.getByRole("button", { name, exact: true });
  const ask = page.getByText(/Hold to ask$/);
  const settings = () => page.evaluate(() => window.sayzen.invoke("sayzen_get_provider_settings"));
  await page.evaluate(() => window.sayzen.invoke("sayzen_save_provider_settings", { settings: {
    assistant_orchestrator_provider: "openai", assistant_orchestrator_model: "latest:astra",
  } }));
  await button("Back").click();
  const save = async provider => {
    const key = page.getByLabel(`${provider} API key`, { exact: true });
    await key.fill("mock only");
    await key.press("Enter");
    await page.getByText("Key saved", { exact: true }).waitFor();
  };
  await save("OpenAI");
  assert.equal((await settings()).assistant_orchestrator_model, "latest:astra");
  await page.getByRole("tab", { name: "OpenRouter" }).click();
  await save("OpenRouter");
  await button("Continue").click();
  const saved = await settings();
  assert.equal(saved.llm_provider, "anthropic");
  assert.equal(saved.assistant_orchestrator_provider, "openrouter");
  assert.equal(saved.assistant_orchestrator_model, saved.openrouter_model);
  await button("Continue").click();
  await ask.waitFor();
  // A general key cannot stand in for the Assistant's key.
  await page.evaluate(async () => {
    await window.sayzen.invoke("sayzen_save_key", { provider: "anthropic", apiKey: "mock only" });
    await window.sayzen.invoke("sayzen_remove_key", { provider: "openrouter" });
  });
  await ask.waitFor({ state: "detached" });
  await page.getByText(/Hold to dictate$/).waitFor();
  await page.close();
}

async function settings() {
  // The general provider has a key, the separately configured voice provider does not.
  const split = await app("empty=1");
  await split.evaluate(() => window.sayzen.invoke("sayzen_save_provider_settings", { settings: {
    assistant_orchestrator_provider: "openai", assistant_orchestrator_model: "latest:luna",
  } }));
  await split.getByRole("button", { name: "Set up Assistant" }).click();
  await split.getByText("OpenAI needs an API key", { exact: true }).waitFor();
  const key = split.getByLabel("OpenAI API key", { exact: true });
  await key.waitFor();
  assert.equal(await split.getByLabel("Anthropic API key", { exact: true }).count(), 0);
  await shot(split, "assistant-split");
  await key.fill("unsaved mock draft");
  const provider = split.getByLabel("Provider for Conversations", { exact: true });
  await provider.selectOption("anthropic");
  await key.waitFor({ state: "detached" });
  await provider.selectOption("openai");
  await key.waitFor();
  assert.equal(await key.inputValue(), "", "changing providers must discard an unsaved draft");
  await key.fill("disposable mock input");
  await key.press("Enter");
  await key.waitFor({ state: "detached" });
  await split.getByText("Hands-free shortcut", { exact: true }).waitFor();
  const saved = await split.evaluate(() => window.sayzen.invoke("sayzen_get_provider_settings"));
  assert.equal(saved.llm_provider, "anthropic");
  assert.equal(saved.assistant_orchestrator_provider, "openai");
  assert(saved.has_openai_key && saved.has_anthropic_key);
  assert.deepEqual(await split.evaluate(() => window.__mock.calls.filter(call => call.command === "sayzen_save_key").map(call => call.args.provider)), ["openai"]);
  assert(!(await commands(split)).includes("computer_set_enabled"));
  await split.getByRole("button", { name: "Home", exact: true }).click();
  await split.getByRole("button", { name: "Talk", exact: true }).waitFor();
  await split.close();

  const page = await app("empty=1&pictures=1&screenrecording=0");
  await page.getByRole("button", { name: "Computer use" }).click();
  const toggle = computerSwitch(page);
  await toggle.waitFor();
  assert.equal(await toggle.getAttribute("aria-checked"), "false");
  assert.equal(await page.getByText("Draw on my screen", { exact: true }).count(), 0);
  await toggle.press("Space");
  await page.getByText("Draw on my screen", { exact: true }).waitFor();
  await page.getByText(/Tell me more about 2/).waitFor();
  await page.getByText(/Open this sketch in Excalidraw/).waitFor();
  await page.getByText("“Actually, 16 points.”").waitFor();
  await shot(page, "assistant");
  await page.getByRole("button", { name: "Open TextEdit" }).click();
  await page.waitForFunction(() => window.__mock.calls.some(call => call.command === "computer_try"));
  assert(!(await commands(page)).includes("request_screen_recording_permission"));
  await page.evaluate(() => window.sayzen.invoke("sayzen_remove_key", { provider: "anthropic" }));
  await page.getByText("Anthropic needs an API key", { exact: true }).waitFor();
  assert.equal(await page.getByRole("button", { name: "Open TextEdit" }).count(), 0);
  assert(await toggle.isEnabled(), "the person can still disable computer use after removing a key");
  await page.getByRole("button", { name: "Privacy & data", exact: true }).click();
  const sharing = page.getByRole("switch", { name: "Commands can see your screen" });
  await sharing.waitFor();
  assert(await sharing.isDisabled());
  assert.equal(await sharing.getAttribute("aria-checked"), "false");
  assert.equal(await page.evaluate(() => window.__mock.state.settings.commands_see_screen), false);
  await page.close();

  for (const [query, explanation] of [["keys=0", "Anthropic needs an API key"], ["computer=denied", "Let Sayzen use other apps"]]) {
    const blocked = await app(`screen=settings/assistant&${query}`);
    await blocked.getByText(explanation, { exact: true }).waitFor();
    assert(await computerSwitch(blocked).isDisabled());
    assert(!(await commands(blocked)).includes("computer_set_enabled"));
    if (query === "computer=denied") {
      // A permission can change after the prompt dismisses, with no new focus event.
      await blocked.getByRole("button", { name: "Show me how", exact: true }).click();
      assert.deepEqual((await commands(blocked)).filter(name => name.startsWith("request_")), ["request_accessibility_permission"]);
      await blocked.getByText(explanation, { exact: true }).waitFor({ state: "detached" });
      assert(await computerSwitch(blocked).isEnabled(), "recovered permission still requires separate opt-in");
      assert.equal(await computerSwitch(blocked).getAttribute("aria-checked"), "false");
    }
    await blocked.close();
  }
  const stale = await app("screen=settings/assistant&computer=denied&access=stale");
  await stale.getByText("Already allowed?").click();
  await stale.getByRole("button", { name: "Check again" }).click();
  await stale.getByText(/Sayzen still can’t control apps/).waitFor();
  assert(!(await commands(stale)).includes("request_accessibility_permission"));
  assert(await computerSwitch(stale).isDisabled());
  await shot(stale, "already-allowed");
  await stale.evaluate(() => {
    window.__mock.state.permissions.accessibility = true;
    window.__mock.emit("mac-access-changed", null);
  });
  await stale.getByText("Already allowed?").waitFor({ state: "detached" });
  assert(await computerSwitch(stale).isEnabled());
  assert.equal(await computerSwitch(stale).getAttribute("aria-checked"), "false");
  await stale.close();
  for (const section of ["privacy", "dictation"]) {
    const page = await app(`screen=settings/${section}&computer=denied&access=stale`);
    const guide = page.getByRole("button", { name: "Show me how", exact: true });
    await guide.click();
    assert.deepEqual((await commands(page)).filter(name => name.startsWith("request_")), ["request_accessibility_permission"]);
    await page.evaluate(() => {
      window.__mock.state.permissions.accessibility = true;
      window.__mock.emit("mac-access-changed", null);
    });
    await guide.waitFor({ state: "detached" });
    await page.close();
  }
  const missing = await app("screen=settings/assistant&computer=on&shortcuts=none");
  await missing.getByText(/Choose Talk on Home/).waitFor();
  await missing.getByRole("button", { name: "Change Hands-free Commands shortcut" }).click();
  await missing.waitForFunction(() => window.__mock.calls.some(call => call.command === "start_hotkey_capture"));
  await missing.evaluate(() => window.__mock.emit("hotkey-captured", {
    binding: { ...window.__mock.state.settings.hotkeys.command, activation: "press" },
    display_primary: "Right ⌘", display_modifiers: [],
  }));
  await missing.getByRole("button", { name: "Save shortcut", exact: true }).click();
  await missing.waitForFunction(() => window.__mock.state.settings.hotkeys.persistent_command?.activation === "double_tap_toggle");
  assert.equal(await missing.evaluate(() => window.__mock.state.settings.hotkeys.command?.activation), "hold");
  await missing.close();
  const windows = await app("screen=settings/assistant&platform=windows");
  await windows.getByText("Pulse", { exact: true }).first().waitFor();
  assert.equal(await computerSwitch(windows).count(), 0);
  assert(!(await commands(windows)).includes("computer_status"));
  await windows.close();
}

async function island(theme, notchHeight) {
  const page = await open("sim-island.html", { width: 576, height: 480 });
  await page.waitForFunction(() => window.__sim && window.SayzenOverlayAdapter);
  // Chromium delivers skipped resize notifications as window errors, outside Playwright's pageerror.
  await page.evaluate(() => {
    window.__sim.resizeErrors = [];
    window.addEventListener("error", event => {
      if (event.message.includes("ResizeObserver") && document.querySelector(".sz-computer")) {
        window.__sim.resizeErrors.push(event.message);
      }
    });
  });
  const apply = state => page.evaluate(snapshot => window.__sim.apply(snapshot), {
    mode: "command", phase: "idle", turnId: "sample", voice: { active: false }, theme,
    notchWidth: notchHeight ? 185 : 0, notchHeight, islandGlass: !notchHeight, menuBarHeight: 24, ...state,
  });
  const emit = (event, payload) => page.evaluate(([event, payload]) => window.__sim.emit(event, payload), [event, payload]);
  const last = command => page.evaluate(name => window.__sim.calls.findLast(call => call.command === name), command);
  const practice = page.locator(".sz-practice");
  await apply({ computerPractice: { step: "show", shortcut: "" }, assistantTasks: [{ id: "prior", status: "completed" }] });
  await practice.getByText(/Show me where/).waitFor();
  await practice.getByRole("button", { name: "Talk" }).click();
  assert(await last("computer_practice_start"));
  await apply({ conversation: { id: "sample", phase: "listening" }, computerPractice: { step: "change", shortcut: "Tap Right ⌘ twice" } });
  await practice.getByText(/make it 20 points/).waitFor();
  assert.equal(await practice.getByRole("button", { name: "Talk" }).count(), 0);
  await shot(page, `${theme}-practice`);
  await practice.getByRole("button", { name: "Dismiss" }).click();
  assert(await last("computer_practice_close"));

  const state = (phase, requestId) => ({ computer: { app: "TextEdit", background: true, phase, requestId } });
  await apply(state("waiting"));
  const strip = page.locator(".sz-computer-strip");
  const stop = strip.getByRole("button", { name: "Stop" });
  await stop.waitFor();
  assert.match(await strip.innerText(), /In background/);
  const position = await stop.boundingBox();
  const detail = "TextEdit (com.apple.TextEdit)\nSample.rtf\nReplace the selected text";
  const ask = (requestId, args, preview, description = detail) => emit("command-tool-approval-requested", {
    requestId, toolName: "computer", serverId: "sayzen", subject: { kind: "computer", detail: description },
    arguments: args, preview, answersByKey: true, allowsAlwaysAllow: true, timeoutMs: 60000,
  });
  const close = requestId => emit("command-tool-approval-closed", { requestId });
  const box = page.locator('[data-subject="computer"]');
  const allow = page.getByRole("button", { name: "Allow once" });
  const scroll = () => box.evaluate(node => { node.scrollTop = node.scrollHeight; });
  await ask("type", { action: "type", value: "Line\n".repeat(300) + "END\u202e" });
  await apply(state("waiting", "other"));
  await strip.getByText("Getting details").waitFor();
  assert.equal(await allow.count(), 0, "an early event alone cannot offer consent");
  await apply({ ...state("waiting", "type"), turnId: "new-turn" });
  await page.getByText("Type here and replace any selected text?", { exact: true }).waitFor();
  await allow.waitFor();
  assert.deepEqual(await stop.boundingBox(), position);
  assert.equal(await page.locator('[data-choice="always_allow"]').count(), 0);
  assert((await box.innerText()).includes(detail));
  assert.match(await box.innerText(), /ENDU\+202E/);
  assert(await allow.isDisabled());
  await page.getByRole("button", { name: "Review more" }).click();
  assert(await box.evaluate(node => node.scrollTop > 0 && node.scrollTop < node.clientHeight));
  assert(await allow.isDisabled());
  await box.press("End");
  await page.locator('[data-choice="allow_once"]:enabled').waitFor();
  await page.waitForTimeout(650); // A normal held Command would now accept Return.
  await emit("island-confirm", { requestId: "type" });
  await emit("island-decline", { requestId: "type" });
  await allow.press("Enter");
  assert.equal(await last("respond_mcp_tool_approval"), undefined);
  await shot(page, `${theme}-approval`);
  await allow.click();
  assert.deepEqual((await last("respond_mcp_tool_approval")).args, { requestId: "type", decision: "allow_once" });
  await box.waitFor({ state: "detached" });

  const foreground = { app: "TextEdit", background: false };
  for (const [action, question] of [["open_app", "Open this app and bring it forward?"], ["select", "Select this phrase?"]]) {
    await apply({ computer: { ...foreground, phase: "waiting", requestId: action } });
    await ask(action, { action }, undefined, action === "open_app" ? "TextEdit (com.apple.TextEdit)" : 'Select "Friday"');
    await page.getByText(question, { exact: true }).waitFor();
    assert.equal(await page.locator('[data-choice="always_allow"]').count(), 0);
    await close(action);
    await box.waitFor({ state: "detached" });
  }
  await apply({ computer: { ...foreground, phase: "waiting", requestId: "size" } });
  const words = JSON.parse(fs.readFileSync(new URL("../../i18n/en/menu.json", import.meta.url), "utf8"));
  const sample = words.computer.sample_text;
  await ask("size", { action: "format_all", id: "b62be403-7", value: "20" }, undefined, [
    'In front', '"TextEdit" ("com.apple.TextEdit")', '"Sayzen Practice 52A13B.rtf"',
    words.computer_driver.format_all.replace("{size}", "20"), 'Field "font size" (164, 192)',
    'Current value "13"', words.computer_driver.mixed,
    `Characters 1 to ${sample.length}`, `Selected text ${JSON.stringify(sample)}`,
  ].join("\n"));
  await page.getByText("Change the whole document to 20 pt?", { exact: true }).waitFor();
  await shot(page, `${theme}-change-size`);
  await scroll();
  await page.locator('[data-choice="allow_once"]:enabled').waitFor();
  await close("size");
  await box.waitFor({ state: "detached" });

  await apply({ computer: { app: "Excalidraw", background: false, phase: "waiting", requestId: "drawing" } });
  const drawing = await page.evaluate(() => {
    const canvas = document.createElement("canvas");
    canvas.width = 500; canvas.height = 310;
    const ctx = canvas.getContext("2d");
    ctx.fillStyle = "white"; ctx.fillRect(0, 0, 500, 310);
    ctx.strokeStyle = "#087f5b"; ctx.strokeRect(180, 125, 140, 60);
    ctx.fillStyle = "black"; ctx.font = "16px sans-serif"; ctx.fillText("Draft", 230, 160);
    return canvas.toDataURL("image/jpeg");
  });
  await ask("drawing", { action: "excalidraw", marks: [{ kind: "box", label: "Draft", x: 344, y: 372, w: 312, h: 256 }] },
    { thumbnailDataUri: drawing }, words.computer.share_drawing);
  await page.getByText("Draw this in Excalidraw?", { exact: true }).waitFor();
  await box.getByRole("img", { name: /Preview of the shapes/ }).waitFor();
  assert.match(await box.innerText(), /Anyone with the room link/);
  assert.match(await box.innerText(), /Draft/);
  await shot(page,theme + "-drawing");
  await scroll();
  await page.locator('[data-choice="allow_once"]:enabled').waitFor();
  await close("drawing");
  await box.waitFor({ state: "detached" });

  await apply(state("waiting", "bad"));
  await ask("bad", { action: "vision" }, { thumbnailDataUri: "data:image/png;base64,AAAA" });
  await page.getByRole("alert").waitFor();
  await scroll();
  assert(await allow.isDisabled(), "broken image cannot be shared");
  await close("bad");
  await box.waitFor({ state: "detached" });
  await apply(state("verifying"));
  await strip.getByText("Checking the result").waitFor();
  await apply({ computer: { app: "TextEdit", background: false, phase: "verified", points: 16 } });
  await strip.getByText("Verified 16 pt").waitFor();
  await shot(page, `${theme}-verified`);
  assert.deepEqual(await stop.boundingBox(), position);
  // The recording controls, permission controls and both Stop buttons must fit at the same time.
  await page.setViewportSize({ width: 430, height: 480 });
  await apply({ ...state("waiting", "photo"), menuBarHeight: 80,
    meeting: { state: "recording", service: "test", serviceName: "Sample call", startedAtMs: Date.now() } });
  const thumbnailDataUri = await page.evaluate(() => {
    const canvas = document.createElement("canvas");
    canvas.width = 720; canvas.height = 1280;
    const context = canvas.getContext("2d");
    context.fillStyle = "white"; context.fillRect(0, 0, canvas.width, canvas.height);
    context.fillStyle = "black"; context.font = "20px sans-serif"; context.fillText("Sample.rtf", 24, 42);
    return canvas.toDataURL("image/jpeg");
  });
  await ask("photo", { action: "vision", query: "Check the open sample." }, { thumbnailDataUri });
  await box.locator("img").waitFor();
  await ask("old", { action: "type", value: "STALE" });
  await close("bad"); // A stale timeout from an older approval must not clear this one.
  assert.doesNotMatch(await box.innerText(), /STALE/);
  await page.waitForFunction(() => !document.querySelector(".sz-island-body").getAnimations().length);
  const zoom = page.getByRole("button", { name: "Inspect picture at actual size" });
  const fit = page.getByRole("button", { name: "Fit picture" });
  const frame = box.locator(".sz-window-frame");
  const beforeZoom = await stop.boundingBox();
  assert(await allow.isDisabled(), "approval waits until the entire request is reviewed");
  await zoom.click();
  await fit.waitFor();
  await fit.getByText("Scroll to pan", { exact: true }).waitFor();
  assert.equal(await fit.getAttribute("aria-description"), "Scroll to pan");
  await shot(page, `${theme}-zoomed`);
  assert(await frame.evaluate(node => {
    const picture = node.querySelector("img");
    return picture.width === picture.naturalWidth && picture.height === picture.naturalHeight
      && node.scrollHeight > node.clientHeight && node.scrollWidth > node.clientWidth;
  }));
  const top = await frame.evaluate(node => node.scrollTop);
  await fit.press("ArrowDown");
  assert(await frame.evaluate(node => node.scrollTop) > top);
  assert.deepEqual(await stop.boundingBox(), beforeZoom);
  await fit.press("Space");
  await zoom.waitFor();
  assert(await frame.evaluate(node => node.scrollHeight === node.clientHeight));
  assert(await page.locator(".sz-computer").evaluate(node => {
    const prompt = node.querySelector(".sz-computer-content");
    const buttons = [...node.querySelectorAll("button")].filter(button => !button.closest(".sz-approval-content"));
    return node.querySelector(".sz-meeting-strip button") && prompt.scrollHeight <= prompt.clientHeight + 1
      && buttons.every(button => {
        const rect = button.getBoundingClientRect();
        return rect.left >= 0 && rect.right <= innerWidth && rect.top >= 0 && rect.bottom <= innerHeight;
      });
  }));
  await scroll();
  await page.locator('[data-choice="allow_once"]:enabled').waitFor();
  await stop.hover();
  await page.mouse.down();
  assert(await last("computer_stop"));
  await box.waitFor({ state: "detached" });
  await page.mouse.up();
  await ask("photo", { action: "vision" }, { thumbnailDataUri });
  await page.waitForFunction(() => window.__sim.calls.some(call => call.command === "computer_stop"));
  assert.equal(await box.count(), 0, "Stop blocks delayed approvals even before native closes the card");
  await close("photo");
  await apply({});
  await stop.waitFor({ state: "detached" });
  assert.deepEqual(await page.evaluate(() => window.__sim.resizeErrors), []);
  await page.close();
}

try {
  await dictation();
  await deferredDictation();
  await delayedDictationChecks();
  await skippedAccessibility();
  await onboardingAssistant();
  await settings();
  await island("light", 0);
  await island("dark", 32);
  assert.deepEqual(errors, []);
} finally {
  await browser.close();
}
