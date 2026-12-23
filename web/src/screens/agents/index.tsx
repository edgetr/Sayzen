import { RiRefreshLine, RiSettings3Line } from "@remixicon/react";
import { useCallback, useEffect, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { useNavigation } from "@/app/navigation";
import { invoke, listen } from "@/lib/bridge";
import { useNative } from "@/lib/useNative";
import { Button, Collapse, EmptyState, IconButton, LoadError, PageHeader, PresentItem, Spinner, cx, ease, fold, play, usePresentList } from "@/ui";
import { AgentCard, AgentRow, needsPerson } from "./AgentCard";
import { FinishedTask, RunningTask } from "./TaskRows";
import { isRunning, type Agent, type AgentTask, type Usage } from "./types";

/** A task that ends while the screen is open hands off from Working to Recent tasks: its card shows how it ended,
 *  steps down and fades (at `leave` ms), its place closes (`gone`), and its row is written into Recent (`arrive`). */
const HANDOFF = { leave: 450, gone: 600, arrive: 700 };
/** Recent tasks shown before "Show more". */
const RECENT = 8;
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
  const [shownCount, setShownCount] = useState(RECENT);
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
  const finished = (tasks.data ?? []).filter(task => !isRunning(task) && !handoffs[task.id]);
  const workingRows = usePresentList(tasks.data ? running : undefined, task => task.id, { exit: 300 });
  const finishedRows = usePresentList(tasks.data ? finished.slice(0, shownCount) : undefined, task => task.id, { exit: 260 });
  // Plan limits belong to the account, so they stand on the agent's line, once, however many of its tasks run.
  const usage: Partial<Record<Agent["id"], Usage>> = {};
  for (const task of running) if (task.billing?.kind === "subscription") usage[task.agent] ??= task.billing;
  // The cards and the task lists are drawn together, once both have answered, so the tasks aren't pushed down when
  // the cards land.
  const answered = (agents.data !== undefined || !!agents.error) && (tasks.data !== undefined || !!tasks.error);
  const waiting = (agents.data ?? []).filter(needsPerson);
  const connected = (agents.data ?? []).filter(agent => !needsPerson(agent));

  return (
    <div>
      <PageHeader title={t("title")}
        actions={<>
          <Button variant="ghost" size="sm" icon={<RiSettings3Line size={16} />} onClick={() => go("settings", "agents")}>{t("settings_link")}</Button>
          <IconButton label={t("refresh")} onClick={refresh} disabled={refreshing}>{refreshing ? <Spinner size={15} /> : <RiRefreshLine size={18} />}</IconButton>
        </>} />

      {agents.error && !agents.data && <LoadError error={agents.error} onRetry={agents.reload} />}
      {!answered && <div className="flex justify-center py-12 text-muted"><Spinner size={20} /></div>}
      {answered && <>
      {/* An agent that waits for the person gets a card with its one step; a connected one takes a line, so the
          tasks below have the room. */}
      {waiting.length > 0 && (
        <div className="grid gap-3" style={{ gridTemplateColumns: `repeat(${waiting.length}, minmax(0, 1fr))` }}>
          {waiting.map(agent => <AgentCard key={agent.id} agent={agent} only={waiting.length === 1} onChanged={applyAgents} />)}
        </div>
      )}
      {connected.length > 0 && (
        <ul className={cx("rounded-[12px] bg-group py-1", waiting.length > 0 && "mt-3")}>
          {connected.map(agent => <AgentRow key={agent.id} agent={agent} usage={usage[agent.id]} onChanged={applyAgents} />)}
        </ul>
      )}

      {/* Working folds shut when its last card has gone. */}
      <Collapse open={running.length > 0} ready={!!tasks.data} duration={300}>
        <section className="mt-10" aria-labelledby="agents-working">
          <h2 id="agents-working" className="sz-title mb-2">{t("tasks.working")}</h2>
          <div className="-mb-3 flex flex-col">
            {workingRows.map(row => (
              <PresentItem as="div" key={row.key} row={row} exit={closeCard} className="flow-root pb-3">
                <RunningTask task={row.item} leaving={!!handoffs[row.key]?.leaving} />
              </PresentItem>
            ))}
          </div>
        </section>
      </Collapse>

      {(finished.length > 0 || running.length === 0) && <section className="mt-10" aria-labelledby="agents-recent">
        <h2 id="agents-recent" className="sz-title mb-2">{t("tasks.recent")}</h2>
        {tasks.error && !tasks.data && <LoadError error={tasks.error} onRetry={tasks.reload} />}
        {tasks.data && finished.length === 0 && running.length === 0 && (
          <EmptyState title={t("tasks.empty_title")} description={t("tasks.empty_body")} />
        )}
        {finished.length > 0 && (
          <ul>
            {finishedRows.map(row => (
              <PresentItem key={row.key} row={row} enter={handOff} exit={closeRow} className="flow-root">
                <FinishedTask task={row.item} />
              </PresentItem>
            ))}
          </ul>
        )}
        {finished.length > shownCount && <Button variant="ghost" size="sm" className="-ml-3 mt-1" onClick={() => setShownCount(finished.length)}>{t("tasks.show_more")}</Button>}
      </section>}
      </>}
    </div>
  );
}
