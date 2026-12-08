import { useTranslation } from "react-i18next";
import { cx } from "@/ui";

/** What a rule does to dictated text: no AI cleanup ("raw"), or AI cleanup in one of three styles. */
export type Look = "raw" | "formal" | "casual" | "lowercase";
export const looks: Look[] = ["raw", "formal", "casual", "lowercase"];

export function lookOf(rule: { mode: "raw" | "ai"; style: string }): Look {
  return rule.mode === "raw" ? "raw" : (looks.includes(rule.style as Look) ? rule.style as Look : "formal");
}

/** The engine stores a look as mode and style; "raw" keeps the previous style for when AI comes back on. */
export function fromLook<S extends string>(look: Look, previousStyle: S) {
  return look === "raw" ? { mode: "raw" as const, style: previousStyle } : { mode: "ai" as const, style: look };
}

/** Four tiles, each showing the same sentence in that style. */
export function StylePicker({ value, onChange, name, compact }: { value: Look; onChange: (look: Look) => void; name: string; compact?: boolean }) {
  const { t } = useTranslation("formatting");
  return (
    <div role="radiogroup" aria-label={t("style")} className={cx("grid gap-3", compact ? "grid-cols-2" : "grid-cols-4")}>
      {looks.map(look => {
        const selected = look === value;
        return (
          <label
            key={look}
            className={cx(
              "flex cursor-default flex-col gap-1.5 rounded-[10px] border p-3.5 transition-colors duration-150 has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-offset-2 has-[:focus-visible]:outline-focus",
              selected ? "border-accent bg-tint shadow-[0_0_0_1px_var(--color-accent)]" : "border-line bg-raised hover:border-line-strong hover:bg-tint",
            )}
          >
            <input type="radio" name={name} value={look} checked={selected} onChange={() => onChange(look)} className="sr-only" />
            <span className={cx("sz-label", selected && "!text-ink")}>{t(`looks.${look}.label`)}</span>
            <span className={cx("text-[14px] leading-snug", selected ? "text-ink" : "text-ink-2")}>{t(`looks.${look}.sample`)}</span>
          </label>
        );
      })}
    </div>
  );
}
