import { Fragment } from "react";
import { useTranslation } from "react-i18next";
import { useSettings } from "@/lib/settings";
import { dictationShortcut } from "@/lib/dictationShortcut";
import { Button, Callout } from "@/ui";
import { Intro, Keys, StepFooter, useAction } from "./parts";
import { useBindingKeys } from "@/lib/useBindingKeys";
import { assistantProvider, hasKey } from "./engine";
import { useDictationSetup } from "@/lib/useDictationSetup";
import { allowsDictation } from "./Permissions";
import type { StepProps } from "./index";

export function Finish({ back, goTo, onFinish }: StepProps & { onFinish: () => Promise<void> }) {
  const { t } = useTranslation("onboarding");
  const { settings } = useSettings();
  const { permissions, provider, usage, failed, retry } = useDictationSetup();
  const { slot, binding: dictateBinding, unavailable } = dictationShortcut(settings?.hotkeys, usage);
  const dictate = useBindingKeys(dictateBinding);
  const canAsk = provider && hasKey(provider, assistantProvider(provider)) && usage?.command_ready !== false;
  const ask = useBindingKeys(canAsk ? settings?.hotkeys?.command : undefined);
  const { busy, error, run } = useAction();
  const missingPermission = !!permissions && !allowsDictation(permissions);
  const missingModel = !!provider && !provider.model_ready;
  const missingShortcut = !!settings && (!dictateBinding || (unavailable && !missingPermission));
  const checked = !!settings && !!permissions && !!provider;
  const incomplete = missingPermission || missingModel || missingShortcut;

  const finish = () => run(onFinish);
  const shortcuts = [
    { keys: dictate, label: t(slot === "push_to_talk"
      ? dictateBinding?.activation === "double_tap_hold" ? "done.dictate_double" : "done.dictate"
      : dictateBinding?.activation === "double_tap_toggle" ? "tryit.toggle_double" : "tryit.toggle") },
    { keys: ask, label: t(settings?.hotkeys?.command?.activation === "double_tap_hold" ? "assistant.double_hold" : "done.ask") },
  ].filter(item => item.keys.length > 0);

  return (
    <Intro title={t(failed ? "done.check_failed" : !checked ? "done.checking" : incomplete ? "done.incomplete" : "done.title")}
      footer={<>
        {error && <Callout tone="danger">{t("done.failed", { message: error })}</Callout>}
        <StepFooter onBack={back}>
          <Button variant="primary" loading={busy} onClick={finish}>{error ? t("retry") : t("done.open")}</Button>
        </StepFooter>
      </>}>
      {failed ? <Button className="mt-6" onClick={event => {
        // The retry disappears while checking. Follow the live progress heading.
        event.currentTarget.closest("main")?.querySelector("h1")?.focus();
        retry();
      }}>{t("retry")}</Button> : !checked ? null : incomplete ? (
        <>
          <p className="mt-3 text-[15px] text-muted">{t("done.later")}</p>
          <div className="mt-6 flex gap-2">
            {missingPermission && <Button onClick={() => goTo("permissions")}>{t("done.fix_permissions")}</Button>}
            {missingModel && <Button onClick={() => goTo("model")}>{t("done.fix_model")}</Button>}
            {missingShortcut && <Button onClick={() => goTo("tryit")}>{t("tryit.choose_key")}</Button>}
          </div>
        </>
      ) : (
        <div className="mt-6 grid grid-cols-[auto_auto] items-center gap-x-3 gap-y-2.5 text-[15px] text-ink-2">
          {shortcuts.map(item => (
            <Fragment key={item.label}>
              <span className="justify-self-end"><Keys keys={item.keys} large /></span><span className="text-left">{item.label}</span>
            </Fragment>
          ))}
        </div>
      )}
    </Intro>
  );
}
