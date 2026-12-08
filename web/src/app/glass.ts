// The main window's glass. The page follows the system's glass settings (lib/glass.ts) and, in the app on macOS 26
// and later, tells native where its sidebar is so the system's own Liquid Glass sits behind it (WindowGlass in
// Sources/Sayzen/VoiceGlass.swift). <html data-glass="native"> marks that; elsewhere it is "page".
import { useEffect, useSyncExternalStore, type RefObject } from "react";
import { invoke, listen } from "@/lib/bridge";
import { applyGlassLook } from "@/lib/glass";

/** WebCoordinator `get_system_glass` and the "system-glass-changed" event. */
type SystemGlass = { native?: boolean; look?: unknown };

let native = false;
const listeners = new Set<() => void>();

function apply(value: SystemGlass | null | undefined) {
  if (!value) return;
  applyGlassLook(value.look);
  const root = document.documentElement;
  root.dataset.glass = value.native === true ? "native" : "page";
  try { localStorage.setItem("sayzen:glass-look", JSON.stringify(value.look ?? null)); } catch { /* private mode */ }
  if (native !== (value.native === true)) { native = value.native === true; listeners.forEach(listener => listener()); }
}

/** Reads the system's glass settings now and follows every change. */
export function installSystemGlass() {
  document.documentElement.dataset.glass ??= "page";
  invoke<SystemGlass>("get_system_glass").then(apply, () => {});
  listen<SystemGlass>("system-glass-changed", apply);
}

const useNativeGlass = () => useSyncExternalStore(listener => { listeners.add(listener); return () => listeners.delete(listener); }, () => native);

/** Reports an element's shape to native, which places the system's glass behind it, while native glass is on. */
export function useWindowGlass(name: "sidebar", ref: RefObject<HTMLElement | null>) {
  const on = useNativeGlass();
  useEffect(() => {
    const element = ref.current;
    if (!on || !element) return;
    let last = "";
    const report = () => {
      const rect = element.getBoundingClientRect();
      const radius = parseFloat(getComputedStyle(element).borderTopLeftRadius) || 0;
      const shape = { x: rect.left, y: rect.top, width: rect.width, height: rect.height, radius };
      const key = JSON.stringify(shape);
      if (key === last) return;
      last = key;
      invoke("window_glass", { [name]: shape }).catch(() => {});
    };
    report();
    const observer = new ResizeObserver(report);
    observer.observe(element);
    observer.observe(document.documentElement);
    return () => { observer.disconnect(); invoke("window_glass", {}).catch(() => {}); };
  }, [on, name, ref]);
}
