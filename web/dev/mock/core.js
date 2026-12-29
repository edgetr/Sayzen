// Development only: a simulated Sayzen engine for building and checking the interface in a browser.
// It stands in for the native message handler, so the real bridge (public/sayzen-bridge.js) and the real
// pages run unchanged. Each area file (app.js, home.js, …) registers handlers that return the same shapes as
// the Swift engine (Sources/Sayzen): read the matching Swift `case "command":` before writing a handler.
(() => {
  "use strict";
  const handlers = {};
  // The native engine sends JSON, so the page always gets fresh objects; handing back shared state would hide changes from React.
  const copy = value => value === undefined ? null : JSON.parse(JSON.stringify(value));
  const calls = [];
  const mock = {
    state: {},
    calls,
    delay: 90,
    /** Registers command handlers: { name: (args, mock) => value | Promise<value> }. Throw { message } to reject.
     *  A command has one owner. A second handler replaces the first, and whatever relied on the first stops working
     *  without a sign, so it is said in the console. */
    register(map) {
      for (const name of Object.keys(map)) if (name in handlers) console.warn(`[dev engine] ${name} is simulated twice: the later handler replaces the earlier one. Give the command one owner.`);
      Object.assign(handlers, map);
    },
    /** Sends an event to the page, as the engine would. */
    emit(event, payload) { window.__sayzenEmit?.(event, copy(payload)); },
    /** Commands the page sent that no area handles yet. */
    unhandled: new Set(),
  };
  window.__mock = mock;
  window.__SAYZEN_SURFACE__ = window.__SAYZEN_SURFACE__ || "main";
  window.__SAYZEN_ALLOW_NETWORK__ = true; // Vite's hot reload uses a WebSocket.
  window.webkit = { messageHandlers: { sayzen: {
    postMessage({ id, command, args }) {
      calls.push({ command, args: command === "notes_copy_follow_ups" ? {} : args, at: Math.round(performance.now()) });
      setTimeout(async () => {
        const handler = handlers[command];
        if (!handler) {
          mock.unhandled.add(command);
          console.warn(`[dev engine] ${command} is not simulated`, args);
          window.__sayzenReject?.(id, { kind: "system", code: "not_simulated", message: `${command} is not simulated in the dev engine.`, retryable: false });
          return;
        }
        try { window.__sayzenResolve?.(id, copy(await handler(args || {}, mock))); }
        catch (error) {
          const value = error && typeof error === "object" && "message" in error ? error : { message: String(error) };
          // `detail`, like LocalCommandError.payload in AppBackend.swift: what a page needs to act on the failure.
          window.__sayzenReject?.(id, { kind: value.kind || "validation", code: value.code || "invalid", message: value.message, retryable: false, ...(value.detail ? { detail: copy(value.detail) } : {}) });
        }
      }, mock.delay);
    },
  } } };
})();
