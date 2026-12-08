import { RiCheckboxCircleLine, RiCloseLine, RiErrorWarningLine, RiInformationLine } from "@remixicon/react";
import { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { useTranslation } from "react-i18next";
import { LEAVE_MS, useToastStack } from "@/lib/toastStack";

type Tone = "info" | "success" | "danger";
type Content = { tone: Tone; title: ReactNode; description?: ReactNode };
type ToastItem = Content & { key: string; same?: string; version: number; leaving?: boolean };
type Notify = (toast: { title: ReactNode; description?: ReactNode; tone?: Tone; duration?: number }) => void;

const ToastContext = createContext<Notify>(() => {});
const MAX_SHOWN = 3;
let serial = 0;

/** Toasts with the same tone and words are the same toast: a repeat refreshes the shown one instead of stacking. */
function sameness({ tone, title, description }: Content) {
  const plain = (value: ReactNode) => value === undefined || typeof value === "string" || typeof value === "number";
  return plain(title) && plain(description) ? JSON.stringify([tone, title, description ?? null]) : undefined;
}

/** In-window notifications at the bottom right. Use `useToast()` to show one. */
export function ToastProvider({ children }: { children: ReactNode }) {
  const { t } = useTranslation("app");
  // The list lives in a ref, so a repeat finds the toast it refreshes at once; state mirrors it for rendering.
  const list = useRef<ToastItem[]>([]);
  const [toasts, setToasts] = useState<ToastItem[]>([]);
  const timers = useRef(new Map<string, number>());
  const { stack, register, measure } = useToastStack(toasts);

  const commit = useCallback((next: ToastItem[], moved = true) => {
    if (moved) measure();
    list.current = next;
    setToasts(next);
  }, [measure]);
  // A leaving toast stays in the list (held where it was) until its exit has played.
  const retire = useCallback((keys: Set<string>) => {
    for (const key of keys) { window.clearTimeout(timers.current.get(key)); timers.current.delete(key); }
    commit(list.current.map(toast => (keys.has(toast.key) && !toast.leaving ? { ...toast, leaving: true } : toast)));
    window.setTimeout(() => commit(list.current.filter(toast => !keys.has(toast.key)), false), LEAVE_MS);
  }, [commit]);
  const dismiss = useCallback((key: string) => retire(new Set([key])), [retire]);
  const schedule = useCallback((key: string, duration: number) => {
    window.clearTimeout(timers.current.get(key));
    timers.current.set(key, window.setTimeout(() => dismiss(key), duration));
  }, [dismiss]);

  const notify = useCallback<Notify>(({ title, description, tone = "info", duration = 4500 }) => {
    const content: Content = { tone, title, description };
    const same = sameness(content);
    const live = list.current.filter(toast => !toast.leaving);
    const existing = same === undefined ? undefined : live.find(toast => toast.same === same);
    if (existing) {
      commit(list.current.map(toast => (toast === existing ? { ...existing, version: existing.version + 1 } : toast)));
      schedule(existing.key, duration);
      return;
    }
    const key = `toast-${++serial}`;
    commit([...list.current, { ...content, key, same, version: 1 }]);
    schedule(key, duration);
    // At most three: the oldest leaves when a fourth arrives.
    const over = live.length + 1 - MAX_SHOWN;
    if (over > 0) retire(new Set(live.slice(0, over).map(toast => toast.key)));
  }, [commit, retire, schedule]);
  useEffect(() => { const pending = timers.current; return () => pending.forEach(timer => window.clearTimeout(timer)); }, []);

  const icons = useMemo(() => ({
    info: <RiInformationLine size={16} className="text-muted" />,
    success: <RiCheckboxCircleLine size={16} className="text-success" />,
    danger: <RiErrorWarningLine size={16} className="text-danger" />,
  }), []);
  return (
    <ToastContext.Provider value={notify}>
      {children}
      <div ref={stack} className="pointer-events-none fixed right-5 bottom-5 isolate z-[60] flex w-[340px] flex-col gap-2" aria-live="polite">
        {toasts.map(toast => (
          <div key={toast.key} ref={register(toast.key)}>
            <div className="sz-glass shadow-pop pointer-events-auto relative flex items-start gap-2.5 rounded-[10px] px-3.5 py-3">
              <span className="mt-[2px] flex">{icons[toast.tone]}</span>
              <div className="min-w-0 flex-1 text-[13.5px] leading-[1.45]">
                <div className="font-semibold text-ink">{toast.title}</div>
                {toast.description && <div className="mt-0.5 text-muted">{toast.description}</div>}
              </div>
              <button type="button" aria-label={t("actions.dismiss")} onClick={() => dismiss(toast.key)} className="-mr-1 flex size-5 items-center justify-center rounded-[5px] text-faint transition-colors hover:bg-tint hover:text-ink"><RiCloseLine size={14} /></button>
              <i data-rim aria-hidden className="pointer-events-none absolute inset-0 rounded-[inherit] opacity-0 shadow-[inset_0_0_0_1.5px_var(--color-accent)]" />
            </div>
          </div>
        ))}
      </div>
    </ToastContext.Provider>
  );
}

export const useToast = () => useContext(ToastContext);
