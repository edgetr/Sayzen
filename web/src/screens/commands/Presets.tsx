import { useEffect, useState, type FormEvent } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke } from "@/lib/bridge";
import { useNative } from "@/lib/useNative";
import { Button, Dialog, EmptyState, FormField, LoadError, Spinner, TextArea, TextField, useToast } from "@/ui";
import { ListRow, RowActions } from "@/screens/library-shared";
import type { Preset, PresetState } from "./types";

type Editing = { id?: string; title: string; prompt: string };

/** Saved commands: instructions that join every ask while one is in use. `creating` opens a new one (from the page header). */
export function Presets({ creating, onCreating }: { creating: boolean; onCreating: () => void }) {
  const { t } = useTranslation("commands");
  const notify = useToast();
  const { data, error, reload, setData } = useNative<PresetState>("get_command_presets", {}, ["command-presets-changed"]);
  const [editing, setEditing] = useState<Editing | null>(null);
  const [deleting, setDeleting] = useState<Preset | null>(null);
  const [busy, setBusy] = useState<string | null>(null);
  useEffect(() => { if (creating) { setEditing({ title: "", prompt: "" }); onCreating(); } }, [creating, onCreating]);

  const run = async (key: string, command: string, args: Record<string, unknown>) => {
    setBusy(key);
    try { setData(await invoke<PresetState>(command, args)); return true; }
    catch (failure) { notify({ tone: "danger", title: t("presets.failed"), description: errorMessage(failure) }); return false; }
    finally { setBusy(null); }
  };

  if (error && !data) return <LoadError error={error} onRetry={reload} />;
  if (!data) return <div className="flex justify-center py-16 text-muted"><Spinner size={20} /></div>;

  return (
    <div>
      {data.presets.length === 0 ? <EmptyState title={t("presets.empty_title")} description={t("presets.empty_body")} /> : (
        <ul>
          {data.presets.map(preset => {
            const inUse = preset.id === data.active_id;
            return (
              <li key={preset.id}>
                <ListRow onOpen={() => setEditing(preset)} label={t("presets.edit_named", { title: preset.title })}
                  actions={<RowActions name={preset.title} onDelete={() => setDeleting(preset)} />}
                  controls={
                    <Button size="sm" loading={busy === preset.id} onClick={() => run(preset.id, "set_active_command_preset", { id: inUse ? null : preset.id })}>
                      {inUse ? t("presets.stop_using") : t("presets.use")}
                    </Button>
                  }>
                  <div className="flex items-center gap-3">
                    <span className="truncate text-[14px] font-medium text-ink">{preset.title}</span>
                    {inUse && <span className="sz-status shrink-0 !text-accent-ink">{t("presets.in_use")}</span>}
                  </div>
                  <p className="mt-0.5 truncate text-[13px] text-muted">{preset.prompt}</p>
                </ListRow>
              </li>
            );
          })}
        </ul>
      )}

      {editing && <PresetDialog initial={editing} onClose={() => setEditing(null)} onSaved={next => { setData(next); setEditing(null); }} />}
      <Dialog open={!!deleting} onClose={() => setDeleting(null)} title={t("presets.delete_title")} description={deleting ? t("presets.delete_body", { title: deleting.title }) : undefined} width={440}
        actions={<>
          <Button variant="ghost" onClick={() => setDeleting(null)}>{t("cancel")}</Button>
          <Button variant="destructive" loading={busy === "delete"} onClick={async () => { if (deleting && await run("delete", "delete_command_preset", { id: deleting.id })) setDeleting(null); }}>{t("delete")}</Button>
        </>} />
    </div>
  );
}

function PresetDialog({ initial, onClose, onSaved }: { initial: Editing; onClose: () => void; onSaved: (state: PresetState) => void }) {
  const { t } = useTranslation("commands");
  const [title, setTitle] = useState(initial.title);
  const [prompt, setPrompt] = useState(initial.prompt);
  const [saving, setSaving] = useState(false);
  const [failure, setFailure] = useState<string | null>(null);
  const submit = async (event?: FormEvent) => {
    event?.preventDefault();
    if (!title.trim() || !prompt.trim()) { setFailure(t("presets.required")); return; }
    setSaving(true); setFailure(null);
    try { onSaved(await invoke<PresetState>("save_command_preset", { ...(initial.id ? { id: initial.id } : {}), title, prompt })); }
    catch (error) { setFailure(errorMessage(error)); }
    finally { setSaving(false); }
  };
  return (
    <Dialog open onClose={onClose} title={initial.id ? t("presets.edit_title") : t("presets.create")}
      actions={<>
        <Button variant="ghost" onClick={onClose}>{t("cancel")}</Button>
        <Button variant="primary" loading={saving} onClick={() => submit()}>{t(initial.id ? "save" : "presets.create")}</Button>
      </>}>
      <form className="flex flex-col gap-4" onSubmit={submit}>
        <FormField label={t("presets.name")}>
          <TextField value={title} maxLength={120} placeholder={t("presets.name_placeholder")} onChange={event => setTitle(event.target.value)} />
        </FormField>
        <FormField label={t("presets.instructions")} error={failure}>
          <TextArea value={prompt} rows={5} maxLength={8000} placeholder={t("presets.instructions_placeholder")} onChange={event => setPrompt(event.target.value)} />
        </FormField>
      </form>
    </Dialog>
  );
}
