import { useCallback, useEffect, useMemo, useRef } from "react";
import { useTranslation } from "react-i18next";
import { useNative } from "@/lib/useNative";
import { useRemembered } from "@/lib/remember";
import { EmptyState, Hint, LoadError, PageHeader, Spinner, Tabs } from "@/ui";
import { DailyChart, type Day } from "./DailyChart";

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
const measures = ["words", "sessions"] as const;
type Measure = (typeof measures)[number];

const isoDay = (date: Date) => `${date.getFullYear()}-${String(date.getMonth() + 1).padStart(2, "0")}-${String(date.getDate()).padStart(2, "0")}`;
const parseDay = (value: string) => { const [year, month, day] = value.split("-").map(Number); return new Date(year, month - 1, day); };

export default function Insights() {
  const { t, i18n } = useTranslation("insights");
  const analytics = useNative<Analytics>("get_analytics", {}, ["history-updated"]);
  const daily = useNative<Daily[]>("get_analytics_daily", {}, ["history-updated"]);
  const devices = useNative<Devices>("get_device_analytics", {}, ["history-updated"]);
  const [measure, setMeasure] = useRemembered<Measure>("insights", "words", measures);
  // The columns grow once, when the screen is first shown with its numbers; switching Words and Sessions or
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
    return <><PageHeader title={t("title")} /><LoadError error={failure} onRetry={() => { analytics.reload(); daily.reload(); devices.reload(); }} /></>;
  }
  if (!analytics.data || !daily.data) return <><PageHeader title={t("title")} /><div className="flex justify-center py-16 text-muted"><Spinner size={20} /></div></>;

  const data = analytics.data;
  const words = data.words_count?.totals_usage ?? 0;
  if (words === 0 && (data.sessions?.total ?? 0) === 0) return <><PageHeader title={t("title")} /><EmptyState title={t("empty_title")} /></>;

  const typingWPM = data.productivity?.typing_wpm ?? TYPING_WPM;
  const savedMinutes = Math.round((data.productivity?.time_saved_ms ?? 0) / 60000);
  const wpm = Math.round(data.productivity?.words_per_minute ?? 0);
  const streak = data.engagement?.current_day_streak ?? 0;
  const best = Math.max(streak, data.engagement?.best_day_streak ?? 0);
  const figures: { label: string; value: string; unit?: string; hint?: string }[] = [
    { label: t("figures.words"), value: compact.format(words) },
    { label: t("figures.saved"), value: savedMinutes >= 60 ? t("hours_minutes", { hours: Math.floor(savedMinutes / 60), minutes: savedMinutes % 60 }) : t("minutes", { minutes: savedMinutes }), hint: t("figures.saved_note", { wpm: typingWPM }) },
    { label: t("figures.speed"), value: number.format(wpm), unit: t("wpm_unit") },
    { label: t("figures.streak"), value: t("days", { count: streak }), hint: best > streak ? t("figures.best", { count: best }) : undefined },
  ];
  const total = days.reduce((sum, day) => sum + day[measure], 0);
  const apps = (devices.data?.apps ?? []).slice(0, 6);

  return (
    <div>
      <PageHeader title={t("title")} />

      <section aria-labelledby="insights-daily">
        <div className="mb-5 flex items-end justify-between gap-6">
          <div>
            <h2 id="insights-daily" className="sz-title">{t("daily.title", { days: RANGE })}</h2>
            <div className="mt-1 text-[30px] leading-[1.15] font-semibold tracking-[-0.02em] tabular-nums text-ink">{t(`daily.total.${measure}`, { count: total, value: number.format(total) })}</div>
          </div>
          <Tabs<Measure> value={measure} onChange={setMeasure} options={measures.map(value => ({ value, label: t(`daily.${value}`) }))} />
        </div>
        <div key={measure} style={{ animation: "sz-fade 240ms var(--ease-out-soft)" }}>
          <DailyChart grow={firstView.current} days={series} today={series.at(-1)?.date} label={t(`daily.chart_label.${measure}`, { days: RANGE })}
            format={formatValue} formatDate={formatDate} formatTick={formatTick} />
        </div>
      </section>

      <section className="mt-10" aria-labelledby="insights-all">
        <h2 id="insights-all" className="sz-title">{t("all_time")}</h2>
        <dl className="mt-3 grid grid-cols-4 gap-6">
          {figures.map(figure => (
            <div key={figure.label} className="min-w-0">
              <dt className="flex items-center text-[13px] text-muted">{figure.label}{figure.hint && <Hint text={figure.hint} />}</dt>
              <dd className="mt-0.5 text-[20px] leading-[1.25] font-semibold tracking-[-0.01em] whitespace-nowrap tabular-nums text-ink">
                {figure.value}{figure.unit && <span className="ml-1 text-[13px] font-medium tracking-normal text-ink-2">{figure.unit}</span>}
              </dd>
            </div>
          ))}
        </dl>
      </section>

      <div className="mt-10 grid grid-cols-2 gap-8">
        <Counts id="insights-sessions" title={t("sessions.title")} items={(["dictation", "command"] as const).map(kind => ({ name: t(`sessions.${kind}`), value: number.format(data.sessions?.[kind] ?? 0) }))} />
        {apps.length > 0 && <Counts id="insights-apps" title={t("apps.title")} items={apps.map(app => ({ name: app.app_name, value: number.format(app.sessions) }))} />}
      </div>
    </div>
  );
}

/** A short list of names, each with how often it was used. */
function Counts({ id, title, items }: { id: string; title: string; items: { name: string; value: string }[] }) {
  return (
    <section aria-labelledby={id}>
      <h2 id={id} className="sz-title mb-2">{title}</h2>
      <ul>
        {items.map(item => (
          <li key={item.name} className="flex min-h-8 items-center justify-between gap-4 text-[14px]">
            <span className="truncate text-ink-2">{item.name}</span>
            <span className="tabular-nums text-ink">{item.value}</span>
          </li>
        ))}
      </ul>
    </section>
  );
}
