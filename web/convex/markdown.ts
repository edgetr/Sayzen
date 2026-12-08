import { getSchema, type JSONContent } from "@tiptap/core";
import { MarkdownManager } from "@tiptap/markdown";
import { Node } from "@tiptap/pm/model";
import { Transform } from "@tiptap/pm/transform";
import { noteExtensions } from "../src/screens/notes/schema";
import { appendDocument, losesContent, replaceDocument } from "../src/screens/notes/sharedText";

/** The Notes editor's own schema and Markdown converter (web/src/screens/notes/schema.ts), so a shared note reads and
 *  writes here exactly as it does in the editor. */
const extensions = noteExtensions();
export const schema = getSchema(extensions);
const manager = new MarkdownManager({ extensions });

/** A ProseMirror document from Markdown (an empty text is one empty paragraph, as in the editor); throws on what the
 *  schema can't hold. */
export function parseMarkdown(markdown: string): Node {
  const json = manager.parse(markdown) as JSONContent;
  const content = (json.type === "doc" ? json.content : json.content) ?? [];
  if (content.length === 0) return schema.topNodeType.createAndFill()!;
  const doc = Node.fromJSON(schema, { type: "doc", content });
  doc.check();
  return doc;
}

export function toMarkdown(doc: Node): string {
  return manager.serialize(doc.toJSON());
}

/** Whether this Markdown would lose something as a shared note: a word, or a picture's or link's address the editor
 *  can't hold (a picture). Such a note is refused rather than shared without it. */
export function losesInSharing(markdown: string, doc: Node): boolean {
  return losesContent(markdown, toMarkdown(doc));
}

/** The smallest replacement that turns `doc` into `next`, so collaborators' cursors outside the change stay where they
 *  are. Null when nothing changes. */
export function replaceTransform(doc: Node, next: Node): Transform | null {
  const tr = new Transform(doc);
  return replaceDocument(tr, next) ? tr : null;
}

/** `addition` after the end of `doc` as it is now, so nothing anyone wrote meanwhile is touched. */
export function appendTransform(doc: Node, addition: Node): Transform | null {
  if (addition.content.size === 0) return null;
  const tr = new Transform(doc);
  appendDocument(tr, addition);
  return tr;
}
