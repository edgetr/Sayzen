// The rows of the Notes list (index.tsx). A library of notes grows without end and the list holds all of it, so the
// screen opens with the rows near the top and draws the rest while the page is idle, or at once where the list is
// scrolled to. Until then an empty item keeps their height, so the scrollbar doesn't move.
import { memo, startTransition, useEffect, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { whenIdle } from "@/lib/preload";
import { cx } from "@/ui";
import type { NoteItem } from "./types";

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

/** Rows drawn at first and added at a time: more than a tall window shows. */
const STEP = 40;
/** A row and the gap under it: two lines cut to the column, or the title alone when there is nothing for the second. */
const ROW = 59, TITLE_ROW = 40.25;
const rowHeight = (note: NoteItem) => (note.preview || note.kind !== "note" || note.shared ? ROW : TITLE_ROW);
/** How far under the list's visible foot rows are drawn ahead of the scroll. */
const AHEAD = 900;

const Row = memo(function Row({ note, selected, when, place, of, onSelect }: {
  note: NoteItem; selected: boolean; when: string; place: number; of: number; onSelect: (id: string) => void;
}) {
  const { t } = useTranslation("notes");
  return (
    <li aria-setsize={of} aria-posinset={place}>
      <button type="button" onClick={() => onSelect(note.id)} aria-current={selected ? "true" : undefined}
        className={cx("block w-full rounded-[8px] px-2.5 py-2 text-left transition-colors duration-150", selected ? "bg-tint-strong" : "hover:bg-tint")}>
        <span className="flex items-baseline justify-between gap-3">
          <span className={cx("truncate text-[13.5px] font-medium", note.title ? "text-ink" : "text-muted")}>{note.title || t("untitled")}</span>
          <time className="sz-label shrink-0" dateTime={new Date(note.updated_at).toISOString()}>{when}</time>
        </span>
        <span className="mt-0.5 flex items-baseline gap-2.5">
          {note.kind !== "note" && <span className="sz-label shrink-0 !text-ink-2">{t(`kind.${note.kind}`)}</span>}
          {note.shared && <span className="sz-label shrink-0 !text-ink-2">{t("share.shared")}</span>}
          <span className="truncate text-[12.5px] text-muted">{note.preview}</span>
        </span>
      </button>
    </li>
  );
});

export const NoteList = memo(function NoteList({ notes, selected, now, onSelect }: {
  notes: NoteItem[]; selected: string | null; now: number; onSelect: (id: string) => void;
}) {
  const { i18n } = useTranslation("notes");
  const [drawn, setDrawn] = useState(STEP);
  const rest = useRef<HTMLLIElement>(null);
  const waiting = notes.length > drawn;
  useEffect(() => {
    if (waiting) return whenIdle(() => startTransition(() => setDrawn(count => count + 2 * STEP)));
  }, [drawn, waiting]);
  // Watched again after each step, so a jump to the end goes on until the rows reach what is in view.
  useEffect(() => {
    const element = rest.current;
    const scroller = element?.closest<HTMLElement>("[data-note-scroller]");
    if (!element || !scroller) return;
    const observer = new IntersectionObserver(entries => {
      if (!entries.some(entry => entry.isIntersecting)) return;
      const missing = scroller.getBoundingClientRect().bottom + AHEAD - element.getBoundingClientRect().top;
      setDrawn(count => count + Math.max(STEP, Math.ceil(missing / ROW)));
    }, { root: scroller, rootMargin: `0px 0px ${AHEAD}px 0px` });
    observer.observe(element);
    return () => observer.disconnect();
  }, [drawn, waiting]);

  return (
    <ul className="flex flex-col gap-0.5">
      {notes.slice(0, drawn).map((note, index) => (
        <Row key={note.id} note={note} selected={note.id === selected} when={shortWhen(note.updated_at, now, i18n.language)}
          place={index + 1} of={notes.length} onSelect={onSelect} />
      ))}
      {waiting && <li ref={rest} aria-hidden style={{ height: notes.slice(drawn).reduce((height, note) => height + rowHeight(note), -2) }} />}
    </ul>
  );
});
