// A shared note's editor (Share.tsx's SharedEditorView): the one part of Notes that needs Convex's client and its
// ProseMirror sync, so it is its own chunk, fetched when a shared note that syncs is first opened.
import type { SyncApi } from "@convex-dev/prosemirror-sync";
import { useTiptapSync } from "@convex-dev/prosemirror-sync/tiptap";
import { ConvexProvider } from "convex/react";
import { makeFunctionReference } from "convex/server";
import { Component, type ReactNode } from "react";
import { useTranslation } from "react-i18next";
import { useShared, type SharedLink } from "@/lib/shared";
import { Spinner, cx, useToast } from "@/ui";
import { SyncedEditor } from "./Editor";

/** The shared text's functions (web/convex/prosemirror.ts), by name. */
const syncApi = {
  getSnapshot: makeFunctionReference<"query">("prosemirror:getSnapshot"),
  submitSnapshot: makeFunctionReference<"mutation">("prosemirror:submitSnapshot"),
  latestVersion: makeFunctionReference<"query">("prosemirror:latestVersion"),
  getSteps: makeFunctionReference<"query">("prosemirror:getSteps"),
  submitSteps: makeFunctionReference<"mutation">("prosemirror:submitSteps"),
} as unknown as SyncApi;

/** A shared note that stopped being shared (or this person was removed) while open: its sync's queries fail. The page
 *  says so in place of the editor, and the copy on this Mac stays; the list unlinks it a moment later (SharedSync). */
class SyncBoundary extends Component<{ fallback: ReactNode; children: ReactNode }, { failed: boolean }> {
  state = { failed: false };
  static getDerivedStateFromError() { return { failed: true }; }
  render() { return this.state.failed ? this.props.fallback : this.props.children; }
}

type SyncedProps = {
  link: SharedLink; editable: boolean; placeholder: string; label: string; onChange: (markdown: string) => void; className?: string;
  carry?: string | null; onCarried?: () => void; onDiverged?: (markdown: string) => void;
};

/** The shared note's text, written with everyone who has it open. */
export default function SharedEditor(props: SyncedProps) {
  const { t } = useTranslation("notes");
  const { backend } = useShared();
  const missing = <p className={cx("text-[14px] text-muted", props.className)}>{t("share.missing")}</p>;
  // The sync reads the server's client from Convex's provider, which wraps only this editor.
  if (!backend?.convex) return missing;
  return (
    <ConvexProvider client={backend.convex}>
      <SyncBoundary key={props.link.id} fallback={missing}>
        <SyncedNote {...props} />
      </SyncBoundary>
    </ConvexProvider>
  );
}

function SyncedNote({ link, editable, placeholder, label, onChange, className, carry, onCarried, onDiverged }: SyncedProps) {
  const { t } = useTranslation("notes");
  const notify = useToast();
  const sync = useTiptapSync(syncApi, link.id, {
    warnOnUnsyncedClose: false,
    onSyncError: error => { if (/flushed/.test(error.message)) notify({ tone: "danger", title: t("share.unsynced") }); },
  });
  if (sync.isLoading) return <div className={cx("flex justify-center py-16 text-muted", className)}><Spinner size={18} /></div>;
  if (!sync.extension) return <p className={cx("text-[14px] text-muted", className)}>{t("share.missing")}</p>;
  return <SyncedEditor key={link.id} sync={sync.extension} content={sync.initialContent} editable={editable} placeholder={placeholder} label={label} onChange={onChange} className={className}
    carry={carry} onCarried={onCarried} onDiverged={onDiverged} />;
}
