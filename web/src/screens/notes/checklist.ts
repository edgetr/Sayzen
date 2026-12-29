import type { JSONContent } from "@tiptap/core";
import { MarkdownManager } from "@tiptap/markdown";
import { noteExtensions } from "./schema";

export type FollowUp = { index: number; text: string; done: boolean };
export type FollowUpTarget = { id: string; version: number; item: FollowUp };

/** Use the editor's own Markdown grammar. A task can move under a renamed heading, be
 *  nested, or have the very same words as its neighbour. Its index is good for one
 *  revision only. Count even skipped boxes so the index matches the editor's DOM. */
export function checklist(doc: JSONContent, purpose: "navigate" | "copy" = "navigate"): FollowUp[] {
  const items: FollowUp[] = [];
  let index = 0;
  function visit(node: JSONContent, quoted: boolean) {
    if (node.type === "taskItem") {
      const text = node.content?.[0]?.content?.map(part => part.text ?? " ").join("") ?? "";
      // Navigation ignores surrounding whitespace. Copy keeps the original until the
      // plain-text formatter removes just ASCII spaces and folds line breaks.
      const trimmed = text.trim();
      if (trimmed && !quoted) items.push({ index, text: purpose === "copy" ? text : trimmed, done: node.attrs?.checked === true });
      index++;
    }
    node.content?.forEach(child => visit(child, quoted || node.type === "blockquote"));
  }
  visit(doc, false);
  return items;
}

let parser: MarkdownManager | undefined;
export function meetingChecklist(body: string, purpose: "navigate" | "copy" = "navigate") {
  if (!/\[[ xX]\]/.test(body)) return [];
  parser ??= new MarkdownManager({ extensions: noteExtensions() });
  return checklist(parser.parse(body), purpose);
}

export function matchesTarget(doc: JSONContent, target: FollowUp) {
  const item = checklist(doc).find(item => item.index === target.index);
  return item?.text === target.text && item.done === target.done;
}

const fold = (text: string) => text.toLowerCase().normalize("NFD").replace(/\p{M}/gu, "");

export function followUpSearch(query: string) {
  const words = fold(query).split(/\s+/).filter(Boolean);
  return (title: string, item: FollowUp) => {
    if (!words.length) return true;
    const line = fold(title + " " + item.text);
    return words.every(word => line.includes(word));
  };
}
