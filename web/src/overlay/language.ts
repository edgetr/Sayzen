import { useEffect } from "react";
import { invoke, listen } from "@/lib/bridge";
import { resolveLanguage, setLanguage } from "@/lib/i18n";

/** Follows the interface language chosen in Settings. */
export function useInterfaceLanguage() {
  useEffect(() => {
    const apply = (settings: unknown) => setLanguage(resolveLanguage((settings as { ui_language?: string } | null)?.ui_language));
    invoke("get_settings").then(apply, () => {});
    return listen("settings-changed", apply);
  }, []);
}
