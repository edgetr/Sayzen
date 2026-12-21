# Sayzen icon set: the brush wave

Sayzen's own mark, drawn entirely in code; no image generator or third-party artwork is involved.

The mark is a still wave painted in five tapered brush strokes. The middle stroke is Iris (`#8b80f9`), the
rest ink (`#17181c`), on warm paper (`#f1f0ec`). The macOS icon uses the same artwork as the sidebar at every
resolution because the Dock can shrink even the largest representation to a small tile.

The Icon Composer document `Sayzen.icon` has a dark appearance (paper `#121316`, ink
`#ecebe6`, Iris `#a59cff`) and a tinted one in which the ink strokes turn white for the system to tint. The
generator uses Xcode 27’s `ictool` to render the default appearance into `AppIcon.icns`. The dark and tinted
appearances are previews only. The SVG favicon and monochrome menu-bar template use the same stroke outlines.

The ensō (`scripts/design/mark.py`) stays an engraving for the Mac app. It is no longer the icon, and the
marketing site in `site/` does not use it.

With Pillow, NumPy and Xcode 27 installed, run the following command from the repository root.

    python3 scripts/design/icon.py

| File | Purpose | Copied to |
| --- | --- | --- |
| `Sayzen.icon/` | Icon Composer document for all sizes | |
| `app-icon-1024.png` | App icon master on Apple's 1024 grid, with its shadow | |
| `previews/` | The large icon in the dark, clear and tinted appearances, for review | |
| `Sayzen.iconset/`, `Sayzen.icns` | macOS icon, 16–512 pt at 1× and 2× | `Resources/Sayzen.iconset` (the Windows engine compiles its 32 pt @2x PNG in), `Resources/AppIcon.icns` |
| `TrayIcon.png` | Menu-bar template image, 22 pt at 2× | `Resources/TrayIcon.png` |
| `favicon/favicon.svg` | Vector favicon | `site/favicon.svg` |
| `favicon/favicon.ico` | 16, 32 and 48 px PNGs in an ICO | `site/favicon.ico` |
| `favicon/apple-touch-icon.png` | 180 px, square (iOS rounds it) | `site/apple-touch-icon.png` |
| `favicon/favicon-*.png` | Web sizes 16–512 | |

The same tile supplies `site/icon-384.webp` and `web/src/assets/icon.png`. Regeneration also updates the
native icon sizes and hashes in `Resources/asset-manifest.json`.
