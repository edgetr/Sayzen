import { useEffect, useState } from "react";
import { invoke } from "@/lib/bridge";
import { KeyButton } from "./components";
import { Rich } from "./markdown";
import type { AssistantTask, Snapshot } from "./native";

type T = (key: string, values?: Record<string, unknown>) => string;

const ACTIVE = ["queued", "running", "delegated", "waiting"];
export const taskWorking = (task: AssistantTask) => ACTIVE.includes(task.status);

/** The Assistant's tasks the engine shows, and coding agents at work that no task of its own handed over. */
export function sessionTasks(snapshot: Snapshot): AssistantTask[] {
  const own = snapshot.assistantTasks;
  const linked = new Set(own.map(item => item.agentTaskId).filter(Boolean));
  const next = own.reduce((max, item) => Math.max(max, item.number), 0);
  return [...own, ...snapshot.agentsWorking.filter(item => !linked.has(item.taskId)).map((item, index) => ({
    id: item.taskId, number: next + index + 1, title: item.title || item.project, status: "running", reply: "", agentTaskId: item.taskId,
  }))];
}

const stopTask = (task: AssistantTask) => invoke("assistant_task_stop", { id: task.id }).catch(() => {});
const openTask = (task: AssistantTask) => invoke("open_agent_task", { taskId: task.agentTaskId }).catch(() => {});

/** A conversation's tasks under its top line: one row each, its number, title and state in words; a finished one
 *  opens its result in place. */
export function TaskRows({ tasks, t }: { tasks: AssistantTask[]; t: T }) {
  const [opened, setOpened] = useState<string>();
  if (!tasks.length) return null;
  return (
    <ul className="sz-conv-tasks" aria-label={t("tasks.label")}>
      {tasks.map(task => {
        const working = taskWorking(task);
        const open = opened === task.id && !!task.reply;
        return (
          <li key={task.id}>
            <div className="sz-conv-task">
              <button type="button" className="sz-conv-task-name" disabled={!task.reply} aria-expanded={task.reply ? open : undefined}
                onClick={() => setOpened(open ? undefined : task.id)}>
                <span className="number">{task.number}</span>
                <span className="title">{task.title}</span>
                <span className={`state${working ? " sz-shimmer" : ""}`}>{t(`tasks.${task.status}`, { defaultValue: task.status })}</span>
              </button>
              {task.agentTaskId ? <KeyButton onClick={() => openTask(task)}>{t("open")}</KeyButton>
                : working ? <KeyButton onClick={() => stopTask(task)}>{t("tasks.stop_short")}</KeyButton> : null}
            </div>
            {open && <div className="sz-task-result"><Rich text={task.reply} streaming={false} /></div>}
          </li>
        );
      })}
    </ul>
  );
}

/** Tasks still at work after their conversation: the marker at the notch, and while the pointer rests on it, the
 *  numbered rail and the chosen task's result. Task identities and the selection survive completion and
 *  out-of-order updates. */
export function AssistantWorkView({ snapshot, t }: { snapshot: Snapshot; t: T }) {
  const [selected, setSelected] = useState<string>();
  const [pinned, setPinned] = useState(false);
  useEffect(() => { if (!snapshot.agentsExpanded) setPinned(false); }, [snapshot.agentsExpanded]);
  const tasks = sessionTasks(snapshot);
  const current = tasks.find(item => item.id === selected) ?? tasks[0];
  const working = tasks.filter(taskWorking).length;
  const status = working ? t("tasks.working_count", { count: working }) : t("tasks.completed");
  const expanded = snapshot.agentsExpanded || pinned;
  const heading = <div className="sz-task-head"><div className="sz-task-state"><span className={working ? "sz-shimmer" : undefined}>{status}</span></div></div>;
  if (!expanded) return <div className="sz-compact sz-task-compact">{heading}</div>;
  return <div className="sz-task-panel">
    {heading}
    <div className="sz-task-content">
      {tasks.length > 0 && <nav className="sz-task-rail" aria-label={t("tasks.label")}>
        {tasks.map(item => <button type="button" key={item.id} title={item.title} aria-label={`${item.number}: ${item.title}`} aria-current={current?.id === item.id ? "true" : undefined}
          className={current?.id === item.id ? "on" : undefined} onClick={() => { setSelected(item.id); setPinned(true); }}>{item.number}</button>)}
      </nav>}
      <div className="sz-task-detail">
        {current && <>
          <h3>{current.title}</h3>
          <p className="sz-task-status">{t(`tasks.${current.status}`, { defaultValue: current.status })}</p>
          {current.reply && <div className="sz-task-result"><Rich text={current.reply} streaming={false} /></div>}
          {current.agentTaskId && <KeyButton onClick={() => openTask(current)}>{t("open")}</KeyButton>}
          {taskWorking(current) && !current.agentTaskId && <KeyButton onClick={() => stopTask(current)}>{t("tasks.stop")}</KeyButton>}
        </>}
      </div>
    </div>
  </div>;
}
