#!/usr/bin/env python3
"""Sayzen's interaction cues, synthesised from sine tones: a soft rising blip when recording starts, a falling one
when it stops, and two low taps when a start is refused. 48 kHz, stereo, 16-bit WAV. Deterministic: running it
again writes the same bytes.

    python3 scripts/design/sounds.py      # writes Resources/Sounds/recording-{start,stop,blocked}.wav
"""
import math
import pathlib
import struct
import wave

ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = ROOT / "Resources/Sounds"
RATE = 48_000


def envelope(t, length, attack=0.006, release=0.035):
    """A fast attack, then an exponential fall that reaches silence exactly at the end."""
    if t < attack:
        return math.sin(0.5 * math.pi * t / attack)
    fall = math.exp(-(t - attack) / (length * 0.28))
    tail = min(1.0, (length - t) / release)
    return fall * max(0.0, tail)


def glide(start_hz, end_hz, length, gain=0.32):
    """A tone that slides between two pitches, with a quiet octave above for a little brightness."""
    frames = round(length * RATE)
    phase, out = 0.0, []
    for i in range(frames):
        t = i / RATE
        progress = t / length
        frequency = start_hz * (end_hz / start_hz) ** min(1.0, progress * 1.6)
        phase += 2 * math.pi * frequency / RATE
        tone = math.sin(phase) + 0.18 * math.sin(2 * phase)
        out.append(gain * envelope(t, length) * tone / 1.18)
    return out


def taps(frequency, count, length, gap, gain=0.3):
    out = []
    for index in range(count):
        out += glide(frequency, frequency * 0.94, length, gain)
        if index < count - 1:
            out += [0.0] * round(gap * RATE)
    return out


def write(name, samples):
    OUT.mkdir(parents=True, exist_ok=True)
    with wave.open(str(OUT / f"{name}.wav"), "wb") as file:
        file.setnchannels(2)
        file.setsampwidth(2)
        file.setframerate(RATE)
        frames = bytearray()
        for value in samples:
            level = max(-32767, min(32767, round(value * 32767)))
            frames += struct.pack("<hh", level, level)
        file.writeframes(bytes(frames))
    print(f"{name}.wav  {len(samples)} frames  {len(samples) / RATE * 1000:.0f} ms")


if __name__ == "__main__":
    write("recording-start", glide(660, 990, 0.09))
    write("recording-stop", glide(880, 587, 0.11))
    write("recording-blocked", taps(330, 2, 0.06, 0.04))
