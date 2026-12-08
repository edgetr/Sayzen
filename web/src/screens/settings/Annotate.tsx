import { invoke } from "@/lib/bridge";
import { useSettings } from "@/lib/settings";
import { useBindingKeys } from "@/lib/useBindingKeys";
import { useAnswered, useNative } from "@/lib/useNative";
import { Button, Kbd, Section, Select, SettingRow } from "@/ui";
import { PreferenceRow, SectionLoading, Status, useRun, useT } from "./parts";

/** Swift: WebCoordinator.annotateStatus(). `annotate` is the island's (AnnotateController.snapshot). */
export type AnnotateStatus = {
  enabled: boolean;
  max_seconds: number;
  choices: number[];
  screen_recording: boolean;
  annotate: { state: "recording" | "processing" | "ready" | "confirm" | "failed"; startedAtMs?: number } | null;
};

/** Annotate: whether its shortcut works, the shortcut itself, the longest recording, and what happens to what's captured. */
function AnnotateSection() {
  const { t } = useT();
  const run = useRun();
  const { settings, update } = useSettings();
  const { data: status, reload } = useNative<AnnotateStatus>("annotate_status", {}, ["annotate-changed", "settings-changed"]);
  const keys = useBindingKeys(settings?.hotkeys?.annotate);
  const enabled = settings?.annotate_enabled ?? true;
  const live = status?.annotate;
  const length = String(settings?.annotate_max_seconds ?? status?.max_seconds ?? 180);
  return (
    <>
      {live && (
        <Section title={t("annotate.now")}>
          <SettingRow
            title={live.state === "recording" ? t("annotate.recording_now") : t("annotate.result_now")}
            control={live.state === "recording" ? <>
              <Status tone="accent">{t("annotate.recording")}</Status>
              <Button onClick={() => run(async () => { await invoke("annotate_stop"); reload(); })}>{t("annotate.stop")}</Button>
              <Button variant="ghost" onClick={() => run(async () => { await invoke("annotate_discard"); reload(); })}>{t("annotate.discard")}</Button>
            </> : undefined}
          />
        </Section>
      )}
      <Section title={t("annotate.section")}>
        <PreferenceRow name="annotate_enabled" title={t("annotate.enable")} description={t("annotate.enable_note")} />
        <SettingRow
          title={t("annotate.shortcut")}
          description={t("annotate.shortcut_note")}
          control={<>
            {keys.length ? <span className="flex items-center gap-1" aria-label={keys.join(" ")}>{keys.map((key, index) => <Kbd key={index}>{key}</Kbd>)}</span>
              : <span className="sz-label">{t("annotate.not_set")}</span>}
            {!live && <Button size="sm" disabled={!enabled} onClick={() => run(async () => { await invoke("annotate_start"); reload(); })}>{t("annotate.start")}</Button>}
          </>}
        />
        <SettingRow
          title={t("annotate.length")}
          description={t("annotate.length_note")}
          control={<Select aria-label={t("annotate.length")} className="!w-[180px]" value={length} disabled={!settings}
            onChange={event => run(() => update({ type: "set_annotate_length", seconds: Number(event.target.value) as 60 | 120 | 180 | 300 }))}
            options={(status?.choices ?? [60, 120, 180, 300]).map(value => ({ value: String(value), label: t(`annotate.lengths.${value}`) }))} />}
        />
      </Section>
      <Section title={t("annotate.how")}>
        <SettingRow title={t("annotate.how_pen")} />
        <SettingRow title={t("annotate.how_keys")} />
      </Section>
      <Section title={t("annotate.privacy")} description={t("annotate.privacy_note")}>
        <SettingRow
          title={t("annotate.screen")}
          description={t("annotate.screen_note")}
          control={status ? (status.screen_recording ? <Status tone="success">{t("privacy.allowed")}</Status> : <Status tone="warning">{t("privacy.not_allowed")}</Status>) : null}
        />
      </Section>
    </>
  );
}

/** Drawn once the answers its layout depends on are in, so it opens whole instead of filling in. */
export default function Annotate() {
  return useAnswered(["annotate_status"]) ? <AnnotateSection /> : <SectionLoading />;
}
