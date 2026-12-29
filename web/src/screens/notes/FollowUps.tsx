import { useEffect, useLayoutEffect, useMemo, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { invoke } from "@/lib/bridge";
import { useRemembered } from "@/lib/remember";
import { Button, SearchField, Spinner, cx } from "@/ui";
import { RowChevron } from "@/screens/library-shared";
import { followUpSearch, meetingChecklist, type FollowUp, type FollowUpTarget } from "./checklist";
import type { NoteItem } from "./types";

type Snapshot = { version: number; items: FollowUp[] };
type MeetingBody = Pick<NoteItem, "id" | "updated_at"> & { body: string };
const PAGE = 30;

/** Keep just this list's parsed labels, in memory, for as long as it is visible.
 *  Only fetch changed meetings. A superseded read must never restore a deleted row. */
function useChecklists(notes: NoteItem[]) {
  const [cache, setCache] = useState(new Map<string, Snapshot>());
  const [failed, setFailed] = useState(false);
  const [loading, setLoading] = useState(true);
  useEffect(() => {
    let live = true;
    setFailed(false);
    const current = new Map<string, Snapshot>();
    const missing = new Map<string, number>();
    for (const note of notes) {
      const previous = cache.get(note.id);
      if (previous?.version === note.updated_at) current.set(note.id, previous);
      else missing.set(note.id, note.updated_at);
    }
    setCache(current);
    const requested = [...missing.keys()];
    setLoading(requested.length > 0);
    async function read() {
      for (let start = 0; live && start < requested.length; start += 12) {
        const ids = requested.slice(start, start + 12);
        const bodies = await invoke<MeetingBody[]>("notes_meeting_bodies", { ids });
        if (!live) return;
        // A delete or edit can race a batch. The next notes_list will reconcile
        // it. Offer a refresh if that event or the bridge reply was lost.
        if (bodies.length !== ids.length) setFailed(true);
        const batch = new Map<string, Snapshot>();
        for (const { id, updated_at, body } of bodies) {
          if (missing.get(id) !== updated_at) { setFailed(true); continue; }
          try { batch.set(id, { version: updated_at, items: meetingChecklist(body) }); }
          catch { setFailed(true); }
        }
        setCache(previous => new Map([...previous, ...batch]));
      }
    }
    void Promise.resolve().then(read).catch(() => { if (live) setFailed(true); }).finally(() => { if (live) setLoading(false); });
    return () => { live = false; };
  // Each notes_list answer starts one pass. The batches it returns must not restart it.
  }, [notes]); // eslint-disable-line react-hooks/exhaustive-deps
  return { cache, failed, loading };
}

type ListProps = {
  meetings: NoteItem[]; onOpen: (target: FollowUpTarget) => void; listError: boolean; reload: () => void;
};

/** Putting the list away keeps this visit's place, but releases the checklists and stops reads. */
export function FollowUps({ hidden, ...props }: ListProps & { hidden: boolean }) {
  const { t } = useTranslation("notes");
  const [query, setQuery] = useState("");
  const [limit, setLimit] = useState(PAGE);
  const scroll = useRef(0);
  if (hidden) return null;
  return <>
    <SearchField value={query} onChange={event => { setQuery(event.target.value); setLimit(PAGE); scroll.current = 0; }}
      placeholder={t("follow.search")} aria-label={t("follow.search")} />
    <Results {...props} query={query} limit={limit} more={() => setLimit(limit + PAGE)} scroll={scroll} />
  </>;
}

function Results({ meetings, onOpen, listError, reload, query, limit, more, scroll }: ListProps & {
  query: string; limit: number; more: () => void; scroll: React.RefObject<number>;
}) {
  const { t, i18n } = useTranslation("notes");
  // Recurring meetings often have the same title. Only those need a date here.
  const repeated = useMemo(() => {
    const seen = new Set<string>(), duplicates = new Set<string>();
    for (const { title } of meetings) {
      if (seen.has(title)) duplicates.add(title);
      seen.add(title);
    }
    return duplicates;
  }, [meetings]);
  const date = useMemo(() => new Intl.DateTimeFormat(i18n.language, { month: "short", day: "numeric" }), [i18n.language]);
  const { cache, failed, loading } = useChecklists(meetings);
  const scroller = useRef<HTMLDivElement>(null);
  // Wait for all batches before restoring a position beyond the first page.
  useLayoutEffect(() => {
    if (!loading && scroller.current) scroller.current.scrollTop = scroll.current;
  }, [loading, query, scroll]);
  const [filter, setFilter] = useRemembered("follow-ups", "open", ["open", "all"] as const);
  const completed = filter === "all";
  const { groups, count, hasDone } = useMemo(() => {
    const matches = followUpSearch(query);
    let count = 0, hasDone = false;
    const groups = [];
    for (const note of meetings) {
      const saved = cache.get(note.id);
      if (saved?.version !== note.updated_at) continue;
      const items = saved.items.filter(item => {
        if (!matches(note.title, item)) return false;
        if (item.done) hasDone = true;
        return !item.done || completed;
      });
      if (items.length && count < limit) groups.push({ note, items: items.slice(0, limit - count) });
      count += items.length;
    }
    return { groups, count, hasDone };
  }, [cache, meetings, query, completed, limit]);

  return <>
    <div ref={scroller} data-note-scroller onScroll={event => { scroll.current = event.currentTarget.scrollTop; }}
      className="mt-3 min-h-0 flex-1 overflow-y-auto px-2 -mx-2 pb-4">
      {!listError && groups.map(({ note, items }) => (
        <section key={note.id} className="mb-4">
          <h3 className="sz-title flex items-baseline gap-2 px-2.5 py-1">
            <span dir="auto" className="truncate" title={note.title}>{note.title || t("untitled")}</span>
            {repeated.has(note.title) && Number.isFinite(new Date(note.created_at).getTime()) &&
              <time className="sz-label shrink-0 tabular-nums" dateTime={new Date(note.created_at).toISOString()}>{date.format(note.created_at)}</time>}
            {note.shared && <span className="sz-label shrink-0">{t("share.shared")}</span>}
          </h3>
          {items.map(item => (
            <button key={item.index} type="button" data-note={note.id}
              onClick={() => onOpen({ id: note.id, version: note.updated_at, item })}
              className="flex min-h-9 w-full items-center justify-between gap-2 rounded-[8px] px-2.5 py-2 text-left text-[13.5px] leading-snug hover:bg-tint focus-visible:bg-tint">
              <span className={cx("min-w-0 line-clamp-4 [overflow-wrap:anywhere]", item.done && "text-muted line-through")}>
                {item.done && <span className="sr-only">{t("follow.completed")} </span>}
                <bdi>{item.text}</bdi>
              </span>
              <RowChevron />
            </button>
          ))}
        </section>
      ))}
      {!listError && count > limit && <Button size="sm" variant="ghost" onClick={more}>{t("follow.more")}</Button>}
      {loading && <div className="flex justify-center p-3 text-muted"><Spinner size={16} /></div>}
      {(failed || listError) && <div className="px-2 py-3">
        <p role="alert" className="mb-2 text-[13px] text-warning">{t("follow.failed")}</p>
        <Button size="sm" onClick={reload}>{t("app:actions.retry")}</Button>
      </div>}
      {!loading && !listError && !failed && !count && <p role="status" className="px-2.5 py-2 text-[13px] text-muted">
        {t(hasDone ? "follow.none_open" : query.trim() ? "follow.no_match" : "follow.empty")}
      </p>}
    </div>
    {!listError && (hasDone || completed) && <Button size="sm" variant="ghost" className="self-start" aria-pressed={completed}
      onClick={() => setFilter(completed ? "open" : "all")}>{t(completed ? "follow.hide" : "follow.show")}</Button>}
  </>;
}
