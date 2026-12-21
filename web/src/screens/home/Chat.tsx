import { useEffect, useRef } from "react";
import { useTranslation } from "react-i18next";
import { invoke } from "@/lib/bridge";
import { toolWords, type ToolCall } from "@/overlay/activity";
import { Button, Card, Prose, cx } from "@/ui";
import type { Chat as ChatState, ChatStep } from "./types";

/** A step of a turn still being answered, worded as the notch words it ("Reading your mail"). */
function StepLine({ step }: { step: ChatStep }) {
  const { t } = useTranslation("overlay");
  const [server, ...rest] = step.name.replace(/^mcp__/, "").split("__");
  const call: ToolCall = {
    id: step.id, serverId: server ?? "", toolName: rest.join("__"), title: rest.join("__"), args: step.arguments ?? {},
    status: step.status === "running" ? "running" : step.status === "error" ? "failed" : "done", startedAt: 0,
  };
  const words = toolWords(call, t);
  return (
    <li className="flex min-w-0 items-baseline gap-2 text-[13px] text-muted">
      <span className={cx("shrink-0", words.state === "running" && "sz-shimmer")}>{words.label}</span>
      {words.detail && <span className="truncate text-faint">{words.detail}</span>}
    </li>
  );
}

/** Home's conversation: what was typed and what Sayzen answered, newest at the bottom. */
export function Chat({ chat, approvalWaiting }: { chat: ChatState; approvalWaiting: boolean }) {
  const { t } = useTranslation("home");
  const scroller = useRef<HTMLDivElement>(null);
  const last = chat.turns.at(-1);
  // Each new turn, and each piece of a reply as it streams, keeps the latest words in view.
  // Only the card scrolls: the page stays where the person is reading.
  useEffect(() => { const box = scroller.current; if (box) box.scrollTop = box.scrollHeight; }, [chat.turns.length, last?.reply.length, last?.steps?.length, last?.results?.length]);

  return (
    <Card padded={false} className="overflow-hidden">
      <header className="flex items-center justify-between border-b border-line py-2 pr-2 pl-5">
        <h2 className="sz-title">{t("chat.sayzen")}</h2>
        <Button variant="ghost" size="sm" onClick={() => invoke("assistant_chat_new").catch(() => {})}>{t("composer.new_chat")}</Button>
      </header>
      <div ref={scroller} className="max-h-[440px] overflow-y-auto px-5 py-4">
        <ol className="flex flex-col gap-5">
          {chat.turns.map((turn, index) => {
            const steps = turn.steps?.filter(step => step.name !== "mcp__sayzen__assistant_task");
            return (
            <li key={index} className="flex flex-col gap-3">
              <div className="ml-auto max-w-[78%] rounded-[12px] rounded-br-[6px] bg-tint px-3.5 py-2 text-[14.5px] leading-[1.5] text-ink" data-selectable>{turn.said}</div>
              <div className="max-w-[92%]">
                {turn.pending && !!steps?.length && (
                  <ul className="mb-2 flex flex-col gap-1">{steps.map(step => <StepLine key={step.id} step={step} />)}</ul>
                )}
                {turn.reply ? <Prose text={turn.reply} /> : turn.pending ? (
                  <span className="sz-shimmer text-[14px]">{approvalWaiting ? t("chat.approval") : t("chat.thinking")}</span>
                ) : null}
                {turn.results?.map(result => (
                  <div key={result.id} className="mt-3" data-selectable>
                    <h3 className="mb-1 text-[13px] font-medium text-muted">{result.title}</h3>
                    <Prose text={result.reply} />
                  </div>
                ))}
              </div>
            </li>
            );
          })}
        </ol>
        {chat.error && !chat.thinking && <p className="mt-4 text-[13px] text-warning">{chat.error}</p>}
      </div>
    </Card>
  );
}
