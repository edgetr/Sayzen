import { useCallback, useEffect, useState } from "react";
import { useNavigation } from "@/app/navigation";
import { invoke } from "@/lib/bridge";
import { useFnKeyUsage } from "@/lib/dictationShortcut";
import { useSettings } from "@/lib/settings";
import { useBindingKeys } from "@/lib/useBindingKeys";
import { useNative } from "@/lib/useNative";
import { Button, Kbd, LoadError, Section, SettingRow, Toggle } from "@/ui";
import { useBusy, useRun, useT } from "./parts";
import { AccessHelp } from "./AccessHelp";
import { ApiKey, providerNames, useProviderSettings } from "./Providers";

/** The app's own opt-in is independent of both macOS permissions. */
export type ComputerStatus = { enabled: boolean; accessibility: boolean; screen: boolean; ready: boolean };
type Permission = "accessibility" | "screen_recording" | "microphone";

export function ComputerUse() {
  const { t } = useT();
  const { go } = useNavigation();
  const run = useRun();
  const [busy, during] = useBusy();
  const { settings } = useSettings();
  const { usage } = useFnKeyUsage();
  const conversation = usage?.persistent_command_ready === false ? undefined : settings?.hotkeys?.persistent_command;
  const keys = useBindingKeys(conversation);
  const { data: provider, reload: reloadProvider, error: providerError } = useProviderSettings();
  const { data: permissions, error: permissionError, reload: checkPermissions } = useNative<{ microphone: boolean; microphone_denied: boolean }>("check_permissions", {}, ["mac-access-changed"]);
  const { data, error, reload, setData } = useNative<ComputerStatus>("computer_status", {}, ["settings-changed", "mac-access-changed"]);
  const [requested, setRequested] = useState<Permission>();
  const refresh = useCallback(() => { reload(); checkPermissions(); }, [reload, checkPermissions]);
  // macOS can report the grant after the prompt closes, without a focus event. Recheck once
  // after that delay and whenever the person returns from System Settings.
  useEffect(() => {
    const timer = requested && window.setTimeout(refresh, 2000);
    window.addEventListener("focus", refresh);
    return () => { window.clearTimeout(timer); window.removeEventListener("focus", refresh); };
  }, [refresh, requested]);
  if (providerError) return <div className="mb-8"><LoadError error={providerError} onRetry={reloadProvider} /></div>;
  if (!data || !provider) return error ? <div className="mb-8"><LoadError error={error} onRetry={reload} /></div> : null;

  const configure = (enabled: boolean) => during("toggle", () => run(async () => {
    setData(await invoke<ComputerStatus>("computer_set_enabled", { enabled }));
  }));
  const permission = (kind: Permission) => during(kind, () => run(async () => {
    setRequested(undefined);
    const granted = await invoke<boolean>(`request_${kind}_permission`);
    if (!granted) setRequested(kind);
    refresh();
  }));
  const sample = () => during("sample", () => run(async () => {
    try { await invoke<ComputerStatus>("computer_try"); }
    finally { refresh(); }
  }));
  const selected = provider.assistant_orchestrator_provider ?? provider.llm_provider;
  // Key changes arrive with the provider settings, independently of the app settings.
  const hasKey = provider[`has_${selected}_key`];
  const canUse = !error && data.accessibility && hasKey;
  const name = providerNames[selected];
  const missingModel = !provider.model_ready && (provider.model_files === "missing" || provider.model_files === "incomplete");
  const allow = (kind: Permission) => {
    const openSettings = requested === kind || (kind === "microphone" && permissions?.microphone_denied);
    const label = t(kind === "accessibility" ? "privacy.guide" : openSettings ? "computer.open_settings" : "privacy.allow");
    return <Button size="sm" aria-label={kind === "accessibility" ? label : `${label} ${t(`privacy.${kind}`)}`} loading={busy === kind}
      disabled={!!busy} onClick={() => permission(kind)}>{label}</Button>;
  };
  return <>
    {!hasKey && (
      <Section title={t("computer.provider")} description={t("computer.free")}>
        {/* A provider change must discard any draft before showing the next form. */}
        <ApiKey key={selected} provider={selected} saved={false} onChanged={reloadProvider}
          missingTitle={t("computer.key", { provider: name })} />
      </Section>
    )}
    <Section title={t("computer.title")}>
      <SettingRow
        title={t("computer.control")}
        description={t("computer.scope")}
        control={<Toggle checked={data.enabled} disabled={busy === "toggle" || (!data.enabled && !canUse)}
          label={t("computer.control")} onChange={configure} />}
      >
        <div className="space-y-1 text-[13px] leading-5 text-ink-2">
          <p>{t("computer.privacy", { provider: name })}</p>
          <p>{t(!data.enabled && !data.screen && settings?.commands_see_screen ? "computer.commands_off" : "computer.commands")}</p>
        </div>
      </SettingRow>
      {error || permissionError ? (
        <LoadError error={error ?? permissionError!} onRetry={refresh} />
      ) : !hasKey ? null : !data.accessibility ? (
        <SettingRow title={t("computer.access")} description={t("computer.access_note")} control={allow("accessibility")}>
          <AccessHelp refresh={refresh} />
        </SettingRow>
      ) : data.enabled && permissions?.microphone === false ? (
        <SettingRow title={t("computer.mic")} description={t("computer.mic_note")} control={allow("microphone")} />
      ) : data.enabled && missingModel ? (
        <SettingRow title={t("computer.speech")} description={t("computer.speech_note")}
          control={<Button size="sm" onClick={() => go("settings", "dictation")}>{t("nav.dictation")}</Button>} />
      ) : data.enabled && (
        <SettingRow title={t("computer.sample")} description={t("computer.sample_note")}
          control={<Button size="sm" loading={busy === "sample"} disabled={!!busy} onClick={sample}>{t("computer.open")}</Button>}>
          <div className="space-y-2 text-[13px] leading-5">
            <p className="flex flex-wrap items-center gap-1.5 text-ink-2">
              {keys.length ? <>
                {keys.map(key => <Kbd key={key}>{key}</Kbd>)}
                {t(conversation?.activation === "double_tap_toggle" ? "computer.double" : "computer.press")}
              </> : t("computer.talk")}
            </p>
            <div className="space-y-1 border-l-2 border-line-strong pl-3 text-ink" data-selectable>
              <p>{t("computer.show")}</p>
              <p>{t("computer.change")}</p>
              <p>{t("computer.correct")}</p>
            </div>
            <p className="text-muted">{t("computer.stop")}</p>
            <p className="pt-1 text-ink-2">{t("computer.background")}</p>
            <p className="border-l-2 border-line-strong pl-3 text-ink" data-selectable>{t("computer.replace")}</p>
          </div>
        </SettingRow>
      )}
      {data.enabled && (
        <SettingRow title={t("computer.drawing")} description={t("computer.drawing_note")}>
          <div className="space-y-1 border-l-2 border-line-strong pl-3 text-[13px] leading-5 text-ink" data-selectable>
            <p>{t("computer.circle")}</p>
            <p>{t("computer.explain")}</p>
            <p>{t("computer.sketch")}</p>
          </div>
          <p className="mt-2 text-[13px] leading-5 text-muted">{t("computer.copy")}</p>
        </SettingRow>
      )}
      {data.enabled && !data.screen && (
        <SettingRow title={t("computer.pictures")} description={t("computer.pictures_note")} control={allow("screen_recording")} />
      )}
    </Section>
  </>;
}
