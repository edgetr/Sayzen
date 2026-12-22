import { forwardRef, type InputHTMLAttributes, type ReactNode, type SelectHTMLAttributes, type TextareaHTMLAttributes } from "react";
import { RiArrowDownSLine, RiSearchLine } from "@remixicon/react";
import { cx } from "./cx";

/** What every field looks like. */
export const field = "w-full rounded-[8px] border border-line-strong bg-raised text-[13.5px] text-ink placeholder:text-faint transition-[border-color,box-shadow] duration-150 focus:border-accent focus:shadow-[0_0_0_3px_color-mix(in_oklab,var(--color-accent)_18%,transparent)] focus:outline-none focus-visible:outline-none disabled:opacity-60";

export const TextField = forwardRef<HTMLInputElement, InputHTMLAttributes<HTMLInputElement>>(function TextField({ className, ...props }, ref) {
  return <input ref={ref} spellCheck={false} autoComplete="off" className={cx(field, "h-9 px-3", className)} {...props} />;
});

export const TextArea = forwardRef<HTMLTextAreaElement, TextareaHTMLAttributes<HTMLTextAreaElement>>(function TextArea({ className, ...props }, ref) {
  return <textarea ref={ref} className={cx(field, "min-h-24 resize-y px-3 py-2 leading-relaxed", className)} {...props} />;
});

export function SearchField({ className, ...props }: InputHTMLAttributes<HTMLInputElement>) {
  return (
    <label className={cx("relative block", className)}>
      <RiSearchLine size={15} className="pointer-events-none absolute top-1/2 left-2.5 -translate-y-1/2 text-faint" />
      <input type="search" spellCheck={false} autoComplete="off" className={cx(field, "h-9 pr-3 pl-8")} {...props} />
    </label>
  );
}

type SelectOption = { value: string; label: string; disabled?: boolean };

/** A native select styled like the other fields. Options can be grouped with `groups`. */
export function Select({ options, groups, className, ...props }: SelectHTMLAttributes<HTMLSelectElement> & { options?: SelectOption[]; groups?: { label: string; options: SelectOption[] }[] }) {
  const option = (item: SelectOption) => <option key={item.value} value={item.value} disabled={item.disabled}>{item.label}</option>;
  return (
    <span className={cx("relative inline-block w-full", className)}>
      <select className={cx(field, "h-9 appearance-none pr-8 pl-3")} {...props}>
        {options?.map(option)}
        {groups?.map(group => group.options.length > 0 && <optgroup key={group.label} label={group.label}>{group.options.map(option)}</optgroup>)}
      </select>
      <RiArrowDownSLine size={16} className="pointer-events-none absolute top-1/2 right-2.5 -translate-y-1/2 text-muted" />
    </span>
  );
}

/** A labelled form field with an optional hint or error underneath. */
export function FormField({ label, hint, error, children }: { label: ReactNode; hint?: ReactNode; error?: ReactNode; children: ReactNode }) {
  return (
    <label className="flex flex-col gap-1.5">
      <span className="sz-label">{label}</span>
      {children}
      {error ? <span className="text-[12.5px] text-danger">{error}</span> : hint ? <span className="text-[12.5px] text-muted">{hint}</span> : null}
    </label>
  );
}
