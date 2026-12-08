Read this before publishing a release, building or delivering an app to the owner, or deploying the site. Part of the rules in [`AGENTS.md`](../../AGENTS.md), "Git, PRs and authority".

## Releases, site deploys and builds for the owner

- **Site deploys:** merging to `main` publishes the site. Pushed branch deployments get a login-protected preview. For a CLI deploy, run `vercel` from the repository root, where `.vercelignore` uploads only `site/`; it fails from inside `site/`.
- **Releases:** a release can also carry `dist/windows/Sayzen-<version>-setup.exe`, signed for the Windows updater and attached beside the Mac assets in the shared appcast. Build it locally with `scripts/windows/build.ps1`; absence keeps the Mac-only release path. The release script publishes only from a `main` that is exactly `origin/main` and a version with no tag yet, and keeps the newest three releases plus, when none of those has it, the newest one with `Sayzen-Setup.exe`: the website's Windows download fetches that file. Publishing a release is outward-facing. Run `node scripts/release.mjs --dry-run` freely, but publish only when the owner says to.
- **Builds for the owner go through the in-app updater,** so every change also tests the update flow.
  - `node scripts/test-update.mjs` builds a signed test update numbered above the installed one (1.0.0 → 1.0.0.1 → …), serves it from `127.0.0.1`, and points the installed Sayzen at that feed (`defaults write com.sayzen.mac SUFeedURL …`). The owner then chooses Check for Updates… and installs it. Nothing is published.
  - Once the change has merged, run `node scripts/test-update.mjs --clean`, which deletes the test build and points Sayzen back at the real feed.
  - Use `scripts/install-app.sh` only for a first install or when the updater itself is broken.
