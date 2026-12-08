// Markdown in the island: Commands answers (streamed token by token) and what agents say when they finish.
// react-markdown builds React elements, never HTML strings: raw HTML in the text shows as text, and images show
// their description only. Links never navigate the page; a click asks native to open a web address in the
// browser or to show a file in Finder.
import { memo, useEffect, useLayoutEffect, useMemo, useRef, useState, type MouseEvent, type ReactNode } from "react";
import Markdown, { type Components } from "react-markdown";
import remarkGfm from "remark-gfm";
import { invoke, platform } from "@/lib/bridge";
import { acceptWindowsPaths, findPaths, isPath, linkTarget, pathName, settled, withoutLocation, type LinkTarget } from "./markdown-text";
import { reducedMotion, rehypeWords, settledAt, type WordClock } from "./stream";

type Node = { type: string; value?: string; url?: string; title?: string | null; children?: Node[]; data?: { hProperties?: Record<string, unknown> } };

const pathLink = (path: string, child: Node): Node =>
  ({ type: "link", url: path, title: null, children: [child], data: { hProperties: { className: ["sz-path"] } } });

/** Turns file paths into links: bare ones in the text, ones written as code, and links whose text is the path. */
function remarkPaths() {
  const walk = (node: Node) => {
    if (!node.children) return;
    if (node.type === "link") {
      // A link that spells out its own path shows just the file's name.
      const only = node.children.length === 1 ? node.children[0] : undefined;
      if (only && (only.type === "text" || only.type === "inlineCode") && only.value && isPath(withoutLocation(only.value), true) && linkTarget(node.url)?.kind === "path") {
        only.value = pathName(only.value);
        node.data = { hProperties: { className: ["sz-path"] } };
      }
      return;
    }
    if (node.type === "linkReference") return;
    node.children = node.children.flatMap((child): Node[] => {
      if (child.type === "text" && child.value) {
        return findPaths(child.value).map(piece => "path" in piece
          ? pathLink(piece.path, { type: "text", value: pathName(piece.path) })
          : { type: "text", value: piece.text });
      }
      if (child.type === "inlineCode" && child.value && isPath(child.value.trim())) {
        const path = child.value.trim();
        return [pathLink(path, { type: "inlineCode", value: pathName(path) })];
      }
      walk(child);
      return [child];
    });
  };
  return (tree: unknown) => walk(tree as Node);
}

function follow(target: LinkTarget) {
  return (event: MouseEvent) => {
    event.preventDefault();
    event.stopPropagation();
    const request = target.kind === "web" ? invoke("open_external", { url: target.url }) : invoke("reveal_in_finder", { path: target.path });
    request.catch(() => {});
  };
}

function Link({ href, className, children }: { href?: string; className?: string; children?: ReactNode }) {
  const target = linkTarget(href);
  // Somewhere Sayzen can't safely take you: the words alone, without the address.
  if (!target) return <span>{children}</span>;
  // No href: the page itself can never follow it.
  return (
    <a role="link" className={["sz-link", className].filter(Boolean).join(" ")} title={target.kind === "web" ? target.url : target.path} onClick={follow(target)}>
      {children}
    </a>
  );
}

const heading = ({ children }: { children?: ReactNode }) => <p className="sz-h">{children}</p>;
const components: Components = {
  a: ({ href, className, children }) => <Link href={href} className={className}>{children}</Link>,
  img: ({ alt }) => (alt ? <span>{alt}</span> : null),
  h1: heading, h2: heading, h3: heading, h4: heading, h5: heading, h6: heading,
  table: ({ children }) => <div className="sz-table"><table>{children}</table></div>,
  // Task lists: a finished item gets a tick, an open one nothing.
  input: ({ checked }) => (checked ? <span className="sz-check">✓</span> : null),
};
const plugins = [remarkGfm, remarkPaths];
// Addresses are never written into the page (Link reads them to decide), so they pass through untouched.
const keep = (url: string) => url;

/**
 * `text` as Markdown. While `streaming`, a last line that could still become something else is held back
 * (settled()), so the answer grows without markers flashing or links showing their addresses. With a `clock` its
 * words are let out one by one (stream.tsx).
 * Memoized: the island renders on every snapshot (voice levels, timers), and the same text is not parsed again.
 */
export const Rich = memo(function Rich({ text, streaming, className, clock }: {
  text: string; streaming?: boolean; className?: string; clock?: WordClock;
}) {
  // Read here rather than at load: WebView2's bridge may arrive after this module.
  acceptWindowsPaths(platform() === "windows");
  const reduced = reducedMotion();
  const rehype = useMemo(() => (clock ? [rehypeWords(clock, reduced)] : []), [clock, reduced]);
  // A word is marked as moving by the pass that finds it on its way. With no further text nothing would render this
  // again, so one more pass runs once the last word has settled and puts every word back in the line.
  const [, settle] = useState(0);
  useEffect(() => {
    if (!clock || reduced) return;
    const wait = settledAt(clock) - performance.now();
    if (wait <= 0) return;
    const timer = setTimeout(() => settle(count => count + 1), wait + 20);
    return () => clearTimeout(timer);
  });
  return (
    <div className={`sz-md${className ? ` ${className}` : ""}`}>
      <Markdown remarkPlugins={plugins} rehypePlugins={rehype} components={components} urlTransform={keep}>{streaming ? settled(text) : text}</Markdown>
    </div>
  );
});

/** A Markdown body that scrolls past `max` and fades at the bottom while there is more below. */
export function RichBody({ text, className }: { text: string; className?: string }) {
  const box = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const element = box.current;
    if (!element) return;
    const update = () => element.classList.toggle("more", element.scrollTop + element.clientHeight < element.scrollHeight - 2);
    update();
    const observer = new ResizeObserver(update);
    observer.observe(element);
    element.addEventListener("scroll", update, { passive: true });
    return () => { observer.disconnect(); element.removeEventListener("scroll", update); };
  }, [text]);
  return <div ref={box} className={`sz-scroll${className ? ` ${className}` : ""}`}><Rich text={text} /></div>;
}
