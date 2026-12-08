// Motion shared by the two toast stacks: the notifications in the screen's corner (overlay/toast.tsx) and the main
// window's (ui/Toast.tsx). Both are anchored at the bottom, newest last. A toast rises in on a spring and leaves with a
// small drop and fade, held where it was; the others glide to their new places (FLIP). A repeat keeps its place and
// bobs once while a thin accent rim comes and goes. Under reduced motion only fades and the rim remain.
//
// Each toast sits in a wrapper registered here (enter, exit and glide move the wrapper; the bob moves the toast inside
// it, so they never fight over one property). The toast's rim is a child marked data-rim.
import { useCallback, useLayoutEffect, useRef } from "react";

export type StackEntry = { key: string; version: number; leaving?: boolean };

/** How long a leaving toast stays in the list: its exit takes 220 ms. */
export const LEAVE_MS = 240;
const SPRING = "cubic-bezier(0.2, 0.9, 0.25, 1.06)";
const SOFT_SPRING = "cubic-bezier(0.25, 1.1, 0.4, 1)";
const GLIDE_MS = 460;
/** A leaving toast gets this head start before the others close the gap, so they don't slide across it. */
const GLIDE_DELAY_MS = 50;

const reducedMotion = () => matchMedia("(prefers-reduced-motion: reduce)").matches;

/** The same toast again: a small bob and the rim. Under reduced motion the rim alone, with short fades. */
function bob(wrapper: HTMLElement, reduce: boolean) {
  const toast = wrapper.firstElementChild as HTMLElement | null;
  const rim = wrapper.querySelector<HTMLElement>("[data-rim]");
  rim?.animate(
    reduce ? [{ opacity: 0 }, { opacity: 1, offset: 0.2 }, { opacity: 1, offset: 0.8 }, { opacity: 0 }] : [{ opacity: 0 }, { opacity: 1, offset: 0.25 }, { opacity: 0 }],
    { duration: reduce ? 700 : 620, easing: reduce ? "linear" : "ease-out" },
  );
  if (!reduce) toast?.animate([{ transform: "none" }, { transform: "translateY(-5px) scale(1.012)", offset: 0.3 }, { transform: "none" }], { duration: 420, easing: "ease-out" });
}

/**
 * Plays the stack's motion after each change to `entries`. Call `measure()` just before changing them, so the toasts
 * that stay glide from where they were seen. `settledAt()` is when the last exit or glide ends (performance.now()).
 */
export function useToastStack(entries: StackEntry[]) {
  const stack = useRef<HTMLDivElement>(null);
  const nodes = useRef(new Map<string, HTMLElement>());
  const refs = useRef(new Map<string, (node: HTMLElement | null) => void>());
  const glides = useRef(new Map<string, Animation>());
  const seen = useRef(new Map<string, StackEntry>());
  const before = useRef<{ box: DOMRect; rects: Map<string, DOMRect> } | null>(null);
  const settled = useRef(0);

  const measure = useCallback(() => {
    if (before.current || !stack.current) return;
    before.current = { box: stack.current.getBoundingClientRect(), rects: new Map([...nodes.current].map(([key, node]) => [key, node.getBoundingClientRect()])) };
  }, []);

  const register = useCallback((key: string) => {
    let ref = refs.current.get(key);
    if (!ref) {
      ref = node => { if (node) nodes.current.set(key, node); else nodes.current.delete(key); };
      refs.current.set(key, ref);
    }
    return ref;
  }, []);

  const settledAt = useCallback(() => settled.current, []);

  useLayoutEffect(() => {
    const host = stack.current;
    const previous = before.current;
    before.current = null;
    if (!host) return;
    const reduce = reducedMotion();
    const now = performance.now();
    const until = (ms: number) => { settled.current = Math.max(settled.current, now + ms); };
    const box = host.getBoundingClientRect();
    let left = false, entered = false;

    // Toasts that just started leaving: taken out of the flow where they were seen (from the stack's bottom, which
    // never moves), then dropped and faded.
    for (const entry of entries) {
      const node = nodes.current.get(entry.key), was = seen.current.get(entry.key);
      if (!node || !entry.leaving || !was || was.leaving) continue;
      const rect = previous?.rects.get(entry.key) ?? node.getBoundingClientRect();
      const from = previous?.box ?? box;
      glides.current.get(entry.key)?.cancel();
      Object.assign(node.style, { position: "absolute", margin: "0", zIndex: "-1", width: `${rect.width}px`, right: `${from.right - rect.right}px`, bottom: `${from.bottom - rect.bottom}px` });
      node.setAttribute("aria-hidden", "true");
      node.inert = true;
      node.animate(
        reduce ? [{ opacity: 1 }, { opacity: 0 }] : [{ opacity: 1, transform: "none" }, { opacity: 0, transform: "translateY(6px) scale(0.97)" }],
        { duration: reduce ? 150 : 220, easing: reduce ? "linear" : "ease-out", fill: "forwards" },
      );
      until(220);
      left = true;
    }

    // New toasts rise in; a repeat bobs where it is. Entrances hold nothing once finished: an ancestor left with an
    // opacity effect would cut the toast's backdrop blur off from what is behind it.
    for (const entry of entries) {
      const node = nodes.current.get(entry.key), was = seen.current.get(entry.key);
      if (!node || entry.leaving) continue;
      if (!was) {
        entered = true;
        node.animate(
          reduce ? [{ opacity: 0 }, { opacity: 1 }] : [{ opacity: 0, transform: "translateY(16px) scale(0.97)" }, { opacity: 1, transform: "none" }],
          { duration: reduce ? 160 : 420, easing: reduce ? "linear" : SPRING, fill: "backwards" },
        );
      } else if (entry.version !== was.version) bob(node, reduce);
    }

    // The toasts that stay glide from where they were to where they are now.
    if (previous && !reduce) {
      const delay = left && !entered ? GLIDE_DELAY_MS : 0;
      for (const entry of entries) {
        const node = nodes.current.get(entry.key), from = previous.rects.get(entry.key);
        if (!node || !from || entry.leaving || !seen.current.has(entry.key)) continue;
        glides.current.get(entry.key)?.cancel();
        const to = node.getBoundingClientRect();
        const dy = (from.bottom - previous.box.bottom) - (to.bottom - box.bottom);
        if (Math.abs(dy) < 0.5) continue;
        glides.current.set(entry.key, node.animate([{ translate: `0 ${dy}px` }, { translate: "0 0" }], { duration: GLIDE_MS, delay, easing: SOFT_SPRING, fill: "backwards" }));
        until(delay + GLIDE_MS);
      }
    }

    seen.current = new Map(entries.map(entry => [entry.key, entry]));
    for (const key of [...refs.current.keys()]) if (!seen.current.has(key)) { refs.current.delete(key); glides.current.delete(key); }
  }, [entries]);

  return { stack, register, measure, settledAt };
}
