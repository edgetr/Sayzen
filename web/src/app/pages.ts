import { preloadable, type Preloadable } from "@/lib/preload";
import type { Screen } from "./navigation";

// Each screen lives in screens/<name>/index.tsx. Home is fetched straight away; the others when the pointer or focus
// reaches their row in the sidebar (or the palette), so launch only loads what it shows.
export const pages: Record<Screen, Preloadable> = {
  home: preloadable(() => import("@/screens/home")),
  notes: preloadable(() => import("@/screens/notes")),
  dictionary: preloadable(() => import("@/screens/dictionary")),
  snippets: preloadable(() => import("@/screens/snippets")),
  formatting: preloadable(() => import("@/screens/formatting")),
  commands: preloadable(() => import("@/screens/commands")),
  agents: preloadable(() => import("@/screens/agents")),
  history: preloadable(() => import("@/screens/history")),
  insights: preloadable(() => import("@/screens/insights")),
  settings: preloadable(() => import("@/screens/settings")),
};
void pages.home.preload().catch(() => {});

/** Fetches a screen's code ahead of a visit. A failure is left for the visit itself to show. */
export function preloadScreen(screen: Screen) {
  void pages[screen].preload().catch(() => {});
}
