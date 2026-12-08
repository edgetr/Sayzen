#!/usr/bin/env python3
"""Sayzen's engravings: original artwork drawn as a copperplate line screen.

Each piece is a tone field (0 = paper, 1 = full ink) turned into parallel wavy lines that swell where the
tone is darker, the way banknote and book engravings shade a form. The output is an alpha mask (white ink on
transparent), so the interface can fill it with any accent colour and the art follows the user's choice.

    python3 scripts/design/engrave.py [output-folder]     # default: web/src/assets/engravings
"""
import math
import pathlib
import sys

import numpy as np
from PIL import Image

ROOT = pathlib.Path(__file__).resolve().parents[2]
OUT = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "web/src/assets/engravings"
SIZE = 2048


def grid(size=SIZE):
    y, x = np.mgrid[0:size, 0:size].astype(np.float32)
    return x / size, y / size  # 0…1


def smoothstep(edge0, edge1, value):
    t = np.clip((value - edge0) / (edge1 - edge0), 0, 1)
    return t * t * (3 - 2 * t)


def line_screen(tone, phase, period=7.0, softness=0.9):
    """Lines along `phase` (in pixels); each line's half-width grows with tone. Returns ink 0…1."""
    distance = np.abs((phase / period) % 1.0 - 0.5) * 2  # 0 at a line's centre, 1 between lines
    width = np.clip(tone, 0, 1) ** 0.9 * 0.92
    ink = 1 - smoothstep(width - softness / period, width + softness / period, distance)
    return ink * smoothstep(0.0, 0.04, tone)                    # untouched paper stays blank


def save(name, ink):
    alpha = (np.clip(ink, 0, 1) * 255).astype(np.uint8)
    image = Image.new("LA", alpha.shape[::-1], 255)
    image.putalpha(Image.fromarray(alpha))
    image = image.resize((1024, 1024), Image.LANCZOS)
    OUT.mkdir(parents=True, exist_ok=True)
    image.save(OUT / f"{name}.png", optimize=True)
    print("wrote", OUT / f"{name}.png")


def enso():
    """The ensō (mark.py), larger, in brush-hair lines that follow it round, inside a ring of fine rays."""
    sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
    import mark
    x, y = grid()
    cx, cy = 0.5, 0.5
    zoom = 1.3
    u, v = cx + (x - cx) / zoom, cy + (y - cy) / zoom
    figure = np.nan_to_num(mark.coverage(u, v, soft=0.002))
    tone = (0.5 + 0.4 * (mark.across(u, v) + 1) / 2) * figure
    radius = np.hypot(x - cx, y - cy)
    figure_ink = line_screen(tone, radius * SIZE, period=14) * np.clip(figure * 1.5, 0, 1)
    angle = np.arctan2(y - cy, x - cx)
    rays = 1 - smoothstep(0.05, 0.11, np.abs(np.sin(angle * 60)))
    ring = smoothstep(0.42, 0.44, radius) * (1 - smoothstep(0.47, 0.5, radius))
    save("enso", np.maximum(figure_ink, rays * ring * 0.7))


def echo():
    """Ripples spreading from a drop, the way a voice spreads through a room."""
    x, y = grid()
    cx, cy = 0.5, 0.56
    radius = np.hypot((x - cx), (y - cy) * 1.9)                     # foreshortened: a pool seen at an angle
    waves = np.cos(radius * 70 - 1.2) * np.exp(-radius * 3.2)
    tone = np.clip(0.26 - 0.8 * waves, 0, 1) * (1 - smoothstep(0.34, 0.44, radius))
    drop = np.exp(-(((x - cx) / 0.018) ** 2 + ((y - cy + 0.11) / 0.03) ** 2))
    phase = y * SIZE + 18 * waves * 4
    ink = line_screen(tone, phase, period=10)
    save("echo", np.maximum(ink, smoothstep(0.35, 0.6, drop)))


def vessel():
    """A thrown clay vessel, lit from the left: the lines are the throwing rings, curving around its body."""
    x, y = grid()
    cx, top, bottom = 0.5, 0.17, 0.84
    v = np.clip((y - top) / (bottom - top), 0, 1)
    # Profile: a flared lip, a narrow neck, a full belly and a small foot.
    radius = (0.105 + 0.03 * smoothstep(0.08, 0.0, v)                     # lip
              - 0.04 * np.exp(-((v - 0.14) / 0.07) ** 2)                  # neck
              + 0.17 * np.sin(np.pi * np.clip((v - 0.12) / 0.92, 0, 1)) ** 1.3   # belly
              - 0.05 * smoothstep(0.86, 1.0, v))                          # foot
    s = (x - cx) / radius
    body = (np.abs(s) < 1) * (y > top) * (y < bottom)
    roundness = np.sqrt(np.clip(1 - s ** 2, 0, 1))
    light = 0.5 + 0.5 * (s * 0.8 - 0.25 * roundness)                       # dark on the right, a highlight left of centre
    tone = (0.08 + 0.62 * np.clip(light, 0, 1) ** 1.3) * body
    rings = (y - 0.045 * radius / 0.27 * roundness) * SIZE                  # seen from slightly above, rings bow downward
    ink = line_screen(tone, rings, period=15)
    # The mouth, an ellipse of shadow; and the shadow the vessel casts on the table.
    mouth = ((x - cx) / 0.128) ** 2 + ((y - top) / 0.022) ** 2
    ink = np.maximum(ink, (1 - smoothstep(0.85, 1.0, mouth)) * line_screen(np.full_like(x, 0.75), x * SIZE * 0.3 + y * SIZE, period=7))
    ink = np.maximum(ink, smoothstep(0.75, 1.0, mouth) * (1 - smoothstep(1.0, 1.25, mouth)))
    ground = ((x - cx - 0.06) / 0.30) ** 2 + ((y - bottom) / 0.035) ** 2
    shadow = (1 - smoothstep(0.4, 1.0, ground)) * (y > bottom - 0.005) * 0.55
    ink = np.maximum(ink, line_screen(shadow, (x * 0.25 + y) * SIZE, period=8))
    save("vessel", ink)


def blossom():
    """A six-petalled guilloché rosette: two families of wavy rings twisting against each other, like a knot."""
    from PIL import ImageDraw
    big = SIZE
    image = Image.new("L", (big, big), 0)
    draw = ImageDraw.Draw(image)
    centre = big / 2
    rings = 46
    for family, twist in ((0, 1), (1, -1)):
        for index in range(rings):
            s = index / (rings - 1)
            points = []
            for step in range(0, 1441):
                theta = 2 * math.pi * step / 1440
                r = big * (0.10 + 0.27 * s + 0.055 * math.sin(6 * theta + twist * s * math.pi * 1.6))
                points.append((centre + r * math.cos(theta), centre + r * math.sin(theta)))
            strength = int(255 * (0.35 + 0.65 * math.sin(math.pi * s) ** 0.6))
            draw.line(points, fill=strength, width=3, joint="curve")
    save("blossom", np.asarray(image).astype(np.float32) / 255)


def wing():
    """A wing of engraved feathers fanned from one shoulder: long primaries behind, short coverts in front."""
    x, y = grid()
    px, py = 0.16, 0.86
    dx, dy = x - px, y - py
    ink = np.zeros_like(x)
    feathers = [(math.radians(-84 + k * 5.6), 0.78 - 0.026 * k, 0.050) for k in range(13)]   # primaries, back to front
    feathers += [(math.radians(-80 + k * 8.0), 0.44 - 0.012 * k, 0.046) for k in range(9)]   # coverts on top
    for angle, length, width in feathers:
        ux, uy = math.cos(angle), math.sin(angle)
        along = dx * ux + dy * uy
        across = -dx * uy + dy * ux
        t = np.clip(along / length, 0, 1)
        half = width * np.abs(np.sin(np.pi * np.clip(t * 0.9 + 0.1, 0, 1))) ** 0.55
        inside = (np.abs(across) < half) & (along > 0.02) & (along < length)
        # Barbs slant back from the shaft; darker toward the shoulder and the trailing edge.
        barbs = along * SIZE * 0.8 + np.abs(across) * SIZE * 1.3
        tone = 0.18 + 0.42 * (1 - t) + 0.28 * np.clip(across / np.maximum(half, 1e-3), 0, 1)
        feather = line_screen(np.clip(tone, 0, 1), barbs, period=10)
        shaft = (1 - smoothstep(0.0015, 0.0035, np.abs(across))) * (t < 0.95)
        edge = smoothstep(half - 0.005, half - 0.002, np.abs(across))
        feather = np.maximum(np.maximum(feather, shaft), edge)
        ink = np.where(inside, feather, ink)                        # each feather hides the ones behind it
    save("wing", ink)


def grain():
    """A tile of fine film grain, blended softly over coloured surfaces so flat colour feels printed."""
    rng = np.random.default_rng(3)
    values = np.clip(128 + rng.normal(0, 46, (256, 256)), 0, 255).astype(np.uint8)
    path = OUT.parent / "grain.png"
    Image.fromarray(values, "L").save(path, optimize=True)
    print("wrote", path)


if __name__ == "__main__":
    enso()
    echo()
    vessel()
    blossom()
    wing()
    grain()
