import { voiceLevel } from "@/lib/voiceLevel";
import { useCallback, useEffect, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { invoke, listen, errorMessage } from "@/lib/bridge";
import { useSettings } from "@/lib/settings";
import { useNative } from "@/lib/useNative";
import { Button, Callout, Card, FormField, Select } from "@/ui";
import { Done, LevelMeter, StepFooter, StepFrame } from "./parts";
import { Confirm } from "./motion";
import type { Microphone, Permissions } from "./engine";
import type { StepProps } from "./index";

const bars = 64;
/** The monitor failed and didn't say why. */
const NO_REASON = "\u0000";
/** Above this level (0…1) the microphone has clearly heard something. */
const heardLevel = 0.18;

/**
 * Real input levels from the engine's microphone monitor (amplitude-update, 0…100 at 20 Hz). The monitor stops
 * when the step closes, and starts again when the chosen microphone or other settings change (the engine stops it then).
 */
function useMicrophoneLevels(deviceKey: string) {
  const [history, setHistory] = useState<number[]>(() => Array(bars).fill(0));
  const [heard, setHeard] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const generation = useRef(0);

  const start = useCallback(() => {
    const current = ++generation.current;
    setError(null);
    setHeard(false);
    setHistory(Array(bars).fill(0));
    // Skipping permission setup must not prompt for the mic as a side effect of opening this step.
    invoke<Permissions>("check_permissions").then(permissions => {
      if (current !== generation.current) return;
      if (!permissions.microphone) { setError("permission"); return; }
      return invoke("start_mic_monitor");
    }).catch(failure => { if (current === generation.current) setError(errorMessage(failure)); });
  }, []);

  useEffect(() => {
    const stopLevels = listen<number>("amplitude-update", value => {
      const level = voiceLevel((Number(value) || 0) / 100);
      if (level >= heardLevel) setHeard(true);
      setHistory(previous => [...previous.slice(1), level]);
    });
    // An error without words of its own is told as it is: the microphone couldn't start.
    const stopErrors = listen<{ message?: string }>("mic-monitor-error", payload => setError(payload?.message?.trim() || NO_REASON));
    // Changing any setting stops the engine's monitor; listen again a moment later.
    let restart = 0;
    const stopSettings = listen("settings-changed", () => { window.clearTimeout(restart); restart = window.setTimeout(start, 150); });
    return () => {
      stopLevels(); stopErrors(); stopSettings(); window.clearTimeout(restart);
      generation.current++;
      invoke("stop_mic_monitor").catch(() => {});
    };
  }, [start]);

  useEffect(() => { start(); }, [start, deviceKey]);

  return { history, heard: heard && !error, error, retry: start };
}

export function MicrophoneStep({ next, back, goTo }: StepProps) {
  const { t } = useTranslation("onboarding");
  const { settings, update } = useSettings();
  // The list comes again when the Mac's input changes or a microphone comes or goes.
  const { data: microphones, reload } = useNative<Microphone[]>("get_microphone_list", {}, ["settings-changed", "microphones-changed"]);
  const [choiceError, setChoiceError] = useState<string | null>(null);

  const value = settings?.microphone_mode === "static" && settings.preferred_microphone_reference ? settings.preferred_microphone_reference : "system";
  const system = microphones?.find(microphone => microphone.is_default);
  // A new system input restarts the levels on it.
  const { history, heard, error, retry } = useMicrophoneLevels(value === "system" ? `system:${system?.id ?? ""}` : value);
  const denied = !!error && /microphone access|denied|permission/i.test(error);

  const options = [
    { value: "system", label: system ? t("microphone.system_named", { name: system.name }) : t("microphone.system") },
    ...(microphones ?? []).map(microphone => ({ value: microphone.id, label: microphone.name })),
  ];
  if (value !== "system" && !options.some(option => option.value === value)) {
    options.push({ value, label: t("microphone.unavailable", { name: settings?.preferred_microphone_name ?? "" }) });
  }

  const choose = (reference: string) => {
    setChoiceError(null);
    update(reference === "system" ? { type: "select_system_microphone" } : { type: "select_static_microphone", reference })
      .catch(failure => { setChoiceError(errorMessage(failure)); reload(); });
  };

  return (
    <StepFrame
      title={t("microphone.title")}
      footer={
        <StepFooter onBack={back}>
          {!heard && <Button variant="ghost" onClick={next}>{t("skip")}</Button>}
          <Button variant="primary" disabled={!heard} onClick={next}>{t("continue")}</Button>
        </StepFooter>
      }
    >
      <Card className="!p-7">
        <div className="mb-6 flex items-end justify-between gap-6">
          <div className="w-[360px]">
            <FormField label={t("microphone.input")}>
              <Select value={value} onChange={event => choose(event.target.value)} options={options} />
            </FormField>
          </div>
          <div aria-live="polite" className="pb-2.5">
            <Confirm done={heard} confirmation={animate => <Done animate={animate}>{t("microphone.heard")}</Done>}>
              {!error && <span className="sz-label whitespace-nowrap">{t("microphone.say_something")}</span>}
            </Confirm>
          </div>
        </div>
        <LevelMeter history={history} />
      </Card>
      {choiceError && <Callout tone="danger">{choiceError}</Callout>}
      {error && (
        <Callout
          tone="danger"
          action={denied
            ? <Button size="sm" onClick={() => goTo("permissions")}>{t("microphone.to_permissions")}</Button>
            : <Button size="sm" onClick={retry}>{t("retry")}</Button>}
        >
          {denied ? t("microphone.denied") : error === NO_REASON ? t("microphone.failed_plain") : t("microphone.failed", { message: error })}
        </Callout>
      )}
    </StepFrame>
  );
}
