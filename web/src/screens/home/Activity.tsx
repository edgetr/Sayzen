import { RiCloseLine } from "@remixicon/react";
import { useState } from "react";
import { useTranslation } from "react-i18next";
import { invoke } from "@/lib/bridge";
import { IconButton, Prose, cx } from "@/ui";
import { agentName, folderName, isRunning, type AgentTask } from "../agents/types";
import { stamp, type FeedItem } from "./types";

type Row = { key: string; at: number; who: string; text: string; failed: boolean; unread: boolean; feedId?: string };

/** What Sayzen did on its own, newest first: the pulse's notes, schedules' results and the agents' finished tasks. */
export function rowsOf(feed: FeedItem[], tasks: AgentTask[], t: (key: string, values?: Record<string, unknown>) => string): Row[] {
  const fromFeed = feed.map(item => ({
    key: item.id, at: new Date(item.at).getTime(), feedId: item.kind === "task" ? undefined : item.id, unread: !item.read, failed: item.outcome === "failed",
    who: item.kind === "task" ? item.title : item.kind === "schedule" ? item.title || t("source.schedule") : t("source.pulse"), text: item.text,
  }));
  const week = Date.now() - 7 * 86_400_000;
  const fromTasks = tasks.filter(task => !isRunning(task) && (task.finishedAtMs ?? task.updatedAtMs ?? 0) > week).map(task => ({
    key: `task:${task.id}`, at: task.finishedAtMs ?? task.updatedAtMs ?? 0, unread: false, failed: task.status === "failed",
    who: agentName(task.agent),
    text: [task.title ? `**${task.title}**` : folderName(task.project), task.finalText ?? (task.status === "interrupted" ? t("outcome.stopped") : "")].filter(Boolean).join("\n\n"),
  }));
  return [...fromFeed, ...fromTasks].sort((a, b) => b.at - a.at).slice(0, 30);
}

function ActivityRow({ row, now }: { row: Row; now: number }) {
  const { t, i18n } = useTranslation("home");
  const [open, setOpen] = useState(false);
  const long = row.text.length > 220 || row.text.split("\n").length > 3;
  return (
    <li className={cx("group relative grid grid-cols-[64px_1fr_auto] gap-4 border-b border-line py-4", row.unread && "before:absolute before:top-4 before:bottom-4 before:-left-4 before:w-[2px] before:rounded-full before:bg-accent")}>
      <time className="sz-label pt-[3px]">{stamp(row.at, i18n.language, now)}</time>
      <div className="min-w-0">
        {/* Who it was is a label; that it couldn't finish is a status word. */}
        <div className="mb-1.5 flex items-baseline gap-3">
          <span className="sz-label !text-accent-ink">{row.who}</span>
          {row.failed && <span className="sz-status text-warning">{t("outcome.failed")}</span>}
        </div>
        <div className={cx(!open && long && "line-clamp-3")}><Prose text={row.text} className="!text-[14px]" /></div>
        {long && <button type="button" className="mt-1.5 text-[12px] text-muted hover:text-ink" onClick={() => setOpen(value => !value)}>{t(open ? "show_less" : "show_more")}</button>}
      </div>
      {row.feedId ? (
        <IconButton label={t("remove")} className="opacity-0 transition-opacity group-hover:opacity-100 focus-visible:opacity-100"
          onClick={() => invoke("assistant_feed_remove", { id: row.feedId }).catch(() => {})}><RiCloseLine size={16} /></IconButton>
      ) : <span />}
    </li>
  );
}

export function Activity({ rows, now }: { rows: Row[]; now: number }) {
  const { t } = useTranslation("home");
  return (
    <section>
      <header className="flex min-h-[34px] items-center border-b border-line pb-2.5"><h2 className="sz-title">{t("activity")}</h2></header>
      {rows.length === 0 ? <p className="max-w-[52ch] py-4 text-[14px] text-muted">{t("activity_empty")}</p> : (
        <ol>{rows.map(row => <ActivityRow key={row.key} row={row} now={now} />)}</ol>
      )}
    </section>
  );
}
