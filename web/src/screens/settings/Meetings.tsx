import { invoke } from "@/lib/bridge";
import { useSettings } from "@/lib/settings";
import { useAnswered, useNative } from "@/lib/useNative";
import { Button, Section, Select, SettingRow } from "@/ui";
import { PreferenceRow, SectionLoading, Status, useRun, useT } from "./parts";

type Policy = "ask" | "always" | "never";
/** Swift: WebCoordinator.meetingsStatus(). `meeting` is the island's (Meetings.swift snapshot). */
export type MeetingsStatus = {
  supported: boolean;
  enabled: boolean;
  keep_audio: boolean;
  services: { id: string; name: string; policy: Policy; site: boolean }[];
  meeting: { state: "offer" | "recording" | "writing" | "done"; serviceName: string; startedAtMs?: number } | null;
  /** Finished meetings whose notes couldn't be saved; `meeting_retry` saves them. */
  unsaved?: number;
};

/** Meetings: whether calls are recognised, what happens in each app, and whether audio is kept. */
function MeetingsSection() {
  const { t } = useT();
  const run = useRun();
  const { settings, update } = useSettings();
  const { data: status, reload } = useNative<MeetingsStatus>("meetings_status", {}, ["meetings-changed", "settings-changed"]);
  const enabled = settings?.meetings_enabled ?? true;
  const meeting = status?.meeting;
  const live = meeting?.state === "recording" || meeting?.state === "writing";
  const since = meeting?.startedAtMs ? new Date(meeting.startedAtMs).toLocaleTimeString("en", { hour: "2-digit", minute: "2-digit", hourCycle: "h23" }) : "";
  return (
    <>
      {status && !status.supported && <p className="mb-6 text-[14px] text-warning">{t("meetings.unsupported")}</p>}
      {live && meeting && (
        <Section title={t("meetings.now")}>
          <SettingRow
            title={meeting.state === "recording" ? t("meetings.recording_now", { service: meeting.serviceName }) : t("meetings.writing_now", { service: meeting.serviceName })}
            description={since ? t("meetings.recording_since", { time: since }) : undefined}
            control={meeting.state === "recording" ? <>
              <Status tone="accent">{t("meetings.recording")}</Status>
              <Button onClick={() => run(async () => { await invoke("meeting_stop"); reload(); })}>{t("meetings.stop")}</Button>
            </> : undefined}
          />
        </Section>
      )}
      {!!status?.unsaved && (
        <Section title={t("meetings.now")}>
          <SettingRow
            title={t("meetings.unsaved", { count: status.unsaved })}
            description={t("meetings.unsaved_note")}
            control={<Button onClick={() => run(async () => { await invoke("meeting_retry"); reload(); })}>{t("meetings.retry")}</Button>}
          />
        </Section>
      )}
      <Section title={t("meetings.recognition")} description={t("meetings.consent")}>
        <PreferenceRow name="meetings_enabled" title={t("meetings.recognise")} description={t("meetings.recognise_note")} />
      </Section>
      <Section title={t("meetings.apps")} description={t("meetings.apps_note")}>
        {(status?.services ?? []).map(service => (
          <SettingRow
            key={service.id}
            title={service.name}
            description={service.site ? t("meetings.site") : t("meetings.app_and_site")}
            control={<Select aria-label={service.name} className="!w-[180px]" value={settings?.meeting_apps?.[service.id] ?? "ask"} disabled={!settings || !enabled}
              onChange={event => run(() => update({ type: "set_meeting_policy", service: service.id, policy: event.target.value as Policy }))}
              options={(["ask", "always", "never"] as const).map(value => ({ value, label: t(`meetings.policy.${value}`) }))} />}
          />
        ))}
      </Section>
      <Section title={t("meetings.audio")} description={t("meetings.privacy_note")}>
        <PreferenceRow name="meetings_keep_audio" title={t("meetings.keep_audio")} description={t("meetings.keep_audio_note")} />
      </Section>
    </>
  );
}

/** Drawn once the answers its layout depends on are in, so it opens whole instead of filling in. */
export default function Meetings() {
  return useAnswered(["meetings_status"]) ? <MeetingsSection /> : <SectionLoading />;
}
