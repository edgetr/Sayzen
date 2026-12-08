import { RiArrowDownSLine } from "@remixicon/react";
import { useEffect, useMemo, useRef, useState } from "react";
import { invoke } from "@/lib/bridge";
import { isEnglishOnly, speechModelName, speechModelSize, type SpeechModel } from "@/lib/speechModels";
import { useNative } from "@/lib/useNative";
import { Button, Callout, cx, Dialog, ProgressBar, Section, SettingRow } from "@/ui";
import { Status, useRun, useT } from "./parts";
import { useProviderSettings } from "./Providers";

type WhisperModel = SpeechModel;

function WhisperRow({ model, preparing, onLoad, onCancel, onDelete }: {
  model: WhisperModel; preparing: boolean;
  onLoad: (id?: string) => void; onCancel: () => void; onDelete: (id: string) => void;
}) {
  const { t } = useT();
  const megabytes = speechModelSize(model.id);
  const info = { name: speechModelName(model.id), size: megabytes === undefined ? "" : `${megabytes} MB` };
  const state = model.state ?? (model.ready ? "ready" : "idle");
  const progress = model.progress ?? null;
  const status = state === "ready" ? <Status tone="success">{t("ai.in_use")}</Status>
    : state === "downloading" ? <Status tone="accent">{t("ai.downloading")}</Status>
    : state === "loading" ? <Status tone="accent">{t("ai.loading")}</Status>
    : state === "failed" ? <Status tone="danger">{t("ai.failed")}</Status>
    : model.downloaded ? <Status tone="plain">{t("ai.downloaded")}</Status>
    // Files removed or emptied outside Sayzen (AppModel.verifyWhisperFiles).
    : model.files === "incomplete" ? <Status tone="warning">{t("ai.files_incomplete")}</Status>
    : model.selected ? <Status tone="warning">{t("ai.not_on_mac")}</Status> : null;
  const busy = state === "downloading" || state === "loading";
  return (
    <SettingRow
      title={<>{info.name}{info.size && <span className="sz-label ml-3">{info.size}</span>}</>}
      control={<>
        {status}
        {state === "downloading" && <Button size="sm" variant="secondary" aria-label={t("ai.cancel_download_named", { name: info.name })} onClick={onCancel}>{t("common.cancel")}</Button>}
        {!busy && !model.selected && <Button size="sm" variant={model.downloaded ? "secondary" : "primary"} disabled={preparing} onClick={() => onLoad(model.id)}>{model.downloaded ? t("ai.use") : t("ai.download")}</Button>}
        {!busy && model.selected && state !== "ready" && <Button size="sm" variant="primary" disabled={preparing} onClick={() => onLoad()}>{state === "failed" ? t("common.retry") : model.downloaded ? t("ai.load") : t("ai.download")}</Button>}
        {!busy && model.downloaded && <Button size="sm" variant="ghost" aria-label={t("ai.delete_named", { name: info.name })} onClick={() => onDelete(model.id)}>{t("common.delete")}</Button>}
      </>}
    >
      {busy && (
        <div className="flex items-center gap-3">
          <ProgressBar value={state === "downloading" ? progress : null} className="flex-1" />
          <span className="sz-label w-12 text-right">{state === "downloading" && progress != null ? `${Math.round(progress * 100)}%` : ""}</span>
        </div>
      )}
    </SettingRow>
  );
}

/** The speech models that transcribe on this computer: Parakeet for English, Whisper for every other language.
 *  Part of Settings › Dictation. Their words are still under `ai` in settings.json, where they began. */
export function SpeechModels() {
  const { t } = useT();
  const run = useRun();
  // What is selected, in use and downloading travels with the provider settings (AppBackend.providerSettings()).
  const { data: settings } = useProviderSettings();
  const { data: models, reload, setData: setModels } = useNative<WhisperModel[]>("sayzen_get_whisper_models");
  const [deleting, setDeleting] = useState<string | null>(null);
  const [othersOpen, setOthersOpen] = useState(false);
  const preparing = Boolean(settings?.whisper_preparing);
  // The rows are asked for again only when what they say changed: which model is selected, in use or being prepared,
  // its stage, and which are on this computer. While one downloads, only its progress moves, and that comes with the
  // settings.
  const signature = settings ? JSON.stringify([settings.whisper_model, settings.whisper_in_use, settings.whisper_preparing_model, settings.model_state,
    settings.model_files, settings.downloaded_models, settings.incomplete_models]) : null;
  const seen = useRef<string | null>(null);
  useEffect(() => {
    if (signature === null) return;
    if (seen.current !== null && seen.current !== signature) reload();
    seen.current = signature;
  }, [signature, reload]);
  const downloading = settings?.whisper_preparing_model, progress = settings?.whisper_download_progress;
  const list = useMemo(() => (models ?? []).map(model => model.id === downloading && model.state === "downloading" && progress != null ? { ...model, progress } : model),
    [models, downloading, progress]);
  // Once a model is on this Mac, the multilingual ones not in use wait behind a disclosure, so a second download is
  // a deliberate choice. A model being downloaded, loaded or retried stays in view.
  const anyDownloaded = list.some(model => model.downloaded);
  // The selected model stays in view too, so one removed outside Sayzen shows as missing.
  const shown = (model: WhisperModel) => !anyDownloaded || model.downloaded || model.selected || (model.state !== undefined && model.state !== "idle");
  const english = list.filter(isEnglishOnly), multilingual = list.filter(model => !isEnglishOnly(model));
  const primary = multilingual.filter(shown), others = multilingual.filter(model => !shown(model));
  const inUse = list.find(model => model.ready);
  const selectedModel = list.find(model => model.selected);
  const lost = selectedModel && !selectedModel.downloaded && (selectedModel.state ?? "idle") === "idle" && !preparing ? selectedModel : undefined;
  const next = deleting && inUse?.id === deleting ? list.find(model => model.downloaded && model.id !== deleting) : undefined;

  const load = (model?: string) => run(async () => { await invoke("sayzen_load_whisper", model ? { model } : {}); reload(); });
  const cancel = () => run(async () => { setModels(await invoke<WhisperModel[]>("sayzen_cancel_whisper_download")); });
  const remove = async (model: string) => {
    setDeleting(null);
    const result = await run(() => invoke<WhisperModel[]>("sayzen_delete_whisper_model", { model }));
    if (result) setModels(result); else reload();
  };
  const row = (model: WhisperModel) => <WhisperRow key={model.id} model={model} preparing={preparing} onLoad={load} onCancel={cancel} onDelete={setDeleting} />;
  const lostNotice = (group: WhisperModel[]) => lost && group.includes(lost) && (
    <div className="px-5 py-4">
      <Callout tone="warning">{t(lost.files === "incomplete" ? "ai.whisper_incomplete" : "ai.whisper_missing", { name: speechModelName(lost.id) })}</Callout>
    </div>
  );
  return (
    <>
      {english.length > 0 && (
        <Section title={t("ai.english")} description={t("ai.english_note")}>
          {lostNotice(english)}
          {english.map(row)}
        </Section>
      )}
      <Section title={t("ai.multilingual")} description={t("ai.multilingual_note")}>
        {lostNotice(multilingual)}
        {primary.map(row)}
        {others.length > 0 && (
          <div>
            <button
              type="button"
              aria-expanded={othersOpen}
              aria-controls="sz-other-whisper-models"
              onClick={() => setOthersOpen(open => !open)}
              className="flex w-full items-center gap-3 px-5 py-3.5 text-left transition-colors hover:bg-tint/60 focus-visible:bg-tint focus-visible:outline-none"
            >
              <span className="flex-1 text-[14px] text-ink-2">{t(primary.length ? "ai.other_models" : "ai.whisper_models")}</span>
              <span className="sz-label">{others.length}</span>
              <RiArrowDownSLine size={18} aria-hidden className={cx("text-muted transition-transform", othersOpen && "rotate-180")} />
            </button>
            {othersOpen && (
              <div id="sz-other-whisper-models" className="divide-y divide-line border-t border-line">
                {others.map(row)}
              </div>
            )}
          </div>
        )}
      </Section>
      <Dialog
        open={deleting !== null}
        onClose={() => setDeleting(null)}
        title={t("ai.delete_title")}
        description={!deleting ? undefined
          : inUse?.id !== deleting ? t("ai.delete_description", { name: speechModelName(deleting) })
          : next ? t("ai.delete_in_use_next", { name: speechModelName(deleting), next: speechModelName(next.id) })
          : t("ai.delete_in_use_last", { name: speechModelName(deleting) })}
        actions={<>
          <Button onClick={() => setDeleting(null)}>{t("common.cancel")}</Button>
          <Button variant="destructive" onClick={() => deleting && remove(deleting)}>{t("common.delete")}</Button>
        </>}
      />
    </>
  );
}
