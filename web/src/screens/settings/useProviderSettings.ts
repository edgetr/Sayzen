import { useEffect } from "react";
import { listen } from "@/lib/bridge";
import { useNative } from "@/lib/useNative";
import type { ProviderSettings } from "./Providers";

export const providerEvent = "sayzen-provider-settings-changed";
export const carried = (payload: unknown): ProviderSettings | null =>
  payload && typeof payload === "object" && "llm_provider" in payload ? payload as ProviderSettings : null;

/** The provider settings, kept current by the engine's change event. The event carries them (a download's progress
 *  arrives as one, many times a second), so they are taken from it; only an event without them asks again. */
export function useProviderSettings() {
  const native = useNative<ProviderSettings>("sayzen_get_provider_settings");
  const { setData, reload } = native;
  useEffect(() => listen(providerEvent, payload => { const settings = carried(payload); if (settings) setData(settings); else reload(); }), [setData, reload]);
  return native;
}
