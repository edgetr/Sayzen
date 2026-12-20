// The voice overlays' connection to the engine. Native pushes state snapshots through
// window.SayzenOverlayAdapter.apply(...) and calls leave/suspendForNotice/endNotice on it;
// tool, approval, agent and notice events arrive through the regular event bridge.
import { voiceLevel } from "@/lib/voiceLevel";
import { useSyncExternalStore } from "react";
import { invoke } from "@/lib/bridge";
import { applyGlassLook } from "@/lib/glass";

export type Phase = "idle" | "preparing" | "listening" | "transcribing" | "thinking" | "answer" | "error";
export type AgentSummary = { taskId: string; agent: string; agentName: string; title: string; project: string; startedAtMs?: number; iconUrl?: string;
  /** T3 Code is waiting for the person in T3 Code (a permission or a question), where it is answered. */
  waitingInApp?: boolean;
  /** False when Sayzen can't stop the task (a T3 Code thread): it is opened instead. */
  canStop?: boolean;
  /** The agent's own step list, reduced to the step it is on out of how many. */
  progress?: { current: number; done: number; total: number } | null;
  billing?: Billing | null };
/** Subscription windows used (percent), or what an API run cost. */
export type Billing = { kind: "subscription"; fiveHour?: number; weekly?: number } | { kind: "api"; costUsd: number };
/** A request from a running agent that waits for the person. */
export type AgentPermission = { id: string; taskId: string; agent: string; agentName: string; kind: "command" | "edit" | "tool"; detail: string; reason: string; tool: string; allowsAlways: boolean; project: string; startedAtMs?: number; waiting: number;
  /** Files a link sends elsewhere, with where each really writes. */
  throughLinks?: { path: string; target: string }[] };

/** One tool a conversation turn is using, named as the island words it (AssistantConversation.snapshot). */
export type ConversationStep = { id: string; name: string; serverId?: string; toolName?: string; title?: string; arguments?: Record<string, unknown>; status: string };
/** A hands-free conversation: what it heard, what it's doing and its latest reply. */
export type Conversation = {
  id: string;
  phase: "listening" | "paused" | "finishing" | "ended";
  speaking: boolean;
  thinking: boolean;
  heard: { id: string; text: string; pending: boolean }[];
  steps: ConversationStep[];
  reply: string;
  error: string | null;
  /** microphone, not_heard or missing_key: worded by the island; otherwise `error` is shown as it is. */
  errorCode?: string | null;
  levels: number[];
};
export type AssistantTask = { id: string; number: number; title: string; status: string; reply: string; agentTaskId?: string | null };
export type Computer = {
  app: string;
  background: boolean;
  phase: "observing" | "waiting" | "guiding" | "acting" | "verifying" | "verified" | "looking";
  points?: number;
  requestId?: string;
};
export type ComputerPractice = { step: "show" | "change" | "correct"; shortcut: string };

export type Snapshot = {
  assistantTasks: AssistantTask[];
  mode: "command" | "dictation";
  phase: Phase;
  modelPreparing: boolean;
  recordingInIsland: boolean;
  voice: { turnId?: string; active?: boolean; capturing?: boolean; firstPCM?: boolean } | null;
  levels: number[];
  transcript: string;
  /** The words said so far while recording, from the live preview. */
  liveTranscript: string;
  answer: string;
  error: string;
  turnId: string;
  handoff: { op?: string; agent?: string; taskId?: string; refused?: string } | null;
  offersPaste: boolean;
  agentsWorking: AgentSummary[];
  theme: "light" | "dark";
  accent: string;
  /** Native Liquid Glass sits under the pill and the words; the page then draws no background of its own. */
  glass: boolean;
  /** Bumped by native whenever it cleared the glass; the page then reports its shapes again. */
  glassEpoch: number;
  /** The system's glass settings as the page's own glass follows them (lib/glass.ts), or null before native sends them. */
  glassLook: unknown;
  /** Settings › Appearance › "Words as you speak": the bubble above the pill. */
  liveWords: boolean;
  /** The recording keeps going without holding the key (hands-free), until the key is pressed again. */
  persistent: boolean;
  agentPermission: AgentPermission | null;
  /** The pointer rests on the minimised marker: show the working agents' cards. */
  agentsExpanded: boolean;
  /** A hands-free conversation on screen, or null. */
  conversation: Conversation | null;
  /** A live window operation. No captured content or control details in snapshots. */
  computer: Computer | null;
  computerPractice: ComputerPractice | null;
  /** A call offered, being recorded, or its note being written or ready (meeting.tsx), or null. */
  meeting: Meeting | null;
  /** Annotate recording, being written up, its result or send card, or why it failed (annotate.tsx), or null. */
  annotate: Annotate | null;
  /** Sayzen keeps the Mac awake while agents work. */
  awake: boolean;
  notchWidth: number;
  notchHeight: number;
  /** A screen without a notch (macOS 26): the island is Liquid Glass hanging below the menu bar, not black. */
  islandGlass: boolean;
  /** Bumped when native cleared the island's glass; the page reports the island's shape again. */
  islandGlassEpoch: number;
  /** The menu bar's height on the island's screen, in points: the glass island hangs below it. */
  menuBarHeight: number;
};

export const BARS = 12;
const phases = new Set<Phase>(["idle", "preparing", "listening", "transcribing", "thinking", "answer", "error"]);
const text = (value: unknown) => (typeof value === "string" ? value : "");

/** Bar levels, one per bar, on the same voice curve as every other meter: silence stays flat and the voice fills them. */
function levelsFrom(samples: number[], amplitude: number): number[] {
  const curve = voiceLevel;
  if (!samples.length) return Array(BARS).fill(curve(amplitude));
  return Array.from({ length: BARS }, (_, index) => {
    const start = Math.floor((index * samples.length) / BARS);
    const end = Math.max(start + 1, Math.floor(((index + 1) * samples.length) / BARS));
    let energy = 0, count = 0;
    for (let i = start; i < Math.min(end, samples.length); i++) { energy += samples[i] * samples[i]; count++; }
    return count ? curve(Math.sqrt(energy / count)) : 0;
  });
}

export function normalize(value: unknown): Snapshot {
  const source = (value && typeof value === "object" ? value : {}) as Record<string, unknown>;
  const waveform = Array.isArray(source.waveform) ? source.waveform.filter((v): v is number => typeof v === "number" && Number.isFinite(v)) : [];
  const amplitude = typeof source.amplitude === "number" && Number.isFinite(source.amplitude) ? source.amplitude : 0;
  const agents = Array.isArray(source.agentsWorking) ? source.agentsWorking : [];
  return {
    assistantTasks: Array.isArray(source.assistantTasks) ? source.assistantTasks.filter((item): item is AssistantTask => !!item && typeof item === "object" && typeof (item as AssistantTask).id === "string") : [],
    mode: source.mode === "command" ? "command" : "dictation",
    phase: phases.has(source.phase as Phase) ? (source.phase as Phase) : "idle",
    modelPreparing: source.modelPreparing === true,
    recordingInIsland: source.recordingInIsland === true,
    voice: source.voice && typeof source.voice === "object" ? (source.voice as Snapshot["voice"]) : null,
    levels: levelsFrom(waveform, amplitude),
    transcript: text(source.transcript),
    liveTranscript: text(source.liveTranscript),
    answer: text(source.answer),
    error: text(source.error),
    turnId: text(source.turnId),
    handoff: source.handoff && typeof source.handoff === "object" ? (source.handoff as Snapshot["handoff"]) : null,
    offersPaste: source.offersPaste === true,
    agentsWorking: agents.filter((a): a is AgentSummary => !!a && typeof a === "object" && typeof (a as AgentSummary).taskId === "string"),
    theme: source.theme === "light" ? "light" : "dark",
    agentsExpanded: source.agentsExpanded === true,
    agentPermission: source.agentPermission && typeof source.agentPermission === "object" && typeof (source.agentPermission as AgentPermission).id === "string" ? source.agentPermission as AgentPermission : null,
    accent: typeof source.accent === "string" && source.accent ? source.accent : "graphite",
    glass: source.glass === true,
    glassEpoch: typeof source.glassEpoch === "number" && Number.isFinite(source.glassEpoch) ? source.glassEpoch : 0,
    glassLook: source.glassLook && typeof source.glassLook === "object" ? source.glassLook : null,
    liveWords: source.liveWords !== false,
    persistent: source.persistent === true,
    conversation: conversationFrom(source.conversation),
    computer: computerFrom(source.computer),
    computerPractice: practiceFrom(source.computerPractice),
    meeting: meetingFrom(source.meeting),
    annotate: annotateFrom(source.annotate),
    awake: source.awake === true,
    notchWidth: typeof source.notchWidth === "number" ? source.notchWidth : 188,
    notchHeight: typeof source.notchHeight === "number" ? source.notchHeight : 0,
    islandGlass: source.islandGlass === true,
    islandGlassEpoch: typeof source.islandGlassEpoch === "number" && Number.isFinite(source.islandGlassEpoch) ? source.islandGlassEpoch : 0,
    menuBarHeight: typeof source.menuBarHeight === "number" && Number.isFinite(source.menuBarHeight) ? Math.min(80, Math.max(0, source.menuBarHeight)) : 0,
  };
}

function computerFrom(value: unknown): Computer | null {
  if (!value || typeof value !== "object") return null;
  const { app, phase, background, requestId, points } = value as Record<string, unknown>;
  if (typeof app !== "string" || typeof background !== "boolean") return null;
  switch (phase) {
    case "observing": case "waiting": case "guiding": case "acting": case "verifying": case "verified": case "looking":
      return { app, phase, background,
        points: phase === "verified" && typeof points === "number" && Number.isInteger(points) ? points : undefined,
        requestId: phase === "waiting" && typeof requestId === "string" ? requestId : undefined };
    default:
      return null;
  }
}

function practiceFrom(value: unknown): ComputerPractice | null {
  if (!value || typeof value !== "object") return null;
  const { step, shortcut } = value as Record<string, unknown>;
  if (step !== "show" && step !== "change" && step !== "correct") return null;
  return { step, shortcut: text(shortcut) };
}

const conversationPhases = new Set(["listening", "paused", "finishing", "ended"]);
function conversationFrom(value: unknown): Conversation | null {
  if (!value || typeof value !== "object") return null;
  const source = value as Record<string, unknown>;
  if (typeof source.id !== "string" || !conversationPhases.has(source.phase as string)) return null;
  const list = (items: unknown) => (Array.isArray(items) ? items.filter(item => !!item && typeof item === "object") : []);
  const meter = Array.isArray(source.levels) ? source.levels.filter((v): v is number => typeof v === "number" && Number.isFinite(v)) : [];
  return {
    id: source.id, phase: source.phase as Conversation["phase"], speaking: source.speaking === true, thinking: source.thinking === true,
    heard: list(source.heard).map(item => item as { id: string; text: string; pending: boolean }).filter(item => typeof item.id === "string"),
    steps: list(source.steps).map(item => item as ConversationStep).filter(step => typeof step.id === "string"),
    reply: text(source.reply), error: typeof source.error === "string" ? source.error : null,
    errorCode: typeof source.errorCode === "string" ? source.errorCode : null,
    // The meter's bars, spread over the island's own bar count.
    levels: meter.length ? Array.from({ length: BARS }, (_, index) => Math.max(0, Math.min(1, meter[Math.floor((index * meter.length) / BARS)] ?? 0))) : [],
  };
}

/** WebCoordinator.meetingSnapshot. */
export type Meeting = {
  state: "offer" | "recording" | "writing" | "done";
  service: string;
  serviceName: string;
  /** The app the call is in: the service's own, or the browser showing its site. */
  appName: string;
  site: boolean;
  /** The calendar event happening now, if Calendar access was given. */
  title?: string;
  startedAtMs?: number;
  /** Why the recording ended: stopped, call_ended, turned_off, failed. */
  endedBy?: string;
  noteId?: string;
  /** nothing_heard (no note was made), note_failed (Try again saves it), microphone, transcription_failed. */
  message?: string;
};

const meetingStates = new Set(["offer", "recording", "writing", "done"]);
function meetingFrom(value: unknown): Meeting | null {
  if (!value || typeof value !== "object") return null;
  const source = value as Record<string, unknown>;
  if (!meetingStates.has(source.state as string) || typeof source.service !== "string") return null;
  const text = (key: string) => (typeof source[key] === "string" && source[key] ? source[key] as string : undefined);
  const number = (key: string) => (typeof source[key] === "number" && Number.isFinite(source[key]) ? source[key] as number : undefined);
  return {
    state: source.state as Meeting["state"], service: source.service, serviceName: text("serviceName") ?? source.service,
    appName: text("appName") ?? text("serviceName") ?? source.service, site: source.site === true, title: text("title"),
    startedAtMs: number("startedAtMs"), endedBy: text("endedBy"), noteId: text("noteId"), message: text("message"),
  };
}

/** WebCoordinator.annotateSnapshot: what every snapshot carries. The frames come with `annotate_result`. */
export type Annotate = {
  state: "recording" | "processing" | "ready" | "confirm" | "failed";
  startedAtMs?: number;
  maxMs: number;
  /** Recording: the pen is down (the dictation key held, or Pen pressed). */
  pen: boolean;
  /** The keys that hold the pen, as the engine names them ("Fn"). */
  penKeys: string[];
  resultId?: string;
  frames?: number;
  durationMs?: number;
  /** screen_permission, screen_failed, nothing. */
  failure?: string;
  /** copied, saved, send_failed, save_failed. */
  message?: string;
  detail?: string;
  noteId?: string;
  /** Bumped when the result or its send card changed: fetched again. */
  revision: number;
};

const annotateStates = new Set(["recording", "processing", "ready", "confirm", "failed"]);
function annotateFrom(value: unknown): Annotate | null {
  if (!value || typeof value !== "object") return null;
  const source = value as Record<string, unknown>;
  if (!annotateStates.has(source.state as string)) return null;
  const text = (key: string) => (typeof source[key] === "string" && source[key] ? source[key] as string : undefined);
  const number = (key: string) => (typeof source[key] === "number" && Number.isFinite(source[key]) ? source[key] as number : undefined);
  return {
    state: source.state as Annotate["state"], startedAtMs: number("startedAtMs"), maxMs: number("maxMs") ?? 180_000,
    pen: source.pen === true,
    penKeys: Array.isArray(source.penKeys) ? source.penKeys.filter((key): key is string => typeof key === "string") : [],
    resultId: text("resultId"), frames: number("frames"), durationMs: number("durationMs"),
    failure: text("failure"), message: text("message"), detail: text("detail"), noteId: text("noteId"), revision: number("revision") ?? 0,
  };
}

/** Whether the microphone is capturing for this snapshot's turn. */
export function capturing(snapshot: Snapshot) {
  const voice = snapshot.voice;
  const active = !!voice && voice.turnId === snapshot.turnId && voice.active === true;
  return !snapshot.modelPreparing && (active ? voice!.capturing === true : !voice && snapshot.phase === "listening");
}

type Hooks = {
  /** Native wants the island gone: play the exit, then call done(). */
  leave?: (done: () => void) => void;
};

let snapshot = normalize({});
const listeners = new Set<() => void>();
const hooks: Hooks = {};

/** Paints the person's light/dark setting and accent onto the page. */
function paint(next: Snapshot) {
  const root = document.documentElement;
  if (root.dataset.theme !== next.theme) root.dataset.theme = next.theme;
  if (root.dataset.accent !== next.accent) root.dataset.accent = next.accent;
  const glass = next.glass ? "native" : "page";
  if (root.dataset.glass !== glass) root.dataset.glass = glass;
  if (next.glassLook) applyGlassLook(next.glassLook, root);
  // The island: black from the notch, or glass on a screen without one.
  const island = next.islandGlass ? "glass" : "notch";
  if (root.dataset.island !== island) root.dataset.island = island;
  root.style.setProperty("--menubar", `${next.menuBarHeight}px`);
}

export function setHooks(next: Hooks) { Object.assign(hooks, next); }

/** The latest snapshot, for event handlers that must know which turn an event belongs to. */
export function currentSnapshot(): Snapshot { return snapshot; }

export function useSnapshot(): Snapshot {
  return useSyncExternalStore(
    listener => { listeners.add(listener); return () => listeners.delete(listener); },
    () => snapshot,
  );
}

declare global {
  interface Window { SayzenOverlayAdapter?: unknown }
}

window.SayzenOverlayAdapter = Object.freeze({
  apply(value: unknown) {
    snapshot = normalize(value);
    paint(snapshot);
    listeners.forEach(listener => listener());
  },
  leave(id: unknown) {
    const leaveId = typeof id === "string" && id ? id : `leave-${Date.now()}`;
    const done = () => { invoke("command_island_left", { leaveId }).catch(() => {}); };
    if (hooks.leave) hooks.leave(done); else done();
    return leaveId;
  },
  // Native calls this as a fallback when the page never acknowledged; nothing local to do.
  handleInvoke() { return undefined; },
  suspendForNotice() { return true; },
  endNotice() { return true; },
});
