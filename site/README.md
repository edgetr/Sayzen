# Sayzen website

Updated 2026-12-09. Static HTML, CSS and a little JavaScript; no build step. Hosted on Vercel with `vercel.json` (clean URLs, strict CSP, font caching). Every file in this folder is served as it is, so `vercel.json` sends `/README.md` to the not-found page.

The rule for these pages is in `docs/agents/design.md` under "Marketing site": Sayzen's design language, the same as the Mac app's, on a web page.

## Design

- The tokens at the top of `styles.css` are the app's (`web/src/styles/accent.css` and `tokens.css`): neutral graphite paper, `surface`, `raised`, four ink steps, two hairlines and the five accents, in light and dark. Change them together.
- `<html data-theme data-accent>` sets light or dark and the accent; `theme.js` follows the system until the visitor chooses and remembers the choice. Graphite is the default; the order is Graphite, Ultramarine, Clay, Iris, Rose.
- The accent is used sparingly: the download buttons, the chosen swatch and appearance choice, links in long-form text. No accent bands, gradients, glow, grain, engravings or fake glass.
- Sections step between paper and `surface` with a hairline between them. Cards are `raised` with a 1px hairline and 12px corners; the download opener and the first doc card take the stronger hairline. Buttons, nav rows and segmented controls have 8px corners; swatches, tags and step numbers 4 to 6px.
- Sentence-case Geist at 400 to 600; Geist Mono for code, step numbers and timers. Headlines are larger than the app's (hero 42 to 64px, sections 30 to 40px). Body copy stays near 52ch.
- The top bar is a short centered cluster: Sayzen, Docs, Privacy, a single active-accent swatch button that opens a compact popover with the five accents, light or dark, and Download. The Appearance band on the homepage keeps all five swatches side by side. Same-page sections are a quiet column of five names at the right on wide screens. Docs keep their sidebar of plain rows and the previous/next links.
- The hero pairs the headline and Mac download directly with the live OLED-black notch stage (words fold into the acoustic waveform pill, the island grows with the answer, morphs to the compact timer and folds back) and the interactive dictation cleanup tray beneath it. Below the hero, a tabbed workflow showcase presents visual specimens for Dictation, Ask & Assistant, Coding Agents, Annotate, and Notes & Meetings. With `prefers-reduced-motion` the notch stage shows the finished answer without looping, the cleanup tray starts cleaned, and the FAQ and reveals open without motion.
- Download explains the first launch in written steps. The disk-image link and the GitHub version lookup stay.
- Windows is hidden until there is a Windows build again; the git history has the Windows version of these pages.
- Everything holds at 390px wide with no horizontal scroll.

## Pages

- `index.html` – home
- `download.html` + `download.js` – the download link (the file itself, `github.com/edgetr/Sayzen/releases/latest/download/Sayzen.dmg`, so visitors never see the GitHub page; the version label comes from the newest release in `edgetr/Sayzen` that has the disk image, read from the GitHub API and cached for an hour) and the first-launch steps. `download.js` loads deferred on the homepage and the download page; every visitor sees the Mac download
- `privacy.html`
- `docs.html` and `docs/**.html` – the app links to these exact paths
- `404.html`, `robots.txt`, `sitemap.xml`

Shared by every page: `theme.js` (in `<head>`: light/dark and the accent, remembered in `localStorage`, following the system until chosen) and `site.js` (accent popover and appearance controls, safe scroll reveals, workflow tabs, the hero notch stage and dictation cleanup sample).

The CSP allows no inline scripts or styles, including `style=""` attributes: keep all CSS in `.css` files and all scripts in `.js` files.

## Base URL

The site's address, `https://sayzen-app.vercel.app`, appears only in:

- each page's `<link rel="canonical">` and `<meta property="og:url">`
- `sitemap.xml`
- `robots.txt`

To move to a custom domain, replace it everywhere in this folder:

```sh
grep -rl 'https://sayzen-app.vercel.app' . | xargs sed -i '' 's#https://sayzen-app.vercel.app#https://example.com#g'
```

The app itself also links to `https://sayzen-app.vercel.app/docs/...`, so update it there too.

## Local preview

```sh
python3 -m http.server 4321
```

`http.server` doesn't apply `vercel.json`, so clean URLs such as `/docs/support` need the `.html` suffix locally (or use `vercel dev`).

## Fonts

Self-hosted variable woff2, latin and latin-ext subsets, from Fontsource: Geist (text and headings) and Geist Mono (code). Both are under the SIL Open Font License; see `fonts/OFL-*.txt`.
