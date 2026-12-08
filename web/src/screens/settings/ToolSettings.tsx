import { invoke } from "@/lib/bridge";
import { Section, Select, SettingRow, Toggle } from "@/ui";
import type { Snapshot, ToolOptions } from "../commands/types";
import { useRun, useT } from "./parts";

/** The engine's choices (Swift: MCPToolOptions); 0 searches is no limit beyond the provider's tool limit. */
const searchChoices = [0, 1, 2, 3, 5];
const pageChoices = [1, 2, 3, 4, 5];
const lengthChoices = [5_000, 10_000, 20_000] as const;
const lengthNames: Record<(typeof lengthChoices)[number], string> = { 5_000: "short", 10_000: "standard", 20_000: "long" };

/** Where the page leads when it says "Run tools without asking" is on. */
export const toolRulesId = "connections-rules";

/** How the assistant uses its tools: whether it asks first, and how much a web search reads. Part of
    Settings › Connections, beside the tools themselves. Kept with them in mcp.json, so only this window can change
    it (MCPRuntime "update_mcp_tool_settings"). */
export function ToolSettings({ snapshot, onSnapshot }: { snapshot: Snapshot | undefined; onSnapshot: (next: Snapshot) => void }) {
  const { t } = useT();
  const run = useRun();
  const options = snapshot?.tool_options;
  const save = (change: { allowAllTools?: boolean; options?: Partial<ToolOptions> }) =>
    run(async () => onSnapshot(await invoke<Snapshot>("update_mcp_tool_settings", change)));
  const choose = (key: keyof ToolOptions, label: string, values: readonly number[], name: (value: number) => string) => (
    <Select aria-label={label} className="!w-[164px]" value={options ? String(options[key]) : ""} disabled={!options}
      onChange={event => save({ options: { [key]: Number(event.target.value) } })}
      options={values.map(value => ({ value: String(value), label: name(value) }))} />
  );
  return (
    <div id={toolRulesId} tabIndex={-1} className="scroll-mt-[68px] focus:outline-none">
      <Section title={t("connections.rules.title")}>
        <SettingRow
          title={t("connections.rules.allow_all")}
          description={t("connections.rules.allow_all_note")}
          control={<Toggle label={t("connections.rules.allow_all")} checked={!!snapshot?.allow_all_tools} disabled={!snapshot} onChange={allowAllTools => save({ allowAllTools })} />}
        />
        <SettingRow title={t("connections.rules.searches")}
          control={choose("searches_per_answer", t("connections.rules.searches"), searchChoices, value => (value ? String(value) : t("connections.rules.no_limit")))} />
        <SettingRow title={t("connections.rules.pages")} description={t("connections.rules.pages_note")}
          control={choose("search_pages", t("connections.rules.pages"), pageChoices, String)} />
        <SettingRow title={t("connections.rules.page_length")}
          control={choose("page_characters", t("connections.rules.page_length"), lengthChoices, value => t(`connections.rules.lengths.${lengthNames[value as (typeof lengthChoices)[number]]}`))} />
      </Section>
    </div>
  );
}
