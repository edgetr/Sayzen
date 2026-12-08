import { useEffect } from "react";
import { listen } from "@/lib/bridge";
import { useSettings } from "@/lib/settings";
import { useNative } from "@/lib/useNative";
import { isRunning, type AgentTask } from "@/screens/agents/types";
import { useAssistantHome, type AssistantHome } from "@/screens/home/types";

/** What Sayzen is doing right now, in one word the sidebar shows on every screen. */
export type SayzenState = "speaking" | "listening" | "working" | "watching" | "resting";

/** Whether anything is at work right now: Sayzen reading aloud, in a conversation, answering (not while it waits for
 *  an approval), looking on its own or running a schedule, or an agent's task under way (not one still queued). */
export function workingNow(home: AssistantHome | undefined, tasks: AgentTask[]): boolean {
  return !!home?.speaking || (!!home?.voice && home.voice.phase !== "ended") || (!!home?.chat?.thinking && !home.approvalWaiting) || !!home?.running
    || tasks.some(task => isRunning(task) && task.status !== "queued");
}

export function stateOf(home: AssistantHome | undefined, tasks: AgentTask[], pulseMinutes: number): SayzenState {
  const listening = home?.voice?.phase === "listening" && !home.voice.thinking;
  return home?.speaking ? "speaking" : listening ? "listening" : workingNow(home, tasks) ? "working" : pulseMinutes > 0 ? "watching" : "resting";
}

/** Sayzen's state, kept current by the engine's own events. Null until the first answer arrives. */
export function useSayzenState(): SayzenState | null {
  const { settings } = useSettings();
  const { data: home } = useAssistantHome();
  const { data: tasks, setData: setTasks } = useNative<AgentTask[]>("get_agent_tasks", {}, ["agent-task-deleted"]);
  useEffect(() => listen<AgentTask>("agent-task-updated", task => {
    if (task?.id) setTasks(current => [task, ...(current ?? []).filter(item => item.id !== task.id)]);
  }), [setTasks]);
  return home ? stateOf(home, tasks ?? [], settings?.pulse_minutes ?? 60) : null;
}
