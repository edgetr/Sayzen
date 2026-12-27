// A meeting in the island (Meetings.swift): the offer when a call starts ("Record this meeting?"), the small marker
// while it records (Recording and the time; resting the pointer on it shows Stop), the strip under anything else the
// island shows meanwhile, the line while its note is written, and the card when the note is ready.
import { invoke } from "@/lib/bridge";
import { Card, Elapsed, KeyButton, Meta } from "./components";
import type { Meeting } from "./native";

type T = (key: string, values?: Record<string, unknown>) => string;

/** "Zoom", or "Google Meet in Safari" for a site. */
const where = (meeting: Meeting, t: T) => (meeting.site ? t("meeting.in_browser", { service: meeting.serviceName, browser: meeting.appName }) : meeting.serviceName);

/** A call started: record it? Never with Return or Esc: an offer the person didn't ask for mustn't take keys typed
    into the call's chat. */
export function MeetingOffer({ meeting, t }: { meeting: Meeting; t: T }) {
  const answer = (choice: string) => () => { invoke("meeting_respond", { choice }).catch(() => {}); };
  return (
    <Card
      meta={<Meta items={[where(meeting, t), meeting.title]} />}
      body={t("meeting.offer")}
      extra={<p className="sz-context">{t("meeting.consent")}</p>}
      actions={<>
        <KeyButton primary onClick={answer("record")}>{t("meeting.record")}</KeyButton>
        <KeyButton onClick={answer("not_now")}>{t("meeting.not_now")}</KeyButton>
        <span className="spacer" />
        <KeyButton onClick={answer("always")}>{t("meeting.always", { service: meeting.serviceName })}</KeyButton>
        <KeyButton onClick={answer("never")}>{t("meeting.never")}</KeyButton>
      </>} />
  );
}

/** At the notch while recording: Recording on the left, the time on the right. While the note is written, that. */
export function MeetingMarker({ meeting, notchWidth, t }: { meeting: Meeting; notchWidth: number; t: T }) {
  const writing = meeting.state === "writing";
  return (
    <div className="sz-compact sz-meeting-marker" style={{ width: Math.max(notchWidth, 160) + 2 * 133 }} title={t(writing ? "meeting.writing" : "meeting.recording")}>
      <div className="sz-wing left"><span className={`sz-usage sz-meeting-word${writing ? " sz-shimmer" : ""}`}>{t(writing ? "meeting.writing_short" : "meeting.recording")}</span></div>
      <div className="sz-wing right">{!writing && <Elapsed since={meeting.startedAtMs} />}</div>
    </div>
  );
}

/** The recording's card while the pointer rests on the marker: what is recorded, for how long, and Stop. */
export function MeetingCard({ meeting, t }: { meeting: Meeting; t: T }) {
  const stop = () => { invoke("meeting_stop").catch(() => {}); };
  return (
    <Card
      meta={<Meta items={[where(meeting, t), meeting.title]} />}
      body={t("meeting.recording_body")}
      extra={<p className="sz-context">{t("meeting.recording_note")}</p>}
      actions={<KeyButton onClick={stop}>{t("meeting.stop")}</KeyButton>}
      time={<Elapsed since={meeting.startedAtMs} />} />
  );
}

/** The note is ready, or why there is none. A note that couldn't be saved offers Try again; its transcript waits. */
export function MeetingDone({ meeting, t }: { meeting: Meeting; t: T }) {
  const open = () => { invoke("meeting_open_note").catch(() => {}); };
  const dismiss = () => { invoke("meeting_dismiss").catch(() => {}); };
  const retry = () => { invoke("meeting_retry").catch(() => {}); };
  const failed = meeting.message === "note_failed";
  // A note deleted while its summary was being written has no ID. Only the engine can report silence.
  const fallback = t(meeting.noteId ? "meeting.done" : "meeting.outcome.unavailable");
  const outcome = failed && meeting.noteId ? t("meeting.outcome.update_failed")
    : meeting.message ? t(`meeting.outcome.${meeting.message}`, { defaultValue: fallback }) : fallback;
  const why = meeting.endedBy === "call_ended" ? t("meeting.call_ended") : meeting.endedBy === "turned_off" ? t("meeting.turned_off") : "";
  return (
    <Card
      meta={<Meta items={[where(meeting, t), meeting.title]} />}
      text={why ? `${why} ${outcome}` : outcome}
      actions={<>
        {failed && <KeyButton primary onClick={retry}>{t("meeting.retry")}</KeyButton>}
        {meeting.noteId && <KeyButton primary={!failed} onClick={open}>{t("meeting.open_note")}</KeyButton>}
        <KeyButton onClick={dismiss}>{t("dismiss")}</KeyButton>
      </>}
      follow />
  );
}

/** While a meeting records, under whatever else the island shows (an answer, an approval, a conversation, agents):
    Recording, the call and the time, with Stop. Under a marker at the notch it is the slim line beneath it; while
    that marker lets clicks through (`stop` false), Stop waits for the pointer to rest on it and open the island. */
export function MeetingStrip({ meeting, compact, stop = true, t }: { meeting: Meeting; compact?: boolean; stop?: boolean; t: T }) {
  const end = () => { invoke("meeting_stop").catch(() => {}); };
  return (
    <div className={`sz-meeting-strip${compact ? " compact" : ""}`} role="status" aria-label={t("meeting.recording_body")}>
      <span className="sz-usage sz-meeting-word">{t("meeting.recording")}</span>
      {compact ? <Elapsed since={meeting.startedAtMs} /> : <span className="sz-usage">{where(meeting, t)}</span>}
      <span className="spacer" />
      {!compact && <Elapsed since={meeting.startedAtMs} />}
      {stop && <KeyButton onClick={end}>{t("meeting.stop")}</KeyButton>}
    </div>
  );
}
