import { useEffect, useLayoutEffect, useRef, useState, type HTMLAttributes, type ReactNode } from "react";
import { fold } from "./motion";

/** Keeps something on screen for its exit: `shown` stays true for `exit` ms after `open` turns false, and `closing`
 *  is true meanwhile, so it can play its way out before it unmounts. */
export function usePresence(open: boolean, exit: number) {
  const [shown, setShown] = useState(open);
  if (open && !shown) setShown(true);
  useEffect(() => {
    if (open || !shown) return;
    const timer = window.setTimeout(() => setShown(false), exit);
    return () => window.clearTimeout(timer);
  }, [open, shown, exit]);
  return { shown: open || shown, closing: !open && shown };
}

/** `value` while `keep` is true; afterwards the last value it had then. What a closing panel shows as it leaves. */
export function useLast<T>(value: T, keep: boolean) {
  const last = useRef(value);
  if (keep) last.current = value;
  return keep ? value : last.current;
}

/** Shows its children while `open`, folding them open when they arrive and shut when they go. Nothing moves until
 *  `ready` (the data behind it has loaded), so a screen doesn't fold open as it first fills. */
export function Collapse({ open, ready = true, duration = 260, children }: { open: boolean; ready?: boolean; duration?: number; children: ReactNode }) {
  const { shown, closing } = usePresence(open, duration);
  const content = useLast(children, open);
  const box = useRef<HTMLDivElement>(null);
  const settled = useRef(false);
  // Folds only when `open` changes, never because the effect ran again on its own (React's development mode runs it
  // twice on mount), so a section that arrives open doesn't fold open a second time.
  const was = useRef(open);
  useLayoutEffect(() => {
    if (was.current === open) return;
    was.current = open;
    if (!settled.current) return;
    fold(box.current, open ? "open" : "shut", { duration });
  }, [open, duration]);
  useEffect(() => { settled.current = ready; }, [ready]);
  if (!shown) return null;
  return <div ref={box} style={{ display: "flow-root" }} inert={closing || undefined}>{content}</div>;
}

export type Presented<T> = { item: T; key: string; entering: boolean; leaving: boolean };

/** A list's items plus those that just left, still in place while they play their exit (`exit` ms), each marked as
 *  entering or leaving. Pass `undefined` while the list is loading, and change `quiet` (a search, a filter) to swap
 *  the list without motion. Moves of more than `most` rows at once (an import, clearing everything) don't animate. */
export function usePresentList<T>(items: readonly T[] | undefined, keyOf: (item: T) => string, { exit = 300, quiet, most = 3 }: { exit?: number; quiet?: unknown; most?: number } = {}) {
  // Compared by their keys, so a list rebuilt on every render is fine; `shown` is the last list drawn, for the rows
  // that leave it.
  const keys = items?.map(keyOf).join("\u0000");
  const [seen, setSeen] = useState({ keys, quiet });
  const shown = useRef(items);
  useLayoutEffect(() => { shown.current = items; });
  const [leaving, setLeaving] = useState<{ item: T; key: string; index: number }[]>([]);
  const [entering, setEntering] = useState<ReadonlySet<string>>(() => new Set());
  if (seen.keys !== keys || seen.quiet !== quiet) {
    const before = seen.keys === undefined ? undefined : shown.current;
    setSeen({ keys, quiet });
    if (before && items && seen.quiet === quiet) {
      const now = new Set(items.map(keyOf)), was = new Set(before.map(keyOf));
      const gone = before.map((item, index) => ({ item, key: keyOf(item), index })).filter(row => !now.has(row.key));
      const added = [...now].filter(key => !was.has(key));
      setLeaving(current => gone.length > most ? [] : [...current.filter(row => !now.has(row.key) && !gone.some(next => next.key === row.key)), ...gone]);
      setEntering(added.length > most ? new Set() : new Set(added));
    } else {
      setLeaving([]);
      setEntering(new Set());
    }
  }
  useEffect(() => {
    if (!leaving.length) return;
    const timer = window.setTimeout(() => setLeaving([]), exit);
    return () => window.clearTimeout(timer);
  }, [leaving, exit]);

  const rows: Presented<T>[] = (items ?? []).map(item => { const key = keyOf(item); return { item, key, entering: entering.has(key), leaving: false }; });
  for (const row of [...leaving].sort((a, b) => a.index - b.index)) rows.splice(Math.min(row.index, rows.length), 0, { item: row.item, key: row.key, entering: false, leaving: true });
  return rows;
}

/** One row of a `usePresentList` list: `enter` plays once when it mounts as a new row, `exit` when it starts leaving.
 *  Both get the row's element. A leaving row can't be clicked or focused. */
export function PresentItem({ as: Tag = "li", row, enter, exit, children, ...props }: Omit<HTMLAttributes<HTMLElement>, "children"> & {
  as?: "li" | "div"; row: Presented<unknown>; enter?: (element: HTMLElement) => void; exit?: (element: HTMLElement) => void; children: ReactNode;
}) {
  const element = useRef<HTMLElement>(null);
  const entered = useRef(false);
  useLayoutEffect(() => {
    if (entered.current) return;
    entered.current = true;
    if (row.entering && element.current) enter?.(element.current);
  }, [row.entering, enter]);
  useLayoutEffect(() => { if (row.leaving && element.current) exit?.(element.current); }, [row.leaving]); // eslint-disable-line react-hooks/exhaustive-deps
  return <Tag ref={element as never} inert={row.leaving || undefined} {...props}>{children}</Tag>;
}
