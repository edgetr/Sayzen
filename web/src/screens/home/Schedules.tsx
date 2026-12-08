import { RiAddLine, RiMore2Fill } from "@remixicon/react";
import { useState } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke } from "@/lib/bridge";
import { Button, Dialog, FormField, IconButton, Menu, Select, TextArea, TextField, Toggle, cx, useConfirm, useToast } from "@/ui";
import { describeRepeat, relative, weekdayName, type Repeat, type Schedule } from "./types";

type Draft = { id?: string; title: string; prompt: string; kind: "daily" | "weekdays" | "days" | "interval" | "once"; time: string; days: number[]; minutes: number; at: string; enabled: boolean };

const blank: Draft = { title: "", prompt: "", kind: "weekdays", time: "10:00", days: [2, 3, 4, 5, 6], minutes: 120, at: "", enabled: true };
const IDEAS: Array<{ key: "email" | "day" | "tasks"; draft: Partial<Draft> }> = [
  { key: "email", draft: { kind: "weekdays", time: "10:00" } },
  { key: "day", draft: { kind: "daily", time: "08:30" } },
  { key: "tasks", draft: { kind: "interval", minutes: 120 } },
];

function draftOf(schedule: Schedule): Draft {
  const repeat = schedule.repeat;
  // Editing a paused schedule keeps it paused; only its switch turns it back on.
  const base = { ...blank, id: schedule.id, title: schedule.title, prompt: schedule.prompt, enabled: schedule.enabled };
  if (repeat.kind === "interval") return { ...base, kind: "interval", minutes: repeat.minutes };
  if (repeat.kind === "once") {
    const date = new Date(repeat.at), pad = (value: number) => String(value).padStart(2, "0");
    return { ...base, kind: "once", at: `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())}T${pad(date.getHours())}:${pad(date.getMinutes())}` };
  }
  const days = [...repeat.weekdays].sort();
  const kind = !days.length || days.length === 7 ? "daily" : days.join() === "2,3,4,5,6" ? "weekdays" : "days";
  return { ...base, kind, time: repeat.time, days: days.length ? days : blank.days };
}

function repeatOf(draft: Draft): Repeat {
  switch (draft.kind) {
    case "interval": return { kind: "interval", minutes: draft.minutes };
    case "once": return { kind: "once", at: new Date(draft.at).toISOString() };
    case "weekdays": return { kind: "daily", time: draft.time, weekdays: [2, 3, 4, 5, 6] };
    case "days": return { kind: "daily", time: draft.time, weekdays: draft.days };
    default: return { kind: "daily", time: draft.time, weekdays: [] };
  }
}

/** The intervals offered, in minutes. */
const INTERVALS = [30, 60, 120, 180, 240, 360, 720];
/** Monday first, as most of the world reads a week. */
const WEEK = [2, 3, 4, 5, 6, 7, 1];

function ScheduleDialog({ draft, onClose }: { draft: Draft | null; onClose: () => void }) {
  const { t, i18n } = useTranslation("home");
  const notify = useToast();
  const [value, setValue] = useState<Draft>(draft ?? blank);
  const [saving, setSaving] = useState(false);
  const [shownFor, setShownFor] = useState(draft);
  if (draft !== shownFor) { setShownFor(draft); if (draft) setValue(draft); }
  const change = (patch: Partial<Draft>) => setValue(current => ({ ...current, ...patch }));
  const valid = value.prompt.trim() && (value.kind !== "once" || value.at) && (value.kind !== "days" || value.days.length);

  const save = async () => {
    if (!valid) return;
    setSaving(true);
    try {
      await invoke("save_assistant_schedule", { schedule: { id: value.id, title: value.title.trim(), prompt: value.prompt.trim(), repeat: repeatOf(value), enabled: value.enabled } });
      onClose();
    } catch (failure) { notify({ tone: "danger", title: t("dialog.save"), description: errorMessage(failure) }); }
    finally { setSaving(false); }
  };

  return (
    <Dialog open={draft !== null} onClose={onClose} width={560} title={t(value.id ? "dialog.edit" : "dialog.new")} description={t("dialog.note")}
      actions={<>
        <Button variant="ghost" onClick={onClose}>{t("dialog.cancel")}</Button>
        <Button variant="primary" loading={saving} disabled={!valid} onClick={save}>{t("dialog.save")}</Button>
      </>}>
      <div className="flex flex-col gap-4">
        <FormField label={t("dialog.what")} hint={t("dialog.what_hint")}>
          <TextArea rows={3} value={value.prompt} onChange={event => change({ prompt: event.target.value })} />
        </FormField>
        <FormField label={t("dialog.name")}>
          <TextField value={value.title} placeholder={t("dialog.name_placeholder")} onChange={event => change({ title: event.target.value })} />
        </FormField>
        <div className="grid grid-cols-2 gap-3">
          <FormField label={t("dialog.when")}>
            <Select value={value.kind} onChange={event => change({ kind: event.target.value as Draft["kind"] })}
              options={(["daily", "weekdays", "days", "interval", "once"] as const).map(kind => ({ value: kind, label: t(`dialog.kind.${kind}`) }))} />
          </FormField>
          {value.kind === "interval" ? (
            <FormField label={t("dialog.every")}>
              {/* An interval set by voice ("every 45 minutes") isn't one of these: it is listed too, so it shows as it is. */}
              <Select value={String(value.minutes)} onChange={event => change({ minutes: Number(event.target.value) })}
                options={[...new Set([...INTERVALS, value.minutes])].sort((a, b) => a - b).map(minutes => ({ value: String(minutes), label: describeRepeat({ kind: "interval", minutes }, t, i18n.language) }))} />
            </FormField>
          ) : value.kind === "once" ? (
            <FormField label={t("dialog.at")}><TextField type="datetime-local" value={value.at} onChange={event => change({ at: event.target.value })} /></FormField>
          ) : (
            <FormField label={t("dialog.time")}><TextField type="time" value={value.time} onChange={event => change({ time: event.target.value })} /></FormField>
          )}
        </div>
        {value.kind === "days" && (
          <FormField label={t("dialog.days")}>
            <div className="flex flex-wrap gap-1.5">
              {WEEK.map(day => {
                const on = value.days.includes(day);
                return (
                  <button key={day} type="button" aria-pressed={on}
                    onClick={() => change({ days: on ? value.days.filter(item => item !== day) : [...value.days, day] })}
                    className={cx("h-8 min-w-12 rounded-[8px] px-3 text-[13px] font-medium transition-colors", on ? "bg-accent text-on-accent" : "border border-line-strong text-ink-2 hover:bg-tint")}>
                    {weekdayName(day, i18n.language)}
                  </button>
                );
              })}
            </div>
          </FormField>
        )}
      </div>
    </Dialog>
  );
}

function ScheduleRow({ schedule, running, now, onEdit }: { schedule: Schedule; running: boolean; now: number; onEdit: () => void }) {
  const { t, i18n } = useTranslation("home");
  const notify = useToast();
  const confirm = useConfirm();
  const call = (command: string, args: Record<string, unknown>) => invoke(command, args).catch(failure => notify({ tone: "danger", title: schedule.title, description: errorMessage(failure) }));
  const failed = schedule.lastOutcome === "failed";
  const state = running ? t("running") : !schedule.enabled ? t("paused") : failed ? t("last_failed")
    : schedule.nextRunAt ? t("next_run", { when: relative(Math.max(new Date(schedule.nextRunAt).getTime(), now), i18n.language, now) }) : "";
  // When it runs next is a label; Paused and a failed last run are status words.
  const stateLook = running ? "sz-label sz-shimmer" : !schedule.enabled ? "sz-status" : failed ? "sz-status text-warning" : "sz-label";
  return (
    <li className="flex items-start gap-3 border-b border-line py-3.5">
      <button type="button" className="min-w-0 flex-1 text-left" onClick={onEdit}>
        <div className={cx("truncate text-[14px] font-medium", schedule.enabled ? "text-ink" : "text-muted")}>{schedule.title}</div>
        <div className="mt-0.5 truncate text-[13px] text-muted">{describeRepeat(schedule.repeat, t, i18n.language)}</div>
        <div className={cx("mt-1", stateLook)}>{state}</div>
      </button>
      <div className="flex items-center gap-1 pt-0.5">
        <Toggle label={schedule.title} checked={schedule.enabled} onChange={enabled => call("set_assistant_schedule_enabled", { id: schedule.id, enabled })} />
        <Menu trigger={(open, isOpen) => <IconButton label={t("menu.more")} aria-haspopup="menu" aria-expanded={isOpen} onClick={open}><RiMore2Fill size={16} /></IconButton>} items={[
          { label: t("menu.run"), disabled: running, onSelect: () => call("run_assistant_schedule", { id: schedule.id }) },
          { label: t("menu.edit"), onSelect: onEdit },
          "separator",
          { label: t("menu.delete"), danger: true, onSelect: () => confirm({ title: t("delete_title", { title: schedule.title }), description: t("delete_body"), confirm: t("delete_confirm"),
            // The confirmation stays open on a failure, so it says why.
            onConfirm: () => invoke("delete_assistant_schedule", { id: schedule.id }).catch(failure => { notify({ tone: "danger", title: schedule.title, description: errorMessage(failure) }); throw failure; }) }) },
        ]} />
      </div>
    </li>
  );
}

export function Schedules({ schedules, running, now }: { schedules: Schedule[]; running: string | null; now: number }) {
  const { t } = useTranslation("home");
  const [draft, setDraft] = useState<Draft | null>(null);
  return (
    <section>
      <header className="flex min-h-[34px] items-center justify-between border-b border-line pb-2.5">
        <h2 className="sz-title">{t("scheduled")}</h2>
        <Button size="sm" icon={<RiAddLine size={15} />} onClick={() => setDraft({ ...blank })}>{t("new_schedule")}</Button>
      </header>
      {schedules.length ? (
        <ul>{schedules.map(schedule => <ScheduleRow key={schedule.id} schedule={schedule} running={running === schedule.id} now={now} onEdit={() => setDraft(draftOf(schedule))} />)}</ul>
      ) : (
        <div className="py-4">
          <p className="text-[14px] text-muted">{t("schedules_empty")}</p>
          <ul className="mt-3 flex flex-col gap-2">
            {IDEAS.map(idea => (
              <li key={idea.key}>
                <button type="button" onClick={() => setDraft({ ...blank, ...idea.draft, title: t(`ideas.${idea.key}.title`), prompt: t(`ideas.${idea.key}.prompt`) })}
                  className="w-full rounded-[8px] border border-line px-3.5 py-2.5 text-left transition-colors hover:bg-tint">
                  <div className="text-[13.5px] font-medium text-ink">{t(`ideas.${idea.key}.title`)}</div>
                  <div className="mt-0.5 text-[12px] text-muted">{t(`ideas.${idea.key}.when`)}</div>
                </button>
              </li>
            ))}
          </ul>
        </div>
      )}
      <ScheduleDialog draft={draft} onClose={() => setDraft(null)} />
    </section>
  );
}
