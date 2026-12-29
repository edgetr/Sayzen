import { lazy, Suspense, useEffect, useLayoutEffect, useRef, useState } from "react";
import { invoke, listen } from "@/lib/bridge";
import { whenIdle } from "@/lib/preload";
import { useSettings } from "@/lib/settings";
import { prefetchNative, useNative } from "@/lib/useNative";
import { LoadError, Spinner } from "@/ui";
import { hasOpenDialog } from "@/ui/Dialog";
import { numberedScreens, parseLocation, useNavigation, type Screen } from "./navigation";
import { pages, preloadScreen } from "./pages";
import { Palette } from "./Palette";
import { Sidebar } from "./Sidebar";
import { StorageNotice, type StorageProblem } from "./StorageNotice";
import type { StepId } from "@/screens/onboarding";

const Onboarding = lazy(() => import("@/screens/onboarding"));

/** `storage_problems`: saved data that couldn't be read at launch (absent from engines that don't say). */
export type Profile = { first_name: string; last_name: string; has_completed_onboarding: boolean; storage_problems?: StorageProblem[] };

function Loading() {
  return <div className="flex h-full items-center justify-center text-muted"><Spinner size={20} /></div>;
}

export function App() {
  const { screen, go } = useNavigation();
  const main = useRef<HTMLElement>(null);
  // The screens share one scroller. Detail and Back within a screen manage their own position.
  useLayoutEffect(() => { main.current?.scrollTo(0, 0); }, [screen]);
  const { data: profile, error: profileError, reload } = useNative<Profile>("get_profile", {}, ["profile-changed"]);
  const { answered: settingsAnswered } = useSettings();

  // The engine can ask for a screen (the tray menu's Settings item, a notification's "Open Settings"…). During
  // onboarding there are no screens yet, so the request goes to the onboarding step that fixes the same thing.
  const onboarding = profile ? !profile.has_completed_onboarding : false;
  const onboardingRef = useRef(onboarding);
  onboardingRef.current = onboarding;
  const [onboardingStep, setOnboardingStep] = useState<{ step: StepId; at: number } | null>(null);
  useEffect(() => {
    const open = () => invoke<string | null>("take_open_screen").then(value => {
      const location = parseLocation(value);
      if (!location) return;
      if (onboardingRef.current) {
        const step = onboardingStepFor(location.screen, location.section);
        if (step) setOnboardingStep({ step, at: Date.now() });
        return;
      }
      // The Mac View menu can send the same shortcut through the engine. Keep unfinished
      // sheets open for plain navigation, while still honoring links to specific items.
      if (!location.section && hasOpenDialog()) return;
      go(location.screen, location.section);
    }, () => {});
    open();
    return listen("open-screen-requested", open);
  }, [go]);

  // Dictation while this window is in front lands in the focused field, as it would in any other app.
  useEffect(() => listen<{ text?: string }>("dictation-text", payload => {
    const text = payload?.text;
    if (text && !typeIntoFocusedField(text)) invoke("dictation_unplaced", { text, secret: document.activeElement instanceof HTMLInputElement && document.activeElement.type === "password" }).catch(() => {});
  }), []);

  const ready = !!profile?.has_completed_onboarding;
  // Leaving setup or retrying startup replaces the entire window. The selected sidebar item is present
  // even if the destination page still has to load.
  const enteringApp = useRef(false);
  useEffect(() => {
    if (enteringApp.current && ready && settingsAnswered && document.activeElement === document.body) {
      document.querySelector<HTMLElement>('nav [aria-current="page"]')?.focus();
    }
    if (ready && settingsAnswered) enteringApp.current = false;
    else if (onboarding) enteringApp.current = true;
  }, [onboarding, ready, settingsAnswered]);

  // ⌘1 to ⌘9 open the sidebar's numbered screens and ⌘, opens Settings (Ctrl on Windows). Handled here, in the page,
  // so both engines have them without a menu of their own.
  useEffect(() => {
    if (!ready) return;
    const keyDown = (event: KeyboardEvent) => {
      if (!(event.metaKey || event.ctrlKey) || event.altKey || event.shiftKey || event.repeat) return;
      const target = event.key === "," ? "settings" : /^[1-9]$/.test(event.key) ? numberedScreens[Number(event.key) - 1] : undefined;
      if (!target) return;
      event.preventDefault();
      if (hasOpenDialog()) return;
      preloadScreen(target);
      go(target);
    };
    window.addEventListener("keydown", keyDown);
    return () => window.removeEventListener("keydown", keyDown);
  }, [ready, go]);
  // Screens' code is fetched on the way to them (pages.ts), not all at launch. The slower screens' first answers are
  // asked for once launch has settled.
  useEffect(() => {
    if (!ready) return;
    let cancel = () => {};
    const timer = window.setTimeout(() => { cancel = whenIdle(prefetchScreenData, 4000); }, 2500);
    return () => { window.clearTimeout(timer); cancel(); };
  }, [ready]);

  // Without the profile nothing can be shown: say so, with a way to ask again, rather than spin.
  if (!profile && profileError) return <div className="mx-auto flex h-full max-w-[520px] items-center px-8"><div className="w-full">
    <LoadError error={profileError} onRetry={() => { enteringApp.current = true; reload(); }} />
  </div></div>;
  // The window waits for the settings too, so switches and choices first draw as they are set instead of moving there.
  if (!profile || !settingsAnswered) return <Loading />;
  if (!profile.has_completed_onboarding) {
    return <Suspense fallback={<Loading />}><Onboarding onDone={reload} jump={onboardingStep} /></Suspense>;
  }
  const Page = pages[screen];
  return (
    <div className="relative flex h-full">
      <Sidebar />
      <main ref={main} className="relative min-w-0 flex-1 overflow-y-auto bg-page [scrollbar-gutter:stable]">
        <div className="sz-topbar sticky top-0 z-10 h-[44px]" data-drag />
        {/* The boundary sits outside the keyed page: navigation runs in a transition, so a page whose code is still
            on its way keeps the current one on screen instead of showing a spinner. */}
        <Suspense fallback={<Loading />}>
          <div className="sz-enter mx-auto w-full max-w-[1040px] px-8 pb-12" key={screen} data-screen={screen}>
            {!!profile.storage_problems?.length && <StorageNotice problems={profile.storage_problems} onFixed={reload} />}
            <Page />
          </div>
        </Suspense>
      </main>
      <Palette />
    </div>
  );
}

/** What the slower screens show first (Formatting's apps and their icons, Agents, the AI settings), fetched while the
 *  window is idle, so a first visit opens complete instead of filling in. Agent tasks are not here: the sidebar's
 *  state already asks for them at launch. */
function prefetchScreenData() {
  void prefetchNative<{ icon_url?: string | null }[]>("get_formatting_apps").then(apps => apps?.forEach(app => { if (app.icon_url) new Image().src = app.icon_url; }));
  for (const command of ["get_formatting_rules", "get_agents", "sayzen_get_provider_settings", "sayzen_get_whisper_models"]) void prefetchNative(command);
}

/** Types text at the caret of the focused text field, as a paste would, so the field's own change handling runs. */
function typeIntoFocusedField(text: string): boolean {
  const element = document.activeElement as HTMLElement | null;
  const editable = element instanceof HTMLTextAreaElement
    || (element instanceof HTMLInputElement && ["text", "search", "email", "url", ""].includes(element.type))
    || !!element?.isContentEditable;
  if (!element || !editable || (element as HTMLInputElement).readOnly || (element as HTMLInputElement).disabled) return false;
  return document.execCommand("insertText", false, text);
}

/** The onboarding step that covers what a Settings screen would: the microphone, the speech model, permissions. */
function onboardingStepFor(screen: Screen, section?: string): StepId | null {
  if (screen !== "settings") return null;
  if (section === "dictation") return "microphone";
  if (section === "ai") return "model";
  if (section === "privacy") return "permissions";
  return null;
}
