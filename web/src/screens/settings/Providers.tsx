import { RiExternalLinkLine, RiRefreshLine } from "@remixicon/react";
import { useEffect, useRef, useState, type FormEvent } from "react";
import { invoke, listen } from "@/lib/bridge";
import { providerKeyPages, type Provider } from "@/lib/providers";
import { useNative } from "@/lib/useNative";
import { Button, Dialog, IconButton, SearchField, Section, Select, SettingRow, TextField, useToast } from "@/ui";
import { Choice, Status, useBusy, useRun, useT } from "./parts";
import { DictationCleanup } from "./DictationCleanup";

export type { Provider };
/** Swift: CleanupEngine. Windows answers "provider" only. */
export type CleanupEngine = "on_device" | "provider";
/** Swift: OnDeviceAvailability.reason. */
export type OnDeviceReason = "unsupported_os" | "device_not_eligible" | "not_enabled" | "not_ready" | "unsupported_platform";
const providers: Provider[] = ["anthropic", "openai", "openrouter"];
const names: Record<Provider, string> = { anthropic: "Anthropic", openai: "OpenAI", openrouter: "OpenRouter" };
const providerEvent = "sayzen-provider-settings-changed";

/** Swift: AppBackend.providerSettings(). */
export type ProviderSettings = {
  assistant_shared_model?: boolean;
  assistant_orchestrator_provider?: Provider; assistant_orchestrator_model?: string;
  assistant_task_provider?: Provider; assistant_task_model?: string;
  llm_provider: Provider;
  anthropic_model: string; openai_model: string; openrouter_model: string;
  has_anthropic_key: boolean; has_openai_key: boolean; has_openrouter_key: boolean;
  whisper_model: string; model_ready: boolean; model_status: string;
  /** The selected model's stage, and the offered models whose files are complete here. */
  model_state?: string; downloaded_models?: string[];
  whisper_preparing?: boolean; whisper_download_progress?: number | null;
  /** The model dictation transcribes with right now, and the one being downloaded or loaded. */
  whisper_in_use?: string | null; whisper_preparing_model?: string | null;
  /** The selected model's files: complete, incomplete (removed or emptied outside Sayzen) or missing. */
  model_files?: "complete" | "incomplete" | "missing"; incomplete_models?: string[];
  /** How hard Claude and GPT models reason (Swift: ReasoningEffort). */
  anthropic_reasoning?: string; openai_reasoning?: string;
  /** Which model cleans up dictation, and whether Apple's on-device model can run here. */
  cleanup_engine?: CleanupEngine;
  on_device?: { available: boolean; reason: OnDeviceReason | null };
};
/** The levels each provider's models take (ReasoningEffort.anthropicLevels / openAILevels); OpenRouter has none. */
const reasoningLevels: Partial<Record<Provider, string[]>> = {
  anthropic: ["low", "medium", "high", "xhigh", "max"],
  openai: ["low", "medium", "high"],
};

function Reasoning({ provider, settings, onSaved }: { provider: Provider; settings?: ProviderSettings; onSaved: (next: ProviderSettings) => void }) {
  const { t } = useT();
  const run = useRun();
  const levels = reasoningLevels[provider];
  if (!levels) return null;
  const key = provider === "anthropic" ? "anthropic_reasoning" : "openai_reasoning";
  return (
    <SettingRow
      title={t("ai.reasoning")}
      description={t("ai.reasoning_note")}
      control={
        <Select aria-label={t("ai.reasoning_for", { provider: names[provider] })} className="!w-[164px]" value={settings?.[key] ?? "medium"} disabled={!settings}
          onChange={event => { const level = event.target.value; run(async () => onSaved(await invoke<ProviderSettings>("sayzen_save_provider_settings", { settings: { [key]: level } }))); }}
          options={levels.map(value => ({ value, label: t(`ai.reasoning_levels.${value}`) }))} />
      }
    />
  );
}
type ModelChoice = { value: string; label: string; model_id: string };
/** Swift: ModelCatalog.object(selected:), plus the name of an OpenRouter model picked through the search. */
type Catalog = { featured: ModelChoice[]; legacy: ModelChoice[]; allows_custom: boolean; selected: string; selected_label?: string | null; fetched_at: number | null };
/** Swift: AppBackend "sayzen_search_openrouter_models". */
type OpenRouterResults = { models: { id: string; name: string; context_length: number | null; free: boolean }[]; total: number };
const FREE_ROUTER = "openrouter/free";

/** The settings an event carries, or null for one without them (a model list was refreshed). */
const carried = (payload: unknown): ProviderSettings | null =>
  payload && typeof payload === "object" && "llm_provider" in payload ? payload as ProviderSettings : null;

/** The provider settings, kept current by the engine's change event. The event carries them (a download's progress
 *  arrives as one, many times a second), so they are taken from it; only an event without them asks again. */
export function useProviderSettings() {
  const native = useNative<ProviderSettings>("sayzen_get_provider_settings");
  const { setData, reload } = native;
  useEffect(() => listen(providerEvent, payload => { const settings = carried(payload); if (settings) setData(settings); else reload(); }), [setData, reload]);
  return native;
}

function ApiKey({ provider, saved, onChanged }: { provider: Provider; saved: boolean; onChanged: () => void }) {
  const { t } = useT();
  const run = useRun();
  const notify = useToast();
  const [busy, during] = useBusy();
  const [editing, setEditing] = useState(false);
  const [draft, setDraft] = useState("");
  const [confirming, setConfirming] = useState(false);
  const open = !saved || editing;
  const save = async (event: FormEvent) => {
    event.preventDefault();
    const apiKey = draft.trim();
    if (!apiKey) return;
    // The key leaves this page at once: the engine keeps it in the Keychain and never sends it back.
    setDraft("");
    const result = await during("save", () => run(() => invoke("sayzen_save_key", { provider, apiKey })));
    if (result) { setEditing(false); onChanged(); notify({ tone: "success", title: t("ai.key_saved_toast", { provider: names[provider] }) }); }
  };
  const remove = async () => {
    setConfirming(false);
    if (await during("remove", () => run(() => invoke("sayzen_remove_key", { provider })))) onChanged();
  };
  return (<>
    <SettingRow
      title={t("ai.api_key")}
      control={saved ? <>
        <Status tone="success">{t("ai.saved")}</Status>
        {!editing && <Button size="sm" onClick={() => setEditing(true)}>{t("ai.replace")}</Button>}
        <Button size="sm" variant="danger" loading={busy === "remove"} onClick={() => setConfirming(true)}>{t("ai.remove")}</Button>
      </> : <>
        <Status tone="plain">{t("ai.no_key")}</Status>
        <Button size="sm" icon={<RiExternalLinkLine size={15} />} className="flex-row-reverse" onClick={() => invoke("open_external", { url: providerKeyPages[provider] }).catch(() => {})}>
          {t("ai.get_key", { provider: names[provider] })}
        </Button>
      </>}
    >
      {open && (
        <form onSubmit={save} className="flex items-center gap-2">
          <TextField
            type="password"
            aria-label={t("ai.key_field", { provider: names[provider] })}
            placeholder={saved ? t("ai.key_placeholder_replace") : t("ai.key_placeholder")}
            value={draft}
            onChange={event => setDraft(event.target.value)}
            autoFocus={editing}
            className="font-mono"
          />
          <Button type="submit" variant="primary" disabled={!draft.trim()} loading={busy === "save"}>{t("common.save")}</Button>
          {editing && <Button variant="ghost" onClick={() => { setEditing(false); setDraft(""); }}>{t("common.cancel")}</Button>}
        </form>
      )}
    </SettingRow>
    <Dialog
      open={confirming}
      onClose={() => setConfirming(false)}
      title={t("ai.remove_title")}
      description={t("ai.remove_description", { provider: names[provider] })}
      actions={<>
        <Button onClick={() => setConfirming(false)}>{t("common.cancel")}</Button>
        <Button variant="destructive" onClick={remove}>{t("ai.remove")}</Button>
      </>}
    />
  </>);
}

export function ModelPicker({ provider, hasKey, selectedValue, onChoose, title, providerControl }: { provider: Provider; hasKey: boolean; selectedValue?: string; onChoose?: (value: string) => Promise<unknown>; title?: string; providerControl?: React.ReactNode }) {
  const { t } = useT();
  const run = useRun();
  const { data: catalog, reload, setData } = useNative<Catalog>("sayzen_get_model_catalog", { provider });
  // The list changes when it was refreshed (an event without settings), or when this provider's key or chosen model
  // did; every other provider event (a download's progress, another provider) leaves it as it is. The first event
  // has nothing to compare with, so it asks.
  const seen = useRef<string | null>(null);
  useEffect(() => {
    seen.current = null;
    return listen(providerEvent, payload => {
      const settings = carried(payload);
      const signature = settings ? JSON.stringify([settings[`${provider}_model`], settings[`has_${provider}_key`]]) : null;
      if (signature === null || signature !== seen.current) reload();
      if (signature !== null) seen.current = signature;
    });
  }, [provider, reload]);
  const [busy, during] = useBusy();
  const selected = selectedValue ?? catalog?.selected ?? "";
  const known = catalog ? [...catalog.featured, ...catalog.legacy].some(item => item.value === selected) : true;
  const openRouter = provider === "openrouter";

  const choose = (value: string) => run(async () => {
    if (onChoose) { await onChoose(value); return; }
    await invoke("sayzen_save_provider_settings", { settings: { [`${provider}_model`]: value } });
    reload();
  });
  const refresh = () => during("refresh", () => run(async () => setData(await invoke<Catalog>("sayzen_get_model_catalog", { provider, refresh: true }))));
  const option = (item: ModelChoice) => ({ value: item.value, label: item.value === FREE_ROUTER ? t("ai.free_router") : item.label });
  // A model chosen outside the list (an older pick, or one found through the search) stays visible as the selection.
  // The catalog names only its own selection: a role's model that isn't that one shows as its id.
  const pinned = !known && selected ? [{ value: selected, label: (selected === catalog?.selected && catalog.selected_label) || selected }] : [];
  const featured = catalog?.featured ?? [];
  const lead = openRouter ? featured.slice(0, 1) : featured;
  const groups = openRouter
    ? [{ label: t("ai.recommended_models"), options: featured.slice(1).map(option) }]
    : [{ label: t("ai.legacy_models"), options: (catalog?.legacy ?? []).map(option) }];
  return (
    <SettingRow
      title={title ?? t("ai.model")}
      control={<>
        {providerControl}
        {hasKey && <IconButton label={t("ai.refresh_models")} onClick={refresh} disabled={busy === "refresh"}><RiRefreshLine size={17} className={busy === "refresh" ? "animate-spin" : undefined} /></IconButton>}
        <Select
          aria-label={t("ai.model_for", { provider: names[provider] })}
          className={providerControl ? "!w-[200px] shrink-0" : "w-[260px]"}
          disabled={!catalog}
          value={selected}
          onChange={event => choose(event.target.value)}
          options={[...lead.map(option), ...pinned]}
          groups={groups}
        />
      </>}
    >
      {openRouter ? <OpenRouterSearch selected={selected} onChoose={choose} /> : undefined}
    </SettingRow>
  );
}

const modelIDPattern = /^[a-z0-9][\w.-]*\/[\w.:-]+$/i;

/** Searches every model OpenRouter offers. The engine fetches the public list once per session and filters it. */
function OpenRouterSearch({ selected, onChoose }: { selected: string; onChoose: (id: string) => Promise<unknown> }) {
  const { t } = useT();
  const [query, setQuery] = useState("");
  const [results, setResults] = useState<OpenRouterResults>();
  const [failed, setFailed] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const text = query.trim();
  useEffect(() => {
    if (!text) { setResults(undefined); setFailed(false); return; }
    let live = true;
    const timer = setTimeout(() => {
      invoke<OpenRouterResults>("sayzen_search_openrouter_models", { query: text }).then(
        value => { if (live) { setResults(value); setFailed(false); } },
        () => { if (live) setFailed(true); },
      );
    }, 120);
    return () => { live = false; clearTimeout(timer); };
  }, [text, attempt]);
  const pick = async (id: string) => { await onChoose(id); setQuery(""); };
  const typedID = modelIDPattern.test(text) && !results?.models.some(model => model.id === text);
  const note = "px-1 text-[13px] text-muted";
  return (
    <div className="flex flex-col gap-2.5">
      <SearchField
        aria-label={t("ai.search_models")}
        placeholder={t("ai.search_models")}
        value={query}
        onChange={event => setQuery(event.target.value)}
        onKeyDown={event => { if (event.key === "Escape" && query) { event.stopPropagation(); setQuery(""); } }}
      />
      {text && (failed ? (
        <div className="flex items-center justify-between gap-3">
          <p className={note}>{t("ai.search_failed")}</p>
          <Button size="sm" variant="ghost" onClick={() => setAttempt(value => value + 1)}>{t("common.retry")}</Button>
        </div>
      ) : !results ? (
        <p className={note} role="status">{t("ai.search_loading")}</p>
      ) : (
        <>
          {results.models.length > 0 ? (
            <ul aria-label={t("ai.search_results")} className="max-h-[296px] divide-y divide-line overflow-y-auto rounded-[8px] border border-line">
              {results.models.map(model => (
                <li key={model.id}>
                  <button
                    type="button"
                    aria-current={model.id === selected || undefined}
                    onClick={() => pick(model.id)}
                    className="flex w-full items-center gap-3 px-3.5 py-2.5 text-left transition-colors hover:bg-tint focus-visible:bg-tint focus-visible:outline-none"
                  >
                    <span className="min-w-0 flex-1">
                      <span className="block truncate text-[14px] text-ink">{model.name}</span>
                      <span className="block truncate font-mono text-[12px] text-muted">{model.id}</span>
                    </span>
                    {model.free && <Status tone="plain">{t("ai.free")}</Status>}
                    {model.id === selected && <Status tone="success">{t("ai.in_use")}</Status>}
                  </button>
                </li>
              ))}
            </ul>
          ) : <p className={note}>{t("ai.search_none")}</p>}
          {results.total > results.models.length && <p className={note}>{t("ai.search_more", { count: results.total - results.models.length })}</p>}
          {typedID && (
            <div className="flex items-center justify-between gap-3 px-1">
              <code data-selectable className="truncate font-mono text-[12px] text-ink-2">{text}</code>
              <Button size="sm" onClick={() => pick(text)}>{t("ai.use_model")}</Button>
            </div>
          )}
        </>
      ))}
    </div>
  );
}

export default function Providers() {
  const { t } = useT();
  const run = useRun();
  const { data: settings, reload, setData } = useProviderSettings();
  const selected = settings?.llm_provider;
  const hasKey = (provider: Provider) => Boolean(settings?.[`has_${provider}_key`]);
  return (
    <>
      <DictationCleanup settings={settings} onSaved={setData} />
      {/* One provider at a time: the choice, then only that provider's key and model. The speech models that
          transcribe on this computer are with Dictation (SpeechModels.tsx). */}
      <Section title={t("ai.provider_section")}>
        <SettingRow
          title={t("ai.provider")}
          control={
            <Choice<Provider>
              label={t("ai.provider")}
              value={selected}
              onChange={llm_provider => run(async () => setData(await invoke<ProviderSettings>("sayzen_save_provider_settings", { settings: { llm_provider } })))}
              options={providers.map(provider => ({ value: provider, label: names[provider] }))}
            />
          }
        />
      </Section>
      {selected && (
        <Section key={selected} title={names[selected]} className="animate-[sz-fade_240ms_var(--ease-out-soft)]">
          <ApiKey provider={selected} saved={hasKey(selected)} onChanged={reload} />
          <ModelPicker provider={selected} hasKey={hasKey(selected)} />
          <Reasoning provider={selected} settings={settings} onSaved={setData} />
        </Section>
      )}
    </>
  );
}
