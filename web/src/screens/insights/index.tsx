import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { useNative } from "@/lib/useNative";
import { Button, Callout, EmptyState, PageHeader, Spinner, Tabs } from "@/ui";
import { BarList } from "./BarList";
import { DailyChart, type Day } from "./DailyChart";
import { Milestones } from "./Milestones";

// AppBackend.swift: analytics(), dailyAnalytics(), get_device_analytics.
type Analytics = {
  words_count?: { totals_usage?: number; dictation?: number; commands?: number };
  /** Speed and time saved come from UsageStatistics, which counts spoken dictations only. */
  productivity?: { words_per_minute?: number; time_saved_ms?: number; typing_wpm?: number };
  engagement?: { current_day_streak?: number; best_day_streak?: number; active_days_total?: number };
  sessions?: { total?: number; command?: number; dictation?: number };
};
type Daily = { date: string; words: number; sessions: number; speech_ms: number };
type Devices = { apps?: { app_name: string; sessions: number }[] };

/** The typing speed time saved is measured against, until the engine says (UsageStatistics.typingWPM). */
const TYPING_WPM = 40;
const RANGE = 30;
type Measure = "words" | "sessions";

const isoDay = (date: Date) => `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, "0")}-${String(date.getDate()).padStart(2, "0")}`;
const parseDay = (value: string) => { const [year, month, day] = value.split("-").map(Number); return new Date(year, month - 1, day); };

export default function Insights() {
  const { t, i18n } = useTranslation("insights");
  const analytics = useNative<Analytics>("get_analytics", {}, ["history-updated"]);
  const daily = useNative<Daily[]>("get_analytics_daily", {}, ["history-updated"]);
  const devices = useNative<Devices>("get_device_analytics", {}, ["history-updated"]);
  const [measure, setMeasure] = useState<Measure>("words");
  // The columns and bars grow once, when the screen is first shown with its numbers; switching Words and Sessions or
  // a refresh only fades the chart.
  const firstView = useRef(true);
  const loaded = !!analytics.data && !!daily.data;
  useEffect(() => { if (loaded) firstView.current = false; }, [loaded]);

  const number = useMemo(() => new Intl.NumberFormat(i18n.language), [i18n.language]);
  const compact = useMemo(() => new Intl.NumberFormat(i18n.language, { notation: "compact", maximumFractionDigits: 1 }), [i18n.language]);
  // The chart labels each of its 30 days; its formatters are made once per language, not once per label.
  const dayFormat = useMemo(() => new Intl.DateTimeFormat(i18n.language, { weekday: "short", day: "numeric", month: "short" }), [i18n.language]);
  const tickFormat = useMemo(() => new Intl.DateTimeFormat(i18n.language, { day: "numeric", month: "short" }), [i18n.language]);
  const formatDate = useCallback((date: string) => dayFormat.format(parseDay(date)), [dayFormat]);
  const formatTick = useCallback((date: string) => tickFormat.format(parseDay(date)), [tickFormat]);
  const formatValue = useCallback((value: number) => (measure === "words" ? compact : number).format(value), [measure, compact, number]);

  // The last 30 days, with the quiet ones as zero so the gaps show.
  const days = useMemo(() => {
    const byDate = new Map((daily.data ?? []).map(day => [day.date, day]));
    const today = new Date();
    return Array.from({ length: RANGE }, (_, index) => {
      const date = new Date(today.getFullYear(), today.getMonth(), today.getDate() - (RANGE - 1 - index));
      const day = byDate.get(isoDay(date));
      return { date: isoDay(date), words: day?.words ?? 0, sessions: day?.sessions ?? 0 };
    });
  }, [daily.data]);
  const series: Day[] = useMemo(() => days.map(day => ({ date: day.date, value: day[measure] })), [days, measure]);

  const failure = analytics.error ?? daily.error;
  if (failure && (!analytics.data || !daily.data)) {
    return <><PageHeader label={t("label")} title={t("title")} /><Callout tone="danger" title={t("load_failed")} action={<Button size="sm" onClick={() => { analytics.reload(); daily.reload(); devices.reload(); }}>{t("retry")}</Button>}>{failure.message}</Callout></>;
  }
  if (!analytics.data || !daily.data) return <><PageHeader label={t("label")} title={t("title")} /><div className="flex justify-center py-16 text-muted"><Spinner size={20} /></div></>;

  const data = analytics.data;
  const words = data.words_count?.totals_usage ?? 0;
  const typingWPM = data.productivity?.typing_wpm ?? TYPING_WPM;
  const savedMinutes = Math.round((data.productivity?.time_saved_ms ?? 0) / 60000);
  const wpm = Math.round(data.productivity?.words_per_minute ?? 0);
  const streak = data.engagement?.current_day_streak ?? 0;
  const best = Math.max(streak, data.engagement?.best_day_streak ?? 0);
  const weekWords = days.slice(-7).reduce((sum, day) => sum + day.words, 0);
  const sessions = { dictation: data.sessions?.dictation ?? 0, command: data.sessions?.command ?? 0 };

  if (words === 0 && (data.sessions?.total ?? 0) === 0) {
    return (
      <div>
        <PageHeader label={t("label")} title={t("title")} />
        <div className="rounded-[12px] border border-line bg-raised"><EmptyState title={t("empty_title")} description={t("empty_body")} /></div>
      </div>
    );
  }

  const figures = [
    { label: t("figures.words"), value: compact.format(words), note: t("figures.words_week", { value: number.format(weekWords) }) },
    { label: t("figures.saved"), value: savedMinutes >= 60 ? t("hours_minutes", { hours: Math.floor(savedMinutes / 60), minutes: savedMinutes % 60 }) : t("minutes", { minutes: savedMinutes }), note: t("figures.saved_note", { wpm: typingWPM }) },
    { label: t("figures.speed"), value: number.format(wpm), unit: t("wpm_unit"), note: wpm > 0 ? t("figures.speed_note", { times: (wpm / typingWPM).toLocaleString(i18n.language, { maximumFractionDigits: 1 }) }) : "" },
    { label: t("figures.streak"), value: t("days", { count: streak }), note: t("figures.best", { count: best }) },
  ];
  const total = days.reduce((sum, day) => sum + day[measure], 0);
  const apps = (devices.data?.apps ?? []).slice(0, 6);

  return (
    <div>
      <PageHeader label={t("label")} title={t("title")} />

      <dl className="grid grid-cols-4 gap-3">
        {figures.map(figure => (
          <div key={figure.label} className="min-w-0 rounded-[12px] border border-line bg-raised px-4 py-3.5">
            <dt className="sz-label">{figure.label}</dt>
            <dd className="mt-1.5 text-[28px] leading-[1.1] font-semibold tracking-[-0.02em] whitespace-nowrap tabular-nums text-ink">
              {figure.value}{"unit" in figure && <span className="ml-1 text-[15px] font-medium tracking-normal text-ink-2">{figure.unit}</span>}
            </dd>
            {figure.note && <dd className="mt-1 text-[12px] leading-[1.4] text-muted">{figure.note}</dd>}
          </div>
        ))}
      </dl>

      <Milestones words={words} savedMinutes={savedMinutes} bestStreak={best} grow={firstView.current} />

      <section className="mt-6 rounded-[12px] border border-line bg-raised p-5" aria-labelledby="insights-daily">
        <div className="mb-5 flex items-end justify-between gap-6">
          <div>
            <h2 id="insights-daily" className="sz-title">{t("daily.title", { days: RANGE })}</h2>
            <div className="mt-1 text-[22px] leading-[1.2] font-semibold tracking-[-0.015em] tabular-nums text-ink">{t(`daily.total.${measure}`, { count: total, value: number.format(total) })}</div>
          </div>
          <Tabs<Measure> value={measure} onChange={setMeasure} options={[{ value: "words", label: t("daily.words") }, { value: "sessions", label: t("daily.sessions") }]} />
        </div>
        <div key={measure} style={{ animation: "sz-fade 240ms var(--ease-out-soft)" }}>
        <DailyChart grow={firstView.current} days={series} today={series.at(-1)?.date} label={t(`daily.chart_label.${measure}`, { days: RANGE })}
          format={formatValue} formatDate={formatDate} formatTick={formatTick} />
        </div>
      </section>

      <div className="mt-10 grid grid-cols-2 gap-8">
        <section aria-labelledby="insights-sessions">
          <header className="border-b border-line pb-3"><h2 id="insights-sessions" className="sz-title">{t("sessions.title")}</h2></header>
          <BarList grow={firstView.current} label={t("sessions.title")} items={[
            { name: t("sessions.dictation"), value: sessions.dictation, display: number.format(sessions.dictation) },
            { name: t("sessions.commands"), value: sessions.command, display: number.format(sessions.command) },
          ]} />
        </section>
        <section aria-labelledby="insights-apps">
          <header className="border-b border-line pb-3"><h2 id="insights-apps" className="sz-title">{t("apps.title")}</h2></header>
          <BarList grow={firstView.current} first={2} label={t("apps.title")} empty={t("apps.empty")} items={apps.map(app => ({ name: app.app_name, value: app.sessions, display: number.format(app.sessions) }))} />
        </section>
      </div>
    </div>
  );
}
