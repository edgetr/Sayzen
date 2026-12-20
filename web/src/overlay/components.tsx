import { useEffect, useLayoutEffect, useRef, useState, type CSSProperties, type ReactNode } from "react";
import { Rich, RichBody } from "./markdown";
import { Bars } from "./pill";
import { reducedMotion, settledAt, type WordClock } from "./stream";

/** How long Sayzen thought before the first words: "Thought for 3s", in the order the language puts it. */
export type Thought = { parts: [string, string, string]; at: number };

/** A turn's answer, as it arrives. Kept by the island per turn, so a remount (after a picture card) carries on. */
export type TurnMemory = { turn: string; clock: WordClock; thinkingAt?: number; firstTextAt?: number };

/**
 * A Commands answer, as Markdown: a quiet "Thinking" line with light passing through it, rolling over into "Thought
 * for 3s" when the first words arrive; the log of tool calls and approvals; the words, let out one by one while
 * `streaming`; and once the last word has settled, the buttons. (A finished answer gets no sweep of light: WebKit
 * clips the sweep to the text of the block only, so bold words, list items and words still rising vanished until it
 * passed.)
 * The status line and the buttons stay at the top while a long answer scrolls under them, so Close is always in
 * reach; an approval waiting in the log (`asking`, its call's id) is scrolled into view.
 */
export function Answer({ text, streaming, status, working, thought, log, asking, error, complete, actions, memory }: {
  text: string; streaming?: boolean; status?: ReactNode; working?: boolean; thought?: Thought; log?: ReactNode; asking?: string | null; error?: string;
  complete: boolean; actions?: ReactNode; memory: TurnMemory;
}) {
  const now = performance.now();
  // The answer is ready 300 ms after its last word was let out. The words are given their moments as they render,
  // so this is decided after each render (before it is painted).
  const [ready, setReady] = useState(false);
  useLayoutEffect(() => {
    const wait = settledAt(memory.clock) + 20 - performance.now();
    setReady(complete && wait <= 0);
    if (!complete || wait <= 0) return;
    const timer = setTimeout(() => setReady(true), wait);
    return () => clearTimeout(timer);
  });
  // The part below the top line scrolls; it fades at the bottom while there is more below, and under the top line
  // once scrolled.
  const scroller = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const element = scroller.current;
    if (!element) return;
    const update = () => {
      element.classList.toggle("more", element.scrollTop + element.clientHeight < element.scrollHeight - 2);
      element.classList.toggle("above", element.scrollTop > 2);
    };
    update();
    const observer = new ResizeObserver(update);
    observer.observe(element);
    if (element.firstElementChild) observer.observe(element.firstElementChild);
    // Words rise into place as they are let out, overflowing for a moment without changing any size, so their
    // animations ending is checked too.
    const events = ["scroll", "animationend", "transitionend"] as const;
    events.forEach(name => element.addEventListener(name, update, { passive: true }));
    return () => { observer.disconnect(); events.forEach(name => element.removeEventListener(name, update)); };
  }, []);
  // A waiting approval is brought fully into view, after its card has come in.
  useEffect(() => {
    if (!asking) return;
    const reveal = () => {
      const box = scroller.current, step = box?.querySelector<HTMLElement>(".sz-step.asking");
      if (!box || !step) return;
      const outer = box.getBoundingClientRect(), inner = step.getBoundingClientRect();
      if (inner.bottom > outer.bottom) box.scrollTop += Math.min(inner.bottom - outer.bottom, inner.top - outer.top);
      else if (inner.top < outer.top) box.scrollTop -= outer.top - inner.top;
    };
    const frame = requestAnimationFrame(reveal), timer = setTimeout(reveal, 400);
    return () => { cancelAnimationFrame(frame); clearTimeout(timer); };
  }, [asking]);
  const rolling = thought && now - thought.at < 400;
  const line = !error && (text ? thought && (
    <div className="sz-thought">
      {rolling && <span key="thinking" className="sz-status leaving">{status}</span>}
      <span key="thought" className={`sz-status${rolling ? " arriving" : ""}`}>
        {[thought.parts[0], <span key="seconds" className="sz-seconds">{thought.parts[1]}</span>, thought.parts[2]].filter(Boolean).flatMap((part, index) => index ? [" ", part] : [part])}
      </span>
    </div>
  ) : status && !complete && <div className="sz-thought"><span key="thinking" className={`sz-status${working ? " sz-shimmer" : ""}`}>{status}</span></div>);
  // The buttons arrive once the last word has settled; the island eases to fit them.
  const buttons = ready && actions;
  return (
    <div className="sz-answer">
      {(line || buttons) && <div className="sz-answer-head">{line || <span />}{buttons && <div className="sz-actions arrive">{actions}</div>}</div>}
      <div className="sz-answer-scroll" ref={scroller}>
        <div>
          {log}
          {text ? <Rich className="sz-stream" text={text} streaming={streaming} clock={memory.clock} />
            : error ? <p className="sz-error">{error}</p> : null}
        </div>
      </div>
    </div>
  );
}

export function Listen({ levels, label }: { levels?: number[]; label: ReactNode }) {
  return (
    <div className="sz-listen">
      <Bars levels={levels} />
      <small>{label}</small>
    </div>
  );
}

const folder = <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12.414 5H21a1 1 0 0 1 1 1v14a1 1 0 0 1-1 1H3a1 1 0 0 1-1-1V4a1 1 0 0 1 1-1h7.414l2 2zM4 5v14h16V7h-8.414l-2-2H4z" /></svg>;

/** One line of small capitals above a card: who, where, with what. A project gets a folder glyph. */
export function Meta({ items }: { items: Array<ReactNode | { project: string } | false | undefined | null> }) {
  return (
    <div className="sz-meta">
      {items.filter(Boolean).map((item, index) => (
        <span key={index}>
          {item && typeof item === "object" && "project" in item ? <>{folder}<span className="sz-project">{item.project}</span></> : item as ReactNode}
        </span>
      ))}
    </div>
  );
}

/**
 * Agent handoffs, approvals and completion notices share one card layout: meta line, text, buttons. `body` is shown
 * as written (approvals show exactly what they allow); `text` is what an agent said, shown as Markdown.
 */
export function Card({ meta, corner, body, text, extra, actions, time, follow, inline }: {
  meta?: ReactNode; corner?: ReactNode; body?: ReactNode; text?: string; extra?: ReactNode; actions?: ReactNode;
  /** Bottom right: how long the task has run, or how long it took. */
  time?: ReactNode;
  /** Show the text first, then grow the island to fit the buttons. */
  follow?: boolean;
  /** Inside another view (an approval in the answer's log), without the card's own padding. */
  inline?: boolean;
}) {
  return (
    <div className={`sz-card${inline ? " inline" : ""}`}>
      {corner ? <div className="sz-card-head">{meta}{corner}</div> : meta}
      {text ? <RichBody className="sz-body" text={text} /> : body && <p className="sz-body">{body}</p>}
      {extra}
      {(actions || time) && <div className={`sz-actions${follow ? " unfold follow" : ""}`}>{actions}<span className="spacer" />{time}</div>}
    </div>
  );
}

/** A pill button with its keyboard shortcut in front, like "↵ Send". `primary` is the card's main action, in the
    flat accent; `danger` is a main action that removes something, in the error ink instead. `choice` names the
    answer it gives, and `pressed` flashes it once that answer is sent. `disabled` dims it until it can be used (an
    approval's Allow, until what it allows has been seen to its end). */
export function KeyButton({ primary, danger, keyLabel, onClick, choice, pressed, disabled, clickOnly, children }: {
  primary?: boolean; danger?: boolean; keyLabel?: string; onClick: () => void; choice?: string; pressed?: boolean; disabled?: boolean; clickOnly?: boolean; children: ReactNode;
}) {
  return (
    <button className={`sz-button${danger ? " danger" : primary ? " primary" : ""}${pressed ? " pressed" : ""}`} data-choice={choice} disabled={disabled} onClick={onClick}
      onKeyDown={clickOnly ? event => { if (event.key === "Enter" || event.key === " ") event.preventDefault(); } : undefined}>
      {keyLabel && <kbd>{keyLabel}</kbd>}{children}
    </button>
  );
}

/** A number that rolls like an odometer when it changes: the old value up and out, the new one up from below. */
export function Roll({ value }: { value: string }) {
  const last = useRef<{ value: string; from?: string; at: number }>({ value, at: 0 });
  if (last.current.value !== value) last.current = { value, from: last.current.value, at: performance.now() };
  const moving = last.current.from !== undefined && performance.now() - last.current.at < 360;
  return (
    <span className="sz-roll">
      <span key={`to:${value}`} className={`to${moving ? " moving" : ""}`}>{value}</span>
      {moving && <span key={`from:${last.current.from}`} className="from" aria-hidden="true">{last.current.from}</span>}
    </span>
  );
}

const terminal = <svg viewBox="0 0 22 22" aria-hidden="true"><path d="M5 7l4 4-4 4M11.5 15.5H17" /></svg>;

/** The agent's own app icon when its app is installed, otherwise a plain terminal glyph. */
export function AgentIcon({ src, label }: { src?: string; label: string }) {
  const [failed, setFailed] = useState(false);
  return src && !failed
    ? <img src={src} alt={label} title={label} onError={() => setFailed(true)} />
    : <span className="sz-glyph" title={label}>{terminal}</span>;
}

/** Minutes and seconds since `since` (epoch ms), ticking every second while shown. */
export function Elapsed({ since }: { since?: number }) {
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => { const timer = setInterval(() => setNow(Date.now()), 1000); return () => clearInterval(timer); }, []);
  return <span className="sz-elapsed">{formatDuration(since ? now - since : 0)}</span>;
}

export function formatDuration(ms: number) {
  const seconds = Math.max(0, Math.floor(ms / 1000));
  const hours = Math.floor(seconds / 3600), minutes = Math.floor((seconds % 3600) / 60), rest = seconds % 60;
  const pad = (value: number) => String(value).padStart(2, "0");
  return hours ? `${hours}:${pad(minutes)}:${pad(rest)}` : `${minutes}:${pad(rest)}`;
}

/** Which step of its plan an agent is on: "1 ── 3", the line filling as it goes. */
export function Progress({ current, total }: { current: number; total: number }) {
  return (
    <span className="sz-progress" role="img" aria-label={`${current} / ${total}`}>
      <b><Roll value={String(current)} /></b><i style={{ "--p": Math.min(1, current / total) } as CSSProperties} /><b>{total}</b>
    </span>
  );
}

type Shape = { width: number; height: number; radius: string };
/** How the island eases to a new size while it shows the same view. */
export type Ease = { duration: number; easing: string };
const frame = (shape: Shape) => ({ width: `${shape.width}px`, height: `${shape.height}px`, borderRadius: shape.radius });
const drawn = (element: HTMLElement): Shape => {
  const rect = element.getBoundingClientRect();
  return { width: rect.width, height: rect.height, radius: getComputedStyle(element).borderRadius };
};

/**
 * The island: black, grown out of the notch. Hidden it is the notch itself, so it opens by growing from the
 * notch's own shape and closes by folding back into it. When what it shows changes (`viewKey`), it moves straight
 * from the old shape to the new one (a card shrinking into the marker, the marker growing into a summary) instead
 * of closing and reopening. Within one view, `ease` eases it to each new size of its content (an answer arriving,
 * a card folding into a line) from wherever it is. `notch` and `notchWidth` are the notch's size in points.
 */
export function Island({ on, compact, notch, notchWidth, glass, viewKey, ease, children, immediate }: {
  on: boolean; compact?: boolean; notch?: number; notchWidth?: number; viewKey?: string; ease?: Ease; children: ReactNode;
  /** Place the safety controls at their final width and height before easing the content below. */
  immediate?: boolean;
  /** No notch on this screen: the island is glass, and opens from a small capsule under the menu bar. */
  glass?: boolean;
}) {
  const body = useRef<HTMLDivElement>(null);
  const last = useRef<{ on: boolean; key?: string; shape?: Shape }>({ on: false });
  const [closing, setClosing] = useState(false);
  const easing = useRef(ease);
  // Keep the opening motion, then show each approval at its full height immediately.
  // Animating the observed parent's height from the resize callback can clip new actions.
  easing.current = immediate ? undefined : ease;
  useLayoutEffect(() => {
    const element = body.current;
    if (!element) return;
    const previous = last.current;
    const notchShape: Shape = glass ? { width: 120, height: 32, radius: "16px" }
      : { width: Math.max(notchWidth ?? 0, 120), height: Math.max(notch ?? 0, 32), radius: "0px 0px 12px 12px" };
    if (!on) {
      // Fold back into the notch, keeping the last content until it has faded.
      if (previous.on && previous.shape && !reducedMotion()) {
        const from = element.getAnimations().length ? drawn(element) : previous.shape;
        element.getAnimations().forEach(animation => animation.cancel());
        setClosing(true);
        const fold = element.animate([frame(from), frame(notchShape)], { duration: 360, easing: "cubic-bezier(0.4, 0, 0.2, 1)", fill: "forwards" });
        fold.finished.then(() => setClosing(false), () => {});
      }
      last.current = { on: false };
      return;
    }
    if (previous.on && previous.key === viewKey) return;
    // Opening, or a new view: from the notch, or from wherever the old view's shape is right now.
    const from = !previous.on ? notchShape : element.getAnimations().length ? drawn(element) : previous.shape;
    element.getAnimations().forEach(animation => animation.cancel());
    setClosing(false);
    const shape: Shape = { width: element.offsetWidth, height: element.offsetHeight, radius: getComputedStyle(element).borderRadius };
    if (from && !reducedMotion()) {
      const fixed = immediate ? element.querySelector<HTMLElement>("[data-stationary]") : null;
      const start = fixed ? { ...shape, height: Math.max(fixed.offsetHeight, from.height) } : from;
      if (start.width !== shape.width || start.height !== shape.height) {
        element.animate([frame(start), frame(shape)], fixed && ease ? ease : { duration: 460, easing: "cubic-bezier(0.22, 1, 0.36, 1)" });
      }
    }
    last.current = { on: true, key: viewKey, shape };
  });
  // Within one view, ease to each new size of the content, retargeting a running change from where it is.
  useEffect(() => {
    const element = body.current, content = element?.firstElementChild as HTMLElement | null;
    if (!element || !content || !on) return;
    // The body takes its content's size, so by the time the observer runs it already has the new one: start from
    // the size it had (or, mid-animation, from where the animation has it).
    let size = { width: content.offsetWidth, height: content.offsetHeight };
    const observer = new ResizeObserver(() => {
      const next = { width: content.offsetWidth, height: content.offsetHeight };
      const spec = easing.current, previous = size;
      size = next;
      if ((next.width === previous.width && next.height === previous.height) || !spec || !last.current.on) return;
      const from = element.getAnimations().length ? drawn(element) : { ...previous, radius: getComputedStyle(element).borderRadius };
      element.getAnimations().forEach(animation => animation.cancel());
      const shape: Shape = { width: element.offsetWidth, height: element.offsetHeight, radius: getComputedStyle(element).borderRadius };
      last.current.shape = shape;
      if (!spec.duration || reducedMotion() || (Math.abs(from.width - shape.width) < 0.5 && Math.abs(from.height - shape.height) < 0.5)) return;
      element.animate([frame(from), frame(shape)], spec);
    });
    observer.observe(content);
    return () => observer.disconnect();
  }, [on, viewKey]);
  // While shown, keep the remembered shape current as the content grows (a streaming answer, its buttons).
  useEffect(() => {
    const element = body.current;
    if (!element || !on) return;
    const observer = new ResizeObserver(() => {
      if (element.getAnimations().length || !last.current.on) return;
      last.current.shape = { width: element.offsetWidth, height: element.offsetHeight, radius: getComputedStyle(element).borderRadius };
    });
    observer.observe(element);
    return () => observer.disconnect();
  }, [on]);
  return (
    <div className={`sz-island${on ? " on" : ""}${closing ? " closing" : ""}${compact ? " compact" : ""}`} style={notch ? ({ "--notch": `${notch}px` } as CSSProperties) : undefined}>
      <div className="sz-island-body" ref={body}><div className="sz-island-content" key={viewKey}>{children}</div></div>
    </div>
  );
}
