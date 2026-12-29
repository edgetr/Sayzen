import { RiAddLine, RiArrowDownLine, RiDeleteBinLine, RiLayoutLeftLine, RiMore2Fill, RiUserSharedLine } from "@remixicon/react";
import { memo, useCallback, useEffect, useMemo, useRef, useState, type RefObject } from "react";
import { useTranslation } from "react-i18next";
import { useNavigation } from "@/app/navigation";
import { errorMessage, invoke, listen, platform, primaryShortcut, type BridgeError } from "@/lib/bridge";
import { useRemembered } from "@/lib/remember";
import { useShared } from "@/lib/shared";
import { useActionFocus } from "@/lib/useActionFocus";
import { useNative } from "@/lib/useNative";
import { Button, ConfirmDialog, EmptyState, IconButton, LoadError, Menu, PageHeader, SearchField, Spinner, Tabs, cx, useToast } from "@/ui";
import { NoMatch } from "@/screens/library-shared";
import { useNow } from "../home/types";
import { Ask } from "./Ask";
import { FollowUps } from "./FollowUps";
import { meetingChecklist, type FollowUpTarget } from "./checklist";
import { FocusFollowUp, NoteEditor, type Replacement } from "./Editor";
import { MeetingFacts, MeetingTranscript, meetingInfo } from "./Meeting";
import { NoteList } from "./NoteList";
import { AnnotationFrames, annotationInfo } from "./Annotation";
import { Invitations, NoteSharing, SharedEditorView, useSharing } from "./Share";
import type { Note, NoteItem, NoteThread, NotesChanged } from "./types";

/** Whether the list of notes is put away, so the open note has the window. Kept while Sayzen runs, not in settings. */
let listPutAway = false;

type Edit = { title?: string; body?: string };
type ConflictCopy = { title: string; body: string; id?: string };
type Draft = { change: Edit; base: number | null; uncertain: boolean; copy: ConflictCopy | null };
// Local notes belong to this computer. Keep failed edits only for this window's lifetime.
// A reopened editor must wait for the departing editor's last save before reading the store.
const drafts = new Map<string, Draft>();
const leaving = new Map<string, Promise<void>>();

function matchesEdit(note: Note, change: Edit) {
  return (change.title === undefined || change.title.trim().replace(/\s+/g, " ") === note.title)
    && (change.body === undefined || change.body === note.body);
}

/** Notes: the person's own notes, the ones Sayzen took and meeting notes, in one list; the open note to write in like
 *  a Markdown editor; and at its foot the box to ask Sayzen about it, edit it or start work from it. With notes to
 *  show, the screen's headline folds into one bar in the window's top strip, so the list and the note start at the
 *  top; the list can be put away (⌘\) to leave the note alone on the page. */
export default function Notes() {
  const { t } = useTranslation("notes");
  const notify = useToast();
  const { section } = useNavigation();
  const [query, setQuery] = useState("");
  const [search, setSearch] = useState("");
  // Search asks the engine a moment after typing stops.
  useEffect(() => { const timer = window.setTimeout(() => setSearch(query.trim()), 180); return () => window.clearTimeout(timer); }, [query]);
  const { data: all, error: listError, reload: reloadAll } = useNative<NoteItem[]>("notes_list", {}, ["notes-changed"]);
  const [view, setView] = useRemembered("notes", "all", ["all", "follow"] as const);
  const meetings = useMemo(() => (all ?? []).filter(note => note.kind === "meeting")
    .sort((a, b) => b.created_at - a.created_at), [all]);
  const hasMeetings = meetings.length > 0 && platform() !== "windows";
  const following = hasMeetings && view === "follow";
  const [target, setTarget] = useState<FollowUpTarget | null>(null);
  const clearTarget = useCallback((refresh: boolean) => {
    setTarget(null);
    if (refresh) reloadAll();
  }, [reloadAll]);
  const found = useSearch(following ? "" : search);
  const notes = search ? found ?? all : all;
  const [selected, setSelected] = useState<string | null>(section ?? null);
  const [confirm, setConfirm] = useState<NoteItem | null>(null);
  const page = useRef<HTMLDivElement>(null);
  const deletedId = useRef<string | null>(null);
  const restoreList = useRef<{ deletedId?: string } | null>(null);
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
      if (page.current?.querySelector("aside")?.contains(document.activeElement)) {
        page.current.querySelector<HTMLButtonElement>("header button")?.focus();
      }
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
  const openFollowUp = useCallback((next: FollowUpTarget) => { setTarget(next); choose(next.id); }, [choose]);
  useEffect(() => { if (target && target.id !== selected) setTarget(null); }, [selected, target]);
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
      focusTitle.current = true; setView("all"); setQuery(""); choose(note.id); reloadAll();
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
      await invoke("notes_delete", { id: note.id });
      deletedId.current = note.id;
      drafts.delete(note.id); leaving.delete(note.id);
      restoreList.current = { deletedId: note.id };
      notify({ tone: "success", title: t("deleted") });
    }
    catch (failure) { notify({ tone: "danger", title: t("failed"), description: errorMessage(failure) }); throw failure; }
  };
  // Both Retry and the deleted note's More button disappear. Wait for the new selection
  // and the dialog to settle. Leave focus alone if the person has already moved on.
  useEffect(() => {
    const pending = restoreList.current;
    if (!pending || confirm || !all || all.some(note => note.id === pending.deletedId)) return;
    if (all.length && !all.some(note => note.id === selected)) return;
    restoreList.current = null;
    if (document.activeElement !== document.body || !page.current) return;
    const list = page.current.querySelector("aside:not([hidden])");
    const next = list?.querySelector<HTMLElement>("[data-note][aria-current]")
      ?? list?.querySelector<HTMLElement>("input[type=search]")
      ?? page.current.querySelector<HTMLElement>("[data-new-note]");
    next?.focus();
  }, [all, confirm, selected]);
  /** An accepted invitation: its copy appears a moment later (SharedSync), and opens. */
  const openShared = useRef<string | null>(null);
  useEffect(() => {
    const wanted = openShared.current;
    const copy = wanted ? all?.find(note => note.shared?.id === wanted) : undefined;
    if (copy) { openShared.current = null; setSelected(copy.id); }
  }, [all]);
  // Kept between renders, so a key typed in the search field doesn't draw the lists again.
  const groups = useMemo(() => [(notes ?? []).filter(note => search || !others(note)), search ? [] : (all ?? []).filter(others)], [notes, all, search]);
  const askDelete = useCallback((id: string) => setConfirm(allRef.current?.find(note => note.id === id) ?? null), []);
  const closeConfirm = useCallback(() => setConfirm(null), []);

  // The notes couldn't be opened (the engine never replaces a file it can't read): say so, with a way to ask again.
  if (!all && listError) return <><PageHeader title={t("title")} /><LoadError error={listError} onRetry={() => { restoreList.current = {}; reloadAll(); }} /></>;
  if (!all) return <div className="flex justify-center py-24 text-muted"><Spinner size={20} /></div>;
  const current = all.find(note => note.id === selected) ?? null;

  const listKeys = platform() === "windows" ? "Ctrl+\\" : "⌘\\";

  return (
    // The shell leaves room under every page; here the note runs to the window's foot, where the ask box sits.
    // flow-root keeps the bar's negative margin inside, so the page itself starts where it did under the spinner.
    <div ref={page} className={all.length ? "flow-root -mb-12" : undefined}>
      {all.length === 0 ? (<>
        {/* With no notes the headline sits where every screen's does, and the empty state's button is the one way in. */}
        <PageHeader title={t("title")} />
        <div className="max-w-[420px]"><Invitations onOpen={id => { openShared.current = id; }} /></div>
        <EmptyState title={t("empty.title")} description={t("empty.description")}
          action={<Button data-new-note variant="primary" icon={<RiAddLine size={17} />} loading={creating} onClick={create}>{t("empty.action")}</Button>} />
      </>) : (<>
        {/* The bar lies over the window's top strip and stays there as the note scrolls. Only its buttons take the
            pointer, so the strip under it still moves the window. It appears once the page has arrived. */}
        <header className="pointer-events-none sticky top-0 z-20 -mt-[44px] flex h-[44px] items-center justify-between gap-4 [&_button]:pointer-events-auto"
          style={{ animation: "sz-fade 180ms var(--ease-out-soft) 260ms both" }}>
          <div className="flex min-w-0 items-center gap-2.5">
            <IconButton label={t(listHidden ? "list.show" : "list.hide", { keys: listKeys })} aria-pressed={!listHidden} aria-keyshortcuts={primaryShortcut("\\")}
              className={cx("-ml-2", !listHidden && "!text-ink")} onClick={toggleList}>
              <RiLayoutLeftLine size={18} />
            </IconButton>
            <h1 className="text-[18px] leading-none font-semibold tracking-[-0.015em] text-ink">{t("title")}</h1>
          </div>
          <Button data-new-note variant="primary" size="sm" icon={<RiAddLine size={16} />} loading={creating} onClick={create}>{t("new")}</Button>
        </header>
        <div className={cx("grid gap-8 pt-2", listHidden ? "grid-cols-1" : "grid-cols-[260px_minmax(0,1fr)]")}>
          <aside hidden={listHidden} className={cx("sticky top-[52px] max-h-[calc(100vh-76px)] flex-col self-start", !listHidden && "flex")}>
            {hasMeetings && <Tabs value={view} onChange={setView} className="mb-2 [&_button]:flex-1"
              options={[{ value: "all", label: t("follow.all") }, { value: "follow", label: t("follow.title") }]} />}
            {following ? (
              <FollowUps key={JSON.stringify([account?.convex_url, account?.user_id])} hidden={listHidden}
                meetings={meetings} onOpen={openFollowUp} listError={!!listError} reload={reloadAll} />
            ) : <>
              <SearchField value={query} onChange={event => setQuery(event.target.value)} placeholder={t("search")} aria-label={t("search")} />
              <div data-note-scroller className="mt-3 min-h-0 flex-1 overflow-y-auto px-2 -mx-2 pb-4">
                {!listHidden && <Invitations onOpen={id => { openShared.current = id; }} />}
                {/* Notes others shared with the person come after their own, under a heading of their own. */}
                {groups.map((group, index) => group.length > 0 && (
                  <section key={index} aria-label={index ? t("share.group") : undefined}>
                    {index > 0 && <h3 className="sz-title mt-5 mb-1 px-2">{t("share.group")}</h3>}
                    <NoteList notes={group} selected={selected} now={now} onSelect={setSelected} />
                  </section>
                ))}
              </div>
              {search && notes?.length === 0 && <NoMatch clear={t("clear_search")} onClear={() => setQuery("")}>{t("no_match", { query: search })}</NoMatch>}
            </>}
          </aside>

          {/* Alone on the page, the note keeps a comfortable measure in the middle of it. */}
          <div className={cx("min-w-0", listHidden && "mx-auto w-full max-w-[720px]")}>
            {/* Outside All notes, invitations stay with the open note. */}
            {(listHidden || following) && <Invitations onOpen={id => { openShared.current = id; }} />}
            {current ? (
              <NoteView key={current.id} id={current.id} listed={listError ? null : current} focusTitle={focusTitle} deletedId={deletedId} onDelete={askDelete}
                target={target?.id === current.id ? target : null} clearTarget={clearTarget} onFollowUp={openFollowUp} />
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

/** Someone else's note, shared with the person. */
const others = (note: NoteItem) => !!note.shared && note.shared.role !== "owner";

/** The chat part of notes_get (and notes_undo, which answers the same way). */
const threadOf = (value: Note): NoteThread => ({
  id: value.id, chat: value.chat ?? [], thinking: !!value.thinking, error: value.error ?? null, tasks: value.tasks ?? [],
  can_undo: value.can_undo, has_key: value.has_key ?? true, approval_waiting: !!value.approval_waiting,
});

/** One note: its title, its text, and Sayzen at its foot. Typing saves on its own a moment after it stops. Memoized:
 *  a search typed beside it doesn't draw the note again. */
const NoteView = memo(function NoteView({ id, listed, focusTitle, deletedId, onDelete, target, clearTarget, onFollowUp }: {
  target: FollowUpTarget | null; clearTarget: (refresh: boolean) => void; onFollowUp: (target: FollowUpTarget) => void;
  listed: NoteItem | null; id: string; deletedId: RefObject<string | null>; focusTitle: RefObject<boolean>; onDelete: (id: string) => void }) {
  const { t } = useTranslation("notes");
  const notify = useToast();
  const [note, setNote] = useState<Note | null>(null);
  const [thread, setThread] = useState<NoteThread | null>(null);
  const [title, setTitle] = useState("");
  const [replacement, setReplacement] = useState<Replacement | null>(null);
  const [saveFailed, setSaveFailed] = useState(false);
  const titleField = useRef<HTMLInputElement>(null);
  // What waits to be saved, the version the engine last confirmed, and the save under way.
  const pending = useRef<Edit | null>(null);
  const uncertain = useRef(false);
  const copy = useRef<ConflictCopy | null>(null);
  const [copyChecked, setCopyChecked] = useState(false);
  const [retryingSave, setRetryingSave] = useState(false);
  const retryFocus = useActionFocus(retryingSave);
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
    if (pending.current || saving.current || value.updated_at < (base.current ?? 0)) return;
    show(value);
  }, () => {}), [id, show]);

  /** Why the note couldn't be opened, when it couldn't. */
  const retrying = useRef(false);
  const [loadError, setLoadError] = useState<BridgeError | null>(null);
  const open = useCallback(() => {
    setLoadError(null);
    void Promise.resolve(leaving.get(id)).then(() => invoke<Note>("notes_get", { id })).then(value => {
      const draft = drafts.get(id);
      const restore = draft && !value.shared && !matchesEdit(value, draft.change);
      if (restore) {
        pending.current = draft.change;
        failed.current = true;
        uncertain.current = draft.uncertain;
        copy.current = draft.copy;
        setSaveFailed(true);
      } else drafts.delete(id);
      const initial = restore ? { ...value, ...draft.change } : value;
      body.current = initial.body; setNote(initial); setTitle(initial.title);
      base.current = restore ? draft.base : value.updated_at;
      setThread(threadOf(value));
    }, failure => setLoadError(failure as BridgeError));
  }, [id]);
  useEffect(open, [open]);

  // A timeout can arrive after the engine committed. Read before letting a retry write again.
  const save = useCallback(async (change: Edit) => {
    if (copy.current) throw { code: "conflict" };
    if (uncertain.current) {
      const current = await invoke<Note>("notes_get", { id });
      if (matchesEdit(current, change)) return current;
      if (current.updated_at !== base.current) throw { code: "conflict" };
    }
    try {
      return await invoke<Note>("notes_update", { id, ...change, base_updated_at: base.current });
    } catch (failure) {
      if ((failure as BridgeError)?.code === "timeout") {
        uncertain.current = true;
        const current = await invoke<Note>("notes_get", { id });
        if (matchesEdit(current, change)) return current;
      }
      throw failure;
    }
  }, [id]);

  // Do not turn a failed save into a retry from a refresh, navigation or a second waiting caller.
  const flush = useCallback(async (saveAsNew = false): Promise<boolean> => {
    window.clearTimeout(timer.current);
    while (saving.current) await saving.current;
    if (failed.current) return false;
    const change = pending.current;
    if (!change) return true;
    pending.current = null;
    const keep = () => {
      // A conflict draft belongs to the version the person was editing. Reopening must
      // not fill its unedited fields from the now different original.
      pending.current = copy.current ? { title: shownTitle.current, body: body.current } : { ...change, ...pending.current };
      failed.current = true;
      setSaveFailed(true);
      window.clearTimeout(timer.current);
    };
    saving.current = save(change).then(saved => {
      uncertain.current = false;
      drafts.delete(id);
      base.current = saved.updated_at; setNote(current => current ? { ...current, ...saved, chat: current.chat } : current);
      setThread(current => current ? { ...current, can_undo: saved.can_undo } : current);
      if (!pending.current) setSaveFailed(false);
    }, async (failure: BridgeError) => {
      if (failure?.code !== "conflict") { keep(); return; }
      // Keep the person's version separately. Never overwrite an edit made by Sayzen.
      try {
        const named = () => t("draft_title", { title: shownTitle.current });
        // Only the explicit Save as new note action may start another create after a timeout.
        if (!copy.current || saveAsNew) {
          setCopyChecked(false);
          const draft = { title: named(), body: body.current };
          try {
            const created = await invoke<Note>("notes_create", { ...draft, kind: "note" });
            copy.current = { ...draft, id: created.id };
          } catch (error) {
            // A lost create reply has no safe retry key. Check for the complete text instead.
            if ((error as BridgeError)?.code !== "timeout") throw error;
            copy.current = draft;
          }
        }
        const kept = copy.current;
        if (!kept.id) {
          const list = await invoke<NoteItem[]>("notes_list");
          const candidates = list.filter(item => item.id !== id && !item.shared && item.title === kept.title.trim().replace(/\s+/g, " "));
          const candidate = candidates.length === 1 && await invoke<Note>("notes_get", { id: candidates[0]!.id });
          if (!candidate || candidate.shared || !matchesEdit(candidate, kept) || body.current !== kept.body || named() !== kept.title) {
            // A text match cannot identify a note to update. Leave every candidate intact.
            setCopyChecked(true);
            keep(); return;
          }
        } else if (body.current !== kept.body || named() !== kept.title) {
          const next = { title: named(), body: body.current };
          const current = await invoke<Note>("notes_get", { id: kept.id });
          if (current.shared) { keep(); return; }
          if (!matchesEdit(current, next)) {
            if (!matchesEdit(current, kept)) { keep(); return; }
            await invoke<Note>("notes_update", { id: kept.id, ...next, base_updated_at: current.updated_at });
          }
          Object.assign(kept, next);
        }
        const original = await invoke<Note>("notes_get", { id });
        if (body.current !== kept.body || named() !== kept.title) { keep(); return; }
        copy.current = null;
        setCopyChecked(false);
        pending.current = null; window.clearTimeout(timer.current);
        uncertain.current = false;
        drafts.delete(id);
        setSaveFailed(false);
        show(original);
        notify({ tone: "danger", title: t("conflict") });
      } catch { keep(); }
    }).finally(() => { saving.current = null; });
    await saving.current;
    return !failed.current && !pending.current;
  }, [id, notify, save, show, t]);

  const schedule = (change: Edit) => {
    pending.current = { ...pending.current, ...change };
    if (failed.current && copy.current && !copy.current.id) return;
    failed.current = false;
    window.clearTimeout(timer.current);
    timer.current = window.setTimeout(() => { void flush(); }, 500);
  };
  const retrySave = async (saveAsNew = false) => {
    if (saving.current || retryingSave) return;
    retryFocus.remember();
    setRetryingSave(true);
    failed.current = false;
    try {
      if (await flush(saveAsNew) && document.activeElement === document.body) titleField.current?.focus();
    } finally { setRetryingSave(false); }
  };
  const local = useRef(false);
  local.current = !!note && !note.shared;
  useEffect(() => () => {
    if (deletedId.current === id) { window.clearTimeout(timer.current); return; }
    if (!saving.current && !pending.current) return;
    const finalSave = flush().then(() => {
      if (leaving.get(id) !== finalSave) return;
      leaving.delete(id);
      if (local.current && pending.current) {
        drafts.set(id, { change: pending.current, base: base.current, uncertain: uncertain.current, copy: copy.current });
        notify({ tone: "danger", title: t("draft_kept") });
      }
    });
    leaving.set(id, finalSave);
  }, [deletedId, flush, id, notify, t]);

  useEffect(() => {
    if (!note) return;
    if (focusTitle.current || (retrying.current && document.activeElement === document.body)) titleField.current?.focus();
    focusTitle.current = false;
    retrying.current = false;
  }, [note, focusTitle]);

  // Sayzen changed this note (a tool, another conversation): the page saves what's waiting, then shows its version.
  // The shared text reached this copy: an editor that syncs has it already (only the title and version are taken);
  // one that doesn't shows it.
  // Linked to a shared note or unlinked (Share, Stop sharing, Leave, or the list finding it gone): what's waiting is
  // saved first, then the note's sharing is taken, which switches the editor. Just shared, the person's latest text is
  // carried into the shared one, so nothing typed on the way is lost; unlinked, the local editor opens on that text.
  // Invalidate immediately, even while the existing list refresh is still in flight.
  const invalidated = useRef<NoteItem | null>(null);
  const latestRow = useRef(listed);
  latestRow.current = listed;
  const wasShared = useRef(false);
  wasShared.current = !!note?.shared;
  useEffect(() => listen<NotesChanged>("notes-changed", change => {
    if (!change?.id || change.id === id) invalidated.current = latestRow.current;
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

  const checkingCopy = copy.current && !copy.current.id;
  const saveWarning = checkingCopy
    ? (copyChecked ? "copy_checked" : "copy_unconfirmed")
    : (uncertain.current ? "unconfirmed" : "save_failed");
  const meeting = useMemo(() => note?.kind === "meeting" ? meetingInfo(note.meeting) : null, [note?.kind, note?.meeting]);
  const openItems = useMemo(() => {
    if (note?.kind !== "meeting") return [];
    try { return meetingChecklist(note.body).filter(item => !item.done); }
    catch { return []; }
  }, [note?.kind, note?.body]);
  const annotation = useMemo(() => annotationInfo(note?.annotation), [note?.annotation]);
  if ((!note || !thread) && loadError) return <div className="min-w-0"><LoadError error={loadError} onRetry={() => { retrying.current = true; open(); }} /></div>;
  if (!note || !thread) return <div className="flex justify-center py-20 text-muted"><Spinner size={18} /></div>;
  const canCopyTasks = () => platform() === "macos" && listed !== null && listed !== invalidated.current &&
    listed.kind === "meeting" && listed.shared === null && listed.updated_at === note.updated_at &&
    note.kind === "meeting" && note.shared === null && note.shared_by === null && deletedId.current !== id &&
    base.current === note.updated_at && body.current === note.body && !pending.current && !saving.current && !failed.current;

  // Someone else's meeting (shared with the person, or kept once sharing ended) names who recorded it: their turns
  // aren't the person's "You" (NoteProvenance in NotesStore.swift).
  const sharer = note.shared && note.shared.role !== "owner" ? { name: note.shared.owner_name, email: note.shared.owner_email } : note.shared_by;
  const recordedBy = sharer ? sharer.name || sharer.email || t("share.someone") : undefined;

  return (
    // From under the bar to the window's foot, so a short note still has the ask box at the bottom of the window.
    <article className="flex min-h-[calc(100vh-52px)] min-w-0 flex-col">
      <div className="@container flex items-start gap-4">
        <input ref={titleField} value={title} placeholder={t("title_placeholder")} aria-label={t("title_placeholder")} spellCheck readOnly={!writable}
          onChange={event => retitle(event.target.value)}
          onKeyDown={event => { if (event.key === "Enter") { event.preventDefault(); document.querySelector<HTMLElement>("[data-note-body]")?.focus(); } }}
          className="min-w-0 flex-1 self-center bg-transparent text-[32px] @max-[360px]:text-[24px] leading-[1.15] font-semibold tracking-[-0.015em] text-ink rounded-[5px] placeholder:text-faint text-ellipsis focus:text-clip" />
        <div className="flex h-9 shrink-0 items-center gap-1">
          <Button size="sm" variant="ghost" icon={<RiUserSharedLine size={15} />} onClick={() => setSharingOpen(true)}>{t("share.share")}</Button>
          <Menu
            items={[{ label: t("delete"), icon: <RiDeleteBinLine size={17} />, danger: true, onSelect: () => onDelete(id) }]}
            trigger={(toggle, open) => <IconButton label={t("more")} aria-haspopup="menu" aria-expanded={open} onClick={toggle}><RiMore2Fill size={18} /></IconButton>}
          />
        </div>
      </div>
      {saveFailed && <div className="mt-2 flex flex-wrap items-center gap-2">
        <span role="alert" className="text-[13px] text-warning">{t(saveWarning)}</span>
        <Button ref={retryFocus.action} size="sm" loading={retryingSave} onClick={() => retrySave()}>{t(checkingCopy ? "check_copy" : "retry_save")}</Button>
        {checkingCopy && copyChecked && <Button size="sm" disabled={retryingSave} onClick={() => retrySave(true)}>{t("save_as_new")}</Button>}
      </div>}
      <NoteSharing open={sharingOpen} onClose={() => setSharingOpen(false)} note={note} flush={flush} />
      {(meeting || openItems.length > 0) && <MeetingFacts info={meeting} noteId={note.id}>
        {openItems.length > 0 && <button type="button" className="inline-flex items-center gap-1 text-[12px] font-medium text-accent-ink underline-offset-2 hover:underline"
          onClick={() => onFollowUp({ id, version: note.updated_at, item: openItems[0]! })}>
          {t("follow.open", { count: openItems.length })}
          <RiArrowDownLine size={13} aria-hidden />
        </button>}
      </MeetingFacts>}
      <FocusFollowUp value={target && {
        item: target.item, current: () => note.updated_at === target.version && !pending.current && !saving.current,
        finish: reason => {
          clearTarget(reason === "follow.changed");
          if (reason) notify({ title: t(reason) });
        },
      }}>
        {sharing.synced && sharing.link ? (
          <SharedEditorView link={sharing.link} editable={sharing.canWrite} placeholder={t("body_placeholder")} label={t("body_label")} className="mt-5 flex-1 pb-10"
            carry={carry} onCarried={() => setCarry(null)} onDiverged={keepCarried}
            onChange={markdown => { if (markdown !== body.current) { body.current = markdown; schedule({ body: markdown }); } }} />
        ) : (
          <NoteEditor canCopyTasks={canCopyTasks}
            markdown={note.body} replacement={replacement} placeholder={t("body_placeholder")} label={t("body_label")} sourceNotice={t("source_notice")} className="mt-5 flex-1 pb-10"
            editable={writable} onChange={markdown => { body.current = markdown; schedule({ body: markdown }); }} />
        )}
      </FocusFollowUp>
      {meeting && <MeetingTranscript info={meeting} recordedBy={recordedBy} />}
      {annotation && <AnnotationFrames noteId={note.id} info={annotation} />}
      <div className="sticky bottom-0 z-[5] -mx-3 mt-4 bg-page px-3 pt-3 pb-6">
        <Ask thread={thread} onAsk={ask} onStop={stop} onUndo={undo} />
      </div>
    </article>
  );
});
