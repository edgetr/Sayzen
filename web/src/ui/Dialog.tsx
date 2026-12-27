import { RiCloseLine } from "@remixicon/react";
import { useEffect, useId, useRef, type ReactNode } from "react";
import { createPortal } from "react-dom";
import { useTranslation } from "react-i18next";
import { cx } from "./cx";
import { IconButton } from "./Button";
import { useLast, usePresence } from "./Presence";

/** Open dialogs, newest last: Escape closes only the top one (a confirmation over an editor, say). */
const stack: HTMLElement[] = [];

/** A closing sheet is inert and no longer owns navigation. */
export function hasOpenDialog() {
  return stack.length > 0;
}

const FOCUSABLE = "a[href], button:not([disabled]), input:not([disabled]), textarea:not([disabled]), select:not([disabled]), [contenteditable=\"true\"], [tabindex]:not([tabindex=\"-1\"])";

function isTabStop(item: HTMLElement) {
  return item.tabIndex >= 0 && !item.matches(":disabled") && !item.closest("[inert]") && item.getClientRects().length > 0;
}

function focusFirst(panel: HTMLElement) {
  const items = [...panel.querySelectorAll<HTMLElement>(FOCUSABLE)];
  (items.find(item => !item.hasAttribute("data-close") && isTabStop(item)) ?? items.find(isTabStop))?.focus();
}

/** A modal sheet over the window. Escape and a click outside close it; Tab stays inside it. */
export function Dialog({ open, onClose, title, description, children, actions, width = 520 }: {
  open: boolean; onClose: () => void; title: ReactNode; description?: ReactNode; children?: ReactNode; actions?: ReactNode; width?: number;
}) {
  const { t } = useTranslation("app");
  const panel = useRef<HTMLDivElement>(null);
  const titleId = useId();
  const descriptionId = useId();
  // Read through a ref so a new onClose each render does not refocus the first field.
  const close = useRef(onClose);
  close.current = onClose;
  useEffect(() => {
    const sheet = panel.current;
    if (!open || !sheet) return;
    const previous = document.activeElement as HTMLElement | null;
    stack.push(sheet);
    focusFirst(sheet);
    const key = (event: KeyboardEvent) => {
      if (stack.at(-1) !== sheet || event.isComposing) return;
      // A nested picker or menu owns these keys until it closes.
      if (event.target instanceof Element && event.target.closest('[role="menu"]')) return;
      if (event.key === "Escape") { event.stopPropagation(); close.current(); return; }
      if (event.key !== "Tab" || event.ctrlKey || event.metaKey) return;
      // WebKit can skip buttons entirely, so waiting for focus to reach an edge lets
      // Shift+Tab from Cancel land in the page underneath the sheet.
      event.preventDefault();
      const items = [...sheet.querySelectorAll<HTMLElement>(FOCUSABLE)];
      if (event.shiftKey) items.reverse();
      const index = items.indexOf(document.activeElement as HTMLElement);
      // Check visibility only as far as the next stop, even in a long import preview.
      for (let step = 1; step <= items.length; step++) {
        const item = items[(index + step) % items.length];
        if (isTabStop(item)) { item.focus(); break; }
      }
    };
    // Capture before the shortcut recorder can swallow Escape.
    window.addEventListener("keydown", key, true);
    return () => { window.removeEventListener("keydown", key, true); stack.splice(stack.indexOf(sheet), 1); previous?.focus?.(); };
  }, [open]);
  // Loading can disable the active button or replace the focused field. Keep the keyboard
  // inside the top sheet without moving it when a field is still being edited.
  useEffect(() => {
    const sheet = panel.current;
    if (!open || !sheet || stack.at(-1) !== sheet) return;
    const active = document.activeElement;
    if (active === document.body || (sheet.contains(active) && active?.matches(":disabled"))) focusFirst(sheet);
  });
  // Closing plays the opening pop backwards, faster and easing in, over what the dialog last showed (callers often
  // clear what it shows as they close it). Focus has already gone back by then.
  const { shown, closing } = usePresence(open, 140);
  const view = useLast({ title, description, children, actions }, open);
  if (!shown) return null;
  return createPortal(
    <div className={cx("sz-scrim fixed inset-0 z-50 flex items-center justify-center p-6", closing && "pointer-events-none")} inert={closing || undefined}
      style={{ animation: closing ? "sz-fade-out 140ms linear forwards" : "sz-fade 160ms ease-out" }} onMouseDown={event => { if (event.target === event.currentTarget) onClose(); }}>
      <div ref={panel} role="dialog" aria-modal="true" aria-labelledby={titleId} aria-describedby={view.description ? descriptionId : undefined}
        className="sz-glass shadow-pop flex max-h-full w-full flex-col overflow-hidden rounded-[14px]"
        style={{ maxWidth: width, animation: closing ? "sz-pop-out 120ms cubic-bezier(0.4, 0, 1, 1) forwards" : "sz-pop 180ms var(--ease-out-soft)" }}>
        <div className="flex items-start justify-between gap-4 px-5 pt-4">
          <div>
            <h2 id={titleId} className="pt-1 text-[16px] leading-[1.35] font-semibold text-ink">{view.title}</h2>
            {view.description && <p id={descriptionId} className="mt-1 text-[13.5px] leading-[1.5] text-muted">{view.description}</p>}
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
