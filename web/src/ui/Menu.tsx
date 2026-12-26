import { useEffect, useLayoutEffect, useRef, useState, type KeyboardEvent, type ReactNode } from "react";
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
  const fromEnd = useRef(false);
  const enabled = () => [...(root.current?.querySelectorAll<HTMLButtonElement>('[role="menuitem"]:enabled') ?? [])];
  useLayoutEffect(() => {
    if (open) enabled().at(fromEnd.current ? -1 : 0)?.focus();
    fromEnd.current = false;
  }, [open]);
  useEffect(() => {
    if (!open) return;
    const outside = (event: Event) => { if (!root.current?.contains(event.target as Node)) setOpen(false); };
    window.addEventListener("mousedown", outside);
    window.addEventListener("focusin", outside);
    return () => { window.removeEventListener("mousedown", outside); window.removeEventListener("focusin", outside); };
  }, [open]);

  const keyDown = (event: KeyboardEvent) => {
    if (event.altKey || event.ctrlKey || event.metaKey) return;
    if (!open) {
      if (event.key !== "ArrowDown" && event.key !== "ArrowUp") return;
      event.preventDefault();
      fromEnd.current = event.key === "ArrowUp";
      setOpen(true);
      return;
    }
    // Holding Enter to open the menu must not immediately invoke its first action.
    if (event.key === "Enter" && event.repeat) { event.preventDefault(); return; }
    if (event.key === "Tab") {
      // Let the browser move from the trigger to its next or previous neighbor.
      dismiss();
      return;
    }
    const rows = enabled();
    const index = rows.indexOf(document.activeElement as HTMLButtonElement);
    switch (event.key) {
      case "Escape": event.stopPropagation(); dismiss(); break;
      case "ArrowDown": (rows[index + 1] ?? rows[0])?.focus(); break;
      case "ArrowUp": (index > 0 ? rows[index - 1] : rows.at(-1))?.focus(); break;
      case "Home": rows[0]?.focus(); break;
      case "End": rows.at(-1)?.focus(); break;
      default: return;
    }
    event.preventDefault();
  };
  return (
    <div ref={root} className="relative inline-block" onKeyDown={keyDown}>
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
              tabIndex={-1}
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
