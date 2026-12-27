import type { ConvexReactClient } from "convex/react";
import { createContext, useContext, useEffect, useMemo, useRef, useState, type ReactNode } from "react";
import { invoke, listen } from "./bridge";
import { useNative } from "./useNative";

// Shared notes (docs/ACCOUNT.md): the optional account and the shared notes' server (Convex), as the pages use them.
// The page's Convex client talks through the engine's relay (relaySocket.ts) with a placeholder for the token, so the
// page never holds the account's tokens and its CSP stays as it is. Convex's client itself is in sharedConvex.ts,
// fetched only once someone is signed in: most people never are, and it is most of this window's first download.

/** account_status (WebCoordinator+Account.swift). */
export type AccountStatus = {
  configured: boolean; signed_in: boolean; signing_in: boolean; expired: boolean;
  email: string | null; name: string | null; user_id: string | null; convex_url: string | null;
};

export type SharedRole = "owner" | "editor" | "viewer";
export type SharedPerson = { id: string; name: string | null; email: string | null };
/** notes:list (web/convex/notes.ts). */
export type SharedListItem = {
  id: string; title: string; kind: string; role: SharedRole; owner: SharedPerson | null;
  members: number; invited: number; version: number;
  /** Goes up when what a copy keeps besides the text and title changes (a meeting's details); `version` is the text's. */
  revision: number; createdAt: number; updatedAt: number;
};
/** notes:get. `here` is when each other member last had it open (ms); the page counts the last minute. */
export type SharedDetails = {
  id: string; title: string; kind: string; role: SharedRole;
  members: (SharedPerson & { role: SharedRole; you: boolean })[];
  invitations: { id: string; email: string; role: "editor" | "viewer"; createdAt: number }[];
  here: (SharedPerson & { at: number })[];
  transcriptShared: boolean; createdAt: number; updatedAt: number;
};
export type SharedMeeting = { serviceName: string; startedAt: number | null; durationMs: number | null; transcript?: { speaker: string; start: number; end: number; text: string }[] };
/** notes:content: the shared text now, as Markdown. */
export type SharedContent = { id: string; title: string; kind: string; version: number; revision: number; markdown: string; meeting: SharedMeeting | null; updatedAt: number };
/** invitations:mine. */
export type SharedInvitation = { id: string; note: { id: string; title: string; kind: string }; from: SharedPerson | null; role: "editor" | "viewer"; createdAt: number };

/** The shared notes' functions, by name ("notes:list"): Convex in the app, an in-memory stand-in in the dev mock. */
export interface SharedBackend {
  watch<T>(path: string, args: Record<string, unknown>, update: (value: T | undefined, error?: SharedFailure) => void): () => void;
  query<T>(path: string, args: Record<string, unknown>): Promise<T>;
  mutation<T>(path: string, args: Record<string, unknown>): Promise<T>;
  /** For co-editing (prosemirror-sync); null in the dev mock, where a shared note is edited as a local one. */
  convex: ConvexReactClient | null;
}

declare global { interface Window { __SAYZEN_SHARED_MOCK__?: SharedBackend } }

/** A failure from the server, by its code (web/convex/access.ts `fail`): the page words it (notes.share.errors). */
export type SharedFailure = { code: string; message: string };
export function sharedFailure(error: unknown): SharedFailure {
  // Convex's own error class (name "ConvexError", the server's `data` on it), told by its shape so that this file
  // doesn't need Convex loaded.
  if (error instanceof Error && error.name === "ConvexError" && "data" in error && error.data && typeof error.data === "object") {
    const data = error.data as { code?: unknown; message?: unknown };
    return { code: String(data.code ?? "server"), message: String(data.message ?? "") };
  }
  if (error && typeof error === "object" && "code" in error && "message" in error) return { code: String((error as SharedFailure).code), message: String((error as SharedFailure).message) };
  return { code: "server", message: error instanceof Error ? error.message : String(error) };
}

/** "off": signed out or not configured. "connecting": signing in to the server. "ready": `me` is known. "failed": the
 *  server refused the sign-in (Settings › Account says to sign in again). */
export type SharedState = "off" | "connecting" | "ready" | "failed";
type Connection = { state: SharedState; me: SharedPerson | null; backend: SharedBackend | null };
type Shared = Connection & { account?: AccountStatus; retryAccount?: () => void };
const SharedContext = createContext<Shared>({ state: "off", me: null, backend: null });
export const useShared = () => useContext(SharedContext);

/** The account and, while signed in, the connection to the shared notes' server, for the whole main window. */
export function SharedNotesProvider({ children }: { children: ReactNode }) {
  const { data, error, reload } = useNative<AccountStatus>("account_status", {}, ["account-changed"]);
  // After an account change a cached identity may no longer own this session.
  const account = error ? undefined : data;
  const url = account?.signed_in ? account.convex_url : null;
  const user = account?.user_id ?? null;
  const [value, setValue] = useState<Connection>({ state: "off", me: null, backend: null });

  useEffect(() => {
    if (!url || !user) { setValue({ state: "off", me: null, backend: null }); return; }
    let live = true;
    const mock = window.__SAYZEN_SHARED_MOCK__;
    if (mock) {
      setValue({ state: "connecting", me: null, backend: mock });
      mock.mutation<SharedPerson>("users:ensure", {}).then(me => live && setValue({ state: "ready", me, backend: mock }), () => live && setValue({ state: "failed", me: null, backend: mock }));
      return () => { live = false; };
    }
    let client: ConvexReactClient | null = null;
    let retry = 0, attempt = 0;
    setValue({ state: "connecting", me: null, backend: null });
    void import("./sharedConvex").then(({ createClient, convexBackend }) => {
      if (!live) return;
      const connection = client = createClient(url);
      const backend = convexBackend(connection);
      setValue({ state: "connecting", me: null, backend });
      const token = ({ forceRefreshToken }: { forceRefreshToken: boolean }) =>
        invoke<{ token: string | null }>("account_token", { force: forceRefreshToken }).then(answer => answer.token, () => null);
      const signIn = () => connection.setAuth(token, authenticated => {
        if (!live) return;
        if (!authenticated) {
          setValue({ state: "failed", me: null, backend });
          // Convex takes one missing token as final, and the engine has none for a moment after a wake with no network
          // (the refresh failed). The account is still signed in while this effect lives (signing out, or a sign-in that
          // ended, ends it), so it asks again: after 2 s, then twice as long each time, a minute at most.
          window.clearTimeout(retry);
          retry = window.setTimeout(signIn, Math.min(60_000, 2_000 * 2 ** attempt++));
          return;
        }
        attempt = 0;
        backend.mutation<SharedPerson>("users:ensure", {}).then(me => live && setValue({ state: "ready", me, backend }), () => live && setValue({ state: "failed", me: null, backend }));
      });
      signIn();
    }, () => { if (live) setValue({ state: "failed", me: null, backend: null }); });
    return () => { live = false; window.clearTimeout(retry); void client?.close(); };
  }, [url, user]);

  const shared = useMemo<Shared>(() => error
    ? { state: "off", me: null, backend: null, retryAccount: reload }
    : { ...value, account }, [value, account, error, reload]);
  // Convex's own provider is not here but around its one reader (SharedEditorView): wrapped around the children only
  // while signed in, it changed what this component returns at sign-in and sign-out, and every screen was mounted anew.
  return <SharedContext.Provider value={shared}>{children}{shared.state === "ready" && <SharedSync />}</SharedContext.Provider>;
}

/** A shared function's live result; undefined while loading, signed out or failed. */
export function useSharedQuery<T>(path: string, args: Record<string, unknown> | "skip"): { data: T | undefined; error: SharedFailure | undefined; retry: () => void } {
  const { backend, state } = useShared();
  const key = args === "skip" ? null : JSON.stringify(args);
  const [attempt, setAttempt] = useState(0);
  const [result, setResult] = useState<{ data?: T; error?: SharedFailure; path: string; key: string; backend: SharedBackend; attempt: number }>();
  useEffect(() => {
    if (!backend || state !== "ready" || key === null) { setResult(undefined); return; }
    let live = true;
    const stop = backend.watch<T>(path, JSON.parse(key), (data, error) => {
      if (live) setResult({ data, error, path, key, backend, attempt });
    });
    return () => { live = false; stop(); };
  }, [backend, state, path, key, attempt]);
  const current = state === "ready" && result?.path === path && result.key === key && result.backend === backend && result.attempt === attempt ? result : undefined;
  return { data: current?.data, error: current?.error, retry: () => setAttempt(value => value + 1) };
}

/** A local note's link to its shared note (NotesStore.swift SharedLink). */
export type SharedLink = { id: string; role: SharedRole; account: string; deployment: string; version: number; revision?: number; owner_name: string | null; owner_email: string | null; linked_at: number };

/** Whether a copy on this computer is behind its shared note: the text (version), the details such as a meeting's
 *  transcript (revision), the title or the person's role changed. */
export function copyIsBehind(copy: { title: string; shared: SharedLink }, note: Pick<SharedListItem, "version" | "revision" | "title" | "role">): boolean {
  return copy.shared.version < note.version || (copy.shared.revision ?? 0) < (note.revision ?? 0) || copy.title !== note.title || copy.shared.role !== note.role;
}
type LocalItem = { id: string; title: string; shared: SharedLink | null };

/** Keeps every shared note's copy on this computer up to date (the engine's notes_sync_shared), makes copies of notes
 *  shared with the person once they accept, and unlinks copies of notes no longer shared with them (the copy stays). */
function SharedSync() {
  const { backend, account } = useShared();
  const { data: server } = useSharedQuery<SharedListItem[] | null>("notes:list", {});
  const { data: local } = useNative<LocalItem[]>("notes_list", {}, ["notes-changed"]);
  const timers = useRef(new Map<string, number>());
  const running = useRef(new Set<string>());

  useEffect(() => () => { for (const timer of timers.current.values()) window.clearTimeout(timer); }, []);
  useEffect(() => {
    if (!backend || !account?.user_id || !server || !local) return;
    const mine = (link: SharedLink | null): link is SharedLink => !!link && link.account === account.user_id && link.deployment === account.convex_url;
    const copies = new Map(local.filter(item => mine(item.shared)).map(item => [item.shared!.id, item]));
    const sync = async (note: SharedListItem) => {
      if (running.current.has(note.id)) return;
      running.current.add(note.id);
      try {
        const content = await backend.query<SharedContent>("notes:content", { id: note.id });
        await invoke("notes_sync_shared", {
          shared_id: note.id, title: content.title, kind: content.kind, markdown: content.markdown, version: content.version, revision: content.revision ?? 0, role: note.role,
          owner_name: note.owner?.name ?? null, owner_email: note.owner?.email ?? null,
          meeting: content.meeting ? { service_name: content.meeting.serviceName, started_at: content.meeting.startedAt, duration_ms: content.meeting.durationMs, transcript: content.meeting.transcript ?? [] } : null,
        });
      } catch { /* tried again on the next change */ }
      finally { running.current.delete(note.id); }
    };
    for (const note of server) {
      const copy = copies.get(note.id);
      if (copy && !copyIsBehind({ title: copy.title, shared: copy.shared! }, note)) { window.clearTimeout(timers.current.get(note.id)); timers.current.delete(note.id); continue; }
      // A burst of typing changes the version many times a second: the copy follows a moment after it settles. A note
      // of the person's own with no copy yet was usually just shared from here: its link comes a moment later.
      window.clearTimeout(timers.current.get(note.id));
      timers.current.set(note.id, window.setTimeout(() => { timers.current.delete(note.id); void sync(note); }, copy || note.role === "owner" ? 1500 : 0));
    }
    const listed = new Set(server.map(note => note.id));
    for (const [id, item] of copies) {
      // Just shared from here: the list catches up a moment later.
      if (listed.has(id) || (item.shared!.role === "owner" && Date.now() - item.shared!.linked_at < 60_000)) continue;
      void invoke("notes_unlink_shared", { id: item.id }).catch(() => {});
    }
  }, [backend, account?.user_id, account?.convex_url, server, local]);

  // The engine's notes change (a sync, an edit): the list above reloads through notes-changed.
  useEffect(() => listen("account-changed", () => { for (const timer of timers.current.values()) window.clearTimeout(timer); timers.current.clear(); }), []);
  return null;
}
