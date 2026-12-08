// The bridge between Sayzen's web pages and its native engine. The app injects this script into every page
// before anything else runs, prefixed with window.__SAYZEN_SURFACE__ (the window's name).
//   window.sayzen.invoke(command, args) -> Promise   asks the engine to do something
//   window.sayzen.listen(event, handler) -> stop()   receives events the engine sends to this window
// The engine answers through __sayzenResolve / __sayzenReject and sends events through __sayzenEmit.
(() => {
  "use strict";
  if (window.sayzen) return;

  const pending = new Map();
  const listeners = new Map();
  let nextRequest = 1;
  const failure = (message, code = "unavailable") => ({ kind: "system", code, message, retryable: false });

  window.__sayzenResolve = (id, value) => {
    const request = pending.get(Number(id));
    if (!request) return;
    pending.delete(Number(id));
    clearTimeout(request.timeout);
    request.resolve(value);
  };
  window.__sayzenReject = (id, error) => {
    const request = pending.get(Number(id));
    if (!request) return;
    pending.delete(Number(id));
    clearTimeout(request.timeout);
    request.reject(error || failure("The request could not finish."));
  };
  window.__sayzenEmit = (event, payload) => {
    for (const handler of [...(listeners.get(event) || [])]) {
      try { handler(payload); } catch (error) { console.error(error); }
    }
  };

  function invoke(command, args = {}) {
    return new Promise((resolve, reject) => {
      // macOS: WebKit's message handler. Windows: WebView2's, through wry's window.ipc, which takes a string.
      const webkit = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.sayzen;
      const handler = webkit || (window.ipc && { postMessage: message => window.ipc.postMessage(JSON.stringify(message)) });
      if (!handler) { reject(failure("Sayzen's engine is not available.")); return; }
      const id = nextRequest++;
      // A connection's or the account's sign-in waits for the person in their browser (OAuth.swift allows 5 minutes):
      // its answer is awaited a little longer than that, so Cancel and the result still reach the page.
      const limit = command === "connect" || command === "connect_by_address" || command === "account_sign_in" ? 330000 : 120000;
      const timeout = setTimeout(() => {
        pending.delete(id);
        reject(failure("The request timed out. Try again.", "timeout"));
      }, limit);
      pending.set(id, { resolve, reject, timeout });
      try { handler.postMessage({ id, command, args: args || {} }); }
      catch (_) {
        pending.delete(id);
        clearTimeout(timeout);
        reject(failure("The request could not be delivered."));
      }
    });
  }

  function listen(event, handler) {
    if (!listeners.has(event)) listeners.set(event, new Set());
    listeners.get(event).add(handler);
    return () => listeners.get(event)?.delete(handler);
  }

  // "macos" or "windows": which engine is answering ("browser" in the dev mock without either). Read when asked,
  // because WebView2's window.ipc may be installed after this script runs.
  const platform = () => window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.sayzen
    ? "macos" : window.ipc ? "windows" : "browser";
  window.sayzen = Object.freeze({ invoke, listen, surface: window.__SAYZEN_SURFACE__ || "main", get platform() { return platform(); } });

  // Pages load only bundled files. Provider requests and downloads belong to the engine, never the web view.
  const local = input => {
    try {
      const url = new URL(typeof input === "string" ? input : input.url, location.href);
      return url.protocol === "data:" || url.protocol === "blob:" || (url.protocol === location.protocol && url.host === location.host);
    } catch (_) { return false; }
  };
  if (!window.__SAYZEN_ALLOW_NETWORK__) {
    const fetch = window.fetch && window.fetch.bind(window);
    if (fetch) window.fetch = (input, options) => local(input) ? fetch(input, options) : Promise.reject(new TypeError("Web requests are disabled."));
    window.WebSocket = class { constructor() { throw new TypeError("WebSocket is disabled."); } };
    window.EventSource = class { constructor() { throw new TypeError("EventSource is disabled."); } };
  }

  window.addEventListener("pagehide", () => {
    for (const request of pending.values()) {
      clearTimeout(request.timeout);
      request.reject(failure("The window closed.", "cancelled"));
    }
    pending.clear();
  });
})();
