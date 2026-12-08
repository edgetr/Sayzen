// Development only: simulated engine commands for Settings › Annotate and an annotation's note. Shapes must match
// WebCoordinator+Annotate.swift (annotateStatus, annotateNoteFrames) and AnnotateSession.swift (the snapshot's
// `annotate`): annotate_status, annotate_start, annotate_stop, annotate_discard, annotate_note_frames; event
// annotate-changed. The island's bar, result and send card are played by dev/displays.html?annotate=… instead.
// ?annotate=recording: Annotate is recording (Settings › Annotate shows Stop and Discard). ?annotate=off: turned off.
// ?annotate=noscreen: Screen Recording isn't allowed yet. ?screen=notes/n-annotation: an annotation saved to Notes.
(() => {
  const params = new URLSearchParams(location.search);
  const mode = params.get("annotate") ?? "";
  const mock = window.__mock;
  const state = mock.state;
  let live = mode === "recording" ? { state: "recording", startedAtMs: Date.now() - 42_000, maxMs: 180_000, pen: false, strokes: 2, penKeys: ["Fn"], revision: 0 } : null;

  const status = () => ({
    enabled: state.settings.annotate_enabled !== false, max_seconds: state.settings.annotate_max_seconds ?? 180, choices: [60, 120, 180, 300],
    screen_recording: mode !== "noscreen", annotate: live,
  });
  const changed = () => mock.emit("annotate-changed", status());
  state.annotateChanged = changed;

  /** A frame of the saved annotation: a window with a button, and the mark drawn around it. */
  const frame = (variant, width) => {
    const canvas = document.createElement("canvas"); canvas.width = width; canvas.height = Math.round(width * 0.625);
    const g = canvas.getContext("2d"), k = width / 480;
    g.scale(k, k);
    g.fillStyle = "#e9ecf3"; g.fillRect(0, 0, 480, 300);
    g.fillStyle = "#ffffff"; g.fillRect(40, 30, 400, 240);
    g.fillStyle = "#dfe3ec"; g.fillRect(40, 30, 400, 26);
    g.fillStyle = "#c9cfdc"; for (let i = 0; i < 5; i++) g.fillRect(64, 80 + i * 22, 220 - i * 18, 9);
    g.fillStyle = variant === 2 ? "#d6534a" : "#2f6fde"; g.beginPath(); g.roundRect(300, 200 - variant * 40, 110, 32, 10); g.fill();
    g.strokeStyle = "#8b80f9"; g.lineWidth = 5; g.lineCap = "round";
    g.beginPath(); g.ellipse(355, 216 - variant * 40, 76, 30, 0, 0, Math.PI * 2); g.stroke();
    return canvas.toDataURL("image/jpeg", 0.8);
  };

  mock.register({
    annotate_status: () => status(),
    annotate_start: () => {
      if (state.settings.annotate_enabled === false) throw { message: "Turn Annotate on first." };
      if (!live) { live = { state: "recording", startedAtMs: Date.now(), maxMs: (state.settings.annotate_max_seconds ?? 180) * 1000, pen: false, strokes: 0, penKeys: ["Fn"], revision: 0 }; changed(); }
      return status();
    },
    annotate_stop: () => {
      if (live?.state !== "recording") return null;
      live = { state: "processing", maxMs: live.maxMs, revision: 0 }; changed();
      setTimeout(() => { live = { state: "ready", resultId: "a1", frames: 3, durationMs: 21_400, maxMs: 180_000, revision: 1 }; changed(); }, 1500);
      return null;
    },
    annotate_discard: () => { live = null; changed(); return null; },
    annotate_note_frames: ({ id }) => {
      if (id !== "n-annotation") return [];
      return [[6_100, "ink", 0], [12_400, "pause", 1], [17_300, "ink", 2]].map(([timeMs, reason, variant], index) => ({
        id: `f${index + 1}`, timeMs, reason, thumbnail: frame(variant, 360), image: frame(variant, 1200),
      }));
    },
  });
})();
