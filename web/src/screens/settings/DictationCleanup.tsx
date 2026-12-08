import { RiExternalLinkLine } from "@remixicon/react";
import { invoke, platform } from "@/lib/bridge";
import { Button, Callout, Section, SettingRow } from "@/ui";
import { Choice, useRun, useT } from "./parts";
import type { CleanupEngine, ProviderSettings } from "./Providers";

/** System Settings › Apple Intelligence & Siri (its extension's bundle ID). */
const intelligenceSettings = "x-apple.systempreferences:com.apple.Siri-Settings.extension";

/**
 * Which model cleans up dictation: Apple Intelligence on this Mac (the default, free) or the person's AI provider.
 * Swift: CleanupEngine and OnDeviceAvailability. Windows has only the provider, so the choice isn't shown there.
 */
export function DictationCleanup({ settings, onSaved }: { settings?: ProviderSettings; onSaved: (next: ProviderSettings) => void }) {
  const { t } = useT();
  const run = useRun();
  if (platform() === "windows") return null;
  const engine: CleanupEngine = settings?.cleanup_engine ?? "on_device";
  const reason = settings?.on_device && !settings.on_device.available ? settings.on_device.reason ?? "not_ready" : null;
  const hasKey = settings ? settings[`has_${settings.llm_provider}_key`] : false;
  const choose = (cleanup_engine: CleanupEngine) =>
    run(async () => onSaved(await invoke<ProviderSettings>("sayzen_save_provider_settings", { settings: { cleanup_engine } })));
  return (
    <Section title={t("ai.cleanup.title")}>
      <SettingRow
        title={t("ai.cleanup.engine")}
        description={t(engine === "on_device" ? "ai.cleanup.on_device_note" : "ai.cleanup.provider_note")}
        control={
          <Choice<CleanupEngine>
            label={t("ai.cleanup.engine")}
            value={settings ? engine : undefined}
            onChange={choose}
            options={[{ value: "on_device", label: t("ai.cleanup.on_device") }, { value: "provider", label: t("ai.cleanup.provider") }]}
          />
        }
      >
        {engine === "on_device" && reason ? (
          <Callout
            action={reason === "not_enabled" ? (
              <Button size="sm" icon={<RiExternalLinkLine size={15} />} className="flex-row-reverse"
                onClick={() => invoke("open_external", { url: intelligenceSettings }).catch(() => {})}>
                {t("ai.cleanup.open_settings")}
              </Button>
            ) : undefined}
          >
            {t(`ai.cleanup.reasons.${reason}`)} {t(hasKey ? "ai.cleanup.meanwhile_provider" : "ai.cleanup.meanwhile_local")}
          </Callout>
        ) : engine === "provider" && !hasKey ? (
          <Callout>{t("ai.cleanup.provider_no_key")}</Callout>
        ) : undefined}
      </SettingRow>
    </Section>
  );
}
