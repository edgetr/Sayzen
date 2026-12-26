import type { ReactNode } from "react";
import { cx } from "./cx";
import { tabKeys } from "./tabKeys";
import { SelectionIndicator } from "./Indicator";

/** A key cap: a hairline key with its name in mono. Key names are English ("Right ⌘"); lang="en" keeps them
 *  uppercased the English way. */
export function Kbd({ children, className }: { children: ReactNode; className?: string }) {
  return (
    <kbd lang="en" className={cx("inline-flex h-[22px] min-w-[22px] items-center justify-center rounded-[5px] border border-line-strong bg-kbd px-1.5 font-mono text-[11px] leading-none font-medium text-ink-2", className)}>
      {children}
    </kbd>
  );
}

/** A state in a word, for an exception the person should notice. The usual case gets no tag. */
export function Chip({ tone = "plain", children, className }: { tone?: "plain" | "accent" | "success" | "warning" | "danger"; children: ReactNode; className?: string }) {
  const tones = {
    plain: "bg-tint text-ink-2",
    accent: "bg-tint text-accent-ink",
    success: "bg-success-tint text-success",
    warning: "bg-warning-tint text-warning",
    danger: "bg-danger-tint text-danger",
  };
  return <span className={cx("inline-flex h-[22px] items-center gap-1 rounded-[6px] px-2 text-[12px] font-medium whitespace-nowrap", tones[tone], className)}>{children}</span>;
}

export function ProgressBar({ value, className }: { value: number | null; className?: string }) {
  return (
    <div className={cx("h-1.5 w-full overflow-hidden rounded-full bg-tint-strong", className)} role="progressbar" aria-valuemin={0} aria-valuemax={100} aria-valuenow={value === null ? undefined : Math.round(value * 100)}>
      <div
        className="h-full rounded-full bg-accent transition-[width] duration-300 ease-out-soft"
        style={{ width: value === null ? "35%" : `${Math.max(2, Math.min(100, value * 100))}%`, animation: value === null ? "sz-fade 1.2s ease-in-out infinite alternate" : undefined }}
      />
    </div>
  );
}

/** A segmented control for switching between a few views; the raised segment slides to the chosen one. */
export function Tabs<T extends string>({ value, onChange, options, className }: { value: T; onChange: (value: T) => void; options: { value: T; label: ReactNode }[]; className?: string }) {
  return (
    <div role="tablist" onKeyDown={tabKeys} className={cx("relative inline-flex rounded-[8px] bg-track p-0.5", className)}>
      <SelectionIndicator selected={value} className="rounded-[6px] bg-raised shadow-[0_1px_2px_rgb(0_0_0/8%),0_0_0_0.5px_var(--color-line)]" />
      {options.map(option => (
        <button
          key={option.value}
          type="button"
          role="tab" tabIndex={option.value === value ? 0 : -1}
          aria-selected={option.value === value}
          data-selected={option.value === value || undefined}
          onClick={() => onChange(option.value)}
          className={cx(
            "relative h-7 rounded-[6px] px-3 text-[13px] font-medium transition-colors duration-150",
            option.value === value ? "text-ink" : "text-muted hover:text-ink",
          )}
        >
          {option.label}
        </button>
      ))}
    </div>
  );
}

/** Small bars driven by real audio levels (0…1), like the pill. Without levels they rest. */
export function LevelBars({ levels }: { levels?: number[] }) {
  return (
    <div className="flex h-6 items-center gap-[3px]" aria-hidden>
      {Array.from({ length: 10 }, (_, index) => {
        const rest = 0.26 + 0.3 * Math.sin(((index + 0.5) / 10) * Math.PI) ** 2;   // a still wave at rest, not stubs
        const level = Math.max(rest, Math.min(1, levels?.[index] ?? 0));
        return <i key={index} className="block h-full w-[3px] origin-center rounded-full bg-accent transition-transform duration-100 ease-out" style={{ transform: `scaleY(${level})` }} />;
      })}
    </div>
  );
}
