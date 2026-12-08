import { RiAddLine, RiDeleteBinLine, RiLayoutLeftLine, RiMore2Fill, RiUserSharedLine } from "@remixicon/react";
import { useCallback, useEffect, useMemo, useRef, useState, type RefObject } from "react";
import { useTranslation } from "react-i18next";
import { useNavigation } from "@/app/navigation";
import { errorMessage, invoke, listen, platform, type BridgeError } from "@/lib/bridge";
import { useShared } from "@/lib/shared";
import { useNative } from "@/lib/useNative";
import { Button, ConfirmDialog, EmptyState, IconButton, LoadError, Menu, PageHeader, SearchField, Spinner, cx, useToast } from "@/ui";
import { NoMatch } from "@/screens/library-shared";
import { relative, useNow } from "../home/types";
import { Ask } from "./Ask";
import { NoteEditor, type Replacement } from "./Editor";
import { MeetingFacts, MeetingTranscript, meetingInfo } from "./Meeting";
import { AnnotationFrames, annotationInfo } from "./Annotation";
import { Invitations, ShareDialog, SharedEditorView, SharedLine, useSharing } from "./Share";
import type { Note, NoteItem, NoteThread, NotesChanged } from "./types";

/** Whether the list of notes is put away, so the open note has the window. Kept while Sayzen runs, not in settings. */
let listPutAway = false;

/** Notes: the person's own notes, the ones Sayzen took and meeting notes, in one list; the open note to write in like
 *  a Markdown editor; and at its foot the box to ask Sayzen about it, edit it or start work from it. With notes to
 *  show, the screen's headline folds into one bar in the window's top strip, so the list and the note start at the
 *  top; the list can be put away (⌘\) to leave the note alone on the page. */
export default function Notes() {
  const { t, i18n } = useTranslation("notes");
  const notify = useToast();
  const { section } = useNavigation();
  const [query, setQuery] = useState("");
  const [search, setSearch] = useState("");
  // Search asks the engine a moment after typing stops.
  useEffect(() => { const timer = window.setTimeout(() => setSearch(query.trim()), 180); return () => window.clearTimeout(timer); }, [query]);
  const { data: all, error: listError, reload: reloadAll } = useNative<NoteItem[]>("notes_list", {}, ["notes-changed"]);
  const found = useSearch(search);
  const notes = search ? found ?? all : all;
  const [selected, setSelected] = useState<string | null>(section ?? null);
  const [confirm, setConfirm] = useState<NoteItem | null>(null);
  const [creating, setCreating] = useState(false);
  const focusTitle = useRef(false);
  const now = useNow(30_000);
  const [listHidden, setListHidden] = useState(listPutAway);
  const toggleList = useCallback(() => setListHidden(hidden => (listPutAway = !hidden)), []);
  // ⌘\ (Ctrl+\ on Windows) puts the list away and brings it back.
  useEffect(() => {
    const keyDown = (event: KeyboardEvent) => {
      if (event.key !== "\\" || !(event.metaKey || event.ctrlKey) || event.altKey || event.shiftKey || event.repeat) return;
      event.preventDefault();
      toggleList();
    };
    window.addEventListener("keydown", keyDown);
    return () => window.removeEventListener("keydown", keyDown);
  }, [toggleList]);

  // A note just created or asked for by name, and the list as it was then: that list can't have it yet, so it is
  // no reason to open another note. The next list decides.
  const awaited = useRef<{ id: string; list: NoteItem[] | undefined } | null>(null);
  const allRef = useRef(all);
  allRef.current = all;
  const choose = useCallback((id: string) => { awaited.current = { id, list: allRef.current }; setSelected(id); }, []);
  useEffect(() => { if (section) choose(section); }, [section, choose]);
  // With nothing chosen (or the chosen note gone), the newest note opens.
  useEffect(() => {
    if (!all) return;
    if (selected && awaited.current?.id === selected && awaited.current.list === all && !all.some(note => note.id === selected)) return;
    if (awaited.current && awaited.current.list !== all) awaited.current = null;
    if (!selected || !all.some(note => note.id === selected)) setSelected(all[0]?.id ?? null);
  }, [all, selected]);

  const create = async () => {
    if (creating) return;
    setCreating(true);
    try {
      const note = await invoke<Note>("notes_create", {});
      focusTitle.current = true; setQuery(""); choose(note.id); reloadAll();
    } catch (failure) { notify({ tone: "danger", title: t("failed"), description: errorMessage(failure) }); }
    finally { setCreating(false); }
  };
  const { account, backend, state } = useShared();
  /** A copy of a shared note this account can still reach. */
  const reachable = (note: NoteItem) => !!note.shared && state === "ready" && !!account && note.shared.account === account.user_id && note.shared.deployment === account.convex_url;
  const remove = async (note: NoteItem) => {
    try {
      // A shared note deleted here is no longer shared from here: the owner stops sharing it, anyone else leaves it.
      if (note.shared && reachable(note) && backend) await backend.mutation(note.shared.role === "owner" ? "notes:unshare" : "notes:leave", { id: note.shared.id });
      await invoke("notes_delete", { id: note.id }); notify({ tone: "success", title: t("deleted") }); if (selected === note.id) setSelected(null);
    }
    catch (failure) { notify({ tone: "danger", title: t("failed"), description: errorMessage(failure) }); throw failure; }
  };
  /** An accepted invitation: its copy appears a moment later (SharedSync), and opens. */
  const openShared = useRef<string | null>(null);
  useEffect(() => {
    const wanted = openShared.current;
    const copy = wanted ? all?.find(note => note.shared?.id === wanted) : undefined;
    if (copy) { openShared.current = null; setSelected(copy.id); }
  }, [all]);
  const others = (note: NoteItem) => !!note.shared && note.shared.role !== "owner";
  const closeConfirm = useCallback(() => setConfirm(null), []);

  // The notes couldn't be opened (the engine never replaces a file it can't read): say so, with a way to ask again.
  if (!all && listError) return <><PageHeader title={t("title")} /><LoadError error={listError} onRetry={reloadAll} /></>;
  if (!all) return <div className="flex justify-center py-24 text-muted"><Spinner size={20} /></div>;
  const current = all.find(note => note.id === selected) ?? null;

  const listKeys = platform() === "windows" ? "Ctrl+\\" : "⌘\\";

  return (
    // The shell leaves room under every page; here the note runs to the window's foot, where the ask box sits.
    // flow-root keeps the bar's negative margin inside, so the page itself starts where it did under the spinner.
    <div className={all.length ? "flow-root -mb-12" : undefined}>
      {all.length === 0 ? (<>
        {/* With no notes the headline sits where every screen's does, and the empty state's button is the one way in. */}
        <PageHeader title={t("title")} />
        <div className="max-w-[420px]"><Invitations onOpen={id => { openShared.current = id; }} /></div>
        <EmptyState title={t("empty.title")} description={t("empty.description")}
          action={<Button variant="primary" icon={<RiAddLine size={17} />} loading={creating} onClick={create}>{t("empty.action")}</Button>} />
      </>) : (<>
        {/* The bar lies over the window's top strip and stays there as the note scrolls. Only its buttons take the
            pointer, so the strip under it still moves the window. It appears once the page has arrived. */}
        <header className="pointer-events-none sticky top-0 z-20 -mt-[44px] flex h-[44px] items-center justify-between gap-4 [&_button]:pointer-events-auto"
          style={{ animation: "sz-fade 180ms var(--ease-out-soft) 260ms both" }}>
          <div className="flex min-w-0 items-center gap-2.5">
            <IconButton label={t(listHidden ? "list.show" : "list.hide", { keys: listKeys })} aria-pressed={!listHidden} aria-keyshortcuts={"Meta+\\"}
              className={cx("-ml-2", !listHidden && "!text-ink")} onClick={toggleList}>
              <RiLayoutLeftLine size={18} />
            </IconButton>
            <h1 className="text-[18px] leading-none font-semibold tracking-[-0.015em] text-ink">{t("title")}</h1>
            <span className="sz-label truncate">{t("count", { count: all.length })}</span>
          </div>
          <Button variant="primary" size="sm" icon={<RiAddLine size={16} />} loading={creating} onClick={create}>{t("new")}</Button>
        </header>
        <div className={cx("grid gap-8 pt-2", listHidden ? "grid-cols-1" : "grid-cols-[260px_minmax(0,1fr)]")}>
          <aside hidden={listHidden} className={cx("sticky top-[52px] max-h-[calc(100vh-76px)] flex-col self-start", !listHidden && "flex")}>
            <SearchField value={query} onChange={event => setQuery(event.target.value)} placeholder={t("search")} aria-label={t("search")} />
            <div className="mt-3 min-h-0 flex-1 overflow-y-auto px-2 -mx-2 pb-4">
              {!listHidden && <Invitations onOpen={id => { openShared.current = id; }} />}
              {/* Notes others shared with the person come after their own, under a heading of their own. */}
              {[(notes ?? all).filter(note => search || !others(note)), search ? [] : all.filter(others)].map((group, index) => group.length > 0 && (
                <section key={index} aria-label={index ? t("share.group") : undefined}>
                  {index > 0 && <h3 className="sz-title mt-5 mb-1 px-2">{t("share.group")}</h3>}
                  <ul className="flex flex-col gap-0.5">
                    {group.map(note => (
                      <li key={note.id}>
                        <button type="button" onClick={() => setSelected(note.id)} aria-current={note.id === selected ? "true" : undefined}
                          className={cx("block w-full rounded-[8px] px-2.5 py-2 text-left transition-colors duration-150",
                            note.id === selected ? "bg-tint-strong" : "hover:bg-tint")}>
                          <span className="flex items-baseline justify-between gap-3">
                            <span className={cx("truncate text-[13.5px] font-medium", note.title ? "text-ink" : "text-muted")}>{note.title || t("untitled")}</span>
                            <time className="sz-label shrink-0" dateTime={new Date(note.updated_at).toISOString()}>{shortWhen(note.updated_at, now, i18n.language)}</time>
                          </span>
                          <span className="mt-0.5 flex items-baseline gap-2.5">
                            <span className={cx("sz-label shrink-0", note.kind !== "note" && "!text-accent-ink")}>{t(`kind.${note.kind}`)}</span>
                            {note.shared && <span className="sz-label shrink-0 !text-accent-ink">{t("share.shared")}</span>}
                            <span className="truncate text-[12.5px] text-muted">{note.preview}</span>
                          </span>
                        </button>
                      </li>
                    ))}
                  </ul>
                </section>
              ))}
            </div>
            {search && notes?.length === 0 && <NoMatch clear={t("clear_search")} onClear={() => setQuery("")}>{t("no_match", { query: search })}</NoMatch>}
          </aside>

          {/* Alone on the page, the note keeps a comfortable measure in the middle of it. */}
          <div className={cx("min-w-0", listHidden && "mx-auto w-full max-w-[720px]")}>
            {/* An invitation waits in the list; with the list put away it waits here instead, never out of sight. */}
            {listHidden && <Invitations onOpen={id => { openShared.current = id; }} />}
            {current ? (
              <NoteView key={current.id} id={current.id} focusTitle={focusTitle} onDelete={() => setConfirm(current)} />
            ) : <p className="pt-2 text-[14px] text-muted">{t("choose")}</p>}
          </div>
        </div>
      </>)}

      <ConfirmDialog open={!!confirm} onClose={closeConfirm} onConfirm={() => confirm && remove(confirm)}
        title={t("confirm_delete.title", { title: confirm?.title || t("untitled") })}
        description={!confirm?.shared ? t("confirm_delete.description") : !reachable(confirm) ? t("confirm_delete.shared_offline")
          : t(confirm.shared.role === "owner" ? "confirm_delete.shared_owner" : "confirm_delete.shared_member")}
        confirm={t("confirm_delete.confirm")} />
    </div>
  );
}

/** Search results, asked for only while there is a search (the whole list is the screen's own `notes_list`), and
 *  asked again when a note changes. Until the first answer for a new search, the last one stays. */
function useSearch(search: string) {
  const [found, setFound] = useState<NoteItem[] | undefined>(undefined);
  useEffect(() => {
    if (!search) { setFound(undefined); return; }
    let live = true, asked = 0;
    const ask = () => {
      const id = ++asked;
      invoke<NoteItem[]>("notes_list", { query: search }).then(list => { if (live && id === asked) setFound(list); }, () => {});
    };
    ask();
    const stop = listen("notes-changed", ask);
    return () => { live = false; stop(); };
  }, [search]);
  return found;
}

const SHORT_WHEN = {
  time: { hour: "2-digit", minute: "2-digit", hourCycle: "h23" },
  weekday: { weekday: "short" },
  day: { day: "numeric", month: "short" },
} satisfies Record<string, Intl.DateTimeFormatOptions>;
/** One formatter per language and shape: the list formats every row's time on each 30-second tick. */
const shortWhenFormats = new Map<string, Intl.DateTimeFormat>();
function shortWhenFormat(language: string, shape: keyof typeof SHORT_WHEN) {
  const key = `${language}|${shape}`;
  let format = shortWhenFormats.get(key);
  if (!format) shortWhenFormats.set(key, format = new Intl.DateTimeFormat(language, SHORT_WHEN[shape]));
  return format;
}

/** 16:05 today, "Mon" this week, "12 Oct" before. */
function shortWhen(at: number, now: number, language: string) {
  const date = new Date(at), today = new Date(now);
  if (date.toDateString() === today.toDateString()) return shortWhenFormat(language, "time").format(date);
  if (now - at < 6 * 86_400_000) return shortWhenFormat(language, "weekday").format(date);
  return shortWhenFormat(language, "day").format(date);
}

type SaveState = "saved" | "saving" | "failed";

/** The chat part of notes_get (and notes_undo, which answers the same way). */
const threadOf = (value: Note): NoteThread => ({
  id: value.id, chat: value.chat ?? [], thinking: !!value.thinking, error: value.error ?? null, tasks: value.tasks ?? [],
  can_undo: value.can_undo, has_key: value.has_key ?? true, approval_waiting: !!value.approval_waiting,
});

/** One note: its title, its text, and Sayzen at its foot. Typing saves on its own a moment after it stops. */
function NoteView({ id, focusTitle, onDelete }: { id: string; focusTitle: RefObject<boolean>; onDelete: () => void }) {
  const { t, i18n } = useTranslation("notes");
  const notify = useToast();
  const now = useNow(30_000);
  const [note, setNote] = useState<Note | null>(null);
  const [thread, setThread] = useState<NoteThread | null>(null);
  const [title, setTitle] = useState("");
  const [replacement, setReplacement] = useState<Replacement | null>(null);
  const [save, setSave] = useState<SaveState>("saved");
  const titleField = useRef<HTMLInputElement>(null);
  // What waits to be saved, the version the engine last confirmed, and the save under way.
  const pending = useRef<{ title?: string; body?: string } | null>(null);
  /** The last save failed (not a conflict): what it carried is waiting again in `pending`. */
  const failed = useRef(false);
  /** The title as shown, for naming a kept draft. */
  const shownTitle = useRef("");
  shownTitle.current = title;
  const base = useRef<number | null>(null);
  const body = useRef("");
  const saving = useRef<Promise<void> | null>(null);
  const timer = useRef<number | undefined>(undefined);

  /** Shows the note as the engine has it now; its text replaces the editor's only when it differs. */
  const show = useCallback((value: Note) => {
    setNote(value); setTitle(value.title); base.current = value.updated_at;
    setThread(threadOf(value));
    if (body.current !== value.body) { body.current = value.body; setReplacement({ markdown: value.body, at: Date.now() }); }
  }, []);

  const load = useCallback(() => invoke<Note>("notes_get", { id }).then(value => {
    // The person's unsaved words win over a refresh: the save that follows tells whether Sayzen changed it meanwhile.
    if (pending.current) return;
    show(value);
  }, () => {}), [id, show]);

  /** Why the note couldn't be opened, when it couldn't. */
  const [loadError, setLoadError] = useState<BridgeError | null>(null);
  const open = useCallback(() => {
    setLoadError(null);
    invoke<Note>("notes_get", { id }).then(value => {
      body.current = value.body; setNote(value); setTitle(value.title); base.current = value.updated_at;
      setThread(threadOf(value));
    }, failure => setLoadError(failure as BridgeError));
  }, [id]);
  useEffect(open, [open]);

  /** Saves what's waiting. False when it couldn't be saved: then it stays waiting (and is tried again), so nothing typed
   *  is ever dropped, and what depends on the saved note (asking, Undo) doesn't go ahead. */
  const flush = useCallback(async (): Promise<boolean> => {
    window.clearTimeout(timer.current);
    if (saving.current) await saving.current;
    const change = pending.current;
    if (!change) return !failed.current;
    pending.current = null;
    setSave("saving");
    let ok = true;
    saving.current = invoke<Note>("notes_update", { id, ...change, base_updated_at: base.current }).then(saved => {
      failed.current = false;
      base.current = saved.updated_at; setNote(current => current ? { ...current, ...saved, chat: current.chat } : current);
      setThread(current => current ? { ...current, can_undo: saved.can_undo } : current);
      if (!pending.current) setSave("saved");
    }, async (failure: BridgeError) => {
      if (failure?.code === "conflict") {
        // Sayzen changed the note since this page last saw it: its version stays, and the person's own version is kept
        // as a note of its own beside it, so none of what they typed is lost.
        // The draft is the note as the person sees it (title and text), including anything typed while it's kept.
        const draft = { ...change, ...pending.current };
        pending.current = null; window.clearTimeout(timer.current);
        try {
          const named = () => t("draft_title", { title: shownTitle.current });
          let kept = { title: named(), body: body.current ?? draft.body ?? "" };
          const created = await invoke<Note>("notes_create", { ...kept, kind: "note" });
          if (body.current !== kept.body || named() !== kept.title) {
            kept = { title: named(), body: body.current ?? kept.body };
            await invoke<Note>("notes_update", { id: created.id, ...kept });
          }
          notify({ tone: "danger", title: t("conflict") });
        } catch { pending.current = { ...draft, ...(pending.current ?? {}) }; ok = false; setSave("failed"); return; }
        // What was typed is in the draft; this note shows Sayzen's version, and nothing waits to overwrite it.
        pending.current = null; window.clearTimeout(timer.current);
        setSave("saved");
        invoke<Note>("notes_get", { id }).then(show, () => {});
      } else {
        // Kept to be saved again, under anything typed since.
        pending.current = { ...change, ...pending.current };
        failed.current = true; ok = false;
        setSave("failed");
        window.clearTimeout(timer.current);
        // Tried again while the note is open; leaving it tries once more (below), then stops.
        if (shown.current) timer.current = window.setTimeout(() => { void flush(); }, 3_000);
      }
    }).finally(() => { saving.current = null; });
    await saving.current;
    return ok;
  }, [id, notify, show, t]);

  const schedule = (change: { title?: string; body?: string }) => {
    pending.current = { ...pending.current, ...change };
    setSave("saving");
    window.clearTimeout(timer.current);
    timer.current = window.setTimeout(() => { void flush(); }, 500);
  };
  // Leaving the note saves what's waiting.
  const shown = useRef(true);
  useEffect(() => { shown.current = true; return () => { shown.current = false; void flush(); }; }, [flush]);

  useEffect(() => {
    if (focusTitle.current && note) { focusTitle.current = false; titleField.current?.focus(); }
  }, [note, focusTitle]);

  // Sayzen changed this note (a tool, another conversation): the page saves what's waiting, then shows its version.
  // The shared text reached this copy: an editor that syncs has it already (only the title and version are taken);
  // one that doesn't shows it.
  // Linked to a shared note or unlinked (Share, Stop sharing, Leave, or the list finding it gone): what's waiting is
  // saved first, then the note's sharing is taken, which switches the editor. Just shared, the person's latest text is
  // carried into the shared one, so nothing typed on the way is lost; unlinked, the local editor opens on that text.
  const wasShared = useRef(false);
  wasShared.current = !!note?.shared;
  useEffect(() => listen<NotesChanged>("notes-changed", change => {
    if (change?.id !== id) return;
    if (change.source === "sayzen") void flush().then(load);
    else if (change.source === "shared") invoke<Note>("notes_get", { id }).then(value => {
      if (!synced.current) { if (!pending.current) show(value); return; }
      setNote(current => current ? { ...current, ...value } : current); base.current = value.updated_at;
      if (pending.current?.title === undefined) setTitle(value.title);
    }, () => {});
    else if (change.source === "sharing") void flush().then(() => invoke<Note>("notes_get", { id })).then(value => {
      const linked = !!value.shared && !wasShared.current;
      setReplacement(null);
      if (linked && canSync.current) setCarry(body.current);
      if (!pending.current) body.current = value.body;
      setNote(current => current ? { ...current, ...value } : current); base.current = value.updated_at;
    }, () => {});
  }), [id, flush, load, show]);
  /** The person's text when the note was just shared, for the synced editor to carry in (SharedEditorView). */
  const [carry, setCarry] = useState<string | null>(null);
  /** Someone changed the shared text before what the person typed reached it: theirs is kept as a note of its own. */
  const keepCarried = useCallback(async (markdown: string) => {
    try {
      await invoke<Note>("notes_create", { title: t("draft_title", { title: shownTitle.current }), body: markdown, kind: "note" });
      notify({ tone: "danger", title: t("share.carried") });
    } catch (failure) { notify({ tone: "danger", title: t("failed"), description: errorMessage(failure) }); }
  }, [notify, t]);
  useEffect(() => listen<NoteThread>("notes-chat-changed", value => { if (value?.id === id) setThread(value); }), [id]);
  // A key added or removed in Settings changes what the ask box offers.
  useEffect(() => listen("sayzen-provider-settings-changed", () => { invoke<NoteThread>("notes_get", { id }).then(value => setThread(current => current ? { ...current, has_key: value.has_key } : current), () => {}); }), [id]);

  const ask = async (text: string) => {
    try {
      if (!await flush()) { notify({ tone: "danger", title: t("save_first") }); return false; }
      setThread(await invoke<NoteThread>("notes_ask", { id, text }));
      return true;
    } catch (failure) { notify({ tone: "danger", title: t("ask.failed"), description: errorMessage(failure) }); return false; }
  };
  const stop = () => invoke<NoteThread>("notes_stop", { id }).then(setThread, () => {});
  const undo = async () => {
    try {
      if (!await flush()) { notify({ tone: "danger", title: t("save_first") }); return; }
      show(await invoke<Note>("notes_undo", { id })); notify({ tone: "success", title: t("thread.undone") }); }
    catch (failure) { notify({ tone: "danger", title: t("failed"), description: errorMessage(failure) }); }
  };

  // Sharing: whether this copy syncs now, and the title's own trip to the shared note (the text syncs itself).
  const sharing = useSharing(note);
  const { backend, state: sharedState } = useShared();
  const synced = useRef(false);
  synced.current = sharing.synced;
  /** A note linked now would open in the synced editor (signed in, connected, not the dev mock). */
  const canSync = useRef(false);
  canSync.current = sharedState === "ready" && !!backend?.convex;
  const [sharingOpen, setSharingOpen] = useState(false);
  // The shared note's title follows a moment after typing stops. Leaving the note sends a rename still waiting, as
  // leaving saves the text: otherwise a title typed just before going elsewhere never reached the others.
  const renaming = useRef<{ timer: number; send: () => void } | null>(null);
  useEffect(() => () => { const waiting = renaming.current; if (waiting) { window.clearTimeout(waiting.timer); waiting.send(); } }, []);
  const writable = !sharing.link || (sharing.live && sharing.canWrite);
  const retitle = (value: string) => {
    setTitle(value); schedule({ title: value });
    if (!sharing.live || !sharing.link || !backend) return;
    const shared = sharing.link.id;
    window.clearTimeout(renaming.current?.timer);
    const send = () => { renaming.current = null; void backend.mutation("notes:rename", { id: shared, title: value }).catch(() => {}); };
    renaming.current = { timer: window.setTimeout(send, 600), send };
  };

  const meta = useMemo(() => note ? relative(note.updated_at, i18n.language, now) : "", [note, i18n.language, now]);
  const meeting = useMemo(() => note?.kind === "meeting" ? meetingInfo(note.meeting) : null, [note?.kind, note?.meeting]);
  const annotation = useMemo(() => annotationInfo(note?.annotation), [note?.annotation]);
  if ((!note || !thread) && loadError) return <div className="min-w-0"><LoadError error={loadError} onRetry={open} /></div>;
  if (!note || !thread) return <div className="flex justify-center py-20 text-muted"><Spinner size={18} /></div>;
  // Someone else's meeting (shared with the person, or kept once sharing ended) names who recorded it: their turns
  // aren't the person's "You" (NoteProvenance in NotesStore.swift).
  const sharer = note.shared && note.shared.role !== "owner" ? { name: note.shared.owner_name, email: note.shared.owner_email } : note.shared_by;
  const recordedBy = sharer ? sharer.name || sharer.email || t("share.someone") : undefined;

  return (
    // From under the bar to the window's foot, so a short note still has the ask box at the bottom of the window.
    <article className="flex min-h-[calc(100vh-52px)] min-w-0 flex-col">
      <div className="flex items-center justify-between gap-4">
        <div className="flex min-w-0 items-baseline gap-4 whitespace-nowrap">
          <span className={cx("sz-label", note.kind !== "note" && "!text-accent-ink")}>{t(`kind.${note.kind}`)}</span>
          {/* The three states share one cell, as wide as the longest, and come before the edited time, whose length
              changes as you type: so neither moves the other. */}
          <span className={cx("sz-status inline-grid", save === "failed" && "!text-warning")}>
            {(["saved", "saving", "save_failed"] as const).map(word => <span key={word} aria-hidden className="invisible [grid-area:1/1]">{t(word)}</span>)}
            <span className="[grid-area:1/1]" aria-live="polite">{t(save === "saving" ? "saving" : save === "failed" ? "save_failed" : "saved")}</span>
          </span>
          <span className="sz-label truncate">{t("edited", { when: meta })}</span>
        </div>
        <div className="flex shrink-0 items-center gap-1">
          <Button size="sm" variant="ghost" icon={<RiUserSharedLine size={15} />} onClick={() => setSharingOpen(true)}>{t("share.share")}</Button>
          <Menu
            items={[{ label: t("delete"), icon: <RiDeleteBinLine size={17} />, danger: true, onSelect: onDelete }]}
            trigger={(toggle, open) => <IconButton label={t("more")} aria-haspopup="menu" aria-expanded={open} onClick={toggle}><RiMore2Fill size={18} /></IconButton>}
          />
        </div>
      </div>
      <SharedLine note={note} />
      <ShareDialog open={sharingOpen} onClose={() => setSharingOpen(false)} note={note} flush={flush} />
      <input ref={titleField} value={title} placeholder={t("title_placeholder")} aria-label={t("title_placeholder")} spellCheck readOnly={!writable}
        onChange={event => retitle(event.target.value)}
        onKeyDown={event => { if (event.key === "Enter") { event.preventDefault(); document.querySelector<HTMLElement>("[data-note-body]")?.focus(); } }}
        className="mt-3 w-full bg-transparent text-[32px] leading-[1.15] font-semibold tracking-[-0.015em] text-ink outline-none placeholder:text-faint" />
      {meeting && <MeetingFacts info={meeting} noteId={note.id} />}
      {sharing.synced && sharing.link ? (
        <SharedEditorView link={sharing.link} editable={sharing.canWrite} placeholder={t("body_placeholder")} label={t("body_label")} className="mt-5 flex-1 pb-10"
          carry={carry} onCarried={() => setCarry(null)} onDiverged={keepCarried}
          onChange={markdown => { if (markdown !== body.current) { body.current = markdown; schedule({ body: markdown }); } }} />
      ) : (
        <NoteEditor markdown={note.body} replacement={replacement} placeholder={t("body_placeholder")} label={t("body_label")} sourceNotice={t("source_notice")} className="mt-5 flex-1 pb-10"
          editable={writable} onChange={markdown => { body.current = markdown; schedule({ body: markdown }); }} />
      )}
      {meeting && <MeetingTranscript info={meeting} recordedBy={recordedBy} />}
      {annotation && <AnnotationFrames noteId={note.id} info={annotation} />}
      <div className="sticky bottom-0 z-[5] -mx-3 mt-4 bg-page px-3 pt-3 pb-6">
        <Ask thread={thread} onAsk={ask} onStop={stop} onUndo={undo} />
      </div>
    </article>
  );
}
