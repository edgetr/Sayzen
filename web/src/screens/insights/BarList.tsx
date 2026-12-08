import { GROW_DELAY, QUIET_BAR, useGrowOnce } from "./DailyChart";

/** Labelled horizontal bars, lengths relative to the largest. One accent per list: the leading row takes it and the
 *  rest are drawn in quiet ink, as the daily chart's ordinary days are. With `grow`, the bars grow once from
 *  the left after the chart's columns have started, 60 ms apart; `first` is this list's first bar among all of them. */
export function BarList({ items, label, empty, grow: growOnMount = false, first = 0 }: {
  items: { name: string; value: number; display: string }[]; label: string; empty?: string; grow?: boolean; first?: number;
}) {
  const max = Math.max(1, ...items.map(item => item.value));
  const leading = items.findIndex(item => item.value === max);
  const delay = (index: number) => GROW_DELAY + 200 + (first + index) * 60;
  const grow = useGrowOnce(growOnMount, delay(items.length) + 480);
  if (items.length === 0) return <p className="py-4 text-[14px] text-muted">{empty}</p>;
  return (
    <ul aria-label={label}>
      {items.map((item, index) => (
        <li key={item.name} className="border-b border-line py-3">
          <div className="flex items-baseline justify-between gap-4">
            <span className="truncate text-[13px] text-ink-2">{item.name}</span>
            <b className="text-[15px] leading-[1.35] font-semibold tabular-nums text-ink">{item.display}</b>
          </div>
          <div className="mt-2 h-1.5" aria-hidden>
            <div className="h-full origin-left rounded-r-[2px]"
              style={{ background: index === leading ? "var(--sz-accent)" : QUIET_BAR, width: `${Math.max(1.5, (item.value / max) * 100)}%`, animation: grow ? `sz-grow-x 480ms var(--ease-out-soft) ${delay(index)}ms both` : undefined }} />
          </div>
        </li>
      ))}
    </ul>
  );
}
