import { useCallback, useEffect, useRef, useState, type CSSProperties, type KeyboardEvent } from "react";
import { useTranslation } from "react-i18next";
import { RiDownload2Line } from "@remixicon/react";
import { invoke, listen } from "@/lib/bridge";
import { Button, Callout, Card, Chip, cx, ProgressBar } from "@/ui";
import { Done, StepFooter, StepFrame, useAction } from "./parts";
import { Confirm, Odometer, Swap } from "./motion";
import { isEnglishOnly, speechModelSize } from "@/lib/speechModels";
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
  // When the model becomes ready after preparing here, the bar first fills (a beat), then the step settles on Ready.
  const [previousState, setPreviousState] = useState(engineState);
  const [finishing, setFinishing] = useState(false);
  const [arrived, setArrived] = useState(false);
  if (previousState !== engineState) {
    const prepared = engineState === "ready" && (previousState === "downloading" || previousState === "loading");
    setPreviousState(engineState);
    setFinishing(prepared);
    setArrived(prepared);
  }
  useEffect(() => {
    if (!finishing) return;
    const timer = window.setTimeout(() => setFinishing(false), 350);
    return () => window.clearTimeout(timer);
  }, [finishing]);
  const state: ModelState | "starting" = finishing ? "loading" : starting && engineState === "idle" ? "starting" : engineState;
  const busy = state === "starting" || state === "downloading" || state === "loading";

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

  const model = whisperModels.find(item => item.id === selected);
  const downloaded = (id: string) => !!settings?.downloaded_models?.includes(id);
  const progress = settings?.model_progress ?? 0;
  const failedNow = state === "failed" || !!error || stalled;

  return (
    <StepFrame
      title={t("model.title")}
      footer={
        <StepFooter onBack={back}>
          {failedNow && <Button variant="ghost" onClick={next}>{t("skip")}</Button>}
          <Button variant="primary" disabled={state !== "ready"} onClick={next}>{t("continue")}</Button>
        </StepFooter>
      }
    >
      <div className="grid grid-cols-[1.35fr_1fr] gap-5">
        <div className="flex flex-col gap-4">
        <div
          ref={list}
          role="radiogroup"
          aria-label={t("model.choose")}
          aria-disabled={busy}
          onKeyDown={onKeyDown}
          className="divide-y divide-line overflow-hidden rounded-[12px] border border-line bg-raised"
        >
          {whisperModels.map(item => {
            const checked = item.id === selected;
            return (
              <button
                key={item.id}
                type="button"
                role="radio"
                aria-checked={checked}
                tabIndex={checked || (!selected && item.id === recommended) ? 0 : -1}
                disabled={busy && !checked}
                onClick={() => choose(item.id)}
                className={cx(
                  "flex w-full items-center gap-3.5 px-4 py-3 text-left transition-colors duration-150 disabled:opacity-50 [@media(max-height:760px)]:py-2.5",
                  checked ? "bg-tint" : "hover:bg-tint",
                )}
              >
                <span className={cx("w-[3px] self-stretch rounded-full", checked ? "bg-accent" : "bg-transparent")} aria-hidden />
                <span className="min-w-0 flex-1">
                  <span className="flex items-center gap-2">
                    <span lang="en" className="text-[15px] leading-[1.3] font-medium text-ink">{item.name}</span>
                    {item.id === recommended && <Chip tone="accent">{t("model.recommended")}</Chip>}
                    {/* The model being fetched or prepared isn't labelled yet; the panel beside the list says where it is. */}
                    {downloaded(item.id) && !(checked && busy) && <Chip>{t("model.downloaded")}</Chip>}
                  </span>
                  <span className="mt-0.5 block text-[13px] text-muted">{t(`model.notes.${shortName(item.id)}`)}</span>
                </span>
                <span className="sz-label">{t("model.size", { size: speechModelSize(item.id) })}</span>
              </button>
            );
          })}
        </div>
        <SpokenLanguage model={selected} />
        </div>

        <Card className="flex flex-col justify-between gap-6 !p-7">
          <div aria-live="polite">
            {/* The status shimmers while Sayzen works, and Ready is written in once when it arrives. */}
            <div className="sz-label mb-3">
              <Swap id={state}>
                <span
                  className={busy ? "sz-shimmer" : state === "ready" && arrived ? "sz-shimmer-once" : undefined}
                  style={{ "--sz-shimmer-ink": "var(--sz-faint)", "--sz-shine": "var(--sz-ink)" } as CSSProperties}
                >
                  {t(`model.state.${state}`)}
                </span>
              </Swap>
            </div>
            {/* The name and the percentage roll past each other. */}
            <div className="flex h-[48px] items-end">
              <Swap id={state === "downloading" ? "percent" : "name"} y={["-60%", "60%"]} leave={260} enter={380} className="h-[52px] items-end">
                {state === "downloading" ? (
                  <span className="block text-[44px] leading-none font-semibold tracking-[-0.025em] text-ink tabular-nums"><Odometer value={Math.round(progress * 100)} /></span>
                ) : (
                  <span lang="en" className="block text-[32px] leading-[1.15] font-semibold tracking-[-0.025em] text-ink">{model?.name ?? ""}</span>
                )}
              </Swap>
            </div>
            <p className="mt-3 text-[13px] text-muted">
              <Swap id={state === "loading" ? "loading" : "local"} y={["0px", "0px"]} leave={120} enter={220} delay={120} leaveEasing="linear" enterEasing="ease-out" wrap>
                {state === "loading" ? t("model.loading_note") : t("model.local_note")}
              </Swap>
            </p>
          </div>
          <div className="flex flex-col gap-3">
            {(busy || state === "ready") && (
              <Confirm done={state === "ready"} align="start" className="min-h-[18px]" confirmation={animate => <Done animate={animate}>{t("model.ready")}</Done>}>
                {busy && <ProgressBar value={finishing ? 1 : state === "downloading" ? progress : null} className="[&>div]:duration-400" />}
              </Confirm>
            )}
            {state === "downloading" && (
              <Button variant="secondary" onClick={cancel} className="self-start">{t("model.cancel")}</Button>
            )}
            {(state === "idle" || state === "failed") && (
              <Button variant="primary" icon={<RiDownload2Line size={16} />} onClick={prepare} disabled={!selected} className="self-start">
                {state === "failed" ? t("retry") : selected && downloaded(selected) ? t("model.load") : t("model.download")}
              </Button>
            )}
          </div>
        </Card>
      </div>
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
    <div className="flex flex-col gap-1.5 px-1">
      <div className="flex items-center justify-between gap-4">
        <span className="text-[14px] text-ink">{t("model.language")}</span>
        <Choice<Spoken> label={t("model.language")} value={value} onChange={next => { update({ type: "set_selected_languages", languages: [next] }).catch(() => {}); }}
          options={[{ value: "en", label: t("model.language_en") }, { value: "any", label: t("model.language_any") }]} />
      </div>
      {value === "any" && englishOnly && <p className="text-[12px] text-muted">{t("model.language_english_only")}</p>}
    </div>
  );
}
