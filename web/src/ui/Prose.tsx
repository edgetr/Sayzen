import { memo } from "react";
import Markdown, { type Components } from "react-markdown";
import remarkGfm from "remark-gfm";
import { invoke } from "@/lib/bridge";
import { cx } from "./cx";

// Markdown in answers, set in the app's type. Lists use a dash, never a dot.
const prose = "text-[14px] leading-relaxed text-ink [&_a]:underline [&_blockquote]:pl-5 [&_blockquote]:text-ink-2 [&_code]:rounded-[5px] [&_code]:bg-kbd [&_code]:px-1 [&_code]:font-mono [&_code]:text-[13px] [&_h1]:mt-4 [&_h1]:font-semibold [&_h2]:mt-4 [&_h2]:font-semibold [&_h3]:mt-3 [&_h3]:font-semibold [&_li]:my-1 [&_ol]:my-2 [&_ol]:list-decimal [&_ol]:pl-5 [&_p]:my-2 [&_p:first-child]:mt-0 [&_p:last-child]:mb-0 [&_pre]:my-3 [&_pre]:overflow-x-auto [&_pre]:rounded-[8px] [&_pre]:bg-kbd [&_pre]:p-3 [&_pre_code]:bg-transparent [&_pre_code]:p-0 [&_table]:my-3 [&_td]:border-b [&_td]:border-line [&_td]:py-1.5 [&_td]:pr-4 [&_th]:border-b [&_th]:border-line-strong [&_th]:py-1.5 [&_th]:pr-4 [&_th]:text-left [&_ul]:my-2 [&_ul]:list-['–__'] [&_ul]:pl-5";

const plugins = [remarkGfm];
const components: Components = {
  a: ({ children, href }) => <a href={href} onClick={event => { event.preventDefault(); if (href) invoke("open_external", { url: href }).catch(() => {}); }}>{children}</a>,
};

/** An answer's Markdown. Links open in the browser through native; the page itself never navigates.
 *  Memoized: a conversation renders on every streamed piece and every key typed under it, and only the answer that
 *  changed is parsed again. */
export const Prose = memo(function Prose({ text, className }: { text: string; className?: string }) {
  return (
    <div className={cx(prose, className)} data-selectable>
      <Markdown remarkPlugins={plugins} components={components}>{text}</Markdown>
    </div>
  );
});
