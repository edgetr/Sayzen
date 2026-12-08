import { RiRefreshLine, RiSettings3Line } from "@remixicon/react";
import { useCallback, useEffect, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { useNavigation } from "@/app/navigation";
import { invoke, listen } from "@/lib/bridge";
import { useNative } from "@/lib/useNative";
import { Button, Callout, Collapse, EmptyState, IconButton, PageHeader, PresentItem, Spinner, cx, ease, fold, play, usePresentList } from "@/ui";
import { AgentCard, AgentRow, needsPerson } from "./AgentCard";
import { FinishedTask, RunningTask } from "./TaskRows";
import { isRunning, type Agent, type AgentTask } from "./types";

/** A task that ends while the screen is open hands off from Working to Recent tasks: its card shows how it ended,
 *  steps down and fades (at `leave` ms), its place closes (`gone`), and its row is written into Recent (`arrive`). */
const HANDOFF = { leave: 450, gone: 600, arrive: 700 };
type Handoff = { task: AgentTask; index: number; leaving: boolean };

/** The handed-off row opens, then its words fade in: status and title first, the rest just after. */
function handOff(row: HTMLElement) {
  fold(row, "open", { duration: 260 });
  const delays = { status: 120, title: 160, text: 240, meta: 280 } as Record<string, number>;
  row.querySelectorAll<HTMLElement>("[data-handoff]").forEach(part =>
    play(part, [{ opacity: 0 }, { opacity: 1 }], { delay: delays[part.dataset.handoff ?? ""] ?? 240, duration: 220, easing: ease.linear }));
}
const closeCard = (card: HTMLElement) => fold(card, "shut", { duration: 300 });
const closeRow = (row: HTMLElement) => fold(row, "shut", { duration: 260 });

export default function Agents() {
  const { t } = useTranslation("agents");
  const { go } = useNavigation();
  const agents = useNative<Agent[]>("get_agents");
  const setAgents = agents.setData, reloadAgents = agents.reload;
  // The engine's event carries the agents as they are now; only one without them asks again.
  useEffect(() => listen<Agent[] | null>("agents-changed", list => { if (Array.isArray(list)) setAgents(list); else reloadAgents(); }), [setAgents, reloadAgents]);
  /** What a card's command answered: every agent (Check again), the one it changed (Connect, Disconnect), or nothing
   *  (Sign in and Install only open Terminal). */
  const applyAgents = useCallback((result: unknown) => {
    if (Array.isArray(result)) setAgents(result as Agent[]);
    else if (result && typeof result === "object" && "id" in result) setAgents(current => current?.map(agent => (agent.id === (result as Agent).id ? result as Agent : agent)));
  }, [setAgents]);
  const tasks = useNative<AgentTask[]>("get_agent_tasks");
  const [refreshing, setRefreshing] = useState(false);
  const [handoffs, setHandoffs] = useState<Record<string, Handoff>>({});
  const setTasks = tasks.setData;
  const latest = useRef(tasks.data);
  latest.current = tasks.data;
  const timers = useRef<number[]>([]);
  useEffect(() => () => timers.current.forEach(timer => window.clearTimeout(timer)), []);

  // Each update carries the whole task; merge it in rather than reloading the list.
  useEffect(() => listen<AgentTask>("agent-task-updated", row => {
    if (!row?.id) return;
    const before = latest.current?.find(task => task.id === row.id);
    if (before && isRunning(before) && !isRunning(row)) {
      const index = (latest.current ?? []).filter(isRunning).findIndex(task => task.id === row.id);
      const stage = (change: (current: Record<string, Handoff>) => Record<string, Handoff>, at: number) => timers.current.push(window.setTimeout(() => setHandoffs(change), at));
      setHandoffs(current => ({ ...current, [row.id]: { task: row, index, leaving: false } }));
      stage(current => current[row.id] ? { ...current, [row.id]: { ...current[row.id], leaving: true } } : current, HANDOFF.leave);
      stage(current => current[row.id] ? { ...current, [row.id]: { ...current[row.id], index: -1 } } : current, HANDOFF.gone);
      stage(current => { const { [row.id]: _, ...rest } = current; return rest; }, HANDOFF.arrive);
    }
    setTasks(current => {
      const list = current ?? [];
      const next = list.some(task => task.id === row.id) ? list.map(task => (task.id === row.id ? row : task)) : [row, ...list];
      return next.sort((a, b) => (b.updatedAtMs ?? 0) - (a.updatedAtMs ?? 0));
    });
  }), [setTasks]);

  // A deleted task leaves the list; its row folds shut.
  useEffect(() => listen<{ id: string }>("agent-task-deleted", value => {
    if (value?.id) setTasks(current => current?.filter(task => task.id !== value.id));
  }), [setTasks]);

  const refresh = async () => {
    setRefreshing(true);
    try { agents.setData(await invoke<Agent[]>("refresh_agents")); tasks.reload(); }
    catch { agents.reload(); }
    finally { setRefreshing(false); }
  };

  // A task being handed off stays in Working where it was until its place closes, and reaches Recent after that.
  const running = (tasks.data ?? []).filter(task => isRunning(task) && !handoffs[task.id]);
  for (const { task, index } of Object.values(handoffs).filter(item => item.index >= 0).sort((a, b) => a.index - b.index)) running.splice(Math.min(index, running.length), 0, task);
  const finished = (tasks.data ?? []).filter(task => !isRunning(task) && !handoffs[task.id]).slice(0, 30);
  const workingRows = usePresentList(tasks.data ? running : undefined, task => task.id, { exit: 300 });
  const finishedRows = usePresentList(tasks.data ? finished : undefined, task => task.id, { exit: 260 });
  // The cards and the task lists are drawn together, once both have answered, so the tasks aren't pushed down when
  // the cards land.
  const answered = (agents.data !== undefined || !!agents.error) && (tasks.data !== undefined || !!tasks.error);
  const waiting = (agents.data ?? []).filter(needsPerson);
  const connected = (agents.data ?? []).filter(agent => !needsPerson(agent));

  return (
    <div>
      <PageHeader label={t("label")} title={t("title")}
        actions={<>
          <Button variant="ghost" size="sm" icon={<RiSettings3Line size={16} />} onClick={() => go("settings", "agents")}>{t("settings_link")}</Button>
          <IconButton label={t("refresh")} onClick={refresh} disabled={refreshing}>{refreshing ? <Spinner size={15} /> : <RiRefreshLine size={18} />}</IconButton>
        </>} />

      {agents.error && !agents.data && <Callout tone="danger" title={t("load_failed")} action={<Button size="sm" onClick={agents.reload}>{t("retry")}</Button>}>{agents.error.message}</Callout>}
      {!answered && <div className="flex justify-center py-12 text-muted"><Spinner size={20} /></div>}
      {answered && <>
      {/* An agent that waits for the person gets a card with its one step; a connected one takes a line, so the
          tasks below have the room. */}
      {waiting.length > 0 && (
        <div className="grid gap-3" style={{ gridTemplateColumns: `repeat(${Math.min(waiting.length, 3)}, minmax(0, 1fr))` }}>
          {waiting.map(agent => <AgentCard key={agent.id} agent={agent} onChanged={applyAgents} />)}
        </div>
      )}
      {connected.length > 0 && (
        <ul className={cx("divide-y divide-line overflow-hidden rounded-[12px] border border-line bg-raised", waiting.length > 0 && "mt-3")}>
          {connected.map(agent => <AgentRow key={agent.id} agent={agent} onChanged={applyAgents} />)}
        </ul>
      )}

      {/* Working folds shut when its last card has gone. */}
      <Collapse open={running.length > 0} ready={!!tasks.data} duration={300}>
        <section className="mt-10" aria-labelledby="agents-working">
          <div className="mb-2 flex items-baseline gap-3 px-1">
            <h2 id="agents-working" className="sz-title">{t("tasks.working")}</h2>
            <span className="sz-label">{t("tasks.working_count", { count: running.length })}</span>
          </div>
          <div className="-mb-3 flex flex-col">
            {workingRows.map(row => (
              <PresentItem as="div" key={row.key} row={row} exit={closeCard} className="flow-root pb-3">
                <RunningTask task={row.item} leaving={!!handoffs[row.key]?.leaving} />
              </PresentItem>
            ))}
          </div>
        </section>
      </Collapse>

      <section className="mt-10" aria-labelledby="agents-recent">
        <h2 id="agents-recent" className="sz-title mb-2 px-1">{t("tasks.recent")}</h2>
        {tasks.error && !tasks.data && <Callout tone="danger" title={t("load_failed")} action={<Button size="sm" onClick={tasks.reload}>{t("retry")}</Button>}>{tasks.error.message}</Callout>}
        {tasks.data && finished.length === 0 && (
          <div className="rounded-[12px] border border-line bg-raised">
            <EmptyState title={running.length ? t("tasks.none_finished_title") : t("tasks.empty_title")} description={t("tasks.empty_body")} />
          </div>
        )}
        {finished.length > 0 && (
          <ul className="divide-y divide-line overflow-hidden rounded-[12px] border border-line bg-raised">
            {finishedRows.map(row => (
              <PresentItem key={row.key} row={row} enter={handOff} exit={closeRow} className="flow-root">
                <FinishedTask task={row.item} />
              </PresentItem>
            ))}
          </ul>
        )}
      </section>
      </>}
    </div>
  );
}
