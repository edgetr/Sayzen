export const agentIds = ["claude", "codex"] as const;
export type AgentId = (typeof agentIds)[number];
export const isAgentId = (value: unknown): value is AgentId => agentIds.some(id => value === id);

/** The coding agents' names as their makers write them: product names, the same in every language. */
export const agentNames: Record<string, string> = { claude: "Claude Code", codex: "Codex" };
/** An agent's name; one this build doesn't know shows as its id. */
export const agentName = (id: string) => agentNames[id] ?? id;
