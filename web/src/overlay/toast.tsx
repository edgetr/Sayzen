// Notifications in the bottom-right corner (native window "toast", Sources/Sayzen/ToastSurface.swift).
// Native decides what to show and sends "toast-show"; this page words, stacks, times and animates them,
// reports its height, and asks to be hidden when the last one has gone.
import { StrictMode, useCallback, useEffect, useLayoutEffect, useRef, useState } from "react";
import { createRoot } from "react-dom/client";
import { useTranslation } from "react-i18next";
import "@/lib/i18n";
import "./overlay.css";
import { invoke, listen } from "@/lib/bridge";
import { applyGlassLook } from "@/lib/glass";
import { LEAVE_MS, useToastStack } from "@/lib/toastStack";
import { useInterfaceLanguage } from "./language";

type Notice = { id: string; kind: string; variant: "info" | "error"; data: Record<string, unknown>; actions: string[]; durationMs: number };
type Shown = Notice & { key: string; leaving?: boolean; version: number };

const MAX_SHOWN = 4;
let serial = 0;

function parse(value: unknown): Notice | null {
  if (!value || typeof value !== "object") return null;
  const source = value as Record<string, unknown>;
  if (typeof source.id !== "string" || typeof source.kind !== "string") return null;
  return {
    id: source.id,
    kind: source.kind,
    variant: source.variant === "error" ? "error" : "info",
    data: source.data && typeof source.data === "object" ? (source.data as Record<string, unknown>) : {},
    actions: Array.isArray(source.actions) ? source.actions.filter((a): a is string => typeof a === "string") : [],
    durationMs: typeof source.durationMs === "number" && source.durationMs > 0 ? source.durationMs : 5000,
  };
}

function Toast({ notice, onDone }: { notice: Shown; onDone: (notice: Shown, action?: string) => void }) {
  const { t } = useTranslation("overlay");
  const [hovered, setHovered] = useState(false);
  const remaining = useRef(notice.durationMs);

  // The timer pauses while the pointer is over the notification, and restarts when native replaces it.
  useEffect(() => { remaining.current = notice.durationMs; }, [notice.version, notice.durationMs]);
  useEffect(() => {
    if (hovered || notice.leaving) return;
    const started = performance.now();
    const timer = setTimeout(() => onDone(notice), remaining.current);
    return () => { clearTimeout(timer); remaining.current -= performance.now() - started; };
  }, [hovered, notice, onDone]);

  // Native's text data fills the wording ({word}, {heard}, …).
  const values = Object.fromEntries(Object.entries(notice.data).filter(([, value]) => typeof value === "string"));
  const message = typeof notice.data.message === "string" && notice.data.message ? notice.data.message : "";
  const title = t(`toast.${notice.kind}_title`, values);
  const body = notice.kind === "dictation_failed" && message ? message : t(`toast.${notice.kind}_body`, values);
  return (
    <div
      className={`sz-toast${notice.variant === "error" ? " error" : ""}`}
      role={notice.variant === "error" ? "alert" : "status"}
      onMouseEnter={() => setHovered(true)}
      onMouseLeave={() => setHovered(false)}
      onClick={notice.actions.length ? undefined : () => onDone(notice)}
    >
      <p className="sz-toast-title">{title}</p>
      {body && <p className="sz-toast-body">{body}</p>}
      {notice.actions.length > 0 && (
        <div className="sz-actions">
          {notice.actions.map((action, index) => (
            <button key={action} type="button" className={`sz-button${index === 0 ? " primary" : ""}`} onClick={() => onDone(notice, action)}>
              {t(`toast.${action}`)}
            </button>
          ))}
        </div>
      )}
      <i className="sz-toast-rim" data-rim aria-hidden />
    </div>
  );
}

function Toasts() {
  useInterfaceLanguage();
  // The list lives in a ref, so timers and repeats see the latest one; state mirrors it for rendering.
  const list = useRef<Shown[]>([]);
  const [shown, setShown] = useState<Shown[]>([]);
  const { stack, register, measure, settledAt } = useToastStack(shown);
  const lastHeight = useRef(0);

  const commit = useCallback((next: Shown[], moved = true) => {
    if (moved) measure();
    list.current = next;
    setShown(next);
  }, [measure]);
  // A leaving notification stays in the list (held where it was) until its exit has played.
  const retire = useCallback((keys: Set<string>) => {
    commit(list.current.map(item => (keys.has(item.key) && !item.leaving ? { ...item, leaving: true } : item)));
    setTimeout(() => commit(list.current.filter(item => !keys.has(item.key)), false), LEAVE_MS);
  }, [commit]);

  useEffect(() => { invoke("mark_toast_webview_ready").catch(() => {}); }, []);
  useEffect(() => listen("toast-theme", value => {
    const { theme, accent, glass } = (value ?? {}) as { theme?: string; accent?: string; glass?: unknown };
    const root = document.documentElement;
    root.dataset.theme = theme === "light" ? "light" : "dark";
    if (accent) root.dataset.accent = accent;
    if (glass) applyGlassLook(glass, root);
  }), []);
  useEffect(() => listen("toast-dismiss", id => {
    const notice = list.current.find(item => item.id === id && !item.leaving);
    if (notice) retire(new Set([notice.key]));
  }), [retire]);
  useEffect(() => listen("toast-show", value => {
    const notice = parse(value);
    if (!notice) return;
    const live = list.current.filter(item => !item.leaving);
    // The same notification again keeps its place and restarts its timer.
    const same = live.find(item => item.id === notice.id);
    if (same) { commit(list.current.map(item => (item === same ? { ...notice, key: same.key, version: same.version + 1 } : item))); return; }
    commit([...list.current, { ...notice, key: `${notice.id}:${++serial}`, version: 1 }]);
    const over = live.length + 1 - MAX_SHOWN;
    if (over > 0) retire(new Set(live.slice(0, over).map(item => item.key)));
  }), [commit, retire]);

  const done = useCallback((notice: Shown, action?: string) => {
    if (action && action !== "dismiss") invoke("toast_action", { id: notice.id, action }).catch(() => {});
    else invoke("toast_dismissed", { id: notice.id }).catch(() => {});
    retire(new Set([notice.key]));
  }, [retire]);

  // The window is exactly as tall as the stack, so it never covers more of the screen than it shows. While a
  // notification leaves and the others glide down, it keeps its height (the stack is anchored at the bottom), and
  // shrinks once they have settled, so nothing above jumps.
  useLayoutEffect(() => {
    const element = stack.current;
    if (!element) return;
    let timer = 0;
    const report = () => {
      clearTimeout(timer);
      const measured = shown.length ? Math.ceil(element.getBoundingClientRect().height) : 0;
      const wait = settledAt() - performance.now();
      if (wait > 0) timer = window.setTimeout(report, wait + 20);
      const height = wait > 0 ? Math.max(measured, lastHeight.current) : measured;
      lastHeight.current = height;
      if (height > 0) invoke("resize_toast_overlay", { height }).catch(() => {});
      else invoke("hide_toast_overlay").catch(() => {});
    };
    report();
    const observer = new ResizeObserver(report);
    observer.observe(element);
    return () => { observer.disconnect(); clearTimeout(timer); };
  }, [shown, stack, settledAt]);

  return (
    <div className="sz-toasts" ref={stack}>
      {shown.map(notice => (
        <div key={notice.key} ref={register(notice.key)}>
          <Toast notice={notice} onDone={done} />
        </div>
      ))}
    </div>
  );
}

createRoot(document.getElementById("root")!).render(<StrictMode><Toasts /></StrictMode>);
