import { RiCloseLine } from "@remixicon/react";
import { useState } from "react";
import { useTranslation } from "react-i18next";
import { invoke } from "@/lib/bridge";
import { Button, IconButton, Prose, cx } from "@/ui";
import { agentName, folderName, isRunning, type AgentTask } from "../agents/types";
import { stamp, type FeedItem } from "./types";

type Row = { key: string; at: number; who: string; text: string; failed: boolean; feedId?: string };

/** What Sayzen did on its own, newest first: the pulse's notes, schedules' results and the agents' finished tasks. */
export function rowsOf(feed: FeedItem[], tasks: AgentTask[], t: (key: string, values?: Record<string, unknown>) => string): Row[] {
  const fromFeed = feed.map(item => ({
    key: item.id, at: new Date(item.at).getTime(), feedId: item.kind === "task" ? undefined : item.id, failed: item.outcome === "failed",
    who: item.kind === "task" ? item.title : item.kind === "schedule" ? item.title || t("source.schedule") : t("source.pulse"), text: item.text,
  }));
  const week = Date.now() - 7 * 86_400_000;
  const fromTasks = tasks.filter(task => !isRunning(task) && (task.finishedAtMs ?? task.updatedAtMs ?? 0) > week).map(task => ({
    key: `task:${task.id}`, at: task.finishedAtMs ?? task.updatedAtMs ?? 0, failed: task.status === "failed",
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
    <li className="group grid grid-cols-[64px_1fr_auto] gap-4 py-3">
      <time className="sz-label pt-[3px]">{stamp(row.at, i18n.language, now)}</time>
      <div className="min-w-0">
        {/* Who it was is a label; that it couldn't finish is a status word. */}
        <div className="mb-1 flex items-baseline gap-3">
          <span className="sz-label">{row.who}</span>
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

/** How many are shown before Show more. */
const FIRST = 6;

export function Activity({ rows, now }: { rows: Row[]; now: number }) {
  const { t } = useTranslation("home");
  const [all, setAll] = useState(false);
  const shown = all ? rows : rows.slice(0, FIRST);
  return (
    <section>
      <header className="flex min-h-8 items-center"><h2 className="sz-title">{t("activity")}</h2></header>
      <ol>{shown.map(row => <ActivityRow key={row.key} row={row} now={now} />)}</ol>
      {rows.length > FIRST && <Button variant="ghost" size="sm" className="mt-1 ml-[68px]" onClick={() => setAll(value => !value)}>{t(all ? "show_less" : "show_more")}</Button>}
    </section>
  );
}
