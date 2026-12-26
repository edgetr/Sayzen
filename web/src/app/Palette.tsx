import { RiSearchLine } from "@remixicon/react";
import { useCallback, useEffect, useId, useLayoutEffect, useMemo, useRef, useState, type KeyboardEvent as ReactKeyboardEvent, type ReactNode } from "react";
import { createPortal } from "react-dom";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke, platform } from "@/lib/bridge";
import { SessionPreview } from "@/screens/history/SessionPreview";
import type { Session } from "@/screens/history/model";
import type { Note, NoteItem } from "@/screens/notes/types";
import { Kbd, Spinner, cx, usePresence, useToast } from "@/ui";
import { numberedScreens, useNavigation, type Screen } from "./navigation";
import { limits, matches, rank } from "./paletteSearch";

/** Asks the palette to open, from anywhere in the main window (the sidebar's Search row). */
const openers = new Set<() => void>();
export function openPalette() { openers.forEach(open => open()); }

/** One thing the palette can open or do. `detail` says what kind of thing a search found, in words. */
type Item = { id: string; label: ReactNode; detail?: string; keys?: string[]; run: () => void };
type Group = { id: string; title: string; items: Item[] };

/** The notes as they were the last time the palette asked, shown at once while it asks again. */
let knownNotes: NoteItem[] | undefined;

/** The command palette: ⌘K (Ctrl+K on Windows) opens one field to go to any screen or Settings section, do a few
 *  things (add a word, snippet or formatting rule opens that screen's add dialog), see the notes worked on last, and
 *  find a note or something said. It only uses commands the screens already call (notes_list,
 *  search_transcripts, notes_create, assistant_voice_toggle, check_for_updates_now). ⌘1 to ⌘9 and ⌘, belong to
 *  App.tsx and close it on their way. */
export function Palette() {
  const { t, i18n } = useTranslation("app");
  const notify = useToast();
  const { screen, section, go } = useNavigation();
  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState("");
  const [active, setActive] = useState(0);
  const [notes, setNotes] = useState<NoteItem[] | undefined>(knownNotes);
  const [sessions, setSessions] = useState<{ query: string; items: Session[]; failed?: boolean } | null>(null);
  const input = useRef<HTMLInputElement>(null);
  const list = useRef<HTMLDivElement>(null);
  const returnTo = useRef<HTMLElement | null>(null);
  const listId = useId();
  const { shown, closing } = usePresence(open, 140);
  const mod = platform() === "windows" ? "Ctrl" : "⌘";

  const show = useCallback(() => {
    // A dialog already has the window: the palette stays out of its way (and out of its Escape). Its own panel,
    // still leaving after the last choice, doesn't count.
    if (document.querySelector('[role="dialog"][aria-modal="true"]:not([data-palette])')) return;
    returnTo.current = document.activeElement as HTMLElement | null;
    setQuery(""); setActive(0); setSessions(null); setOpen(true);
    invoke<NoteItem[]>("notes_list", {}).then(value => { if (Array.isArray(value)) { knownNotes = value; setNotes(value); } }, () => {});
  }, []);
  /** Closes it; focus goes back where it was unless what was chosen takes the person somewhere else. */
  const hide = useCallback((restore = true) => {
    setOpen(false);
    if (restore) returnTo.current?.focus?.();
    returnTo.current = null;
  }, []);

  useEffect(() => { openers.add(show); return () => { openers.delete(show); }; }, [show]);
  const openRef = useRef(open);
  openRef.current = open;
  useEffect(() => {
    const keyDown = (event: KeyboardEvent) => {
      if (!(event.metaKey || event.ctrlKey) || event.altKey || event.shiftKey || event.key.toLowerCase() !== "k") return;
      event.preventDefault();
      if (event.repeat) return;
      if (openRef.current) hide(); else show();
    };
    window.addEventListener("keydown", keyDown, true);
    return () => window.removeEventListener("keydown", keyDown, true);
  }, [show, hide]);
  useLayoutEffect(() => { if (open) input.current?.focus(); }, [open]);

  // History is searched by the engine, a moment after typing stops.
  const text = query.trim();
  useEffect(() => {
    if (!open || text.length < 2) { setSessions(null); return; }
    let cancelled = false;
    const timer = window.setTimeout(() => {
      invoke<Session[]>("search_transcripts", { query: text, limit: limits.history })
        .then(value => { if (!cancelled) setSessions({ query: text, items: Array.isArray(value) ? value : [] }); },
          () => { if (!cancelled) setSessions({ query: text, items: [], failed: true }); });
    }, 200);
    return () => { cancelled = true; window.clearTimeout(timer); };
  }, [open, text]);

  /** Opens a screen on one of its items. Asked for the item the screen was last sent to (the person has since moved
   *  on inside it), the screen would see no change: it is sent to the plain screen first, and to the item once that
   *  has been drawn. */
  const again = useRef<{ screen: Screen; id: string } | null>(null);
  const openOn = useCallback((target: Screen, id: string) => {
    if (screen === target && section === id) { again.current = { screen: target, id }; go(target); } else go(target, id);
  }, [screen, section, go]);
  useEffect(() => {
    const next = again.current;
    if (!next || section !== undefined) return;
    again.current = null;
    if (screen === next.screen) go(next.screen, next.id);
  }, [screen, section, go]);

  const groups = useMemo<Group[]>(() => {
    const leave = (work: () => void) => () => { hide(false); work(); };
    const screens = [...numberedScreens, "settings" as const].map((id, index) => ({
      id: `screen-${id}`, label: t(`nav.${id}`), keys: [mod, id === "settings" ? "," : String(index + 1)], run: leave(() => go(id)),
    }));
    const actions = [
      { id: "do-note", label: t("palette.actions.new_note"), run: leave(() => {
        invoke<Note>("notes_create", {}).then(note => go("notes", note.id), failure => notify({ tone: "danger", title: t("palette.failed"), description: errorMessage(failure) }));
      }) },
      { id: "do-word", label: t("palette.actions.add_word"), run: leave(() => go("dictionary", "new")) },
      { id: "do-snippet", label: t("palette.actions.add_snippet"), run: leave(() => go("snippets", "new")) },
      { id: "do-rule", label: t("palette.actions.add_rule"), run: leave(() => go("formatting", "new")) },
      { id: "do-talk", label: t("palette.actions.talk"), run: leave(() => { invoke("assistant_voice_toggle").catch(() => {}); }) },
      { id: "do-update", label: t("palette.actions.update"), run: leave(() => { invoke("check_for_updates_now").catch(() => {}); }) },
    ];
    const noteItem = (note: NoteItem): Item => ({
      id: `note-${note.id}`, label: note.title.trim() || t("untitled", { ns: "notes" }), detail: note.kind === "note" ? undefined : t(`kind.${note.kind}`, { ns: "notes", defaultValue: "" }), run: leave(() => openOn("notes", note.id)),
    });
    // Before anything is typed: the places, what can be done, and the notes worked on last.
    if (!text) {
      const recent = [...(notes ?? [])].sort((a, b) => b.updated_at - a.updated_at).slice(0, limits.recentNotes).map(noteItem);
      return [{ id: "screens", title: t("palette.groups.screens"), items: screens }, { id: "actions", title: t("palette.groups.actions"), items: actions },
        { id: "recent", title: t("palette.groups.recent_notes"), items: recent }].filter(group => group.items.length > 0);
    }

    // Settings' sections are the entries of its own nav strings, in its order (settings/index.tsx).
    const nav = (i18n.getResourceBundle(i18n.language, "settings") as { nav?: Record<string, unknown> } | undefined)?.nav ?? {};
    const settings = Object.keys(nav).filter(id => typeof nav[id] === "string").map(id => ({
      item: { id: `settings-${id}`, label: nav[id] as string, run: leave(() => go("settings", id)) } satisfies Item,
      words: `${nav[id] as string} ${t(`palette.keywords.${id}`, { defaultValue: "" })}`,
    }));
    const found = (notes ?? []).filter(note => matches(text, `${note.title} ${note.preview}`));
    const heard = sessions?.query === text ? sessions.items : [];
    const result: Group[] = [
      { id: "screens", title: t("palette.groups.screens"), items: rank(text, screens, item => item.label).slice(0, limits.screens) },
      { id: "actions", title: t("palette.groups.actions"), items: rank(text, actions, item => item.label).slice(0, limits.actions) },
      { id: "settings", title: t("palette.groups.settings"), items: rank(text, settings, entry => entry.words, entry => entry.item.label).slice(0, limits.settings).map(entry => entry.item) },
      { id: "notes", title: t("palette.groups.notes"), items: rank(text, found, note => `${note.title} ${note.preview}`, note => note.title).slice(0, limits.notes).map(noteItem) },
      { id: "history", title: t("palette.groups.history"), items: heard.slice(0, limits.history).map(item => ({
        id: `session-${item.session.id}`, label: <SessionPreview item={item} query={text} />, detail: item.session.mode === "dictation" ? undefined : t(`kind.${item.session.mode}`, { ns: "history", defaultValue: "" }),
        run: leave(() => openOn("history", item.session.id)),
      })) },
    ];
    return result.filter(group => group.items.length > 0);
  }, [text, notes, sessions, t, i18n, mod, go, hide, notify, openOn]);

  const searchingHistory = text.length >= 2 && sessions?.query !== text;
  const items = useMemo(() => groups.flatMap(group => group.items), [groups]);
  const current = Math.min(active, Math.max(0, items.length - 1));
  // A new search starts from its first result; results that arrive later (History) leave the choice where it is.
  useEffect(() => { setActive(0); if (list.current) list.current.scrollTop = 0; }, [text]);
  useLayoutEffect(() => {
    if (!open) return;
    // The first row brings its group's title into view with it.
    if (current === 0) { if (list.current) list.current.scrollTop = 0; return; }
    list.current?.querySelector<HTMLElement>('[aria-selected="true"]')?.scrollIntoView({ block: "nearest" });
  }, [open, current, items]);

  const keyDown = (event: ReactKeyboardEvent<HTMLElement>) => {
    if (event.nativeEvent.isComposing) return;
    // The screens' own shortcuts still work from here: App.tsx goes there, and the palette gets out of the way.
    if ((event.metaKey || event.ctrlKey) && !event.altKey && !event.shiftKey && /^[1-9,]$/.test(event.key)) { hide(false); return; }
    const move = (to: number) => { event.preventDefault(); if (items.length) setActive((to + items.length) % items.length); };
    if (event.key === "ArrowDown") move(current + 1);
    else if (event.key === "ArrowUp") move(current - 1);
    else if (event.key === "Home" && items.length) move(0);
    else if (event.key === "End" && items.length) move(items.length - 1);
    else if (event.key === "Enter") { event.preventDefault(); items[current]?.run(); }
    else if (event.key === "Escape") { event.preventDefault(); event.stopPropagation(); hide(); }
    // The field is the only stop: Tab never walks into the page behind the scrim.
    else if (event.key === "Tab") event.preventDefault();
  };

  if (!shown) return null;
  let index = -1;
  const optionId = (item: Item) => `${listId}-${item.id}`;
  return createPortal(
    <div className={cx("sz-scrim fixed inset-0 z-50 flex items-start justify-center px-6 pt-[14vh] pb-6", closing && "pointer-events-none")} inert={closing || undefined}
      style={{ animation: closing ? "sz-fade-out 140ms linear forwards" : "sz-fade 160ms ease-out" }}
      onMouseDown={event => { if (event.target === event.currentTarget) hide(); }}>
      <div role="dialog" aria-modal="true" data-palette aria-label={t("palette.label")} onKeyDown={keyDown}
        className="sz-glass shadow-pop flex max-h-[min(100%,560px)] w-full max-w-[560px] flex-col overflow-hidden rounded-[12px]"
        style={{ animation: closing ? "sz-pop-out 120ms cubic-bezier(0.4, 0, 1, 1) forwards" : "sz-pop 160ms var(--ease-out-soft)" }}>
        <label className="flex h-12 shrink-0 items-center gap-2.5 border-b border-line px-4">
          <RiSearchLine size={16} className="shrink-0 text-faint" aria-hidden />
          <input ref={input} type="text" value={query} onChange={event => setQuery(event.target.value)} spellCheck={false} autoComplete="off"
            role="combobox" aria-expanded="true" aria-controls={listId} aria-autocomplete="list" aria-label={t("palette.label")}
            aria-activedescendant={items[current] ? optionId(items[current]) : undefined}
            placeholder={t("palette.placeholder")}
            className="h-full min-w-0 flex-1 bg-transparent text-[14.5px] text-ink outline-none placeholder:text-faint focus-visible:outline-none" />
          <Kbd>esc</Kbd>
        </label>
        <div ref={list} id={listId} role="listbox" aria-label={t("palette.label")} className="min-h-0 scroll-py-1.5 overflow-y-auto p-1.5">
          {groups.length === 0 && (
            <div className="flex justify-center px-3 py-6 text-center text-[13.5px] text-muted [overflow-wrap:anywhere]">
              {searchingHistory ? <Spinner /> : (
                <p role="status">{sessions?.failed ? t("palette.history_failed") : t("palette.empty", { query: text })}</p>
              )}
            </div>
          )}
          {groups.map(group => (
            <div key={group.id} role="group" aria-labelledby={`${listId}-${group.id}`} className="pb-1">
              <div id={`${listId}-${group.id}`} className="sz-label px-2.5 pt-2 pb-1">{group.title}</div>
              {group.items.map(item => {
                const position = ++index;
                return (
                  <Row key={item.id} id={optionId(item)} selected={position === current} onPoint={() => setActive(position)} onChoose={item.run}
                    detail={item.detail} keys={item.keys}>{item.label}</Row>
                );
              })}
            </div>
          ))}
        </div>
      </div>
    </div>,
    document.body,
  );
}

/** One result. The pointer chooses it without taking focus from the field, so typing carries on. */
function Row({ id, selected, onPoint, onChoose, detail, keys, children }: {
  id: string; selected: boolean; onPoint: () => void; onChoose: () => void; detail?: string; keys?: string[]; children: ReactNode;
}) {
  return (
    <div id={id} role="option" aria-selected={selected} onMouseMove={selected ? undefined : onPoint} onMouseDown={event => event.preventDefault()} onClick={onChoose}
      className={cx("flex h-8 items-center gap-3 rounded-[8px] px-2.5 text-[13.5px]", selected ? "bg-tint-strong text-ink" : "text-ink-2")}>
      <span className="min-w-0 flex-1 truncate">{children}</span>
      {detail && <span className="sz-label shrink-0">{detail}</span>}
      {keys && <span className="flex shrink-0 items-center gap-1" aria-hidden>{keys.map(key => <Kbd key={key}>{key}</Kbd>)}</span>}
    </div>
  );
}
