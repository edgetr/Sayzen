// Shapes the engine returns for this screen (AppBackend.swift command presets, MCPRuntime.swift snapshot()).

export type Preset = { id: string; title: string; prompt: string };
export type PresetState = { presets: Preset[]; active_id: string | null };

export type Policy = "ask" | "auto" | "deny";
export const policies: Policy[] = ["ask", "auto", "deny"];

export type Server = {
  id: string;
  name: string;
  server_type: "stdio" | "streamable_http" | "builtin";
  enabled: boolean;
  read_only: boolean;
  command?: string;
  args?: string[];
  env?: Record<string, string>;
  url?: string | null;
  headers?: Record<string, string>;
  working_directory?: string | null;
  /** The server's own folder (one it was built or imported in, or runs in); null when it has none. */
  folder?: string | null;
  tool_approval: Record<string, string>;
  tool_enabled?: Record<string, boolean>;
  status?: "enabled" | "error" | "disabled" | "sign_in";
  /** `code` is a connection_* code Settings › Connections words in the person's language. */
  last_failure?: { kind: string; detail: string; code?: string } | null;
  /** The Settings › Connections entry it is, or "custom" for one added by its address. */
  connection?: string | null;
  /** It signs in with OAuth. */
  oauth?: boolean;
};
export type Tool = {
  name: string;
  title?: string;
  description?: string;
  server_id: string;
  server_name: string;
  enabled: boolean;
  available: boolean;
  user_toggleable: boolean;
  /** The tool says it only reads (MCP readOnlyHint). */
  read_only?: boolean;
  /** For Sayzen's own tools: the connection that lists them (Apple's Calendar, Reminders, Mail). */
  connection?: string | null;
};
/** How Sayzen's web tools search (Swift: MCPToolOptions). */
export type ToolOptions = { search_pages: number; page_characters: number; searches_per_answer: number };
export type Snapshot = {
  servers: Server[]; tools: Tool[];
  /** "Run tools without asking": Ask first runs at once; Never still refuses. */
  allow_all_tools?: boolean;
  tool_options?: ToolOptions;
  connection_order?: string[];
};

/** Sayzen's own tool groups, in the order they are listed. */
export const builtinServers = ["web", "system", "sayzen"] as const;
