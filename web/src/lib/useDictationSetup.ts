import { useCallback, useEffect, useRef, useState } from "react";
import { useSettings } from "./settings";
import { invoke, listen } from "./bridge";
import type { FnKeyUsage } from "./dictationShortcut";
import type { Permissions, ProviderSettings } from "@/screens/onboarding/engine";

type Setup = { permissions: Permissions; provider: ProviderSettings; usage: FnKeyUsage };

/** A saved binding alone doesn't mean dictation works. Finish and Home both need a fresh
 * answer after returning from System Settings, including when only the microphone changed. */
export function useDictationSetup() {
  const { settings, reload } = useSettings();
  const [setup, setSetup] = useState<Setup>();
  const [failed, setFailed] = useState(false);
  const generation = useRef(0);
  const latestModel = useRef<ProviderSettings | undefined>(undefined);
  const check = useCallback(async () => {
    const request = ++generation.current;
    latestModel.current = undefined;
    setSetup(undefined);
    setFailed(false);
    try {
      const [permissions, provider, usage] = await Promise.all([
        invoke<Permissions>("check_permissions"),
        invoke<ProviderSettings>("sayzen_get_provider_settings"),
        invoke<FnKeyUsage>("get_fn_key_usage"),
      ]);
      if (request === generation.current) setSetup({ permissions, provider: latestModel.current ?? provider, usage });
    } catch {
      if (request === generation.current) setFailed(true);
    }
  }, []);

  useEffect(() => {
    check();
    const visible = () => { if (document.visibilityState === "visible") check(); };
    window.addEventListener("focus", check);
    document.addEventListener("visibilitychange", visible);
    const access = listen("mac-access-changed", check);
    const settings = listen("settings-changed", check);
    // Progress events carry the new model state. Don't repeat permission checks on every tick.
    const model = listen<ProviderSettings | null>("sayzen-provider-settings-changed", provider => {
      if (!provider || typeof provider.model_ready !== "boolean") { check(); return; }
      latestModel.current = provider;
      setSetup(current => current && { ...current, provider });
    });
    return () => {
      generation.current++;
      window.removeEventListener("focus", check);
      document.removeEventListener("visibilitychange", visible);
      access(); settings(); model();
    };
  }, [check]);
  // The window mounts once settings have answered, including a failed first read.
  const retry = () => { if (!settings) reload(); check(); };
  return { ...setup, failed: failed || !settings, check, retry };
}
