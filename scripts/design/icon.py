#!/usr/bin/env python3
"""Sayzen's icons: the app icon, the website icons and favicon, the menu-bar icon.

The mark is a still wave painted in brush strokes: nine tapered strokes, tallest near the middle, fading out to
either side, the one in the middle in Iris. Small sizes (64 px and under, the favicon, the menu bar) paint five
heavier strokes, all at full strength. Ink on warm paper with fine grain, in the Edgetr and FitLink manner.

The app icon is the glass wave, in the macOS 27 manner: each stroke is its own sliver of Liquid Glass on the
paper tile. It is written as two Icon Composer documents (Sayzen.icon, and Sayzen-small.icon for 64 px and
under), each with a dark appearance and a tinted one, and the iconset is rendered from them by Apple's ictool at
design generation 27. The favicons and apple-touch-icon stay flat drawings, since a browser shows no glass.

    python3 scripts/design/icon.py      # writes assets/brand/sayzen-brush and copies into Resources, site and web
"""
import json
import math
import pathlib
import shutil
import struct
import subprocess

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

ROOT = pathlib.Path(__file__).resolve().parents[2]
BRAND = ROOT / "assets/brand/sayzen-brush"
N = 2048
PAPER = (241, 240, 236)
INK = (23, 24, 28)
IRIS = (139, 128, 249)
DARK_PAPER, DARK_INK, DARK_IRIS = (18, 19, 22), (236, 235, 230), (165, 156, 255)
ICTOOL = pathlib.Path("/Applications/Xcode.app/Contents/Applications/Icon Composer.app/Contents/Executables/ictool")
GLASS_ZOOM = {False: 1.08, True: 0.9}   # the strokes' scale on the glass tile, large and small


def hexcolor(rgb):
    return "#%02x%02x%02x" % rgb


def strokes(small):
    """The brush strokes on a 1024 canvas, as (closed outline, colour, opacity)."""
    count, step, width = (5, 136, 92) if small else (9, 62, 38)
    middle = (count - 1) / 2
    result = []
    for i in range(count):
        u = (i - middle) / middle
        bell = math.cos(u * math.pi / 2) ** 1.3
        if small:
            height = (230, 440, 640, 440, 230)[i]
            top = 512 - height / 2
            half = width / 2
        else:
            height = 90 + 470 * bell * (0.62 + 0.38 * abs(math.cos(i * 1.25)))
            top = 512 - height / 2 - 14 * math.sin(i * 0.9)       # the strokes don't share a centre line, as painted
            half = width * (0.72 + 0.28 * bell) / 2
        x, bottom, reach = 512 + (i - middle) * step, top + height, half * 1.25
        # Two cubic curves, down one side and up the other: pointed at both ends, full a little above the middle.
        right = ((x, top), (x + reach, top + height * 0.22), (x + reach, bottom - height * 0.3), (x, bottom))
        left = ((x, bottom), (x - reach, bottom - height * 0.3), (x - reach, top + height * 0.22), (x, top))
        outline = bezier(right) + bezier(left)[1:]
        is_middle = i == middle
        opacity = 1.0 if small or is_middle else 0.4 + 0.6 * bell
        result.append((outline, IRIS if is_middle else INK, opacity))
    return result


def bezier(points, samples=96):
    (x0, y0), (x1, y1), (x2, y2), (x3, y3) = points
    out = []
    for k in range(samples + 1):
        t = k / samples
        a, b, c, d = (1 - t) ** 3, 3 * (1 - t) ** 2 * t, 3 * (1 - t) * t * t, t ** 3
        out.append((a * x0 + b * x1 + c * x2 + d * x3, a * y0 + b * y1 + c * y2 + d * y3))
    return out


def squircle(size, inset):
    """Apple's continuous-corner tile, as a superellipse, anti-aliased."""
    y, x = np.mgrid[0:size, 0:size].astype(np.float32) / size
    half = 0.5 - inset
    r = ((np.abs(x - 0.5) / half) ** 5 + (np.abs(y - 0.5) / half) ** 5) ** 0.2
    edge = 1.5 / (half * size)
    t = np.clip((r - (1 - edge)) / (2 * edge), 0, 1)
    return 1 - t * t * (3 - 2 * t)


def coverage(outline, box, zoom=1.0):
    """One stroke's coverage at N×N, drawn at 2× and reduced. `box` is the square (x, y, side) the 1024 canvas maps to."""
    big = N * 2
    ox, oy, side = (v * big for v in box)
    scale = side / 1024 * zoom
    mask = Image.new("L", (big, big), 0)
    ImageDraw.Draw(mask).polygon([(ox + side / 2 + (px - 512) * scale, oy + side / 2 + (py - 512) * scale)
                                  for px, py in outline], fill=255)
    return np.asarray(mask.resize((N, N), Image.LANCZOS), np.float32) / 255


def tile(small, inset, shadow=False, grain=True, zoom=1.0):
    """The strokes on a flat paper tile, as RGBA at N×N. Without an inset the tile is the whole square."""
    side = 1 - 2 * (inset or 0)
    box = (inset or 0, inset or 0, side)
    rgb = np.ones((N, N, 3), np.float32) * np.array(PAPER, np.float32) / 255
    if grain:
        rgb = np.clip(rgb + np.random.default_rng(5).normal(0, 0.022, (N, N))[..., None], 0, 1)
    for outline, colour, opacity in strokes(small):
        a = (coverage(outline, box, zoom) * opacity)[..., None]
        rgb = rgb * (1 - a) + np.array(colour, np.float32) / 255 * a
    alpha = squircle(N, inset) if inset is not None else np.ones((N, N), np.float32)
    image = Image.fromarray((np.dstack([rgb, alpha]) * 255).astype(np.uint8), "RGBA")
    if not shadow:
        return image
    # The soft shadow macOS icons carry beneath the tile.
    shade = Image.fromarray((alpha * 255 * 0.30).astype(np.uint8)).filter(ImageFilter.GaussianBlur(N * 0.018))
    shadow_layer = Image.new("RGBA", (N, N), (12, 12, 16, 255))
    shadow_layer.putalpha(shade)
    canvas = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    canvas.alpha_composite(shadow_layer, (0, int(N * 0.012)))
    canvas.alpha_composite(image)
    return canvas


def save(image, path, size):
    path.parent.mkdir(parents=True, exist_ok=True)
    out = image.resize((size, size), Image.LANCZOS)
    if path.suffix == ".webp":
        out.save(path, "WEBP", quality=92, method=6)
    else:
        out.save(path, optimize=True)


def tray():
    """Menu-bar template: the five small strokes in black on transparent, filling the height at 22 points."""
    size, canvas, zoom = 44, 512, 1.3
    mask = Image.new("L", (canvas * 2, canvas * 2), 0)
    draw = ImageDraw.Draw(mask)
    for outline, _, _ in strokes(small=True):
        draw.polygon([((512 + (px - 512) * zoom) * canvas * 2 / 1024, (512 + (py - 512) * zoom) * canvas * 2 / 1024)
                      for px, py in outline], fill=255)
    image = Image.new("LA", (canvas * 2, canvas * 2), 0)
    image.putalpha(mask)
    return image.resize((size, size), Image.LANCZOS)


def favicon_svg():
    """The small mark on a 64 tile, scaled in a little from the edge as the PNG favicons are."""
    paths = []
    for outline, colour, _ in strokes(small=True):
        points = " ".join(f"{(512 + (x - 512) * 0.84) / 16:.2f} {(512 + (y - 512) * 0.84) / 16:.2f}" for x, y in outline[::4] + [outline[-1]])
        paths.append(f'<path d="M{points}Z" fill="{hexcolor(colour)}"/>')
    return ('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">'
            f'<rect width="64" height="64" rx="15" fill="{hexcolor(PAPER)}"/>{"".join(paths)}</svg>\n')


def svg_strokes(small, middle, dark):
    """The ink strokes (middle=False) or the Iris stroke (middle=True) as a full-canvas SVG layer."""
    zoom, paths = GLASS_ZOOM[small], []
    for outline, colour, opacity in strokes(small):
        if (colour == IRIS) != middle:
            continue
        colour = (DARK_IRIS if middle else DARK_INK) if dark else colour
        points = " ".join(f"{512 + (x - 512) * zoom:.1f} {512 + (y - 512) * zoom:.1f}" for x, y in outline[::2] + [outline[-1]])
        paths.append(f'<path d="M{points}Z" fill="{hexcolor(colour)}" opacity="{opacity:.2f}"/>')
    return ('<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">'
            f'{"".join(paths)}</svg>\n')


def grain_layer(dark):
    """Fine grain for the paper, as its own non-glass layer under the strokes (never on the glass itself)."""
    rng = np.random.default_rng(7 if dark else 5)
    alpha = np.clip(np.abs(rng.normal(0, 1, (1024, 1024))) * (22 if dark else 16), 0, 255).astype(np.uint8)
    shade = np.full((1024, 1024), 255 if dark else 20, np.uint8)
    return Image.fromarray(np.dstack([shade, shade, shade, alpha]), "RGBA")


def srgb(rgb):
    return "srgb:" + ",".join(f"{c / 255:.5f}" for c in rgb) + ",1.00000"


def icon_document(small, path):
    """An Icon Composer document: the Iris stroke and the ink strokes as two glass groups over grained paper."""
    shutil.rmtree(path, ignore_errors=True)
    (path / "Assets").mkdir(parents=True)
    for name, middle in (("iris-stroke", True), ("ink-strokes", False)):
        (path / f"Assets/{name}.svg").write_text(svg_strokes(small, middle, dark=False))
        (path / f"Assets/{name}-dark.svg").write_text(svg_strokes(small, middle, dark=True))
    grain_layer(False).save(path / "Assets/grain.png", optimize=True)
    grain_layer(True).save(path / "Assets/grain-dark.png", optimize=True)

    def layer(name, tinted_white=False):
        entry = {"name": name, "glass": True,
                 "image-name-specializations": [{"value": f"{name}.svg"}, {"appearance": "dark", "value": f"{name}-dark.svg"}]}
        if tinted_white:   # ink would vanish under a tint, so the strokes turn white and the system tints them
            entry["fill-specializations"] = [{"appearance": "tinted", "value": {"solid": srgb((255, 255, 255))}}]
        return entry

    def group(name, layers, shadow, refract=0.0):
        return {"name": name, "layers": layers, "lighting": "individual", "specular": "inside",
                "shadow": {"kind": "neutral", "opacity": shadow},
                "translucency": {"enabled": False, "value": 0}, "blur": {"enabled": False, "value": 0},
                "refractivity": {"enabled": refract > 0, "depth": refract, "strength": refract}}

    paper = {"name": "Paper", "lighting": "combined", "specular": False, "shadow": {"kind": "none", "opacity": 0},
             "layers": [{"name": "grain", "glass": False, "opacity": 0.5, "image-name-specializations": [
                 {"value": "grain.png"}, {"appearance": "dark", "value": "grain-dark.png"}]}]}
    document = {
        "features": ["refractivity"],
        "fill-specializations": [{"value": {"solid": srgb(PAPER)}}, {"appearance": "dark", "value": {"solid": srgb(DARK_PAPER)}}],
        "groups": [group("Iris stroke", [layer("iris-stroke")], 0.45, refract=0.3),
                   group("Ink strokes", [layer("ink-strokes", tinted_white=True)], 0.3), paper],
        "supported-platforms": {"squares": "shared"},
    }
    (path / "icon.json").write_text(json.dumps(document, indent=2) + "\n")


def render(document, size, rendition="Default"):
    """The document as macOS 27 draws it, by Apple's ictool (Xcode's Icon Composer), as RGBA at size×size."""
    if not ICTOOL.exists():
        raise SystemExit(f"ictool not found at {ICTOOL}; install Xcode 27 with Icon Composer")
    out = BRAND / ".render.png"
    subprocess.run([str(ICTOOL), str(document), "--export-image", "--output-file", str(out), "--platform", "macOS",
                    "--rendition", rendition, "--width", str(size), "--height", str(size), "--scale", "1",
                    "--design-generation", "27"], check=True, capture_output=True)
    image = Image.open(out).convert("RGBA")
    out.unlink()
    return image


def glass_tile(document, inset, shadow=False):
    """The rendered glass tile at N×N, inside `inset` of the square, with the soft macOS shadow if asked."""
    side = round(N * (1 - 2 * inset))
    canvas = Image.new("RGBA", (N, N), (0, 0, 0, 0))
    art = render(document, side)
    offset = (N - side) // 2
    if shadow:
        alpha = np.zeros((N, N), np.float32)
        alpha[offset:offset + side, offset:offset + side] = np.asarray(art.getchannel("A"), np.float32) / 255
        shade = Image.fromarray((alpha * 255 * 0.30).astype(np.uint8)).filter(ImageFilter.GaussianBlur(N * 0.018))
        shadow_layer = Image.new("RGBA", (N, N), (12, 12, 16, 255))
        shadow_layer.putalpha(shade)
        canvas.alpha_composite(shadow_layer, (0, int(N * 0.012)))
    canvas.alpha_composite(art, (offset, offset))
    return canvas


def ico(pngs, path):
    """An ICO container that holds PNG images as they are."""
    data = [(size, (BRAND / f"favicon/favicon-{size}.png").read_bytes()) for size in pngs]
    offset = 6 + 16 * len(data)
    entries = []
    for size, blob in data:
        entries.append(struct.pack("<BBBBHHII", size, size, 0, 0, 1, 32, len(blob), offset))
        offset += len(blob)
    path.write_bytes(struct.pack("<HHH", 0, 1, len(data)) + b"".join(entries) + b"".join(blob for _, blob in data))


def main():
    # macOS: the glass wave, from its Icon Composer documents, inside Apple's 1024 grid (824 points of tile).
    large_doc, small_doc = BRAND / "Sayzen.icon", BRAND / "Sayzen-small.icon"
    icon_document(False, large_doc)
    icon_document(True, small_doc)
    app_large = glass_tile(large_doc, inset=100 / 1024, shadow=True)
    app_small = glass_tile(small_doc, inset=100 / 1024, shadow=True)
    save(app_large, BRAND / "app-icon-1024.png", 1024)
    for rendition in ("Dark", "ClearLight", "TintedDark"):   # previews of the other appearances, for review
        save(render(large_doc, 1024, rendition), BRAND / f"previews/app-icon-{rendition.lower()}.png", 512)
    iconset = BRAND / "Sayzen.iconset"
    for points in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            pixels = points * scale
            source = app_small if pixels <= 64 else app_large
            save(source, iconset / f"icon_{points}x{points}{'@2x' if scale == 2 else ''}.png", pixels)
    subprocess.run(["iconutil", "--convert", "icns", "--output", str(BRAND / "Sayzen.icns"), str(iconset)], check=True)

    # The web: a full tile with a hairline inset, five strokes where small, nine where large.
    web_small = tile(small=True, inset=1 / 64, grain=False, zoom=0.84)
    web_large = tile(small=False, inset=1 / 64)
    for size in (16, 32, 48, 64, 96):
        save(web_small, BRAND / f"favicon/favicon-{size}.png", size)
    for size in (192, 384, 512):
        save(web_large, BRAND / f"favicon/favicon-{size}.png", size)
    ico((16, 32, 48), BRAND / "favicon/favicon.ico")
    (BRAND / "favicon/favicon.svg").write_text(favicon_svg())
    save(tile(small=False, inset=None), BRAND / "favicon/apple-touch-icon.png", 180)   # iOS rounds it itself
    tray().save(BRAND / "TrayIcon.png", optimize=True)

    # Copy into place.
    shutil.copy(BRAND / "Sayzen.icns", ROOT / "Resources/AppIcon.icns")
    shutil.rmtree(ROOT / "Resources/Sayzen.iconset", ignore_errors=True)
    shutil.copytree(iconset, ROOT / "Resources/Sayzen.iconset")
    shutil.copy(BRAND / "TrayIcon.png", ROOT / "Resources/TrayIcon.png")
    shutil.copy(BRAND / "favicon/favicon.ico", ROOT / "site/favicon.ico")
    shutil.copy(BRAND / "favicon/favicon.svg", ROOT / "site/favicon.svg")
    shutil.copy(BRAND / "favicon/apple-touch-icon.png", ROOT / "site/apple-touch-icon.png")
    # The site's app icon and the interface's sidebar show the glass tile, as the Dock does.
    save(glass_tile(large_doc, inset=1 / 64), ROOT / "site/icon-384.webp", 384)
    save(glass_tile(small_doc, inset=4 / 128), ROOT / "web/src/assets/icon.png", 128)   # shown at 28 pt in the sidebar
    print("wrote", BRAND, "and copied into Resources, site and web")


if __name__ == "__main__":
    main()
