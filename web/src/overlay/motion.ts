// How the words' bubble leaves the pill and wraps back onto it. Everything here is a rectangle and an opacity, the
// two things native Liquid Glass can follow (VoiceGlass.swift), plus how the words inside move, which only the page
// draws.

/** How long the bubble takes to peel off the pill, and to wrap back onto it, in ms. */
export const PEEL_MS = 360;
export const WRAP_MS = 520;
/** When, into the wrap, the bars start lighting up left to right as the pill takes over. */
export const WRAP_SWEEP_MS = 300;
/** Sent on the document each time the motion has placed a frame, so the glass is measured in that same frame. */
export const MOVED_EVENT = "sz-voice-moved";

export type Box = { x: number; y: number; w: number; h: number };
export type Frame = {
  box: Box;
  opacity: number;
  /** The words: opacity, horizontal squeeze about the bubble's left end, blur, and (wrapping) the page x their right
   *  end stays at. Without `anchor` they ride the bubble's right end. */
  text: { opacity: number; squeeze: number; blur: number; anchor?: number };
};

/** A cubic Bézier easing, as CSS writes it. */
function bezier(x1: number, y1: number, x2: number, y2: number) {
  const ax = 1 - 3 * x2 + 3 * x1, bx = 3 * x2 - 6 * x1, cx = 3 * x1;
  const ay = 1 - 3 * y2 + 3 * y1, by = 3 * y2 - 6 * y1, cy = 3 * y1;
  const x = (t: number) => ((ax * t + bx) * t + cx) * t, y = (t: number) => ((ay * t + by) * t + cy) * t;
  return (progress: number) => {
    if (progress <= 0) return 0;
    if (progress >= 1) return 1;
    let lo = 0, hi = 1, t = progress;
    for (let i = 0; i < 24; i++) { t = (lo + hi) / 2; if (x(t) < progress) lo = t; else hi = t; }
    return y(t);
  };
}

/** The overlay's easing tokens: --ease, --spring (overlay.css) and the standard curve the island folds with. */
export const ease = bezier(0.22, 1, 0.36, 1);
export const spring = ease;
export const standard = bezier(0.4, 0, 0.2, 1);

const clamp = (value: number) => Math.min(1, Math.max(0, value));
const mix = (a: number, b: number, k: number) => a + (b - a) * k;
/** Progress through the part [a, b] of p, eased. */
const part = (p: number, a: number, b: number, curve = standard) => curve(clamp((p - a) / (b - a)));
/** A box from its left and right ends, vertical centre and height. */
const span = (left: number, right: number, middle: number, h: number): Box => ({ x: left, y: middle - h / 2, w: Math.max(0, right - left), h });

/**
 * Recording starts: a layer lifts off the pill (`pill`) and opens into the bubble where it rests (`rest`). The left
 * end leads and the right end follows a beat later, both on the spring; the first words unsqueeze from the left end.
 */
export function peel(p: number, pill: Box, rest: Box): Frame {
  const left = part(p, 0, 0.82, spring), right = part(p, 0.1, 1, spring), rise = part(p, 0, 0.7, ease);
  return {
    box: span(mix(pill.x, rest.x, left), mix(pill.x + pill.w, rest.x + rest.w, right), mix(pill.y + pill.h / 2, rest.y + rest.h / 2, rise), mix(pill.h, rest.h, rise)),
    opacity: 1,
    text: { opacity: part(p, 0.2, 0.75), squeeze: mix(0.12, 1, part(p, 0.15, 0.9, ease)), blur: 3 * (1 - part(p, 0.2, 0.8)) },
  };
}

/**
 * Recording stops: the bubble (`from`, where it was) wraps down onto the pill's exact shape, left end first and the
 * right end after it. The words stay where they were and squeeze into the left end, fading well before the shape
 * lands; once the two shapes coincide the bubble fades out, which the melted glass doesn't show.
 */
export function wrap(p: number, from: Box, pill: Box): Frame {
  const left = part(p, 0, 0.68), right = part(p, 0.1, 0.86), drop = part(p, 0.06, 0.78);
  return {
    box: span(mix(from.x, pill.x, left), mix(from.x + from.w, pill.x + pill.w, right), mix(from.y + from.h / 2, pill.y + pill.h / 2, drop), mix(from.h, pill.h, drop)),
    opacity: 1 - clamp((p - 0.88) / 0.12),
    text: { opacity: 1 - part(p, 0.22, 0.58), squeeze: mix(1, 0.04, part(p, 0, 0.76)), blur: 4 * part(p, 0.2, 0.6), anchor: from.x + from.w },
  };
}

type Run = {
  kind: "peel" | "wrap"; start: number; frame: number; pill: HTMLElement;
  /** Where the bubble sits in the page's layout: its centre line, its bottom, its height at rest, the words' inset. */
  middle: number; bottom: number; height: number; inset: number;
  /** Peeling: the width it opens to, easing after the widest the words want as more arrive. */
  width: number; last: number;
  /** Wrapping: where the bubble was when the recording stopped. */
  from: Box;
};

/**
 * Moves the words' bubble (`element`, with the words' row `row` inside) between the pill and its place above it.
 * Each frame sets the bubble's width, height and a translation, so its box, the rect useGlass() reports to native,
 * is exactly the shape the glass should take, and native follows it frame by frame. The page draws only the words.
 * `widest` is the width the words want at rest.
 */
export class BubbleMotion {
  private run: Run | null = null;
  constructor(private element: HTMLElement, private row: HTMLElement, private widest: () => number) {}

  get moving() { return this.run !== null; }

  /** The first words arrive: open the bubble out of the pill, with a dip running through the bars as it lifts. */
  peel(pill: HTMLElement) {
    this.begin("peel", pill);
    pill.querySelectorAll<HTMLElement>(".sz-bars i").forEach((bar, index) => {
      bar.animate([{ scale: "1 1" }, { scale: "1 0.6", offset: 0.45 }, { scale: "1 1" }], { duration: 170, delay: index * 16, easing: "ease-in-out" });
    });
  }

  /** The recording stops: wrap the bubble down onto the pill, which swells a touch as it lands. */
  wrap(pill: HTMLElement) {
    this.begin("wrap", pill);
    if (pill.classList.contains("on")) {
      pill.animate([{ scale: "1" }, { scale: "1.034 1.06" }, { scale: "1" }], { duration: WRAP_MS * 0.2, delay: WRAP_MS * 0.8, easing: "ease-in-out" });
    }
  }

  /** Ends any motion where it is, leaving the bubble to the page's styles. */
  stop() {
    const run = this.run;
    if (!run) return;
    cancelAnimationFrame(run.frame);
    this.run = null;
    this.release(run);
  }

  private begin(kind: Run["kind"], pill: HTMLElement) {
    const { element, row } = this;
    const previous = this.run;
    if (previous) cancelAnimationFrame(previous.frame);
    // Measured as it is now (mid-growth, mid-peel), then transitions go off so the motion alone moves it.
    const seen = element.getBoundingClientRect();
    const layout = previous
      ? { middle: previous.middle, bottom: previous.bottom, height: previous.height, inset: previous.inset }
      : { middle: seen.left + seen.width / 2, bottom: seen.bottom, height: seen.height, inset: parseFloat(getComputedStyle(row).paddingLeft) || 0 };
    element.classList.add("moving");
    const now = performance.now();
    this.run = {
      kind, start: now, frame: 0, pill, ...layout,
      width: previous?.width ?? this.widest(), last: now,
      from: { x: seen.left, y: seen.top, w: seen.width, h: seen.height },
    };
    // The first frame is placed now, before the page paints, so the bubble never shows anywhere else first.
    this.step(now);
  }

  private step = (now: number) => {
    const run = this.run;
    if (!run) return;
    const p = Math.min(1, Math.max(0, (now - run.start) / (run.kind === "peel" ? PEEL_MS : WRAP_MS)));
    const seen = run.pill.getBoundingClientRect();
    const pill = { x: seen.left, y: seen.top, w: seen.width, h: seen.height };
    let frame: Frame;
    if (run.kind === "peel") {
      // More words during the peel widen where it opens to, eased like the bubble's own growth.
      run.width += (this.widest() - run.width) * (1 - Math.exp(-Math.max(0, now - run.last) / 90));
      run.last = now;
      frame = peel(p, pill, { x: run.middle - run.width / 2, y: run.bottom - run.height, w: run.width, h: run.height });
    } else {
      frame = wrap(p, run.from, pill);
      // A pill that is going away (the island takes over) takes the bubble with it.
      frame.opacity *= Number(getComputedStyle(run.pill).opacity) || 0;
    }
    this.place(frame, run);
    document.dispatchEvent(new Event(MOVED_EVENT));
    if (p < 1) { run.frame = requestAnimationFrame(this.step); return; }
    this.run = null;
    this.release(run);
  };

  private place({ box, opacity, text }: Frame, run: Run) {
    const { element, row } = this;
    const rowWidth = row.offsetWidth;
    // In the page's layout the box is centred on `middle` with its bottom on `bottom`; a translation puts it where
    // the frame wants it.
    element.style.width = `${box.w}px`;
    element.style.height = `${box.h}px`;
    element.style.transform = `translate(${box.x - (run.middle - box.w / 2)}px, ${box.y - (run.bottom - box.h)}px)`;
    element.style.opacity = opacity.toFixed(3);
    // The row sits at the box's right end; `anchor` holds it where it was instead, and the squeeze pulls it towards
    // the box's left end.
    const anchor = text.anchor ?? box.x + box.w;
    row.style.transformOrigin = `${box.x + run.inset - (anchor - rowWidth)}px 50%`;
    row.style.transform = `translateX(${anchor - box.x - box.w}px) scaleX(${text.squeeze.toFixed(4)})`;
    row.style.opacity = text.opacity.toFixed(3);
    row.style.filter = text.blur > 0.05 ? `blur(${text.blur.toFixed(2)}px)` : "";
  }

  /** Hands the bubble back to the stylesheet where the motion left it (open, or folded away), without transitions,
   *  then lets them run again: an opened bubble grows on to the words' width. */
  private release(run: Run) {
    const { element, row } = this;
    for (const name of ["transform", "height", "opacity"]) element.style.removeProperty(name);
    for (const name of ["transform", "transform-origin", "opacity", "filter"]) row.style.removeProperty(name);
    element.style.width = `${run.kind === "peel" ? run.width : 0}px`;
    void element.offsetWidth;
    element.classList.remove("moving");
    if (run.kind === "peel") element.style.width = `${this.widest()}px`;
  }
}
