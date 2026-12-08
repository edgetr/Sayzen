import { useCallback, useEffect, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { RiRestartLine } from "@remixicon/react";
import { invoke, platform } from "@/lib/bridge";
import { useSettings } from "@/lib/settings";
import { Button, Callout, Card, TextArea } from "@/ui";
import { Done, Keys, StepFooter, StepFrame, useAction } from "./parts";
import { useBindingKeys } from "@/lib/useBindingKeys";
import type { Permissions } from "./engine";
import { useProviderSettings } from "./Model";
import { CaptureDialog } from "@/screens/settings/Hotkeys";
import type { StepProps } from "./index";

export function TryIt({ next, back, goTo }: StepProps) {
  const { t } = useTranslation("onboarding");
  const { settings } = useSettings();
  const keys = useBindingKeys(settings?.hotkeys?.push_to_talk);
  const { settings: provider } = useProviderSettings();
  const [listening, setListening] = useState<boolean>();
  const [permissions, setPermissions] = useState<Permissions>();
  const [text, setText] = useState("");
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
    setListening(result.hotkey_listener_ready);
    setPermissions(granted);
  }), [run]);

  useEffect(() => { check(); }, [check]);
  // Coming back from System Settings: look again.
  useEffect(() => {
    if (listening !== false) return;
    window.addEventListener("focus", check);
    return () => window.removeEventListener("focus", check);
  }, [listening, check]);
  // Dictation lands in the focused field, so the field starts focused.
  useEffect(() => { field.current?.focus(); }, []);

  const missingPermission = !!permissions && (platform() === "windows" ? !permissions.microphone : (!permissions.accessibility || permissions.input_monitoring === false));
  const modelMissing = !!provider && !provider.model_ready && provider.model_state !== "loading" && provider.model_state !== "downloading";
  const tried = text.trim().length > 0;

  return (
    <StepFrame
      title={t("tryit.title")}
      footer={
        <StepFooter onBack={back}>
          {!tried && <Button variant="ghost" onClick={next}>{t("skip")}</Button>}
          <Button variant="primary" disabled={!tried} onClick={next}>{t("continue")}</Button>
        </StepFooter>
      }
    >
      <Card className="!p-7">
        <div className="mb-5 flex items-center justify-between gap-4">
          <div className="flex items-center gap-3 text-[15px] text-ink">
            <Keys keys={keys} large />
            <span>{t("tryit.instruction")}</span>
            <Button size="sm" variant="ghost" onClick={() => setChangingKey(true)}>{t("tryit.change_key")}</Button>
          </div>
          <div aria-live="polite">{tried && <Done>{t("tryit.worked")}</Done>}</div>
        </div>
        <TextArea
          ref={field}
          value={text}
          onChange={event => setText(event.target.value)}
          placeholder={t("tryit.placeholder")}
          aria-label={t("tryit.field")}
          className="min-h-[150px] resize-none !rounded-[10px] !px-4 !py-3.5 !text-[18px]"
        />
      </Card>
      {modelMissing && (
        <Callout tone="warning" action={<Button size="sm" onClick={() => goTo("model")}>{t("tryit.to_model")}</Button>}>{t("tryit.no_model")}</Callout>
      )}
      {listening === false && (missingPermission ? (
        <Callout tone="warning" action={<Button size="sm" onClick={() => goTo("permissions")}>{t("tryit.to_permissions")}</Button>}>{t("tryit.needs_permissions")}</Callout>
      ) : (
        <Callout
          tone="warning"
          title={t("tryit.not_listening")}
          action={
            <span className="flex gap-2">
              <Button size="sm" variant="ghost" loading={busy} onClick={check}>{t("tryit.check_again")}</Button>
              <Button size="sm" icon={<RiRestartLine size={15} />} onClick={() => { invoke("app_restart").catch(() => {}); }}>{t("tryit.restart")}</Button>
            </span>
          }
        >
          {t("tryit.restart_note")}
        </Callout>
      ))}
      {error && <Callout tone="danger" action={<Button size="sm" onClick={check}>{t("retry")}</Button>}>{error}</Callout>}
      {changingKey && <CaptureDialog slot="push_to_talk" onClose={() => { setChangingKey(false); field.current?.focus(); }} />}
    </StepFrame>
  );
}
