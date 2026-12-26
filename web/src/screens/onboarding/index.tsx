import { useCallback, useEffect, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { useTranslation } from "react-i18next";
import { invoke } from "@/lib/bridge";
import { Welcome } from "./Welcome";
import { PermissionsStep } from "./Permissions";
import { ModelStep } from "./Model";
import { MicrophoneStep } from "./Microphone";
import { TryIt } from "./TryIt";
import { AssistantStep } from "./Assistant";
import { ExtrasStep } from "./Extras";
import { Finish } from "./Finish";
import { EASE, reducedMotion } from "./motion";

// First run: permissions, the local speech model, a real microphone check and a first dictation, then the
// optional assistant key, and what can come along (a Wispr Flow profile, coding agents). The step is remembered, so a
// restart (for Input Monitoring) resumes where it left off.
export const steps = ["welcome", "permissions", "model", "microphone", "tryit", "assistant", "extras", "done"] as const;
export type StepId = (typeof steps)[number] | "deferred";
export type StepProps = { next: () => void; back: () => void; goTo: (step: StepId) => void };

const storageKey = "sayzen:onboarding-step";

function savedStep(): StepId {
  const value = localStorage.getItem(storageKey);
  if (value === "deferred") return value;
  return (steps as readonly string[]).includes(value ?? "") ? (value as StepId) : "welcome";
}

// Unmount the previous step immediately, including any microphone or permission
// listeners. WebKit can pause animations while this window is covered.
function StepLayer({ children }: { children: ReactNode }) {
  const ref = useRef<HTMLDivElement>(null);
  useLayoutEffect(() => {
    const node = ref.current;
    if (!node || reducedMotion() || document.hidden) return;
    const animation = node.animate(
      [{ opacity: 0.85, transform: "translateY(5px)" }, { opacity: 1, transform: "none" }],
      { duration: 200, easing: EASE },
    );
    return () => animation.cancel();
  }, []);
  return (
    <div ref={ref} className="mx-auto flex min-h-full max-w-[1000px] flex-col px-12 pt-10 pb-9 [@media(max-height:760px)]:pt-6 [@media(max-height:760px)]:pb-6">
      {children}
    </div>
  );
}

export default function Onboarding({ onDone, jump }: { onDone: () => void; jump?: { step: StepId; at: number } | null }) {
  const { t } = useTranslation("onboarding");
  const [step, setStep] = useState<StepId>(savedStep);
  // A notification's "Open Settings" lands on the step that fixes the same thing.
  useEffect(() => { if (jump) setStep(jump.step); }, [jump]);
  // The same finish screen, reached directly from permissions. Remember the route for Back after a restart.
  const currentStep = step === "deferred" ? "done" : step;
  const index = steps.indexOf(currentStep);
  const scroll = useRef<HTMLElement>(null);

  useEffect(() => { localStorage.setItem(storageKey, step); }, [step]);
  // A long step (model choices, permission errors) may have scrolled past the next step's instructions.
  useLayoutEffect(() => { if (scroll.current) scroll.current.scrollTop = 0; }, [step]);

  const goTo = useCallback((next: StepId) => setStep(next), []);
  const next = useCallback(() => setStep(steps[Math.min(index + 1, steps.length - 1)]), [index]);
  const back = useCallback(() => setStep(step === "deferred" ? "permissions" : steps[Math.max(index - 1, 0)]), [index, step]);
  const finish = useCallback(async () => {
    await invoke("complete_onboarding");
    localStorage.removeItem(storageKey);
    onDone();
  }, [onDone]);

  const props: StepProps = { next, back, goTo };
  const render = (id: StepId) => (
    <>
      {id === "welcome" && <Welcome {...props} />}
      {id === "permissions" && <PermissionsStep {...props} />}
      {id === "model" && <ModelStep {...props} />}
      {id === "microphone" && <MicrophoneStep {...props} />}
      {id === "tryit" && <TryIt {...props} onFinish={finish} />}
      {id === "assistant" && <AssistantStep {...props} />}
      {id === "extras" && <ExtrasStep {...props} />}
      {id === "done" && <Finish {...props} onFinish={finish} />}
    </>
  );
  const fill = index / (steps.length - 1);

  return (
    <div className="flex h-full flex-col bg-page">
      {/* Room for the window buttons; dragging here moves the window. */}
      <div className="h-[52px] shrink-0" data-drag />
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
      <main ref={scroll} className="relative min-h-0 flex-1 overflow-y-auto">
        <StepLayer key={step}>{render(currentStep)}</StepLayer>
      </main>
    </div>
  );
}
