// Development only: the microphone monitor, for onboarding's microphone step and Settings › Dictation. Shapes must
// match WebCoordinator.swift (start_mic_monitor → amplitude-update 0…100 at 20 Hz). Onboarding's other commands have
// their owners: permissions and the profile in app.js, the speech model and keys in settings.js.
(() => {
  const windows = new URLSearchParams(location.search).get("platform") === "windows";
  const mock = window.__mock;
  const state = mock.state;
  let monitor = 0;
  const stopMonitor = () => { clearInterval(monitor); monitor = 0; mock.emit("amplitude-update", 0); };

  mock.register({
    // get_microphone_list is settings.js's (the system input first, ?mic=bluetooth).
    // Real levels in the app; here a voice-like signal so the page can be checked without a microphone.
    start_mic_monitor: () => {
      if (!state.permissions.microphone) throw { message: windows ? "Allow microphone access in Windows Settings › Privacy & security › Microphone, then try again." : "Allow microphone access in System Settings → Privacy & Security → Microphone, then try again." };
      stopMonitor();
      const started = performance.now();
      monitor = setInterval(() => {
        const t = (performance.now() - started) / 1000;
        const syllables = Math.max(0, Math.sin(t * 7.1) * Math.sin(t * 2.3 + 1)) ;
        const phrase = (Math.sin(t * 0.9) + 1) / 2;
        mock.emit("amplitude-update", Math.min(100, 4 + syllables * phrase * 70 + Math.random() * 8));
      }, 50);
      return null;
    },
    stop_mic_monitor: () => { stopMonitor(); return null; },
  });
})();
