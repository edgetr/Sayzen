# Sayzen icon set: the brush wave

Sayzen's own mark, drawn entirely in code; no image generator or third-party artwork is involved.

The mark is a still wave painted in brush strokes: a voice at rest. Nine tapered strokes stand side by side,
tallest near the middle and fading out to either side; the middle one is Iris (`#8b80f9`), the rest ink
(`#17181c`), on warm paper (`#f1f0ec`) with fine grain, in the same engraved, flat-colour manner as Edgetr and
FitLink (`scripts/design/icon.py`). Sizes too small to hold nine strokes (64 px and under, the favicon, the
interface's sidebar, the menu bar) paint five heavier ones at full strength.

The app icon is the glass wave, in the macOS 27 (Golden Gate) manner: each stroke is its own sliver of Liquid
Glass with a crisp rim, over the grained paper. It lives in two Icon Composer documents, `Sayzen.icon` (nine
strokes) and `Sayzen-small.icon` (five, for 64 px and under), each with a dark appearance (paper `#121316`, ink
`#ecebe6`, Iris `#a59cff`) and a tinted one in which the ink strokes turn white for the system to tint. The
iconset is rendered from them by Apple's `ictool` (Xcode's Icon Composer) at design generation 27, so the
generator needs Xcode 27. The bundle still carries `AppIcon.icns`: `scripts/build-app.sh` ships no
`Assets.car`, so the dark and tinted appearances are in the documents but not yet in the app. The favicons and
`apple-touch-icon.png` stay flat drawings.

The ensō (`scripts/design/mark.py`) stays an engraving for the Mac app. It is no longer the icon, and the
marketing site in `site/` does not use it.

Regenerate everything, and copy it into place, with:

    python3 scripts/design/icon.py

| File | Purpose | Copied to |
| --- | --- | --- |
| `Sayzen.icon/`, `Sayzen-small.icon/` | Icon Composer documents: the glass wave, large and small | |
| `app-icon-1024.png` | App icon master on Apple's 1024 grid, with its shadow | |
| `previews/` | The large icon in the dark, clear and tinted appearances, for review | |
| `Sayzen.iconset/`, `Sayzen.icns` | macOS icon, 16–512 pt at 1× and 2× | `Resources/Sayzen.iconset` (the Windows engine compiles its 32 pt @2x PNG in), `Resources/AppIcon.icns` |
| `TrayIcon.png` | Menu-bar template image, 22 pt at 2× | `Resources/TrayIcon.png` |
| `favicon/favicon.svg` | Vector favicon | `site/favicon.svg` |
| `favicon/favicon.ico` | 16, 32 and 48 px PNGs in an ICO | `site/favicon.ico` |
| `favicon/apple-touch-icon.png` | 180 px, square (iOS rounds it) | `site/apple-touch-icon.png` |
| `favicon/favicon-*.png` | Flat web sizes 16–512 | |

The glass tile is also written to `site/icon-384.webp` (the site's app icon) and to
`web/src/assets/icon.png` (the interface's sidebar and About icon).
