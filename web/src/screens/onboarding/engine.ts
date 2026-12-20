// The engine commands onboarding uses, with the shapes Sources/Sayzen returns (AppBackend.swift, WebCoordinator.swift).
import { useEffect } from "react";
import type { Provider } from "@/lib/providers";
import { parakeetModel, speechModels, type SpeechModelId } from "@/lib/speechModels";

/** check_permissions */
export type Permissions = { microphone: boolean; accessibility: boolean; input_monitoring?: boolean; microphone_denied?: boolean; screen_recording?: boolean };

export { providerKeyPages, type Provider } from "@/lib/providers";
export type ModelState = "idle" | "downloading" | "loading" | "ready" | "failed";
/** sayzen_get_provider_settings, sayzen_load_whisper, sayzen_save_key and the sayzen-provider-settings-changed event. */
export type ProviderSettings = {
  whisper_model: string;
  model_ready: boolean;
  model_state?: ModelState;
  /** 0…1 while the weights download, otherwise null. */
  model_progress?: number | null;
  downloaded_models?: string[];
  /** The engine's own pick: the Mac recommends Parakeet; Windows may pick by what its PC can run. */
  recommended_whisper_model?: string;
  llm_provider: Provider;
  assistant_orchestrator_provider?: Provider;
  anthropic_model: string;
  openai_model: string;
  openrouter_model: string;
  has_anthropic_key: boolean;
  has_openai_key: boolean;
  has_openrouter_key: boolean;
  /** Whether Apple's on-device model cleans up dictation here (CleanupEngine, OnDeviceAvailability in Swift). */
  cleanup_engine?: "on_device" | "provider";
  on_device?: { available: boolean; reason: string | null };
};

/** get_microphone_list */
export type Microphone = { id: string; name: string; is_bluetooth: boolean; is_virtual: boolean; is_default?: boolean };

/** The offered speech models, their names and sizes: lib/speechModels.ts, shared with Settings › AI. */
export const whisperModels = speechModels;
export type WhisperModelId = SpeechModelId;
/** Parakeet: the fastest and most accurate in English, which is what Sayzen hears best. */
export const recommendedModel: WhisperModelId = parakeetModel;

/** The engine's recommendation when it is one of the offered models, otherwise `recommendedModel`. */
export const recommendedFor = (settings: ProviderSettings | undefined): WhisperModelId => {
  const pick = settings?.recommended_whisper_model;
  return whisperModels.find(model => model.id === pick)?.id ?? recommendedModel;
};

export const assistantProvider = (settings: ProviderSettings) =>
  settings.assistant_orchestrator_provider ?? settings.llm_provider;

export const hasKey = (settings: ProviderSettings | undefined, provider: Provider) =>
  !!settings?.[`has_${provider}_key`];

/** Runs `check` now, every `interval` ms and whenever the window comes back to the front. */
export function useRecheck(check: () => void, interval = 1500) {
  useEffect(() => {
    check();
    const timer = window.setInterval(check, interval);
    const onVisible = () => { if (document.visibilityState === "visible") check(); };
    window.addEventListener("focus", check);
    document.addEventListener("visibilitychange", onVisible);
    return () => {
      window.clearInterval(timer);
      window.removeEventListener("focus", check);
      document.removeEventListener("visibilitychange", onVisible);
    };
  }, [check, interval]);
}
