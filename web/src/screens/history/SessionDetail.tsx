import { RiArrowLeftLine, RiDeleteBinLine, RiFileCopyLine, RiMore2Fill, RiRefreshLine, RiSave3Line, RiSendPlaneLine, RiStopLine, RiToolsLine } from "@remixicon/react";
import { useCallback, useEffect, useRef, useState, type FormEvent, type ReactNode } from "react";
import { useTranslation } from "react-i18next";
import { agentName } from "@/lib/agents";
import { invoke, type BridgeError } from "@/lib/bridge";
import { useNative } from "@/lib/useNative";
import { Button, Card, IconButton, Menu, PageHeader, Prose, Spinner, TextArea, useConfirm, useToast } from "@/ui";
import { ConfirmDialog, useFailure } from "@/screens/library-shared";
import { toolName } from "@/overlay/activity";
import { TaskRunChoice } from "@/screens/agents/RunChoice";
import { AppIcon } from "@/screens/formatting/Kinds";
import { AudioPlayer } from "./AudioPlayer";
import { agentPayload, appName, latestHandoff, sessionTime, spoken, toolPayload, type Entry, type Session } from "./model";

/** One message in a conversation: a small label above, the text below, a copy button on hover. */
function Message({ label, children, copy, tone }: { label: ReactNode; children: ReactNode; copy?: string; tone?: "danger" }) {
  const { t } = useTranslation("history");
  const notify = useToast();
  return (
    <div className="group pb-7 [overflow-wrap:anywhere]">
      <div className="mb-1 flex min-h-8 items-center justify-between gap-3">
        <span className={tone === "danger" ? "sz-status !text-danger" : "sz-label"}>{label}</span>
        {copy && (
          <IconButton label={t("detail.copy_message")} className="opacity-0 transition-opacity group-focus-within:opacity-100 group-hover:opacity-100"
            onClick={() => invoke("clipboard_write_text", { text: copy }).then(() => notify({ tone: "success", title: t("detail.copied") }), () => {})}>
            <RiFileCopyLine size={16} />
          </IconButton>
        )}
      </div>
      {children}
    </div>
  );
}

export type ReplyDraft = { text: string; pending?: symbol; unconfirmed?: string };

export function SessionDetail({ id, draft, updateDraft, onBack, onDeleted }: {
  id: string; draft?: ReplyDraft; updateDraft: (change: (current: ReplyDraft) => ReplyDraft) => void;
  onBack: () => void; onDeleted: () => void;
}) {
  const { t, i18n } = useTranslation("history");
  const { t: tApp } = useTranslation("app");
  // Sayzen's own tools are named as the notch names them, in the person's language.
  const { t: words } = useTranslation("overlay");
  const notify = useToast();
  const fail = useFailure();
  const { data: item, error, reload } = useNative<Session>("get_session_detail", { sessionId: id }, ["history-updated", "command-run-changed"]);
  const [confirmDelete, setConfirmDelete] = useState(false);
  const closeConfirm = useCallback(() => setConfirmDelete(false), []);
  const reply = draft?.text ?? "";
  const sending = !!draft?.pending;
  const unconfirmed = draft?.unconfirmed === reply.trim();
  const warning = useRef<HTMLDivElement>(null);
  useEffect(() => {
    // The keyboard shortcut can submit with the reply field at the bottom of the window.
    const element = warning.current;
    if (element && (document.activeElement === document.body || element.closest("form")?.contains(document.activeElement))) {
      element.scrollIntoView({ block: "nearest" });
    }
  }, [unconfirmed]);
  // A palette jump can replace this session before the engine acknowledges a reply.
  const active = useRef(false);
  useEffect(() => {
    active.current = true;
    return () => { active.current = false; };
  }, []);
  const confirm = useConfirm();

  const back = (
    <Button autoFocus variant="ghost" size="sm" icon={<RiArrowLeftLine size={16} />} onClick={onBack} className="-ml-3 mb-4">
      {t("title")}
    </Button>
  );
  if (error) return <div>{back}<p className="text-[14px] text-muted">{t("detail.missing")}</p></div>;
  if (!item) return <div>{back}<div className="flex justify-center py-20 text-muted"><Spinner size={20} /></div></div>;

  const at = sessionTime(item);
  const app = appName(item);
  const command = item.session.mode !== "dictation";
  // A conversation keeps each thing said with its own recording; the others have one.
  const conversation = item.session.mode === "assistant";
  const said = spoken(item);
  const audioPath = item.entries.find(entry => entry.audio_path)?.audio_path ?? null;
  const handoff = latestHandoff(item);
  const answers = item.entries.filter(entry => entry.role === "assistant" && !entry.is_error && !agentPayload(entry).result);
  const copyText = command ? (answers.at(-1)?.content || said?.content || "") : (said?.content ?? "");
  const when = at.toLocaleString(i18n.language, { weekday: "long", day: "numeric", month: "long", hour: "2-digit", minute: "2-digit", hourCycle: "h23" });

  const copy = () => invoke("clipboard_write_text", { text: copyText }).then(() => notify({ tone: "success", title: t("detail.copied") }), fail);
  // A Command still working on a follow-up stops here as it would in the island.
  const stop = () => invoke<boolean>("stop_command_run", { sessionId: id }).then(stopped => { reload(); notify({ tone: "success", title: t(stopped ? "detail.stopped" : "detail.already_done") }); }, fail);
  const remove = () => invoke("delete_history_session", { sessionId: id }).then(() => { notify({ tone: "success", title: t("detail.deleted") }); onDeleted(); }, failure => { fail(failure); throw failure; });
  const saveAudio = () => audioPath && invoke<boolean>("download_audio", { audioPath }).then(saved => { if (saved) notify({ tone: "success", title: t("detail.audio_saved") }); }, fail);
  const retranscribe = () => audioPath && invoke("retranscribe_session", { sessionId: id, audioPath }).then(() => { reload(); notify({ tone: "success", title: t("detail.retranscribed") }); }, fail);
  const send = async (event?: FormEvent) => {
    event?.preventDefault();
    if (sending || unconfirmed || !handoff || !reply.trim()) return;
    const pending = Symbol();
    updateDraft(current => ({ ...current, pending }));
    const finish = () => updateDraft(current => current.pending === pending ? { text: current.text === reply ? "" : current.text } : current);
    try {
      await invoke("reply_agent_task_from_history", { sessionId: id, taskId: handoff.taskId, message: reply.trim() });
      finish();
      if (!active.current) return;
      reload();
      notify({ tone: "success", title: t("detail.reply_sent", { agent: agentName(handoff.agent) }) });
    } catch (failure) {
      if ((failure as BridgeError)?.code === "timeout") {
        // The task can start before the reply reaches this page. Only a new, accepted handoff
        // for this message and task is evidence. Missing history never proves it wasn't sent.
        const previous = new Set(item.entries.map(entry => entry.id));
        const saved = await invoke<Session>("get_session_detail", { sessionId: id }).catch(() => null);
        const recorded = saved?.entries.some((entry, index) => {
          const result = agentPayload(entry).handoff;
          const request = saved.entries[index - 1];
          return result?.op === "reply" && !result.refused && result.taskId === handoff.taskId
            && request?.role === "user" && request.content.trim() === reply.trim()
            && !previous.has(request.id) && !previous.has(entry.id);
        });
        if (recorded) finish();
        else updateDraft(current => current.pending === pending ? { text: current.text, unconfirmed: reply.trim() } : current);
        if (active.current) reload();
        return;
      }
      updateDraft(current => current.pending === pending ? { text: current.text } : current);
      if (active.current) fail(failure);
    }
  };

  const entry = (value: Entry, index: number) => {
    if (value.role === "tool") {
      const tool = toolPayload(value);
      const failed = ["error", "failed", "blocked"].includes(tool.status ?? "");
      return (
        <div key={value.id} className="flex items-center gap-2.5 pb-5 text-[13px] text-muted">
          <RiToolsLine size={15} className="shrink-0 text-faint" aria-hidden />
          <span className="min-w-0 truncate">{t(failed ? "detail.tool_failed" : "detail.tool", { tool: toolName(tool.serverId ?? "", tool.toolName ?? "", tool.toolTitle || tool.label || value.content, words) })}</span>
        </div>
      );
    }
    if (value.role === "assistant") {
      const { handoff: sent, result } = agentPayload(value);
      if (sent) {
        return (
          <Message key={value.id} label={t(sent.op === "reply" ? "detail.replied_to" : "detail.handed_to", { agent: agentName(sent.agent) })} copy={sent.brief}>
            {sent.title && sent.op === "start" && <div className="mb-1.5 text-[15px] font-medium text-ink">{sent.title}</div>}
            <Prose text={sent.brief || value.content} />
            {sent.refused && <p className="mt-2 text-[13px] text-muted">{t("detail.refused")}</p>}
          </Message>
        );
      }
      if (result) {
        const finished = result.outcome === "finished";
        return (
          <Message key={value.id} label={t(finished ? "detail.agent_finished" : "detail.agent_failed", { agent: agentName(result.agent) })} copy={value.content} tone={finished ? undefined : "danger"}>
            {value.content ? <Prose text={value.content} /> : <p className="text-[14px] text-muted">{result.title}</p>}
          </Message>
        );
      }
      return (
        <Message key={value.id} label={value.is_error ? t("detail.failed") : t("detail.answer")} copy={value.is_error ? undefined : value.content} tone={value.is_error ? "danger" : undefined}>
          {value.is_error ? <p className="text-[14px] text-danger" data-selectable>{value.content}</p> : <Prose text={value.content} />}
        </Message>
      );
    }
    // What you said (a dictation, or a command's request).
    const raw = value.raw_content?.trim();
    const context = value.context;
    return (
      <Message key={value.id} label={value.is_error ? t("detail.failed") : conversation ? t("detail.said") : command ? (index === 0 ? t("detail.you_asked") : t("detail.you_said")) : t("detail.transcript")} copy={value.is_error ? undefined : value.content} tone={value.is_error ? "danger" : undefined}>
        {context?.selectedText && (
          <blockquote className="mb-3 rounded-[8px] bg-tint px-3 py-2 text-[13px] text-muted">
            <span className="sz-label mb-1 block">{context.source?.name ? t("detail.selected_in", { app: context.source.name }) : t("detail.selected")}</span>
            <span className="line-clamp-4 whitespace-pre-wrap" data-selectable>{context.selectedText}</span>
          </blockquote>
        )}
        {context?.image && (
          <figure className="mb-3">
            <figcaption className="sz-label mb-1.5">{context.image.kind === "screen" ? t("detail.image_screen") : t("detail.image_clipboard")}</figcaption>
            <img src={context.image.thumbnailDataUri} alt={t("detail.image")} className="max-h-40 rounded-[8px] border border-line" />
          </figure>
        )}
        <p className={value.is_error ? "text-[14px] text-danger" : "text-[18px] leading-relaxed text-ink"} data-selectable>
          <span className="whitespace-pre-wrap">{value.content}</span>
        </p>
        {conversation && value.audio_path && <div className="mt-3"><AudioPlayer path={value.audio_path} durationMs={0} /></div>}
        {raw && raw !== value.content.trim() && (
          <div className="mt-4">
            <div className="sz-label mb-1.5">{t("detail.original")}</div>
            <p className="text-[14px] leading-relaxed whitespace-pre-wrap text-muted" data-selectable>{raw}</p>
          </div>
        )}
      </Message>
    );
  };

  const more = [
    ...(audioPath ? [
      { label: t("detail.save_audio"), icon: <RiSave3Line size={17} />, onSelect: saveAudio },
      { label: t("detail.retranscribe"), icon: <RiRefreshLine size={17} />, onSelect: () => confirm({
        title: t("detail.retranscribe_title"), description: t("detail.retranscribe_description"), confirm: t("detail.retranscribe"), onConfirm: retranscribe,
      }) },
    ] : []),
    { label: tApp("actions.delete"), icon: <RiDeleteBinLine size={17} />, danger: true, onSelect: () => setConfirmDelete(true) },
  ];

  return (
    <div>
      {back}
      <PageHeader
        title={t(`kind.${item.session.mode}`)}
        actions={<>
          {item.session.running && <Button icon={<RiStopLine size={17} />} onClick={stop} className="hover:!bg-danger-tint hover:!text-danger">{t("detail.stop")}</Button>}
          <Menu items={more} trigger={(open, isOpen) => <IconButton label={t("detail.more")} aria-haspopup="menu" aria-expanded={isOpen} onClick={open} className="size-9"><RiMore2Fill size={18} /></IconButton>} />
          <Button icon={<RiFileCopyLine size={17} />} onClick={copy} disabled={!copyText}>{tApp("actions.copy")}</Button>
        </>}
      />

      <p className="-mt-5 mb-6 flex items-center gap-4 text-[13px] text-muted">
        <span>{when}</span>
        {app && <span className="flex items-center gap-1.5"><AppIcon src={item.session.app_icon_path} name={app} size={16} letter={false} />{app}</span>}
      </p>

      {audioPath && !conversation && (
        <Card className="mb-8 !px-5 !py-4">
          <AudioPlayer path={audioPath} durationMs={item.session.audio_duration_ms} />
        </Card>
      )}

      {item.entries.map(entry)}

      {handoff && (
        <form onSubmit={send} className="mt-2">
          <label htmlFor="agent-reply" className="sz-label mb-2 block">{t("detail.reply_label", { agent: agentName(handoff.agent) })}</label>
          <TextArea id="agent-reply" value={reply} onChange={event => {
            const text = event.target.value;
            updateDraft(current => ({ ...current, text }));
          }} placeholder={t("detail.reply_placeholder")} rows={3}
            onKeyDown={event => {
              if (event.key === "Enter" && (event.metaKey || event.ctrlKey) && !event.nativeEvent.isComposing) {
                event.preventDefault();
                if (!event.repeat) send();
              }
            }} />
          {unconfirmed && <div ref={warning} className="mt-2 flex flex-wrap items-center gap-2">
            <span role="alert" className="text-[13px] text-warning">{t("detail.unconfirmed")}</span>
            <Button size="sm" onClick={() => updateDraft(current => ({ text: current.text }))}>{t("detail.checked")}</Button>
          </div>}
          <div className="mt-3 flex flex-wrap items-center justify-between gap-3">
            <TaskRunChoice taskId={handoff.taskId} agentName={agentName(handoff.agent)} />
            <Button type="submit" variant="primary" icon={<RiSendPlaneLine size={17} />} loading={sending} disabled={unconfirmed || !reply.trim()} className="ml-auto">{t("detail.send")}</Button>
          </div>
        </form>
      )}

      <ConfirmDialog open={confirmDelete} onClose={closeConfirm} onConfirm={remove}
        title={t("detail.confirm_title")} description={t("detail.confirm_description")} confirm={tApp("actions.delete")} />
    </div>
  );
}
