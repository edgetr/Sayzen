import { Suspense, useLayoutEffect, useRef, useState, type CSSProperties } from "react";
import { useNavigation } from "@/app/navigation";
import { preloadable } from "@/lib/preload";
import { useFnKeyUsage } from "@/lib/dictationShortcut";
import { useProviderSettings } from "./useProviderSettings";
import { useSettings } from "@/lib/settings";
import { useBindingKeys } from "@/lib/useBindingKeys";
import { Button, PageHeader, cx } from "@/ui";
import { CaptureDialog } from "./Hotkeys";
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
  const navigation = useRef<HTMLElement>(null);
  // A shortcut from Home or another long section should land on this section's first controls.
  useLayoutEffect(() => { navigation.current?.closest("main")?.scrollTo({ top: 0 }); }, [current]);
  return (
    <>
      {/* The section's name is the page's headline, where every screen's headline sits; "Settings" is its label. */}
      <PageHeader label={t("title")} title={t(`nav.${current}`)} />
      <Lede key={current} section={current} />
      {/* The section list stays put on the left while the section's own page scrolls. Its first name sits on the
          line of the first group's title. */}
      <div className="grid grid-cols-[160px_minmax(0,1fr)] gap-8">
        <nav ref={navigation} aria-label={t("sections_label")} className="sticky top-[52px] -mt-1 -ml-2.5 flex flex-col gap-px self-start">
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
  if (section === "assistant") return <AssistantLede />;
  const key = ledes[section];
  return key ? <div className="-mt-4 pb-8 text-[14px] text-muted"><p className="max-w-[60ch]">{t(key)}</p></div> : null;
}

function AssistantLede() {
  const { t } = useT();
  const { settings } = useSettings();
  const { usage } = useFnKeyUsage();
  const { data: provider } = useProviderSettings();
  const selected = provider?.assistant_orchestrator_provider ?? provider?.llm_provider;
  const hasKey = provider && selected && provider[`has_${selected}_key`];
  const [editing, setEditing] = useState(false);
  const binding = settings?.hotkeys?.persistent_command;
  const keys = useBindingKeys(binding);
  const text = !hasKey ? t("assistant.description_setup")
    : !binding || !keys.length || usage?.persistent_command_ready === false ? t("assistant.description_no_key")
    : t(binding.activation === "double_tap_toggle" ? "assistant.description" : "assistant.description_press", { keys: keys.join(" ") });
  return (
    <div className="-mt-4 flex flex-wrap items-center gap-2 pb-8 text-[14px] text-muted">
      <p className="max-w-[60ch]">{text}</p>
      {settings && !binding &&
        <Button size="sm" onClick={() => setEditing(true)}>{t("assistant.set_key")}</Button>}
      {editing && <CaptureDialog slot="persistent_command" onClose={() => setEditing(false)} />}
    </div>
  );
}
