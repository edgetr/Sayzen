import { useCallback, useState } from "react";

/** A tab or filter that is still chosen after leaving the screen or restarting Sayzen. `options` guards against a
 *  stored value that no longer exists. It is a convenience only: without storage it behaves like useState. */
export function useRemembered<T extends string>(name: string, initial: T, options: readonly T[]) {
  const key = `sayzen:view:${name}`;
  const [value, setValue] = useState<T>(() => {
    try { const stored = localStorage.getItem(key) as T | null; return stored && options.includes(stored) ? stored : initial; } catch { return initial; }
  });
  const choose = useCallback((next: T) => {
    setValue(next);
    try { localStorage.setItem(key, next); } catch { /* storage off */ }
  }, [key]);
  return [value, choose] as const;
}
