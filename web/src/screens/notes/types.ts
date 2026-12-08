// Shapes from NotesStore.swift and WebCoordinator+Notes.swift (docs/NOTES.md).
import type { ChatStep } from "../home/types";
import type { SharedLink } from "@/lib/shared";

export type NoteKind = "note" | "meeting" | "sayzen";

/** notes_list: newest first. Times are ms since 1970. */
export type NoteItem = { id: string; title: string; kind: NoteKind; updated_at: number; created_at: number; preview: string; shared: SharedLink | null };

/** A turn of a note's chat. The one being answered comes last, `pending`, with its steps. */
export type NoteTurn = { said: string; reply: string; edited?: boolean; failed?: boolean; at?: number; pending?: boolean; steps?: ChatStep[] };

/** A task thread the note's chat started (AssistantTasks.Item). */
export type NoteTask = { id: string; number: number; title: string; status: "queued" | "running" | "waiting" | "delegated" | "completed" | "failed" | "stopped"; reply: string };

/** The note's chat: notes_get carries it with the note, and notes-chat-changed sends it again as it changes. */
export type NoteThread = {
  id: string;
  chat: NoteTurn[];
  thinking: boolean;
  error: string | null;
  tasks: NoteTask[];
  can_undo: boolean;
  has_key: boolean;
  approval_waiting: boolean;
};

/** notes_get: the note, with its chat. `meeting` is a meeting's details; `shared` the shared note this is a copy of. */
export type Note = NoteItem & NoteThread & {
  body: string; meeting: Record<string, unknown> | null;
  /** An annotation saved here: its frames count and length (Annotation.tsx); absent on other notes. */
  annotation?: Record<string, unknown> | null;
  /** Who shared it, kept on a copy of someone else's note once sharing ends; null on the person's own notes. A
   *  Windows engine that doesn't send it yet leaves it absent. */
  shared_by?: { name?: string | null; email?: string | null } | null;
};

/** notes-changed: who changed which note ("person" from this window, "sayzen" from a tool, "shared" the shared text
 *  reaching this copy, Sayzen's edits to a shared note included, "sharing" the note linked to a shared note or
 *  unlinked). No id: several. */

/** One turn of a meeting's transcript: "you" (the microphone) or "them" (the call), seconds from the start. */
export type MeetingTurn = { speaker: "you" | "them"; start: number; end: number; text: string };
/** A meeting note's `meeting` field as the Notes screen shows it (Meeting.tsx reads it defensively). */
export type MeetingInfo = {
  serviceName: string; startedAt?: number; endedAt?: number; durationMs?: number; attendees: string[];
  transcript: MeetingTurn[]; audioKept: boolean;
};

export type NotesChanged = { id: string | null; source: "person" | "sayzen" | "shared" | "sharing" };

export const isActiveTask = (task: NoteTask) => ["queued", "running", "waiting", "delegated"].includes(task.status);
