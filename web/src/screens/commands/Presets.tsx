import { RiDeleteBinLine, RiEditLine } from "@remixicon/react";
import { useEffect, useState, type FormEvent } from "react";
import { useTranslation } from "react-i18next";
import { errorMessage, invoke } from "@/lib/bridge";
import { useNative } from "@/lib/useNative";
import { Button, Callout, Dialog, EmptyState, FormField, IconButton, Spinner, TextArea, TextField, useToast } from "@/ui";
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

  if (error && !data) return <Callout tone="danger" title={t("load_failed")} action={<Button size="sm" onClick={reload}>{t("retry")}</Button>}>{error.message}</Callout>;
  if (!data) return <div className="flex justify-center py-16 text-muted"><Spinner size={20} /></div>;
  const active = data.presets.find(preset => preset.id === data.active_id);

  return (
    <div className="flex flex-col gap-6">
      {active && (
        <Callout title={t("presets.in_use_title", { title: active.title })}
          action={<Button size="sm" loading={busy === "clear"} onClick={() => run("clear", "set_active_command_preset", { id: null })}>{t("presets.stop_using")}</Button>} />
      )}

      {data.presets.length === 0 ? (
        <div className="rounded-[12px] border border-line bg-raised">
          <EmptyState title={t("presets.empty_title")} description={t("presets.empty_body")} />
        </div>
      ) : (
        <ul className="divide-y divide-line overflow-hidden rounded-[12px] border border-line bg-raised">
          {data.presets.map(preset => {
            const inUse = preset.id === data.active_id;
            return (
              <li key={preset.id} className="flex items-center gap-4 px-4 py-3">
                <div className="min-w-0 flex-1">
                  <div className="flex items-center gap-3">
                    <span className="truncate text-[14px] font-medium text-ink">{preset.title}</span>
                    {inUse && <span className="sz-status shrink-0 !text-accent-ink">{t("presets.in_use")}</span>}
                  </div>
                  <p className="mt-0.5 truncate text-[13px] text-muted" data-selectable>{preset.prompt}</p>
                </div>
                <Button size="sm" variant={inUse ? "ghost" : "secondary"} loading={busy === preset.id}
                  onClick={() => run(preset.id, "set_active_command_preset", { id: inUse ? null : preset.id })}>
                  {inUse ? t("presets.stop_using") : t("presets.use")}
                </Button>
                <div className="flex items-center">
                  <IconButton label={t("presets.edit_named", { title: preset.title })} onClick={() => setEditing(preset)}><RiEditLine size={17} /></IconButton>
                  <IconButton label={t("presets.delete_named", { title: preset.title })} onClick={() => setDeleting(preset)} className="hover:!text-danger"><RiDeleteBinLine size={17} /></IconButton>
                </div>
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
    <Dialog open onClose={onClose} title={initial.id ? t("presets.edit_title") : t("presets.new_title")}
      actions={<>
        <Button variant="ghost" onClick={onClose}>{t("cancel")}</Button>
        <Button variant="primary" loading={saving} onClick={() => submit()}>{t("save")}</Button>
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
