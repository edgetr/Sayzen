import { useEffect, useState } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke } from "@/lib/bridge";
import { Button, Callout, Dialog, Spinner, useToast } from "@/ui";
import { Checkbox, LabelButton, ListHeader } from "@/screens/library-shared";
import type { Term } from ".";

type Preview = { dictionary: { phrase: string; replacement: string | null }[]; snippets: { trigger: string; content: string }[]; warnings: string[] };
type Result = { dictionary_imported: number; snippets_imported: number; dictionary_skipped: number; dictionary_skipped_full: number; snippets_skipped: number; warnings: string[] };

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

  const known = new Set(terms.flatMap(term => [term.word, ...term.misspellings].map(fold)));
  const isKnownWord = (item: Preview["dictionary"][number]) => known.has(fold(item.replacement || item.phrase)) && (!item.replacement || known.has(fold(item.phrase)));

  useEffect(() => {
    // The dialog keeps its own exit frame. Don't reopen on a control from the old preview.
    if (!open) { setPreview(null); setError(null); return; }
    let currentRequest = true;
    Promise.all([invoke<Preview>("get_wisprflow_preview"), invoke<{ trigger: string }[]>("get_snippets").catch(() => [])]).then(([value, current]) => {
      if (!currentRequest) return;
      const triggers = new Set(current.map(item => fold(item.trigger)));
      setExistingTriggers(triggers);
      setPreview(value);
      setWords(new Set(value.dictionary.filter(item => !isKnownWord(item)).map(item => item.phrase)));
      setSnippets(new Set(value.snippets.filter(item => !triggers.has(fold(item.trigger))).map(item => item.trigger)));
    }, failure => { if (currentRequest) setError(errorMessage(failure)); });
    return () => { currentRequest = false; };
  }, [open]); // eslint-disable-line react-hooks/exhaustive-deps

  const toggle = (set: Set<string>, update: (next: Set<string>) => void, value: string, on: boolean) => {
    const next = new Set(set); if (on) next.add(value); else next.delete(value); update(next);
  };
  const chosen = preview ? words.size + snippets.size : 0;

  const run = async () => {
    setBusy(true);
    try {
      const result = await invoke<Result>("import_wisprflow", { dictionaryPhrases: [...words], snippetTriggers: [...snippets] });
      onImported(); onClose();
      const skipped = result.dictionary_skipped + result.dictionary_skipped_full + result.snippets_skipped;
      notify({ tone: "success", title: t("import.done", { words: result.dictionary_imported, snippets: result.snippets_imported }),
        description: [skipped ? t("import.skipped", { count: skipped }) : "", result.dictionary_skipped_full ? t("import.full") : ""].filter(Boolean).join(" ") || undefined });
    } catch (failure) { setError(errorMessage(failure)); }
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
        <Button variant="ghost" onClick={onClose}>{tApp("actions.cancel")}</Button>
        <Button variant="primary" loading={busy} disabled={!preview || chosen === 0} onClick={run}>{t("import.confirm", { count: chosen })}</Button>
      </>}
    >
      {error && <div role="alert" className="mb-4"><Callout tone="danger">{error}</Callout></div>}
      {!preview && !error && <div className="flex justify-center py-10 text-muted"><Spinner size={20} /></div>}
      {preview && (
        <>
          {preview.dictionary.length + preview.snippets.length === 0 && <p className="py-6 text-center text-[14px] text-muted">{t("import.nothing")}</p>}
          {preview.warnings.map((warning, index) => <div key={index} className="mb-3"><Callout tone="warning">{warning}</Callout></div>)}
          {group(t("words"), preview.dictionary.map(item => ({ key: item.phrase, primary: item.replacement || item.phrase, secondary: item.replacement ? item.phrase : undefined, known: isKnownWord(item) })), words, setWords)}
          {group(t("import.snippets"), preview.snippets.map(item => ({ key: item.trigger, primary: item.trigger, secondary: item.content, known: existingTriggers.has(fold(item.trigger)) })), snippets, setSnippets)}
        </>
      )}
    </Dialog>
  );
}
