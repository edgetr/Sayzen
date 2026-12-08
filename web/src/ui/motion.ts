// Motion that needs measuring or coordinating, played with Web Animations. Simple arrivals stay CSS keyframes
// (index.css, motion.css). Every helper here follows the reduced-motion rule: movement, blur and shimmer are dropped,
// size changes jump, and fades last at most 160 ms.

export const ease = {
  /** --ease-out-soft */
  soft: "cubic-bezier(0.22, 1, 0.36, 1)",
  in: "cubic-bezier(0.4, 0, 1, 1)",
  inOut: "cubic-bezier(0.65, 0, 0.35, 1)",
  linear: "linear",
};

export const reducedMotion = () => typeof matchMedia === "function" && matchMedia("(prefers-reduced-motion: reduce)").matches;

const MOVEMENT = new Set(["transform", "translate", "scale", "rotate", "filter", "backgroundPosition", "clipPath"]);
const SIZE = new Set(["height", "width", "maxHeight", "marginTop", "marginBottom"]);

type Options = { duration?: number; delay?: number; easing?: string; fill?: FillMode };

/** `el.animate` with the reduced-motion rule applied. Returns null when nothing is left to play. */
export function play(el: Element | null | undefined, keyframes: Keyframe[], { duration = 240, delay = 0, easing = ease.soft, fill = "backwards" }: Options = {}) {
  if (!el || typeof el.animate !== "function") return null;
  if (reducedMotion()) {
    keyframes = keyframes.map(frame => Object.fromEntries(Object.entries(frame).filter(([property]) => !MOVEMENT.has(property))));
    const properties = new Set(keyframes.flatMap(frame => Object.keys(frame)).filter(property => property !== "offset" && property !== "easing"));
    if (!properties.size) return null;
    duration = [...properties].some(property => SIZE.has(property)) ? 1 : Math.min(duration, 160);
    easing = ease.linear;
  }
  return el.animate(keyframes, { duration, delay, easing, fill });
}

/** Folds an element open from nothing to its height, or shut to nothing, clipping what is inside while it moves.
 *  Give it `display: flow-root` (or no vertical margins inside) so the height it measures is the height it folds. */
export function fold(el: HTMLElement | null | undefined, direction: "open" | "shut", { duration = 260, delay = 0, easing = ease.soft }: Options = {}) {
  if (!el) return null;
  // A fold the other way may still hold the element (a section that closes and opens again quickly).
  el.getAnimations().forEach(animation => animation.cancel());
  const height = `${el.getBoundingClientRect().height}px`;
  const animation = play(el, direction === "open" ? [{ height: "0px" }, { height }] : [{ height }, { height: "0px" }],
    { duration, delay, easing, fill: direction === "open" ? "backwards" : "forwards" });
  if (!animation) return null;
  el.style.overflow = "hidden";
  if (direction === "open") animation.finished.then(() => { el.style.overflow = ""; }, () => {});
  return animation;
}

/** A tint laid over a row that holds, then fades: a quiet "this is the one that changed". */
export function tintFade(row: HTMLElement, { delay = 0, hold = 300, fade = 800, inset = "0" }: { delay?: number; hold?: number; fade?: number; inset?: string } = {}) {
  const layer = document.createElement("span");
  layer.setAttribute("aria-hidden", "true");
  Object.assign(layer.style, { position: "absolute", inset, borderRadius: "12px", pointerEvents: "none", backgroundColor: "var(--sz-tint-strong)", opacity: "0" });
  row.prepend(layer);
  const total = hold + fade;
  const animation = layer.animate([{ opacity: 1, offset: 0 }, { opacity: 1, offset: hold / total }, { opacity: 0 }],
    { duration: reducedMotion() ? Math.min(total, 160) : total, delay, easing: ease.linear, fill: "both" });
  animation.finished.then(() => layer.remove(), () => layer.remove());
}

/** The positions of a damped spring from 0 to 1 (stiffness and damping as in the prototypes), as a function of 0…1. */
function spring(stiffness: number, damping: number) {
  const step = 1 / 600, points = [0];
  let x = 0, velocity = 0, time = 0;
  while (time < 2) {
    velocity += (-stiffness * (x - 1) - damping * velocity) * step; x += velocity * step; time += step; points.push(x);
    if (Math.abs(x - 1) < 0.0015 && Math.abs(velocity) < 0.02) break;
  }
  points[points.length - 1] = 1;
  return (progress: number) => {
    const at = Math.min(1, Math.max(0, progress)) * (points.length - 1), index = Math.floor(at);
    return index >= points.length - 1 ? 1 : points[index] + (points[index + 1] - points[index]) * (at - index);
  };
}

const glideSpring = spring(260, 26);
let lifted: { word: string; copy: HTMLElement; source: HTMLElement; timer: number } | null = null;

/** Lifts a word off its place (an accepted suggestion) into a copy that floats where it was, ready for `landWord`.
 *  If no row claims it soon, the copy fades and the original shows again. */
export function liftWord(source: HTMLElement | null, word: string) {
  dropWord();
  if (!source || reducedMotion()) return;
  const box = source.getBoundingClientRect(), style = getComputedStyle(source);
  const copy = document.createElement("span");
  copy.textContent = source.textContent;
  copy.setAttribute("aria-hidden", "true");
  Object.assign(copy.style, {
    position: "fixed", left: "0", top: "0", zIndex: "60", pointerEvents: "none", whiteSpace: "nowrap",
    font: style.font, letterSpacing: style.letterSpacing, color: style.color, transform: `translate(${box.left}px, ${box.top}px)`,
  });
  document.body.append(copy);
  source.style.visibility = "hidden";
  lifted = { word: word.toLocaleLowerCase(), copy, source, timer: window.setTimeout(dropWord, 1500) };
}

function dropWord() {
  if (!lifted) return;
  const { copy, source, timer } = lifted;
  lifted = null;
  window.clearTimeout(timer);
  source.style.visibility = "";
  copy.animate([{ opacity: 1 }, { opacity: 0 }], { duration: 120, fill: "forwards" }).finished.then(() => copy.remove(), () => copy.remove());
}

/** Flies the lifted word, if it is `word`, to `target` on a spring (460 ms), following the target as the lists around
 *  it open and close. `target` stays hidden until the word lands. Returns whether a word was on its way. */
export function landWord(word: string, target: HTMLElement | null, duration = 460) {
  if (!lifted || !target || lifted.word !== word.toLocaleLowerCase()) return false;
  const { copy, timer } = lifted;
  lifted = null;
  window.clearTimeout(timer);
  const start = copy.getBoundingClientRect(), began = performance.now();
  target.style.visibility = "hidden";
  const frame = (now: number) => {
    const progress = Math.min(1, (now - began) / duration), k = glideSpring(progress), end = target.getBoundingClientRect();
    copy.style.transform = `translate(${start.left + (end.left - start.left) * k}px, ${start.top + (end.top - start.top) * k}px)`;
    if (progress < 1 && target.isConnected) { requestAnimationFrame(frame); return; }
    target.style.visibility = "";
    copy.remove();
  };
  requestAnimationFrame(frame);
  return true;
}
