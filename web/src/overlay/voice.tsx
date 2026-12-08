// The speaking pill at the bottom of the screen (native window "overlay", 148×52 points). It shows no words of
// Sayzen's own, only the person's, so it loads no translations.
import { StrictMode, useEffect, useRef } from "react";
import { createRoot } from "react-dom/client";
import "./overlay.css";
import { invoke } from "@/lib/bridge";
import { Pill, Said } from "./pill";
import { MOVED_EVENT, WRAP_SWEEP_MS } from "./motion";
import { capturing, useSnapshot, type Snapshot } from "./native";

function pillState(snapshot: Snapshot): "recording" | "processing" | "idle" {
  const recording = capturing(snapshot);
  const voice = snapshot.voice;
  const active = !!voice && voice.turnId === snapshot.turnId && voice.active === true;
  const processing = !snapshot.modelPreparing && !recording &&
    (active ? snapshot.phase === "transcribing" || (snapshot.mode === "dictation" && snapshot.phase === "thinking") : !voice && snapshot.phase === "transcribing");
  // Commands record here only for a fresh question; follow-ups and processing belong to the island.
  if (snapshot.mode === "command" && (snapshot.recordingInIsland || processing)) return "idle";
  return recording ? "recording" : processing ? "processing" : "idle";
}

/**
 * Tells native where the pill and the words are, so the Liquid Glass under them follows. It measures every frame
 * while anything moves and rests once a few frames pass unchanged; a change of `wake` (the pill's state, the words) or
 * a new epoch wakes it.
 */
function useGlass(enabled: boolean, epoch: number, wake: string) {
  const kick = useRef<() => void>(() => {});
  const generation = useRef(epoch);
  generation.current = epoch;
  useEffect(() => {
    if (!enabled) return;
    let frame = 0, still = 0, last = "";
    const round = (value: number) => Math.round(value * 2) / 2;
    const measure = (selector: string) => {
      const element = document.querySelector(selector);
      if (!element) return null;
      const box = element.getBoundingClientRect();
      const opacity = Math.round(Number(getComputedStyle(element).opacity) * 100) / 100;
      return { x: round(box.x), y: round(box.y), width: round(box.width), height: round(box.height), opacity };
    };
    /** Sends the shapes if they changed; says whether they did. */
    const report = () => {
      const shapes = { pill: measure(".sz-pill"), words: measure(".sz-said") };
      // Native forgets the shapes when the panel hides; a new epoch means report them again even if unchanged.
      const key = `${generation.current}:${JSON.stringify(shapes)}`;
      if (key === last) return false;
      last = key; invoke("voice_glass", shapes).catch(() => {});
      return true;
    };
    const tick = () => {
      if (report()) still = 0; else still++;
      frame = still < 20 ? requestAnimationFrame(tick) : 0;
    };
    kick.current = () => { still = 0; if (!frame) frame = requestAnimationFrame(tick); };
    // The words' motion places them from its own frame callback, which may run after this one; measuring as soon as
    // it has keeps the words' glass and the pill's from the same frame, so they meet exactly.
    const moved = () => { report(); kick.current(); };
    document.addEventListener(MOVED_EVENT, moved);
    kick.current();
    return () => { cancelAnimationFrame(frame); document.removeEventListener(MOVED_EVENT, moved); kick.current = () => {}; };
  }, [enabled]);
  useEffect(() => kick.current(), [wake, epoch]);
}

function Voice() {
  const snapshot = useSnapshot();
  const pill = useRef<HTMLDivElement>(null);
  useEffect(() => { invoke("mark_overlay_webview_ready").catch(() => {}); }, []);
  const state = pillState(snapshot);
  // Until the first audio arrives the bars rest, so silence never looks like speech.
  const warm = snapshot.voice?.firstPCM === true;
  // The bubble holds the sentence so far for as long as you speak; it shows as much as fits and lets the oldest
  // words slide away.
  const recording = state === "recording";
  // Settings › Appearance › "Words as you speak" can turn the bubble off; the pill alone then shows the voice.
  const words = recording && snapshot.liveWords ? snapshot.liveTranscript.split(/\s+/).filter(Boolean) : [];
  // When the words wrap down onto the pill, its bars light up as they land rather than at once. Decided when the
  // work begins and held until it ends, so the bars' timing never jumps.
  const busy = state === "processing";
  const flow = useRef({ recording: false, busy: false, spoke: false, sweep: 0 }).current;
  if (recording && !flow.recording) flow.spoke = false;
  if (recording && words.length > 0) flow.spoke = true;
  if (busy && !flow.busy) flow.sweep = flow.recording && flow.spoke ? WRAP_SWEEP_MS : 0;
  flow.recording = recording; flow.busy = busy;
  // Only what changes a shape wakes the glass: the voice's levels arrive many times a second and move nothing.
  const handsFree = recording && snapshot.persistent;
  useGlass(snapshot.glass, snapshot.glassEpoch, `${state}|${handsFree}|${snapshot.liveWords}|${words.join(" ")}`);
  return (
    <div className="sz-voice">
      <Said on={recording && snapshot.liveWords} words={words} into={pill} />
      <Pill ref={pill} on={state !== "idle"} busy={busy} sweep={flow.sweep} handsFree={handsFree} levels={recording && warm ? snapshot.levels : undefined} />
    </div>
  );
}

createRoot(document.getElementById("root")!).render(<StrictMode><Voice /></StrictMode>);
