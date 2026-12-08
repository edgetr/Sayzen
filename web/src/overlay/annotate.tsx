// Annotate in the island (AnnotateSession.swift): the bar at the notch while the screen is recorded (Pen, Stop,
// Discard, the time), the line while it is written up, the result (its summary, the frames picked with the ink drawn
// in, what was said) with Send, Copy, Save as note and Close, and the send card: exactly what goes to the agent,
// confirmed before anything leaves.
import { useEffect, useState } from "react";
import { invoke } from "@/lib/bridge";
import { folderName } from "@/lib/paths";
import { Card, Elapsed, KeyButton, Meta, formatDuration } from "./components";
import type { Annotate } from "./native";

type T = (key: string, values?: Record<string, unknown>) => string;

/** WebCoordinator.annotateResultPayload. */
export type AnnotationResult = {
  /** Which card this is: Send names it, so a card the result changed under can't send. */
  id: string; state: string; revision?: number; durationMs: number; summary: string; transcript: string;
  frames: { id: string; timeMs: number; reason: "ink" | "change" | "pause" | "start" | "end"; thumbnail: string }[];
  agents: { id: string; name: string; connected: boolean }[];
  defaultAgent: string | null;
  confirmation?: {
    agent: string; agentName: string; brief: string; title: string; folder?: string; modelLabel?: string | null; reasoning?: string | null;
    projects: { name: string; path: string }[]; pictures: number; picturesRefused: boolean;
  };
  message?: string; detail?: string; noteId?: string;
};

const run = (name: string, args?: Record<string, unknown>) => invoke<AnnotationResult>(name, args);

/** The result, fetched once per change of the snapshot that names it. */
export function useAnnotationResult(annotate: Annotate | null) {
  const [result, setResult] = useState<AnnotationResult | null>(null);
  const key = annotate && (annotate.state === "ready" || annotate.state === "confirm")
    ? `${annotate.resultId}:${annotate.state}:${annotate.revision}` : "";
  useEffect(() => {
    if (!key) { setResult(null); return; }
    let alive = true;
    run("annotate_result").then(value => { if (alive && value?.id) setResult(value); }, () => {});
    return () => { alive = false; };
  }, [key]);
  return result;
}

/** While recording: one band at the notch. Left of it, the word and Pen; right of it, Stop and Discard; under it,
    how to draw and the time against the limit. */
export function AnnotateBar({ annotate, notchWidth, t }: { annotate: Annotate; notchWidth: number; t: T }) {
  const pen = () => invoke("annotate_pen", { on: !annotate.pen }).catch(() => {});
  const stop = () => invoke("annotate_stop").catch(() => {});
  const discard = () => invoke("annotate_discard").catch(() => {});
  const keys = annotate.penKeys.length ? annotate.penKeys.join(" ") : "Fn";
  return (
    <div className="sz-compact sz-annotate-bar" style={{ width: Math.max(notchWidth, 160) + 2 * 178 }}>
      <div className="sz-wing left">
        <span className="sz-usage sz-annotate-word">{t(annotate.pen ? "annotate.drawing" : "annotate.recording")}</span>
        <button className={`sz-mini${annotate.pen ? " on" : ""}`} aria-pressed={annotate.pen} onClick={pen}>{t("annotate.pen")}</button>
      </div>
      <div className="sz-wing right">
        <button className="sz-mini" onClick={stop}>{t("annotate.stop")}</button>
        <button className="sz-mini" onClick={discard}>{t("annotate.discard")}</button>
      </div>
      <div className="sz-annotate-foot">
        <span className="sz-hint">{annotate.pen ? t("annotate.hint_pen") : t("annotate.hint", { keys })}</span>
        <span className="sz-elapsed"><Elapsed since={annotate.startedAtMs} /> / {formatDuration(annotate.maxMs)}</span>
      </div>
    </div>
  );
}

/** Stopped: the last words transcribed, the frames picked, the summary written. */
export function AnnotateWorking({ notchWidth, t }: { notchWidth: number; t: T }) {
  return (
    <div className="sz-compact sz-meeting-marker" style={{ width: Math.max(notchWidth, 160) + 2 * 133 }} title={t("annotate.processing")}>
      <div className="sz-wing left"><span className="sz-usage sz-meeting-word sz-shimmer">{t("annotate.processing_short")}</span></div>
      <div className="sz-wing right" />
    </div>
  );
}

/** The frames picked, each with its time and why; × takes one out before anything is sent. */
function Frames({ result, t, removable }: { result: AnnotationResult; t: T; removable: boolean }) {
  const remove = (id: string) => () => { invoke("annotate_remove_frame", { id }).catch(() => {}); };
  if (!result.frames.length) return <p className="sz-context">{t("annotate.no_frames")}</p>;
  return (
    <div className="sz-frames">
      {result.frames.map((frame, index) => (
        <figure key={frame.id} className="sz-frame">
          <img src={frame.thumbnail} alt={t("annotate.frame_alt", { number: index + 1, time: formatDuration(frame.timeMs) })} />
          <figcaption><b>{formatDuration(frame.timeMs)}</b> {t(`annotate.reason.${frame.reason}`)}</figcaption>
          {removable && <button className="sz-mini" aria-label={t("annotate.remove_frame", { number: index + 1 })} onClick={remove(frame.id)}>{t("annotate.remove")}</button>}
        </figure>
      ))}
    </div>
  );
}

/** The result: what was said in a sentence or two, the frames, the words; then where it goes. */
export function AnnotateResultCard({ annotate, result, t }: { annotate: Annotate; result: AnnotationResult | null; t: T }) {
  const agent = result?.agents.find(item => item.id === result.defaultAgent && item.connected);
  const send = () => { invoke("annotate_prepare", agent ? { agent: agent.id } : {}).catch(() => {}); };
  const copy = () => { invoke("annotate_copy").catch(() => {}); };
  const save = () => { invoke("annotate_save_note").catch(() => {}); };
  const open = () => { invoke("annotate_open_note").catch(() => {}); };
  const close = () => { invoke("annotate_discard").catch(() => {}); };
  const message = annotate.message ? t(`annotate.message.${annotate.message}`, { detail: annotate.detail ?? "" }) : "";
  return (
    <Card
      meta={<Meta items={[t("annotate.label"), formatDuration(annotate.durationMs ?? result?.durationMs ?? 0), t("annotate.frames", { count: annotate.frames ?? 0 })]} />}
      body={result?.summary ?? t("annotate.loading")}
      extra={result && <div className="sz-approval-content">
        <Frames result={result} t={t} removable />
        <details className="sz-approval-details"><summary>{t("annotate.said")}</summary>
          <pre className="sz-command">{result.transcript || t("annotate.nothing_said")}</pre>
        </details>
        {!agent && <p className="sz-context">{t("annotate.no_agent")}</p>}
        {message && <p className="sz-context sz-annotate-message">{message}</p>}
      </div>}
      actions={<>
        {agent && <KeyButton primary onClick={send}>{t("annotate.send_to", { agent: agent.name })}</KeyButton>}
        <KeyButton onClick={copy}>{t("annotate.copy")}</KeyButton>
        {annotate.noteId ? <KeyButton onClick={open}>{t("annotate.open_note")}</KeyButton> : <KeyButton onClick={save}>{t("annotate.save_note")}</KeyButton>}
        <KeyButton keyLabel="esc" onClick={close}>{t("annotate.close")}</KeyButton>
      </>} />
  );
}

const chevron = <svg viewBox="0 0 24 24" aria-hidden="true"><path d="M6 9l6 6 6-6" /></svg>;

/** The send card, the approval: the agent and project (each said once, in the picker that changes it), the model,
    the brief exactly as it is sent, every picture that goes with it, and what was said. Return sends; Esc goes back. */
export function AnnotateSendCard({ result, onSend, onBack, t }: { result: AnnotationResult; onSend: () => void; onBack: () => void; t: T }) {
  const confirmation = result.confirmation;
  if (!confirmation) return null;
  const prepare = (agent: string, project: string | null) => { invoke("annotate_prepare", { agent, project: project ?? "" }).catch(() => {}); };
  const connected = result.agents.filter(item => item.connected);
  const projects = confirmation.projects.some(project => project.path === confirmation.folder) || !confirmation.folder
    ? confirmation.projects : [{ name: folderName(confirmation.folder), path: confirmation.folder }, ...confirmation.projects];
  return (
    <Card
      meta={<Meta items={[t("annotate.label"), confirmation.modelLabel]} />}
      extra={<div className="sz-approval-content">
        <div className="sz-annotate-choices">
          <label><span>{t("annotate.agent")}</span>
            <span className="sz-select">
              <select value={confirmation.agent} onChange={event => prepare(event.target.value, confirmation.folder ?? null)}>
                {connected.map(item => <option key={item.id} value={item.id}>{item.name}</option>)}
              </select>{chevron}
            </span>
          </label>
          <label><span>{t("annotate.project")}</span>
            <span className="sz-select">
              <select value={confirmation.folder ?? ""} onChange={event => prepare(confirmation.agent, event.target.value || null)}>
                <option value="">{t("no_project")}</option>
                {projects.map(project => <option key={project.path} value={project.path}>{project.name}</option>)}
              </select>{chevron}
            </span>
          </label>
        </div>
        <pre className="sz-command sz-brief">{confirmation.brief}</pre>
        {confirmation.picturesRefused
          ? <p className="sz-context">{t("annotate.no_pictures_t3", { agent: confirmation.agentName })}</p>
          : <p className="sz-context">{t("annotate.pictures_go", { count: confirmation.pictures, agent: confirmation.agentName })}</p>}
        {!confirmation.picturesRefused && <Frames result={result} t={t} removable />}
      </div>}
      actions={<>
        {/* Clicked, like every confirmation but the held-key question's own: Return stays with the app in front. */}
        <KeyButton primary onClick={onSend}>{t("send")}</KeyButton>
        <KeyButton onClick={onBack}>{t("annotate.back")}</KeyButton>
      </>} />
  );
}

/** Why nothing came of it. */
export function AnnotateFailed({ annotate, t }: { annotate: Annotate; t: T }) {
  const close = () => { invoke("annotate_discard").catch(() => {}); };
  return (
    <Card
      meta={<Meta items={[t("annotate.label")]} />}
      body={t(`annotate.failure.${annotate.failure ?? "nothing"}`, { defaultValue: t("annotate.failure.nothing") })}
      actions={<KeyButton keyLabel="esc" onClick={close}>{t("annotate.close")}</KeyButton>} />
  );
}
