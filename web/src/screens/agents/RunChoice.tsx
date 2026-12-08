// The model and reasoning one agent task runs its next turn with (AgentRuntime: get_agent_task_run_options,
// set_agent_task_run). Shown beside a reply, so a follow-up can think harder or use another model than the agent's
// defaults. T3 Code keeps its own models, so it offers none and this shows nothing.
import { useEffect, useState } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke } from "@/lib/bridge";
import { Select, useToast } from "@/ui";

type RunOptions = { models: { value: string; label: string }[]; reasoningLevels: string[]; model: string | null; reasoning: string | null };
const DEFAULT = "";

export function TaskRunChoice({ taskId, agentName }: { taskId: string; agentName: string }) {
  const { t } = useTranslation("agents");
  const notify = useToast();
  const [options, setOptions] = useState<RunOptions | null>(null);
  const [saving, setSaving] = useState(false);
  useEffect(() => {
    let live = true;
    // An engine without these commands (Windows today) leaves the reply as it was.
    invoke<RunOptions>("get_agent_task_run_options", { taskId }).then(value => { if (live) setOptions(value); }, () => {});
    return () => { live = false; };
  }, [taskId]);
  if (!options || (options.models.length === 0 && options.reasoningLevels.length === 0)) return null;

  const save = (model: string | null, reasoning: string | null) => {
    setSaving(true);
    invoke<RunOptions>("set_agent_task_run", { taskId, model, reasoning })
      .then(setOptions, error => notify({ tone: "danger", title: t("tasks.run_failed"), description: errorMessage(error) }))
      .finally(() => setSaving(false));
  };
  return (
    <div className="flex flex-wrap items-center gap-2">
      {options.models.length > 0 && (
        <Select aria-label={t("tasks.run_model", { agent: agentName })} className="!w-[200px]" disabled={saving}
          value={options.model ?? DEFAULT} onChange={event => save(event.target.value || null, options.reasoning)}
          options={[{ value: DEFAULT, label: t("tasks.run_default_model") }, ...options.models]} />
      )}
      {options.reasoningLevels.length > 0 && (
        <Select aria-label={t("tasks.run_reasoning", { agent: agentName })} className="!w-[180px]" disabled={saving}
          value={options.reasoning ?? DEFAULT} onChange={event => save(options.model, event.target.value || null)}
          options={[{ value: DEFAULT, label: t("tasks.run_default_reasoning") },
            ...options.reasoningLevels.map(level => ({ value: level, label: t(`agents.reasoning.${level}`, { ns: "settings", defaultValue: level }) }))]} />
      )}
    </div>
  );
}
