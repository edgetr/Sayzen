import { TextSelection } from "@tiptap/pm/state";
import type { EditorView } from "@tiptap/pm/view";

/** Copy only. Leave all other selections to ProseMirror, including partial rows
 *  (their serialized HTML can look exactly like a complete checklist). */
export function copyTasks(view: EditorView, event: ClipboardEvent): boolean {
  const data = event.clipboardData;
  const selection = view.state.selection;
  if (!data || data.types.length || !event.cancelable || event.defaultPrevented || !view.hasFocus() || view.composing ||
      !(selection instanceof TextSelection) || selection.empty || selection.ranges.length !== 1) return false;
  const { $from, $to } = selection;
  // Exactly doc > taskList > taskItem > paragraph, from the first through last character.
  if ($from.depth !== 3 || $to.depth !== 3 || $from.node(1).type.name !== "taskList" ||
      $from.start(1) !== $to.start(1) || $from.parentOffset !== 0 || $to.parentOffset !== $to.parent.content.size) return false;
  const start = $from.index(1), count = $to.index(1) - start + 1;
  if (count < 1 || count > 100) return false;

  const native = view.dom.ownerDocument.getSelection();
  if (!native || native.rangeCount !== 1) return false;
  const range = native.getRangeAt(0);
  if (!view.dom.contains(range.startContainer) || !view.dom.contains(range.endContainer) ||
      view.posAtDOM(range.startContainer, range.startOffset) !== selection.from ||
      view.posAtDOM(range.endContainer, range.endOffset) !== selection.to) return false;

  const labels: string[] = [];
  const separator = "\n\n\n\n";
  let length = (count - 1) * separator.length;
  for (let i = start; i < start + count; i++) {
    const item = $from.node(1).child(i), paragraph = item.firstChild;
    if (item.type.name !== "taskItem" || item.attrs.checked !== false || item.childCount !== 1 ||
        paragraph?.type.name !== "paragraph" || paragraph.childCount !== 1) return false;
    const node = paragraph.firstChild;
    if (!node?.isText || node.marks.length || !node.text) return false;
    length += node.text.length;
    if (length > 32_768 || !node.text.trim() || /[\x00-\x1f\x7f-\x9f\u2028\u2029\ud800-\udfff]/u.test(node.text)) return false;
    labels.push(node.text);
  }

  // The installed Tiptap serializer separates these sibling task labels with four LFs.
  // If it ever emits something else, keep ordinary Copy without the class.
  const { dom, text } = view.serializeForClipboard(selection.content());
  const first = dom.firstElementChild;
  if (first?.localName !== (count === 1 ? "p" : "ul") || dom.childNodes.length !== 1 ||
      text !== labels.join(separator) || new TextEncoder().encode(text).length > 32_768) return false;
  first.classList.add(`sz-open-tasks-v1-${count}`);
  data.setData("text/html", dom.innerHTML);
  data.setData("text/plain", text);
  event.preventDefault();
  return true;
}
