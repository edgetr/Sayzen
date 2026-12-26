import { useCallback, useEffect, useRef, useState } from "react";
import { invoke, listen, platform } from "./bridge";
import type { Settings } from "./settings";

/** Swift: FnKeyUsage.payload, from the engine's `get_fn_key_usage`. */
export type FnKeyUsage = {
  /** What macOS does with a lone fn press (System Settings › Keyboard › "Press 🌐 key to"). */
  usage: "do_nothing" | "change_input_source" | "emoji_and_symbols" | "start_dictation" | "system_default" | "unknown";
  /** Whether a Sayzen shortcut is fn alone. */
  fn_shortcut: boolean;
  /** Both: macOS may take fn before Sayzen sees it. */
  conflict: boolean;
  /** Whether the global shortcut listener runs (it needs Accessibility). */
  listener_ready: boolean;
  accessibility?: boolean;
  input_monitoring?: boolean;
  /** Registered shortcuts can still work through Carbon without the listener. */
  push_to_talk_ready?: boolean;
  persistent_ready?: boolean;
  command_ready?: boolean;
  persistent_command_ready?: boolean;
};

/** The fn key setting, read again whenever the window comes back to the front or the shortcuts change. */
export function useFnKeyUsage() {
  const [usage, setUsage] = useState<FnKeyUsage>();
  const generation = useRef(0);
  const check = useCallback(() => {
    if (platform() === "windows") return;
    const request = ++generation.current;
    invoke<FnKeyUsage>("get_fn_key_usage").then(value => {
      if (request === generation.current) setUsage(value);
    }, () => {});
  }, []);
  useEffect(() => {
    check();
    const onVisible = () => { if (document.visibilityState === "visible") check(); };
    window.addEventListener("focus", check);
    document.addEventListener("visibilitychange", onVisible);
    const stop = listen("settings-changed", check);
    const access = listen("mac-access-changed", check);
    return () => { window.removeEventListener("focus", check); document.removeEventListener("visibilitychange", onVisible); stop(); access(); };
  }, [check]);
  return { usage, check };
}

/** Prefer the held shortcut, unless only the hands-free one works. An older engine that
 *  doesn't report a slot's availability can't rule out a registered custom shortcut. */
export function dictationShortcut(hotkeys: Settings["hotkeys"] | undefined, usage?: FnKeyUsage) {
  const toggle = hotkeys?.persistent && (!hotkeys.push_to_talk
    || (usage?.push_to_talk_ready === false && usage.persistent_ready));
  const slot = toggle ? "persistent" : "push_to_talk";
  const binding = hotkeys?.[slot];
  const ready = toggle ? usage?.persistent_ready : usage?.push_to_talk_ready;
  const usesFn = binding && (binding.primary_keycode === 63 || !!(binding.required_flags & 0x800000));
  const unavailable = !!binding && (ready === false || (ready === undefined && (usesFn || platform() === "windows") && usage?.listener_ready === false));
  return { slot, binding, unavailable } as const;
}
