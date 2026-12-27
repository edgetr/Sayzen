import { RiPauseFill, RiPlayFill } from "@remixicon/react";
import { useEffect, useRef, useState } from "react";
import { useTranslation } from "react-i18next";
import { invoke, type BridgeError } from "@/lib/bridge";
import { useActionFocus } from "@/lib/useActionFocus";
import { clock } from "@/lib/clock";
import { Button, Spinner } from "@/ui";

/** Plays a recording. Its data (WAV or AAC, decrypted by the engine) is fetched when Play is first pressed, not when
 *  the session opens: a conversation shows a player for every recording in it, and most are never played. */
export function AudioPlayer({ path, durationMs }: { path: string; durationMs: number }) {
  const { t } = useTranslation("history");
  const { t: tApp } = useTranslation("app");
  const audio = useRef<HTMLAudioElement>(null);
  const [url, setUrl] = useState<string | null>(null);
  const [loading, setLoading] = useState(false);
  const { action, remember } = useActionFocus(loading);
  const [error, setError] = useState<"missing" | "failed" | null>(null);
  const [playing, setPlaying] = useState(false);
  const [time, setTime] = useState(0);
  const [duration, setDuration] = useState(durationMs / 1000);
  const generation = useRef(0);
  const created = useRef<string | null>(null);

  // Another recording starts again from nothing; leaving frees what was fetched.
  useEffect(() => {
    setUrl(null); setLoading(false); setError(null); setPlaying(false); setTime(0);
    return () => { generation.current++; if (created.current) { URL.revokeObjectURL(created.current); created.current = null; } };
  }, [path]);

  const unavailable = (kind: "missing" | "failed") => {
    if (created.current) URL.revokeObjectURL(created.current);
    created.current = null;
    setUrl(null); setPlaying(false); setTime(0); setError(kind);
  };

  const load = () => {
    remember();
    const current = ++generation.current;
    setLoading(true);
    invoke<string>("get_audio_data", { audioPath: path }).then(base64 => {
      if (current !== generation.current) return;
      if (!base64 || typeof base64 !== "string") { unavailable("failed"); return; }
      const binary = atob(base64), bytes = new Uint8Array(binary.length);
      for (let index = 0; index < binary.length; index++) bytes[index] = binary.charCodeAt(index);
      // WAV recordings, or AAC in an MP4 box (newer ones): told apart by their first bytes.
      const mp4 = bytes.length > 8 && String.fromCharCode(...bytes.slice(4, 8)) === "ftyp";
      created.current = URL.createObjectURL(new Blob([bytes], { type: mp4 ? "audio/mp4" : "audio/wav" }));
      setError(null); setUrl(created.current);
    }).catch((failure: BridgeError) => {
      if (current === generation.current) unavailable(failure?.code === "missing" ? "missing" : "failed");
    })
      .finally(() => { if (current === generation.current) setLoading(false); });
  };
  const play = (element: HTMLAudioElement) => {
    void element.play().catch(error => {
      if (error?.name === "AbortError" && element.paused) return;
      if (element === audio.current && element.src === created.current) unavailable("failed");
    });
  };
  // Fetched because Play was pressed: it plays as soon as it is here.
  useEffect(() => { if (url && audio.current) play(audio.current); }, [url]);

  const toggle = () => {
    if (!url) { if (!loading) load(); return; }
    const element = audio.current;
    if (!element) return;
    if (element.paused) play(element); else element.pause();
  };

  if (error) return (
    <div className="flex items-center gap-3">
      <p role="alert" className="text-[13px] text-muted">{t(error === "missing" ? "detail.audio_missing" : "detail.audio_failed")}</p>
      {error === "failed" && <Button ref={action} size="sm" loading={loading} onClick={load}>{tApp("actions.retry")}</Button>}
    </div>
  );
  return (
    <div className="flex items-center gap-3.5">
      <button
        ref={action}
        type="button"
        onClick={toggle}
        disabled={loading}
        aria-label={playing ? t("detail.pause") : t("detail.play")}
        className="flex size-9 shrink-0 items-center justify-center rounded-[8px] bg-accent text-on-accent shadow-[0_1px_1px_rgb(0_0_0/8%)] transition-opacity duration-150 enabled:hover:opacity-90 disabled:opacity-60"
      >
        {loading ? <Spinner size={16} /> : playing ? <RiPauseFill size={18} /> : <RiPlayFill size={18} className="translate-x-px" />}
      </button>
      {/* A flat track and fill; the native range sits on top, invisible, for pointer and keyboard. */}
      <div className="relative h-6 min-w-0 flex-1 rounded-full has-[:focus-visible]:outline-2 has-[:focus-visible]:outline-offset-2 has-[:focus-visible]:outline-focus">
        <div aria-hidden className="absolute inset-x-0 top-1/2 h-1.5 -translate-y-1/2 overflow-hidden rounded-full bg-tint-strong">
          <div className="h-full rounded-full bg-accent" style={{ width: `${duration ? Math.min(100, (time / duration) * 100) : 0}%` }} />
        </div>
        <div aria-hidden className="pointer-events-none absolute top-1/2 size-3.5 -translate-x-1/2 -translate-y-1/2 rounded-full bg-accent shadow-[0_1px_3px_rgb(0_0_0/25%)]" style={{ left: `${duration ? Math.min(100, (time / duration) * 100) : 0}%` }} />
        <input
          type="range"
          min={0}
          max={duration || 0}
          step={0.01}
          value={Math.min(time, duration || 0)}
          disabled={!url}
          onChange={event => { const value = Number(event.target.value); setTime(value); if (audio.current) audio.current.currentTime = value; }}
          aria-label={t("detail.position")}
          aria-valuetext={`${clock(time)} / ${clock(duration)}`}
          className="absolute inset-0 h-full w-full cursor-default opacity-0"
        />
      </div>
      <span className="shrink-0 text-right whitespace-nowrap text-[12px] text-muted tabular-nums">{clock(time)} / {clock(duration)}</span>
      {url && (
        <audio
          ref={audio}
          src={url}
          preload="metadata"
          onError={event => { if (event.currentTarget.src === created.current) unavailable("failed"); }}
          onPlay={() => setPlaying(true)}
          onPause={() => setPlaying(false)}
          onEnded={() => { setPlaying(false); setTime(0); }}
          onTimeUpdate={event => setTime(event.currentTarget.currentTime)}
          onLoadedMetadata={event => { if (Number.isFinite(event.currentTarget.duration)) setDuration(event.currentTarget.duration); }}
        />
      )}
    </div>
  );
}
