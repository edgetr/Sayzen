import { Fragment } from "react";
import { useTranslation } from "react-i18next";

/** The dynamic tags the engine fills in when a snippet is inserted (TextRules.DynamicContext). */
export const TAGS = [
  { token: "{sz.clipboard}", key: "clipboard" },
  { token: "{sz.datetime}", key: "datetime" },
  { token: "{sz.timezone}", key: "timezone" },
] as const;

const pattern = /(\{sz\.(?:clipboard|datetime|timezone)\})/g;

/** Snippet text with each tag shown as a small accent label, or, given `previews`, as its current value. */
export function SnippetText({ text, previews }: { text: string; previews?: Record<string, string> }) {
  const { t } = useTranslation("snippets");
  return (
    <>
      {text.split(pattern).map((part, index) => {
        const tag = TAGS.find(item => item.token === part);
        if (!tag) return <Fragment key={index}>{part}</Fragment>;
        const value = previews?.[tag.token];
        return (
          <span key={index} className="mx-px rounded-[5px] bg-tint px-1.5 py-px text-accent-ink [box-decoration-break:clone]" title={t(`tags.${tag.key}.description`)}>
            {previews ? value || t("tags.empty") : t(`tags.${tag.key}.label`)}
          </span>
        );
      })}
    </>
  );
}
