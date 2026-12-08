import { useTranslation } from "react-i18next";
import { invoke } from "@/lib/bridge";
import { useSettings } from "@/lib/settings";
import { Button, Callout, Feature } from "@/ui";
import { Keys, StepFooter, useAction } from "./parts";
import { useBindingKeys } from "@/lib/useBindingKeys";
import type { StepProps } from "./index";

export function Finish({ back, onFinish }: StepProps & { onFinish: () => void }) {
  const { t } = useTranslation("onboarding");
  const { settings } = useSettings();
  const dictate = useBindingKeys(settings?.hotkeys?.push_to_talk);
  const ask = useBindingKeys(settings?.hotkeys?.command);
  const { busy, error, run } = useAction();

  const finish = () => run(async () => { await invoke("complete_onboarding"); onFinish(); });
  const shortcuts = [{ keys: dictate, label: t("done.dictate") }, { keys: ask, label: t("done.ask") }].filter(item => item.keys.length > 0);

  return (
    <div className="flex min-h-full flex-1 flex-col gap-8">
      <Feature className="flex min-h-[360px] flex-1 flex-col !p-10 [&>div:last-child]:flex-1">
        <div className="sz-label">{t("steps.done")}</div>
        <div>
          <h1 className="text-[36px] leading-[1.12] font-semibold tracking-[-0.025em] text-ink">{t("done.title")}</h1>
          <div className="mt-6 flex flex-col gap-2.5">
            {shortcuts.map(item => (
              <div key={item.label} className="flex items-center gap-3 text-[14px] text-ink-2">
                <Keys keys={item.keys} />{item.label}
              </div>
            ))}
          </div>
        </div>
      </Feature>
      {error && <Callout tone="danger">{t("done.failed", { message: error })}</Callout>}
      <StepFooter onBack={back}>
        <span className="sz-label mr-3">{t("done.later")}</span>
        <Button variant="primary" loading={busy} onClick={finish}>{error ? t("retry") : t("done.open")}</Button>
      </StepFooter>
    </div>
  );
}
