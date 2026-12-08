import { useEffect, useRef, useState, type ReactNode } from "react";
import { cx } from "./cx";
import { usePresence } from "./Presence";

type MenuItem = { label: ReactNode; icon?: ReactNode; onSelect: () => void; danger?: boolean; disabled?: boolean } | "separator";

/** A small popover menu opened from `trigger`. */
export function Menu({ trigger, items }: { trigger: (open: () => void, isOpen: boolean) => ReactNode; items: MenuItem[] }) {
  const [open, setOpen] = useState(false);
  const root = useRef<HTMLDivElement>(null);
  // It leaves with its opening pop played backwards, faster and easing in.
  const { shown, closing } = usePresence(open, 110);
  /** Closes the menu and puts focus back on what opened it (the first control in the root), so the keyboard carries
   *  on from there instead of from the top of the page. */
  const dismiss = () => {
    const inside = root.current?.contains(document.activeElement);
    setOpen(false);
    if (inside) root.current?.querySelector<HTMLElement>("button, [tabindex]")?.focus();
  };
  const dismissRef = useRef(dismiss);
  dismissRef.current = dismiss;
  useEffect(() => {
    if (!open) return;
    // A click elsewhere takes focus where it lands; Escape hands it back to the trigger.
    const close = (event: MouseEvent) => { if (!root.current?.contains(event.target as Node)) setOpen(false); };
    const key = (event: KeyboardEvent) => { if (event.key === "Escape") dismissRef.current(); };
    window.addEventListener("mousedown", close);
    window.addEventListener("keydown", key);
    return () => { window.removeEventListener("mousedown", close); window.removeEventListener("keydown", key); };
  }, [open]);
  return (
    <div ref={root} className="relative inline-block">
      {trigger(() => setOpen(value => !value), open)}
      {shown && (
        <div
          role="menu"
          inert={closing || undefined}
          className={cx("sz-glass shadow-pop absolute top-full right-0 z-40 mt-1 min-w-48 rounded-[10px] p-1", closing && "pointer-events-none")}
          style={{ animation: closing ? "sz-pop-out 110ms cubic-bezier(0.4, 0, 1, 1) forwards" : "sz-pop 140ms var(--ease-out-soft)" }}
        >
          {items.map((item, index) => item === "separator" ? <div key={index} className="mx-1 my-1 h-px bg-line" /> : (
            <button
              key={index}
              type="button"
              role="menuitem"
              disabled={item.disabled}
              onClick={() => { dismiss(); item.onSelect(); }}
              className={cx("flex h-8 w-full items-center gap-2 rounded-[6px] px-2.5 text-left text-[13.5px] transition-colors duration-100 disabled:opacity-40", item.danger ? "text-danger hover:bg-danger-tint" : "text-ink hover:bg-tint")}
            >
              {item.icon && <span className="flex shrink-0 text-muted">{item.icon}</span>}
              {item.label}
            </button>
          ))}
        </div>
      )}
    </div>
  );
}
