import { useEffect, useState, type FormEvent } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke } from "@/lib/bridge";
import { Button, Dialog, TextArea, Toggle } from "@/ui";
import { FieldGroup } from "@/screens/library-shared";
import { StylePicker, fromLook, lookOf, type Look } from "./StylePicker";
import type { BuiltInRule } from "./model";

/** The engine keeps at most this many characters of extra instructions (FormattingRules.validated). */
export const PROMPT_LIMIT = 500;

/** Extra instructions for the AI. The character count shows only once the limit is near. */
export function Instructions({ id, value, onChange }: { id: string; value: string; onChange: (value: string) => void }) {
  const { t } = useTranslation("formatting");
  const used = [...value].length;
  return (
    <FieldGroup label={t("dialog.instructions")} htmlFor={id} hint={used >= PROMPT_LIMIT * 0.9 && t("dialog.instructions_count", { used, limit: PROMPT_LIMIT })}>
      <TextArea id={id} value={value} onChange={event => onChange([...event.target.value].slice(0, PROMPT_LIMIT).join(""))}
        placeholder={t("dialog.instructions_placeholder")} rows={3} aria-describedby={`${id}-hint`} />
    </FieldGroup>
  );
}

/** Restyles Everywhere or one kind of app: its look, extra instructions and, for a kind, whether it's on. */
export function LookDialog({ rule, onClose, onSaved }: { rule: BuiltInRule | null; onClose: () => void; onSaved: () => void }) {
  const { t } = useTranslation("formatting");
  const { t: tApp } = useTranslation("app");
  const [look, setLook] = useState<Look>("formal");
  const [prompt, setPrompt] = useState("");
  const [enabled, setEnabled] = useState(true);
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const kind = rule?.target.kind === "category" ? rule.target.category : null;

  useEffect(() => {
    if (!rule) return;
    setLook(rule.target.kind === "all_apps" && !rule.enabled ? "raw" : lookOf(rule));
    setPrompt(rule.custom_prompt); setEnabled(rule.enabled); setError(null);
  }, [rule]);

  const save = async (event?: FormEvent) => {
    event?.preventDefault();
    if (!rule) return;
    setBusy(true); setError(null);
    const { id, ...current } = rule;
    const draft = { ...current, ...fromLook(look, rule.style), custom_prompt: look === "raw" ? "" : prompt, enabled: kind ? enabled : true };
    try { await invoke("edit_formatting_rule", { id, draft }); onSaved(); onClose(); }
    catch (failure) { setError(errorMessage(failure)); }
    finally { setBusy(false); }
  };

  return (
    <Dialog
      open={rule !== null}
      onClose={onClose}
      width={600}
      title={kind ? t(`kinds.${kind}.label`) : t("everywhere.title")}
      actions={<>
        {error && <span role="alert" className="mr-auto text-[13px] text-danger">{error}</span>}
        <Button variant="ghost" onClick={onClose}>{tApp("actions.cancel")}</Button>
        <Button variant="primary" loading={busy} onClick={() => save()}>{tApp("actions.save")}</Button>
      </>}
    >
      <form onSubmit={save} className="flex flex-col gap-6 pb-2">
        {kind && (
          <div className="flex items-center justify-between gap-6">
            <div className="text-[14px] text-ink" id="kind-use">{t("kinds.use")}</div>
            <Toggle checked={enabled} onChange={setEnabled} label={t("kinds.use")} />
          </div>
        )}
        {(!kind || enabled) && (
          <>
            <FieldGroup label={t("style")} id="look-style">
              <StylePicker name="look-style" value={look} onChange={setLook} compact />
            </FieldGroup>
            {look !== "raw" && <Instructions id="look-prompt" value={prompt} onChange={setPrompt} />}
          </>
        )}
      </form>
    </Dialog>
  );
}
