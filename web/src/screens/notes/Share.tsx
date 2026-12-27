// Sharing a note (docs/ACCOUNT.md): the Share dialog, the line that says who has it, invitations, and the way in to the
// editor that writes a shared note with everyone who has it open (SharedEditor.tsx). The shared notes' functions are in
// web/convex/notes.ts.
import { Suspense, lazy, useEffect, useRef, useState, type FormEvent } from "react";
import { useTranslation } from "react-i18next";
import { useNavigation } from "@/app/navigation";
import { invoke } from "@/lib/bridge";
import { sharedFailure, useShared, useSharedQuery, type SharedDetails, type SharedInvitation, type SharedLink, type SharedRole } from "@/lib/shared";
import { useNow } from "../home/types";
import { Button, Dialog, LoadError, Select, Spinner, TextField, Toggle, cx, useConfirm, useToast } from "@/ui";
import type { Note, NoteItem } from "./types";

/** How long ago someone counts as having the note open. */
const hereWindow = 60_000;

/** A note's place in sharing for the person signed in now. */
export function useSharing(note: Pick<Note, "shared"> | null) {
  const { account, state, backend } = useShared();
  const link = (note?.shared ?? null) as SharedLink | null;
  const owns = !!link && !!account?.signed_in && link.account === account.user_id && link.deployment === account.convex_url;
  return {
    link, owns, state,
    /** This copy syncs: it is the signed-in account's and the server is reachable. */
    live: owns && state === "ready",
    /** Typing goes through the shared text (real co-editing; the dev mock has none). */
    synced: owns && state === "ready" && !!backend?.convex,
    canWrite: !link || link.role !== "viewer",
  };
}

/** "Shared with 2 people", then "Bob is here"; "Shared by Alice", then "You can read it"; or why it isn't syncing now. */
function SharedLine({ note, details, failed }: { note: Note; details?: SharedDetails; failed: boolean }) {
  const { t } = useTranslation("notes");
  const sharing = useSharing(note);
  const { backend, account, retryAccount } = useShared();
  const now = useNow(15_000);
  // Members see who has the note open; the page says it is here every 20 s while it is.
  useEffect(() => {
    if (!sharing.live || !sharing.link || !backend) return;
    const id = sharing.link.id;
    const here = () => { void backend.mutation("notes:here", { id }).catch(() => {}); };
    here();
    const timer = window.setInterval(here, 20_000);
    return () => { window.clearInterval(timer); void backend.mutation("notes:away", { id }).catch(() => {}); };
  }, [sharing.live, sharing.link?.id, backend]); // eslint-disable-line react-hooks/exhaustive-deps
  if (!sharing.link) return null;
  const parts: string[] = [];
  if (!account) parts.push(t(retryAccount ? "share.line.unavailable" : "share.line.checking"));
  else if (!sharing.owns) parts.push(t(account.signed_in ? "share.line.other_account" : "share.line.signed_out"));
  else if (sharing.state === "connecting") parts.push(t("share.line.connecting"));
  else if (sharing.state === "failed") parts.push(t("share.line.failed"));
  else if (sharing.link.role === "owner" && !details) parts.push(t(failed ? "share.line.unavailable" : "share.line.checking"));
  else if (sharing.link.role === "owner" && details) {
    const others = details.members.filter(member => !member.you).length;
    parts.push(others > 0 ? t("share.line.owner", { count: others }) : t("share.line.only_you"));
  } else {
    parts.push(t("share.line.from", { name: sharing.link.owner_name || sharing.link.owner_email || t("share.someone") }));
    if (sharing.link.role === "viewer") parts.push(t("share.line.can_read"));
  }
  const here = (details?.here ?? []).filter(person => person.at <= Date.now() && now - person.at < hereWindow).map(person => person.name || person.email || t("share.someone"));
  if (here.length) parts.push(t("share.line.here", { count: here.length, names: here.slice(0, 3).join(", ") }));
  return (
    <p className="mt-2 flex flex-wrap gap-x-5 text-[13px] text-muted" aria-live="polite">
      {parts.map(part => <span key={part}>{part}</span>)}
    </p>
  );
}

type SyncedProps = {
  link: SharedLink; editable: boolean; placeholder: string; label: string; onChange: (markdown: string) => void; className?: string;
  /** The person's text when the note was just shared: carried into the shared text once it opens (SyncedEditor). */
  carry?: string | null; onCarried?: () => void; onDiverged?: (markdown: string) => void;
};
/** The synced editor brings Convex and its sync with it, so it is fetched when a shared note first opens. */
const SyncedView = lazy(() => import("./SharedEditor"));

/** The shared note's text, written with everyone who has it open. */
export function SharedEditorView(props: SyncedProps) {
  return <Suspense fallback={<div className={cx("flex justify-center py-16 text-muted", props.className)}><Spinner size={18} /></div>}><SyncedView {...props} /></Suspense>;
}

/** Invitations waiting for the person, above the list of notes: Accept makes the note theirs here too. */
export function Invitations({ onOpen }: { onOpen: (sharedId: string) => void }) {
  const { t } = useTranslation("notes");
  const notify = useToast();
  const { backend, state } = useShared();
  const { data: invitations } = useSharedQuery<SharedInvitation[]>("invitations:mine", state === "ready" ? {} : "skip");
  const [busy, setBusy] = useState<string | null>(null);
  if (!backend || !invitations?.length) return null;
  const answer = async (invitation: SharedInvitation, accept: boolean) => {
    setBusy(invitation.id);
    try {
      if (accept) {
        await backend.mutation("invitations:accept", { id: invitation.id });
        notify({ tone: "success", title: t("share.invitations.accepted") });
        onOpen(invitation.note.id);
      } else await backend.mutation("invitations:decline", { id: invitation.id });
    } catch (failure) { notify({ tone: "danger", title: t("share.failed_action"), description: shareError(t, failure) }); }
    finally { setBusy(null); }
  };
  return (
    <section className="mb-4" aria-label={t("share.invitations.title")}>
      <h3 className="sz-title mb-2">{t("share.invitations.title")}</h3>
      <ul className="flex flex-col gap-2">
        {invitations.map(invitation => (
          <li key={invitation.id} className="rounded-[8px] bg-group px-3 py-2.5">
            {/* The inviter picks their own name, so their verified email address is always shown with it. */}
            <p className="text-[13px] text-ink">{invitation.from?.name && invitation.from.email
              ? t("share.invitations.from_named", { name: invitation.from.name, email: invitation.from.email, title: invitation.note.title || t("untitled") })
              : t("share.invitations.from", { name: invitation.from?.email || invitation.from?.name || t("share.someone"), title: invitation.note.title || t("untitled") })}</p>
            <p className="mt-0.5 text-[12px] text-muted">{t(`share.role.${invitation.role}`)}</p>
            <div className="mt-2 flex gap-2">
              <Button size="sm" loading={busy === invitation.id} onClick={() => answer(invitation, true)}>{t("share.invitations.accept")}</Button>
              <Button size="sm" variant="ghost" disabled={busy === invitation.id} onClick={() => answer(invitation, false)}>{t("share.invitations.decline")}</Button>
            </div>
          </li>
        ))}
      </ul>
    </section>
  );
}

function shareError(t: (key: string) => string, failure: unknown) {
  const { code } = sharedFailure(failure);
  const key = `share.errors.${code}`;
  const worded = t(key);
  return worded !== key ? worded : t("share.failed_action");
}

// A server copy can outlive both a failed local link and this dialog. Remember only IDs,
// scoped to this window, deployment, account and original note. SharedSync will fetch the copy.
// A null ID means the create reply itself was lost. Never infer identity from a title.
const unlinkedCopies = new Map<string, string | null>();
const creating = new Set<string>();

/** Share: sign in, share the note, invite people by email, change roles, remove them, stop sharing or leave. */
export function NoteSharing({ open, onClose, note, flush }: { open: boolean; onClose: () => void; note: Note; flush: () => Promise<boolean> }) {
  const { t } = useTranslation("notes");
  const notify = useToast();
  const confirm = useConfirm();
  const { go } = useNavigation();
  const { account, state, backend, me, retryAccount } = useShared();
  const { t: tSettings } = useTranslation("settings");
  const sharing = useSharing(note);
  const key = JSON.stringify([account?.convex_url, account?.user_id, note.id]);
  const active = useRef<string | null>(null);
  useEffect(() => {
    active.current = open ? key : null;
    return () => { active.current = null; };
  }, [key, open]);
  const copy = unlinkedCopies.get(key);
  const [checked, setChecked] = useState(false);
  const [includeTranscript, setIncludeTranscript] = useState(false);
  const [email, setEmail] = useState("");
  const [role, setRole] = useState<"editor" | "viewer">("editor");
  const [busy, setBusy] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  // The header and the sheet must agree about who has access, including while a read is pending or failed.
  const { data: details, error: peopleError, retry } = useSharedQuery<SharedDetails>("notes:get", sharing.live && sharing.link ? { id: sharing.link.id } : "skip");
  const owner = sharing.link?.role === "owner";
  const meeting = note.kind === "meeting" ? note.meeting : null;

  const hasTranscript = Array.isArray(meeting?.transcript) && meeting.transcript.length > 0;
  useEffect(() => { if (!open) { setError(null); setEmail(""); setIncludeTranscript(false); } }, [open]);
  useEffect(() => { setChecked(false); setError(null); setEmail(""); setIncludeTranscript(false); }, [key]);

  const run = async (key: string, work: () => Promise<unknown>) => {
    setBusy(key); setError(null);
    try { await work(); return true; }
    catch (failure) { setError(shareError(t, failure)); return false; }
    finally { setBusy(null); }
  };

  const checkCopy = () => run("check", async () => {
    if (copy === undefined || !backend) return;
    try {
      if (copy === null) {
        const list = await backend.query<{ title: string }[] | null>("notes:list", {});
        if (active.current !== key) return;
        if (!list) { setError(t("share.wait_for_copy")); return; }
        setError(t(list.some(item => item.title === note.title) ? "share.review_copy" : "share.no_match"));
        setChecked(true);
        return;
      }
      const notes = await invoke<NoteItem[]>("notes_list");
      const found = notes.find(item => item.shared?.id === copy && item.shared.account === account?.user_id && item.shared.deployment === account?.convex_url);
      if (active.current !== key) return;
      if (found) {
        onClose();
        go("notes", found.id);
        return;
      }
      const remote = await backend.query<{ id: string }[] | null>("notes:list", {});
      if (active.current !== key) return;
      if (remote && !remote.some(item => item.id === copy)) {
        unlinkedCopies.delete(key);
        setError(t("share.errors.not_found"));
      } else setError(t("share.wait_for_copy"));
    } catch { if (active.current === key) setError(t("share.wait_for_copy")); }
  });

  const share = () => run("share", async () => {
    if (!backend || !me || creating.has(key) || unlinkedCopies.has(key)) return;
    if (!await flush()) throw { code: "unsaved", message: t("save_first") };
    const current = await invoke<Note>("notes_get", { id: note.id });
    const transcript = Array.isArray(meeting?.transcript) ? (meeting!.transcript as { speaker: string; start: number; end: number; text: string }[]) : [];
    const sharedMeeting = meeting ? {
      serviceName: String(meeting.service_name ?? meeting.app_name ?? ""),
      startedAt: typeof meeting.started_at === "number" ? meeting.started_at : null,
      durationMs: typeof meeting.duration_ms === "number" ? meeting.duration_ms : null,
      ...(includeTranscript && hasTranscript ? { transcript: transcript.map(turn => ({ speaker: turn.speaker === "you" ? "you" : "them", start: turn.start, end: turn.end, text: turn.text })) } : {}),
    } : undefined;
    if (active.current !== key || current.shared || creating.has(key) || unlinkedCopies.has(key)) return;
    creating.add(key);
    try {
      const created = await backend.mutation<{ id: string; version: number }>("notes:share", { title: current.title, kind: current.kind, markdown: current.body, ...(sharedMeeting ? { meeting: sharedMeeting } : {}) });
      unlinkedCopies.set(key, created.id);
      if (active.current !== key) return;
      try {
        await invoke("notes_link_shared", { id: note.id, shared_id: created.id, role: "owner", version: created.version, owner_name: me.name, owner_email: me.email });
        unlinkedCopies.delete(key);
      } catch {
        // A lost acknowledgement can still deliver the sharing event. Never create again.
        const saved = await invoke<Note>("notes_get", { id: note.id }).catch(() => null);
        if (saved?.shared?.id === created.id && saved.shared.account === account?.user_id && saved.shared.deployment === account?.convex_url) unlinkedCopies.delete(key);
      }
    } catch (failure) {
      const { code } = sharedFailure(failure);
      if (code !== "server" && code !== "timeout") throw failure;
      unlinkedCopies.set(key, null);
    } finally { creating.delete(key); }
  });

  const invite = (event: FormEvent) => {
    event.preventDefault();
    if (!backend || !sharing.link || !details || !email.trim()) return;
    const id = sharing.link.id, address = email.trim();
    void run("invite", async () => {
      await backend.mutation("notes:invite", { id, email: address, role });
      setEmail("");
      notify({ tone: "success", title: t("share.invited", { email: address }) });
    });
  };

  const stop = () => {
    if (!backend || !sharing.link) return;
    const id = sharing.link.id;
    onClose();
    confirm({
      title: t(owner ? "share.stop_confirm.title" : "share.leave_confirm.title", { title: note.title || t("untitled") }),
      description: t(owner ? "share.stop_confirm.description" : "share.leave_confirm.description"),
      confirm: t(owner ? "share.stop_confirm.confirm" : "share.leave_confirm.confirm"),
      onConfirm: async () => {
        try {
          await backend.mutation(owner ? "notes:unshare" : "notes:leave", { id });
          await invoke("notes_unlink_shared", { id: note.id });
          notify({ tone: "success", title: t(owner ? "share.stopped" : "share.left") });
        } catch (failure) { notify({ tone: "danger", title: t("share.failed_action"), description: shareError(t, failure) }); throw failure; }
      },
    });
  };

  let body;
  if (retryAccount) body = <div role="alert"><LoadError error={{ message: tSettings("account.unavailable") }} onRetry={retryAccount} /></div>;
  else if (!account) body = <div className="flex justify-center py-8 text-muted"><Spinner size={18} /></div>;
  else if (!account.configured) body = <p className="text-[14px] text-muted">{t("share.not_configured")}</p>;
  else if (!account.signed_in) body = (
    <div className="flex flex-col items-start gap-4">
      <p className="text-[14px] text-muted">{t("share.signed_out")}</p>
      <Button variant="primary" loading={busy === "sign_in" || account.signing_in} onClick={() => run("sign_in", () => invoke("account_sign_in"))}>{t("share.sign_in")}</Button>
      <button type="button" className="text-[13px] text-muted underline-offset-2 hover:underline" onClick={() => { onClose(); go("settings", "account"); }}>{t("share.account_settings")}</button>
    </div>
  );
  else if (sharing.link && !sharing.owns) body = <p className="text-[14px] text-muted">{t("share.line.other_account")}</p>;
  else if (state === "connecting") body = <p className="flex items-center gap-2 text-[14px] text-muted"><Spinner size={14} />{t("share.connecting")}</p>;
  else if (state === "failed") body = <p className="text-[14px] text-warning">{t("share.failed")}</p>;
  else if (!sharing.link && copy !== undefined) body = (
    <div className="flex flex-col items-start gap-4">
      <p role="alert" className="text-[14px] text-ink">{t(copy === null ? "share.unconfirmed" : "share.link_failed")}</p>
      <Button variant="primary" loading={busy === "check"} onClick={checkCopy}>{t("share.check_copy")}</Button>
      {copy === null && checked && <Button disabled={!!busy} onClick={() => {
        unlinkedCopies.delete(key);
        setChecked(false);
        setError(null);
      }}>{t("share.checked")}</Button>}
    </div>
  );
  else if (!sharing.link) body = (
    <div className="flex flex-col gap-5">
      <p className="text-[14px] text-ink-2">{t(meeting ? "share.meeting_details" : "share.intro")}</p>
      {hasTranscript && (
        <div className="flex items-start justify-between gap-6">
          <div>
            <p className="text-[14px] text-ink">{t("share.include_transcript")}</p>
            <p className="mt-0.5 text-[13px] text-muted">{t("share.meeting_intro")}</p>
          </div>
          <Toggle label={t("share.include_transcript")} checked={includeTranscript} disabled={busy === "share"} onChange={setIncludeTranscript} />
        </div>
      )}
      <div><Button variant="primary" loading={busy === "share"} onClick={share}>{t("share.start")}</Button></div>
    </div>
  );
  else body = (
    <div className="flex flex-col gap-6">
      {owner && (
        <form onSubmit={invite} className="flex flex-col gap-2">
          <span className="sz-label">{t("share.invite_label")}</span>
          <div className="flex gap-2">
            <TextField type="email" value={email} onChange={event => setEmail(event.target.value)} placeholder={t("share.invite_placeholder")} aria-label={t("share.invite_label")} className="flex-1" />
            <Select aria-label={t("share.role_label")} className="!w-[130px]" value={role} onChange={event => setRole(event.target.value as "editor" | "viewer")}
              options={(["editor", "viewer"] as const).map(value => ({ value, label: t(`share.role.${value}`) }))} />
            <Button type="submit" variant="primary" loading={busy === "invite"} disabled={!details || !email.trim()}>{t("share.invite")}</Button>
          </div>
          <p className="text-[12px] text-muted">{t("share.invite_hint")}</p>
        </form>
      )}
      <div>
        <span className="sz-title">{t("share.people")}</span>
        {peopleError ? <div role="alert" className="mt-2"><LoadError error={{ message: t("share.people_unavailable") }} onRetry={retry} /></div>
          : !details ? <div className="flex justify-center py-4 text-muted"><Spinner size={16} /></div> : (
          <ul className="mt-1">
            {details.members.map(member => (
              <li key={member.id} className="flex min-h-11 items-center gap-3 py-1.5">
                <div className="min-w-0 flex-1">
                  <p className="truncate text-[14px] text-ink">{member.name || member.email}{member.you && <span className="ml-2 text-[12px] text-muted">{t("share.you")}</span>}</p>
                  {member.name && member.email && <p className="truncate text-[12px] text-muted">{member.email}</p>}
                </div>
                {owner && member.role !== "owner" ? (
                  <>
                    <Select aria-label={t("share.role_for", { name: member.email || member.name || t("share.someone") })} className="!h-8 !w-[120px] !text-[13px]" value={member.role}
                      onChange={event => backend && void run(`role:${member.id}`, () => backend.mutation("notes:setRole", { id: details.id, user: member.id, role: event.target.value as SharedRole }))}
                      options={(["editor", "viewer"] as const).map(value => ({ value, label: t(`share.role.${value}`) }))} />
                    <Button size="sm" variant="ghost" aria-label={t("share.remove_person", { name: member.email || member.name || t("share.someone") })} loading={busy === `remove:${member.id}`} onClick={() => backend && void run(`remove:${member.id}`, () => backend.mutation("notes:removeMember", { id: details.id, user: member.id }))}>{t("share.remove")}</Button>
                  </>
                ) : <span className="sz-label">{t(`share.role.${member.role}`)}</span>}
              </li>
            ))}
            {details.invitations.map(invitation => (
              <li key={invitation.id} className="flex min-h-11 items-center gap-3 py-1.5">
                <div className="min-w-0 flex-1">
                  <p className="truncate text-[14px] text-ink-2">{invitation.email}</p>
                  <p className="flex gap-3 text-[12px] text-muted"><span>{t("share.pending")}</span><span>{t(`share.role.${invitation.role}`)}</span></p>
                </div>
                <Button size="sm" variant="ghost" aria-label={t("share.withdraw_invite", { email: invitation.email })} loading={busy === `withdraw:${invitation.id}`} onClick={() => backend && void run(`withdraw:${invitation.id}`, () => backend.mutation("notes:cancelInvitation", { id: details.id, invitation: invitation.id }))}>{t("share.withdraw")}</Button>
              </li>
            ))}
          </ul>
        )}
      </div>
      {owner && meeting && details && (hasTranscript || details.transcriptShared) && (
        <div className="flex items-start justify-between gap-6">
          <div>
            <p className="text-[14px] text-ink">{t("share.include_transcript")}</p>
            <p className="mt-0.5 text-[13px] text-muted">{t(details.transcriptShared ? "share.transcript_shared" : "share.meeting_intro")}</p>
          </div>
          <Toggle label={t("share.include_transcript")} checked={details.transcriptShared} disabled={busy === "transcript"}
            onChange={include => backend && void run("transcript", () => backend.mutation("notes:setTranscript", {
              id: details.id,
              transcript: include && Array.isArray(meeting.transcript)
                ? (meeting.transcript as { speaker: string; start: number; end: number; text: string }[]).map(turn => ({ speaker: turn.speaker === "you" ? "you" : "them", start: turn.start, end: turn.end, text: turn.text }))
                : null,
            }))} />
        </div>
      )}
    </div>
  );

  return <>
    <SharedLine note={note} details={details} failed={!!peopleError} />
    <Dialog open={open} onClose={onClose} width={560} title={t("share.dialog_title", { title: note.title || t("untitled") })}
      actions={sharing.link && sharing.live ? (
        <>
          <Button variant="danger" onClick={stop}>{t(owner ? "share.stop" : "share.leave")}</Button>
          <Button onClick={onClose}>{t("share.done")}</Button>
        </>
      ) : <Button onClick={onClose}>{t("share.close")}</Button>}>
      {body}
      {error && <p className="mt-4 text-[13px] text-danger" role="alert">{error}</p>}
    </Dialog>
  </>;
}
