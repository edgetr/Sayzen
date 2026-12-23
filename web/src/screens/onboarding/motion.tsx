// Onboarding's one small motion: a control turning into its confirmation. It plays only at the moment of change; under
// reduced motion it fades.
import { useLayoutEffect, useRef, useState, type ReactNode } from "react";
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
