import { createContext, useCallback, useContext, useEffect, useMemo, useState, type ReactNode } from "react";
import type { AgentId } from "./agents";
import { invoke } from "./bridge";
import { resolveLanguage, setLanguage } from "./i18n";
import { nameBindingKeys } from "./useBindingKeys";
import { useNative } from "./useNative";

export type Appearance = "dark" | "light" | "auto";
export const accents = ["graphite", "ultramarine", "clay", "iris", "rose"] as const;
export type Accent = (typeof accents)[number];
export type HotkeyBinding = {
  activation: "hold" | "press" | "double_tap_hold" | "double_tap_toggle";
  primary_is_modifier: boolean;
  primary_keycode: number;
  required_device_flags: number;
  required_flags: number;
  [key: string]: unknown;
};
export type FinishRule = "pr" | "push" | "main" | "local";
export type HotkeySlot = "push_to_talk" | "persistent" | "command" | "persistent_command" | "paste_last" | "annotate";
/** The engine's interface settings (Swift: AppBackend `settings`). */
export type Settings = {
  appearance: Appearance;
  accent: Accent;
  ui_language: string | null;
  selected_languages: string[];
  /** "system" follows the Mac's input (System Settings › Sound › Input); "static" is the microphone the person picked. */
  microphone_mode: "system" | "static";
  preferred_microphone_reference: string | null;
  preferred_microphone_name: string | null;
  /** Lists virtual inputs among the microphones to pick from. */
  show_virtual_microphones: boolean;
  floating_controls_vertical_offset: number;
  copy_to_clipboard: boolean;
  mute_background: boolean;
  live_words: boolean;
  interaction_sounds: boolean;
  launch_at_login: boolean;
  show_in_dock: boolean;
  show_in_topbar: boolean;
  beta_features_enabled: boolean;
  /** Whether transcripts and answers are kept in History. */
  save_history: boolean;
  /** Whether the names of the projects on this Mac join the Dictionary. */
  dictionary_from_projects: boolean;
  /** Whether a spoken command sends a picture of the screen with the question. Needs Screen Recording. */
  commands_see_screen: boolean;
  /** Whether a word the person corrects in dictated text is added to the Dictionary. */
  learn_corrections: boolean;
  /** Sayzen and the agents act without asking, except force-pushes, pushes to the main branch and deletes outside a task. */
  approve_everything: boolean;
  /** An agent task in a git project works on its own branch, in its own worktree. */
  agent_worktrees: boolean;
  /** The Mac doesn't sleep when idle while agents work. */
  keep_awake: boolean;
  /** Coding agents may search and read notes through `Sayzen mcp` while Sayzen is open (off by default). */
  notes_agent_access?: boolean;
  /** Meetings: calls are recognised and offered (on by default); recording waits for the person's choice. */
  meetings_enabled?: boolean;
  /** A meeting's audio is kept, sealed, with its note (off by default). */
  meetings_keep_audio?: boolean;
  /** Annotate: its shortcut and the menu start a recording of the screen (on by default; nothing records until then). */
  annotate_enabled?: boolean;
  /** The longest annotation, in seconds. */
  annotate_max_seconds?: 60 | 120 | 180 | 300;
  /** Per meeting service: "always" or "never"; absent is "ask". */
  meeting_apps?: Record<string, "always" | "never">;
  /** The agent that runs when none is named; null is the first one connected. */
  default_agent: AgentId | null;
  /** What happens to a finished task's work, by default and per repository (GitWorkspace.FinishRule). */
  agent_finish_default: FinishRule;
  agent_finish_rules: Record<string, FinishRule>;
  /** Quiet that ends a hands-free conversation. */
  assistant_silence_minutes: 1 | 2 | 5 | 10;
  /** When "Hey Sayzen" starts a conversation. */
  wake_word: "off" | "agents" | "always";
  pulse_minutes: 0 | 15 | 30 | 60 | 120 | 240;
  /** What runs the pulse and schedules: Sayzen, or a connected Claude Code or Codex. */
  pulse_runner?: "sayzen" | "claude" | "codex";
  speak_replies: boolean;
  /** Days recordings are kept; 0 is forever, -1 is not at all. */
  recording_retention_days: -1 | 0 | 7 | 30;
  hotkeys: Partial<Record<HotkeySlot, HotkeyBinding | null>> & { enter_to_paste?: boolean };
};
/** One settings change, as accepted by the engine's `update_settings_intent`. */
export type SettingsIntent =
  | { type: "set_ui_language"; language: string | null }
  | { type: "set_appearance"; appearance: Appearance }
  | { type: "set_accent"; accent: Accent }
  | { type: "set_selected_languages"; languages: string[] }
  | { type: "select_system_microphone" }
  | { type: "select_static_microphone"; reference: string }
  | { type: "set_show_virtual_microphones"; enabled: boolean }
  | { type: "set_floating_controls_vertical_offset"; offset: number }
  | { type: "set_boolean_preference"; key: "copy_to_clipboard" | "mute_background" | "live_words" | "interaction_sounds" | "launch_at_login" | "show_in_topbar" | "show_in_dock" | "beta_features_enabled" | "save_history" | "dictionary_from_projects" | "commands_see_screen" | "learn_corrections" | "approve_everything" | "agent_worktrees" | "keep_awake" | "speak_replies" | "notes_agent_access" | "meetings_enabled" | "meetings_keep_audio" | "annotate_enabled"; enabled: boolean }
  | { type: "set_annotate_length"; seconds: 60 | 120 | 180 | 300 }
  | { type: "set_meeting_policy"; service: string; policy: "ask" | "always" | "never" }
  | { type: "set_pulse_minutes"; minutes: number }
  | { type: "set_pulse_runner"; runner: "sayzen" | "claude" | "codex" }
  | { type: "set_default_agent"; agent: AgentId | null }
  | { type: "set_agent_finish_rule"; rule: FinishRule; repository?: string }
  | { type: "clear_agent_finish_rule"; repository: string }
  | { type: "set_assistant_silence_minutes"; minutes: number }
  | { type: "set_wake_word"; mode: "off" | "agents" | "always" }
  | { type: "set_recording_retention"; days: number }
  | { type: "set_hotkey"; slot: HotkeySlot; binding: HotkeyBinding | null }
  | { type: "reassign_hotkey"; from: HotkeySlot; to: HotkeySlot; binding: HotkeyBinding; from_binding?: HotkeyBinding }
  | { type: "set_enter_to_paste"; enabled: boolean };

/** `answered`: the engine has answered (or failed to), so the window can draw with the person's settings instead of
 *  drawing defaults and then changing them. */
type SettingsState = { settings?: Settings; answered: boolean; update: (intent: SettingsIntent) => Promise<Settings>; reload: () => void };
const SettingsContext = createContext<SettingsState>({ answered: false, update: () => Promise.reject(new Error("No settings")), reload: () => {} });

function applyAccent(accent: Accent | undefined) {
  const value = accent && (accents as readonly string[]).includes(accent) ? accent : "graphite";
  document.documentElement.dataset.accent = value;
  try { localStorage.setItem("sayzen:accent", value); } catch { /* private mode */ }
}

function applyAppearance(appearance: Appearance) {
  const dark = appearance === "dark" || (appearance === "auto" && matchMedia("(prefers-color-scheme: dark)").matches);
  const theme = dark ? "dark" : "light";
  document.documentElement.dataset.theme = theme;
  // Remembered so the next launch paints the right theme before the engine answers.
  try { localStorage.setItem("sayzen:theme", theme); } catch { /* private mode */ }
  // "System" leaves the window following the Mac (null); pinning it to today's theme would stop this page from ever
  // seeing the system change.
  invoke("window_set_theme", { theme: appearance === "auto" ? null : theme }).catch(() => {});
}

/** Tells the window the paper colour this page paints, so the next launch opens on it instead of a flash of another
 * colour before the page loads. Read after the styles apply, as sRGB bytes. The body itself is see-through where
 * native glass sits behind the sidebar, so the colour is read from a probe painted with the paper token. */
function reportPaper() {
  requestAnimationFrame(() => {
    const context = document.createElement("canvas").getContext("2d");
    if (!context) return;
    const probe = document.createElement("div");
    probe.style.cssText = "position:absolute;width:0;height:0;background:var(--sz-page)";
    document.body.append(probe);
    context.fillStyle = getComputedStyle(probe).backgroundColor;
    probe.remove();
    context.fillRect(0, 0, 1, 1);
    const [r, g, b] = context.getImageData(0, 0, 1, 1).data;
    invoke("window_set_background", { theme: document.documentElement.dataset.theme, rgb: [r, g, b] }).catch(() => {});
  });
}

export function SettingsProvider({ children }: { children: ReactNode }) {
  const { data: settings, error, reload, setData } = useNative<Settings>("get_settings", {}, ["settings-changed"]);

  // Only a change of look tells the window its theme and paper again: any other setting (a toggle, a shortcut) used
  // to, because this ran for every new settings object.
  const loaded = !!settings, appearance = settings?.appearance, accent = settings?.accent, language = settings?.ui_language;
  useEffect(() => {
    if (!appearance) return;
    applyAppearance(appearance);
    applyAccent(accent);
    reportPaper();
    if (appearance !== "auto") return;
    const media = matchMedia("(prefers-color-scheme: dark)");
    const follow = () => { applyAppearance("auto"); reportPaper(); };
    media.addEventListener("change", follow);
    return () => media.removeEventListener("change", follow);
  }, [appearance, accent]);
  useEffect(() => { if (loaded) setLanguage(resolveLanguage(language)); }, [loaded, language]);

  // The person's keys are named before the window first draws (it waits for `answered`), so a screen that shows a
  // key ("Hold Fn to dictate") draws it at once instead of drawing "no key" and then the key.
  const [keysNamed, setKeysNamed] = useState(false);
  useEffect(() => {
    if (!settings) return;
    const bindings = Object.values(settings.hotkeys ?? {}).filter((binding): binding is HotkeyBinding => !!binding && typeof binding === "object");
    void Promise.allSettled(bindings.map(nameBindingKeys)).then(() => setKeysNamed(true));
  }, [loaded]); // eslint-disable-line react-hooks/exhaustive-deps

  const update = useCallback(async (intent: SettingsIntent) => {
    const next = await invoke<Settings>("update_settings_intent", { intent });
    setData(next);
    return next;
  }, [setData]);

  const answered = (settings !== undefined && keysNamed) || !!error;
  const value = useMemo(() => ({ settings, answered, update, reload }), [settings, answered, update, reload]);
  return <SettingsContext.Provider value={value}>{children}</SettingsContext.Provider>;
}

export const useSettings = () => useContext(SettingsContext);
