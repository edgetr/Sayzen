import { useCallback, useEffect, useRef, useState, type KeyboardEvent } from "react";
import { useTranslation } from "react-i18next";
import { invoke, listen } from "@/lib/bridge";
import { Button, Callout, cx, ProgressBar, Section, SettingRow } from "@/ui";
import { Done, StepFooter, StepFrame, useAction } from "./parts";
import { isEnglishOnly, speechModelSize } from "@/lib/speechModels";
import { useActionFocus } from "@/lib/useActionFocus";
import { useSettings } from "@/lib/settings";
import { Choice } from "@/screens/settings/parts";
import { recommendedFor, whisperModels, type ModelState, type ProviderSettings, type WhisperModelId } from "./engine";
import type { StepProps } from "./index";

const shortName = (id: string) => id.startsWith("large") ? "large" : id.startsWith("parakeet") ? "parakeet" : id;
const isOffered = (id: string | undefined): id is WhisperModelId => whisperModels.some(model => model.id === id);

/** The engine's provider settings, kept current by its change event (download progress arrives this way). */
export function useProviderSettings() {
  const [settings, setSettings] = useState<ProviderSettings>();
  const [failed, setFailed] = useState(false);
  const reload = useCallback(() => {
    invoke<ProviderSettings>("sayzen_get_provider_settings").then(value => { setSettings(value); setFailed(false); }, () => setFailed(true));
  }, []);
  useEffect(() => {
    reload();
    return listen<ProviderSettings | null>("sayzen-provider-settings-changed", payload => {
      if (payload && typeof payload === "object" && "whisper_model" in payload) setSettings(payload); else reload();
    });
  }, [reload]);
  return { settings, setSettings, reload, failed };
}

export function ModelStep({ next, back }: StepProps) {
  const { t } = useTranslation("onboarding");
  const { settings, setSettings, reload, failed } = useProviderSettings();
  const [selected, setSelected] = useState<WhisperModelId>();
  const [starting, setStarting] = useState(false);
  const [stalled, setStalled] = useState(false);
  const { error, run } = useAction();
  const list = useRef<HTMLDivElement>(null);

  // Start from the model already on this Mac, otherwise from the recommendation.
  useEffect(() => {
    if (!settings || selected) return;
    const current = settings.whisper_model;
    const present = isOffered(current) && (settings.model_ready || settings.downloaded_models?.includes(current) || settings.model_state === "downloading" || settings.model_state === "loading");
    setSelected(present ? current : recommendedFor(settings));
  }, [settings, selected]);

  const recommended = recommendedFor(settings);
  const isCurrent = !!settings && settings.whisper_model === selected;
  const engineState: ModelState = !settings || !isCurrent ? "idle" : settings.model_ready ? "ready" : settings.model_state ?? "idle";
  const state: ModelState | "starting" = starting && engineState === "idle" ? "starting" : engineState;
  const busy = state === "starting" || state === "downloading" || state === "loading";

  const { action, remember } = useActionFocus(busy);
  useEffect(() => { if (engineState !== "idle") { setStarting(false); setStalled(false); } }, [engineState]);
  // While the model prepares, also ask now and then in case an event was missed.
  useEffect(() => {
    if (!busy) return;
    const timer = window.setInterval(reload, 1000);
    return () => window.clearInterval(timer);
  }, [busy, reload]);
  // The engine starts preparing only when it is not busy with a recording; say so instead of waiting forever.
  useEffect(() => {
    if (state !== "starting") return;
    const timer = window.setTimeout(() => { setStarting(false); setStalled(true); }, 8000);
    return () => window.clearTimeout(timer);
  }, [state]);

  const prepare = () => {
    if (!selected) return;
    remember();
    setStalled(false);
    run(async () => {
      setStarting(true);
      try { setSettings(await invoke<ProviderSettings>("sayzen_load_whisper", { model: selected })); }
      catch (failure) { setStarting(false); throw failure; }
    });
  };

  // Stops the transfer; the engine removes the partial files and the model reads as not downloaded again.
  const cancel = () => run(async () => {
    setStarting(false);
    await invoke("sayzen_cancel_whisper_download");
    reload();
  });

  const choose = (id: WhisperModelId) => { if (!busy) { setSelected(id); setStalled(false); } };
  const onKeyDown = (event: KeyboardEvent<HTMLDivElement>) => {
    const offset = event.key === "ArrowDown" || event.key === "ArrowRight" ? 1 : event.key === "ArrowUp" || event.key === "ArrowLeft" ? -1 : 0;
    if (!offset || !selected || busy) return;
    event.preventDefault();
    const index = (whisperModels.findIndex(model => model.id === selected) + offset + whisperModels.length) % whisperModels.length;
    choose(whisperModels[index].id);
    list.current?.querySelectorAll<HTMLButtonElement>("[role=radio]")[index]?.focus();
  };

  const downloaded = (id: string) => !!settings?.downloaded_models?.includes(id);
  const progress = settings?.model_progress ?? 0;
  const failedNow = state === "failed" || !!error || stalled;

  return (
    <StepFrame
      title={t("model.title")}
      description={t("model.local_note")}
      footer={
        <StepFooter onBack={back}>
          {failedNow && <Button variant="ghost" onClick={next}>{t("skip")}</Button>}
          {state === "downloading" && <Button ref={action} variant="ghost" onClick={cancel}>{t("model.cancel")}</Button>}
          {state === "ready" ? <Button ref={action} variant="primary" onClick={next}>{t("continue")}</Button>
            : <Button ref={state === "downloading" ? undefined : action} variant="primary" loading={busy} disabled={!selected || busy} onClick={prepare}>
                {busy ? t(`model.state.${state}`) : state === "failed" ? t("retry") : t(selected && downloaded(selected) ? "model.load" : "model.download")}
              </Button>}
        </StepFooter>
      }
    >
      <div
        ref={list}
        role="radiogroup"
        aria-label={t("model.title")}
        aria-disabled={busy}
        onKeyDown={onKeyDown}
        className="overflow-hidden rounded-[12px] bg-group"
      >
        {whisperModels.map(item => {
          const checked = item.id === selected, working = checked && busy;
          return (
            <button
              key={item.id}
              type="button"
              role="radio"
              aria-checked={checked}
              tabIndex={checked || (!selected && item.id === recommended) ? 0 : -1}
              disabled={busy && !checked}
              onClick={() => choose(item.id)}
              className={cx("relative flex w-full items-center gap-3.5 px-4 py-2.5 text-left transition-colors duration-150 disabled:opacity-50", checked ? "bg-tint" : "hover:bg-tint")}
            >
              <span aria-hidden className={cx("size-4 shrink-0 rounded-full border bg-raised", checked ? "border-[5px] border-accent" : "border-line-strong")} />
              <span className="min-w-0 flex-1">
                <span className="flex items-baseline gap-2">
                  <span lang="en" className="text-[14px] font-medium text-ink">{item.name}</span>
                  {item.id === recommended && <span className="text-[12.5px] text-muted">{t("model.recommended")}</span>}
                </span>
                <span className="mt-0.5 block text-[12.5px] text-muted">{working && state === "loading" ? t("model.loading_note") : t(`model.notes.${shortName(item.id)}`)}</span>
              </span>
              <span className="text-[13px] text-muted tabular-nums" aria-live={checked ? "polite" : undefined}>
                {checked && state === "ready" ? <Done>{t("model.state.ready")}</Done>
                  : working && state === "downloading" ? `${Math.round(progress * 100)}%`
                  : downloaded(item.id) ? null : t("model.size", { size: speechModelSize(item.id) })}
              </span>
              {working && <span className="absolute inset-x-4 bottom-0"><ProgressBar value={state === "downloading" ? progress : null} className="!h-1" /></span>}
            </button>
          );
        })}
      </div>
      <SpokenLanguage model={selected} />
      {state === "failed" && <Callout tone="danger">{t("model.failed")}</Callout>}
      {stalled && <Callout tone="warning" action={<Button size="sm" onClick={prepare}>{t("retry")}</Button>}>{t("model.stalled")}</Callout>}
      {error && <Callout tone="danger" action={<Button size="sm" onClick={prepare}>{t("retry")}</Button>}>{error}</Callout>}
      {failed && !settings && <Callout tone="danger" action={<Button size="sm" onClick={reload}>{t("retry")}</Button>}>{t("model.read_failed")}</Callout>}
    </StepFrame>
  );
}

type Spoken = "en" | "any";
/** The language dictation hears (Settings › Dictation › Spoken language): English, or any language a Whisper model
 *  knows, detected as you speak. Parakeet hears English only, which is said when "Any language" is chosen with it. */
function SpokenLanguage({ model }: { model?: WhisperModelId }) {
  const { t } = useTranslation("onboarding");
  const { settings, update } = useSettings();
  const value: Spoken = settings?.selected_languages?.[0] === "any" ? "any" : "en";
  const englishOnly = !!model && isEnglishOnly({ id: model });
  return (
    <Section className="!mb-0">
      <SettingRow title={t("model.language")} description={value === "any" && englishOnly ? t("model.language_english_only") : undefined}
        control={<Choice<Spoken> label={t("model.language")} value={value} onChange={next => { update({ type: "set_selected_languages", languages: [next] }).catch(() => {}); }}
          options={[{ value: "en", label: t("model.language_en") }, { value: "any", label: t("model.language_any") }]} />} />
    </Section>
  );
}
