import { useEffect, useRef, useState, type FormEvent } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke } from "@/lib/bridge";
import { Button, Dialog, TextArea, TextField } from "@/ui";
import { FieldGroup } from "@/screens/library-shared";
import { SnippetText, TAGS } from "./tags";
import type { Snippet } from ".";

/** Adds a snippet or edits one: the phrase you say and the text Sayzen inserts. */
export function SnippetDialog({ snippet, onClose, onSaved }: { snippet: Snippet | "new" | null; onClose: () => void; onSaved: () => void }) {
  const { t } = useTranslation("snippets");
  const { t: tApp } = useTranslation("app");
  const [trigger, setTrigger] = useState("");
  const [content, setContent] = useState("");
  const [previews, setPreviews] = useState<Record<string, string>>({});
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const area = useRef<HTMLTextAreaElement>(null);
  const existing = snippet && snippet !== "new" ? snippet : null;

  useEffect(() => {
    if (!snippet) return;
    setTrigger(existing?.trigger ?? ""); setContent(existing?.content ?? ""); setError(null);
    invoke<Record<string, string>>("get_dynamic_tag_previews").then(setPreviews, () => setPreviews({}));
  }, [snippet]); // eslint-disable-line react-hooks/exhaustive-deps

  /** Puts a tag where the cursor is, then puts the cursor after it. */
  const insert = (token: string) => {
    const field = area.current;
    const start = field?.selectionStart ?? content.length, end = field?.selectionEnd ?? content.length;
    const next = content.slice(0, start) + token + content.slice(end);
    setContent(next);
    requestAnimationFrame(() => { field?.focus(); field?.setSelectionRange(start + token.length, start + token.length); });
  };

  const save = async (event?: FormEvent) => {
    event?.preventDefault();
    if (!trigger.trim() || !content.trim()) { setError(t("errors.required")); return; }
    setBusy(true); setError(null);
    try {
      if (existing) await invoke("edit_snippet", { id: existing.id, trigger, content });
      else await invoke("add_snippet", { trigger, content });
      onSaved(); onClose();
    } catch (failure) {
      setError((failure as { code?: string })?.code === "conflict" ? t("errors.conflict") : errorMessage(failure));
    } finally { setBusy(false); }
  };

  const hasTags = TAGS.some(tag => content.includes(tag.token));

  return (
    <Dialog
      open={snippet !== null}
      onClose={onClose}
      width={580}
      title={existing ? t("dialog.edit_title") : t("dialog.add_title")}
      actions={<>
        {error && <span role="alert" className="mr-auto text-[13px] text-danger">{error}</span>}
        <Button variant="ghost" onClick={onClose}>{tApp("actions.cancel")}</Button>
        <Button variant="primary" loading={busy} onClick={() => save()}>{tApp("actions.save")}</Button>
      </>}
    >
      <form onSubmit={save} className="flex flex-col gap-5 pb-2">
        <FieldGroup label={t("dialog.trigger")} htmlFor="snippet-trigger">
          <TextField id="snippet-trigger" value={trigger} onChange={event => setTrigger(event.target.value)} placeholder={t("dialog.trigger_placeholder")} maxLength={200} />
        </FieldGroup>
        <FieldGroup label={t("dialog.content")} htmlFor="snippet-content">
          <TextArea id="snippet-content" ref={area} value={content} onChange={event => setContent(event.target.value)} placeholder={t("dialog.content_placeholder")} rows={5} />
          <div className="mt-1 flex flex-wrap items-center gap-2" role="group" aria-label={t("dialog.insert")}>
            <span className="sz-label mr-1">{t("dialog.insert")}</span>
            {TAGS.map(tag => (
              <Button key={tag.token} size="sm" onClick={() => insert(tag.token)} title={t(`tags.${tag.key}.description`)}>{t(`tags.${tag.key}.label`)}</Button>
            ))}
          </div>
        </FieldGroup>
        {hasTags && (
          <div className="rounded-[10px] border border-line bg-surface px-4 py-3">
            <div className="sz-label mb-1.5">{t("dialog.preview")}</div>
            <p className="text-[14px] leading-relaxed whitespace-pre-wrap text-ink-2" data-selectable><SnippetText text={content} previews={previews} /></p>
          </div>
        )}
        <button type="submit" hidden />
      </form>
    </Dialog>
  );
}
