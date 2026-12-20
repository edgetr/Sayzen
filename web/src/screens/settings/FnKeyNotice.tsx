import { useTranslation } from "react-i18next";
import { invoke, platform } from "@/lib/bridge";
import { useFnKeyUsage } from "@/lib/dictationShortcut";
import { Button, Callout, cx } from "@/ui";

const keyboardSettings = "x-apple.systempreferences:com.apple.Keyboard-Settings.extension";
const accessibilitySettings = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility";

/** One calm line when macOS also acts on fn while fn is a Sayzen shortcut; optionally, when shortcuts cannot listen. */
export function FnKeyNotice({ showListener = false, className }: { showListener?: boolean; className?: string }) {
  const { t } = useTranslation("settings");
  const { usage } = useFnKeyUsage();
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
