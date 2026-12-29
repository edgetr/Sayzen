import { EditorContent, useEditor, type Editor } from "@tiptap/react";
import type { AnyExtension, Content } from "@tiptap/core";
import type { EditorView } from "@tiptap/pm/view";
import { Placeholder } from "@tiptap/extensions";
import { Markdown } from "@tiptap/markdown";
import { createContext, useContext, useEffect, useMemo, useRef, useState } from "react";
import { invoke } from "@/lib/bridge";
import { cx } from "@/ui";
import { matchesTarget, type FollowUp } from "./checklist";
import { copyTasks } from "./copyTasks";
import { noteExtensions } from "./schema";
import { losesContent, replaceDocument } from "./sharedText";
import "./editor.css";

/** Text Sayzen (or Undo) put in the note: shown in place of what the editor has, without counting as the person's edit. */
export type Replacement = { markdown: string; at: number };

/** What every note editor shares: its nodes and marks, the element's attributes (`label` names it for assistive
 *  technology), and links that open only with ⌘ held, in the browser. Each is built once and kept: Tiptap compares
 *  them by identity on every render and sets its options again whenever one is new, which was every keystroke. */
function useEditorSetup(placeholder: string, label: string, { sync, canCopyTasks }: {
  sync?: AnyExtension; canCopyTasks?: () => boolean;
}) {
  const eligible = useRef(canCopyTasks);
  eligible.current = canCopyTasks;
  const extensions = useMemo(() => [...noteExtensions(), Placeholder.configure({ placeholder }), Markdown, ...(sync ? [sync] : [])], [placeholder, sync]);
  const editorProps = useMemo(() => ({
    attributes: { class: "sz-note-editor", spellcheck: "true", "aria-multiline": "true", "aria-label": label, role: "textbox", "data-note-body": "" },
    handleDOMEvents: {
      copy: (view: EditorView, event: ClipboardEvent) => !!eligible.current?.() && copyTasks(view, event),
      // The page never navigates: a link opens in the browser through native, with ⌘ held.
      click: (_view: unknown, event: MouseEvent) => {
        const link = (event.target as HTMLElement | null)?.closest("a");
        const href = link?.getAttribute("href");
        if (!link || !href) return false;
        event.preventDefault();
        if (event.metaKey) invoke("open_external", { url: href }).catch(() => {});
        return true;
      },
    },
  }), [label]);
  return { extensions, editorProps, immediatelyRender: true };
}

// Shared editors can mount later, after sync has loaded the document. Hand the
// request to the editor that actually mounted, once its Markdown check has run.
export const FocusFollowUp = createContext<{
  item: FollowUp;
  current: () => boolean;
  finish: (reason?: "follow.source" | "follow.changed") => void;
} | null>(null);

function useFollowUpFocus(editor: Editor | null, source = false) {
  const request = useContext(FocusFollowUp);
  useEffect(() => {
    if (!request || !editor) return;
    // Never toggle from a snapshot. Check the revision and the live editor, which
    // can be ahead of the saved note during typing or a shared edit.
    const focus = () => {
      if (source) return request.finish("follow.source");
      const { item } = request;
      const box = request.current() && matchesTarget(editor.getJSON(), item)
        && editor.view.dom.querySelectorAll<HTMLInputElement>('li[data-checked] > label > input')[item.index];
      if (!box || box.checked !== item.done) return request.finish("follow.changed");
      box.focus({ preventScroll: true });
      const rect = box.getBoundingClientRect();
      if (rect.top < 60 || rect.bottom > window.innerHeight - 120) box.scrollIntoView({ block: "center" });
      request.finish();
    };
    // onCreate may switch to plain text. Allow that render before looking for a box.
    let timer: number;
    const ready = () => { timer = window.setTimeout(focus, 0); };
    if (editor.isInitialized) focus();
    else editor.on("create", ready);
    return () => { editor.off("create", ready); window.clearTimeout(timer); };
  }, [editor, request, source]);
}

function EditorSurface({ editor, className }: { editor: Editor | null; className?: string }) {
  return <EditorContent editor={editor} className={cx("min-h-[240px] cursor-text", className)} onClick={event => { if (event.target === event.currentTarget) editor?.commands.focus("end"); }} />;
}

/** The note's text as a Markdown editor. Markdown typed turns into what it means as it is typed ("# " a heading,
 *  "- " a list, "[ ] " a checklist, "```" code), the usual shortcuts work (⌘B, ⌘I, ⌘E for code), and the text goes
 *  in and out as Markdown. Tiptap is ProseMirror underneath, which is what shared notes sync. A link opens with ⌘-click. */
export function NoteEditor({ canCopyTasks, markdown, replacement, placeholder, label, sourceNotice, onChange, className, editable = true }: {
  canCopyTasks?: () => boolean;
  markdown: string; replacement: Replacement | null; placeholder: string; label: string; sourceNotice: string; onChange: (markdown: string) => void; className?: string;
  /** False for a shared note that can't sync now (signed out, or another account). */
  editable?: boolean;
}) {
  const changed = useRef(onChange);
  changed.current = onChange;
  // Markdown the editor can't write back whole (`losesContent`: a word, or a picture's or link's address) is edited as
  // text instead, so nothing the person can't see is ever lost.
  const [source, setSource] = useState<string | null>(null);
  // Do not mark the previous selection between a refresh and its document replacement.
  const applied = useRef(replacement);
  const setup = useEditorSetup(placeholder, label, {
    canCopyTasks: () => applied.current === replacement && !!canCopyTasks?.(),
  });
  const editor = useEditor({
    ...setup,
    injectCSS: false, // editor.css has it
    editable,
    content: markdown,
    contentType: "markdown",
    onUpdate: ({ editor }) => changed.current(editor.getMarkdown()),
    onCreate: ({ editor }) => { if (losesContent(markdown, editor.getMarkdown())) setSource(markdown); },
  });
  useEffect(() => { editor?.setEditable(editable, false); }, [editor, editable]);

  // What Sayzen wrote replaces the text without becoming an edit of the person's (no save goes back).
  useEffect(() => {
    if (!editor || !replacement) return;
    applied.current = replacement;
    if (source !== null) { setSource(replacement.markdown); return; }
    if (editor.getMarkdown() === replacement.markdown) return;
    const { from } = editor.state.selection;
    editor.commands.setContent(replacement.markdown, { contentType: "markdown", emitUpdate: false });
    editor.commands.setTextSelection(Math.min(from, editor.state.doc.content.size));
    if (losesContent(replacement.markdown, editor.getMarkdown())) setSource(replacement.markdown);
  }, [editor, replacement]); // eslint-disable-line react-hooks/exhaustive-deps

  useFollowUpFocus(editor, source !== null);
  if (source !== null) {
    return (
      <div className={cx("flex flex-col gap-3", className)}>
        <p className="text-[13px] text-muted">{sourceNotice}</p>
        <textarea
          value={source}
          readOnly={!editable}
          spellCheck
          aria-label={label}
          data-note-body
          onChange={event => { setSource(event.target.value); changed.current(event.target.value); }}
          className="field-sizing-content min-h-[240px] w-full resize-none bg-transparent font-mono text-[14px] leading-[1.6] text-ink rounded-[5px]"
        />
      </div>
    );
  }
  return <EditorSurface editor={editor} className={className} />;
}

/** A shared note's editor: the same editor with the sync extension (prosemirror-sync), which sends each change to the
 *  shared notes' server and takes in everyone else's. Its text still reaches `onChange` as Markdown, for the copy on
 *  this computer. A shared note is ProseMirror on the server already, so it is never edited as Markdown text. */
export function SyncedEditor({ sync, content, placeholder, label, onChange, className, editable, carry, onCarried, onDiverged }: {
  sync: AnyExtension; content: Content; placeholder: string; label: string; onChange: (markdown: string) => void; className?: string; editable: boolean;
  /** The person's text from just before the note was shared: what they typed on the way goes into the shared text as
   *  the smallest change, as their own typing. If it would remove anything someone else wrote meanwhile, it isn't
   *  applied and goes to `onDiverged` instead, to be kept as a note of its own. */
  carry?: string | null; onCarried?: () => void; onDiverged?: (markdown: string) => void;
}) {
  const changed = useRef(onChange);
  changed.current = onChange;
  const setup = useEditorSetup(placeholder, label, { sync });
  const editor = useEditor({
    ...setup,
    injectCSS: false, // editor.css has it
    editable,
    content,
    onUpdate: ({ editor }) => changed.current(editor.getMarkdown()),
  });
  useEffect(() => { editor?.setEditable(editable, false); }, [editor, editable]);
  useEffect(() => {
    if (!editor || carry == null) return;
    onCarried?.();
    const shared = editor.getMarkdown();
    if (shared === carry || !editable) return;
    if (losesContent(shared, carry)) { onDiverged?.(carry); return; }
    const json = editor.markdown?.parse(carry);
    if (!json) return;
    const next = json.content?.length ? editor.schema.nodeFromJSON({ type: "doc", content: json.content }) : editor.schema.topNodeType.createAndFill();
    if (!next) return;
    const tr = editor.state.tr;
    if (replaceDocument(tr, next)) editor.view.dispatch(tr);
  }, [editor, carry]); // eslint-disable-line react-hooks/exhaustive-deps
  useFollowUpFocus(editor);
  return <EditorSurface editor={editor} className={className} />;
}
