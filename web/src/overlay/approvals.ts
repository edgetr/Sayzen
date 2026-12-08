// What an approval in the island shows, and when a key may answer it. No React here, so it is tested on its own
// (approvals.test.ts).

/** How long an approval is on screen before Return answers it (the engine waits as long: IslandConfirmation.swift). */
export const READING_MS = 600;

/**
 * Return answers an approval only when the engine named the card it is for (`island-confirm {requestId}`), that card
 * is the one on screen and takes keys (the held-key question's own), and it has been there for READING_MS. A key
 * meant for a card that has just replaced it, or for one that came up a moment ago, does nothing.
 */
export function returnAnswers(shown: { requestId: string; since: number } | null, key: { requestId?: unknown } | null | undefined, now: number) {
  return !!shown && typeof key?.requestId === "string" && key.requestId === shown.requestId && now - shown.since >= READING_MS;
}

/** A run of this many empty lines or more is counted instead of drawn. */
const EMPTY_RUN = 3;
export type Line = string | { empty: number };
export type Part = { text: string } | { hidden: string };

/**
 * The lines of a value as an approval shows it: every line, except that a run of empty lines (nothing, or only spaces
 * and tabs; EMPTY_RUN or more) is one counted line, so text can't hide below a screenful of nothing.
 */
export function shownLines(value: string): Line[] {
  const lines = value.split("\n"), shown: Line[] = [];
  for (let index = 0; index < lines.length;) {
    let end = index;
    while (end < lines.length && /^[\t\p{Zs}]*$/u.test(lines[end])) end++;
    if (end - index >= EMPTY_RUN) { shown.push({ empty: end - index }); index = end; }
    else shown.push(lines[index++]);
  }
  return shown;
}

/** Characters that draw nothing or change the order text is drawn in: controls (tab aside), format characters
    (bidi controls, zero-width spaces and joiners), line and paragraph separators, and the fillers that look empty. */
const HIDDEN = /[\p{Cc}\p{Cf}\p{Zl}\p{Zp}\u034F\u115F\u1160\u3164\uFFA0]/u;

/** One line split into its text and its hidden characters, each of those named by its code point ("U+202E"). */
export function lineParts(line: string): Part[] {
  const parts: Part[] = [];
  let text = "";
  for (const character of line) {
    if (character !== "\t" && HIDDEN.test(character)) {
      if (text) { parts.push({ text }); text = ""; }
      parts.push({ hidden: `U+${character.codePointAt(0)!.toString(16).toUpperCase().padStart(4, "0")}` });
    } else text += character;
  }
  if (text) parts.push({ text });
  return parts;
}

/** A one-line summary of a value (a call's line) as plain text, its hidden characters named ("[U+202E]"). */
export function namedHidden(line: string): string {
  return lineParts(line).map(part => ("text" in part ? part.text : `[${part.hidden}]`)).join("");
}
