import { platform } from "./bridge";

/** Swift: WhisperModelSelection.Row (sayzen_get_whisper_models), for Parakeet and Whisper alike. `ready` (also
 * `in_use`) is the model dictation uses: selected, loaded and ready. */
export type SpeechModel = {
  id: string; downloaded: boolean; selected: boolean; ready: boolean; in_use?: boolean;
  /** Parakeet hears English only; Whisper's models hear many languages. */
  family?: "parakeet" | "whisper"; languages?: "english" | "multilingual";
  state?: "idle" | "downloading" | "loading" | "ready" | "failed"; progress?: number | null;
  files?: "complete" | "incomplete" | "missing";
};

/** Sayzen's English model (SpeechModelCatalog.parakeet). */
export const parakeetModel = "parakeet-tdt-0.6b-v2";

/** Whether a model hears English only, from its row (an engine that sends no `languages` offers Whisper alone). */
export const isEnglishOnly = (model: Pick<SpeechModel, "id" | "languages">) =>
  (model.languages ?? (model.id === parakeetModel ? "english" : "multilingual")) === "english";

/** The speech models Sayzen offers (SpeechModelCatalog.offered), Parakeet then Whisper's, smallest first: their names
 *  and download sizes in MB, the one list Settings › AI and onboarding both read. Neither engine reports a size, so
 *  they are kept here: the Mac's are the ones Settings has shown; Windows' are the files its engine downloads
 *  (windows/src/win/speech.rs: sherpa-onnx's Parakeet archive and whisper.cpp's GGML files, in MB of 10^6 bytes). */
export const speechModels = [
  { id: parakeetModel, name: "Parakeet", size: 464, windowsSize: 482 },
  { id: "tiny", name: "Tiny", size: 75, windowsSize: 78 },
  { id: "base", name: "Base", size: 145, windowsSize: 148 },
  { id: "small", name: "Small", size: 480, windowsSize: 488 },
  { id: "large-v3-v20240930_626MB", name: "Large v3 Turbo", size: 630, windowsSize: 574 },
] as const;
export type SpeechModelId = (typeof speechModels)[number]["id"];

/** A model's name; one this build doesn't list shows as its id. */
export const speechModelName = (id: string) => speechModels.find(model => model.id === id)?.name ?? id;
/** A model's download in MB on this system, or undefined for one this build doesn't list. */
export function speechModelSize(id: string): number | undefined {
  const model = speechModels.find(item => item.id === id);
  return model && (platform() === "windows" ? model.windowsSize : model.size);
}
