import { RiFileCopyLine } from "@remixicon/react";
import { useEffect, useState } from "react";
import { agentName } from "@/lib/agents";
import { invoke, listen } from "@/lib/bridge";
import { useSettings, type FinishRule } from "@/lib/settings";
import { folderName } from "@/lib/paths";
import { useAnswered, useNative } from "@/lib/useNative";
import { Button, Callout, IconButton, Section, Select, SettingRow, Spinner, Toggle, useToast } from "@/ui";
import { relative, useNow } from "../home/types";
import { Path, PreferenceRow, SectionLoading, Status, useBusy, useRun, useT } from "./parts";

type AgentId = "claude" | "codex" | "t3";
const agentIds: AgentId[] = ["claude", "codex", "t3"];
/** Where a task without a project gets its folder, in Documents. */
const folders: Record<AgentId, string> = { claude: "Claude", codex: "Codex", t3: "T3 Code" };
type AgentConfig = {
  connected?: boolean; enabled?: boolean; permission?: string; permissionMode?: string | null;
  model?: string | null; reasoning?: string | null; defaultProject?: string | null; askBeforeStart?: boolean; showNotices?: boolean;
};
/** Swift: AgentRuntime.snapshot(). */
type Agent = {
  id: AgentId; name: string; status: "ready" | "signedOut" | "missing"; account?: string | null; plan?: string | null;
  models: { value: string; label: string }[]; reasoningLevels: string[]; config?: AgentConfig; connected?: boolean;
  permissionMode: string; permissionModes: string[]; checkError?: string;
};
type Patch = Partial<Record<keyof AgentConfig, unknown>>;
/** Swift: AgentProjectCatalog.Entry, newest first: the folders Claude Code and Codex last worked in, and Sayzen's own. */
type Project = { path: string; name: string; lastUsedMs: number };

const FOLLOW_CLI = "";
/** Modes in which the agent runs everything without asking. */
const unguarded = new Set(["bypass", "full"]);
const DEFAULT = "";
/** The default project's choice that opens the folder dialog instead. */
const OTHER_FOLDER = "\u0000other";
const RECENT_PROJECTS = 12;

/** The default project's choices: none, the chosen folder, recent projects (a name shared by two says its parent
    folder too), then any other folder. */
function projectOptions(projects: Project[], chosen: string | null | undefined, none: string, other: string) {
  const recent = projects.slice(0, RECENT_PROJECTS);
  const shown = chosen && !recent.some(project => project.path === chosen) ? [{ path: chosen, name: folderName(chosen), lastUsedMs: 0 }, ...recent] : recent;
  const label = (project: Project) => shown.filter(item => item.name === project.name).length > 1
    ? `${project.name} (${folderName(project.path.replace(/[\\/]+[^\\/]*[\\/]*$/, "")) || project.path})` : project.name;
  return [{ value: DEFAULT, label: none }, ...shown.map(project => ({ value: project.path, label: label(project) })), { value: OTHER_FOLDER, label: other }];
}

function AgentSection({ agent, projects, onChange }: { agent: Agent; projects: Project[]; onChange: (next: Agent) => void }) {
  const { t } = useT();
  const run = useRun();
  const [busy, during] = useBusy();
  const config = agent.config ?? {};
  const ready = agent.status === "ready";
  const patch = (value: Patch) => run(async () => onChange(await invoke<Agent>("update_agent_config", { agent: agent.id, patch: value })));
  const act = (command: string) => during(command, () => run(() => invoke(command, { agent: agent.id })));
  const refresh = () => during("refresh", () => run(() => invoke("refresh_agents", { agent: agent.id })));
  const setConnected = (connected: boolean) => run(async () => onChange(await invoke<Agent>(connected ? "connect_agent" : "disconnect_agent", { agent: agent.id })));
  const pickFolder = () => run(async () => {
    const path = await invoke<string | null>("pick_agent_project_folder");
    if (path) await patch({ defaultProject: path });
  });

  // A chosen mode wins; the older full-access switch also picks one; otherwise the agent follows its CLI's own setting.
  const followsCli = !config.permissionMode && config.permission !== "full";
  const modeLabel = (mode: string) => t(`agents.modes.${agent.id}.${mode}.label`, { defaultValue: mode });
  // Only a problem is named; a ready agent needs no label.
  const status = agent.status === "ready" ? null
    : agent.status === "signedOut" ? <Status tone="warning">{t("agents.signed_out")}</Status>
    : <Status tone="plain">{t("agents.missing")}</Status>;

  return (
    <Section title={agent.name} actions={<>
      {agent.account && <span data-selectable className="text-[13px] text-muted">{agent.account}</span>}
      {status}
    </>}>
      {agent.status !== "ready" && (
        <div className="px-5 py-4">
          <Callout
            tone={agent.status === "missing" ? "info" : "warning"}
            title={agent.status === "missing" ? t("agents.install_title", { name: agent.name }) : t("agents.sign_in_title", { name: agent.name })}
            action={<div className="flex gap-2">
              <Button size="sm" variant="ghost" loading={busy === "refresh"} onClick={refresh}>{t("agents.check_again")}</Button>
              {agent.status === "missing"
                ? <Button size="sm" variant="primary" loading={busy === "install_agent"} onClick={() => act("install_agent")}>{t("agents.install")}</Button>
                : <Button size="sm" variant="primary" loading={busy === "sign_in_agent"} onClick={() => act("sign_in_agent")}>{t("agents.sign_in")}</Button>}
            </div>}
          />
        </div>
      )}
      {agent.checkError && <div className="px-5 pt-4"><Callout tone="warning" action={<Button size="sm" variant="ghost" loading={busy === "refresh"} onClick={refresh}>{t("agents.check_again")}</Button>}>{t("agents.check_failed")}</Callout></div>}
      <SettingRow
        title={t("agents.connected", { name: agent.name })}
        control={<Toggle label={t("agents.connected", { name: agent.name })} checked={Boolean(agent.connected ?? config.connected)} disabled={!ready && !(agent.connected ?? config.connected)} onChange={setConnected} />}
      />
      {/* T3 Code keeps its permissions and models itself; there is nothing to pick here. */}
      {agent.id === "t3" && <SettingRow title={t("agents.permissions")} description={t("agents.t3_note")} />}
      {agent.id !== "t3" && <SettingRow
        title={t("agents.permissions")}
        // Only the modes that never ask carry a line: what they let the agent do.
        description={!followsCli && unguarded.has(agent.permissionMode) ? t(`agents.modes.${agent.id}.${agent.permissionMode}.hint`) : undefined}
        control={
          <Select
            aria-label={t("agents.permissions_for", { name: agent.name })}
            className="w-[240px]"
            value={followsCli ? FOLLOW_CLI : agent.permissionMode}
            onChange={event => patch({ permissionMode: event.target.value === FOLLOW_CLI ? null : event.target.value })}
            options={[{ value: FOLLOW_CLI, label: t("agents.follow_cli", { mode: modeLabel(agent.permissionMode) }) }, ...agent.permissionModes.map(mode => ({ value: mode, label: modeLabel(mode) }))]}
          />
        }
      />}
      {agent.id !== "t3" && <SettingRow
        title={t("agents.model")}
        control={<>
          <Select
            aria-label={t("agents.model_for", { name: agent.name })}
            className="w-[200px]"
            value={config.model ?? DEFAULT}
            onChange={event => patch({ model: event.target.value === DEFAULT ? null : event.target.value })}
            options={[{ value: DEFAULT, label: t("agents.cli_default") }, ...agent.models.map(model => ({ value: model.value, label: model.label }))]}
          />
          <Select
            aria-label={t("agents.reasoning_for", { name: agent.name })}
            className="w-[150px]"
            value={config.reasoning ?? DEFAULT}
            onChange={event => patch({ reasoning: event.target.value === DEFAULT ? null : event.target.value })}
            options={[{ value: DEFAULT, label: t("agents.reasoning_default") }, ...agent.reasoningLevels.map(level => ({ value: level, label: t(`agents.reasoning.${level}`, { defaultValue: level }) }))]}
          />
        </>}
      />}
      <SettingRow
        title={t("agents.ask_before")}
        control={<Toggle label={t("agents.ask_before")} checked={config.askBeforeStart ?? true} onChange={askBeforeStart => patch({ askBeforeStart })} />}
      />
      <SettingRow
        title={t("agents.notices")}
        control={<Toggle label={t("agents.notices")} checked={config.showNotices ?? true} onChange={showNotices => patch({ showNotices })} />}
      />
      <SettingRow
        title={t("agents.project")}
        description={config.defaultProject ? undefined : t("agents.project_none", { folder: folders[agent.id] ?? agent.name })}
        // A recent project, or any other folder from the dialog; a cancelled dialog leaves the choice as it was.
        control={<Select aria-label={t("agents.project_for", { name: agent.name })} className="!w-[240px]" value={config.defaultProject ?? DEFAULT}
          onChange={event => {
            const value = event.target.value;
            if (value === OTHER_FOLDER) pickFolder(); else patch({ defaultProject: value || null });
          }}
          options={projectOptions(projects, config.defaultProject, t("agents.project_unset"), t("agents.project_other"))} />}
      >
        {config.defaultProject && <Path>{config.defaultProject}</Path>}
      </SettingRow>
    </Section>
  );
}

const rules: FinishRule[] = ["pr", "push", "main", "local"];

/** How agent tasks run: which agent, on which branch, what happens to their work, and the Mac while they work. */
function TaskSettings({ agents }: { agents?: Agent[] }) {
  const { t } = useT();
  const run = useRun();
  const { settings, update } = useSettings();
  const connected = (agents ?? []).filter(agent => agent.connected ?? agent.config?.connected);
  const overrides = Object.entries(settings?.agent_finish_rules ?? {}).sort(([a], [b]) => folderName(a).localeCompare(folderName(b)));
  const ruleOptions = rules.map(rule => ({ value: rule, label: t(`agents.finish.${rule}`) }));
  const addProject = () => run(async () => {
    const path = await invoke<string | null>("pick_agent_project_folder");
    if (path) await update({ type: "set_agent_finish_rule", repository: path, rule: settings?.agent_finish_default ?? "pr" });
  });
  return (
    <Section title={t("agents.tasks")}>
      <SettingRow
        title={t("agents.default_agent")}
        control={<Select aria-label={t("agents.default_agent")} className="!w-[220px]" value={settings?.default_agent ?? ""} disabled={!settings}
          onChange={event => run(() => update({ type: "set_default_agent", agent: (event.target.value || null) as AgentId | null }))}
          options={[{ value: "", label: t("agents.default_first") }, ...agentIds.map(id => ({
            value: id, label: agentName(id), disabled: !connected.some(agent => agent.id === id) }))]} />}
      />
      <PreferenceRow name="agent_worktrees" title={t("agents.worktrees")} description={t("agents.worktrees_note")} />
      <SettingRow
        title={t("agents.finish_title")}
        description={t("agents.finish_note")}
        control={<Select aria-label={t("agents.finish_title")} className="!w-[220px]" value={settings?.agent_finish_default ?? "pr"} disabled={!settings}
          onChange={event => run(() => update({ type: "set_agent_finish_rule", rule: event.target.value as FinishRule }))} options={ruleOptions} />}
      >
        {overrides.length > 0 && (
          <ul className="flex flex-col gap-2">
            {overrides.map(([path, rule]) => (
              <li key={path} className="flex items-center gap-3">
                <span className="min-w-0 flex-1 truncate text-[14px] text-ink" title={path}>{folderName(path)}</span>
                <Select aria-label={t("agents.finish_for", { name: folderName(path) })} className="!w-[220px]" value={rule}
                  onChange={event => run(() => update({ type: "set_agent_finish_rule", repository: path, rule: event.target.value as FinishRule }))} options={ruleOptions} />
                <Button size="sm" variant="ghost" onClick={() => run(() => update({ type: "clear_agent_finish_rule", repository: path }))}>{t("agents.project_clear")}</Button>
              </li>
            ))}
          </ul>
        )}
        <div className={overrides.length ? "mt-3" : undefined}><Button size="sm" onClick={addProject}>{t("agents.finish_add")}</Button></div>
      </SettingRow>
      <PreferenceRow name="keep_awake" title={t("agents.keep_awake")} description={t("agents.keep_awake_note")} />
    </Section>
  );
}

/** Swift: WebCoordinator+NotesAccess.swift notesAccessStatus() and addNotesAccess(). */
type NotesAccess = {
  enabled: boolean; listening: boolean; error: string | null; server_name: string; command: string;
  placement_problem: "translocated" | "volume" | null;
  agents: { id: "claude" | "codex"; name: string; installed: boolean }[];
  clients: { name: string; reads: number; last_at: number }[];
};
type Added = { agent: string; ok: boolean; already: boolean; message: string };

/** Coding agents reading notes through `Sayzen mcp`: the switch, adding it to Claude Code or Codex, the command for
    other apps, and who has read since Sayzen opened (counts and times only). */
function NotesAccessSettings() {
  const { t, i18n } = useT();
  const run = useRun();
  const notify = useToast();
  const now = useNow();
  const [busy, during] = useBusy();
  const [outcome, setOutcome] = useState<Added | null>(null);
  const { data } = useNative<NotesAccess>("notes_access_status", {}, ["notes-access-changed"]);
  const { settings } = useSettings();
  const enabled = Boolean(settings?.notes_agent_access);
  const add = (agent: NotesAccess["agents"][number]) => during(agent.id, () => run(async () => {
    setOutcome(null);
    setOutcome(await invoke<Added>("notes_access_add", { agent: agent.id }));
  }));
  const nameOf = (id: string) => data?.agents.find(agent => agent.id === id)?.name ?? id;
  const said = outcome && (outcome.already ? t("agents.notes_access.already", { name: nameOf(outcome.agent) })
    : outcome.ok ? t("agents.notes_access.added", { name: nameOf(outcome.agent) })
    : t("agents.notes_access.failed", { name: nameOf(outcome.agent), message: outcome.message }));
  const when = (at: number) => now - at < 60_000 ? t("agents.notes_access.just_now") : relative(at, i18n.language, now);
  return (
    <Section title={t("agents.notes_access.title")}>
      <PreferenceRow name="notes_agent_access" title={t("agents.notes_access.toggle")} description={t("agents.notes_access.toggle_note")} />
      {enabled && data?.error && <div className="px-5 py-4"><Callout tone="warning">{data.error}</Callout></div>}
      {enabled && data && (
        <SettingRow
          title={t("agents.notes_access.add_title")}
          description={data.placement_problem ? t("agents.notes_access.moved") : t("agents.notes_access.add_note")}
          control={data.agents.map(agent => (
            <Button key={agent.id} size="sm" loading={busy === agent.id} disabled={!agent.installed || Boolean(data.placement_problem)}
              title={agent.installed ? undefined : t("agents.notes_access.not_installed", { name: agent.name })} onClick={() => add(agent)}>
              {t("agents.notes_access.add", { name: agent.name })}
            </Button>
          ))}
        >
          {said && <p role="status" className={outcome?.ok ? "text-[13px] text-ink-2" : "text-[13px] text-danger"}>{said}</p>}
        </SettingRow>
      )}
      {/* A copy run from a disk image or a translocated place has no lasting path to hand out. */}
      {enabled && data && !data.placement_problem && (
        <SettingRow title={t("agents.notes_access.other_title")} description={t("agents.notes_access.other_note")}>
          <div className="flex items-center gap-2">
            <div className="min-w-0 flex-1"><Path>{data.command}</Path></div>
            <IconButton label={t("agents.notes_access.copy")}
              onClick={() => invoke("clipboard_write_text", { text: data.command }).then(() => notify({ tone: "success", title: t("agents.notes_access.copied") }), () => {})}>
              <RiFileCopyLine size={16} />
            </IconButton>
          </div>
        </SettingRow>
      )}
      {(enabled || Boolean(data?.clients.length)) && data && (
        <SettingRow title={t("agents.notes_access.reads_title")} description={data.clients.length ? undefined : t("agents.notes_access.reads_none")}>
          {data.clients.length > 0 && (
            <ul className="flex flex-col gap-2">
              {data.clients.map(client => (
                <li key={client.name} className="flex items-baseline justify-between gap-4 text-[14px]">
                  <span className="text-ink">{t("agents.notes_access.read_by", { name: client.name || t("agents.notes_access.another_app"), when: when(client.last_at) })}</span>
                  <span className="shrink-0 text-[13px] text-muted">{t("agents.notes_access.times", { count: client.reads })}</span>
                </li>
              ))}
            </ul>
          )}
        </SettingRow>
      )}
    </Section>
  );
}

function AgentsSection() {
  const { t } = useT();
  const { data: agents, setData, error, reload } = useNative<Agent[]>("get_agents");
  // Recent projects for each agent's default project; without them, the folder dialog is still there.
  const { data: projects } = useNative<Project[]>("get_agent_projects");
  // The engine sends the whole list whenever an agent's status or settings change.
  useEffect(() => listen<Agent[]>("agents-changed", value => { if (Array.isArray(value)) setData(value); }), [setData]);
  const replace = (next: Agent) => setData(current => current?.map(agent => agent.id === next.id ? next : agent));
  return (
    <>
      {!agents && !error && <div className="flex h-32 items-center justify-center text-muted"><Spinner size={18} /></div>}
      {error && <Callout tone="danger" action={<Button size="sm" onClick={reload}>{t("common.retry")}</Button>}>{error.message}</Callout>}
      <TaskSettings agents={agents} />
      <NotesAccessSettings />
      {agents?.map(agent => <AgentSection key={agent.id} agent={agent} projects={Array.isArray(projects) ? projects : []} onChange={replace} />)}
    </>
  );
}

/** Drawn once the answers its layout depends on are in, so it opens whole instead of filling in. */
export default function Agents() {
  return useAnswered(["get_agents", "notes_access_status"]) ? <AgentsSection /> : <SectionLoading />;
}
