# Sayzen website

Updated 2026-12-23. Static HTML, CSS and a little JavaScript; no build step. Hosted on Vercel with `vercel.json` (clean URLs, strict CSP, font caching). Every file in this folder is served as it is, so `vercel.json` sends `/README.md` to the not-found page.

The rules for these pages are in `docs/agents/design.md`, under "What a screen may hold" and "Marketing site".

## Two looks

- **Homepage and privacy policy:** `style.css` and `landing.js` (the menu, the dictation demo, the feature windows), with the paintings and sounds in `assets/`. `lake-phone.webp` and `night-phone.webp` are the parts of the paintings a screen up to 600px wide shows (`lake.webp` cut to 1004px from x 588, `night.webp` to 1230px from x 113, WebP quality 85): cut them again when a painting, its size or its position on phones changes.
- **Docs, download and not found:** `styles.css`, whose tokens are the app's (`web/src/styles/accent.css` and `tokens.css`; change them together), `theme.js` (in `<head>`: light or dark and the accent, remembered in `localStorage`, following the system until chosen) and `site.js` (the accent popover and the light or dark button).

Everything holds at 390px wide with no horizontal scroll.

## Pages

- `index.html` – home
- `download.html` + `download.js` – the download link (the file itself, `github.com/edgetr/Sayzen/releases/latest/download/Sayzen.dmg`, so visitors never see the GitHub page; the version label comes from the newest release in `edgetr/Sayzen` that has the disk image, read from the GitHub API and cached for an hour) and the first-launch steps. `download.js` loads only on the download page; every visitor sees the Mac download
- `privacy.html`
- `docs.html` and `docs/**.html` – the app links to these exact paths
- `404.html`, `robots.txt`, `sitemap.xml`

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
