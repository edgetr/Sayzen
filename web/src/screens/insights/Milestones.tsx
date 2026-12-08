// Milestones, computed from get_analytics: for words, time saved and the best streak, the last one reached and how far
// the next is. One accent: the track closest to its next milestone. What was passed since this screen was last open
// is said in one line; which milestones were already seen is kept in this window's storage only.
import { useEffect, useMemo, useState } from "react";
import { useTranslation } from "react-i18next";
import { GROW_DELAY, QUIET_BAR, useGrowOnce } from "./DailyChart";

type Track = "words" | "saved" | "streak";
/** Words, minutes saved, days in a row. */
export const MILESTONES: Record<Track, number[]> = {
  words: [1_000, 5_000, 10_000, 25_000, 50_000, 100_000, 250_000, 500_000, 1_000_000],
  saved: [60, 300, 600, 1_500, 3_000, 6_000, 12_000],
  streak: [3, 7, 14, 30, 60, 100, 200, 365],
};
const SEEN_KEY = "sayzen:insights-milestones";

/** The last milestone at or below `value`, the next one above it, and how far along the way to it `value` is. */
export function milestone(track: Track, value: number) {
  const steps = MILESTONES[track];
  const reached = [...steps].reverse().find(step => value >= step) ?? null;
  const next = steps.find(step => value < step) ?? null;
  const from = reached ?? 0;
  return { reached, next, progress: next === null ? 1 : Math.max(0, Math.min(1, (value - from) / (next - from))) };
}

function readSeen(): Partial<Record<Track, number>> | null {
  try { const value = localStorage.getItem(SEEN_KEY); return value ? JSON.parse(value) : null; } catch { return null; }
}

export function Milestones({ words, savedMinutes, bestStreak, grow: growOnMount = false }: { words: number; savedMinutes: number; bestStreak: number; grow?: boolean }) {
  const { t, i18n } = useTranslation("insights");
  const number = useMemo(() => new Intl.NumberFormat(i18n.language), [i18n.language]);
  const values: Record<Track, number> = { words, saved: savedMinutes, streak: bestStreak };
  const tracks = (["words", "saved", "streak"] as Track[]).map(track => ({ track, value: values[track], ...milestone(track, values[track]) }));
  const format = (track: Track, value: number) =>
    track === "words" ? t("milestones.words_value", { count: value, value: number.format(value) })
      : track === "saved" ? (value % 60 === 0 ? t("milestones.hours", { count: value / 60 }) : t("minutes", { minutes: value }))
      : t("days", { count: value });

  // Passed since the last visit: compared once, with what was stored then, and stored again for the next visit.
  // What is stored changes only when a milestone is reached, so it is written then and not on every render.
  const reachedKey = JSON.stringify(Object.fromEntries(tracks.map(item => [item.track, item.reached ?? 0])));
  const [passed] = useState(() => {
    const seen = readSeen();
    if (!seen) return [] as { track: Track; value: number }[];
    return tracks.filter(item => item.reached !== null && item.reached > (seen[item.track] ?? 0)).map(item => ({ track: item.track, value: item.reached! }));
  });
  useEffect(() => {
    try { localStorage.setItem(SEEN_KEY, reachedKey); } catch { /* storage off */ }
  }, [reachedKey]);

  const open = tracks.filter(item => item.next !== null);
  const closest = open.length ? open.reduce((best, item) => (item.progress > best.progress ? item : best)).track : null;
  const delay = (index: number) => GROW_DELAY + 30 + index * 40;
  const grow = useGrowOnce(growOnMount, delay(3) + 280);
  return (
    <section className="mt-10" aria-labelledby="insights-milestones">
      <header className="flex items-baseline justify-between gap-6 border-b border-line pb-2.5">
        <h2 id="insights-milestones" className="sz-title">{t("milestones.title")}</h2>
        {passed.length > 0 && (
          <p className="text-[13px] text-ink-2" role="status">
            {t("milestones.passed", { list: new Intl.ListFormat(i18n.language, { type: "conjunction" }).format(passed.map(item => format(item.track, item.value))) })}
          </p>
        )}
      </header>
      <ul className="grid grid-cols-3 gap-8" aria-label={t("milestones.title")}>
        {tracks.map((item, index) => (
          <li key={item.track} className="py-4">
            <div className="sz-label">{t(`milestones.${item.track}`)}</div>
            <div className="mt-1 text-[16px] leading-[1.35] font-semibold tabular-nums text-ink">
              {item.reached === null ? t("milestones.none") : format(item.track, item.reached)}
            </div>
            <div className="mt-2.5 h-1.5 overflow-hidden rounded-[3px] bg-tint-strong" aria-hidden>
              <div className="h-full origin-left rounded-[3px]"
                style={{ width: `${Math.max(2, item.progress * 100)}%`, background: item.track === closest ? "var(--sz-accent)" : QUIET_BAR,
                  animation: grow ? `sz-grow-x 280ms var(--ease-out-soft) ${delay(index)}ms both` : undefined }} />
            </div>
            <p className="mt-1.5 text-[12px] text-muted">
              {item.next === null ? t("milestones.all") : t("milestones.next", { next: format(item.track, item.next), remaining: format(item.track, item.next - item.value) })}
            </p>
          </li>
        ))}
      </ul>
    </section>
  );
}
