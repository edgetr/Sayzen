import { useCallback, useState } from "react";
import { invoke, platform } from "@/lib/bridge";
import { useSettings } from "@/lib/settings";
import { useAnswered, useNative } from "@/lib/useNative";
import { Button, Section, Select, SettingRow } from "@/ui";
import { PreferenceRow, SectionLoading, useRun, useT } from "./parts";
import { AssistantModels } from "./AssistantModels";
import { ComputerUse } from "./ComputerUse";
import { CaptureDialog, HotkeyRow } from "./Hotkeys";

export const PULSE_CHOICES = [0, 15, 30, 60, 120, 240] as const;
type Runner = "sayzen" | "claude" | "codex";
/** Swift: AgentRuntime.snapshot(), only what deciding a runner needs. */
type AgentRow = { id: string; status: string; connected?: boolean; config?: { connected?: boolean; enabled?: boolean } };

/** The words for a pulse interval: Off, Every 15 minutes, Every hour, Every 2 hours. */
export function pulseLabel(minutes: number, t: (key: string, values?: Record<string, unknown>) => string) {
  if (!minutes) return t("assistant.pulse_off");
  return minutes % 60 === 0 ? t("assistant.pulse_every_hours", { count: minutes / 60 }) : t("assistant.pulse_every", { count: minutes });
}

/** The hands-free assistant: how a conversation starts and ends, how much it does without asking, and what it does
 *  on its own. */
function AssistantSection() {
  const { t } = useT();
  const run = useRun();
  const { settings, update } = useSettings();
  const [editing, setEditing] = useState(false);
  const closeEditing = useCallback(() => setEditing(false), []);
  const silence = settings?.assistant_silence_minutes ?? 2;
  const wake = settings?.wake_word ?? "agents";
  const pulse = settings?.pulse_minutes ?? 60;
  // A developer's connected Claude Code or Codex can run the pulse and schedules; everyone else never sees the choice.
  const { data: agents } = useNative<AgentRow[]>("get_agents", {}, ["agents-changed"]);
  const runners = (agents ?? []).filter(agent => (agent.id === "claude" || agent.id === "codex") && agent.status === "ready"
    && (agent.connected ?? agent.config?.connected) && agent.config?.enabled !== false).map(agent => agent.id as Runner);
  const runner: Runner = settings?.pulse_runner ?? "sayzen";
  const runnerChoices: Runner[] = ["sayzen", ...(["claude", "codex"] as const).filter(id => runners.includes(id) || id === runner)];
  return (
    <>
      {platform() === "macos" && <ComputerUse />}
      <AssistantModels />
      <Section title={t("assistant.conversation")}>
        <HotkeyRow slot="persistent_command" title={t("assistant.shortcut")} onChange={() => setEditing(true)} />
        {editing && <CaptureDialog slot="persistent_command" onClose={closeEditing} />}
        <SettingRow
          title={t("assistant.silence")}
          control={<Select aria-label={t("assistant.silence")} className="!w-[164px]" value={String(silence)} disabled={!settings}
            onChange={event => run(() => update({ type: "set_assistant_silence_minutes", minutes: Number(event.target.value) }))}
            options={[1, 2, 5, 10].map(minutes => ({ value: String(minutes), label: t("assistant.minutes", { count: minutes }) }))} />}
        />
        <SettingRow
          title={t("assistant.wake")}
          description={wake === "off" ? undefined : t(`assistant.wake_note.${wake}`)}
          control={<Select aria-label={t("assistant.wake")} className="!w-[220px]" value={wake} disabled={!settings}
            onChange={event => run(() => update({ type: "set_wake_word", mode: event.target.value as "off" | "agents" | "always" }))}
            options={(["off", "agents", "always"] as const).map(mode => ({ value: mode, label: t(`assistant.wake_mode.${mode}`) }))} />}
        />
      </Section>
      <Section title={t("assistant.own")}>
        <SettingRow
          title={t("assistant.pulse")}
          hint={t("assistant.pulse_note")}
          control={<Select aria-label={t("assistant.pulse")} className="!w-[180px]" value={String(pulse)} disabled={!settings}
            onChange={event => run(() => update({ type: "set_pulse_minutes", minutes: Number(event.target.value) }))}
            options={PULSE_CHOICES.map(minutes => ({ value: String(minutes), label: pulseLabel(minutes, t) }))} />}
        />
        {runnerChoices.length > 1 && (
          <SettingRow
            title={t("assistant.runner")}
            description={runner !== "sayzen" && !runners.includes(runner) ? t("assistant.runner_missing", { agent: t(`assistant.runners.${runner}`) }) : undefined}
            hint={t("assistant.runner_note")}
            control={<Select aria-label={t("assistant.runner")} className="!w-[220px]" value={runner} disabled={!settings}
              onChange={event => run(() => update({ type: "set_pulse_runner", runner: event.target.value as Runner }))}
              options={runnerChoices.map(value => ({ value, label: t(`assistant.runners.${value}`) }))} />}
          />
        )}
        <PreferenceRow name="speak_replies" title={t("assistant.speak")} hint={t("assistant.speak_note")}
          action={<Button variant="ghost" size="sm" onClick={() => invoke("assistant_speak_test", { text: t("assistant.speak_sample") }).catch(() => {})}>{t("assistant.speak_test")}</Button>} />
      </Section>
      <Section title={t("assistant.approvals")}>
        <PreferenceRow name="approve_everything" title={t("assistant.approve_everything")} description={t("assistant.approve_everything_note")} />
      </Section>
    </>
  );
}

/** Drawn once the answers its layout depends on are in, so it opens whole instead of filling in. */
export default function Assistant() {
  const commands = ["get_agents", "sayzen_get_provider_settings"];
  if (platform() === "macos") commands.push("computer_status", "check_permissions");
  return useAnswered(commands) ? <AssistantSection /> : <SectionLoading />;
}
