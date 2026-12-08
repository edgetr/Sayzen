import { createContext, startTransition, useCallback, useContext, useMemo, useState, type ReactNode } from "react";

export const screens = ["home", "notes", "dictionary", "snippets", "formatting", "commands", "agents", "history", "insights", "settings"] as const;
export type Screen = (typeof screens)[number];

/** The sidebar's order: where work happens, how Sayzen is taught, what happened. Settings sits apart at its foot.
 *  The screens here, in this order, are ⌘1 to ⌘9; Settings is ⌘, as everywhere on a Mac. The Mac's View menu lists
 *  the same screens with the same numbers (SayzenApp.swift): keep the two in the same order. */
export const navGroups: readonly (readonly Screen[])[] = [
  ["home", "notes", "agents"],
  ["dictionary", "snippets", "formatting", "commands"],
  ["history", "insights"],
];
export const numberedScreens: readonly Screen[] = navGroups.flat();

/** Where the main window is: a screen and, for screens with sections (Settings, Commands), which section. */
export type Location = { screen: Screen; section?: string };
type Navigation = Location & { go: (screen: Screen, section?: string) => void };

const NavigationContext = createContext<Navigation>({ screen: "home", go: () => {} });

export function NavigationProvider({ children }: { children: ReactNode }) {
  const [location, setLocation] = useState<Location>({ screen: "home" });
  // A transition: if the next page's code is not here yet, the current page stays up until it is.
  const go = useCallback((screen: Screen, section?: string) => startTransition(() => setLocation({ screen, section })), []);
  const value = useMemo(() => ({ ...location, go }), [location, go]);
  return <NavigationContext.Provider value={value}>{children}</NavigationContext.Provider>;
}

export const useNavigation = () => useContext(NavigationContext);

/** Turns an engine screen request such as "settings/ai" into a location. */
export function parseLocation(value: string | null | undefined): Location | null {
  if (!value) return null;
  const [screen, section] = value.split("/");
  return (screens as readonly string[]).includes(screen) ? { screen: screen as Screen, section } : null;
}
