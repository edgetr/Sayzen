import { useEffect, useState, type FormEvent } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke } from "@/lib/bridge";
import { Button, Dialog, TextField } from "@/ui";
import { FieldGroup, TokenInput } from "@/screens/library-shared";
import type { Term } from ".";

/** Adds a word or edits one: how it is written, and what it tends to be heard as. */
export function TermDialog({ term, onClose, onSaved }: { term: Term | "new" | null; onClose: () => void; onSaved: () => void }) {
  const { t } = useTranslation("dictionary");
  const { t: tApp } = useTranslation("app");
  const [word, setWord] = useState("");
  const [aliases, setAliases] = useState<string[]>([]);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const existing = term && term !== "new" ? term : null;

  useEffect(() => {
    if (!term) return;
    setWord(existing?.word ?? ""); setAliases(existing?.misspellings ?? []); setError(null);
  }, [term]); // eslint-disable-line react-hooks/exhaustive-deps

  const save = async (event?: FormEvent) => {
    event?.preventDefault();
    if (!word.trim()) { setError(t("errors.word_required")); return; }
    setBusy(true); setError(null);
    try {
      if (existing) await invoke("update_dictionary_term", { id: existing.id, word, misspellings: aliases });
      else await invoke("save_dictionary_term", { word, misspellings: aliases });
      onSaved(); onClose();
    } catch (failure) {
      const code = (failure as { code?: string })?.code;
      setError(code === "conflict" ? t("errors.conflict") : code === "dictionary_full" ? t("errors.full") : errorMessage(failure));
    } finally { setBusy(false); }
  };

  return (
    <Dialog
      open={term !== null}
      onClose={onClose}
      title={existing ? t("dialog.edit_title") : t("dialog.add_title")}
      actions={<>
        {error && <span role="alert" className="mr-auto text-[13px] text-danger">{error}</span>}
        <Button variant="ghost" onClick={onClose}>{tApp("actions.cancel")}</Button>
        <Button variant="primary" loading={busy} onClick={() => save()}>{existing ? tApp("actions.save") : t("add")}</Button>
      </>}
    >
      <form onSubmit={save} className="flex flex-col gap-5 pb-2">
        <FieldGroup label={t("dialog.word")} htmlFor="term-word">
          <TextField id="term-word" value={word} onChange={event => setWord(event.target.value)} placeholder={t("dialog.word_placeholder")} aria-invalid={!!error} maxLength={200} />
        </FieldGroup>
        <FieldGroup label={t("dialog.sounds_like")} htmlFor="term-aliases">
          <TokenInput id="term-aliases" values={aliases} onChange={setAliases} placeholder={t("dialog.sounds_like_placeholder")}
            removeLabel={value => t("dialog.remove_alias", { value })} />
        </FieldGroup>
        <button type="submit" hidden />
      </form>
    </Dialog>
  );
}
