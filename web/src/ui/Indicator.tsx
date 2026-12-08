import { useLayoutEffect, useRef, type CSSProperties } from "react";
import { cx } from "./cx";
import { ease, play } from "./motion";

type Box = { left: number; top: number; width: number; height: number };

const same = (a: Box, b: Box) => a.left === b.left && a.top === b.top && a.width === b.width && a.height === b.height;

/** Places `element` over the selected item (`[data-selected]`) among its siblings. Its size is set at once and only
 *  `transform` animates (a FLIP from the old box), so a move never lays the page out again on every frame. The first
 *  placement, and any resize, are drawn without a slide, so nothing flies in from the corner. */
function placeIndicator(element: HTMLElement | null, last: { current: Box | null }, animate: boolean) {
  const root = element?.parentElement;
  if (!element || !root) return;
  const item = root.querySelector<HTMLElement>("[data-selected]");
  if (!item) { element.style.display = "none"; last.current = null; return; }
  const next = { left: item.offsetLeft, top: item.offsetTop, width: item.offsetWidth, height: item.offsetHeight };
  const previous = last.current;
  if (previous && same(previous, next)) return;
  last.current = next;
  Object.assign(element.style, { display: "", width: `${next.width}px`, height: `${next.height}px`, transform: `translate3d(${next.left}px, ${next.top}px, 0)` });
  if (!animate || !previous || !next.width || !next.height) return;
  element.getAnimations().forEach(animation => animation.cancel());
  play(element, [
    { transform: `translate3d(${previous.left}px, ${previous.top}px, 0) scale(${previous.width / next.width}, ${previous.height / next.height})` },
    { transform: `translate3d(${next.left}px, ${next.top}px, 0) scale(1, 1)` },
  ], { duration: 200, easing: ease.soft });
}

/** The raised segment behind the selected item of a segmented control or a list, sliding when the choice changes.
 *  Put it first inside a `relative` container whose items carry `data-selected` and sit above it (`relative`). */
export function SelectionIndicator({ selected, className }: { selected: unknown; className?: string }) {
  const self = useRef<HTMLSpanElement>(null);
  const last = useRef<Box | null>(null);
  useLayoutEffect(() => {
    const root = self.current?.parentElement;
    if (!root) return;
    placeIndicator(self.current, last, false);
    const observer = new ResizeObserver(() => placeIndicator(self.current, last, false));
    observer.observe(root);
    root.querySelectorAll<HTMLElement>(":scope > button").forEach(item => observer.observe(item));
    return () => observer.disconnect();
  }, []);
  useLayoutEffect(() => { placeIndicator(self.current, last, true); }, [selected]);
  return <span ref={self} aria-hidden className={cx("pointer-events-none absolute top-0 left-0 origin-top-left", className)} />;
}

/** The animation for a view arriving after a tab switch: from the side of the tab that was picked. */
export function useSwitchAnimation<T>(value: T, order: readonly T[]) {
  const previous = useRef(value);
  const direction = useRef<"right" | "left">("right");
  if (previous.current !== value) {
    direction.current = order.indexOf(value) >= order.indexOf(previous.current) ? "right" : "left";
    previous.current = value;
  }
  return `sz-from-${direction.current} 180ms var(--ease-out-soft)`;
}

/** The same for a tab panel on the page's paper (`.sz-enter`): a short fade from the side of the tab that was picked.
 *  Spread onto the panel: `<div key={value} {...enter}>`. */
export function useSwitchEntrance<T>(value: T, order: readonly T[]) {
  const animation = useSwitchAnimation(value, order);
  const from = animation.startsWith("sz-from-right") ? "translateX(8px)" : "translateX(-8px)";
  return { className: "sz-enter", style: { "--sz-enter-from": from, "--sz-enter-time": "180ms" } as CSSProperties };
}
