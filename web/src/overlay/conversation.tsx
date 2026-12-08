// A hands-free conversation in the island: a top line saying what it's doing (listening, with the voice bars, or
// thinking) and its End or Close button; the tasks it started, each with its state; under them, what was just said,
// the tools the answer is using, and the reply. Like an answer, the top line and the tasks stay put while the rest
// scrolls.
import { useLayoutEffect, useRef } from "react";
import { ToolLine, type ToolCall } from "./activity";
import { KeyButton } from "./components";
import { Bars } from "./pill";
import { Rich } from "./markdown";
import { TaskRows } from "./tasks";
import type { AssistantTask, Conversation, ConversationStep } from "./native";

type T = (key: string, values?: Record<string, unknown>) => string;

const HIDDEN_STEPS = new Set(["end_conversation", "mcp__sayzen__assistant_task"]);

/** When each step was first seen, so a line that is already there doesn't play its entrance again. */
const seen = new Map<string, number>();
function asCall(step: ConversationStep): ToolCall {
  const now = performance.now();
  if (!seen.has(step.id)) seen.set(step.id, now);
  if (seen.size > 400) seen.delete(seen.keys().next().value!);
  const status = step.status === "running" ? "running" : step.status === "error" || step.status === "failed" ? "failed" : "done";
  return { id: step.id, serverId: step.serverId ?? "", toolName: step.toolName ?? step.name, title: step.title ?? step.name,
           args: step.arguments ?? {}, status, startedAt: seen.get(step.id)!, endedAt: status === "running" ? undefined : now };
}

export function ConversationView({ conversation, tasks, t, onEnd, onClose }: { conversation: Conversation; tasks: AssistantTask[]; t: T; onEnd: () => void; onClose: () => void }) {
  const { phase, speaking, thinking } = conversation;
  const scroller = useRef<HTMLDivElement>(null);
  // Follow the newest words and the reply as they arrive, unless the person scrolled up to read.
  const pinned = useRef(true);
  useLayoutEffect(() => {
    const element = scroller.current;
    if (!element) return;
    const update = () => {
      element.classList.toggle("more", element.scrollTop + element.clientHeight < element.scrollHeight - 2);
      element.classList.toggle("above", element.scrollTop > 2);
    };
    const onScroll = () => { pinned.current = element.scrollTop + element.clientHeight >= element.scrollHeight - 8; update(); };
    element.addEventListener("scroll", onScroll, { passive: true });
    update();
    return () => element.removeEventListener("scroll", onScroll);
  }, []);
  useLayoutEffect(() => {
    const element = scroller.current;
    if (element && pinned.current) element.scrollTop = element.scrollHeight;
  });
  const status = phase === "ended" ? t("conversation.ended")
    : phase === "paused" ? t("conversation.paused")
    : thinking ? t("thinking")
    : phase === "finishing" ? t("conversation.finishing")
    : t("listening");
  const listening = phase === "listening" && !thinking;
  const heard = conversation.heard.slice(-3);
  // Starting or updating a task shows as its row above, not as a tool line.
  const steps = conversation.steps.filter(step => !HIDDEN_STEPS.has(step.name)).map(asCall);
  return (
    <div className="sz-answer sz-conversation" data-phase={phase}>
      <div className="sz-answer-head">
        <div className="sz-conversation-status">
          {listening && <Bars levels={speaking ? conversation.levels : undefined} />}
          <span className={`sz-status${thinking || (listening && speaking) ? " sz-shimmer" : ""}`}>{status}</span>
        </div>
        <div className="sz-actions">
          {phase === "ended"
            ? <KeyButton keyLabel="esc" onClick={onClose}>{t("close")}</KeyButton>
            : <KeyButton keyLabel="esc" onClick={onEnd}>{t("conversation.end")}</KeyButton>}
        </div>
      </div>
      <TaskRows tasks={tasks} t={t} />
      <div className="sz-answer-scroll" ref={scroller}>
        <div>
          {heard.length > 0 && (
            <div className="sz-heard">
              {heard.map(item => <p key={item.id} className={item.pending ? "pending sz-shimmer" : undefined}>{item.pending ? t("conversation.hearing") : item.text}</p>)}
            </div>
          )}
          {steps.length > 0 && <div className="sz-log">{steps.map(call => <ToolLine key={call.id} call={call} t={t} />)}</div>}
          {conversation.reply && <Rich className="sz-stream" text={conversation.reply} streaming={thinking} />}
          {conversation.error && <p className="sz-error">{conversation.errorCode ? t(`conversation.errors.${conversation.errorCode}`, { defaultValue: conversation.error }) : conversation.error}</p>}
        </div>
      </div>
    </div>
  );
}
