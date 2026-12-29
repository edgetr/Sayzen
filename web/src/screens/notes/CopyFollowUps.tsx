import { RiFileCopyLine } from "@remixicon/react";
import { useEffect, useState } from "react";
import { useTranslation } from "react-i18next";
import { invoke, listen, type BridgeError } from "@/lib/bridge";
import { Button, Dialog, useToast } from "@/ui";
import { Checkbox } from "@/screens/library-shared";
import { copyChoices, followUpText } from "./followUpText";
import type { FollowUp } from "./checklist";
import type { NotesChanged } from "./types";

export function CopyFollowUps({ id, version, read }: {
  id: string; version: number; read: () => FollowUp[] | null;
}) {
  const { t } = useTranslation("notes");
  const notify = useToast();
  const [choices, setChoices] = useState<ReturnType<typeof copyChoices> | null>(null);
  const [selected, setSelected] = useState(new Set<number>());
  const [limit, setLimit] = useState(30);
  const [busy, setBusy] = useState(false);
  const close = () => setChoices(null);

  useEffect(() => {
    if (!choices) return;
    return listen<NotesChanged>("notes-changed", change => {
      if (!change.id || change.id === id) close();
    });
  }, [choices, id]);

  function review() {
    if (busy) return;
    const items = read();
    if (!items) return notify({ title: t("save_first") });
    const open = copyChoices(items);
    if (!open.length) return notify({ title: t("follow.changed") });
    setChoices(open);
    setSelected(new Set());
    setLimit(30);
  }

  const labels = choices?.filter(item => selected.has(item.index)).map(item => item.text) ?? [];
  const result = followUpText(labels);
  async function copy() {
    if (!choices || !result.text || busy) return;
    // No async gap between checking the live editor and sending the confirmed selection.
    const current = copyChoices(read() ?? []);
    close();
    if (current.length !== choices.length || choices.some((item, i) =>
      item.index !== current[i].index || item.text !== current[i].text)) {
      return notify({ title: t("follow.changed") });
    }
    setBusy(true);
    try {
      const copied = await invoke<boolean>("notes_copy_follow_ups", { id, updated_at: version, text: result.text });
      if (copied) notify({ tone: "success", title: t("follow.copied", { count: labels.length }) });
      else notify({ tone: "danger", title: t("follow.copy_failed") });
    } catch (error) {
      const stale = ["conflict", "not_found"].includes((error as BridgeError)?.code);
      notify({ tone: "danger", title: t(stale ? "follow.changed" : "follow.copy_failed") });
    } finally { setBusy(false); }
  }

  return <>
    <button type="button" aria-haspopup="dialog" aria-label={t("follow.copy")} title={t("follow.copy")}
      aria-disabled={busy} onClick={review} className="inline-flex items-center gap-1 underline-offset-2 hover:underline">
      <RiFileCopyLine size={13} aria-hidden />{t("follow.short_copy")}
    </button>
    <Dialog open={!!choices} onClose={close} title={t("follow.review")} description={t("follow.paste")}
      actions={<>
        {labels.length > 0 && result.error && <span role="alert" className="mr-auto text-[13px] text-warning">{t(result.error)}</span>}
        <Button onClick={close}>{t("app:actions.cancel")}</Button>
        <Button variant="primary" disabled={!result.text} onClick={copy}>{t("follow.confirm", { count: labels.length })}</Button>
      </>}>
      <div className="-mx-2 text-[14px] leading-snug [&_label]:rounded-[8px] [&_label]:px-2 [&_label]:py-2 [&_label:hover]:bg-tint">
        {choices?.slice(0, limit).map(({ index, text }) => (
          <Checkbox key={index} checked={selected.has(index)} onChange={checked => {
            const next = new Set(selected);
            if (checked) next.add(index); else next.delete(index);
            setSelected(next);
          }}>
            <bdi className="min-w-0 whitespace-pre-wrap [overflow-wrap:anywhere]">{text}</bdi>
          </Checkbox>
        ))}
      </div>
      {choices && choices.length > limit && <Button size="sm" variant="ghost" onClick={() => setLimit(limit + 30)}>{t("follow.more")}</Button>}
    </Dialog>
  </>;
}
