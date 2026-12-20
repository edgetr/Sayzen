// What Sayzen does while it answers, shown above the answer: a line per tool call, an arc turning beside the running
// one and closing into a check or a cross, and approvals that fold into their line once answered.
import { useEffect, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { reducedMotion } from "./stream";
import { namedHidden } from "./approvals";

/** One tool call of the current Commands turn. */
export type ToolCall = {
  id: string; serverId: string; toolName: string; title: string; args: Record<string, unknown>;
  status: "running" | "done" | "failed";
  /** Why it failed, from the tool's error, in place of its argument. */
  reason?: string;
  startedAt: number; endedAt?: number;
  /** The person's answer when the call asked first, and how the card looked when they pressed the key. */
  pressed?: Pressed;
};

type Rect = { x: number; y: number; w: number; h: number };
/** An approval just answered: the moment of the key, and the pressed button and value measured in their step. */
export type Pressed = {
  at: number; allow: boolean; choice: string;
  from: { button: Rect; value?: Rect; label: string; keyLabel?: string; primary: boolean; background: string; color: string; paddingLeft: string; fontSize: string } | null;
};

type T = (key: string, values?: Record<string, unknown>) => string;

/** The argument that says what a call is about: the command, the query, the address, the path. */
export function primaryArgument(args: Record<string, unknown>): string | undefined {
  const keys = ["command", "script", "query", "url", "path", "expression", "name", "timezone", "question"];
  const strings = Object.entries(args).filter(([key, value]) => !key.startsWith("_") && typeof value === "string" && value.trim());
  return keys.find(key => strings.some(([name]) => name === key)) ?? strings[0]?.[0];
}

function detailOf(args: Record<string, unknown>): string {
  // An agent task is named by its title, or the project it's about.
  if (typeof args.op === "string" && (typeof args.title === "string" || typeof args.project === "string")) return String(args.title ?? args.project).trim();
  if (Array.isArray(args.timezones)) return args.timezones.filter(zone => typeof zone === "string").join(", ");
  const key = primaryArgument(args);
  return key ? String(args[key]).replace(/\s+/g, " ").trim() : "";
}

/** Sayzen's own tools speak in their own words; anything else (an MCP server's tool) by its title. */
function wordsKey(call: Pick<ToolCall, "serverId" | "toolName" | "args">): string | null {
  const action = typeof call.args.action === "string" ? call.args.action : "";
  // Google's connections are Sayzen's own tools too; their server is "gmail", or "gmail-2" beside a server of the
  // person's own with that name.
  const server = call.serverId.replace(/^(gmail|google-calendar|google-drive)-\d+$/, "$1");
  switch (`${server}/${call.toolName}`) {
    case "web/web_search": return "web_search";
    case "web/deep_research": return "deep_research";
    case "web/fetch_url": return "fetch_url";
    case "web/youtube_summary": return "youtube_summary";
    case "sayzen/search_docs": return "search_docs";
    case "sayzen/search_history": return "search_history";
    case "sayzen/analyze_image": return "analyze_image";
    case "sayzen/computer": return "computer";
    case "sayzen/notes_search": return "notes_search";
    case "sayzen/notes_read": return "notes_read";
    case "sayzen/notes_create": return "notes_create";
    case "sayzen/notes_append": return "notes_append";
    case "sayzen/notes_edit": return "notes_edit";
    case "system/clipboard_history": return "clipboard_history";
    case "system/find_read_open": return ["find", "read", "open"].includes(action) ? `files_${action}` : null;
    case "system/utilities": return ["calculate", "date_time", "list_apps", "open_app"].includes(action) ? `utilities_${action}` : null;
    case "sayzen/agent_task": return ["start", "reply", "status", "list", "stop", "discard"].includes(String(call.args.op)) ? `agent_${call.args.op === "list" ? "status" : call.args.op}` : null;
    case "system/run_command": return "run_command";
    case "system/run_script": return "run_script";
    case "system/calendar": return "calendar";
    case "system/reminders": return "reminders";
    case "system/mail": return "mail";
    case "system/shortcuts": return action === "list" ? "shortcuts_list" : "shortcuts_run";
    case "gmail/search_mail": return "gmail_search";
    case "gmail/read_mail": return "gmail_read";
    case "gmail/create_draft": return "gmail_draft";
    case "google-calendar/list_events": return "google_calendar_list";
    case "google-calendar/create_event": return "google_calendar_add";
    case "google-drive/search_files": return "drive_search";
    case "google-drive/read_file": return "drive_read";
    default: return null;
  }
}

/** A tool's name in the person's language, for an approval or History: Sayzen's own tools have names of their own
    (tool_names in overlay.json); anything else keeps the name it came with. */
export function toolName(serverId: string, tool: string, fallback: string, t: T, args: Record<string, unknown> = {}) {
  const key = wordsKey({ serverId, toolName: tool, args });
  return key ? t(`tool_names.${key}`, { defaultValue: fallback }) : fallback;
}

/** The line's words: what it is doing, what it did, and what it says when it failed or was denied. */
export function toolWords(call: ToolCall, t: T) {
  const key = wordsKey(call);
  const word = (state: "now" | "done" | "failed") => key ? t(`tools.${key}.${state}`) : t(`tools.other.${state}`, { tool: call.title || call.toolName });
  const denied = call.pressed && !call.pressed.allow;
  const state = denied || call.status === "failed" ? "failed" : call.status === "done" ? "done" : "running";
  const then = denied ? t("decided.denied") : word(call.status === "failed" ? "failed" : "done");
  return { now: word("now"), then, state, label: state === "running" ? word("now") : then, detail: key === "computer" ? "" : namedHidden(detailOf(call.args)) };
}

const turn = (
  <svg className="sz-turn" viewBox="0 0 16 16" aria-hidden="true">
    <circle className="arc" cx="8" cy="8" r="5.5" /><path className="check" d="M4.3 8.4l2.4 2.4 5-5.2" />
    <path className="cross" d="M5.4 5.4l5.2 5.2" /><path className="cross" d="M10.6 5.4l-5.2 5.2" />
  </svg>
);

/** A tool call's line: the arc and its shimmering present tense while it runs, then the past tense and a check. */
export function ToolLine({ call, t }: { call: ToolCall; t: T }) {
  const words = toolWords(call, t);
  const now = performance.now();
  const enter = now - call.startedAt < 240;
  const reason = words.state === "failed" && !call.pressed ? call.reason : undefined;
  const why = !!reason && !!call.endedAt && now - call.endedAt < 400;
  const detail = reason || words.detail;
  return (
    <div className={`sz-tool ${words.state}${enter ? " enter" : ""}`}>
      {turn}
      <span className="sz-tool-label">
        <span className={`now${words.state === "running" ? " sz-shimmer" : ""}`}>{words.now}</span>
        <span className="then">{words.then}</span>
      </span>
      {detail && <span key={reason ? "why" : "what"} className={`sz-tool-detail${why ? " why" : ""}`} title={detail}>{detail}</span>}
    </div>
  );
}

/** An agent's request once answered: "Ran npm test", "Denied rm -rf build". */
export function Row({ verb, detail }: { verb: string; detail?: string }) {
  const shown = detail && namedHidden(detail);
  return <div className="sz-row"><span className="verb">{verb}</span>{shown && <span className="sz-tool-detail" title={shown}>{shown}</span>}</div>;
}

/** Measures the pressed button and the value it allows, in their step, at the moment of the key. */
export function measurePress(choice: string): Pressed["from"] {
  const step = document.querySelector<HTMLElement>(".sz-step.asking");
  const button = step?.querySelector<HTMLElement>(`[data-choice="${choice}"]`);
  if (!step || !button) return null;
  const origin = step.getBoundingClientRect();
  const rect = (element: Element): Rect => { const r = element.getBoundingClientRect(); return { x: r.left - origin.left, y: r.top - origin.top, w: r.width, h: r.height }; };
  const value = step.querySelector(".sz-val");
  const style = getComputedStyle(button);
  return {
    button: rect(button), value: value ? rect(value) : undefined, primary: button.classList.contains("primary"),
    label: [...button.childNodes].filter(node => node.nodeName !== "KBD").map(node => node.textContent).join("").trim(),
    keyLabel: button.querySelector("kbd")?.textContent ?? undefined,
    background: style.backgroundColor, color: style.color, paddingLeft: style.paddingLeft, fontSize: style.fontSize,
  };
}

/** The colour a text is drawn in; a shimmering label is transparent itself, so its line's colour. */
function inkOf(element: Element) {
  for (let node: Element | null = element; node; node = node.parentElement) {
    const color = getComputedStyle(node).color;
    if (!/^rgba\(.*,\s*0\)$|^transparent$/.test(color)) return color;
  }
  return "currentColor";
}

const STANDARD = "cubic-bezier(0.4, 0, 0.2, 1)";
const IN_OUT = "cubic-bezier(0.65, 0, 0.35, 1)";
/** The pressed button flashes for this long before the card gives way; the fold then takes FOLD_MS. */
const PRESS_MS = 100;
const FOLD_MS = 500;
/** While a card folds, the step eases its own height down to the row's, and the island follows it frame by frame. */
export const FOLD_EASE = { duration: 0, easing: "linear" };
export const decisionMs = PRESS_MS + FOLD_MS;

/**
 * One step of the log: a card asking for approval, or the line it folds into. Once answered, the pressed button
 * flashes (100 ms), then lifts out of the card and travels to the start of the line, losing its fill and its key
 * as its label turns into the line's verb, while the value slides out of the card's box into the line (400 ms).
 */
export function Step({ asking, card, row, rowLabel, pressed }: {
  asking: boolean; card: (pressed?: string) => ReactNode; row: ReactNode; rowLabel: string; pressed?: Pressed;
}) {
  const reduced = reducedMotion();
  const age = pressed ? performance.now() - pressed.at : Infinity;
  const phase = asking ? "ask" : reduced || !pressed?.from ? "rest" : age < PRESS_MS ? "press" : age < PRESS_MS + FOLD_MS ? "fold" : "rest";
  const [, setTick] = useState(0);
  useEffect(() => {
    if (phase !== "press" && phase !== "fold") return;
    const timer = setTimeout(() => setTick(value => value + 1), (phase === "press" ? PRESS_MS : PRESS_MS + FOLD_MS) - age);
    return () => clearTimeout(timer);
  }, [phase, age]);

  const step = useRef<HTMLDivElement>(null);
  const cardBox = useRef<HTMLDivElement>(null);
  const ghost = useRef<HTMLSpanElement>(null);
  useLayoutEffect(() => {
    const element = step.current, from = pressed?.from;
    if (phase !== "fold" || !element || !from) return;
    // Late (a re-render or remount mid-fold): start every animation where it would be by now.
    const delay = -Math.max(0, performance.now() - pressed.at - PRESS_MS);
    const origin = element.getBoundingClientRect();
    const rect = (target: Element) => { const r = target.getBoundingClientRect(); return { x: r.left - origin.left, y: r.top - origin.top, w: r.width, h: r.height }; };
    const run = (target: Element | null | undefined, frames: Keyframe[], duration: number, easing = STANDARD, extra = 0, fill: FillMode = "both") =>
      target?.animate(frames, { duration, easing, delay: delay + extra, fill });
    const box = cardBox.current;
    box?.querySelectorAll<HTMLElement>(`[data-choice="${pressed.choice}"], .sz-val`).forEach(part => { part.style.visibility = "hidden"; });
    run(box, [{ opacity: 1 }, { opacity: 0 }], 140);
    // The step keeps the card's height and eases down to the row's, so nothing in flight is clipped (the answer
    // scrolls, so it clips what overflows it) and the island shrinks with it.
    if (box) run(element, [{ height: `${box.offsetHeight}px` }, { height: `${element.offsetHeight}px` }], 420, IN_OUT, 0, "backwards");
    const verb = element.querySelector(".sz-row .verb, .sz-tool.running .now, .sz-tool:not(.running) .then");
    const detail = element.querySelector(".sz-row .sz-tool-detail, .sz-tool .sz-tool-detail");
    if (detail && from.value) {
      const to = rect(detail);
      run(detail, [{ transform: `translate(${from.value.x - to.x}px, ${from.value.y - to.y}px)` }, { transform: "none" }], 400, IN_OUT);
    }
    const flying = ghost.current;
    if (!verb || !flying) return;
    const to = rect(verb);
    const ink = inkOf(verb), size = getComputedStyle(verb).fontSize;
    // The line's own verb shows once the button has landed on it.
    run(verb, [{ opacity: 0 }, { opacity: 0 }], 400, "linear", 0, "backwards");
    const travel = run(flying, [
      { left: `${from.button.x}px`, top: `${from.button.y}px`, width: `${from.button.w}px`, height: `${from.button.h}px`, color: from.color, paddingLeft: from.paddingLeft, fontSize: from.fontSize },
      { left: `${to.x}px`, top: `${to.y}px`, width: `${to.w}px`, height: `${to.h}px`, color: ink, paddingLeft: "0px", fontSize: size },
    ], 400, IN_OUT);
    run(flying, [{ backgroundColor: from.background }, { backgroundColor: "transparent" }], 300, STANDARD, 20);
    const key = flying.querySelector("kbd");
    if (key) {
      const width = `${key.getBoundingClientRect().width}px`;
      run(key, [{ opacity: 1, width, minWidth: width, marginRight: "8px", paddingLeft: "5px", paddingRight: "5px" },
        { opacity: 0, width: "0px", minWidth: "0px", marginRight: "0px", paddingLeft: "0px", paddingRight: "0px" }], 200);
    }
    const [before, after] = flying.querySelectorAll(".sz-ghost-label > span");
    run(before, [{ opacity: 1 }, { opacity: 0 }], 180, STANDARD, 40);
    run(after, [{ opacity: 0 }, { opacity: 1 }], 200, STANDARD, 160);
    if (travel) travel.onfinish = () => { flying.style.visibility = "hidden"; };
  }, [phase]);

  const from = pressed?.from;
  const choice = phase === "press" || phase === "fold" ? pressed?.choice : undefined;
  return (
    <div className={`sz-step${phase === "ask" || phase === "press" ? " asking" : ""}`} ref={step}>
      {phase !== "ask" && phase !== "press" && <div key="row">{row}</div>}
      {phase !== "rest" && <div key="card" ref={cardBox} className={phase === "fold" ? "out" : undefined}>{card(choice)}</div>}
      {phase === "fold" && from && (
        <span key="ghost" ref={ghost} className={`sz-button sz-ghost${from.primary ? " primary" : ""}`}
          style={{ left: from.button.x, top: from.button.y, width: from.button.w, height: from.button.h }} aria-hidden="true">
          {from.keyLabel && <kbd>{from.keyLabel}</kbd>}
          <span className="sz-ghost-label"><span>{from.label}</span><span>{rowLabel}</span></span>
        </span>
      )}
    </div>
  );
}
