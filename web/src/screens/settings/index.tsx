import { useEffect, useLayoutEffect, useRef, type CSSProperties } from "react";
import { useNavigation } from "@/app/navigation";
import { preloadable } from "@/lib/preload";
import { useRemembered } from "@/lib/remember";
import { PageHeader, cx } from "@/ui";
import { useT } from "./parts";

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

function resolveSection(value: string | undefined): SectionId | undefined {
  if (value && Object.hasOwn(sections, value)) return value as SectionId;
  return value && Object.hasOwn(aliases, value) ? aliases[value] : undefined;
}

export default function Settings() {
  const { t } = useT();
  const { section, go } = useNavigation();
  // Without a section named, Settings opens on the one it was left on.
  const [last, setLast] = useRemembered<SectionId>("settings", "general", order);
  const current = resolveSection(section) ?? last;
  useEffect(() => setLast(current), [current, setLast]);
  const Page = sections[current];
  const navigation = useRef<HTMLElement>(null);
  // A shortcut from Home or another long section should land on this section's first controls.
  useLayoutEffect(() => { navigation.current?.closest("main")?.scrollTo({ top: 0 }); }, [current]);
  return (
    <>
      {/* The section's name is the page's headline, where every screen's headline sits. */}
      <PageHeader title={t(`nav.${current}`)} />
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
        {/* No boundary of its own: a section whose code is still on its way keeps what is on screen (App.tsx). A
            spinner here would stay for React's 300 ms minimum on the first visit, long after the code arrived. */}
        <div key={current} className="sz-enter min-w-0" style={{ "--sz-enter-time": "220ms" } as CSSProperties}>
          <Page />
        </div>
      </div>
    </>
  );
}
