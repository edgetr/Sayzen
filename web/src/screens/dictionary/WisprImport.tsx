import { useEffect, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { invoke } from "@/lib/bridge";
import { Button, Callout, Dialog, Spinner, useToast } from "@/ui";
import { Checkbox, LabelButton, ListHeader } from "@/screens/library-shared";
import type { Term } from ".";

type Preview = { dictionary: { phrase: string; replacement: string | null }[]; snippets: { trigger: string; content: string }[]; warnings: string[] };
type Result = { dictionary_imported: number; snippets_imported: number; dictionary_skipped: number; dictionary_skipped_full: number; snippets_skipped: number; warnings: string[] };

const knownWords = (terms: Term[]) => new Set(terms.flatMap(term => [term.word, ...term.misspellings].map(fold)));
const fold = (text: string) => text.trim().replace(/\s+/g, " ").toLocaleLowerCase();

/** Copies words and snippets from Wispr Flow's local profile, after you pick which ones. */
export function WisprImport({ open, onClose, onImported, terms }: { open: boolean; onClose: () => void; onImported: () => void; terms: Term[] }) {
  const { t } = useTranslation("dictionary");
  const { t: tApp } = useTranslation("app");
  const notify = useToast();
  const [preview, setPreview] = useState<Preview | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [words, setWords] = useState<Set<string>>(new Set());
  const [snippets, setSnippets] = useState<Set<string>>(new Set());
  const [existingTriggers, setExistingTriggers] = useState<Set<string>>(new Set());
  const [busy, setBusy] = useState(false);
  const [attempt, setAttempt] = useState(0);
  const [confirmed, setConfirmed] = useState(false);
  const [checkFailed, setCheckFailed] = useState(false);
  const [destination, setDestination] = useState<Term[] | null>(null);
  const visible = useRef(open);
  visible.current = open;

  const known = knownWords(destination ?? terms);
  const isKnownWord = (item: Preview["dictionary"][number], words = known) =>
    words.has(fold(item.replacement || item.phrase)) && (!item.replacement || words.has(fold(item.phrase)));

  useEffect(() => {
    // The dialog keeps its own exit frame. Don't reopen on a control from the old preview.
    if (busy) return;
    if (!open) { setPreview(null); setDestination(null); setError(null); setConfirmed(false); setCheckFailed(false); return; }
    if (preview) return;
    setError(null);
    let currentRequest = true;
    Promise.all([invoke<Preview>("get_wisprflow_preview"), invoke<{ trigger: string }[]>("get_snippets"), invoke<Term[]>("get_dictionary")]).then(([value, current, saved]) => {
      if (!currentRequest) return;
      const triggers = new Set(current.map(item => fold(item.trigger)));
      setExistingTriggers(triggers);
      setPreview(value);
      setDestination(saved);
      const added = knownWords(saved);
      setWords(new Set(value.dictionary.filter(item => !isKnownWord(item, added)).map(item => item.phrase)));
      setSnippets(new Set(value.snippets.filter(item => !triggers.has(fold(item.trigger))).map(item => item.trigger)));
    }, () => { if (currentRequest) setError(t("import.preview_failed")); });
    return () => { currentRequest = false; };
  }, [open, attempt, busy, preview]); // eslint-disable-line react-hooks/exhaustive-deps

  const toggle = (set: Set<string>, update: (next: Set<string>) => void, value: string, on: boolean) => {
    const next = new Set(set); if (on) next.add(value); else next.delete(value); update(next);
  };
  const chosen = preview ? words.size + snippets.size : 0;

  // Even a rejected import can have added some entries. Check both destinations before
  // enabling another submission, keeping only the person's selections that are still absent.
  const checkImport = async () => {
    if (!preview) return;
    setBusy(true);
    try {
      const [saved, current] = await Promise.all([invoke<Term[]>("get_dictionary"), invoke<{ trigger: string }[]>("get_snippets")]);
      const added = knownWords(saved);
      const triggers = new Set(current.map(item => fold(item.trigger)));
      setDestination(saved);
      setExistingTriggers(triggers);
      const remainingWords = preview.dictionary.filter(item => words.has(item.phrase) && !isKnownWord(item, added));
      const remainingSnippets = [...snippets].filter(trigger => !triggers.has(fold(trigger)));
      setWords(new Set(remainingWords.map(item => item.phrase)));
      setSnippets(new Set(remainingSnippets));
      setCheckFailed(false);
      const complete = !remainingWords.length && !remainingSnippets.length;
      setConfirmed(complete);
      const message = t(complete ? "import.present" : "import.checked");
      if (visible.current) setError(message);
      else notify({ tone: "info", title: message });
      onImported();
    } catch {
      setCheckFailed(true);
      if (visible.current) setError(t("import.check_failed"));
      else notify({ tone: "danger", title: t("import.check_failed") });
    } finally { setBusy(false); }
  };

  const run = async () => {
    if (busy || !preview || !chosen || checkFailed) return;
    setBusy(true);
    setConfirmed(false);
    setError(null);
    try {
      const result = await invoke<Result>("import_wisprflow", { dictionaryPhrases: [...words], snippetTriggers: [...snippets] });
      onImported(); onClose();
      const skipped = result.dictionary_skipped + result.dictionary_skipped_full + result.snippets_skipped;
      notify({ tone: "success", title: t("import.done", { words: result.dictionary_imported, snippets: result.snippets_imported }),
        description: [skipped ? t("import.skipped", { count: skipped }) : "", result.dictionary_skipped_full ? t("import.full") : ""].filter(Boolean).join(" ") || undefined });
    } catch { await checkImport(); }
    finally { setBusy(false); }
  };

  const group = (label: string, items: { key: string; primary: string; secondary?: string; known: boolean }[], set: Set<string>, update: (next: Set<string>) => void) => items.length > 0 && (
    <section className="mb-6">
      <ListHeader label={label}>
        <LabelButton onClick={() => update(set.size === items.length ? new Set() : new Set(items.map(item => item.key)))}>
          {set.size === items.length ? t("import.select_none") : t("import.select_all")}
        </LabelButton>
      </ListHeader>
      <ul>
        {items.map(item => (
          <li key={item.key} className="py-1.5">
            <Checkbox checked={set.has(item.key)} onChange={on => toggle(set, update, item.key, on)}>
              <span className="min-w-0 flex-1 truncate text-[14px] text-ink">{item.primary}</span>
              {item.secondary && <span className="max-w-[45%] truncate text-[13px] text-muted">{item.secondary}</span>}
              {item.known && <span className="sz-label shrink-0">{t("import.already")}</span>}
            </Checkbox>
          </li>
        ))}
      </ul>
    </section>
  );

  return (
    <Dialog open={open} onClose={onClose} title={t("import.title")} width={600}
      actions={<>
        <Button variant="ghost" onClick={onClose}>{tApp(busy || (error && preview) ? "actions.close" : "actions.cancel")}</Button>
        {checkFailed ? <Button variant="primary" loading={busy} onClick={checkImport}>{t("import.check")}</Button>
          : !preview && error ? <Button variant="primary" onClick={() => setAttempt(value => value + 1)}>{tApp("actions.retry")}</Button>
          : <Button variant="primary" loading={busy} disabled={!preview || chosen === 0} onClick={run}>{t("import.confirm", { count: chosen })}</Button>}
      </>}
    >
      {error && <div role={confirmed ? "status" : "alert"} className="mb-4"><Callout tone={confirmed ? "success" : "danger"}>{error}</Callout></div>}
      {!preview && !error && <div className="flex justify-center py-10 text-muted"><Spinner size={20} /></div>}
      {preview && (
        <div inert={busy || checkFailed}>
          {preview.dictionary.length + preview.snippets.length === 0 && <p className="py-6 text-center text-[14px] text-muted">{t("import.nothing")}</p>}
          {preview.warnings.map((warning, index) => <div key={index} className="mb-3"><Callout tone="warning">{warning}</Callout></div>)}
          {group(t("words"), preview.dictionary.map(item => ({ key: item.phrase, primary: item.replacement || item.phrase, secondary: item.replacement ? item.phrase : undefined, known: isKnownWord(item) })), words, setWords)}
          {group(t("import.snippets"), preview.snippets.map(item => ({ key: item.trigger, primary: item.trigger, secondary: item.content, known: existingTriggers.has(fold(item.trigger)) })), snippets, setSnippets)}
        </div>
      )}
    </Dialog>
  );
}
