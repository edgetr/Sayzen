import { useCallback, useEffect, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { RiRestartLine } from "@remixicon/react";
import { invoke, listen, platform } from "@/lib/bridge";
import { dictationShortcut, type FnKeyUsage } from "@/lib/dictationShortcut";
import { useSettings } from "@/lib/settings";
import { Button, Callout, Card, TextArea } from "@/ui";
import { Done, Keys, StepFooter, StepFrame, useAction } from "./parts";
import { useBindingKeys } from "@/lib/useBindingKeys";
import type { Permissions } from "./engine";
import { useProviderSettings } from "./Model";
import { allowsDictation } from "./Permissions";
import { CaptureDialog } from "@/screens/settings/Hotkeys";
import type { StepProps } from "./index";

export function TryIt({ next, back, goTo, onFinish }: StepProps & { onFinish: () => Promise<void> }) {
  const { t } = useTranslation("onboarding");
  const { settings } = useSettings();
  const [usage, setUsage] = useState<FnKeyUsage>();
  const { slot, binding, unavailable } = dictationShortcut(settings?.hotkeys, usage);
  const keys = useBindingKeys(binding);
  const { settings: provider } = useProviderSettings();
  const [listening, setListening] = useState<boolean>();
  const [permissions, setPermissions] = useState<Permissions>();
  const [text, setText] = useState("");
  const [dictated, setDictated] = useState(false);
  const { error, run, busy } = useAction();
  const field = useRef<HTMLTextAreaElement>(null);
  // The dictation key can be changed right here, with the same dialog as Settings › Dictation › Shortcuts.
  const [changingKey, setChangingKey] = useState(false);

  // Tells the engine onboarding reached this step; it starts the shortcut listener and says whether it runs.
  const check = useCallback(() => run(async () => {
    const [result, granted] = await Promise.all([
      invoke<{ hotkey_listener_ready: boolean }>("mark_onboarding_reached_tryit"),
      invoke<Permissions>("check_permissions"),
    ]);
    // On first launch the event tap starts at this step. Check the registered slots
    // only after the engine has started it.
    if (platform() === "macos") setUsage(await invoke<FnKeyUsage>("get_fn_key_usage"));
    setListening(result.hotkey_listener_ready);
    setPermissions(granted);
  }), [run]);

  useEffect(() => {
    if (changingKey) return;
    check();
    // Run after the shortcut dialog returns focus to its trigger, so dictation lands in the field.
    field.current?.focus();
  }, [check, changingKey]);
  // Coming back from System Settings: look again.
  useEffect(() => {
    window.addEventListener("focus", check);
    return () => window.removeEventListener("focus", check);
  }, [check]);
  // The app inserts a native dictation at the caret. Pasting or typing here isn't proof the shortcut works.
  useEffect(() => listen<{ text?: string }>("dictation-text", payload => {
    const target = field.current, words = payload?.text?.trim();
    if (words && target && target === document.activeElement) queueMicrotask(() => {
      if (target.value.includes(words)) setDictated(true);
    });
  }), []);

  const missingPermission = !!permissions && !allowsDictation(permissions);
  const permissionHint = !permissions?.microphone ? "microphone.denied"
    : !permissions.accessibility && permissions.input_monitoring ? "tryit.needs_accessibility"
    : permissions.accessibility ? "tryit.needs_input_monitoring" : "tryit.needs_permissions";
  const modelMissing = !!provider && !provider.model_ready && provider.model_state !== "loading" && provider.model_state !== "downloading";
  const tried = text.trim().length > 0;
  // A real first dictation is enough to start. Keep Assistant and imports a visible choice.
  const ready = tried && dictated && !missingPermission && !modelMissing && !!binding && !unavailable;
  const instruction = !binding ? "no_key" : unavailable ? "unavailable" : slot === "persistent"
    ? binding.activation === "double_tap_toggle" ? "toggle_double" : "toggle"
    : binding.activation === "double_tap_hold" ? "double" : "instruction";

  return (
    <StepFrame
      title={t("tryit.title")}
      footer={
        <StepFooter onBack={back}>
          {ready ? <>
            <Button disabled={busy} onClick={next}>{t("tryit.options")}</Button>
            <Button variant="primary" loading={busy} onClick={() => run(onFinish)}>{t("tryit.finish")}</Button>
          </> : <>
            {!tried && <Button variant="ghost" onClick={next}>{t("skip")}</Button>}
            <Button variant="primary" disabled={!tried} onClick={next}>{t("continue")}</Button>
          </>}
        </StepFooter>
      }
    >
      <Card className="!p-7">
        <div className="mb-5 flex items-center justify-between gap-4">
          <div className="flex flex-wrap items-center gap-3 text-[15px] text-ink">
            {!unavailable && <Keys keys={keys} large />}
            <span>{t(`tryit.${instruction}`)}</span>
            <Button size="sm" variant="ghost" onClick={() => setChangingKey(true)}>{t(binding ? "tryit.change_key" : "tryit.choose_key")}</Button>
          </div>
          <div aria-live="polite">{tried && dictated && <Done>{t("tryit.worked")}</Done>}</div>
        </div>
        <TextArea
          ref={field}
          value={text}
          onChange={event => { setText(event.target.value); if (!event.target.value.trim()) setDictated(false); }}
          placeholder={unavailable ? undefined : t("tryit.placeholder")}
          aria-label={t("tryit.field")}
          className="min-h-[150px] resize-none !rounded-[10px] !px-4 !py-3.5 !text-[18px]"
        />
      </Card>
      {modelMissing && (
        <Callout tone="warning" action={<Button size="sm" onClick={() => goTo("model")}>{t("tryit.to_model")}</Button>}>{t("tryit.no_model")}</Callout>
      )}
      {missingPermission ? (
        <Callout tone="warning" action={<Button size="sm" onClick={() => goTo("permissions")}>{t("tryit.to_permissions")}</Button>}>{t(permissionHint)}</Callout>
      ) : binding && (unavailable || (platform() === "windows" && listening === false)) && (
        <Callout
          tone="warning"
          title={t("tryit.not_listening")}
          action={
            <span className="flex gap-2">
              <Button size="sm" variant="ghost" loading={busy} onClick={check}>{t("tryit.check_again")}</Button>
              <Button size="sm" icon={<RiRestartLine size={15} />} onClick={() => run(() => invoke("app_restart"))}>{t("tryit.restart")}</Button>
            </span>
          }
        >
          {t("tryit.restart_note")}
        </Callout>
      )}
      {error && <Callout tone="danger" action={!ready && <Button size="sm" onClick={check}>{t("retry")}</Button>}>{error}</Callout>}
      {changingKey && <CaptureDialog slot={slot} onClose={() => setChangingKey(false)} />}
    </StepFrame>
  );
}
