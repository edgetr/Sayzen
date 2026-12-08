// Development only: lets the interface run in a normal browser against the real Sayzen engine.
// Build the app with SAYZEN_WITH_DEV_BRIDGE=1 scripts/build-app.sh, start it with SAYZEN_DEV_BRIDGE=1, then load
// the page from `npm run dev`: Vite passes along the address and token the app wrote for this session.
(() => {
  "use strict";
  const bridge = window.__SAYZEN_DEV_BRIDGE__ || "http://127.0.0.1:47800";
  const token = window.__SAYZEN_DEV_TOKEN__ || "";
  // Captured before sayzen-bridge.js replaces fetch/EventSource with blocked versions.
  const fetch = window.fetch.bind(window);
  const EventSource = window.EventSource;
  window.__SAYZEN_DEV_WEBSOCKET__ = window.WebSocket;

  const unreachable = {
    kind: "system", code: "dev_bridge_unreachable", retryable: true,
    message: "Sayzen's dev bridge is not running. Build with SAYZEN_WITH_DEV_BRIDGE=1 and start the app with SAYZEN_DEV_BRIDGE=1.",
  };
  window.webkit = window.webkit || {};
  window.webkit.messageHandlers = window.webkit.messageHandlers || {};
  // Every request and reply, for tooling that documents which commands a screen uses.
  const log = window.__SAYZEN_BRIDGE_LOG__ = [];
  window.webkit.messageHandlers.sayzen = {
    postMessage({ id, command, args }) {
      const entry = { command, args };
      log.push(entry);
      fetch(`${bridge}/invoke`, {
        method: "POST",
        headers: { "Content-Type": "application/json", "X-Sayzen-Token": token },
        body: JSON.stringify({ command, args }),
      })
        .then(response => response.json())
        .then(reply => {
          Object.assign(entry, reply);
          reply.ok ? window.__sayzenResolve?.(id, reply.result) : window.__sayzenReject?.(id, reply.error);
        })
        .catch(() => window.__sayzenReject?.(id, unreachable));
    },
  };

  const events = new EventSource(`${bridge}/events?token=${encodeURIComponent(token)}`);
  events.onmessage = message => {
    const { event, payload } = JSON.parse(message.data);
    log.push({ event, payload });
    window.__sayzenEmit?.(event, payload);
  };
})();
