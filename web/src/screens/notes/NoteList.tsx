// The rows of the Notes list (index.tsx). A library of notes grows without end and the list holds all of it, so the
// screen opens with the rows at both ends of the list and draws those between while the page is idle, or at once where
// the list is scrolled to or the keyboard comes near. Both ends are there from the start because Tab enters the list by
// its first row and Shift+Tab by its last. An empty item keeps the missing rows' height, so the scrollbar doesn't move.
import { memo, startTransition, useEffect, useMemo, useRef, useState } from "react";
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

/** Rows drawn at first at the top, more than a tall window shows, and added at a time. */
const STEP = 40;
/** Rows drawn at first at the end. */
const LAST = 20;
/** Rows always drawn on both sides of the focused one, so the next Tab or Shift+Tab finds its neighbour. */
const NEAR = 10;
/** A row and the gap under it: two lines cut to the column, the second with labels alone, or only the title. */
const ROW = 59, LABEL_ROW = 57.05, TITLE_ROW = 40.25;
const rowHeight = (note: NoteItem) => (note.preview ? ROW : note.kind !== "note" || note.shared ? LABEL_ROW : TITLE_ROW);
/** How far above and under the visible part of the list rows are drawn ahead of the scroll. */
const AHEAD = 900;

const Row = memo(function Row({ note, selected, when, place, of, onSelect }: {
  note: NoteItem; selected: boolean; when: string; place: number; of: number; onSelect: (id: string) => void;
}) {
  const { t } = useTranslation("notes");
  return (
    <li aria-setsize={of} aria-posinset={place}>
      <button type="button" data-note={note.id} onClick={() => onSelect(note.id)} aria-current={selected ? "true" : undefined}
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
  // The rows drawn from the top and from the end; those between wait.
  const [top, setTop] = useState(STEP);
  const [end, setEnd] = useState(LAST);
  const [focused, setFocused] = useState<string | null>(null);
  const rest = useRef<HTMLLIElement>(null);
  const until = notes.length - end;
  const waiting = until > top; // once both ends meet, every row is drawn
  // React draws what a focus event asks for before the next key arrives. Also when the notes change under the focus.
  if (waiting && focused) {
    const at = notes.findIndex(note => note.id === focused);
    if (at >= top - NEAR && at < until + NEAR) {
      if (at - top < until - at) setTop(at + NEAR + STEP); else setEnd(notes.length - at + NEAR + STEP);
    }
  }
  useEffect(() => {
    if (waiting) return whenIdle(() => startTransition(() => setTop(count => count + 2 * STEP)));
  }, [top, waiting]);
  // Watched again after each step, so a jump goes on until the rows fill what is in view.
  useEffect(() => {
    const element = rest.current;
    const scroller = element?.closest<HTMLElement>("[data-note-scroller]");
    if (!element || !scroller) return;
    const observer = new IntersectionObserver(entries => {
      if (!entries.some(entry => entry.isIntersecting)) return;
      const view = scroller.getBoundingClientRect(), gap = element.getBoundingClientRect();
      const down = view.bottom + AHEAD - gap.top, up = gap.bottom - view.top + AHEAD;
      const step = Math.max(STEP, Math.ceil(Math.min(down, up) / ROW));
      if (down <= up) setTop(count => count + step); else setEnd(count => count + step);
    }, { root: scroller, rootMargin: `${AHEAD}px 0px` });
    observer.observe(element);
    return () => observer.disconnect();
  }, [top, end, waiting]);

  // Kept between renders, so moving the focus alone draws nothing again.
  return useMemo(() => {
    const row = (note: NoteItem, index: number) => (
      <Row key={note.id} note={note} selected={note.id === selected} when={shortWhen(note.updated_at, now, i18n.language)}
        place={index + 1} of={notes.length} onSelect={onSelect} />
    );
    // One array, so a row stays the same element, focus and all, whichever end it was drawn from.
    const rows = (waiting ? notes.slice(0, top) : notes).map(row);
    if (waiting) {
      const height = notes.slice(top, until).reduce((sum, note) => sum + rowHeight(note), -2);
      rows.push(<li key="rest" ref={rest} aria-hidden style={{ height }} />, ...notes.slice(until).map((note, index) => row(note, until + index)));
    }
    return <ul className="flex flex-col gap-0.5" onFocus={event => setFocused((event.target as HTMLElement).dataset.note ?? null)}>{rows}</ul>;
  }, [notes, top, until, waiting, selected, now, i18n.language, onSelect]);
});
