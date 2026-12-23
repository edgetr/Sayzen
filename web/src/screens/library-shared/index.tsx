// Pieces shared by the library screens (Dictionary, Snippets, Formatting, History).
import { RiArrowRightSLine, RiCloseLine, RiDeleteBinLine } from "@remixicon/react";
import { useCallback, useState, type KeyboardEvent, type ReactNode } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage } from "@/lib/bridge";
import { Button, IconButton, PresentItem, cx, ease, fold, landWord, play, reducedMotion, tintFade, useToast, type Presented } from "@/ui";

/** A list's heading, with an optional quiet action on the right. */
export function ListHeader({ label, children }: { label: ReactNode; children?: ReactNode }) {
  return (
    <header className="mb-1 flex min-h-8 items-center justify-between gap-4">
      <h2 className="sz-title">{label}</h2>
      {children && <div className="flex items-center gap-3">{children}</div>}
    </header>
  );
}

/** A list heading with a label per column, lined up with ListRow content that leaves room for the row's delete button
 *  and chevron. */
export function ColumnHeader({ labels, columns }: { labels: ReactNode[]; columns: string }) {
  return (
    <header className="mb-1 grid min-h-8 items-center gap-6" style={{ gridTemplateColumns: columns, paddingRight: 68 }}>
      {labels.map((label, index) => index === 0 ? <h2 key={index} className="sz-title">{label}</h2> : <span key={index} className="sz-title !text-faint">{label}</span>)}
    </header>
  );
}

/** A small button for list headers and short follow-ups ("Clear search"). */
export function LabelButton({ children, onClick, loading, icon }: { children: ReactNode; onClick: () => void; loading?: boolean; icon?: ReactNode }) {
  return <Button size="sm" loading={loading} icon={icon} onClick={onClick}>{children}</Button>;
}

/** "Nothing matches", with a button that clears the search. */
export function NoMatch({ children, clear, onClear, className }: { children: ReactNode; clear: ReactNode; onClear: () => void; className?: string }) {
  return (
    <div className={cx("flex items-center gap-4 py-4", className)}>
      <p className="text-[14px] text-muted">{children}</p>
      <LabelButton onClick={onClear}>{clear}</LabelButton>
    </div>
  );
}

/** The chevron that says a row opens, before the pointer is on it. */
export const RowChevron = () => <RiArrowRightSLine size={18} className="shrink-0 text-faint" aria-hidden />;

/** One row of a list. Clicking it anywhere opens it, which its chevron says; `actions` show on hover and keyboard
 *  focus, `controls` always. */
export function ListRow({ children, actions, controls, onOpen, label }: { children: ReactNode; actions?: ReactNode; controls?: ReactNode; onOpen: () => void; label: string }) {
  return (
    <div data-row className="group relative flex min-h-11 items-center gap-4 py-2">
      <button type="button" aria-label={label} onClick={onOpen} className="absolute inset-0 -mx-2.5 rounded-[8px] transition-colors duration-150 hover:bg-tint" />
      <div data-row-content className="pointer-events-none relative min-w-0 flex-1">{children}</div>
      <div className="pointer-events-none relative flex shrink-0 items-center gap-0.5 [&_button]:pointer-events-auto">
        {controls}
        {actions && <div className="opacity-0 transition-opacity group-focus-within:opacity-100 group-hover:opacity-100">{actions}</div>}
        <RowChevron />
      </div>
    </div>
  );
}

/** A ListRow's place in a list whose rows come and go (`usePresentList`): new rows glide in, deleted ones fold shut.
 *  It reaches 12 px past the row on each side, so the tint a new row holds has room for its rounded corners. */
export function PresentRow({ row, children }: { row: Presented<unknown>; children: ReactNode }) {
  return <PresentItem row={row} enter={arriveRow} exit={foldRowAway} className="relative -mx-3 px-3">{children}</PresentItem>;
}

/** A new row: the list scrolls to it and it opens. If it is the word of a suggestion just accepted (`liftWord`), that
 *  word travels into it on a spring and the rest of the row fades in as it lands; otherwise its content rises in and
 *  holds a tint. */
function arriveRow(item: HTMLElement) {
  item.scrollIntoView({ block: "nearest", behavior: reducedMotion() ? "auto" : "smooth" });
  const word = item.querySelector<HTMLElement>("[data-row-word]");
  if (word && landWord(word.textContent ?? "", word)) {
    fold(item, "open", { duration: 320 });
    [...(word.parentElement?.children ?? [])].filter(part => part !== word)
      .forEach(part => play(part, [{ opacity: 0 }, { opacity: 1 }], { delay: 440, duration: 220, easing: ease.linear }));
    tintFade(item, { delay: 460, hold: 250, fade: 800 });
    return;
  }
  fold(item, "open", { duration: 300 });
  play(item.querySelector("[data-row-content]"), [{ opacity: 0, transform: "translateY(6px)" }, { opacity: 1, transform: "none" }], { delay: 180, duration: 240 });
  tintFade(item, { delay: 180, hold: 300, fade: 800 });
}

/** A deleted row folds shut: it flattens toward its top edge and fades as its space closes. */
function foldRowAway(item: HTMLElement) {
  const row = item.querySelector<HTMLElement>("[data-row]");
  if (row) row.style.transformOrigin = "50% 0";
  play(row, [{ opacity: 1, transform: "none" }, { opacity: 0, transform: "scaleY(0.4)" }], { duration: 240, easing: ease.in, fill: "forwards" });
  fold(item, "shut", { duration: 260, easing: ease.inOut });
}

/** A row's delete button (the row itself opens it for editing). */
export function RowActions({ name, onDelete }: { name: string; onDelete: () => void }) {
  const { t } = useTranslation("app");
  return <IconButton label={`${t("actions.delete")}: ${name}`} onClick={onDelete} className="hover:!bg-danger-tint hover:!text-danger"><RiDeleteBinLine size={17} /></IconButton>;
}

/** Asks before something is removed for good (the kit's dialog, kept here for the library screens). */
export { ConfirmDialog } from "@/ui";

/** Shows an engine failure as a toast. `messages` maps engine error codes to friendlier, translated text. */
export function useFailure(messages: Record<string, string> = {}) {
  const notify = useToast();
  const { t } = useTranslation("app");
  return useCallback((error: unknown) => {
    const code = error && typeof error === "object" && "code" in error ? String((error as { code: unknown }).code) : "";
    notify({ tone: "danger", title: messages[code] ?? t("errors.generic"), description: messages[code] ? undefined : errorMessage(error) });
  }, [notify, t, messages]); // eslint-disable-line react-hooks/exhaustive-deps
}

/** True when any of `fields` contains every word of `query`, ignoring case and accents. */
export function matches(query: string, ...fields: Array<string | null | undefined>) {
  const fold = (text: string) => text.toLocaleLowerCase().normalize("NFD").replace(/\p{M}/gu, "");
  const words = fold(query).split(/\s+/).filter(Boolean);
  const haystack = fold(fields.filter(Boolean).join(" "));
  return words.every(word => haystack.includes(word));
}

/** A field that collects several short values as removable tokens. Enter or a comma adds one. */
export function TokenInput({ id, values, onChange, placeholder, removeLabel }: {
  id?: string; values: string[]; onChange: (values: string[]) => void; placeholder?: string; removeLabel: (value: string) => string;
}) {
  const [draft, setDraft] = useState("");
  const commit = (text = draft) => {
    const additions = text.split(",").map(value => value.trim()).filter(Boolean);
    const next = [...values];
    for (const value of additions) if (!next.some(existing => existing.toLowerCase() === value.toLowerCase())) next.push(value);
    if (additions.length) onChange(next);
    setDraft("");
  };
  const key = (event: KeyboardEvent<HTMLInputElement>) => {
    if (event.key === "Enter" || event.key === ",") { event.preventDefault(); if (draft.trim()) commit(); }
    else if (event.key === "Backspace" && !draft && values.length) onChange(values.slice(0, -1));
  };
  return (
    <div className="flex min-h-10 w-full flex-wrap items-center gap-1.5 rounded-[8px] border border-line-strong bg-raised px-1.5 py-1 transition-colors focus-within:border-accent">
      {values.map(value => (
        <span key={value} className="inline-flex h-6 items-center gap-0.5 rounded-[6px] bg-tint-strong pr-0.5 pl-2 text-[13px] text-ink">
          {value}
          <button type="button" aria-label={removeLabel(value)} onClick={() => onChange(values.filter(item => item !== value))} className="flex size-5 items-center justify-center rounded-[4px] text-muted hover:bg-tint-strong hover:text-ink">
            <RiCloseLine size={14} />
          </button>
        </span>
      ))}
      <input
        id={id}
        value={draft}
        onChange={event => event.target.value.includes(",") ? commit(event.target.value) : setDraft(event.target.value)}
        onKeyDown={key}
        onBlur={() => draft.trim() && commit()}
        placeholder={values.length ? undefined : placeholder}
        spellCheck={false}
        autoComplete="off"
        className="h-7 min-w-[8ch] flex-1 bg-transparent px-1 text-[14px] text-ink placeholder:text-faint focus:outline-none"
      />
    </div>
  );
}

/** A labelled block in a dialog that isn't a single input (so it can't be a <label>). */
export function FieldGroup({ label, hint, htmlFor, children, id }: { label: ReactNode; hint?: ReactNode; htmlFor?: string; children: ReactNode; id?: string }) {
  return (
    <div className="flex flex-col gap-1.5">
      {htmlFor ? <label htmlFor={htmlFor} className="sz-label">{label}</label> : <span className="sz-label" id={id}>{label}</span>}
      {children}
      {hint && <span className="text-[13px] text-muted" id={id ? `${id}-hint` : htmlFor ? `${htmlFor}-hint` : undefined}>{hint}</span>}
    </div>
  );
}

/** A checkbox in the accent colour. */
export function Checkbox({ checked, onChange, children }: { checked: boolean; onChange: (checked: boolean) => void; children?: ReactNode }) {
  return (
    <label className="flex min-w-0 items-center gap-3">
      <input type="checkbox" checked={checked} onChange={event => onChange(event.target.checked)} className="size-4 shrink-0 accent-[var(--color-accent)]" />
      {children}
    </label>
  );
}
