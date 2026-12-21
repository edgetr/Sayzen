// History as the engine sends it (AppBackend.historySession), and what the screens read from it.

import { isAgentId, type AgentId } from "@/lib/agents";

export type Entry = {
  id: string;
  role: "user" | "assistant" | "tool" | null;
  content: string;
  created_at: string;
  is_error: boolean;
  audio_path: string | null;
  raw_content: string | null;
  context?: { selectedText?: string; source?: { name?: string }; image?: { thumbnailDataUri: string; kind?: "screen" | "clipboard"; source?: { name?: string } } };
};
export type Session = {
  session: { id: string; created_at: string; mode: "command" | "dictation" | "assistant"; status: "completed" | "failed"; app_name: string; app_icon_path: string | null; audio_duration_ms: number; running?: boolean };
  entries: Entry[];
};
export type Page = { sessions: Session[]; pagination: { has_more: boolean; page: number; limit: number; total: number } };

export type Handoff = { agent: AgentId; taskId: string; title: string; brief: string; op: "start" | "reply"; refused?: string };
export type AgentResult = { agent: AgentId; taskId: string; title: string; outcome: "finished" | "error"; summary: boolean; errorKind?: string };
export type Tool = { toolTitle?: string; label?: string; name?: string; toolName?: string; status?: string; serverName?: string | null; serverId?: string | null };

function parse(raw: string | null): Record<string, unknown> | null {
  if (!raw || raw[0] !== "{") return null;
  try { return JSON.parse(raw) as Record<string, unknown>; } catch { return null; }
}

/** An assistant entry may be an agent handoff or an agent's result rather than an answer. */
export function agentPayload(entry: Entry): { handoff?: Handoff; result?: AgentResult } {
  if (entry.role !== "assistant") return {};
  const value = parse(entry.raw_content);
  const handoff = value?.agentHandoff as Handoff | undefined;
  const result = value?.agentResult as AgentResult | undefined;
  if (isAgentId(handoff?.agent)) return { handoff };
  if (isAgentId(result?.agent)) return { result };
  return {};
}

export function toolPayload(entry: Entry): Tool {
  return (entry.role === "tool" ? parse(entry.raw_content) : null) as Tool ?? {};
}

/** What was said: the first entry that isn't the assistant or a tool. */
export function spoken(item: Session) {
  return item.entries.find(entry => entry.role !== "assistant" && entry.role !== "tool");
}

/** The first line of what was said, for a list row. */
export function firstLine(item: Session) {
  return (spoken(item)?.content ?? item.entries[0]?.content ?? "").split("\n").find(line => line.trim())?.trim() ?? "";
}

/** The engine names a session "Sayzen" when it doesn't know the app. */
export function appName(item: Session) {
  const name = item.session.app_name?.trim();
  return name && name !== "Sayzen" ? name : null;
}

/** A hands-free conversation records the handoff on a tool entry. If the most recent
 *  task belongs to a retired agent, never redirect a reply to an older task. */
export function latestHandoff(item: Session): Handoff | null {
  for (const entry of item.entries.slice().reverse()) {
    if (entry.role !== "assistant" && entry.role !== "tool") continue;
    const handoff = parse(entry.raw_content)?.agentHandoff as Handoff | undefined;
    if (handoff && !handoff.refused) return isAgentId(handoff.agent) ? handoff : null;
  }
  return null;
}

export function sessionTime(item: Session) {
  return new Date(item.session.created_at || item.entries[0]?.created_at || 0);
}
