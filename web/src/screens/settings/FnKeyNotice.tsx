import { useTranslation } from "react-i18next";
import { invoke, platform } from "@/lib/bridge";
import { useFnKeyUsage } from "@/lib/dictationShortcut";
import { useSettings } from "@/lib/settings";
import { useRun } from "./parts";
import { Button, Callout, cx } from "@/ui";

const keyboardSettings = "x-apple.systempreferences:com.apple.Keyboard-Settings.extension";

/** One calm line when macOS also acts on fn while fn is a Sayzen shortcut; optionally, when shortcuts cannot listen. */
export function FnKeyNotice({ showListener = false, className }: { showListener?: boolean; className?: string }) {
  const { t } = useTranslation("settings");
  const { usage, check } = useFnKeyUsage();
  const { settings } = useSettings();
  const run = useRun();
  const open = (url: string) => { invoke("open_external", { url }).catch(() => {}); };
  const listenerOff = showListener && !!usage && !usage.listener_ready && (
    (["push_to_talk", "persistent", "command", "persistent_command"] as const)
      .some(slot => settings?.hotkeys?.[slot] && usage[`${slot}_ready`] === false)
  );
  const permission = usage?.accessibility === false ? "accessibility" : usage?.input_monitoring === false ? "input_monitoring" : null;
  const retry = () => run(async () => {
    if (permission) await invoke(`request_${permission}_permission`);
    check();
  });
  if (platform() === "windows" || !usage || (!listenerOff && !usage.conflict)) return null;
  return (
    <div className={cx("flex flex-col gap-3", className)} aria-live="polite">
      {listenerOff && (
        <Callout tone="warning" title={t("fn_key.listener_off_title")}
          action={<Button size="sm" onClick={retry}>{t(permission === "accessibility" ? "privacy.guide" : permission ? "privacy.allow" : "privacy.check")}</Button>}>
          {t(permission === "accessibility" ? "fn_key.listener_off" : permission ? "fn_key.input" : "fn_key.retry")}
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
