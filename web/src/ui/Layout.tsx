import type { ReactNode } from "react";
import { cx } from "./cx";
import { Hint } from "./Hint";

/** The top of a screen: its name and its actions. The row keeps one height, so every screen's headline sits in the
 *  same place with or without actions beside it. */
export function PageHeader({ title, actions }: { title: ReactNode; actions?: ReactNode }) {
  return (
    <header className="flex min-h-9 items-center justify-between gap-4 pb-6 [box-sizing:content-box]">
      <h1 tabIndex={-1} className="min-w-0 text-[24px] leading-[1.2] font-semibold tracking-[-0.02em] text-ink">{title}</h1>
      {actions && <div className="flex shrink-0 items-center gap-2">{actions}</div>}
    </header>
  );
}

/** A panel on the paper, told apart by its fill. It has no edge of its own, so what it holds may have one. */
export function Card({ className, children, padded = true }: { className?: string; children: ReactNode; padded?: boolean }) {
  return <section className={cx("rounded-[12px] bg-group", padded && "p-5", className)}>{children}</section>;
}

/** The one larger panel a screen may lead with: raised and neutral, with a stronger edge. */
export function Feature({ className, children }: { className?: string; children: ReactNode }) {
  return (
    <section className={cx("relative overflow-hidden rounded-[12px] bg-group p-5 text-ink", className)}>
      <div className="relative flex h-full flex-col justify-between">{children}</div>
    </section>
  );
}

/** A group of related controls, for settings-like screens; the only group on a page needs no title. `hint` explains it behind an icon; `description` is
 *  for what has to be read before using the group (consent, where data goes). */
export function Section({ title, hint, description, actions, children, className }: { title?: ReactNode; hint?: string; description?: ReactNode; actions?: ReactNode; children: ReactNode; className?: string }) {
  return (
    <section className={cx("mb-8", className)}>
      {(title || description || actions) && (
        <div className="mb-2 flex flex-wrap items-end justify-between gap-4 px-1">
          <div>
            {title && <h2 className="sz-title flex items-center gap-0.5">{title}{hint && <Hint text={hint} />}</h2>}
            {description && <p className={cx("text-[13px] text-muted", !!title && "mt-0.5")}>{description}</p>}
          </div>
          {actions && <div className="flex items-center gap-2">{actions}</div>}
        </div>
      )}
      <div className="overflow-hidden rounded-[12px] bg-group py-1">{children}</div>
    </section>
  );
}

/** One setting: what it is on the left, its control on the right. `hint` explains it behind an icon; `description` is
 *  for a state the person has to act on, or what they must know before switching it on. */
export function SettingRow({ title, hint, description, control, children }: { title: ReactNode; hint?: string; description?: ReactNode; control?: ReactNode; children?: ReactNode }) {
  return (
    <div className="px-4 py-2">
      <div className="flex min-h-8 items-center gap-3">
        <div className="min-w-0 flex-1">
          <div className="text-[13.5px] font-medium text-ink">{title}{hint && <Hint text={hint} className="ml-0.5" />}</div>
          {description && <div className="mt-0.5 text-[12.5px] leading-[1.45] text-muted">{description}</div>}
        </div>
        {control && <div className="flex shrink-0 items-center gap-2">{control}</div>}
      </div>
      {children && <div className="mt-2">{children}</div>}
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
    <div className={cx("flex items-start gap-3 rounded-[10px] px-4 py-3 text-ink-2", tones[tone])}>
      <div className="min-w-0 flex-1 self-center text-[13.5px]">
        {title && <div className="font-semibold text-ink">{title}</div>}
        {children && <div className={title ? "mt-0.5" : undefined}>{children}</div>}
      </div>
      {action && <div className="shrink-0 self-center">{action}</div>}
    </div>
  );
}
