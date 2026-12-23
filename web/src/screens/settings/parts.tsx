import { useCallback, useState, type KeyboardEvent, type ReactNode } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage } from "@/lib/bridge";
import { useSettings, type Settings } from "@/lib/settings";
import { Chip, SelectionIndicator, SettingRow, Spinner, Toggle, cx, useToast } from "@/ui";

export const useT = () => useTranslation("settings");

/** Runs an engine call and reports a failure as a toast. Returns undefined when it failed. */
export function useRun() {
  const notify = useToast();
  const { t } = useT();
  return useCallback(async <T,>(work: () => Promise<T>): Promise<T | undefined> => {
    try { return await work(); }
    catch (error) { notify({ tone: "danger", title: t("errors.failed"), description: errorMessage(error) }); return undefined; }
  }, [notify, t]);
}

/** Tracks one running action at a time, for a button's loading state. */
export function useBusy() {
  const [busy, setBusy] = useState<string | null>(null);
  const during = useCallback(async <T,>(key: string, work: () => Promise<T>) => {
    setBusy(key);
    try { return await work(); } finally { setBusy(current => (current === key ? null : current)); }
  }, []);
  return [busy, during] as const;
}

type BooleanKey = "copy_to_clipboard" | "mute_background" | "live_words" | "interaction_sounds" | "launch_at_login" | "show_in_topbar" | "show_in_dock" | "beta_features_enabled" | "save_history" | "commands_see_screen" | "learn_corrections" | "approve_everything" | "agent_worktrees" | "keep_awake" | "speak_replies" | "notes_agent_access" | "meetings_enabled" | "meetings_keep_audio" | "annotate_enabled";

/** A switch bound to one of the engine's boolean preferences; `action` is a button that belongs to it. */
export function PreferenceRow({ name, title, hint, description, action }: { name: BooleanKey; title: string; hint?: string; description?: ReactNode; action?: ReactNode }) {
  const { settings, update } = useSettings();
  const run = useRun();
  const value = Boolean(settings?.[name as keyof Settings]);
  return (
    <SettingRow
      title={title}
      hint={hint}
      description={description}
      control={<>{action}<Toggle label={title} checked={value} disabled={!settings} onChange={enabled => run(() => update({ type: "set_boolean_preference", key: name, enabled }))} /></>}
    />
  );
}

/** Arrow keys move the choice within a radio group, as assistive technology expects; focus follows it. */
export function radioKeys<T>(event: KeyboardEvent<HTMLElement>, values: readonly T[], current: T | undefined, onChange: (value: T) => void) {
  const step = event.key === "ArrowRight" || event.key === "ArrowDown" ? 1 : event.key === "ArrowLeft" || event.key === "ArrowUp" ? -1 : 0;
  if (!step) return;
  event.preventDefault();
  const index = (Math.max(0, values.indexOf(current as T)) + step + values.length) % values.length;
  onChange(values[index]);
  event.currentTarget.querySelectorAll<HTMLElement>('[role="radio"]')[index]?.focus();
}

/** A small set of mutually exclusive choices, drawn like the kit's Tabs but announced as radio buttons. */
export function Choice<T extends string>({ value, onChange, options, label }: {
  value: T | undefined; onChange: (value: T) => void; options: { value: T; label: ReactNode }[]; label: string;
}) {
  return (
    <div role="radiogroup" aria-label={label} className="relative inline-flex rounded-[8px] bg-track p-0.5"
      onKeyDown={event => radioKeys(event, options.map(option => option.value), value, onChange)}>
      <SelectionIndicator selected={value} className="rounded-[6px] bg-raised shadow-[0_1px_2px_rgb(0_0_0/8%),0_0_0_0.5px_var(--color-line)]" />
      {options.map((option, index) => (
        <button
          key={option.value}
          type="button"
          role="radio"
          aria-checked={option.value === value}
          data-selected={option.value === value || undefined}
          tabIndex={option.value === value || (index === 0 && !options.some(item => item.value === value)) ? 0 : -1}
          onClick={() => onChange(option.value)}
          className={cx(
            "relative h-7 rounded-[6px] px-3 text-[13px] font-medium whitespace-nowrap transition-colors duration-150",
            option.value === value ? "text-ink" : "text-muted hover:text-ink",
          )}
        >
          {option.label}
        </button>
      ))}
    </div>
  );
}

/** A status in words, as a small label. */
export function Status({ tone, children }: { tone: "success" | "warning" | "danger" | "plain" | "accent"; children: ReactNode }) {
  return <Chip tone={tone}>{children}</Chip>;
}

/** A section on its way: its code (the shell's fallback) or the answers its layout depends on. */
export function SectionLoading() {
  return <div className="flex h-40 items-center justify-center text-muted"><Spinner size={18} /></div>;
}

/** A file system path, shown in mono and selectable. */
export function Path({ children }: { children: ReactNode }) {
  return <code data-selectable className="block truncate font-mono text-[12px] text-ink-2" title={typeof children === "string" ? children : undefined}>{children}</code>;
}
