import { TaskItem, TaskList } from "@tiptap/extension-list";
import { Table, TableCell, TableHeader, TableRow } from "@tiptap/extension-table";
import StarterKit from "@tiptap/starter-kit";

/** What a note can hold: the editor's nodes and marks. The Notes editor and the shared notes' server (web/convex, which
 *  turns a shared note into Markdown and back) build the same ProseMirror schema from this list, so a note written in
 *  one is read the same way by the other. Nothing here touches the page (no DOM), so the server can run it. */
export function noteExtensions() {
  return [
    StarterKit.configure({
      heading: { levels: [1, 2, 3] },
      // Markdown has no underline.
      underline: false,
      link: { openOnClick: false, autolink: true, linkOnPaste: true, HTMLAttributes: { target: null, rel: null } },
    }),
    TaskList,
    TaskItem.configure({ nested: true }),
    Table.configure({ resizable: false }), TableRow, TableHeader, TableCell,
  ];
}
