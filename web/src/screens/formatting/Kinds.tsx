import { RiGlobalLine } from "@remixicon/react";
import { useState } from "react";
import { useTranslation } from "react-i18next";
import { cx } from "@/ui";
import { kinds, type Kind } from "./model";

/** "What it is": one button per kind, then "Something else" (null). Nothing is picked while `value` is undefined. */
export function KindPicker({ value, onChange, labelledBy }: { value: Kind | null | undefined; onChange: (kind: Kind | null) => void; labelledBy?: string }) {
  const { t } = useTranslation("formatting");
  const options: (Kind | null)[] = [...kinds, null];
  return (
    <div role="radiogroup" aria-labelledby={labelledBy} className="flex flex-wrap gap-2">
      {options.map(kind => {
        const selected = value !== undefined && kind === value;
        return (
          <button
            key={kind ?? "other"}
            type="button"
            role="radio"
            aria-checked={selected}
            onClick={() => onChange(kind)}
            className={cx(
              "h-8 rounded-[8px] border px-3 text-[13px] font-medium transition-colors duration-150",
              selected ? "border-accent bg-tint text-ink shadow-[0_0_0_1px_var(--color-accent)]" : "border-line-strong bg-raised text-ink-2 hover:bg-tint hover:text-ink",
            )}
          >
            {t(`kinds.${kind ?? "other"}.label`)}
          </button>
        );
      })}
    </div>
  );
}

/** The app's own icon, read natively from the installed app; a lettered tile until it loads or when there is none. */
/** An app's icon, or its first letter on a tinted tile. `letter={false}` shows nothing instead, where the name is
 *  written beside it anyway and a small tile would read as a dot. */
export function AppIcon({ src, name, site, size = 28, className, letter = true }: { src?: string | null; name: string; site?: boolean; size?: number; className?: string; letter?: boolean }) {
  const [failed, setFailed] = useState(false);
  const box = { width: size, height: size };
  if (src && !failed) return <img src={src} alt="" aria-hidden style={box} className={cx("shrink-0 object-contain", className)} onError={() => setFailed(true)} />;
  if (!letter) return null;
  return (
    <span aria-hidden style={{ ...box, fontSize: Math.round(size * 0.42) }} className={cx("flex shrink-0 items-center justify-center rounded-[28%] border border-line bg-surface font-semibold text-ink-2", className)}>
      {site ? <RiGlobalLine size={Math.round(size * 0.55)} /> : [...name.trim()][0]?.toLocaleUpperCase() ?? ""}
    </span>
  );
}
