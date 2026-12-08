// Plain text work behind the island's Markdown (markdown.tsx): where a link may take you, which words are file
// paths, and how much of a streaming answer is settled enough to draw. No DOM and no React, so
// `node --test dev/markdown-text.test.ts` checks it directly.

export type LinkTarget = { kind: "web"; url: string } | { kind: "path"; path: string };

let windows = false;
/**
 * On Windows, drive paths ("C:\Users\me\notes.txt", "D:/work") are files too. The overlay turns this on where Sayzen
 * runs on Windows; on the Mac they stay plain text, as before.
 */
export function acceptWindowsPaths(on: boolean) { windows = on; }
const DRIVE = /^[A-Za-z]:[\\/]/;

/**
 * Where a link may take you: a public web address (opened in the browser) or a file on this Mac (shown in Finder).
 * Anything else, a relative path, `javascript:`, `#anchor`, gets null and only its text is shown.
 */
export function linkTarget(href: string | null | undefined): LinkTarget | null {
  const value = (href ?? "").trim();
  if (!value) return null;
  if (/^https?:\/\//i.test(value)) {
    try {
      const url = new URL(value);
      return url.hostname ? { kind: "web", url: url.href } : null;
    } catch { return null; }
  }
  let path: string;
  if (/^file:\/\//i.test(value)) {
    try {
      const url = new URL(value);
      if (url.hostname && url.hostname !== "localhost") return null;
      path = decode(url.pathname);
      // file:///C:/Users/me → C:/Users/me
      if (windows && /^\/[A-Za-z]:\//.test(path)) path = path.slice(1);
    } catch { return null; }
  } else if (value.startsWith("/") || value.startsWith("~/") || (windows && DRIVE.test(value))) {
    // Markdown percent-encodes spaces and non-ASCII letters in a link's address.
    path = decode(value);
  } else return null;
  path = withoutLocation(path);
  return isPath(path, true) ? { kind: "path", path } : null;
}

const decode = (value: string) => { try { return decodeURIComponent(value); } catch { return value; } };

/** "/x/app.ts:12:3" and "/x/app.ts#L12-L20" name a line in a file; Finder only needs the file. */
export function withoutLocation(path: string): string {
  return path.replace(/#L\d+(?:C\d+)?(?:-L?\d+(?:C\d+)?)?$/, "").replace(/([^/]):\d+(?::\d+)?$/, "$1");
}

/**
 * An absolute or home path. A link's address may have one part ("/Applications"); a path found in running text
 * needs two ("/Users/me"), so "km/s" or a lone "/" never become links.
 */
export function isPath(value: string, linked = false): boolean {
  if (/\s/.test(value) && !linked) return false;
  if (windows && DRIVE.test(value)) return value.slice(3).split(/[\\/]/).filter(Boolean).length >= (linked ? 1 : 2);
  if (value.startsWith("~/")) return value.length > 2;
  if (!value.startsWith("/") || value.startsWith("//")) return false;
  const parts = value.split("/").filter(Boolean);
  return parts.length >= (linked ? 1 : 2);
}

/** What a path is called on screen: its last part, the file or folder name. The full path goes in the tooltip. */
export function pathName(path: string): string {
  const parts = withoutLocation(path).split(windows ? /[\\/]/ : "/").filter(Boolean);
  return parts.at(-1) ?? path;
}

export type Piece = { text: string } | { path: string };

// A path starts after a space, an opening bracket or quote, or at the start; it runs to the next space or
// closing bracket or quote. Trailing sentence punctuation is not part of it.
const PATH = /(^|[\s([{"'“‘«])((?:~\/|\/)[^\s<>()[\]{}"'`“”‘’«»]+)/g;
const WINDOWS_PATH = /(^|[\s([{"'“‘«])((?:~\/|\/|[A-Za-z]:[\\/])[^\s<>()[\]{}"'`“”‘’«»]+)/g;

/** Splits running text into plain text and file paths. */
export function findPaths(text: string): Piece[] {
  const pieces: Piece[] = [];
  let last = 0;
  for (const match of text.matchAll(windows ? WINDOWS_PATH : PATH)) {
    const start = match.index + match[1].length;
    const candidate = match[2].replace(/[.,:;!?…]+$/, "");
    if (!isPath(candidate)) continue;
    if (start > last) pieces.push({ text: text.slice(last, start) });
    pieces.push({ path: candidate });
    last = start + candidate.length;
  }
  if (last < text.length) pieces.push({ text: text.slice(last) });
  return pieces;
}

/**
 * The part of a streaming answer that can be drawn without flicker. The last line is held back while it could
 * still turn into something else: a lone list or heading marker ("-", "1.", "##"), a fence or rule ("```", "---",
 * which under a paragraph would briefly make it a heading), a link whose address hasn't arrived, or a path still
 * being written (its name would change with every token). An unclosed `**` or backtick is left as typed; it
 * becomes bold or code the moment it closes.
 */
export function settled(text: string): string {
  const cut = text.lastIndexOf("\n") + 1;
  const head = text.slice(0, cut), line = text.slice(cut);
  if (/^\s{0,3}(?:[-*+=_#>`~]+|\d{1,9}[.)]?)\s*$/.test(line) && line.trim()) return head.replace(/\n$/, "");
  let kept = line;
  const link = /!?\[[^\]\n]*(?:\](?:\([^)\n]*)?)?$/.exec(kept);
  if (link) kept = kept.slice(0, link.index);
  const path = (windows ? /(^|[\s([{"'“‘«])(?:~\/|\/|[A-Za-z]:[\\/])[^\s<>()[\]{}"'`“”‘’«»]*$/ : /(^|[\s([{"'“‘«])(?:~\/|\/)[^\s<>()[\]{}"'`“”‘’«»]*$/).exec(kept);
  if (path) kept = kept.slice(0, path.index + path[1].length);
  return head + kept;
}
