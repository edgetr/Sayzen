/** The coding agents' names as their makers write them: product names, the same in every language. */
export const agentNames: Record<string, string> = { claude: "Claude Code", codex: "Codex", t3: "T3 Code" };
/** An agent's name; one this build doesn't know shows as its id. */
export const agentName = (id: string) => agentNames[id] ?? id;
