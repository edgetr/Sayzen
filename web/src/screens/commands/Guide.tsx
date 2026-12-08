import { useTranslation } from "react-i18next";
import { useNavigation } from "@/app/navigation";
import { useSettings } from "@/lib/settings";
import { Button, Feature, Kbd } from "@/ui";
import { useBindingKeys } from "@/lib/useBindingKeys";

/** How to ask: the command key on the lead panel, a few things to say, and what else helps. */
export function Guide() {
  const { t } = useTranslation("commands");
  const { go } = useNavigation();
  const { settings } = useSettings();
  const hold = settings?.hotkeys?.command, handsFree = settings?.hotkeys?.persistent_command;
  const holdKeys = useBindingKeys(hold);
  const handsFreeKeys = useBindingKeys(handsFree);
  // Say how the key is used: the hands-free default is two taps, not one press.
  const twice = (binding?: { activation?: string } | null) => binding?.activation === "double_tap_hold" || binding?.activation === "double_tap_toggle";
  const examples = ["time", "rewrite", "summary", "agent"] as const;
  const tips = ["selection", "picture", "enter", "paste"] as const;

  return (
    <div className="flex flex-col gap-10">
      <Feature className="!px-6 !py-6">
        <h2 className="text-[26px] leading-[1.2] font-semibold tracking-[-0.02em] text-ink">{t("guide.ask")} {t("guide.it_answers")}</h2>
        {/* On a narrow window the keys go onto two lines. */}
        <div className="mt-5 flex flex-wrap items-center gap-x-6 gap-y-2 text-[13px] font-medium text-ink-2">
          {holdKeys.length > 0 && (
            <span className="flex items-center gap-2.5">
              {holdKeys.map(key => <Kbd key={key}>{key}</Kbd>)}
              {t(twice(hold) ? "guide.double_hold_to_ask" : "guide.hold_to_ask")}
            </span>
          )}
          {handsFreeKeys.length > 0 && (
            <span className="flex items-center gap-2.5">
              {handsFreeKeys.map(key => <Kbd key={key}>{key}</Kbd>)}
              {t(twice(handsFree) ? "guide.double_hands_free" : "guide.press_hands_free")}
            </span>
          )}
          {holdKeys.length === 0 && handsFreeKeys.length === 0 && (
            <Button size="sm" onClick={() => go("settings", "dictation")}>{t("guide.no_key")}</Button>
          )}
        </div>
      </Feature>

      <div className="grid grid-cols-[1.4fr_1fr] gap-10">
        <section aria-labelledby="commands-try">
          <header className="border-b border-line pb-3"><h2 id="commands-try" className="sz-title">{t("guide.try_saying")}</h2></header>
          <ol>
            {examples.map((example, index) => (
              <li key={example} className="grid grid-cols-[24px_1fr] gap-3 border-b border-line py-3 text-[14px]">
                <span className="font-mono text-[12px] leading-[1.75] text-faint tabular-nums">{index + 1}</span>
                <span className="text-ink">{t(`guide.examples.${example}`)}</span>
              </li>
            ))}
          </ol>
        </section>
        <section aria-labelledby="commands-tips">
          <header className="border-b border-line pb-3"><h2 id="commands-tips" className="sz-title">{t("guide.good_to_know")}</h2></header>
          <ul>
            {tips.map(tip => (
              <li key={tip} className="border-b border-line py-3 text-[13px] text-muted">{t(`guide.tips.${tip}`)}</li>
            ))}
            <li className="flex items-center justify-between gap-4 border-b border-line py-3 text-[13px] text-muted">
              <span>{t("guide.tips.agents")}</span>
              <Button size="sm" className="shrink-0" onClick={() => go("agents")}>{t("guide.open_agents")}</Button>
            </li>
          </ul>
        </section>
      </div>
    </div>
  );
}
