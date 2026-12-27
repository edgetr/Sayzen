import { invoke } from "@/lib/bridge";
import { useSettings } from "@/lib/settings";
import { useNative } from "@/lib/useNative";
import { Button, LoadError, Section, Select, SettingRow } from "@/ui";
import { PreferenceRow, SectionLoading, useRun, useT } from "./parts";

type Policy = "ask" | "always" | "never";
/** Swift: WebCoordinator.meetingsStatus(). `meeting` is the island's (Meetings.swift snapshot). */
export type MeetingsStatus = {
  supported: boolean;
  enabled: boolean;
  keep_audio: boolean;
  services: { id: string; name: string; policy: Policy; site: boolean }[];
  meeting: { state: "offer" | "recording" | "writing" | "done"; serviceName: string } | null;
  /** Finished meetings whose notes couldn't be saved; `meeting_retry` saves them. */
  unsaved?: number;
};

/** Meetings: whether calls are recognised, what happens in each app, and whether audio is kept. */
export default function Meetings() {
  const { t } = useT();
  const run = useRun();
  const { settings, update } = useSettings();
  const { data: status, error, reload } = useNative<MeetingsStatus>("meetings_status", {}, ["meetings-changed", "settings-changed"], "live");
  if (!status && !error) return <SectionLoading />;
  const enabled = settings?.meetings_enabled ?? true;
  const meeting = error ? null : status?.meeting;
  const live = meeting?.state === "recording" || meeting?.state === "writing";
  return (
    <>
      {error && <div role="alert" className="mb-6"><LoadError error={{ message: t("meetings.status_unavailable") }} onRetry={reload} /></div>}
      {status && !status.supported && <p className="mb-6 text-[14px] text-warning">{t("meetings.unsupported")}</p>}
      {live && meeting && (
        <Section title={t("meetings.now")}>
          <SettingRow
            title={meeting.state === "recording" ? t("meetings.recording_now", { service: meeting.serviceName }) : t("meetings.writing_now", { service: meeting.serviceName })}
            control={meeting.state === "recording" ? <Button size="sm" onClick={() => run(async () => { await invoke("meeting_stop"); reload(); })}>{t("meetings.stop")}</Button> : undefined}
          />
        </Section>
      )}
      {!error && !!status?.unsaved && (
        <Section title={t("meetings.now")}>
          <SettingRow
            title={t("meetings.unsaved", { count: status.unsaved })}
            description={t("meetings.unsaved_note")}
            control={<Button size="sm" onClick={() => run(async () => { await invoke("meeting_retry"); reload(); })}>{t("meetings.retry")}</Button>}
          />
        </Section>
      )}
      <Section description={t("meetings.consent")}>
        <PreferenceRow name="meetings_enabled" title={t("meetings.recognise")} description={t("meetings.recognise_note")} />
      </Section>
      {enabled && !!status?.services.length && <Section title={t("meetings.apps")}>
        {status.services.map(service => (
          <SettingRow
            key={service.id}
            title={service.name}
            control={<Select aria-label={service.name} className="!w-[180px]" value={settings?.meeting_apps?.[service.id] ?? "ask"} disabled={!settings}
              onChange={event => run(() => update({ type: "set_meeting_policy", service: service.id, policy: event.target.value as Policy }))}
              options={(["ask", "always", "never"] as const).map(value => ({ value, label: t(`meetings.policy.${value}`) }))} />}
          />
        ))}
      </Section>}
      <Section title={t("meetings.audio")} description={t("meetings.privacy_note")}>
        <PreferenceRow name="meetings_keep_audio" title={t("meetings.keep_audio")} description={t("meetings.keep_audio_note")} />
      </Section>
    </>
  );
}
