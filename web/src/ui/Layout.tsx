import type { ReactNode } from "react";
import { cx } from "./cx";

/** The top of a screen: a small label, a sentence-case headline and its actions. The label's line is kept even when
 *  a screen has nothing to say there, so every screen's headline sits at the same height. */
export function PageHeader({ label, title, actions }: { label?: ReactNode; title: ReactNode; actions?: ReactNode }) {
  return (
    <header className="flex flex-wrap items-end justify-between gap-4 pt-1 pb-6">
      <div className="min-w-0">
        <div className="sz-label mb-1 min-h-[16px]">{label}</div>
        <h1 className="text-[24px] leading-[1.2] font-semibold tracking-[-0.02em] text-ink">{title}</h1>
      </div>
      {actions && <div className="flex shrink-0 items-center gap-2">{actions}</div>}
    </header>
  );
}

/** A raised panel on the paper. */
export function Card({ className, children, padded = true }: { className?: string; children: ReactNode; padded?: boolean }) {
  return <section className={cx("rounded-[12px] border border-line bg-raised", padded && "p-5", className)}>{children}</section>;
}

/** The one larger panel a screen may lead with: raised and neutral, with a stronger edge. `art` is kept for callers;
 *  engravings are retired, so it draws nothing. */
export function Feature({ className, children }: { className?: string; children: ReactNode; art?: boolean }) {
  return (
    <section className={cx("relative overflow-hidden rounded-[12px] border border-line-strong bg-raised p-5 text-ink", className)}>
      <div className="relative flex h-full flex-col justify-between">{children}</div>
    </section>
  );
}

/** A titled group of related controls, for settings-like screens. */
export function Section({ title, description, actions, children, className }: { title: ReactNode; description?: ReactNode; actions?: ReactNode; children: ReactNode; className?: string }) {
  return (
    <section className={cx("mb-8", className)}>
      <div className="mb-2 flex flex-wrap items-end justify-between gap-4 px-1">
        <div>
          <h2 className="sz-title">{title}</h2>
          {description && <p className="mt-0.5 text-[13px] text-muted">{description}</p>}
        </div>
        {actions && <div className="flex items-center gap-2">{actions}</div>}
      </div>
      <div className="divide-y divide-line overflow-hidden rounded-[12px] border border-line bg-raised">{children}</div>
    </section>
  );
}

/** One setting: what it is on the left, its control on the right. */
export function SettingRow({ icon, title, description, control, children }: { icon?: ReactNode; title: ReactNode; description?: ReactNode; control?: ReactNode; children?: ReactNode }) {
  return (
    <div className="px-4 py-3">
      <div className="flex items-center gap-3">
        {icon && <span className="flex size-7 shrink-0 items-center justify-center text-muted">{icon}</span>}
        <div className="min-w-0 flex-1">
          <div className="text-[13.5px] font-medium text-ink">{title}</div>
          {description && <div className="mt-0.5 text-[12.5px] leading-[1.45] text-muted">{description}</div>}
        </div>
        {control && <div className="flex shrink-0 items-center gap-2">{control}</div>}
      </div>
      {children && <div className="mt-3">{children}</div>}
    </div>
  );
}

export function EmptyState({ title, description, action }: { title: ReactNode; description?: ReactNode; action?: ReactNode }) {
  return (
    <div className="flex flex-col items-center px-6 py-14 text-center">
      <h3 className="text-[16px] leading-[1.35] font-medium text-ink">{title}</h3>
      {description && <p className="mt-1.5 max-w-[44ch] text-[13.5px] leading-[1.5] text-muted">{description}</p>}
      {action && <div className="mt-4">{action}</div>}
    </div>
  );
}

/** A short note in the flow of a screen, tinted by what it says. */
export function Callout({ tone = "info", title, children, action }: { tone?: "info" | "success" | "warning" | "danger"; title?: ReactNode; children?: ReactNode; action?: ReactNode }) {
  const tones = { info: "bg-tint", success: "bg-success-tint", warning: "bg-warning-tint", danger: "bg-danger-tint" };
  return (
    <div className={cx("flex items-start gap-3 rounded-[10px] border border-line px-4 py-3 text-ink-2", tones[tone])}>
      <div className="min-w-0 flex-1 text-[13.5px]">
        {title && <div className="font-semibold text-ink">{title}</div>}
        {children && <div className={title ? "mt-0.5" : undefined}>{children}</div>}
      </div>
      {action && <div className="shrink-0 self-center">{action}</div>}
    </div>
  );
}
