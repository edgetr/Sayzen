import { useEffect, useMemo, useRef, useState } from "react";
import { cx, reducedMotion } from "@/ui";

export type Day = { date: string; value: number };

/** A clean axis maximum: 1, 2 or 5 times a power of ten at or above `value`. */
function niceMax(value: number) {
  if (value <= 0) return 1;
  const power = 10 ** Math.floor(Math.log10(value));
  return ([1, 2, 5, 10].find(step => step * power >= value) ?? 10) * power;
}

const HEIGHT = 200, TOP = 10, BOTTOM = 26, LEFT = 40;
/** When the columns start rising after the screen appears. */
const GROW_DELAY = 30;

/** True from mount until a grow that began then has played (`ms`), so a later refresh or a new column never replays
 *  it. Always false under reduced motion. */
function useGrowOnce(onMount: boolean, ms: number) {
  const [grow, setGrow] = useState(() => onMount && !reducedMotion());
  useEffect(() => {
    if (!grow) return;
    const timer = window.setTimeout(() => setGrow(false), ms);
    return () => window.clearTimeout(timer);
  }, []); // eslint-disable-line react-hooks/exhaustive-deps
  return grow;
}

/** The ink the chart's ordinary days are drawn in: the step of the paper's own ink that still reads
 *  at 3:1 against the page in every accent and both themes. The accent is kept for the one bar that matters. */
const QUIET_BAR = "color-mix(in oklab, var(--sz-ink) 45%, var(--sz-paper))";

/** One column per day from a hairline baseline, with a tooltip on hover and a table for screen readers. One accent
 *  per chart: `today`'s column takes it and its date is written in ink; every other day is drawn in quiet ink. */
export function DailyChart({ days, label, format, formatDate, formatTick, today, grow: growOnMount = false }: {
  days: Day[]; label: string; format: (value: number) => string; formatDate: (date: string) => string; formatTick: (date: string) => string;
  /** The date (as in `days`) whose column takes the accent. */
  today?: string;
  /** Columns rise from the baseline once, left to right 16 ms apart, when the screen is first shown. */
  grow?: boolean;
}) {
  const box = useRef<HTMLDivElement>(null);
  const grow = useGrowOnce(growOnMount, GROW_DELAY + days.length * 8 + 260);
  const [width, setWidth] = useState(800);
  const [pointer, setPointer] = useState<number | null>(null);
  const [dayIndex, setDayIndex] = useState(0);
  const [inspecting, setInspecting] = useState(false);
  const hover = pointer ?? (inspecting ? dayIndex : null);
  useEffect(() => {
    const element = box.current;
    if (!element) return;
    // A resize that doesn't change the whole-pixel width (a height change, a sub-pixel shift) draws nothing again.
    const observer = new ResizeObserver(([entry]) => { const next = Math.round(entry.contentRect.width); setWidth(previous => (previous === next ? previous : next)); });
    observer.observe(element);
    return () => observer.disconnect();
  }, []);

  // Every day's spoken date, worked out once per set of days rather than on each hover.
  const dates = useMemo(() => days.map(day => formatDate(day.date)), [days, formatDate]);
  const max = niceMax(Math.max(...days.map(day => day.value), 0));
  const plot = { width: Math.max(100, width - LEFT), height: HEIGHT - TOP - BOTTOM };
  const slot = plot.width / Math.max(1, days.length);
  const bar = Math.min(24, Math.max(3, slot * 0.6));
  const y = (value: number) => TOP + plot.height - (value / max) * plot.height;
  // What is counted comes whole (words, sessions): a half-way line that isn't a whole number (0.5 of 1, 2.5 of 5) is left out.
  const ticks = Number.isInteger(max / 2) ? [0, max / 2, max] : [0, max];
  // Day labels at a calm interval, always including the last day.
  const every = Math.ceil(days.length / 6);
  const labelled = new Set(days.map((_, index) => index).filter(index => (days.length - 1 - index) % every === 0));

  const column = (value: number, x: number) => {
    // A day with anything in it always shows, however small beside the busiest one.
    const h = Math.max(2, (value / max) * plot.height);
    return { x: x - bar / 2, y: TOP + plot.height - h, width: bar, height: h };
  };

  const hovered = hover === null ? null : days[hover];
  return (
    <div ref={box} className="relative rounded-[8px] focus-within:outline-2 focus-within:outline-offset-2 focus-within:outline-focus">
      {/* One Tab stop for the whole chart. The native range provides arrows, Home and End.
          Keep the table below for people who want to read all the days in order. */}
      {days[dayIndex] && <input type="range" min={0} max={days.length - 1} value={dayIndex} className="sr-only"
        aria-label={label} aria-valuetext={`${dates[dayIndex]}, ${format(days[dayIndex].value)}`}
        onFocus={() => { setPointer(null); setInspecting(true); }} onBlur={() => setInspecting(false)}
        onKeyDown={event => { if (event.key === "Escape") { setInspecting(false); setPointer(null); } }}
        onChange={event => { setPointer(null); setDayIndex(event.target.valueAsNumber); setInspecting(true); }} />}
      <svg width={width} height={HEIGHT} aria-hidden className="block overflow-visible">
        {ticks.map(tick => (
          <g key={tick}>
            <line x1={LEFT} x2={width} y1={y(tick)} y2={y(tick)} className={tick === 0 ? "stroke-line-strong" : "stroke-line"} strokeWidth={1} shapeRendering="crispEdges" />
            <text x={LEFT - 10} y={y(tick)} dy="0.32em" textAnchor="end" className="fill-muted text-[11.5px] tabular-nums">{format(tick)}</text>
          </g>
        ))}
        {days.map((day, index) => {
          const x = LEFT + slot * index + slot / 2;
          // The last day's label ends at the chart's edge instead of running past it when the days are narrow.
          const atEdge = index === days.length - 1 && slot < 48;
          return (
            <g key={day.date}>
              {day.value > 0 && <rect {...column(day.value, x)} style={{
                fill: day.date === today ? "var(--sz-accent)" : QUIET_BAR,
                opacity: hover === null || hover === index || !days[hover]?.value ? 1 : 0.35, transition: "opacity 120ms",
                ...(grow && { transformBox: "fill-box", transformOrigin: "50% 100%", animation: `sz-grow-y 260ms var(--ease-out-soft) ${GROW_DELAY + index * 8}ms both` }),
              }} />}
              {labelled.has(index) && <text x={atEdge ? width : x} y={HEIGHT - 6} textAnchor={atEdge ? "end" : "middle"} className={cx("text-[11.5px] tabular-nums", day.date === today ? "fill-ink" : "fill-muted")}>{formatTick(day.date)}</text>}
              <rect x={LEFT + slot * index} y={TOP} width={slot} height={plot.height} fill="transparent" onMouseEnter={() => setPointer(index)} onMouseLeave={() => setPointer(null)} />
            </g>
          );
        })}
      </svg>
      {hovered && hover !== null && (
        <div aria-hidden className="pointer-events-none absolute z-10 sz-glass rounded-[8px] px-2.5 py-1.5 whitespace-nowrap shadow-pop"
          style={{ left: Math.min(width - 140, Math.max(0, LEFT + slot * hover + slot / 2 - 60)), top: Math.max(0, y(hovered.value) - 56) }}>
          <div className="sz-label">{dates[hover]}</div>
          <div className="text-[15px] leading-[1.35] font-semibold tabular-nums text-ink">{format(hovered.value)}</div>
        </div>
      )}
      <table className="sr-only">
        <caption>{label}</caption>
        <tbody>{days.map((day, index) => <tr key={day.date}><th scope="row">{dates[index]}</th><td>{format(day.value)}</td></tr>)}</tbody>
      </table>
    </div>
  );
}
