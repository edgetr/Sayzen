/**
 * How loud the voice is, for drawing bars. The engine reports loudness on a decibel scale from 0 (−60 dB or quieter)
 * to 1 (0 dB). A quiet room sits below about −48 dB and speech near the microphone around −35 to −10 dB, so that range
 * is spread over the bars: silence stays flat and talking fills them. Every meter (the pill, onboarding, Settings)
 * uses this one curve so they move alike.
 */
export function voiceLevel(decibelScale: number): number {
  const value = Number.isFinite(decibelScale) ? decibelScale : 0;
  return Math.max(0, Math.min(1, (value - 0.2) / 0.6));
}
