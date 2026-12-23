import { useEffect, useLayoutEffect, useRef, useState, type CSSProperties } from "react";
import { createPortal } from "react-dom";
import { RiInformationLine } from "@remixicon/react";
import { cx } from "./cx";
import { usePresence } from "./Presence";

const WIDTH = 288, MARGIN = 12;

/** A helpful but secondary explanation, behind a small icon next to the thing it explains. It shows while the pointer
 *  or the focus rests on the icon, and stays after a click. The button is named by the text itself, so assistive
 *  technology reads it without opening anything. It floats over the page, so a group's rounded edge doesn't cut it. */
export function Hint({ text, className }: { text: string; className?: string }) {
  const [open, setOpen] = useState(false);
  const [place, setPlace] = useState<CSSProperties>();
  const trigger = useRef<HTMLButtonElement>(null);
  const timer = useRef<number | undefined>(undefined);
  const { shown, closing } = usePresence(open, 100);
  const show = (delay: number) => { window.clearTimeout(timer.current); timer.current = window.setTimeout(() => setOpen(true), delay); };
  const hide = () => { window.clearTimeout(timer.current); setOpen(false); };
  useEffect(() => () => window.clearTimeout(timer.current), []);
  useLayoutEffect(() => {
    if (!open || !trigger.current) return;
    const box = trigger.current.getBoundingClientRect(), centre = box.left + box.width / 2;
    const left = Math.max(MARGIN, Math.min(window.innerWidth - WIDTH - MARGIN, centre - WIDTH / 2));
    setPlace({ left, width: WIDTH, ...(box.bottom > window.innerHeight * 0.7 ? { bottom: window.innerHeight - box.top + 6 } : { top: box.bottom + 6 }) });
  }, [open]);
  useEffect(() => {
    if (!open) return;
    // Escape closes only the hint, not the dialog it may sit in.
    const key = (event: KeyboardEvent) => { if (event.key === "Escape") { event.stopPropagation(); hide(); } };
    window.addEventListener("keydown", key, true);
    window.addEventListener("scroll", hide, true);
    return () => { window.removeEventListener("keydown", key, true); window.removeEventListener("scroll", hide, true); };
  }, [open]);
  return (
    <>
      <button ref={trigger} type="button" aria-label={text}
        onPointerEnter={() => show(120)} onPointerLeave={hide} onFocus={() => show(0)} onBlur={hide} onClick={event => { event.preventDefault(); show(0); }}
        className={cx("-my-1 inline-flex size-6 shrink-0 items-center justify-center rounded-[6px] align-middle text-faint transition-colors duration-150 hover:text-ink", className)}>
        <RiInformationLine size={15} aria-hidden />
      </button>
      {shown && place && createPortal(
        <div role="tooltip" aria-hidden
          className="sz-glass shadow-pop pointer-events-none fixed z-[70] rounded-[8px] px-3 py-2 text-[12.5px] leading-[1.45] font-normal text-ink"
          style={{ ...place, animation: closing ? "sz-fade-out 100ms linear forwards" : "sz-fade 120ms ease-out" }}>
          {text}
        </div>, document.body)}
    </>
  );
}
