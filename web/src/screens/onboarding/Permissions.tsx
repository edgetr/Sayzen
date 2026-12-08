import { useCallback, useState, type ReactNode } from "react";
import { useTranslation } from "react-i18next";
import { RiComputerLine, RiCursorLine, RiKeyboardLine, RiMicLine } from "@remixicon/react";
import { invoke, platform } from "@/lib/bridge";
import { Button, Callout, SettingRow } from "@/ui";
import { FnKeyNotice } from "@/screens/settings/FnKeyNotice";
import { Done, StepFooter, StepFrame, useAction } from "./parts";
import { Confirm } from "./motion";
import { useRecheck, type Permissions } from "./engine";
import type { StepProps } from "./index";

type Kind = "microphone" | "accessibility" | "input_monitoring" | "screen_recording";
const requests: Record<Kind, string> = {
  microphone: "request_microphone_permission",
  accessibility: "request_accessibility_permission",
  input_monitoring: "request_input_monitoring_permission",
  screen_recording: "request_screen_recording_permission",
};
const icons: Record<Kind, ReactNode> = {
  microphone: <RiMicLine size={20} />, accessibility: <RiCursorLine size={20} />, input_monitoring: <RiKeyboardLine size={20} />,
  screen_recording: <RiComputerLine size={20} />,
};
/** Needed to continue. Screen Recording is optional: without it, Commands just don't see the screen. */
const required: Kind[] = platform() === "windows" ? ["microphone"] : ["microphone", "accessibility", "input_monitoring"];
const shown: Kind[] = platform() === "windows" ? required : [...required, "screen_recording"];

/** Live permission status, checked again every moment and whenever the window comes back to the front. */
export function usePermissions() {
  const [permissions, setPermissions] = useState<Permissions>();
  const [failed, setFailed] = useState(false);
  const check = useCallback(() => {
    invoke<Permissions>("check_permissions").then(value => { setPermissions(value); setFailed(false); }, () => setFailed(true));
  }, []);
  useRecheck(check);
  return { permissions, failed, check };
}

export function PermissionsStep({ next, back }: StepProps) {
  const { t } = useTranslation("onboarding");
  const { permissions, failed, check } = usePermissions();
  const { error, run } = useAction();
  const [asked, setAsked] = useState<Set<Kind>>(new Set());

  const granted = (kind: Kind) => !!permissions?.[kind];
  const allGranted = !!permissions && required.every(granted);

  const request = (kind: Kind) => run(async () => {
    setAsked(previous => new Set(previous).add(kind));
    await invoke(requests[kind]);
    check();
  });

  // The first press shows macOS's own prompt; once it has been answered, only System Settings can change it.
  const label = (kind: Kind) => platform() === "windows" ? t("permissions.open_settings") : kind === "microphone" && !permissions?.microphone_denied && !asked.has(kind) ? t("permissions.allow")
    : (kind === "input_monitoring" || kind === "screen_recording") && !asked.has(kind) ? t("permissions.allow") : t("permissions.open_settings");

  return (
    <StepFrame
      title={t("permissions.title")}
      footer={
        <StepFooter onBack={back}>
          {!allGranted && <Button variant="ghost" onClick={next}>{t("skip")}</Button>}
          <Button variant="primary" disabled={!allGranted} onClick={next}>{t("continue")}</Button>
        </StepFooter>
      }
    >
      <div className="divide-y divide-line overflow-hidden rounded-[12px] border border-line bg-raised" aria-live="polite">
        {shown.map(kind => (
          <SettingRow
            key={kind}
            icon={icons[kind]}
            title={t(`permissions.${kind}.title`)}
            description={t(`permissions.${kind}.body`)}
            control={permissions === undefined ? null : (
              <Confirm done={granted(kind)} className="min-h-8" confirmation={animate => <Done animate={animate}>{t("permissions.allowed")}</Done>}>
                <Button size="sm" onClick={() => request(kind)} aria-label={`${label(kind)}: ${t(`permissions.${kind}.title`)}`}>{label(kind)}</Button>
              </Confirm>
            )}
          />
        ))}
      </div>
      {/* fn is the default dictation key; macOS may take it first (emoji, input source). */}
      <FnKeyNotice />
      {error && <Callout tone="danger" action={<Button size="sm" onClick={check}>{t("retry")}</Button>}>{error}</Callout>}
      {failed && !error && <Callout tone="danger" action={<Button size="sm" onClick={check}>{t("retry")}</Button>}>{t("permissions.check_failed")}</Callout>}
    </StepFrame>
  );
}
