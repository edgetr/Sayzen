import { useEffect, useMemo, useState } from "react";
import { useTranslation } from "react-i18next";
import { invoke, listen } from "@/lib/bridge";
import { useSettings } from "@/lib/settings";
import { useBindingKeys } from "@/lib/useBindingKeys";
import { useNative } from "@/lib/useNative";
import { workingNow } from "@/app/state";
import { PageHeader, reducedMotion } from "@/ui";
import type { AgentTask } from "../agents/types";
import { Activity, rowsOf } from "./Activity";
import { Chat } from "./Chat";
import { Console } from "./Console";
import { Pulse } from "./Pulse";
import { Schedules } from "./Schedules";
import { dateFormat, useAssistantHome, useNow } from "./types";

/** A total that, when it changes, lifts its old value away as the new one settles; one that doesn't stays still.
 *  Nothing moves while `still` (the numbers are loading). */
function ChangingValue({ value, still }: { value: string; still: boolean }) {
  const [shown, setShown] = useState({ value, still, previous: null as string | null, key: 0 });
  if (shown.value !== value || shown.still !== still) {
    const moves = shown.value !== value && !shown.still && !still && !reducedMotion();
    setShown({ value, still, previous: moves ? shown.value : shown.value === value ? shown.previous : null, key: shown.key + (shown.value !== value ? 1 : 0) });
  }
  useEffect(() => {
    if (shown.previous === null) return;
    const timer = window.setTimeout(() => setShown(current => ({ ...current, previous: null })), 320);
    return () => window.clearTimeout(timer);
  }, [shown.previous, shown.key]);
  return (
    <span className="inline-grid">
      {shown.previous !== null && (
        <span key={`was-${shown.key}`} aria-hidden className="text-right [grid-area:1/1]" style={{ animation: "sz-value-out 160ms cubic-bezier(0.4, 0, 1, 1) forwards" }}>{shown.previous}</span>
      )}
      <span key={shown.key} className="text-right [grid-area:1/1]" style={{ animation: shown.previous !== null ? "sz-value-in 240ms var(--ease-out-soft) 80ms both" : undefined }}>{shown.value}</span>
    </span>
  );
}

/** Swift: AppBackend.analytics(). Speed and time saved come from UsageStatistics, which counts spoken dictations only. */
type Analytics = {
  productivity?: { words_per_minute?: number; time_saved_ms?: number; typing_wpm?: number };
  engagement?: { current_day_streak?: number };
};

function duration(ms: number, t: (key: string, values?: Record<string, unknown>) => string) {
  const minutes = Math.max(0, Math.round(ms / 60000));
  return minutes >= 60 ? t("hours_minutes", { hours: Math.floor(minutes / 60), minutes: minutes % 60 }) : t("minutes", { minutes });
}

/** Home: Sayzen at work. The box to tell it something, the conversation, what it did on its own, its schedules and
 *  pulse, and the dictation totals. What it is doing right now is the sidebar's to say (app/state.ts); the composer
 *  repeats it in a word while it works. */
export default function Home() {
  const { t, i18n } = useTranslation("home");
  const { settings } = useSettings();
  const { data: analytics } = useNative<Analytics>("get_analytics", {}, ["history-updated"]);
  const { data: tasks, error: tasksError, setData: setTasks } = useNative<AgentTask[]>("get_agent_tasks", {}, ["agent-task-deleted"]);
  const { data: home, error: homeError } = useAssistantHome();
  // What sits under the console (the conversation, Activity, schedules) is drawn once both lists have answered, so
  // nothing there is pushed down when the later one lands.
  const answered = (home !== undefined || !!homeError) && (tasks !== undefined || !!tasksError);
  const dictateKeys = useBindingKeys(settings?.hotkeys?.push_to_talk);
  const talkKeys = useBindingKeys(settings?.hotkeys?.persistent_command);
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
  const working = workingNow(home, tasks ?? []);
  const today = dateFormat(i18n.language, "today").format(now);

  const savedMs = analytics?.productivity?.time_saved_ms ?? 0;
  const stats = [
    { label: t("time_saved"), value: duration(savedMs, t) },
    { label: t("speed"), value: t("wpm", { value: Math.round(analytics?.productivity?.words_per_minute ?? 0) }) },
    { label: t("streak"), value: t("days", { count: analytics?.engagement?.current_day_streak ?? 0 }) },
  ];

  return (
    <div>
      <PageHeader label={today} title={t("title")} />
      <div className="flex flex-col gap-8">
      <Console home={home} working={working} dictateKeys={dictateKeys} talkKeys={talkKeys} />

      {answered && <>
      {home?.chat && home.chat.turns.length > 0 && <Chat chat={home.chat} approvalWaiting={home.approvalWaiting} />}

      <div className="grid grid-cols-[minmax(0,1.55fr)_minmax(0,1fr)] gap-8">
        <Activity rows={rows} now={now} />
        <div className="flex min-w-0 flex-col gap-8">
          <Schedules schedules={home?.schedules ?? []} running={home?.running ?? null} now={now} />
          <Pulse home={home} now={now} />
          <section>
            <header className="flex min-h-[34px] items-center border-b border-line pb-2.5"><h2 className="sz-title">{t("totals")}</h2></header>
            {stats.map(stat => (
              <div key={stat.label} className="flex items-baseline justify-between gap-4 border-b border-line py-2.5">
                <span className="text-[13px] text-muted">{stat.label}</span>
                <b className="text-[18px] leading-[1.2] font-medium tabular-nums text-ink"><ChangingValue value={stat.value} still={!analytics} /></b>
              </div>
            ))}
          </section>
        </div>
      </div>
      </>}
      </div>
    </div>
  );
}
