import { useEffect, useMemo } from "react";
import { useTranslation } from "react-i18next";
import { invoke, listen } from "@/lib/bridge";
import { useNative } from "@/lib/useNative";
import { PageHeader, cx } from "@/ui";
import type { AgentTask } from "../agents/types";
import { Activity, rowsOf } from "./Activity";
import { Chat } from "./Chat";
import { Console } from "./Console";
import { Pulse } from "./Pulse";
import { Schedules } from "./Schedules";
import { useAssistantHome, useNow } from "./types";

/** Home: Sayzen at work. The box to tell it something, the conversation, what it did on its own, its schedules and
 *  pulse. What it is doing right now is the sidebar's to say (app/state.ts), and the dictation totals are Insights'. */
export default function Home() {
  const { t } = useTranslation("home");
  const { data: tasks, error: tasksError, setData: setTasks } = useNative<AgentTask[]>("get_agent_tasks", {}, ["agent-task-deleted"]);
  const { data: home, error: homeError } = useAssistantHome();
  // What sits under the console (the conversation, Activity, schedules) is drawn once both lists have answered, so
  // nothing there is pushed down when the later one lands.
  const answered = (home !== undefined || !!homeError) && (tasks !== undefined || !!tasksError);
  // Nothing on Home counts seconds: its times are minutes ("in 4 min", 16:05).
  const now = useNow(30_000);

  // A task's change arrives on its own; the list keeps the newest version of each.
  useEffect(() => listen<AgentTask>("agent-task-updated", task => {
    if (task?.id) setTasks(current => [task, ...(current ?? []).filter(item => item.id !== task.id)]);
  }), [setTasks]);
  // Opening Home is reading what Sayzen said on its own.
  const unread = home?.feed.some(item => !item.read);
  useEffect(() => { if (unread) { const timer = window.setTimeout(() => invoke("assistant_feed_read").catch(() => {}), 2_500); return () => window.clearTimeout(timer); } }, [unread]);

  const rows = useMemo(() => rowsOf(home?.feed ?? [], tasks ?? [], t), [home?.feed, tasks, t]);

  return (
    <div>
      <PageHeader title={t("title")} />
      <div className="flex flex-col gap-8">
        <Console home={home} />

        {answered && <>
          {home?.chat && home.chat.turns.length > 0 && <Chat chat={home.chat} approvalWaiting={home.approvalWaiting} />}

          {/* Without activity its column goes, and the schedules and the pulse share the width. */}
          <div className={cx("grid gap-x-10 gap-y-8", rows.length > 0 ? "grid-cols-[minmax(0,1.55fr)_minmax(0,1fr)]" : "grid-cols-2")}>
            {rows.length > 0 && <Activity rows={rows} now={now} />}
            <div className={cx("min-w-0", rows.length > 0 ? "flex flex-col gap-8" : "contents")}>
              <Schedules schedules={home?.schedules ?? []} running={home?.running ?? null} />
              <Pulse home={home} />
            </div>
          </div>
        </>}
      </div>
    </div>
  );
}
