// Onboarding's small motions: a control turning into its confirmation, text swapping in place, and a percentage whose
// digits roll. Each plays only at the moment of change; under reduced motion movement drops out and swaps fade.
import { useEffect, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { cx } from "@/ui";

export const EASE = "cubic-bezier(0.2, 0.7, 0.2, 1)";
export const EASE_IN = "cubic-bezier(0.4, 0, 1, 1)";
export const EASE_IN_OUT = "cubic-bezier(0.65, 0, 0.35, 1)";
export const reducedMotion = () => matchMedia("(prefers-reduced-motion: reduce)").matches;

/**
 * Shows `children` (a button, a label, a progress bar) until `done`, then `confirmation` in its place: the control
 * steps back while the confirmation plays its own entrance (Done draws its check). Mounted already done, the
 * confirmation shows still. `align` is the side both keep to.
 */
export function Confirm({ done, confirmation, children, align = "end", className }: { done: boolean; confirmation: (animate: boolean) => ReactNode; children?: ReactNode; align?: "start" | "end"; className?: string }) {
  const [changed, setChanged] = useState(false);
  const [leaving, setLeaving] = useState<ReactNode>(null);
  const control = useRef<ReactNode>(children);
  const wasDone = useRef(done);
  const exit = useRef<HTMLSpanElement>(null);

  useLayoutEffect(() => {
    if (done && !wasDone.current) { setChanged(true); setLeaving(control.current ?? null); }
    if (!done && wasDone.current) setChanged(false);
    if (!done) control.current = children;
    wasDone.current = done;
  });

  // The control that was there leaves where it stood, out of the flow, so nothing around it moves.
  useLayoutEffect(() => {
    const node = exit.current;
    if (!node) return;
    const reduce = reducedMotion();
    const animation = node.animate(
      reduce ? [{ opacity: 1 }, { opacity: 0 }] : [{ opacity: 1, transform: "scale(1)" }, { opacity: 0, transform: "scale(0.94)" }],
      { duration: reduce ? 120 : 160, easing: reduce ? "linear" : EASE_IN, fill: "forwards" },
    );
    animation.finished.then(() => setLeaving(null), () => {});
    return () => animation.cancel();
  }, [leaving]);

  return (
    <span className={cx("relative flex items-center", align === "end" ? "justify-end" : "justify-start", className)}>
      {done ? confirmation(changed) : children}
      {done && leaving && (
        <span
          ref={exit}
          aria-hidden
          inert
          className={cx("pointer-events-none absolute top-1/2 flex -translate-y-1/2", align === "end" ? "right-0 justify-end" : "inset-x-0")}
          style={{ transformOrigin: align === "end" ? "right center" : "left center" }}
        >
          {leaving}
        </span>
      )}
    </span>
  );
}

/**
 * Swaps its content in place when `id` changes: the old content leaves (fading, moved by `y[0]`) while the new one
 * arrives from `y[1]` a beat later. The first content shows still. The box is as large as either while they pass.
 * Short labels stay on one line; `wrap` lets a sentence wrap and makes the box a block.
 */
export function Swap({ id, children, y = ["-4px", "4px"], leave = 140, enter = 260, delay = 60, leaveEasing = EASE_IN, enterEasing = EASE, wrap, className }: {
  id: string; children: ReactNode; y?: [string, string]; leave?: number; enter?: number; delay?: number; leaveEasing?: string; enterEasing?: string; wrap?: boolean; className?: string;
}) {
  const [gone, setGone] = useState<{ id: string; node: ReactNode }[]>([]);
  const shown = useRef({ id, node: children });
  const mounted = useRef(false);
  useEffect(() => { mounted.current = true; }, []);
  useLayoutEffect(() => {
    if (shown.current.id !== id) {
      const old = shown.current;
      setGone(current => [...current.filter(layer => layer.id !== old.id && layer.id !== id), old]);
    }
    shown.current = { id, node: children };
  });
  const motion = { y, leave, enter, delay, leaveEasing, enterEasing, wrap };
  return (
    <span className={cx(wrap ? "grid" : "inline-grid align-top", "overflow-hidden", className)}>
      {gone.map(layer => (
        <SwapLayer key={`gone:${layer.id}`} leaving motion={motion} onGone={() => setGone(current => current.filter(item => item !== layer))}>{layer.node}</SwapLayer>
      ))}
      <SwapLayer key={id} animate={mounted.current} motion={motion}>{children}</SwapLayer>
    </span>
  );
}

type SwapMotion = { y: [string, string]; leave: number; enter: number; delay: number; leaveEasing: string; enterEasing: string; wrap?: boolean };

function SwapLayer({ leaving, animate, motion, onGone, children }: { leaving?: boolean; animate?: boolean; motion: SwapMotion; onGone?: () => void; children: ReactNode }) {
  const ref = useRef<HTMLSpanElement>(null);
  useLayoutEffect(() => {
    const node = ref.current;
    if (!node || (!leaving && !animate)) return;
    const reduce = reducedMotion();
    const animation = leaving
      ? node.animate(
        reduce ? [{ opacity: 1 }, { opacity: 0 }] : [{ opacity: 1, transform: "none" }, { opacity: 0, transform: `translateY(${motion.y[0]})` }],
        { duration: reduce ? 120 : motion.leave, easing: reduce ? "linear" : motion.leaveEasing, fill: "forwards" },
      )
      : node.animate(
        reduce ? [{ opacity: 0 }, { opacity: 1 }] : [{ opacity: 0, transform: `translateY(${motion.y[1]})` }, { opacity: 1, transform: "none" }],
        { duration: reduce ? 160 : motion.enter, delay: reduce ? 0 : motion.delay, easing: reduce ? "linear" : motion.enterEasing, fill: "backwards" },
      );
    if (leaving) animation.finished.then(() => onGone?.(), () => {});
    return () => animation.cancel();
  }, []); // Plays once, when the layer mounts.
  return (
    <span ref={ref} aria-hidden={leaving || undefined} className={cx("col-start-1 row-start-1", !motion.wrap && "whitespace-nowrap", leaving && "pointer-events-none")}>
      {children}
    </span>
  );
}

/**
 * A percentage (0…100) whose digits roll to each new value like counter wheels: one column per digit, each a strip
 * 0–9 moved by its own eased position; the tens and hundreds appear as they are needed. Under reduced motion it is text.
 */
export function Odometer({ value }: { value: number }) {
  const [reduce] = useState(reducedMotion);
  const strips = useRef<(HTMLSpanElement | null)[]>([]);
  const target = useRef(value);
  useEffect(() => { target.current = value; }, [value]);

  useEffect(() => {
    if (reduce) return;
    // Each wheel turns toward its own count (ones: every percent, tens: every ten), so 9 → 0 rolls forward.
    const positions = [0, 1, 2].map(power => Math.floor(target.current / 10 ** power));
    let frame = 0, last = performance.now();
    const tick = (now: number) => {
      const seconds = Math.min(0.05, (now - last) / 1000);
      last = now;
      positions.forEach((position, power) => {
        const goal = Math.floor(target.current / 10 ** power);
        let next = position + (goal - position) * (1 - Math.exp(-seconds / 0.11));
        if (Math.abs(goal - next) < 0.002) next = goal;
        positions[power] = next;
        const strip = strips.current[power];
        if (strip) strip.style.transform = `translateY(${(-(next % 10)).toFixed(4)}em)`;
      });
      frame = requestAnimationFrame(tick);
    };
    frame = requestAnimationFrame(tick);
    return () => cancelAnimationFrame(frame);
  }, [reduce]);

  if (reduce) return <>{value}%</>;
  return (
    <>
      <span className="sr-only">{value}%</span>
      <span aria-hidden className="inline-flex">
        {[2, 1, 0].map(power => (
          <span
            key={power}
            className={cx("block h-[1em] overflow-hidden transition-[width] duration-300 ease-out-soft", power > 0 && value < 10 ** power ? "w-0" : "w-[1ch]")}
          >
            <span ref={node => { strips.current[power] = node; }} className="block">
              {[0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 0].map((digit, index) => <span key={index} className="block h-[1em] text-center leading-[1em]">{digit}</span>)}
            </span>
          </span>
        ))}
        <span className="block h-[1em] leading-[1em]">%</span>
      </span>
    </>
  );
}
