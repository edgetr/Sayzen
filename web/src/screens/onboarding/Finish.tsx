import { useTranslation } from "react-i18next";
import { useNative } from "@/lib/useNative";
import { useSettings } from "@/lib/settings";
import { dictationShortcut, useFnKeyUsage } from "@/lib/dictationShortcut";
import { Button, Callout, Feature } from "@/ui";
import { Keys, StepFooter, useAction } from "./parts";
import { useBindingKeys } from "@/lib/useBindingKeys";
import { assistantProvider, hasKey, type Permissions } from "./engine";
import { useProviderSettings } from "./Model";
import { allowsDictation } from "./Permissions";
import type { StepProps } from "./index";

export function Finish({ back, goTo, onFinish }: StepProps & { onFinish: () => Promise<void> }) {
  const { t } = useTranslation("onboarding");
  const { settings } = useSettings();
  const { settings: provider } = useProviderSettings();
  const { data: permissions } = useNative<Permissions>("check_permissions");
  const { usage } = useFnKeyUsage();
  const { slot, binding: dictateBinding, unavailable } = dictationShortcut(settings?.hotkeys, usage);
  const dictate = useBindingKeys(dictateBinding);
  const canAsk = provider && hasKey(provider, assistantProvider(provider)) && usage?.command_ready !== false;
  const ask = useBindingKeys(canAsk ? settings?.hotkeys?.command : undefined);
  const { busy, error, run } = useAction();
  const missingPermission = !!permissions && !allowsDictation(permissions);
  const missingModel = !!provider && !provider.model_ready;
  const missingShortcut = !!settings && (!dictateBinding || (unavailable && !missingPermission));
  const incomplete = missingPermission || missingModel || missingShortcut;

  const finish = () => run(onFinish);
  const shortcuts = [
    { keys: dictate, label: t(slot === "push_to_talk"
      ? dictateBinding?.activation === "double_tap_hold" ? "done.dictate_double" : "done.dictate"
      : dictateBinding?.activation === "double_tap_toggle" ? "tryit.toggle_double" : "tryit.toggle") },
    { keys: ask, label: t(settings?.hotkeys?.command?.activation === "double_tap_hold" ? "assistant.double_hold" : "done.ask") },
  ].filter(item => item.keys.length > 0);

  return (
    <div className="flex min-h-full flex-1 flex-col gap-8">
      <Feature className="flex min-h-[360px] flex-1 flex-col !p-10 [&>div:last-child]:flex-1">
        <div className="sz-label">{t(incomplete ? "welcome.label" : "steps.done")}</div>
        <div>
          <h1 className="text-[36px] leading-[1.12] font-semibold tracking-[-0.025em] text-ink">
            {t(incomplete ? "done.incomplete" : provider && permissions ? "done.title" : "welcome.label")}
          </h1>
          {incomplete ? (
            <div className="mt-6 space-y-3">
              <p className="text-[14px] text-ink-2">{t("done.resume")}</p>
              <div className="flex gap-2">
                {missingPermission && <Button onClick={() => goTo("permissions")}>{t("tryit.to_permissions")}</Button>}
                {missingModel && <Button onClick={() => goTo("model")}>{t("tryit.to_model")}</Button>}
                {missingShortcut && <Button onClick={() => goTo("tryit")}>{t("tryit.choose_key")}</Button>}
              </div>
            </div>
          ) : <div className="mt-6 flex flex-col gap-2.5">
            {shortcuts.map(item => (
              <div key={item.label} className="flex items-center gap-3 text-[14px] text-ink-2">
                <Keys keys={item.keys} />{item.label}
              </div>
            ))}
          </div>}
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
