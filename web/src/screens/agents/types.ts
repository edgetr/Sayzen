// Shapes from AgentRuntime.swift: snapshot() for get_agents, presented(_:) for get_agent_tasks and agent-task-updated.

import type { AgentId } from "@/lib/agents";

export type AgentStatus = "ready" | "signedOut" | "missing";
export type Agent = {
  id: AgentId;
  name: string;
  appName: string;
  status: AgentStatus;
  account?: string | null;
  plan?: string | null;
  connected?: boolean | null;
  installCommand?: string;
  /** A download page, when no command installs it (no npm or Homebrew). */
  installUrl?: string;
  checkError?: string;
};

/** How much of a plan's limits is used, in percent. */
export type Usage = { fiveHour?: number; weekly?: number };
export type Billing = ({ kind: "subscription" } & Usage) | { kind: "api"; costUsd: number };
/** `queued`: waiting for one of the three running tasks to finish; it can be stopped but not replied to yet. */
export type TaskStatus = "queued" | "starting" | "working" | "done" | "failed" | "interrupted";
export type AgentTask = {
  id: string;
  agent: AgentId;
  title?: string;
  project?: string;
  status: TaskStatus;
  createdAtMs?: number;
  runStartedAtMs?: number;
  finishedAtMs?: number;
  updatedAtMs?: number;
  canOpen?: boolean;
  openUrl?: string;
  model?: string | null;
  finalText?: string;
  errorKind?: string;
  activity?: { code?: string } | null;
  sessionId?: string;
  progress?: { current: number; done: number; total: number } | null;
  billing?: Billing | null;
};

export const isRunning = (task: AgentTask) => task.status === "queued" || task.status === "starting" || task.status === "working";
export { folderName } from "@/lib/paths";
export { agentName } from "@/lib/agents";
