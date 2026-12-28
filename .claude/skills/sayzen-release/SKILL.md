---
name: sayzen-release
description: Release or verify Sayzen for Mac, deliver a private updater build, or ship the Sayzen site or shared notes service. Use for Sayzen release requests, including a ready PR. Ordinary commits and PR creation use the project's ship workflow.
---

# Sayzen release

Use the matching worktree of `edgetr/Sayzen`. Confirm the remote and read current project instructions before acting. If invoked without a clear target, inspect and report candidates. A status check is read-only. For a dry run, isolate any generated changes and skip external writes, including notarization. Use only the merge, publication, deployment or installation authority in the request.

## Select the source

Check branch, status, worktrees, the requested PR's base, head SHA, files, approvals and checks. Compare the proposed release with the last published build as well as the PR diff. Flag unrelated changes before including them. For a release from main leave open PRs alone. Prepare any needed version and notes changes before final PR verification. For a requested merge, verify the exact head, follow project merge rules, confirm the resulting main SHA and rerun affected checks if the source changed. After a merge, follow the global "Clean up after merges" rule.

Before publishing, check for an existing tag, draft, release and in-flight upload. Use a clean checkout of the intended pushed main commit. Preserve local edits. Keep signing material private. If a step is interrupted, reconcile existing receipts and artifacts before retrying. Never replace an existing public version in place.

Read `AGENTS.md`, `docs/agents/releases.md`, `docs/agents/verification.md`, `docs/agents/accounts.md` and `scripts/release.mjs`. Use public origin, never the archive remote. Squash a ready PR only when asked. The owner handles outside contributions. Land version preparation with the requested change using the project's PR workflow.

## Route the changes

- Engine, bundled interface, resources, packaging or updater changes can require a desktop update. Run `swift build && swift test` for the engine and `(cd web && npx tsc --noEmit -p . && npm run build)` for the interface. For Windows engine changes run `(cd windows && cargo test)`. For release logic run `node scripts/test-release.mjs`. Skip desktop publishing for standalone docs, tests, site or server changes.
- For `site/`, a merge to main publishes the site. Verify Vercel project `sayzen` reaches READY on the correct SHA, then check the affected routes and actual download on `https://sayzen-app.vercel.app` or its confirmed replacement. A manual Vercel deploy runs from the repository root.
- For `web/convex/`, run `(cd web && npm run test:convex)`. Check the actual deployment and Clerk issuer used by the built app. The documented development service and a production cutover are separate. Only deploy to a confirmed, authorized target from `web/` per the accounts guide. Check compatible share and access behavior before rolling out a dependent client. Report whether a client update is needed.
- A private build for the owner uses `node scripts/test-update.mjs` on the intended Mac. This changes the installed app's feed to localhost. Verify the offered build and distinguish an offer from a completed installation. After merge use `node scripts/test-update.mjs --clean` and confirm the production feed is restored. Reserve `scripts/install-app.sh` for first install or a broken updater.

## Publish the Mac release

1. Align both bundle versions in `Resources/Info.plist` and the package version in `windows/Cargo.toml` to the same fresh x.y.z. Check both platforms even for Mac-only releases. The Mac script can succeed while the Windows version still lags. Update the applicable lockfile and write user-facing `docs/releases/<version>.md`. Check version and notes in the landed source.
2. Check Developer ID, Sparkle key and notary profile (`sayzen-notary` or `SAYZEN_NOTARY_PROFILE`). Disable development bridge and diagnostics flags. Inspect `dist/windows/` first. The script automatically includes a matching setup EXE. Default to Mac only per the guide and use an isolated build directory if an unintended installer is present.
3. Run `node scripts/release.mjs --dry-run` and inspect `release/`. This skips notarization and main checks. Use `--dry-run --notarize` only for requested Apple submission testing. On clean `main` exactly matching `origin/main`, run `node scripts/release.mjs` for the authorized release. Confirm notarization, stapling and Gatekeeper checks for the app and DMG.
4. Verify GitHub tag `v<version>` resolves to the source SHA. Fetch `releases/latest/download/appcast.xml` from the public repo, check the new Mac entry, notes, version, length and Sparkle signature against the downloaded `Sayzen-<version>.zip`. Compare the ZIP and stable `Sayzen.dmg` download with the final local artifacts. Confirm the extracted app's identity and feed URL.

Report the PR and SHA, version, release link, checked downloads and updater status, site and service results or skips, and any untested installed behavior.
