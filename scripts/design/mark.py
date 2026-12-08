"""The Sayzen mark: an ensō, the zen circle drawn in one brush stroke, left open like a ring of sound.

The brush lands heavily near the top, sweeps anticlockwise round the left and bottom, and lifts away thin and
dry at the upper right, leaving a gap: weighted at one end, light at the other, the way an ensō is painted. Coordinates are fractions of a square canvas (0…1, y down). Used by engrave.py
(the Iris engraving); the icons are drawn by icon.py.
"""
import math

import numpy as np

CENTRE = (0.5, 0.5)
RADIUS = 0.255
START, SWEEP = -76.0, 318.0          # degrees, y down: from near the top, anticlockwise, ending at the upper right
STROKE = 0.068                       # the widest half-width, just after the brush lands


def half_width(t):
    """Half the stroke's width along it (t 0…1): a heavy landing that thins steadily to a dry tip."""
    t = np.clip(t, 0, 1)
    landing = 0.75 + 0.25 * np.clip(t / 0.06, 0, 1)                 # the first touch is a little rounder
    return STROKE * landing * (1 - 0.82 * np.power(t, 1.25))


def radius_at(t):
    """A hand's slight unevenness: the circle breathes a little as it goes round."""
    return RADIUS * (1 + 0.025 * np.sin(2.6 * np.pi * t + 0.4))


def _along(x, y):
    dx, dy = x - CENTRE[0], y - CENTRE[1]
    angle = (START - np.degrees(np.arctan2(dy, dx))) % 360     # anticlockwise on screen
    return angle / SWEEP, np.hypot(dx, dy)


def coverage(x, y, scale=1.0, soft=0.003):
    """0…1: how much of each point the stroke covers. `scale` widens it (for small sizes)."""
    t, r = _along(x, y)
    on = t <= 1
    t = np.clip(t, 0, 1)
    body = (1 - np.clip((np.abs(r - radius_at(t)) - half_width(t) * scale) / soft + 0.5, 0, 1)) * on
    caps = np.zeros_like(x)
    for end in (0.0, 1.0):                                       # round the two ends
        a = math.radians(START - SWEEP * end)
        rr = float(radius_at(end)); w = float(half_width(end)) * scale
        px, py = CENTRE[0] + rr * math.cos(a), CENTRE[1] + rr * math.sin(a)
        caps = np.maximum(caps, 1 - np.clip((np.hypot(x - px, y - py) - w) / soft + 0.5, 0, 1))
    return np.maximum(body, caps)


def across(x, y):
    """-1…1 across the stroke, inner edge to outer edge, for shading."""
    t, r = _along(x, y)
    t = np.clip(t, 0, 1)
    return np.clip((r - radius_at(t)) / np.maximum(half_width(t), 1e-4), -1, 1)


def svg_path(size=64.0, steps=96):
    """The stroke's outline as a filled SVG path."""
    outer, inner = [], []
    for i in range(steps + 1):
        t = i / steps
        a = math.radians(START - SWEEP * t)
        r, w = float(radius_at(t)), float(half_width(t))
        outer.append(((CENTRE[0] + (r + w) * math.cos(a)) * size, (CENTRE[1] + (r + w) * math.sin(a)) * size))
        inner.append(((CENTRE[0] + (r - w) * math.cos(a)) * size, (CENTRE[1] + (r - w) * math.sin(a)) * size))
    points = outer + inner[::-1]
    return "M" + "L".join(f"{x:.2f} {y:.2f}" for x, y in points) + "Z"
