import { invoke, platform } from "@/lib/bridge";
import { useSettings } from "@/lib/settings";
import { useNative } from "@/lib/useNative";
import { Button, LoadError, Section, Select, SettingRow } from "@/ui";
import { PreferenceRow, SectionLoading, useRun, useT } from "./parts";

/** Swift: WebCoordinator.annotateStatus(). `annotate` is the island's (AnnotateController.snapshot). */
export type AnnotateStatus = {
  enabled: boolean;
  max_seconds: number;
  choices: number[];
  annotate: { state: "recording" | "processing" | "ready" | "confirm" | "failed"; startedAtMs?: number } | null;
};

const statusLabel = {
  recording: "annotate.recording_now",
  processing: "annotate.processing_now",
  ready: "annotate.result_now",
  confirm: "annotate.result_now",
  failed: "annotate.failed_now",
} as const;

/** Annotate: how to start, the longest recording, and what happens to what's captured. */
export default function Annotate() {
  const { t } = useT();
  const run = useRun();
  const { settings, update } = useSettings();
  const { data: status, error, reload } = useNative<AnnotateStatus>("annotate_status", {}, ["annotate-changed", "settings-changed"], "live");
  if (!status && !error) return <SectionLoading />;
  const enabled = settings?.annotate_enabled ?? true;
  const live = error ? null : status?.annotate;
  const length = String(settings?.annotate_max_seconds ?? status?.max_seconds ?? 180);
  return (
    <>
      {error && <div role="alert" className="mb-6"><LoadError error={{ message: t("annotate.status_unavailable") }} onRetry={reload} /></div>}
      {live && (
        <Section title={t("annotate.now")}>
          <SettingRow
            title={t(statusLabel[live.state])}
            hint={live.state === "recording" ? t("annotate.pen_hint") : undefined}
            control={live.state === "recording" ? <>
              <Button size="sm" onClick={() => run(async () => { await invoke("annotate_stop"); reload(); })}>{t("annotate.stop")}</Button>
              <Button size="sm" variant="ghost" onClick={() => run(async () => { await invoke("annotate_discard"); reload(); })}>{t("annotate.discard")}</Button>
            </> : undefined}
          />
        </Section>
      )}
      <Section description={t("annotate.privacy_note")}>
        <PreferenceRow name="annotate_enabled" title={t("annotate.enable")} hint={t("annotate.enable_note")} />
        {enabled && !error && !live && <SettingRow
          title={t("annotate.start_title")}
          hint={t(platform() === "macos" ? "annotate.voice" : "annotate.start_note")}
          control={<Button size="sm" onClick={() => run(async () => { await invoke("annotate_start"); reload(); })}>{t("annotate.start")}</Button>}
        />}
        {enabled && <SettingRow
          title={t("annotate.length")}
          control={<Select aria-label={t("annotate.length")} className="!w-[180px]" value={length} disabled={!settings}
            onChange={event => run(() => update({ type: "set_annotate_length", seconds: Number(event.target.value) as 60 | 120 | 180 | 300 }))}
            options={(status?.choices ?? [60, 120, 180, 300]).map(value => ({ value: String(value), label: t(`annotate.lengths.${value}`) }))} />}
        />}
      </Section>
    </>
  );
}
