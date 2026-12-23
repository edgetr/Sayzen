import { useTranslation } from "react-i18next";
import { useNavigation } from "@/app/navigation";
import { useSettings } from "@/lib/settings";
import { Button, Feature, Kbd } from "@/ui";
import { useBindingKeys } from "@/lib/useBindingKeys";

/** How to ask: the keys on the lead panel, a few things to say, and what else helps. */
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
  const ways = [
    { keys: holdKeys, label: t(twice(hold) ? "guide.double_hold_to_ask" : "guide.hold_to_ask") },
    { keys: handsFreeKeys, label: t(twice(handsFree) ? "guide.double_hands_free" : "guide.press_hands_free") },
  ].filter(way => way.keys.length > 0);

  return (
    <div className="flex flex-col gap-10">
      <Feature className="!px-6 !py-6">
        {/* On a narrow window the keys go onto two lines. */}
        <div className="flex flex-wrap items-center gap-x-10 gap-y-3 text-[18px] leading-[1.3] font-semibold tracking-[-0.01em] text-ink">
          {ways.map(way => (
            <span key={way.label} className="flex items-center gap-2.5">
              {way.keys.map(key => <Kbd key={key}>{key}</Kbd>)}
              {way.label}
            </span>
          ))}
          {ways.length === 0 && <Button variant="primary" onClick={() => go("settings", "dictation")}>{t("guide.no_key")}</Button>}
        </div>
      </Feature>

      <div className="grid grid-cols-2 gap-10">
        <Lines id="commands-try" title={t("guide.try_saying")} lines={examples.map(example => t(`guide.examples.${example}`))} />
        <Lines id="commands-tips" title={t("guide.tips_title")} lines={tips.map(tip => t(`guide.tips.${tip}`))} />
      </div>
    </div>
  );
}

function Lines({ id, title, lines }: { id: string; title: string; lines: string[] }) {
  return (
    <section aria-labelledby={id}>
      <h2 id={id} className="sz-title mb-2">{title}</h2>
      <ul>{lines.map(line => <li key={line} className="py-1.5 text-[14px] text-ink-2">{line}</li>)}</ul>
    </section>
  );
}
