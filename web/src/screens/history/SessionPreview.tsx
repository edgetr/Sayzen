import { useTranslation } from "react-i18next";
import { firstLine, type Session } from "./model";

/** History searches the whole conversation. Show the words that earned the match, including
 *  later questions and replies, with enough leading context to fit the hit in a palette row. */
export function SessionPreview({ item, query }: { item: Session; query: string }) {
  const { t } = useTranslation("history");
  if (query) {
    const literal = new RegExp(query.replace(/[.*+?^${}()|[\]\\]/g, "\\$&"), "iu");
    for (const entry of item.entries) {
      if (entry.role === "tool") continue;
      const match = literal.exec(entry.content);
      if (!match) continue;
      const before = entry.content.slice(0, match.index);
      const after = entry.content.slice(match.index + match[0].length);
      const lead = before.length > 32 ? "…" + before.slice(-32).replace(/^\S*\s/u, "") : before;
      return <>{lead}<mark className="rounded bg-accent/15 font-medium text-inherit">{match[0]}</mark>{after}</>;
    }
  }
  return firstLine(item) || t("empty_session");
}
