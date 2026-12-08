Read this before publishing a release, building or delivering an app to the owner, or deploying the site. Part of the rules in [`AGENTS.md`](../../AGENTS.md), "Git, PRs and authority".

## Releases, site deploys and builds for the owner

- **Site deploys:** merging to `main` publishes the site. Pushed branch deployments get a login-protected preview. For a CLI deploy, run `vercel` from the repository root, where `.vercelignore` uploads only `site/`; it fails from inside `site/`.
- **Releases:** `node scripts/release.mjs` publishes the version in `Resources/Info.plist` (and `windows/Cargo.toml`, which must agree) as a release of `edgetr/Sayzen`, tagged at the commit it was built from, with the notes in `docs/releases/<version>.md`. Versions started again at 1.0.0 on 2026-12-08, and every release stays. It publishes only from a `main` that is exactly `origin/main` and a version with no tag yet. A release can also carry `dist/windows/Sayzen-<version>-setup.exe`, signed for the Windows updater and attached beside the Mac assets in the shared appcast, but there is no Windows machine to build it on now, so releases are for the Mac only and the website hides its Windows download. Publishing a release is outward-facing. Run `node scripts/release.mjs --dry-run` freely, but publish only when the owner says to.
- **Builds for the owner go through the in-app updater,** so every change also tests the update flow.
  - `node scripts/test-update.mjs` builds a signed test update numbered above the installed one (1.0.0 → 1.0.0.1 → …), serves it from `127.0.0.1`, and points the installed Sayzen at that feed (`defaults write com.sayzen.mac SUFeedURL …`). The owner then chooses Check for Updates… and installs it. Nothing is published.
  - Once the change has merged, run `node scripts/test-update.mjs --clean`, which deletes the test build and points Sayzen back at the real feed.
  - Use `scripts/install-app.sh` only for a first install or when the updater itself is broken.
