import { useCallback, useEffect, useState } from "react";
import { useTranslation } from "react-i18next";
import { invoke, listen, platform } from "@/lib/bridge";
import { Button, Callout, cx } from "@/ui";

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
};

const keyboardSettings = "x-apple.systempreferences:com.apple.Keyboard-Settings.extension";
const accessibilitySettings = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility";

/** The fn key setting, read again whenever the window comes back to the front or the shortcuts change. */
export function useFnKeyUsage() {
  const [usage, setUsage] = useState<FnKeyUsage>();
  const check = useCallback(() => { if (platform() === "windows") return; invoke<FnKeyUsage>("get_fn_key_usage").then(setUsage, () => {}); }, []);
  useEffect(() => {
    check();
    const onVisible = () => { if (document.visibilityState === "visible") check(); };
    window.addEventListener("focus", check);
    document.addEventListener("visibilitychange", onVisible);
    const stop = listen("settings-changed", check);
    return () => { window.removeEventListener("focus", check); document.removeEventListener("visibilitychange", onVisible); stop(); };
  }, [check]);
  return usage;
}

/** One calm line when macOS also acts on fn while fn is a Sayzen shortcut; optionally, when shortcuts cannot listen. */
export function FnKeyNotice({ showListener = false, className }: { showListener?: boolean; className?: string }) {
  const { t } = useTranslation("settings");
  const usage = useFnKeyUsage();
  const open = (url: string) => { invoke("open_external", { url }).catch(() => {}); };
  const listenerOff = showListener && !!usage && !usage.listener_ready;
  if (platform() === "windows" || !usage || (!listenerOff && !usage.conflict)) return null;
  return (
    <div className={cx("flex flex-col gap-3", className)} aria-live="polite">
      {listenerOff && (
        <Callout tone="warning" title={t("fn_key.listener_off_title")}
          action={<Button size="sm" onClick={() => open(accessibilitySettings)}>{t("fn_key.open_accessibility")}</Button>}>
          {t("fn_key.listener_off")}
        </Callout>
      )}
      {usage.conflict && (
        <Callout action={<Button size="sm" onClick={() => open(keyboardSettings)}>{t("fn_key.open")}</Button>}>
          {t(`fn_key.${usage.usage === "unknown" ? "system_default" : usage.usage}`)}
        </Callout>
      )}
    </div>
  );
}
