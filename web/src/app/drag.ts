import { invoke } from "@/lib/bridge";

/** Areas marked data-drag move the window, like a title bar. Buttons and fields inside them still work. */
export function installWindowDragging() {
  window.addEventListener("mousedown", event => {
    if (event.button !== 0 || event.detail > 1) return;
    const target = event.target as HTMLElement | null;
    if (!target?.closest("[data-drag]") || target.closest("button, a, input, textarea, select, [role=button], [data-no-drag]")) return;
    invoke("window_start_drag").catch(() => {});
  });
}
