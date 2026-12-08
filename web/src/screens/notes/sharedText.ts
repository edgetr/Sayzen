import type { Node } from "@tiptap/pm/model";
import { Transform } from "@tiptap/pm/transform";

// A note's text as ProseMirror and Markdown, shared by the Notes editor (Editor.tsx, Share.tsx) and the shared notes'
// server (web/convex/markdown.ts). Nothing here touches the page (no DOM), so the server can run it.

const words = (text: string) => text.toLowerCase().match(/[\p{L}\p{N}]+/gu) ?? [];

/** The addresses in Markdown: link and picture targets and bare web or mail addresses, without trailing punctuation. */
function addresses(text: string): string[] {
  const found = text.match(/(?:https?:\/\/|mailto:|ftp:\/\/|www\.)[^\s<>()[\]"'`\\]+/gi) ?? [];
  return found.map(address => {
    const trimmed = address.replace(/[.,;:!?*_~]+$/, "");
    try { return decodeURI(trimmed); } catch { return trimmed; }
  });
}

/** Whether every item of `original` is still in `kept`, as many times. */
function keepsAll(original: string[], kept: string[]): boolean {
  const counts = new Map<string, number>();
  for (const item of kept) counts.set(item, (counts.get(item) ?? 0) + 1);
  for (const item of original) {
    const left = counts.get(item) ?? 0;
    if (left === 0) return false;
    counts.set(item, left - 1);
  }
  return true;
}

/** Whether writing a note back as Markdown (`roundTrip`) would lose something of `original`: a word, or an address (a
 *  picture's or a link's) the editor can't hold. The local editor then edits the note as Markdown text instead, and a
 *  shared note refuses it, so nothing the person can't see is ever dropped. */
export function losesContent(original: string, roundTrip: string): boolean {
  return !keepsAll(words(original), words(roundTrip)) || !keepsAll(addresses(original), addresses(roundTrip));
}

/** Changes `tr`'s document into `next` with the smallest replacement, so collaborators' cursors and edits outside the
 *  change stay where they are. False when nothing changes. */
export function replaceDocument(tr: Transform, next: Node): boolean {
  const doc = tr.doc;
  const start = doc.content.findDiffStart(next.content);
  if (start === null) return false;
  const end = doc.content.findDiffEnd(next.content);
  if (end) {
    let { a: endA, b: endB } = end;
    const overlap = start - Math.min(endA, endB);
    if (overlap > 0) { endA += overlap; endB += overlap; }
    // Tried on a scratch transform first: a replacement that doesn't land exactly on `next` falls back to the whole.
    const scratch = new Transform(doc);
    try {
      scratch.replace(start, endA, next.slice(start, endB));
      if (scratch.doc.eq(next)) { for (const step of scratch.steps) tr.step(step); return true; }
    } catch { /* the whole text below */ }
  }
  tr.replaceWith(0, doc.content.size, next.content);
  return true;
}

/** Adds `addition` after the end of `tr`'s document; into an empty one, in its place. */
export function appendDocument(tr: Transform, addition: Node): void {
  const doc = tr.doc;
  const empty = doc.childCount === 1 && doc.firstChild!.isTextblock && doc.firstChild!.content.size === 0;
  if (empty) tr.replaceWith(0, doc.content.size, addition.content);
  else tr.insert(doc.content.size, addition.content);
}
