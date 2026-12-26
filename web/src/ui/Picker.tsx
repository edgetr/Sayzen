import { useEffect, useLayoutEffect, useRef, useState, type CSSProperties, type KeyboardEvent } from "react";
import { createPortal } from "react-dom";
import { RiArrowDownSLine, RiCheckLine } from "@remixicon/react";
import { cx } from "./cx";
import { field } from "./Field";
import { usePresence } from "./Presence";

type PickerOption = { value: string; label: string };

/** A select whose less wanted options wait behind one row ("See more"), which a native menu can't do. It looks like
 *  the other fields; its list floats over the page, so a section's edge doesn't cut it off. */
export function Picker({ label, value, groups, more, onChange, disabled, className }: {
  label: string; value: string; groups: { label?: string; options: PickerOption[] }[];
  more?: { label: string; options: PickerOption[] }; onChange: (value: string) => void; disabled?: boolean; className?: string;
}) {
  const [open, setOpen] = useState(false);
  const [expanded, setExpanded] = useState(false);
  const [place, setPlace] = useState<CSSProperties>();
  const trigger = useRef<HTMLButtonElement>(null);
  const list = useRef<HTMLDivElement>(null);
  const { shown, closing } = usePresence(open, 110);
  const current = groups.flatMap(group => group.options).find(item => item.value === value);

  const show = () => {
    const box = trigger.current!.getBoundingClientRect();
    const below = window.innerHeight - box.bottom - 16, above = box.top - 16;
    const up = below < 240 && above > below;
    setPlace({ left: box.left, minWidth: box.width, maxHeight: Math.min(360, up ? above : below), ...(up ? { bottom: window.innerHeight - box.top + 4 } : { top: box.bottom + 4 }) });
    setExpanded(false);
    setOpen(true);
  };
  const dismiss = () => { setOpen(false); trigger.current?.focus(); };
  const rows = () => [...(list.current?.querySelectorAll<HTMLButtonElement>("button") ?? [])];

  // Opens on the chosen row; the rows "See more" brings in take the focus it had.
  useLayoutEffect(() => { if (open) (list.current?.querySelector<HTMLElement>('[aria-checked="true"]') ?? rows()[0])?.focus(); }, [open]);
  useLayoutEffect(() => { if (expanded) list.current?.querySelector<HTMLElement>("[data-more] button")?.focus(); }, [expanded]);
  useEffect(() => {
    if (!open) return;
    const inside = (event: Event) => event.target instanceof Node && (list.current?.contains(event.target) || trigger.current?.contains(event.target));
    const close = (event: Event) => { if (!inside(event)) setOpen(false); };
    window.addEventListener("mousedown", close);
    window.addEventListener("scroll", close, true);
    window.addEventListener("resize", close);
    window.addEventListener("blur", close);
    return () => {
      window.removeEventListener("mousedown", close);
      window.removeEventListener("scroll", close, true);
      window.removeEventListener("resize", close);
      window.removeEventListener("blur", close);
    };
  }, [open]);

  const key = (event: KeyboardEvent) => {
    const all = rows(), at = all.indexOf(document.activeElement as HTMLButtonElement);
    const to = { ArrowDown: Math.min(at + 1, all.length - 1), ArrowUp: Math.max(at - 1, 0), Home: 0, End: all.length - 1 }[event.key];
    if (to !== undefined) { event.preventDefault(); all[to]?.focus(); }
    else if (event.key === "Escape" || event.key === "Tab") { event.preventDefault(); event.stopPropagation(); dismiss(); }
  };
  const row = "flex h-8 w-full shrink-0 items-center gap-2 rounded-[6px] pr-3 pl-2 text-left text-[13.5px] transition-colors duration-100 hover:bg-tint focus-visible:bg-tint focus-visible:-outline-offset-2";
  const option = (item: PickerOption) => (
    <button key={item.value} type="button" role="menuitemradio" aria-checked={item.value === value} tabIndex={-1} className={cx(row, "text-ink")}
      onClick={() => { dismiss(); if (item.value !== value) onChange(item.value); }}>
      <span className="flex w-4 shrink-0">{item.value === value && <RiCheckLine size={16} />}</span>
      <span className="truncate">{item.label}</span>
    </button>
  );
  return (
    <span className={cx("relative inline-block w-full", className)}>
      <button ref={trigger} type="button" aria-label={current ? `${label}: ${current.label}` : label} aria-haspopup="menu" aria-expanded={open} disabled={disabled}
        onClick={() => (open ? dismiss() : show())}
        onKeyDown={event => { if (!open && (event.key === "ArrowDown" || event.key === "ArrowUp")) { event.preventDefault(); show(); } }}
        className={cx(field, "block h-9 truncate pr-8 pl-3 text-left")}>
        {current?.label}
      </button>
      <RiArrowDownSLine size={16} className="pointer-events-none absolute top-1/2 right-2.5 -translate-y-1/2 text-muted" />
      {shown && createPortal(
        <div ref={list} role="menu" aria-label={label} inert={closing || undefined} onKeyDown={key}
          className={cx("sz-glass shadow-pop fixed z-40 flex max-w-[calc(100vw-32px)] flex-col overflow-y-auto rounded-[10px] p-1", closing && "pointer-events-none")}
          style={{ ...place, animation: closing ? "sz-pop-out 110ms cubic-bezier(0.4, 0, 1, 1) forwards" : "sz-pop 140ms var(--ease-out-soft)" }}>
          {groups.map((group, index) => group.options.length > 0 && (
            <div key={group.label ?? index} role="group" aria-label={group.label}>
              {group.label && <div className="sz-label px-2 pt-2 pb-1">{group.label}</div>}
              {group.options.map(option)}
            </div>
          ))}
          {more && more.options.length > 0 && <>
            <div role="separator" className="mx-1 my-1 h-px shrink-0 bg-line" />
            {expanded
              ? <div role="group" aria-label={more.label} data-more>{more.options.map(option)}</div>
              : <button type="button" role="menuitem" tabIndex={-1} className={cx(row, "text-muted")} onClick={() => setExpanded(true)}><span className="w-4 shrink-0" />{more.label}</button>}
          </>}
        </div>, document.body)}
    </span>
  );
}
