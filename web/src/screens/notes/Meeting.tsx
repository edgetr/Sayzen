// A meeting note's details and transcript (Meetings.swift, docs/NOTES.md "Meetings"): the app, when and how long, who
// was invited, then what was said, You and Them (in a meeting someone else recorded and shared, they are named and
// the rest are Others), collapsible and searchable.
import { useMemo, useState } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke, platform } from "@/lib/bridge";
import { clock } from "@/lib/clock";
import { SearchField, cx, useToast } from "@/ui";
import type { MeetingInfo, MeetingTurn } from "./types";

/** The stored `meeting` field, read defensively: a note from a later Sayzen may carry more, or less. */
export function meetingInfo(value: Record<string, unknown> | null): MeetingInfo | null {
  if (!value || typeof value !== "object") return null;
  const text = (key: string) => (typeof value[key] === "string" ? value[key] as string : undefined);
  const number = (key: string) => (typeof value[key] === "number" && Number.isFinite(value[key]) ? value[key] as number : undefined);
  const transcript = Array.isArray(value.transcript) ? value.transcript.filter((turn): turn is MeetingTurn =>
    !!turn && typeof turn === "object" && typeof (turn as MeetingTurn).text === "string" && typeof (turn as MeetingTurn).start === "number") : [];
  const audio = value.audio && typeof value.audio === "object" ? value.audio as { kept?: boolean } : null;
  return {
    serviceName: text("service_name") ?? text("app_name") ?? "", startedAt: number("started_at"), endedAt: number("ended_at"),
    durationMs: number("duration_ms"), attendees: Array.isArray(value.attendees) ? value.attendees.filter((name): name is string => typeof name === "string") : [],
    transcript, audioKept: audio?.kept === true,
  };
}

const timeFormats = new Map<string, Intl.DateTimeFormat>();
const time = (ms: number | undefined, language: string) => {
  if (!ms) return "";
  let format = timeFormats.get(language);
  if (!format) timeFormats.set(language, format = new Intl.DateTimeFormat(language, { hour: "2-digit", minute: "2-digit", hourCycle: "h23" }));
  return format.format(ms);
};
const fold = (text: string) => text.toLowerCase().normalize("NFD").replace(/\p{M}/gu, "");

/** Save audio…: the kept recording as a file where the person chooses (`meeting_audio_export`; the engine opens the
 *  save panel and answers whether a file was written). The Windows engine doesn't have the command yet. */
function SaveAudio({ noteId }: { noteId: string }) {
  const { t } = useTranslation("notes");
  const notify = useToast();
  const [saving, setSaving] = useState(false);
  const save = async () => {
    setSaving(true);
    try {
      if (await invoke<boolean>("meeting_audio_export", { id: noteId })) notify({ tone: "success", title: t("meeting.audio_saved") });
    } catch (failure) {
      notify({ tone: "danger", title: t("meeting.audio_failed"), description: errorMessage(failure) });
    } finally { setSaving(false); }
  };
  return (
    <button type="button" disabled={saving} onClick={save}
      className="text-[12px] text-muted underline-offset-2 hover:text-ink hover:underline disabled:opacity-60 disabled:hover:no-underline">
      {t("meeting.save_audio")}
    </button>
  );
}

/** One line of labels under the title, all written the same way: the app, the time, how long, who was invited, and
 *  the kept audio with the way to take it out. */
export function MeetingFacts({ info, noteId }: { info: MeetingInfo; noteId?: string }) {
  const { t, i18n } = useTranslation("notes");
  const minutes = info.durationMs ? Math.max(1, Math.round(info.durationMs / 60_000)) : null;
  return (
    <div className="mt-2 flex flex-wrap items-baseline gap-x-4 gap-y-1">
      {info.serviceName && <span className="sz-label">{info.serviceName}</span>}
      {info.startedAt && info.endedAt && <span className="sz-label">{t("meeting.span", { start: time(info.startedAt, i18n.language), end: time(info.endedAt, i18n.language) })}</span>}
      {minutes !== null && <span className="sz-label">{t("meeting.minutes", { count: minutes })}</span>}
      {info.attendees.length > 0 && <span className="sz-label">{info.attendees.length > 6
        ? t("meeting.with_more", { names: info.attendees.slice(0, 5).join(", "), count: info.attendees.length - 5 })
        : t("meeting.with", { names: info.attendees.join(", ") })}</span>}
      {info.audioKept && <span className="sz-label">{t("meeting.audio_kept")}</span>}
      {info.audioKept && noteId && platform() !== "windows" && <SaveAudio noteId={noteId} />}
    </div>
  );
}

/** What was said, folded away until opened; a search keeps the turns that hold every word. `recordedBy` names who
 *  recorded someone else's meeting: their microphone's turns are theirs, never the person's "You". */
export function MeetingTranscript({ info, recordedBy }: { info: MeetingInfo; recordedBy?: string }) {
  const { t } = useTranslation("notes");
  const [query, setQuery] = useState("");
  const shown = useMemo(() => {
    const words = fold(query).split(/\s+/).filter(Boolean);
    return words.length ? info.transcript.filter(turn => words.every(word => fold(turn.text).includes(word))) : info.transcript;
  }, [info.transcript, query]);
  if (!info.transcript.length) return null;
  return (
    <details className="sz-transcript group mt-8 border-t border-line pt-5">
      <summary className="flex cursor-default list-none items-baseline gap-4 select-none">
        <span className="text-[15px] font-semibold text-ink">{t("meeting.transcript")}</span>
        <span className="sz-label">{t("meeting.turns", { count: info.transcript.length })}</span>
        <span className="ml-auto text-[13px] text-muted group-open:hidden">{t("meeting.show")}</span>
        <span className="ml-auto hidden text-[13px] text-muted group-open:inline">{t("meeting.hide")}</span>
      </summary>
      <div className="mt-4">
        <SearchField value={query} onChange={event => setQuery(event.target.value)} placeholder={t("meeting.find")} aria-label={t("meeting.find")} />
        <ol className="mt-4 flex flex-col gap-3">
          {shown.map((turn, index) => (
            <li key={`${turn.start}-${index}`} className={cx("grid items-baseline gap-3", recordedBy ? "grid-cols-[52px_96px_minmax(0,1fr)]" : "grid-cols-[52px_52px_minmax(0,1fr)]")}>
              <time className="font-mono text-[11px] text-faint tabular-nums">{clock(turn.start)}</time>
              {recordedBy
                ? <span className="sz-label truncate" title={turn.speaker === "you" ? recordedBy : undefined}>{turn.speaker === "you" ? recordedBy : t("meeting.others")}</span>
                : <span className={cx("sz-label", turn.speaker === "you" && "!text-accent-ink")}>{t(turn.speaker === "you" ? "meeting.you" : "meeting.them")}</span>}
              <p data-selectable className="text-[14px] leading-[1.55] text-ink-2">{turn.text}</p>
            </li>
          ))}
          {query && shown.length === 0 && <li className="text-[13px] text-muted">{t("meeting.no_match")}</li>}
        </ol>
      </div>
    </details>
  );
}
