// The streamed answer, let out word by word. Each update re-renders the whole Markdown (markdown.tsx), so this
// rehype step splits its text into words and gives every word the moment it is let out: never before it arrived,
// never closer than 45 ms to the word before it. A word still on its way gets an animation delay from that moment
// (negative once it has begun), so a re-render or a remount carries on where it was instead of starting again.
import type { Element, ElementContent, Root, Text } from "hast";

/** When each word of a turn's answer is let out (performance.now() milliseconds). Kept per turn by the island. */
export type WordClock = { at: number[] };

const GAP_MS = 45;
/** How long a word takes to rise in (overlay.css .sz-w.fresh). */
export const WORD_MS = 280;
/** A large burst (an answer arriving all at once) is let out faster, so it never trails by more than this. */
const BACKLOG_MS = 1200;

export const reducedMotion = () => matchMedia("(prefers-reduced-motion: reduce)").matches;

/** When the last word has settled; 0 before any word. */
export function settledAt(clock: WordClock) {
  return clock.at.length ? clock.at[clock.at.length - 1] + WORD_MS : 0;
}

type Parent = Root | Element;

/** Text nodes in reading order. Code blocks are left whole: they appear with the words around them. */
function texts(node: Parent, found: Array<{ parent: Parent; node: Text }> = []) {
  for (const child of node.children) {
    if (child.type === "text") found.push({ parent: node, node: child });
    else if (child.type === "element" && child.tagName !== "pre") texts(child, found);
  }
  return found;
}

/** The rehype step (markdown.tsx adds it while a clock is given). */
export function rehypeWords(clock: WordClock, reduced: boolean) {
  return () => (tree: Root) => {
    const now = performance.now();
    const found = texts(tree);
    const total = found.reduce((sum, { node }) => sum + node.value.split(/\s+/).filter(Boolean).length, 0);
    const fresh = total - clock.at.length;
    const tail = Math.max(0, (clock.at[clock.at.length - 1] ?? 0) - now);
    const gap = fresh > 0 ? Math.min(GAP_MS, Math.max(4, (BACKLOG_MS - tail) / fresh)) : GAP_MS;
    let index = 0;
    for (const { parent, node } of found) {
      const parts: ElementContent[] = node.value.split(/(\s+)/).filter(Boolean).map(part => {
        if (/^\s/.test(part)) return { type: "text", value: part } satisfies Text;
        const i = index++;
        if (clock.at[i] === undefined) clock.at[i] = reduced ? now : Math.max(now, (clock.at[i - 1] ?? 0) + gap);
        const age = now - clock.at[i];
        const moving = !reduced && age < WORD_MS;
        return { type: "element", tagName: "span", properties: moving ? { className: ["sz-w", "fresh"], style: `animation-delay: ${Math.round(-age)}ms` } : { className: ["sz-w"] },
          children: [{ type: "text", value: part }] } satisfies Element;
      });
      const at = parent.children.indexOf(node);
      (parent.children as ElementContent[]).splice(at, 1, ...parts);
    }
  };
}
