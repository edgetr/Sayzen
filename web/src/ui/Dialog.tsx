import { RiCloseLine } from "@remixicon/react";
import { useEffect, useId, useRef, type ReactNode } from "react";
import { createPortal } from "react-dom";
import { useTranslation } from "react-i18next";
import { cx } from "./cx";
import { IconButton } from "./Button";
import { useLast, usePresence } from "./Presence";

/** Open dialogs, newest last: Escape closes only the top one (a confirmation over an editor, say). */
const stack: object[] = [];

/** A closing sheet is inert and no longer owns navigation. */
export function hasOpenDialog() {
  return stack.length > 0;
}

const FOCUSABLE = "a[href], button:not([disabled]), input:not([disabled]), textarea:not([disabled]), select:not([disabled]), [contenteditable=\"true\"], [tabindex]:not([tabindex=\"-1\"])";

/** A modal sheet over the window. Escape and a click outside close it; Tab stays inside it. */
export function Dialog({ open, onClose, title, description, children, actions, width = 520 }: {
  open: boolean; onClose: () => void; title: ReactNode; description?: ReactNode; children?: ReactNode; actions?: ReactNode; width?: number;
}) {
  const { t } = useTranslation("app");
  const panel = useRef<HTMLDivElement>(null);
  const titleId = useId();
  // Read through a ref so a new onClose each render does not refocus the first field.
  const close = useRef(onClose);
  close.current = onClose;
  useEffect(() => {
    if (!open) return;
    const previous = document.activeElement as HTMLElement | null;
    // The first field or action; with neither (a picture), the close button, so focus is never left behind the scrim.
    const first = panel.current?.querySelector<HTMLElement>("input, textarea, select, button:not([data-close])") ?? panel.current?.querySelector<HTMLElement>("[data-close]");
    first?.focus();
    const token = {};
    stack.push(token);
    const key = (event: KeyboardEvent) => {
      if (stack.at(-1) !== token) return;
      if (event.key === "Escape") { event.stopPropagation(); close.current(); return; }
      if (event.key !== "Tab" || !panel.current) return;
      // Tab walks the dialog's own controls and wraps at either end, never into the page behind the scrim.
      const items = [...panel.current.querySelectorAll<HTMLElement>(FOCUSABLE)].filter(item => item.tabIndex >= 0 && !item.closest("[inert]") && item.getClientRects().length > 0);
      const edge = event.shiftKey ? items[0] : items.at(-1);
      const active = document.activeElement;
      if (items.length && active !== edge && panel.current.contains(active)) return;
      event.preventDefault();
      (event.shiftKey ? items.at(-1) : items[0])?.focus();
    };
    window.addEventListener("keydown", key, true);
    return () => { window.removeEventListener("keydown", key, true); stack.splice(stack.indexOf(token), 1); previous?.focus?.(); };
  }, [open]);
  // Closing plays the opening pop backwards, faster and easing in, over what the dialog last showed (callers often
  // clear what it shows as they close it). Focus has already gone back by then.
  const { shown, closing } = usePresence(open, 140);
  const view = useLast({ title, description, children, actions }, open);
  if (!shown) return null;
  return createPortal(
    <div className={cx("sz-scrim fixed inset-0 z-50 flex items-center justify-center p-6", closing && "pointer-events-none")} inert={closing || undefined}
      style={{ animation: closing ? "sz-fade-out 140ms linear forwards" : "sz-fade 160ms ease-out" }} onMouseDown={event => { if (event.target === event.currentTarget) onClose(); }}>
      <div ref={panel} role="dialog" aria-modal="true" aria-labelledby={titleId} className="sz-glass shadow-pop flex max-h-full w-full flex-col overflow-hidden rounded-[14px]"
        style={{ maxWidth: width, animation: closing ? "sz-pop-out 120ms cubic-bezier(0.4, 0, 1, 1) forwards" : "sz-pop 180ms var(--ease-out-soft)" }}>
        <div className="flex items-start justify-between gap-4 px-5 pt-4">
          <div>
            <h2 id={titleId} className="pt-1 text-[16px] leading-[1.35] font-semibold text-ink">{view.title}</h2>
            {view.description && <p className="mt-1 text-[13.5px] leading-[1.5] text-muted">{view.description}</p>}
          </div>
          <IconButton label={t("actions.close")} data-close onClick={onClose} className="-mr-1.5"><RiCloseLine size={18} /></IconButton>
        </div>
        {view.children && <div className="min-h-0 overflow-y-auto px-5 pt-4 pb-1">{view.children}</div>}
        {view.actions && <div className="flex items-center justify-end gap-2 px-5 py-4">{view.actions}</div>}
      </div>
    </div>,
    document.body,
  );
}
