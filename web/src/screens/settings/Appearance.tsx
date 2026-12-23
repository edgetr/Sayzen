import { accents, useSettings, type Accent, type Appearance as Mode } from "@/lib/settings";
import { Section, SettingRow, cx } from "@/ui";
import { Choice, radioKeys, useRun, useT } from "./parts";

/** One accent preset: a flat swatch of its colour over its name. data-accent makes the tokens recompute inside it, so
 *  the swatch and the ring show that preset, not the current one. */
function AccentSwatch({ accent, selected, onSelect, name }: { accent: Accent; selected: boolean; onSelect: () => void; name: string }) {
  return (
    <button type="button" role="radio" aria-checked={selected} tabIndex={selected ? 0 : -1} data-accent={accent} onClick={onSelect}
      className="group flex min-w-0 flex-col gap-1.5 text-left">
      {/* The hairline keeps Graphite's near-black (or, at night, near-white) swatch from melting into the group. */}
      <span aria-hidden className={cx("block h-10 rounded-[8px] bg-accent shadow-[inset_0_0_0_1px_var(--color-line-strong)] transition-opacity duration-150 group-hover:opacity-90",
        selected && "outline-2 outline-offset-2 outline-accent")} />
      <span className={cx("truncate text-[13px] font-medium", selected ? "text-ink" : "text-muted group-hover:text-ink")}>{name}</span>
    </button>
  );
}

export default function Appearance() {
  const { t } = useT();
  const { settings, update } = useSettings();
  const run = useRun();
  return (
    <Section>
      <SettingRow
        title={t("appearance.theme")}
        control={
          <Choice<Mode>
            label={t("appearance.theme")}
            value={settings?.appearance}
            onChange={appearance => run(() => update({ type: "set_appearance", appearance }))}
            options={(["light", "dark", "auto"] as const).map(value => ({ value, label: t(`appearance.${value}`) }))}
          />
        }
      />
      <SettingRow title={t("appearance.accent")}>
        <div role="radiogroup" aria-label={t("appearance.accent")} className="grid grid-cols-5 gap-4 pb-1"
          onKeyDown={event => radioKeys(event, accents, settings?.accent, accent => run(() => update({ type: "set_accent", accent })))}>
          {accents.map(accent => (
            <AccentSwatch key={accent} accent={accent} name={t(`appearance.accents.${accent}`)} selected={settings?.accent === accent}
              onSelect={() => run(() => update({ type: "set_accent", accent }))} />
          ))}
        </div>
      </SettingRow>
    </Section>
  );
}
