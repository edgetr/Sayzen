import {
  RiAlignLeft, RiBarChartBoxLine, RiBookOpenLine, RiCheckLine, RiCommandLine, RiFileTextLine, RiHistoryLine, RiHome5Line,
  RiSearchLine, RiSettings3Line, RiTerminalBoxLine, RiTextSnippet, type RemixiconComponentType,
} from "@remixicon/react";
import { useEffect, useLayoutEffect, useRef, useState, type CSSProperties } from "react";
import { useTranslation } from "react-i18next";
import icon from "@/assets/icon.png";
import { invoke, listen, platform, primaryShortcut } from "@/lib/bridge";
import { useNative } from "@/lib/useNative";
import { Kbd, cx, play, usePresence } from "@/ui";
import { useWindowGlass } from "./glass";
import { navGroups, numberedScreens, useNavigation, type Screen } from "./navigation";
import { preloadScreen } from "./pages";
import { openPalette } from "./Palette";
import { useSayzenState } from "./state";

/** ⌘ on a Mac, Ctrl on Windows: the key the numbered rows, Settings and Search answer to (App.tsx, Palette.tsx). */
const modifier = () => (platform() === "windows" ? "Ctrl " : "⌘");

/** Each screen's line icon, in one aligned column with Search and Settings. */
const icons: Record<Screen, RemixiconComponentType> = {
  home: RiHome5Line,
  notes: RiFileTextLine,
  agents: RiTerminalBoxLine,
  dictionary: RiBookOpenLine,
  snippets: RiTextSnippet,
  formatting: RiAlignLeft,
  commands: RiCommandLine,
  history: RiHistoryLine,
  insights: RiBarChartBoxLine,
  settings: RiSettings3Line,
};

const row = "flex h-8 w-full items-center gap-2.5 rounded-[8px] px-2.5 text-left text-[13.5px] font-medium transition-colors duration-150";

/** One row: its icon and its name, the current screen's on a quiet fill. A numbered row answers to ⌘1 to ⌘9 (shown
 *  in its tooltip); Settings to ⌘,. Pointing at or focusing a row fetches its screen's code ahead of the click. */
function NavItem({ screen, number }: { screen: Screen; number?: number }) {
  const { t } = useTranslation("app");
  const { screen: current, go } = useNavigation();
  const active = current === screen;
  const shortcut = number ? `${modifier()}${number}` : `${modifier()},`;
  const Icon = icons[screen];
  const warm = () => preloadScreen(screen);
  return (
    <button
      type="button"
      onClick={() => go(screen)}
      onPointerEnter={warm}
      onFocus={warm}
      aria-current={active ? "page" : undefined}
      aria-keyshortcuts={primaryShortcut(number ? String(number) : ",")}
      title={`${t(`nav.${screen}`)} (${shortcut})`}
      className={cx(row, active ? "bg-tint-strong text-ink" : "text-ink-2 hover:bg-tint hover:text-ink")}
    >
      <Icon size={16} aria-hidden className={cx("shrink-0", active ? "text-ink" : "text-muted")} />
      <span className="min-w-0 flex-1 truncate">{t(`nav.${screen}`)}</span>
    </button>
  );
}

/** Opens the palette (⌘K): one field to go to a screen or find a note or something said. */
function SearchRow() {
  const { t } = useTranslation("app");
  return (
    <button type="button" onClick={openPalette} aria-keyshortcuts={primaryShortcut("K")}
      className={cx(row, "mb-3 shrink-0 text-ink-2 hover:bg-tint hover:text-ink")}>
      <RiSearchLine size={16} aria-hidden className="shrink-0 text-muted" />
      <span className="flex-1">{t("palette.search")}</span>
      <Kbd className="h-[20px] min-w-[20px] px-1 text-[10.5px]">{modifier()}K</Kbd>
    </button>
  );
}

/** What Sayzen is doing, in a word, at the sidebar's foot so it shows from every screen. It leads to Home. Its place is
 *  kept while Sayzen does nothing, so nothing moves. */
function StateLine() {
  const { t } = useTranslation("app");
  const { go } = useNavigation();
  const state = useSayzenState();
  if (!state) return <div className="h-8 shrink-0" />;
  return (
    <button type="button" onClick={() => go("home")} onPointerEnter={() => preloadScreen("home")} aria-live="polite"
      className="flex h-8 w-full shrink-0 items-center gap-1 rounded-[8px] px-2.5 text-left text-[12.5px] font-medium transition-colors duration-150 hover:bg-tint">
      <span className={cx("text-ink-2", state === "working" && "sz-shimmer")}
        style={state === "working" ? { "--sz-shimmer-ink": "var(--sz-ink-2)" } as CSSProperties : undefined}>
        {t(`state.${state}`)}
      </span>
    </button>
  );
}

/** WebCoordinator "get_update_status" and the "update-status-changed" event (UpdateAvailability.Status.payload). */
/** "version" starts one release's notes when the update spans several (ReleaseNotes.since in AppUpdater.swift). */
type ReleaseNote = { kind: "version" | "heading" | "item" | "text"; text: string };
type UpdatePhase = "idle" | "checking" | "current" | "available" | "downloading" | "ready" | "installing" | "failed";
type UpdateStatus = { phase?: UpdatePhase; available: boolean; version: string | null; notes?: ReleaseNote[]; progress?: number | null; message?: string | null };

/** What the update brings, from its release notes, shown while the pointer rests on the Update button. It rises
 *  8 px with its lines in order, 30 ms apart, and fades when the pointer leaves (`closing`). */
function UpdateNotes({ version, notes, closing }: { version: string | null; notes: ReleaseNote[]; closing: boolean }) {
  const { t } = useTranslation("app");
  const line = (index: number) => ({ animation: `sz-rise-4 220ms var(--ease-out-soft) ${40 + index * 30}ms both` });
  // One release needs no version line under the title; several are each named, newest first.
  const shown = notes.filter(note => note.kind === "version").length > 1 ? notes : notes.filter(note => note.kind !== "version");
  return (
    <div
      role="tooltip"
      id="sz-update-notes"
      className={cx("sz-glass shadow-pop absolute bottom-full left-0 z-40 mb-2 max-h-[min(420px,70vh)] w-[300px] overflow-y-auto rounded-[12px] p-4", closing && "pointer-events-none")}
      style={{ animation: closing ? "sz-fade-out 100ms linear forwards" : "sz-rise-8 220ms var(--ease-out-soft)" }}
    >
      <p className="text-[14px] leading-[1.35] font-semibold text-ink" style={line(0)}>
        {version ? t("update.notes_title", { version }) : t("update.notes_title_unknown")}
      </p>
      <div className="mt-2 flex flex-col gap-1.5">
        {shown.map((note, index) => note.kind === "version"
          ? <p key={index} className={cx("text-[13px] font-semibold text-ink", index > 0 && "pt-3")} style={line(index + 1)}>{note.text}</p>
          : note.kind === "heading"
          ? <p key={index} className={cx("sz-label", index > 0 && shown[index - 1].kind !== "version" && "pt-2")} style={line(index + 1)}>{note.text}</p>
          : <p key={index} className={cx("text-[13px] leading-[1.45]", note.kind === "item" ? "text-ink" : "text-ink-2")} style={line(index + 1)}>{note.text}</p>)}
      </div>
    </div>
  );
}

/** The download glyph as its arrow and its tray, so the arrow can drop once into the tray as the button arrives. */
function DownloadGlyph() {
  const arrow = useRef<SVGSVGElement>(null);
  useLayoutEffect(() => {
    const drop = play(arrow.current, [{ transform: "translateY(-4px)" }, { transform: "translateY(1px)", offset: 0.6 }, { transform: "none" }], { duration: 380, delay: 300 });
    return () => drop?.cancel();
  }, []);
  return (
    <span className="relative size-3.5 shrink-0" aria-hidden>
      <svg ref={arrow} viewBox="0 0 24 24" className="absolute inset-0 size-full fill-current"><path d="M13 10H18L12 16L6 10H11V3H13V10Z" /></svg>
      <svg viewBox="0 0 24 24" className="absolute inset-0 size-full fill-current"><path d="M4 19H20V12H22V20C22 20.5523 21.5523 21 21 21H3C2.44772 21 2 20.5523 2 20V12H4V19Z" /></svg>
    </span>
  );
}

/** Updates, in Sayzen's own window rather than Sparkle's (InAppUserDriver in AppUpdater.swift): "Checking" and "Up to
 *  date" after Check for Updates…, then Update, which restarts into a downloaded update (or downloads it first, with
 *  its progress). Resting on Update shows the notes of every release this Mac doesn't have yet. */
function UpdateButton() {
  const { t } = useTranslation("app");
  const { data: status, setData } = useNative<UpdateStatus>("get_update_status");
  const [showNotes, setShowNotes] = useState(false);
  const notesShown = usePresence(showNotes, 100);
  const hide = useRef<number | undefined>(undefined);
  useEffect(() => listen<UpdateStatus>("update-status-changed", value => { if (value) setData(value); }), [setData]);
  useEffect(() => () => window.clearTimeout(hide.current), []);
  const phase: UpdatePhase = status?.phase ?? (status?.available ? "ready" : "idle");
  if (!status || phase === "idle") return null;
  const notes = status.notes ?? [];
  const offered = phase === "available" || phase === "ready";
  const hasNotes = notes.length > 0 && (offered || phase === "downloading");
  // A short grace period lets the pointer travel from the button into the card to scroll it.
  const open = () => { if (!hasNotes) return; window.clearTimeout(hide.current); setShowNotes(true); };
  const close = () => { window.clearTimeout(hide.current); hide.current = window.setTimeout(() => setShowNotes(false), 140); };
  const shape = "inline-flex h-8 items-center gap-2 rounded-[8px] px-3 text-[13px] font-medium";
  const accent = cx(shape, "bg-accent text-on-accent transition-[filter] duration-150");
  const quiet = cx(shape, "border border-line bg-raised text-ink-2");

  let control;
  if (phase === "checking") control = <span className={quiet} role="status"><span className="sz-shimmer">{t("update.checking")}</span></span>;
  else if (phase === "current") control = <span className={quiet} role="status"><RiCheckLine size={14} className="text-success" aria-hidden />{t("update.current")}</span>;
  else if (phase === "failed") control = (
    <div className="flex flex-col items-start gap-1.5" role="alert">
      <span className="sz-status text-danger" title={t("update.failed_detail")}>{t("update.failed")}</span>
      <button type="button" className={cx(quiet, "hover:bg-tint")} onClick={() => invoke("check_for_updates_now").catch(() => {})}>{t("update.retry")}</button>
    </div>
  );
  else if (phase === "downloading" || phase === "installing") {
    const percent = status.progress == null ? null : Math.round(status.progress * 100);
    const words = phase === "installing" ? t("update.restarting") : percent == null ? t("update.downloading_unknown") : t("update.downloading", { percent });
    control = (
      <span className={cx(accent, "relative overflow-hidden")} role="status" aria-describedby={showNotes && hasNotes ? "sz-update-notes" : undefined}
        onFocus={open} onBlur={close} tabIndex={hasNotes ? 0 : undefined}>
        {/* How far the download has come, as the button filling. */}
        {percent != null && phase === "downloading" && <span aria-hidden className="absolute inset-y-0 left-0 bg-white/18 transition-[width] duration-300" style={{ width: `${percent}%` }} />}
        <span className="relative sz-shimmer" style={{ "--sz-shimmer-ink": "var(--sz-on-accent)" } as CSSProperties}>{words}</span>
      </span>
    );
  } else {
    const label = status.version ? t("update.label", { version: status.version }) : t("update.label_unknown");
    control = (
      <button
        type="button"
        onClick={() => { setShowNotes(false); invoke("install_update").catch(() => invoke("check_for_updates_now").catch(() => {})); }}
        onFocus={open}
        onBlur={close}
        onKeyDown={event => { if (event.key === "Escape") setShowNotes(false); }}
        aria-label={label}
        aria-describedby={showNotes && hasNotes ? "sz-update-notes" : undefined}
        className={cx(accent, "hover:brightness-[1.06]")}
      >
        <DownloadGlyph />
        {t("update.button")}
      </button>
    );
  }
  return (
    // It arrives quietly, a short fade, then the arrow drops once. It sits in the nav's empty stretch, 8px above the
    // state line (under it: the line's 32px and its 4px gap, Settings' 32px and the sidebar's 12px foot), so arriving
    // moves nothing: Settings stays where the pointer may be going. Not inside the nav, which scrolls and would clip
    // the release notes that open from it.
    <div className="absolute inset-x-3.5 bottom-[88px]" style={{ animation: "sz-arrive 240ms var(--ease-out-soft)" }} onMouseEnter={open} onMouseLeave={close}>
      {notesShown.shown && hasNotes && <UpdateNotes version={status.version} notes={notes} closing={notesShown.closing} />}
      {control}
    </div>
  );
}

/** The sidebar is a full-height column along the window's left edge. The paper beside it is drawn by a sibling of the
 * same size (.sz-window-paper), so native glass behind the page shows through only the sidebar. */
const panel = "w-[232px]";

export function Sidebar() {
  const aside = useRef<HTMLElement>(null);
  useWindowGlass("sidebar", aside);
  return (
    <>
    <div aria-hidden className={cx("sz-window-paper pointer-events-none absolute inset-y-0 left-0", panel)} />
    <aside ref={aside} className={cx("sz-sidebar relative z-20 flex shrink-0 flex-col px-3.5", panel)}>
      {/* Room for the window buttons; dragging here moves the window. */}
      <div className="h-[44px] shrink-0" data-drag />
      <div className="mb-4 flex items-center gap-2 px-1" data-drag>
        <img src={icon} alt="" className="size-6 rounded-[6px]" draggable={false} />
        <span className="text-[15px] font-semibold tracking-[-0.01em] text-ink">Sayzen</span>
      </div>
      {/* The groups are told apart by space alone. */}
      <nav className="-mx-1 flex min-h-0 flex-1 flex-col overflow-y-auto px-1">
        <SearchRow />
        {navGroups.map((group, index) => (
          <div key={group[0]} role="group" className={cx("flex flex-col gap-px", index > 0 && "mt-4")}>
            {group.map(item => <NavItem key={item} screen={item} number={numberedScreens.indexOf(item) + 1} />)}
          </div>
        ))}
        {/* Room for the update button, which lies over this stretch when one is waiting. */}
        <div className="min-h-16 flex-1" />
        <div className="mb-1"><StateLine /></div>
        <NavItem screen="settings" />
      </nav>
      <UpdateButton />
      <div className="h-3 shrink-0" />
    </aside>
    </>
  );
}
