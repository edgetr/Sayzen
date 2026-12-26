import { RiDeleteBinLine, RiExternalLinkLine, RiReplyLine, RiStopLine } from "@remixicon/react";
import { useEffect, useLayoutEffect, useRef, useState, type CSSProperties, type FormEvent } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke } from "@/lib/bridge";
import { Button, IconButton, TextField, cx, ease, play, useConfirm, useToast } from "@/ui";
import { clock } from "@/lib/clock";
import { TaskRunChoice } from "./RunChoice";
import { agentName, folderName, isRunning, type AgentTask, type Billing } from "./types";

type T = (key: string, values?: Record<string, unknown>) => string;

/** What an API run has cost so far. A subscription's limits stand on the agent's own line. */
const cost = (billing: Billing | null | undefined) => billing?.kind === "api" && `$${billing.costUsd < 0.01 ? billing.costUsd.toFixed(3) : billing.costUsd.toFixed(2)}`;

/** Small facts in a row as one line of labels, spaced apart rather than separated by marks. */
function Meta({ items, className }: { items: (string | false | null | undefined)[]; className?: string }) {
  return (
    <div className={cx("sz-label flex flex-wrap gap-x-4 gap-y-1", className)}>
      {items.filter(Boolean).map((item, index) => <span key={index}>{item}</span>)}
    </div>
  );
}

function useNow(active: boolean) {
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    if (!active) return;
    const timer = setInterval(() => setNow(Date.now()), 1000);
    return () => clearInterval(timer);
  }, [active]);
  return now;
}

/** A task that is running: how long, which step of its plan and what it is doing. */
export function RunningTask({ task, leaving = false }: { task: AgentTask; leaving?: boolean }) {
  const { t } = useTranslation("agents");
  const notify = useToast();
  const [stopping, setStopping] = useState(false);
  // A task that has just ended stays here a moment, its clock stopped, before it moves to Recent tasks (`leaving`).
  const ended = !isRunning(task);
  const now = useNow(!ended);
  const started = task.runStartedAtMs ?? task.createdAtMs ?? now;
  const elapsed = (ended && task.finishedAtMs ? task.finishedAtMs : now) - started;
  const progress = task.progress;
  const activity = ended ? (task.status === "done" ? t("tasks.activity.finished") : t(`tasks.status.${task.status === "failed" ? "failed" : "stopped"}`))
    : task.status === "queued" ? t("tasks.queued") : task.status === "starting" ? t("tasks.starting")
    : t(`tasks.activity.${task.activity?.code ?? "thinking"}`, { defaultValue: t("tasks.activity.using_tool") });
  // It steps down and fades as it leaves.
  const card = useRef<HTMLElement>(null);
  useLayoutEffect(() => {
    if (leaving) play(card.current, [{ opacity: 1, transform: "none" }, { opacity: 0, transform: "translateY(10px) scale(0.98)" }], { duration: 240, easing: ease.in, fill: "forwards" });
  }, [leaving]);

  const confirm = useConfirm();
  const stop = () => confirm({
    title: t("tasks.stop_title"),
    description: t("tasks.stop_description", { agent: agentName(task.agent), title: task.title || t("tasks.untitled") }),
    confirm: t("tasks.stop"),
    onConfirm: async () => {
      setStopping(true);
      try { await invoke("stop_agent_task", { taskId: task.id }); }
      catch (failure) { notify({ tone: "danger", title: t("tasks.stop_failed"), description: errorMessage(failure) }); }
      finally { setStopping(false); }
    },
  });

  return (
    <article ref={card} className="rounded-[12px] bg-group p-4" aria-label={task.title}>
      <div className="flex items-start justify-between gap-6">
        <div className="min-w-0 flex-1">
          <Meta items={[agentName(task.agent), folderName(task.project), cost(task.billing)]} />
          <h3 className="mt-1 text-[15px] leading-[1.4] font-semibold text-ink" data-selectable>{task.title || t("tasks.untitled")}</h3>
          {/* While the agent works, a band of light moves through what it is doing. */}
          <p className="mt-1 text-[13px] text-muted" aria-live="polite">
            <span className={cx("inline-block", !ended && task.status !== "queued" && "sz-shimmer")} style={{ "--sz-shimmer-ink": "var(--sz-muted)" } as CSSProperties}>{activity}</span>
          </p>
        </div>
        <div className="flex shrink-0 items-center gap-2">
          <div className="mr-1 text-[13px] tabular-nums text-muted" role="timer" aria-label={t("tasks.elapsed_aria", { time: clock(elapsed / 1000) })}>{clock(elapsed / 1000)}</div>
          {task.canOpen && <Button variant="ghost" size="sm" icon={<RiExternalLinkLine size={15} />} onClick={() => open(task, t, notify)}>{t("tasks.open_in", { app: agentName(task.agent) })}</Button>}
          <Button size="sm" icon={<RiStopLine size={15} />} loading={stopping} onClick={stop} disabled={ended} className={ended ? "invisible" : undefined}>{t("tasks.stop")}</Button>
        </div>
      </div>

      {progress && (
        <div className="mt-4 flex items-center gap-3">
          <span className="sz-label shrink-0">{t("tasks.step", { current: progress.current, total: progress.total })}</span>
          <div className="h-1 flex-1 overflow-hidden rounded-[2px] bg-tint-strong" role="progressbar" aria-label={t("tasks.plan")} aria-valuemin={0} aria-valuemax={progress.total} aria-valuenow={progress.done}>
            <div className="h-full rounded-[2px] bg-accent transition-[width] duration-500 ease-out-soft" style={{ width: `${Math.min(100, (progress.done / progress.total) * 100)}%` }} />
          </div>
        </div>
      )}
    </article>
  );
}

function open(task: AgentTask, t: T, notify: ReturnType<typeof useToast>) {
  invoke("open_agent_task", { taskId: task.id }).catch(failure => notify({ tone: "danger", title: t("tasks.open_failed"), description: errorMessage(failure) }));
}

/** A finished, failed or stopped task, with its answer, and a reply when the conversation it came from is saved. */
export function FinishedTask({ task }: { task: AgentTask }) {
  const { t, i18n } = useTranslation("agents");
  const notify = useToast();
  const [replying, setReplying] = useState(false);
  const [message, setMessage] = useState("");
  const [sending, setSending] = useState(false);
  const editedWhileSending = useRef(false);
  const confirm = useConfirm();
  // A task that finished is the ordinary case; only one that didn't says so.
  const status = task.status === "done" ? null : task.status === "failed" ? "failed" : "stopped";
  const failure = task.status === "failed" && task.errorKind ? t(`tasks.errors.${task.errorKind}`, { defaultValue: "" }) : "";
  const when = task.finishedAtMs ?? task.updatedAtMs;

  const send = async (event: FormEvent) => {
    event.preventDefault();
    if (sending || !message.trim() || !task.sessionId) return;
    editedWhileSending.current = false;
    setSending(true);
    try {
      await invoke("reply_agent_task_from_history", { sessionId: task.sessionId, taskId: task.id, message: message.trim() });
      if (!editedWhileSending.current) { setReplying(false); setMessage(""); }
    } catch (error) { notify({ tone: "danger", title: t("tasks.reply_failed"), description: errorMessage(error) }); }
    finally { setSending(false); }
  };

  const remove = () => confirm({
    title: t("tasks.delete_title"),
    description: t("tasks.delete_description", { title: task.title || t("tasks.untitled"), agent: agentName(task.agent) }),
    confirm: t("tasks.delete"),
    onConfirm: () => invoke("delete_agent_task", { taskId: task.id }).then(
      () => notify({ tone: "success", title: t("tasks.deleted") }),
      error => { notify({ tone: "danger", title: t("tasks.delete_failed"), description: errorMessage(error) }); throw error; }),
  });

  return (
    // The data-handoff parts are what handOff (index.tsx) writes in when the task has just finished on screen.
    <div className="grid grid-cols-[1fr_auto] gap-x-6 py-3">
      <div className="min-w-0">
        <div className="flex items-baseline gap-3">
          <h3 data-handoff="title" className="min-w-0 truncate text-[14px] font-medium text-ink" data-selectable>{task.title || t("tasks.untitled")}</h3>
          {status && <span data-handoff="status" className={cx("sz-status shrink-0", status === "failed" && "text-danger")}>{t(`tasks.status.${status}`)}</span>}
        </div>
        {(failure || task.finalText) && <p data-handoff="text" className="mt-1 line-clamp-2 text-[13px] text-muted" data-selectable>{failure || task.finalText}</p>}
        <div data-handoff="meta"><Meta className="mt-1.5" items={[agentName(task.agent), folderName(task.project), cost(task.billing), when ? relative(when, i18n.language) : null]} /></div>
      </div>
      <div data-handoff="meta" className="flex items-center gap-1">
          {task.sessionId && !replying && <Button variant="ghost" size="sm" icon={<RiReplyLine size={15} />} onClick={() => setReplying(true)}>{t("tasks.reply")}</Button>}
          {task.canOpen && <Button variant="ghost" size="sm" icon={<RiExternalLinkLine size={15} />} onClick={() => open(task, t, notify)}>{t("tasks.open")}</Button>}
          <IconButton label={t("tasks.delete")} onClick={remove} className="hover:!bg-danger-tint hover:!text-danger"><RiDeleteBinLine size={16} /></IconButton>
      </div>
      {replying && (
        <form onSubmit={send} className="col-span-2 mt-3 flex items-center gap-2">
          <TextField autoFocus value={message} onChange={event => { editedWhileSending.current = true; setMessage(event.target.value); }} aria-label={t("tasks.reply_label", { agent: agentName(task.agent) })}
            placeholder={t("tasks.reply_placeholder")} onKeyDown={event => { if (event.key === "Escape") setReplying(false); }} />
          <Button variant="ghost" size="sm" onClick={() => setReplying(false)}>{t("cancel")}</Button>
          <Button type="submit" variant="primary" size="sm" loading={sending} disabled={!message.trim()}>{t("tasks.send")}</Button>
        </form>
      )}
      {replying && <div className="col-span-2 mt-2"><TaskRunChoice taskId={task.id} agentName={agentName(task.agent)} /></div>}
    </div>
  );
}

const relativeFormats = new Map<string, Intl.RelativeTimeFormat>();
function relative(ms: number, language: string) {
  let format = relativeFormats.get(language);
  if (!format) relativeFormats.set(language, format = new Intl.RelativeTimeFormat(language, { numeric: "auto" }));
  const seconds = Math.round((ms - Date.now()) / 1000);
  const units: [Intl.RelativeTimeFormatUnit, number][] = [["day", 86400], ["hour", 3600], ["minute", 60]];
  for (const [unit, size] of units) if (Math.abs(seconds) >= size) return format.format(Math.round(seconds / size), unit);
  return format.format(0, "minute");
}
