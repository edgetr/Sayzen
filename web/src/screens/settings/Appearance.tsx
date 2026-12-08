import { RiCheckLine } from "@remixicon/react";
import { accents, useSettings, type Accent, type Appearance as Mode } from "@/lib/settings";
import { Section, SettingRow, cx } from "@/ui";
import { Choice, PreferenceRow, radioKeys, useRun, useT } from "./parts";

/** One accent preset: a flat swatch of its colour and its name. data-accent makes the tokens recompute inside the
 *  card, so the swatch, the ring and the tick show that preset, not the current one. */
function AccentCard({ accent, selected, onSelect, name }: { accent: Accent; selected: boolean; onSelect: () => void; name: string }) {
  return (
    <button
      type="button"
      role="radio"
      aria-checked={selected}
      tabIndex={selected ? 0 : -1}
      aria-label={name}
      data-accent={accent}
      onClick={onSelect}
      className={cx(
        "flex flex-col gap-2.5 rounded-[10px] border bg-raised p-2.5 text-left text-ink transition-[border-color,box-shadow,background-color] duration-150",
        selected ? "border-accent shadow-[0_0_0_1px_var(--color-accent)]" : "border-line hover:border-line-strong hover:bg-tint",
      )}
    >
      {/* The hairline keeps Graphite's near-black (or, at night, near-white) swatch from melting into the card. */}
      <span aria-hidden className="block h-10 rounded-[6px] bg-accent shadow-[inset_0_0_0_1px_var(--color-line-strong)]" />
      {/* In a narrow window five cards leave a name little room: the tick, which only repeats the ring, goes. */}
      <span className="flex h-5 items-center justify-between gap-1 px-0.5">
        <span className="truncate text-[13px] font-medium text-ink">{name}</span>
        {selected && <RiCheckLine size={15} aria-hidden className="shrink-0 text-accent-ink @max-[480px]:hidden" />}
      </span>
    </button>
  );
}

export default function Appearance() {
  const { t } = useT();
  const { settings, update } = useSettings();
  const run = useRun();
  return (
    <>
      <Section title={t("appearance.theme")}>
        <SettingRow
          title={t("appearance.mode")}
          control={
            <Choice<Mode>
              label={t("appearance.mode")}
              value={settings?.appearance}
              onChange={appearance => run(() => update({ type: "set_appearance", appearance }))}
              options={[
                { value: "light", label: t("appearance.light") },
                { value: "dark", label: t("appearance.dark") },
                { value: "auto", label: t("appearance.auto") },
              ]}
            />
          }
        />
      </Section>
      <section className="mb-8">
        <div className="mb-2 px-1">
          <h3 id="accent-label" className="sz-title">{t("appearance.accent")}</h3>
        </div>
        <div role="radiogroup" aria-labelledby="accent-label" className="@container grid grid-cols-5 gap-2.5"
          onKeyDown={event => radioKeys(event, accents, settings?.accent, accent => run(() => update({ type: "set_accent", accent })))}>
          {accents.map(accent => (
            <AccentCard
              key={accent}
              accent={accent}
              name={t(`appearance.accents.${accent}`)}
              selected={settings?.accent === accent}
              onSelect={() => run(() => update({ type: "set_accent", accent }))}
            />
          ))}
        </div>
      </section>
      <Section title={t("appearance.pill")}>
        <PreferenceRow name="live_words" title={t("appearance.live_words")} />
      </Section>
    </>
  );
}
