import { RiDeleteBinLine, RiMore2Fill } from "@remixicon/react";
import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { invoke, listen } from "@/lib/bridge";
import { useNavigation } from "@/app/navigation";
import { Button, EmptyState, IconButton, Menu, PageHeader, SearchField, Spinner, Tabs, cx, ease, play, useToast } from "@/ui";
import { ConfirmDialog, ListHeader, NoMatch, useFailure } from "@/screens/library-shared";
import { AppIcon } from "@/screens/formatting/Kinds";
import { SessionDetail } from "./SessionDetail";
import { appName, firstLine, sessionTime, type Page, type Session } from "./model";

const PAGE = 25;

/** History's kinds (AppBackend.kind): dictation, Commands (held-key questions) and Assistant (conversations). */
const kinds = ["all", "dictation", "command", "assistant"] as const;
type Kind = (typeof kinds)[number];
const kindArgument = (kind: Kind) => (kind === "all" ? {} : { kind });

/** The first page from the last visit: shown at once when History opens again, while it reloads (as useNative does). */
let lastFirstPage: { sessions: Session[]; total: number; hasMore: boolean } | undefined;

/** Sessions newest first, a page at a time, of one kind or all. Changes reload every page loaded so far. */
function useHistoryPages(kind: Kind) {
  const [sessions, setSessions] = useState<Session[] | undefined>(() => (kind === "all" ? lastFirstPage?.sessions : undefined));
  const [total, setTotal] = useState(() => lastFirstPage?.total ?? 0);
  const [hasMore, setHasMore] = useState(() => lastFirstPage?.hasMore ?? false);
  const [loading, setLoading] = useState(false);
  const pages = useRef(0);
  const generation = useRef(0);

  const load = useCallback(async (count: number) => {
    const current = ++generation.current;
    setLoading(true);
    try {
      const all: Session[] = [];
      let more = false, seen = 0, sessionTotal = 0;
      for (let page = 1; page <= count; page++) {
        const result = await invoke<Page>("get_history", { page, limit: PAGE, ...kindArgument(kind) });
        if (current !== generation.current) return;
        all.push(...result.sessions); more = result.pagination.has_more; seen = page; sessionTotal = result.pagination.total;
        setTotal(sessionTotal);
        // What the next visit opens on is always the first page as it is now, however many pages are loaded: kept only
        // while one page was, it went stale after a delete further down and showed deleted sessions again.
        if (page === 1 && kind === "all") lastFirstPage = { sessions: result.sessions, total: sessionTotal, hasMore: more };
        if (!more) break;
      }
      pages.current = seen; setSessions(all); setHasMore(more);
    } catch { if (current === generation.current) setSessions(value => value ?? []); }
    finally { if (current === generation.current) setLoading(false); }
  }, [kind]);

  const more = useCallback(async () => {
    if (loading || !hasMore) return;
    const current = ++generation.current, page = pages.current + 1;
    setLoading(true);
    try {
      const result = await invoke<Page>("get_history", { page, limit: PAGE, ...kindArgument(kind) });
      if (current !== generation.current) return;
      pages.current = page; setTotal(result.pagination.total); setHasMore(result.pagination.has_more);
      setSessions(value => {
        const ids = new Set((value ?? []).map(item => item.session.id));
        return [...(value ?? []), ...result.sessions.filter(item => !ids.has(item.session.id))];
      });
    } catch { /* the button stays for another try */ }
    finally { if (current === generation.current) setLoading(false); }
  }, [loading, hasMore, kind]);

  // A change seen under another kind isn't in the kept first page of "all": the next visit loads instead.
  const refresh = useCallback(() => { if (kind !== "all") lastFirstPage = undefined; return load(Math.max(1, pages.current)); }, [load, kind]);
  // Another kind starts again from its first page.
  useEffect(() => { pages.current = 0; load(1); }, [load]);
  useEffect(() => listen("history-updated", refresh), [refresh]);
  return { sessions, total, hasMore, loading, more, refresh };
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
  const [kind, setKind] = useState<Kind>("all");
  const { sessions, total, hasMore, loading, more, refresh } = useHistoryPages(kind);
  const [query, setQuery] = useState("");
  const [results, setResults] = useState<Session[] | null>(null);
  const [selected, setSelected] = useState<string | null>(section ?? null);
  const [confirmAll, setConfirmAll] = useState(false);
  // Delete all clears every category, so its confirmation counts them all, not just the tab shown.
  const [allCount, setAllCount] = useState(0);
  const askDeleteAll = () => invoke<Page>("get_history", { page: 1, limit: 1 })
    .then(result => setAllCount(result.pagination.total), () => setAllCount(total)).finally(() => setConfirmAll(true));
  const closeConfirm = useCallback(() => setConfirmAll(false), []);
  const scroll = useRef(0);
  const sentinel = useRef<HTMLDivElement>(null);
  const searching = query.trim().length >= 2;
  // A search runs again when History changes underneath it, not whenever the list behind it reloads a page.
  const [revision, setRevision] = useState(0);
  useEffect(() => listen("history-updated", () => setRevision(value => value + 1)), []);
  const reload = useCallback(() => { setRevision(value => value + 1); return refresh(); }, [refresh]);

  useEffect(() => { if (section) setSelected(section); }, [section]);

  // Search asks the engine, a moment after typing stops.
  useEffect(() => {
    if (!searching) { setResults(null); return; }
    let cancelled = false;
    const timer = setTimeout(() => {
      invoke<Session[]>("search_transcripts", { query: query.trim(), limit: 50, ...kindArgument(kind) }).then(value => { if (!cancelled) setResults(value); }, () => { if (!cancelled) setResults([]); });
    }, 200);
    return () => { cancelled = true; clearTimeout(timer); };
  }, [query, searching, revision, kind]);

  // Loads the next page when the end of the list comes into view.
  useEffect(() => {
    const target = sentinel.current;
    if (!target || searching || selected) return;
    const observer = new IntersectionObserver(items => { if (items.some(item => item.isIntersecting)) more(); }, { root: target.closest("main"), rootMargin: "400px" });
    observer.observe(target);
    return () => observer.disconnect();
  }, [more, searching, selected, sessions]);

  const main = () => sentinel.current?.closest("main") ?? document.querySelector("main");
  const view = useViewSwitch();
  const open = (id: string) => { scroll.current = main()?.scrollTop ?? 0; setSelected(id); main()?.scrollTo({ top: 0 }); };
  const back = () => setSelected(null);
  // Skipped on the first render: a session opened from elsewhere, or the list on arrival, needs no fade of its own.
  const switched = useRef(false);
  useLayoutEffect(() => {
    if (!switched.current) { switched.current = true; return; }
    if (!selected) main()?.scrollTo({ top: scroll.current });
    view.arrive(selected);
  }, [selected]); // eslint-disable-line react-hooks/exhaustive-deps

  const shown = searching ? results : sessions;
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

  const removeAll = () => invoke("delete_all_history").then(() => { reload(); notify({ tone: "success", title: t("deleted_all") }); }, failure => { fail(failure); throw failure; });

  if (selected) return <div ref={view.detail}><SessionDetail id={selected} onBack={back} onDeleted={() => { setSelected(null); reload(); }} /></div>;

  return (
    <div ref={view.list}>
      <PageHeader
        label={sessions ? t("count", { count: total }) : undefined}
        title={t("title")}
        actions={<Menu
          items={[{ label: t("delete_all"), icon: <RiDeleteBinLine size={17} />, danger: true, disabled: !sessions?.length, onSelect: askDeleteAll }]}
          trigger={(toggle, isOpen) => <IconButton label={t("more")} aria-haspopup="menu" aria-expanded={isOpen} onClick={toggle} className="size-10"><RiMore2Fill size={18} /></IconButton>}
        />}
      />

      {sessions && sessions.length === 0 && !searching && kind === "all" ? (
        <EmptyState title={t("empty.title")} description={t("empty.description")} />
      ) : !sessions ? (
        <div className="flex justify-center py-20 text-muted"><Spinner size={20} /></div>
      ) : (
        <>
          <div className="mb-6 flex flex-wrap items-center gap-3">
            <Tabs<Kind> value={kind} onChange={setKind} options={kinds.map(value => ({ value, label: t(`tabs.${value}`) }))} />
            <SearchField value={query} onChange={event => setQuery(event.target.value)} placeholder={t("search")} aria-label={t("search")} className="max-w-[300px]" />
          </div>
          {/* An empty category keeps its tabs, so the others stay one click away. */}
          {sessions.length === 0 && !searching && <EmptyState title={t("empty.title")} description={t(`empty.${kind}`)} />}
          {searching && results === null && <div className="flex justify-center py-10 text-muted"><Spinner size={18} /></div>}
          {searching && results?.length === 0 && (
            <NoMatch className="border-t border-line" clear={t("clear_search")} onClear={() => setQuery("")}>{t("no_match", { query: query.trim() })}</NoMatch>
          )}
          {groups.map(group => (
            <section key={group.label} className="mb-7" aria-label={group.label}>
              <ListHeader label={group.label} />
              <ul>
                {group.items.map(({ item, time }) => {
                  const app = appName(item), failed = item.session.status === "failed";
                  return (
                    <li key={item.session.id} className="border-b border-line last:border-b-0">
                      <button type="button" onClick={() => open(item.session.id)} data-session={item.session.id}
                        className="-mx-2.5 grid w-[calc(100%+20px)] grid-cols-[44px_minmax(0,1fr)_auto] items-baseline gap-3 rounded-[8px] px-2.5 py-2.5 text-left text-[13.5px] transition-colors duration-150 hover:bg-tint">
                        <time dateTime={item.session.created_at} className="font-mono text-[12px] leading-[1.6] text-faint tabular-nums">
                          {time}
                        </time>
                        <span className={cx("truncate", failed ? "text-danger" : "text-ink")}>{firstLine(item) || t("empty_session")}</span>
                        <span className="flex items-baseline gap-4">
                          {app && (
                            <span className="flex max-w-[180px] items-baseline gap-1.5">
                              <AppIcon src={item.session.app_icon_path} name={app} size={16} letter={false} className="self-center" />
                              <span className="sz-label truncate">{app}</span>
                            </span>
                          )}
                          {/* What the session was is a label; only a failure is a status word. */}
                          <span className={cx("w-[72px] text-right", failed ? "sz-status !text-danger" : "sz-label",
                            !failed && (item.session.mode === "dictation" ? "!text-muted" : "!text-accent-ink"))}>
                            {failed ? t("kind.failed") : t(`kind.${item.session.mode}`)}
                          </span>
                        </span>
                      </button>
                    </li>
                  );
                })}
              </ul>
            </section>
          ))}
          {!searching && hasMore && (
            <div ref={sentinel} className="flex justify-center py-4">
              <Button size="sm" loading={loading} onClick={more}>{t("load_more")}</Button>
            </div>
          )}
          {!hasMore && <div ref={sentinel} />}
        </>
      )}

      <ConfirmDialog open={confirmAll} onClose={closeConfirm} onConfirm={removeAll}
        title={t("confirm_all.title")} description={t("confirm_all.description", { count: allCount })} confirm={t("confirm_all.confirm")} />
    </div>
  );
}
