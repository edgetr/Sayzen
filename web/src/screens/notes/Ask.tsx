import { RiArrowUpLine, RiMicLine, RiStopLine } from "@remixicon/react";
import { useEffect, useRef, useState, type KeyboardEvent } from "react";
import { useTranslation } from "react-i18next";
import { useNavigation } from "@/app/navigation";
import { invoke, listen } from "@/lib/bridge";
import { toolWords, type ToolCall } from "@/overlay/activity";
import { Button, Prose, cx } from "@/ui";
import type { ChatStep } from "../home/types";
import { isActiveTask, type NoteThread } from "./types";

/** A step of the turn being answered, worded as the notch words it ("Editing the note"). */
function StepLine({ step }: { step: ChatStep }) {
  const { t } = useTranslation("overlay");
  const [server, ...rest] = step.name.replace(/^mcp__/, "").split("__");
  const call: ToolCall = {
    id: step.id, serverId: server ?? "", toolName: rest.join("__"), title: rest.join("__"), args: {},
    status: step.status === "running" ? "running" : step.status === "error" ? "failed" : "done", startedAt: 0,
  };
  const words = toolWords(call, t);
  return <li className={cx("text-[13px] text-muted", words.state === "running" && "sz-shimmer")}>{words.label}</li>;
}

/** The ask box's microphone follows the dictation it started: listening, then writing the words down. */
type Dictation = "idle" | "starting" | "listening" | "writing";

/** The bottom of a note: its chat with Sayzen, compact, and the box to ask, with a microphone to dictate into it. */
export function Ask({ thread, onAsk, onStop, onUndo }: {
  thread: NoteThread; onAsk: (text: string) => Promise<boolean>; onStop: () => void; onUndo: () => void;
}) {
  const { t } = useTranslation("notes");
  const { go } = useNavigation();
  const [text, setText] = useState("");
  const [sending, setSending] = useState(false);
  const [dictation, setDictation] = useState<Dictation>("idle");
  const box = useRef<HTMLTextAreaElement>(null);
  const scroller = useRef<HTMLDivElement>(null);
  const last = thread.chat.at(-1);
  const working = thread.thinking || thread.tasks.some(isActiveTask);
  // The conversation folds away so the note keeps the room; it opens while Sayzen works and after each new turn.
  const [open, setOpen] = useState(working);
  useEffect(() => { if (working) setOpen(true); }, [working, thread.chat.length]);

  // New turns, and a reply as it streams, keep the latest words in view; only the thread scrolls.
  useEffect(() => { const element = scroller.current; if (element) element.scrollTop = element.scrollHeight; },
    [thread.chat.length, last?.reply.length, last?.steps?.length, thread.tasks.length, open]);

  // The dictation the microphone started: native says when it listens, when it writes, and when it's done. The words
  // themselves arrive like any dictation into Sayzen's window, in the focused field: this box.
  useEffect(() => {
    if (dictation === "idle") return;
    const stops = [
      listen<{ mode?: string; phase?: string }>("overlay-visual-transition", value => {
        if (value?.mode !== "dictation") return;
        setDictation(value.phase === "recording" ? "listening" : value.phase === "processing" ? "writing" : "idle");
      }),
      listen("dictation-text", () => setDictation("idle")),
    ];
    // Nothing heard from native (the recording didn't start): the button comes back.
    const timer = dictation === "starting" ? window.setTimeout(() => setDictation(current => current === "starting" ? "idle" : current), 4_000) : undefined;
    return () => { stops.forEach(stop => stop()); window.clearTimeout(timer); };
  }, [dictation]);

  const dictate = () => {
    box.current?.focus();
    if (dictation === "idle") setDictation("starting");
    invoke("dictation_toggle").catch(() => setDictation("idle"));
  };

  const send = async () => {
    const value = text.trim();
    if (!value || sending) return;
    setSending(true);
    try { if (await onAsk(value)) setText(""); } finally { setSending(false); box.current?.focus(); }
  };
  const keyDown = (event: KeyboardEvent<HTMLTextAreaElement>) => {
    if (event.key === "Enter" && !event.shiftKey && !event.nativeEvent.isComposing) { event.preventDefault(); send(); }
  };

  const placeholder = dictation === "listening" ? t("ask.placeholder_listening") : dictation === "writing" ? t("ask.placeholder_writing") : t("ask.placeholder");
  const hasThread = thread.chat.length > 0 || thread.tasks.length > 0 || !!thread.error;

  return (
    <div className="overflow-hidden rounded-[12px] border border-line-strong bg-raised shadow-[0_2px_8px_rgb(0_0_0/5%)]">
      {hasThread && (
        <div className="flex items-center justify-between gap-3 border-b border-line py-1.5 pr-2 pl-4">
          <span className="sz-label">{t("thread.title")}</span>
          <Button size="sm" variant="ghost" aria-expanded={open} onClick={() => setOpen(value => !value)}>
            {open ? t("thread.hide") : t("thread.show", { count: thread.chat.length })}
          </Button>
        </div>
      )}
      {hasThread && open && (
        <div ref={scroller} className="max-h-[min(170px,22vh)] overflow-y-auto border-b border-line px-4 py-3.5" aria-live="polite">
          <ol className="flex flex-col gap-4">
            {thread.chat.map((turn, index) => {
              const steps = turn.steps?.filter(step => step.name !== "mcp__sayzen__assistant_task");
              return (
                <li key={index} className="flex flex-col gap-1.5">
                  <div className="ml-auto max-w-[80%] rounded-[12px] rounded-br-[6px] bg-tint px-3 py-1.5 text-[14px] text-ink" data-selectable>{turn.said}</div>
                  <div className="max-w-[94%]">
                    {turn.pending && !!steps?.length && <ul className="mb-1.5 flex flex-col gap-0.5">{steps.map(step => <StepLine key={step.id} step={step} />)}</ul>}
                    {turn.edited && !turn.pending && <p className="mb-1 text-[13px] text-muted">{t("thread.edited")}</p>}
                    {turn.reply ? <Prose text={turn.reply} className="!text-[14px]" />
                      : turn.pending ? <span className="sz-shimmer text-[14px]">{thread.approval_waiting ? t("thread.approval") : t("thread.thinking")}</span>
                      : turn.failed ? <span className="text-[13px] text-warning">{t("thread.failed")}</span> : null}
                  </div>
                </li>
              );
            })}
          </ol>
          {thread.tasks.length > 0 && (
            <ul className="mt-4 flex flex-col gap-2 border-t border-line pt-3">
              {thread.tasks.map(task => (
                <li key={task.id} className="text-[13px]">
                  <div className="flex items-baseline gap-3">
                    <span className="sz-label shrink-0">{t("thread.task", { number: task.number })}</span>
                    <span className="min-w-0 flex-1 truncate text-ink">{task.title}</span>
                    <span className={cx("shrink-0 text-[12px]", isActiveTask(task) ? "sz-shimmer text-muted" : task.status === "failed" ? "text-warning" : "text-muted")}>
                      {t(`thread.task_status.${task.status}`)}
                    </span>
                  </div>
                  {!isActiveTask(task) && task.reply && <Prose text={task.reply} className="mt-1 !text-[13px] !text-ink-2" />}
                </li>
              ))}
            </ul>
          )}
          {thread.error && !thread.thinking && <p className="mt-3 text-[13px] text-warning">{thread.error}</p>}
        </div>
      )}

      {(thread.can_undo || working) && (
        <div className="flex items-center justify-between gap-4 border-b border-line py-1.5 pr-2 pl-4">
          <span className={cx("text-[13px] text-muted", !thread.can_undo && "sz-shimmer")}>{thread.can_undo ? t("thread.can_undo") : t("thread.working")}</span>
          <div className="flex items-center gap-2">
            {working && <Button size="sm" variant="ghost" icon={<RiStopLine size={14} />} onClick={onStop}>{t("ask.stop")}</Button>}
            {thread.can_undo && <Button size="sm" onClick={onUndo}>{t("thread.undo")}</Button>}
          </div>
        </div>
      )}

      {!thread.has_key ? (
        <div className="flex items-center justify-between gap-4 px-4 py-3">
          <span className="text-[13.5px] text-ink-2">{t("ask.no_key")}</span>
          <Button size="sm" variant="primary" onClick={() => go("settings", "ai")}>{t("ask.add_key")}</Button>
        </div>
      ) : (
        <div className="flex items-end gap-2 py-2 pr-2 pl-4">
          <label className="flex min-h-[40px] flex-1 items-center">
            <span className="sr-only">{t("ask.placeholder")}</span>
            <textarea
              ref={box} rows={1} value={text} onChange={event => setText(event.target.value)} onKeyDown={keyDown} placeholder={placeholder}
              className={cx("field-sizing-content max-h-[140px] min-h-[24px] w-full resize-none bg-transparent py-2 text-[14.5px] leading-[1.5] text-ink outline-none placeholder:text-faint",
                dictation !== "idle" && dictation !== "starting" && "placeholder:text-accent-ink")}
            />
          </label>
          {/* Pressing it keeps the box focused, so the dictated words land in it. */}
          <div className="flex shrink-0 items-center gap-1.5 pb-1">
          <button type="button" onMouseDown={event => event.preventDefault()} onClick={dictate}
            aria-label={dictation === "idle" ? t("ask.dictate") : t("ask.stop_dictating")} title={dictation === "idle" ? t("ask.dictate") : t("ask.stop_dictating")}
            aria-pressed={dictation !== "idle"}
            className={cx("flex size-8 shrink-0 items-center justify-center rounded-[8px] transition-[background-color,color,transform] duration-150 ease-out-soft active:scale-[0.98]",
              dictation === "idle" ? "border border-line-strong text-ink-2 hover:bg-tint hover:text-ink" : "bg-tint-strong text-accent-ink")}>
            {dictation === "listening" ? <RiStopLine size={16} /> : <RiMicLine size={16} />}
          </button>
          <button type="button" onClick={send} disabled={!text.trim() || sending} aria-label={t("ask.send")} title={t("ask.send")}
            className="flex size-8 shrink-0 items-center justify-center rounded-[8px] bg-accent text-on-accent transition-[opacity,transform] duration-150 ease-out-soft enabled:hover:opacity-90 enabled:active:scale-[0.98] disabled:opacity-40">
            <RiArrowUpLine size={17} />
          </button>
          </div>
        </div>
      )}
    </div>
  );
}
