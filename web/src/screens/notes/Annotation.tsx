// An annotation saved to Notes (AnnotateSession.swift): its frames, with the drawing in them, kept sealed beside the
// note and opened only when the note is (annotate_note_frames). The note's text is its summary and what was said.
import { useCallback, useEffect, useState } from "react";
import { useTranslation } from "react-i18next";
import { invoke } from "@/lib/bridge";
import { clock } from "@/lib/clock";
import { Dialog, Spinner } from "@/ui";

/** A note's `annotation` field: how many frames it keeps, and how long the recording was. */
export type AnnotationInfo = { count: number; durationMs: number; frames: boolean };
export function annotationInfo(value: unknown): AnnotationInfo | null {
  if (!value || typeof value !== "object") return null;
  const source = value as Record<string, unknown>;
  const count = typeof source.count === "number" ? source.count : 0;
  return { count, durationMs: typeof source.duration_ms === "number" ? source.duration_ms : 0, frames: typeof source.frames === "string" };
}

type Frame = { id: string; timeMs: number; reason: string; thumbnail: string; image: string };

export function AnnotationFrames({ noteId, info }: { noteId: string; info: AnnotationInfo }) {
  const { t } = useTranslation("notes");
  const [frames, setFrames] = useState<Frame[] | null>(null);
  const [failed, setFailed] = useState(false);
  const [open, setOpen] = useState<{ frame: Frame; number: number } | null>(null);
  const [shown, setShown] = useState(false);
  const close = useCallback(() => setShown(false), []);
  const reason = (frame: Frame) => t(`annotation.reason.${frame.reason}`, { defaultValue: frame.reason });
  useEffect(() => {
    if (!info.frames) { setFrames([]); return; }
    let alive = true;
    setFrames(null); setFailed(false);
    invoke<Frame[]>("annotate_note_frames", { id: noteId }).then(value => { if (alive) setFrames(Array.isArray(value) ? value : []); }, () => { if (alive) setFailed(true); });
    return () => { alive = false; };
  }, [noteId, info.frames]);
  if (!info.count) return null;
  return (
    <section className="mt-6 border-t border-line pt-5" aria-label={t("annotation.frames", { count: info.count })}>
      <div className="flex items-baseline gap-4">
        <span className="text-[15px] font-semibold text-ink">{t("annotation.frames", { count: info.count })}</span>
        <span className="sz-label">{t("annotation.recorded", { length: clock(info.durationMs / 1000) })}</span>
      </div>
      {failed ? <p className="mt-3 text-[13px] text-muted">{t("annotation.unavailable")}</p>
        : !frames ? <div className="mt-4 text-muted"><Spinner size={16} /></div>
        : <div className="mt-4 grid grid-cols-4 gap-3">
            {frames.map((frame, index) => (
              <button key={frame.id} type="button" onClick={() => { setOpen({ frame, number: index + 1 }); setShown(true); }} className="group text-left" aria-label={t("annotation.open_frame", { number: index + 1 })}>
                <img src={frame.thumbnail} alt="" className="aspect-[16/10] w-full rounded-[8px] border border-line bg-tint object-cover transition-[filter] duration-150 group-hover:brightness-[0.97]" />
                <span className="sz-label mt-1.5 flex gap-2.5"><span>{index + 1}</span><span>{clock(frame.timeMs / 1000)}</span><span className="truncate">{reason(frame)}</span></span>
              </button>
            ))}
          </div>}
      {/* One frame, large: the kit's dialog, so Escape, its close button and focus work as everywhere else. */}
      <Dialog open={shown} onClose={close} width={980} title={open ? t("annotation.frame_number", { number: open.number }) : ""}
        description={open ? t("annotation.frame_when", { time: clock(open.frame.timeMs / 1000), reason: reason(open.frame) }) : undefined}>
        {open && <img src={open.frame.image} alt={t("annotation.frame")} className="mb-5 w-full rounded-[8px] border border-line" />}
      </Dialog>
    </section>
  );
}
