import { RiDeleteBinLine, RiMore2Fill } from "@remixicon/react";
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke, listen } from "@/lib/bridge";
import { useRemembered } from "@/lib/remember";
import { useNavigation } from "@/app/navigation";
import { Button, EmptyState, IconButton, LoadError, Menu, PageHeader, SearchField, Spinner, Tabs, cx, ease, play, useToast } from "@/ui";
import { ConfirmDialog, ListHeader, NoMatch, RowChevron, useFailure } from "@/screens/library-shared";
import { SessionDetail, type ReplyDraft } from "./SessionDetail";
import { SessionPreview } from "./SessionPreview";
import { appName, sessionTime, type Page, type Session } from "./model";

const PAGE = 25;

/** History's kinds (AppBackend.kind): dictation, Commands (held-key questions) and Assistant (conversations). */
const kinds = ["all", "dictation", "command", "assistant"] as const;
type Kind = (typeof kinds)[number];
const kindArgument = (kind: Kind) => (kind === "all" ? {} : { kind });

/** The first page from the last visit: shown at once when History opens again, while it reloads (as useNative does). */
let lastFirstPage: { sessions: Session[]; hasMore: boolean } | undefined;

/** Sessions newest first, a page at a time, of one kind or all. Changes reload every page loaded so far. */
function useHistoryPages(kind: Kind) {
  const [sessions, setSessions] = useState<Session[] | undefined>(() => (kind === "all" ? lastFirstPage?.sessions : undefined));
  const [error, setError] = useState<{ message: string; more?: boolean } | null>(null);
  const [hasMore, setHasMore] = useState(() => lastFirstPage?.hasMore ?? false);
  const [loading, setLoading] = useState(false);
  const pages = useRef(0);
  const generation = useRef(0);

  const load = useCallback(async (count: number) => {
    const current = ++generation.current;
    setError(null);
    setLoading(true);
    try {
      const all: Session[] = [];
      let more = false, seen = 0;
      for (let page = 1; page <= count; page++) {
        const result = await invoke<Page>("get_history", { page, limit: PAGE, ...kindArgument(kind) });
        if (current !== generation.current) return;
        all.push(...result.sessions); more = result.pagination.has_more; seen = page;
        // What the next visit opens on is always the first page as it is now, however many pages are loaded: kept only
        // while one page was, it went stale after a delete further down and showed deleted sessions again.
        if (page === 1 && kind === "all") lastFirstPage = { sessions: result.sessions, hasMore: more };
        if (!more) break;
      }
      pages.current = seen; setSessions(all); setHasMore(more);
    } catch (failure) { if (current === generation.current) setError({ message: errorMessage(failure) }); }
    finally { if (current === generation.current) setLoading(false); }
  }, [kind]);

  const more = useCallback(async () => {
    if (loading || !hasMore) return;
    const current = ++generation.current, page = pages.current + 1;
    setError(null);
    setLoading(true);
    try {
      const result = await invoke<Page>("get_history", { page, limit: PAGE, ...kindArgument(kind) });
      if (current !== generation.current) return;
      pages.current = page; setHasMore(result.pagination.has_more);
      setSessions(value => {
        const ids = new Set((value ?? []).map(item => item.session.id));
        return [...(value ?? []), ...result.sessions.filter(item => !ids.has(item.session.id))];
      });
    } catch (failure) { if (current === generation.current) setError({ message: errorMessage(failure), more: true }); }
    finally { if (current === generation.current) setLoading(false); }
  }, [loading, hasMore, kind]);

  // A change seen under another kind isn't in the kept first page of "all": the next visit loads instead.
  const refresh = useCallback(() => { if (kind !== "all") lastFirstPage = undefined; return load(Math.max(1, pages.current)); }, [load, kind]);
  // Another kind starts again from its first page.
  useLayoutEffect(() => {
    pages.current = 0;
    setSessions(kind === "all" ? lastFirstPage?.sessions : undefined);
    setHasMore(kind === "all" && !!lastFirstPage?.hasMore);
    load(1);
    return () => { generation.current++; };
  }, [kind, load]);
  useEffect(() => listen("history-updated", refresh), [refresh]);
  return { sessions, error, hasMore, loading, more, refresh };
}

/** Date and time formats, made once per language: building one is far dearer than using it, and History formats
 *  a time for every row and a day for every group. */
const formats = new Map<string, { time: Intl.DateTimeFormat; day: Intl.DateTimeFormat; dayWithYear: Intl.DateTimeFormat }>();
function formatsFor(language: string) {
  let value = formats.get(language);
  if (!value) {
    value = {
      time: new Intl.DateTimeFormat(language, { hour: "2-digit", minute: "2-digit", hourCycle: "h23" }),
      day: new Intl.DateTimeFormat(language, { weekday: "long", day: "numeric", month: "long" }),
      dayWithYear: new Intl.DateTimeFormat(language, { weekday: "long", day: "numeric", month: "long", year: "numeric" }),
    };
    formats.set(language, value);
  }
  return value;
}

/** Today, yesterday, or the date; `today` is midnight this morning, worked out once per list rather than per row. */
function dayLabel(date: Date, today: Date, language: string, t: (key: string) => string) {
  const day = new Date(date); day.setHours(0, 0, 0, 0);
  const difference = Math.round((today.getTime() - day.getTime()) / 86_400_000);
  if (difference === 0) return t("today");
  if (difference === 1) return t("yesterday");
  const { day: sameYear, dayWithYear } = formatsFor(language);
  return (date.getFullYear() !== today.getFullYear() ? dayWithYear : sameYear).format(date);
}

/** Opening a session and going back swap the list and the session at once; the arriving view fades in (rising a
 *  little when a session opens). Nothing is copied or measured, so the switch costs one render. */
function useViewSwitch() {
  const list = useRef<HTMLDivElement>(null);
  const detail = useRef<HTMLDivElement>(null);
  /** Plays the arriving view's part once it has rendered (and History has put its scroll back). */
  const arrive = (selected: string | null) => {
    if (selected) play(detail.current, [{ opacity: 0, transform: "translateY(4px)" }, { opacity: 1, transform: "none" }], { duration: 180 });
    else play(list.current, [{ opacity: 0 }, { opacity: 1 }], { duration: 140, easing: ease.linear });
  };
  return { list, detail, arrive };
}

export default function History() {
  const { t, i18n } = useTranslation("history");
  const notify = useToast();
  const fail = useFailure();
  const { section } = useNavigation();
  const [kind, setKind] = useRemembered<Kind>("history", "all", kinds);
  const { sessions, error, hasMore, loading, more, refresh } = useHistoryPages(kind);
  const [query, setQuery] = useState("");
  const [results, setResults] = useState<{ items: Session[]; error?: never } | { error: { message: string }; items?: never } | null>(null);
  const [selected, setSelected] = useState<string | null>(section ?? null);
  // Only this visit to History owns these drafts. A session can still have a send in
  // flight when a palette jump replaces its detail, or when the person jumps back.
  const [drafts, setDrafts] = useState(() => new Map<string, ReplyDraft>());
  useEffect(() => listen("account-changed", () => setDrafts(new Map())), []);
  const updateDraft = (id: string, change: (current: ReplyDraft) => ReplyDraft) => {
    setDrafts(previous => {
      const current = previous.get(id) ?? { text: "" };
      const next = change(current);
      if (next === current) return previous;
      const updated = new Map(previous);
      if (next.text || next.pending) updated.set(id, next);
      else updated.delete(id);
      return updated;
    });
  };
  const [confirmAll, setConfirmAll] = useState(false);
  // Delete all clears every category, so its confirmation counts them all, not just the tab shown.
  const [allCount, setAllCount] = useState(0);
  const askDeleteAll = () => invoke<Page>("get_history", { page: 1, limit: 1 })
    .then(result => { setAllCount(result.pagination.total); setConfirmAll(true); }, fail);
  const closeConfirm = useCallback(() => setConfirmAll(false), []);
  const scroll = useRef(0);
  const openedRow = useRef<string | null>(null);
  const text = query.trim();
  const searching = text.length > 0;
  // A search runs again when History changes underneath it, not whenever the list behind it reloads a page.
  const [revision, setRevision] = useState(0);
  useEffect(() => listen("history-updated", () => setRevision(value => value + 1)), []);
  const reload = useCallback(() => { setRevision(value => value + 1); return refresh(); }, [refresh]);

  useEffect(() => { if (section) setSelected(section); }, [section]);

  // Keep the list in place on background refresh, but never show another search's rows.
  useLayoutEffect(() => { setResults(null); }, [text, kind]);
  useLayoutEffect(() => {
    if (!searching) return;
    let cancelled = false;
    const timer = setTimeout(() => {
      invoke<Session[]>("search_transcripts", { query: text, limit: 50, ...kindArgument(kind) }).then(
        items => { if (!cancelled) setResults({ items }); },
        failure => { if (!cancelled) setResults({ error: { message: errorMessage(failure) } }); },
      );
    }, 200);
    return () => { cancelled = true; clearTimeout(timer); };
  }, [text, searching, revision, kind]);

  const main = () => document.querySelector("main");
  const view = useViewSwitch();
  const open = (id: string) => {
    openedRow.current = id;
    scroll.current = main()?.scrollTop ?? 0;
    setSelected(id);
    main()?.scrollTo({ top: 0 });
  };
  const back = () => setSelected(null);
  // Skipped on the first render: a session opened from elsewhere, or the list on arrival, needs no fade of its own.
  const switched = useRef(false);
  useLayoutEffect(() => {
    if (!switched.current) { switched.current = true; return; }
    if (!selected) {
      main()?.scrollTo({ top: scroll.current });
      if (openedRow.current) {
        view.list.current?.querySelector<HTMLElement>(`[data-session="${CSS.escape(openedRow.current)}"]`)?.focus({ preventScroll: true });
        openedRow.current = null;
      }
    }
    view.arrive(selected);
  }, [selected]); // eslint-disable-line react-hooks/exhaustive-deps

  const shown = searching ? results?.items : sessions;
  const problem = searching ? results?.error : error?.more ? null : error;
  const retrySearch = () => { setResults(null); setRevision(value => value + 1); };
  const groups = useMemo(() => {
    const today = new Date(); today.setHours(0, 0, 0, 0);
    const { time } = formatsFor(i18n.language);
    const out: { label: string; items: { item: Session; time: string }[] }[] = [];
    for (const item of shown ?? []) {
      const at = sessionTime(item);
      const label = dayLabel(at, today, i18n.language, t);
      const row = { item, time: time.format(at) };
      if (out.at(-1)?.label === label) out.at(-1)!.items.push(row); else out.push({ label, items: [row] });
    }
    return out;
  }, [shown, i18n.language, t]);

  const removeAll = () => invoke("delete_all_history").then(() => { setDrafts(new Map()); reload(); notify({ tone: "success", title: t("deleted_all") }); }, failure => { fail(failure); throw failure; });

  if (selected) return (
    <div ref={view.detail}>
      <SessionDetail key={selected} id={selected} draft={drafts.get(selected)} onBack={back}
        updateDraft={change => updateDraft(selected, change)}
        onDeleted={() => {
          updateDraft(selected, () => ({ text: "" }));
          setSelected(current => current === selected ? null : current);
          reload();
        }} />
    </div>
  );

  return (
    <div ref={view.list}>
      <PageHeader
        title={t("title")}
        actions={!!sessions?.length && <Menu
          items={[{ label: t("delete_all"), icon: <RiDeleteBinLine size={17} />, danger: true, onSelect: askDeleteAll }]}
          trigger={(toggle, isOpen) => <IconButton label={t("more")} aria-haspopup="menu" aria-expanded={isOpen} onClick={toggle} className="size-9"><RiMore2Fill size={18} /></IconButton>}
        />}
      />

      <div className="mb-4 flex flex-wrap items-center gap-3">
        <Tabs<Kind> value={kind} onChange={setKind} className="[&>button]:h-8" options={kinds.map(value => ({ value, label: t(`tabs.${value}`) }))} />
        <SearchField value={query} onChange={event => setQuery(event.target.value)} placeholder={t("search")} aria-label={t("search")} className="min-w-48 flex-1" />
      </div>
      {problem && <div role="alert"><LoadError error={problem} onRetry={searching ? retrySearch : refresh} /></div>}
      {!problem && !shown && <div className="flex justify-center py-10 text-muted"><Spinner size={18} /></div>}
      {!problem && shown?.length === 0 && (
        searching ? (
          <NoMatch className="[overflow-wrap:anywhere]" clear={t("clear_search")} onClear={() => {
            setQuery("");
            view.list.current?.querySelector("input")?.focus();
          }}>{t("no_match", { query: text })}</NoMatch>
        ) : <EmptyState title={t(`empty.${kind}`)} />
      )}
      {groups.map(group => (
        <section key={group.label} className="mb-5" aria-label={group.label}>
          <ListHeader label={group.label} />
          <ul>
            {group.items.map(({ item, time }) => {
              const app = appName(item), failed = item.session.status === "failed";
              return (
                <li key={item.session.id}>
                  <button type="button" onClick={() => open(item.session.id)} data-session={item.session.id}
                    className="-mx-2.5 flex h-10 w-[calc(100%+20px)] items-center gap-3 rounded-[8px] px-2.5 text-left text-[13.5px] transition-colors duration-150 hover:bg-tint">
                    <time dateTime={item.session.created_at} className="w-10 shrink-0 text-[13px] text-muted tabular-nums">
                      {time}
                    </time>
                    <span className={cx("min-w-0 flex-1 truncate", failed ? "text-danger" : "text-ink")}>
                      <SessionPreview item={item} query={text} />
                    </span>
                    {/* A dictation is the ordinary case; a question, a conversation or a failure says so. */}
                    {failed ? <span className="sz-status shrink-0 !text-danger">{t("failed")}</span>
                      : kind === "all" && item.session.mode !== "dictation" && <span className="shrink-0 text-[13px] text-muted">{t(`kind.${item.session.mode}`)}</span>}
                    {app ? <AppMark src={item.session.app_icon_path} name={app} /> : <span aria-hidden className="w-[18px] shrink-0" />}
                    <RowChevron />
                  </button>
                </li>
              );
            })}
          </ul>
        </section>
      ))}
      {!searching && error?.more ? (
        <div role="alert"><LoadError error={error} onRetry={more} /></div>
      ) : !searching && hasMore && (
        <div className="flex justify-center py-4">
          <Button size="sm" loading={loading} onClick={more}>{t("load_more")}</Button>
        </div>
      )}

      <ConfirmDialog open={confirmAll} onClose={closeConfirm} onConfirm={removeAll}
        title={t("confirm_all.title")} description={t("confirm_all.description", { count: allCount })} confirm={t("confirm_all.confirm")} />
    </div>
  );
}

/** The app something was dictated into: its icon, or its name when it has none. */
function AppMark({ src, name }: { src?: string | null; name: string }) {
  const [failed, setFailed] = useState(false);
  if (!src || failed) return <span className="max-w-[160px] shrink-0 truncate text-[13px] text-muted">{name}</span>;
  return <img src={src} alt={name} title={name} onError={() => setFailed(true)} className="size-[18px] shrink-0 object-contain" />;
}
