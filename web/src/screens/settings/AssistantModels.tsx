import { invoke } from "@/lib/bridge";
import { Section, Select, SettingRow, Toggle } from "@/ui";
import { ModelPicker, useProviderSettings, type Provider, type ProviderSettings } from "./Providers";
import { useRun, useT } from "./parts";

const names: Record<Provider, string> = { anthropic: "Anthropic", openai: "OpenAI", openrouter: "OpenRouter" };

export function AssistantModels() {
  const { t } = useT();
  const run = useRun();
  const { data, setData } = useProviderSettings();
  const shared = data?.assistant_shared_model !== false;
  const save = (settings: Record<string, unknown>) => run(async () => setData(await invoke<ProviderSettings>("sayzen_save_provider_settings", { settings })));
  const providerOf = (kind: "orchestrator" | "task"): Provider => data?.[`assistant_${kind}_provider`] ?? data?.llm_provider ?? "anthropic";
  const anthropic = providerOf("orchestrator") === "anthropic" || (!shared && providerOf("task") === "anthropic");
  const role = (kind: "orchestrator" | "task") => {
    const provider = providerOf(kind);
    const selected = data?.[`assistant_${kind}_model`] ?? data?.[`${provider}_model`] ?? "";
    return <ModelPicker key={kind} provider={provider} hasKey={data?.[`has_${provider}_key`] === true} selectedValue={selected}
      title={t(shared ? "assistant.model" : `assistant.${kind}_model`)}
      onChoose={value => save({ [`assistant_${kind}_model`]: value })}
      providerControl={<Select aria-label={t("assistant.provider_for", { role: t(`assistant.${kind}_model`) })} className="!w-[132px] shrink-0" value={provider}
        disabled={!data} options={(Object.keys(names) as Provider[]).map(value => ({ value, label: names[value] }))}
        onChange={event => { const next = event.target.value as Provider; save({ [`assistant_${kind}_provider`]: next, [`assistant_${kind}_model`]: data?.[`${next}_model`] || (next === "openrouter" ? "openrouter/free" : next === "openai" ? "latest:luna" : "latest:haiku") }); }} />} />;
  };
  return (
    <Section title={t("assistant.models")} description={anthropic ? t("ai.retention_note") : undefined}>
      <SettingRow title={t("assistant.shared_model")} control={<Toggle label={t("assistant.shared_model")} checked={shared} disabled={!data} onChange={value => { save({ assistant_shared_model: value }); }} />} />
      {role("orchestrator")}
      {!shared && role("task")}
    </Section>
  );
}
