// Development only: a simulated engine for the voice overlay pages. It records every command the page
// sends and answers the few that return values. Scripts drive the page with window.__sim.
(() => {
  "use strict";
  const calls = [];
  const answers = { get_settings: { ui_language: "en" }, island_notice_ready: true, computer_stop: true,
    computer_practice_start: true, computer_practice_close: true,
    remove_agent_task_context: null, remove_agent_task_picture: null };
  window.__SAYZEN_ALLOW_NETWORK__ = true;
  window.webkit = { messageHandlers: { sayzen: {
    postMessage({ id, command, args }) {
      calls.push({ command, args, at: Math.round(performance.now()) });
      setTimeout(() => window.__sayzenResolve?.(id, command in answers ? answers[command] : null), 0);
    },
  } } };
  window.__sim = {
    calls,
    apply(snapshot) { window.SayzenOverlayAdapter?.apply(snapshot); },
    emit(event, payload) { window.__sayzenEmit?.(event, payload); },
    leave(id) { return window.SayzenOverlayAdapter?.leave(id); },
    /** What a command answers from now on (an annotation's result, say). */
    answer(command, value) { answers[command] = value; },
  };
})();
