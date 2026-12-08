// The speaking pill and the words above it. Kept apart from the island's parts (components.tsx), which bring Markdown
// with them: the pill's page (voice.tsx) loads only this.
import { useEffect, useLayoutEffect, useRef, type CSSProperties, type Ref, type RefObject } from "react";
import { BubbleMotion } from "./motion";
import { BARS } from "./native";
import { reducedMotion } from "./stream";

/**
 * Bars that follow the voice. `levels` are measured audio levels from 0 to 1; without them the bars rest low.
 * `busy` bars light up one after another from the left, `sweep` ms after it begins, then pulse while Sayzen works.
 */
export function Bars({ levels, busy, sweep }: { levels?: number[]; busy?: boolean; sweep?: number }) {
  return (
    <div className={`sz-bars${busy ? " busy" : ""}`} style={busy && sweep ? ({ "--sweep": `${sweep}ms` } as CSSProperties) : undefined}>
      {Array.from({ length: BARS }, (_, index) => {
        const level = busy ? 0 : Math.max(0, Math.min(1, levels?.[index] ?? 0));
        // At rest the bars hold a still wave, low at the ends and taller in the middle, so they never read as a row
        // of dots. The voice is added on top of it, so every bar, the middle ones included, rises as you speak.
        const rest = 0.4 + 0.34 * Math.sin(((index + 0.5) / BARS) * Math.PI) ** 2;
        return <i key={index} style={{ "--v": (rest + (1 - rest) * level).toFixed(3), "--i": index } as CSSProperties} />;
      })}
    </div>
  );
}

/**
 * `handsFree` rings the pill in the accent, so a recording that doesn't need the key held reads differently.
 * `sweep` delays the bars' light-up when the words are still wrapping down onto the pill.
 */
export function Pill({ on, busy, sweep, levels, handsFree, ref }: { on: boolean; busy?: boolean; sweep?: number; levels?: number[]; handsFree?: boolean; ref?: Ref<HTMLDivElement> }) {
  return (
    <div ref={ref} className={`sz-pill${on ? " on" : ""}${handsFree ? " hands-free" : ""}`}>
      <Bars levels={levels} busy={busy} sweep={sweep} />
    </div>
  );
}

/**
 * The spoken words, shown while you speak (`on`). With the first word the bubble peels up off `into` (the pill) and
 * opens above it; it grows with each new word and never shrinks back while the recording lasts: a revision with
 * fewer words, or a pass that heard nothing, leaves it as wide as it was. At its widest (`max` points) it holds still
 * while the oldest words slide out at the left. When you stop it wraps back down onto the pill's shape, the words
 * squeezing into its left end, and the pill works on what you said; without a pill it shrinks away, and with
 * reduced motion it only fades. Words are keyed by their place in the sentence.
 */
export function Said({ words, on, max = 520, into }: { words: string[]; on: boolean; max?: number; into?: RefObject<HTMLElement | null> }) {
  const box = useRef<HTMLDivElement>(null);
  const track = useRef<HTMLSpanElement>(null);
  const kept = useRef<string[]>([]);
  const seen = useRef(0);
  const widest = useRef(0);
  const wasOn = useRef(false);
  const wasLive = useRef(false);
  const fresh = useRef(false);
  const motion = useRef<BubbleMotion | null>(null);
  // A new recording starts from nothing; until then the bubble keeps the last words it heard, so an empty pass
  // never hides it and it leaves showing what you said.
  if (on && !wasOn.current) { kept.current = []; fresh.current = true; }
  wasOn.current = on;
  if (on && words.length > 0) kept.current = words;
  const list = kept.current;
  const live = on && list.length > 0;
  const start = Math.max(0, list.length - 40);
  const text = list.join("\u0000");
  useEffect(() => () => motion.current?.stop(), []);
  useLayoutEffect(() => {
    const element = box.current, row = track.current;
    if (!element || !row) return;
    const moves = (motion.current ??= new BubbleMotion(element, row, () => widest.current));
    const smooth = !reducedMotion();
    if (fresh.current) {
      // Whatever the last recording left behind goes at once.
      fresh.current = false;
      moves.stop();
      widest.current = 0;
      element.classList.remove("full");
    }
    const opened = live && !wasLive.current, closed = wasLive.current && !live;
    wasLive.current = live;
    let total = 0;
    [...row.children].forEach((child, i) => {
      const span = child as HTMLElement;
      const width = span.scrollWidth;
      const gap = i ? parseFloat(getComputedStyle(span).marginLeft) || 0 : 0;
      total += width + gap;
      if (live && start + i >= seen.current && smooth) {
        span.animate(
          [{ maxWidth: "0px", marginLeft: "0px", opacity: 0, filter: "blur(4px)" }, { maxWidth: `${width}px`, marginLeft: `${gap}px`, opacity: 1, filter: "blur(0)" }],
          { duration: 340, easing: "cubic-bezier(0.22, 1, 0.36, 1)" });
      }
    });
    seen.current = live ? start + row.children.length : 0;
    const want = total + parseFloat(getComputedStyle(row).paddingLeft) * 2;
    if (live) {
      widest.current = Math.max(widest.current, Math.min(want, max));
      element.classList.toggle("full", want > max);
    }
    const pill = into?.current;
    if (opened && pill && smooth) moves.peel(pill);
    // Folding away, the bubble keeps its words (and the fade at the left) until it is gone; reduced motion keeps
    // its width too and only fades.
    if (closed && smooth) {
      widest.current = 0;
      if (pill) moves.wrap(pill);
    }
    // While it moves, the motion sets its size every frame.
    if (!moves.moving) element.style.width = `${widest.current}px`;
    // Measured only when the words or the recording change, not on every snapshot (the levels arrive many times a
    // second and change nothing here).
  }, [on, live, text, max, into]);
  return (
    <div ref={box} className={`sz-said${live ? " on" : ""}`} aria-live="polite">
      <span className="sz-said-track" ref={track}>
        {list.slice(start).map((word, index) => <span key={start + index}>{word}</span>)}
      </span>
    </div>
  );
}
