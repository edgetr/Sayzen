// Shapes from WebCoordinator+Autonomy.swift (homePayload) and AssistantSchedule.swift (payload).
import { useEffect, useState } from "react";
import { listen } from "@/lib/bridge";
import { useNative } from "@/lib/useNative";

export type Repeat =
  | { kind: "daily"; time: string; weekdays: number[] }
  | { kind: "interval"; minutes: number }
  | { kind: "once"; at: string };

export type Schedule = {
  id: string; title: string; prompt: string; repeat: Repeat; enabled: boolean; createdAt: string;
  lastRunAt: string | null; lastOutcome: "done" | "failed" | null; lastResult: string | null; nextRunAt: string | null;
};

export type FeedItem = { id: string; kind: "pulse" | "schedule" | "task"; title: string; text: string; outcome: "done" | "failed"; at: string; read: boolean; scheduleId?: string };

export type ChatStep = { id: string; name: string; status: string; arguments: Record<string, unknown> };
export type ChatTurn = {
  said: string; reply: string; actions?: string[]; pending?: boolean; steps?: ChatStep[];
  results?: { id: string; title: string; reply: string }[];
};
export type Chat = { id: string; turns: ChatTurn[]; thinking: boolean; error: string | null };

export type AssistantHome = {
  schedules: Schedule[];
  feed: FeedItem[];
  pulse: { minutes: number; lastAt: string | null; nextAt: string | null; choices: number[] };
  /** A schedule's id, or "pulse", while Sayzen works on its own. */
  running: string | null;
  chat: Chat | null;
  voice: { phase: "listening" | "paused" | "finishing" | "ended"; thinking: boolean; reply: string; heard: string } | null;
  speaking: boolean;
  hasKey: boolean;
  /** The pulse and schedules can run: Sayzen has a key, or a connected agent runs them. */
  canRunAlone?: boolean;
  approvalWaiting: boolean;
  storageFailure?: boolean;
};

/** Home's assistant state: loaded once, then kept current by the engine's assistant-home-changed event. */
export function useAssistantHome() {
  const native = useNative<AssistantHome>("get_assistant_home");
  const { setData } = native;
  useEffect(() => listen<AssistantHome>("assistant-home-changed", payload => { if (payload) setData(payload); }), [setData]);
  return native;
}

/** Re-renders every `ms`, for times that count ("in 4 min"). */
export function useNow(ms = 30_000) {
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => { const timer = window.setInterval(() => setNow(Date.now()), ms); return () => window.clearInterval(timer); }, [ms]);
  return now;
}

// Formatters are costly to build and these run for every row on every tick, so each is made once per language.
const relativeFormats = new Map<string, Intl.RelativeTimeFormat>();
const dateFormats = new Map<string, Intl.DateTimeFormat>();
function relativeFormat(language: string) {
  let format = relativeFormats.get(language);
  if (!format) relativeFormats.set(language, format = new Intl.RelativeTimeFormat(language, { numeric: "auto" }));
  return format;
}
const DATE_OPTIONS = {
  time: { hour: "2-digit", minute: "2-digit", hourCycle: "h23" },
  weekday: { weekday: "short" },
  day: { weekday: "short", day: "numeric", month: "short" },
  today: { weekday: "long", day: "numeric", month: "long" },
} satisfies Record<string, Intl.DateTimeFormatOptions>;
/** A cached Intl.DateTimeFormat for one of the shapes Home shows. */
export function dateFormat(language: string, shape: keyof typeof DATE_OPTIONS) {
  const key = `${language}|${shape}`;
  let format = dateFormats.get(key);
  if (!format) dateFormats.set(key, format = new Intl.DateTimeFormat(language, DATE_OPTIONS[shape]));
  return format;
}

/** "in 5 minutes", "2 hours ago", "tomorrow": in the interface's language. */
export function relative(at: string | number | Date, language: string, now = Date.now()) {
  const ms = new Date(at).getTime() - now;
  const format = relativeFormat(language);
  const minutes = Math.round(ms / 60_000);
  if (Math.abs(minutes) < 1) return format.format(0, "minute");
  if (Math.abs(minutes) < 60) return format.format(minutes, "minute");
  const hours = Math.round(minutes / 60);
  if (Math.abs(hours) < 24) return format.format(hours, "hour");
  return format.format(Math.round(hours / 24), "day");
}

/** 16:05 today, or "Mon 16:05" further back. */
export function stamp(at: string | number, language: string, now = Date.now()) {
  const date = new Date(at), today = new Date(now);
  const time = dateFormat(language, "time").format(date);
  if (date.toDateString() === today.toDateString()) return time;
  return `${dateFormat(language, "weekday").format(date)} ${time}`;
}

type T = (key: string, values?: Record<string, unknown>) => string;

/** A schedule's when, in words: "Weekdays at 10:00", "Every 2 hours", "Once, Fri 09:00". */
export function describeRepeat(repeat: Repeat, t: T, language: string) {
  if (repeat.kind === "interval") return repeat.minutes % 60 === 0 ? t("when.interval_hours", { count: repeat.minutes / 60 }) : t("when.interval_minutes", { count: repeat.minutes });
  if (repeat.kind === "once") {
    const date = new Date(repeat.at);
    return t("when.once", { date: `${dateFormat(language, "day").format(date)} ${dateFormat(language, "time").format(date)}` });
  }
  const days = [...repeat.weekdays].sort();
  const same = (list: number[]) => list.length === days.length && list.every((day, index) => days[index] === day);
  if (!days.length || days.length === 7) return t("when.daily", { time: repeat.time });
  if (same([2, 3, 4, 5, 6])) return t("when.weekdays", { time: repeat.time });
  if (same([1, 7])) return t("when.weekend", { time: repeat.time });
  return t("when.days", { time: repeat.time, days: days.map(day => weekdayName(day, language)).join(", ") });
}

/** A weekday by Calendar's number (1 Sunday … 7 Saturday), shortened: Mon, Pzt. */
export function weekdayName(day: number, language: string) {
  // 2023-01-01 was a Sunday.
  return dateFormat(language, "weekday").format(new Date(2023, 0, day));
}
