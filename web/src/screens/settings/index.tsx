import { Suspense, type CSSProperties } from "react";
import { useNavigation } from "@/app/navigation";
import { preloadable } from "@/lib/preload";
import { useSettings } from "@/lib/settings";
import { useBindingKeys } from "@/lib/useBindingKeys";
import { PageHeader, cx } from "@/ui";
import { SectionLoading, useT } from "./parts";

// Each section is its own page inside Settings; the engine can open one directly, e.g. "settings/ai".
// A section's code is fetched when the pointer or focus reaches its name in the list, not all twelve up front.
const sections = {
  general: preloadable(() => import("./General")),
  appearance: preloadable(() => import("./Appearance")),
  dictation: preloadable(() => import("./Dictation")),
  ai: preloadable(() => import("./Providers")),
  assistant: preloadable(() => import("./Assistant")),
  meetings: preloadable(() => import("./Meetings")),
  annotate: preloadable(() => import("./Annotate")),
  connections: preloadable(() => import("./Connections")),
  account: preloadable(() => import("./Account")),
  agents: preloadable(() => import("./Agents")),
  privacy: preloadable(() => import("./Privacy")),
  about: preloadable(() => import("./About")),
};
type SectionId = keyof typeof sections;
const order = Object.keys(sections) as SectionId[];
/** Other names the engine or older links use for a section. */
const aliases: Record<string, SectionId> = {
  preferences: "general", theme: "appearance", accent: "appearance", transcription: "dictation", hotkeys: "dictation",
  microphone: "dictation", conversation: "assistant", meeting: "meetings", calls: "meetings", annotation: "annotate", annotations: "annotate", "hey-sayzen": "assistant", connectors: "connections", integrations: "connections", providers: "ai", provider: "ai", models: "ai", whisper: "dictation", speech: "dictation", parakeet: "dictation", data: "privacy", history: "privacy", profile: "account", sharing: "account",
};

function resolveSection(value: string | undefined): SectionId {
  if (value && Object.hasOwn(sections, value)) return value as SectionId;
  return (value && Object.hasOwn(aliases, value) && aliases[value]) || "general";
}

export default function Settings() {
  const { t } = useT();
  const { section, go } = useNavigation();
  const current = resolveSection(section);
  const Page = sections[current];
  return (
    <>
      {/* The section's name is the page's headline, where every screen's headline sits; "Settings" is its label. */}
      <PageHeader label={t("title")} title={t(`nav.${current}`)} />
      <Lede section={current} />
      {/* The section list stays put on the left while the section's own page scrolls. Its first name sits on the
          line of the first group's title. */}
      <div className="grid grid-cols-[160px_minmax(0,1fr)] gap-8">
        <nav aria-label={t("sections_label")} className="sticky top-[52px] -mt-1 -ml-2.5 flex flex-col gap-px self-start">
          {order.map(id => {
            const warm = () => { sections[id].preload().catch(() => {}); };
            return (
              <button
                key={id}
                type="button"
                onClick={() => go("settings", id)}
                onPointerEnter={warm}
                onFocus={warm}
                aria-current={id === current ? "page" : undefined}
                className={cx(
                  "flex h-8 items-center rounded-[8px] px-2.5 text-left text-[13.5px] font-medium transition-colors duration-150",
                  id === current ? "bg-tint-strong text-ink" : "text-ink-2 hover:bg-tint hover:text-ink",
                )}
              >
                {t(`nav.${id}`)}
              </button>
            );
          })}
        </nav>
        <Suspense fallback={<SectionLoading />}>
          <div key={current} className="sz-enter min-w-0" style={{ "--sz-enter-time": "220ms" } as CSSProperties}>
            <Page />
          </div>
        </Suspense>
      </div>
    </>
  );
}

/** A section's line of context under the headline. The shell draws it with the headline, so it is there from the
 *  first paint and the list and the section under it don't move down when the section's page arrives. A section
 *  without one starts right under the headline. */
const ledes: Partial<Record<SectionId, string>> = {
  meetings: "meetings.description",
  annotate: "annotate.description",
  connections: "connections.intro",
  account: "account.description",
};

function Lede({ section }: { section: SectionId }) {
  const { t } = useT();
  const { settings } = useSettings();
  // The assistant's line names its hands-free key (Settings › Dictation), or says to choose one.
  const binding = section === "assistant" ? settings?.hotkeys?.persistent_command : undefined;
  const keys = useBindingKeys(binding);
  const text = section === "assistant"
    ? (binding ? t("assistant.description", { keys: keys.join(" ") }) : t("assistant.description_no_key"))
    : ledes[section] && t(ledes[section]);
  return text ? <p className="-mt-4 max-w-[60ch] pb-8 text-[14px] text-muted">{text}</p> : null;
}
