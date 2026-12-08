import { useCallback, useEffect, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { useTranslation } from "react-i18next";
import { Welcome } from "./Welcome";
import { PermissionsStep } from "./Permissions";
import { ModelStep } from "./Model";
import { MicrophoneStep } from "./Microphone";
import { TryIt } from "./TryIt";
import { AssistantStep } from "./Assistant";
import { ExtrasStep } from "./Extras";
import { Finish } from "./Finish";
import { EASE, reducedMotion, Swap } from "./motion";

// First run: permissions, the local speech model, a real microphone check and a first dictation, then the
// optional assistant key, and what can come along (a Wispr Flow profile, coding agents). The step is remembered, so a
// restart (for Input Monitoring) resumes where it left off.
export const steps = ["welcome", "permissions", "model", "microphone", "tryit", "assistant", "extras", "done"] as const;
export type StepId = (typeof steps)[number];
export type StepProps = { next: () => void; back: () => void; goTo: (step: StepId) => void };

const storageKey = "sayzen:onboarding-step";

function savedStep(): StepId {
  const value = localStorage.getItem(storageKey);
  return (steps as readonly string[]).includes(value ?? "") ? (value as StepId) : "welcome";
}

const pad = (value: number) => String(value).padStart(2, "0");

/**
 * One step on screen. Moving on, the old step fades out where it was (held for its exit, aria-hidden and inert) while
 * the new one rises in a beat later; the same both ways. The first step just rises in.
 */
function StepLayer({ leaving, late, onGone, children }: { leaving?: boolean; late?: boolean; onGone?: () => void; children: ReactNode }) {
  const ref = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const node = ref.current;
    if (!node) return;
    const reduce = reducedMotion();
    const animation = leaving
      ? node.animate([{ opacity: 1 }, { opacity: 0 }], { duration: reduce ? 120 : 150, easing: "linear", fill: "forwards" })
      : node.animate(
        reduce ? [{ opacity: 0 }, { opacity: 1 }] : [{ opacity: 0, transform: "translateY(10px)" }, { opacity: 1, transform: "none" }],
        { duration: reduce ? 150 : 400, delay: reduce || !late ? 0 : 120, easing: reduce ? "linear" : EASE, fill: "backwards" },
      );
    if (leaving) animation.finished.then(() => onGone?.(), () => {});
    return () => { if (leaving) animation.cancel(); };
  }, [leaving]); // Plays when the layer mounts, and again when it starts to leave.
  return (
    <div
      ref={ref}
      aria-hidden={leaving || undefined}
      inert={leaving}
      className={`mx-auto flex min-h-full w-full max-w-[1000px] flex-col px-12 pt-10 pb-9 [@media(max-height:760px)]:pt-6 [@media(max-height:760px)]:pb-6 ${leaving ? "pointer-events-none absolute inset-x-0 top-0" : "relative"}`}
    >
      {children}
    </div>
  );
}

export default function Onboarding({ onDone, jump }: { onDone: () => void; jump?: { step: StepId; at: number } | null }) {
  const { t } = useTranslation("onboarding");
  const [step, setStep] = useState<StepId>(savedStep);
  // A notification's "Open Settings" lands on the step that fixes the same thing.
  useEffect(() => { if (jump) setStep(jump.step); }, [jump]);
  const index = steps.indexOf(step);

  useEffect(() => { localStorage.setItem(storageKey, step); }, [step]);

  // The step on screen and the ones still leaving. A leaving step keeps its key, so it stays the same mounted step.
  const [layers, setLayers] = useState<{ current: { key: number; step: StepId }; leaving: { key: number; step: StepId }[] }>({ current: { key: 0, step }, leaving: [] });
  if (layers.current.step !== step) setLayers({ current: { key: layers.current.key + 1, step }, leaving: [...layers.leaving, layers.current] });
  const gone = useCallback((key: number) => setLayers(previous => ({ ...previous, leaving: previous.leaving.filter(layer => layer.key !== key) })), []);

  const goTo = useCallback((next: StepId) => setStep(next), []);
  const next = useCallback(() => setStep(current => steps[Math.min(steps.indexOf(current) + 1, steps.length - 1)]), []);
  const back = useCallback(() => setStep(current => steps[Math.max(steps.indexOf(current) - 1, 0)]), []);
  const finish = useCallback(() => { localStorage.removeItem(storageKey); onDone(); }, [onDone]);

  const props: StepProps = { next, back, goTo };
  const render = (id: StepId) => (
    <>
      {id === "welcome" && <Welcome {...props} />}
      {id === "permissions" && <PermissionsStep {...props} />}
      {id === "model" && <ModelStep {...props} />}
      {id === "microphone" && <MicrophoneStep {...props} />}
      {id === "tryit" && <TryIt {...props} />}
      {id === "assistant" && <AssistantStep {...props} />}
      {id === "extras" && <ExtrasStep {...props} />}
      {id === "done" && <Finish {...props} onFinish={finish} />}
    </>
  );
  const fill = index / (steps.length - 1);

  return (
    <div className="flex h-full flex-col bg-page">
      {/* Room for the window buttons; dragging here moves the window. */}
      <div className="flex h-[52px] shrink-0 items-center justify-end gap-4 px-10" data-drag>
        <span className="sz-label"><Swap id={step} y={["-3px", "4px"]} leave={220} enter={360} className="justify-items-end">{t(`steps.${step}`)}</Swap></span>
        <span className="sz-label tabular-nums !text-ink-2" aria-hidden><Swap id={pad(index + 1)} y={["-3px", "4px"]} leave={220} enter={360}>{pad(index + 1)}</Swap> / {pad(steps.length)}</span>
      </div>
      <div
        className="mx-10 h-px shrink-0 bg-line"
        role="progressbar"
        aria-label={t("progress", { current: index + 1, total: steps.length })}
        aria-valuemin={1}
        aria-valuemax={steps.length}
        aria-valuenow={index + 1}
      >
        <div className="h-px bg-accent transition-[width] duration-500 ease-out-soft" style={{ width: `${fill * 100}%` }} />
      </div>
      <main className="relative min-h-0 flex-1 overflow-y-auto">
        {/* One keyed list: a key carries a step over only among siblings of the same list, so with the current step
            outside it the leaving copy was mounted anew and ran its mount effects again. */}
        {[...layers.leaving.map(layer => ({ ...layer, leaving: true })), { ...layers.current, leaving: false }].map(layer => (
          <StepLayer key={layer.key} leaving={layer.leaving} late={layer.key > 0} onGone={() => gone(layer.key)}>{render(layer.step)}</StepLayer>
        ))}
      </main>
    </div>
  );
}
