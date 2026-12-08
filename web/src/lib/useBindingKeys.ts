import { useEffect, useState } from "react";
import { invoke } from "./bridge";
import type { HotkeyBinding } from "./settings";

/** The engine's names for each binding seen, so a screen opened later names its keys from its first paint instead of
 *  drawing "no key" and then filling them in. */
const named = new Map<string, string[]>();

/** Asks the engine to name a binding's keys and remembers the answer. */
export function nameBindingKeys(binding: HotkeyBinding): Promise<string[]> {
  return invoke<[string, string[]]>("get_binding_display", { binding }).then(([label, modifiers]) => {
    const keys = [...modifiers, label].filter(Boolean);
    named.set(JSON.stringify(binding), keys);
    return keys;
  });
}

/** The keys of a binding as the engine names them, e.g. ["Fn"], ["Right ⌥"] or ["⌥", "Space"]; none while it loads,
 *  when there is no binding, or when the engine can't name it. An answer for a binding since replaced is dropped. */
export function useBindingKeys(binding: HotkeyBinding | null | undefined) {
  const key = JSON.stringify(binding ?? null);
  const [keys, setKeys] = useState<string[]>(() => named.get(key) ?? []);
  useEffect(() => {
    if (!binding) { setKeys([]); return; }
    const known = named.get(key);
    if (known) setKeys(known);
    let live = true;
    nameBindingKeys(binding).then(
      next => { if (live) setKeys(next); },
      () => { if (live) setKeys([]); },
    );
    return () => { live = false; };
  }, [key]); // eslint-disable-line react-hooks/exhaustive-deps
  return keys;
}
