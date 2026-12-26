import { useCallback, useEffect, useLayoutEffect, useRef, useState, type ReactNode } from "react";
import { useTranslation } from "react-i18next";
import { RiArrowLeftLine } from "@remixicon/react";
import { errorMessage } from "@/lib/bridge";
import sayzenIcon from "@/assets/icon.png";
import { Button, cx, Kbd } from "@/ui";
import { EASE, EASE_IN_OUT, reducedMotion } from "./motion";

function useStepHeading() {
  const heading = useRef<HTMLHeadingElement>(null);
  // Moving to a step moves focus to its title, so screen readers announce where the person is.
  useEffect(() => { heading.current?.focus({ preventScroll: true }); }, []);
  return heading;
}

/** The first and last screens: Sayzen's icon, a headline and what follows it, in the middle of the window. */
export function Intro({ title, children, footer }: { title: ReactNode; children?: ReactNode; footer: ReactNode }) {
  const heading = useStepHeading();
  return (
    <div className="flex min-h-full flex-1 flex-col">
      <div className="flex flex-1 flex-col items-center justify-center pb-10 text-center">
        <img alt="" src={sayzenIcon} draggable={false} className="size-24" />
        <h1 ref={heading} tabIndex={-1} aria-live="polite" className="mt-6 focus:outline-none text-[34px] leading-[1.15] font-semibold tracking-[-0.025em] text-ink">{title}</h1>
        {children}
      </div>
      {footer}
    </div>
  );
}

/** One onboarding step: a sentence-case headline, a line of context, the step's content and its footer. */
export function StepFrame({ title, description, children, footer }: { title: ReactNode; description?: ReactNode; children?: ReactNode; footer: ReactNode }) {
  const heading = useStepHeading();
  return (
    <div className="flex min-h-full flex-1 flex-col">
      <header className="pb-8 [@media(max-height:760px)]:pb-5">
        <h1 ref={heading} tabIndex={-1} className="text-[34px] leading-[1.15] font-semibold tracking-[-0.025em] text-ink focus:outline-none [@media(max-height:760px)]:text-[30px]">{title}</h1>
        {description && <p className="mt-2 text-[15px] text-muted [@media(max-height:760px)]:mt-2">{description}</p>}
      </header>
      <div className="flex flex-col gap-5">{children}</div>
      <div className="min-h-8 flex-1" />
      {footer}
    </div>
  );
}

/** Back on the left, the step's actions on the right. */
export function StepFooter({ onBack, children }: { onBack?: () => void; children?: ReactNode }) {
  const { t } = useTranslation("onboarding");
  return (
    <footer className="flex items-center justify-between gap-4 pt-5">
      <div className="flex items-center gap-3">
        {onBack && <Button variant="ghost" icon={<RiArrowLeftLine size={16} />} onClick={onBack}>{t("back")}</Button>}
      </div>
      <div className="flex items-center gap-2">{children}</div>
    </footer>
  );
}

/** Key caps for a shortcut; `large` for the one a step is about. */
export function Keys({ keys, large }: { keys: string[]; large?: boolean }) {
  if (keys.length === 0) return null;
  return (
    // The engine names keys in English ("Right ⌘"); keep them as named, whatever the page's language and case.
    <span lang="en" className="inline-flex items-center gap-1.5 normal-case">
      {keys.map(key => (
        <Kbd
          key={key}
          className={cx(large && "h-[30px] min-w-[32px] rounded-[6px] px-2 text-[13px]")}
        >
          {key}
        </Kbd>
      ))}
    </span>
  );
}

/**
 * A short confirmation: a check mark and a status word or two. With `animate` (the moment something starts to work)
 * the check draws itself and the words fade in just behind it; under reduced motion it fades in.
 */
export function Done({ children, animate }: { children: ReactNode; animate?: boolean }) {
  const root = useRef<HTMLSpanElement>(null);
  const check = useRef<SVGPathElement>(null);
  const words = useRef<HTMLSpanElement>(null);
  useLayoutEffect(() => {
    if (!animate) return;
    const animations = reducedMotion()
      ? [root.current?.animate([{ opacity: 0 }, { opacity: 1 }], { duration: 160, easing: "linear", fill: "backwards" })]
      : [
        check.current?.animate([{ strokeDashoffset: 1.2 }, { strokeDashoffset: 0 }], { duration: 360, delay: 90, easing: EASE_IN_OUT, fill: "backwards" }),
        words.current?.animate([{ opacity: 0, transform: "translateX(-5px)" }, { opacity: 1, transform: "none" }], { duration: 340, delay: 190, easing: EASE, fill: "backwards" }),
      ];
    return () => animations.forEach(animation => animation?.cancel());
  }, [animate]);
  return (
    <span ref={root} className="sz-status inline-flex items-center gap-1.5 whitespace-nowrap !text-success">
      {/* A stroke rather than a filled glyph, so it can draw; pathLength 1 lets the dash cover it exactly. */}
      <svg viewBox="0 0 24 24" width={15} height={15} aria-hidden className="shrink-0 overflow-visible fill-none stroke-current" strokeWidth={2.2} strokeLinecap="round" strokeLinejoin="round">
        <path ref={check} d="M5 12.6l4.6 4.6L19 7.6" pathLength={1} strokeDasharray="1 2" />
      </svg>
      <span ref={words} className="inline-block">{children}</span>
    </span>
  );
}

/** Runs one engine action at a time and keeps its error for a retry. */
export function useAction() {
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const run = useCallback(async <T,>(action: () => Promise<T>): Promise<T | undefined> => {
    setBusy(true); setError(null);
    try { return await action(); }
    catch (failure) { setError(errorMessage(failure)); return undefined; }
    finally { setBusy(false); }
  }, []);
  return { busy, error, run, clearError: () => setError(null) };
}

/** At rest the bars keep a still wave, highest in the middle. They are slim, so even the lowest reads as a line, not a dot. */
const rest = (index: number, count: number) => 0.07 + 0.09 * Math.sin(((index + 0.5) / count) * Math.PI) ** 2;

/** Bars drawn from the microphone's recent levels (0…1), newest on the right. */
export function LevelMeter({ history }: { history: number[] }) {
  return (
    <div className="flex h-[120px] items-center justify-between gap-[3px]" aria-hidden>
      {history.map((level, index) => (
        <i
          key={index}
          className="block h-full w-1 shrink-0 origin-center rounded-full bg-accent"
          style={{ transform: `scaleY(${Math.max(rest(index, history.length), Math.min(1, level)).toFixed(3)})` }}
        />
      ))}
    </div>
  );
}
