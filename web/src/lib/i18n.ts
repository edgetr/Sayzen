import { platform } from "./bridge";
import i18next from "i18next";
import ICU from "i18next-icu";
import { initReactI18next } from "react-i18next";

// Interface text lives in /i18n/<language>/<namespace>.json at the repository root: one namespace per file there
// (app, home, notes, settings, overlay, …). Strings use ICU MessageFormat.
const files = import.meta.glob<{ default: Record<string, unknown> }>("@i18n/*/*.json", { eager: true });

// Resolve adjacent platform variants once for every surface, including dynamic translation keys.
// Keep the source resources intact so the Mac always receives its original copy.
function platformCopy(source: Record<string, unknown>): Record<string, unknown> {
  return Object.fromEntries(Object.entries(source).map(([key, value]) => [key,
    platform() === "windows" && typeof source[`${key}_windows`] === "string" ? source[`${key}_windows`]
      : value && typeof value === "object" ? platformCopy(value as Record<string, unknown>) : value,
  ]));
}

/** Sayzen's interface is in English. The files stay per language, so adding one later is a folder and a line here. */
export const languages = ["en"] as const;
export type Language = (typeof languages)[number];

const resources: Record<string, Record<string, Record<string, unknown>>> = {};
for (const [file, module] of Object.entries(files)) {
  const [, language, namespace] = file.match(/\/(\w+)\/(\w+)\.json$/) ?? [];
  if (!language || !namespace) continue;
  (resources[language] ??= {})[namespace] = platformCopy(module.default);
}

export function resolveLanguage(preferred?: string | null): Language {
  const candidates = [preferred, ...navigator.languages].filter(Boolean) as string[];
  for (const candidate of candidates) {
    const base = candidate.toLowerCase().split("-")[0];
    if ((languages as readonly string[]).includes(base)) return base as Language;
  }
  return "en";
}

i18next.use(ICU).use(initReactI18next).init({
  resources,
  lng: resolveLanguage(),
  fallbackLng: "en",
  ns: Object.keys(resources.en ?? {}),
  defaultNS: "app",
  interpolation: { escapeValue: false },
  returnNull: false,
});

export function setLanguage(language: Language) {
  if (i18next.language !== language) i18next.changeLanguage(language);
  document.documentElement.lang = language;
}

export default i18next;
