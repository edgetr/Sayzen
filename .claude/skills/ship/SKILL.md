---
name: ship
description: Commit and publish Sayzen changes the owner's way: onto the open PR by default, or straight to main when told "push to main". Use when the owner asks to commit, push, open or update a PR, or ship the current work.
disable-model-invocation: true
---

# Shipping Sayzen changes

The rules are in the root `AGENTS.md` ("Git, PRs and authority"), with releases, site deploys and builds for the owner in `docs/agents/releases.md` and the checks in `docs/agents/verification.md`. This skill is the sequence.

## 1. Pick the target

- **The owner said "push to main":** commit on `main` and `git push origin main`. No branch, no PR. Skip to step 3.
- **Otherwise, look for an open PR:** `gh pr list --repo edgetr/Sayzen --author @me --state open`.
  - If one is open, check out its branch, pull, and add commits there. Stack onto it rather than opening another PR, even when the new change is on a different topic; update the PR title and body to cover everything in it.
  - If none is open, `git switch main && git pull`, then create a descriptive branch such as `app/…`, `site/…`, `docs/…` or `fix/…`.
  - Before branching, delete local branches whose remote is gone. GitHub deletes the head branch on merge, and `fetch.prune` is on, so these are usually merged leftovers; `git branch -vv | grep ': gone]'` lists them. A squash-merged branch needs `git branch -D`, so check each one first:
    1. Its merged PR: `gh pr list --repo edgetr/Sayzen --state merged --head <branch> --json number,headRefOid`.
    2. Its tip is that PR's head or an ancestor of it: `git fetch origin pull/<n>/head`, then `git merge-base --is-ancestor <branch> <headRefOid>`.
    3. No open PR uses it: `gh pr list --repo edgetr/Sayzen --state open` with `--head <branch>`, then with `--base <branch>`, both empty.

    When all three hold, `git branch -D <branch>`. Keep anything else and report it.

## 2. Check before committing

1. `git status` and `git diff --stat`. Stage only this task's files by name; leave unrelated work alone.
2. Read `git diff --cached` in full and check for:
   - secrets: API keys, tokens, the Sparkle private key or an exported key file, signing certificates;
   - personal data: real dictation or history, screenshots with private content, paths that copy user data;
   - generated output that must not be committed: `Resources/Web/app/`, `dist/`, `release/`, `.build/`, `node_modules/`, `__pycache__/`;
   - material from another app (copied bundles, strings, sounds, icons, captured references);
   - whitespace errors (`git diff --cached --check`).
3. Run the checks that match the change:
   - Swift: `swift build && swift test`.
   - Interface: `cd web && npx tsc --noEmit -p . && npm run build`.
   - Notch, pill or toasts: also `node dev/overlay-scenes.mjs` against `npx vite --port 5173`.
   - Packaging or signing: also `scripts/build-app.sh` and `python3 scripts/verify-package.py`.
   - Docs-only changes need none.

   Report failures; don't commit around them.

## 3. Commit and push

- The commit author is `g.egesuren@gmail.com`; the repo config already sets it, so don't touch global Git settings.
- Write a short, imperative subject line. The body says why.
- Push the branch (`git push -u origin <branch>`), or `main` in push-to-main mode.

## 4. PR

- **New PR:** `gh pr create --repo edgetr/Sayzen --base main` with a summary of what changed and what was verified, including what was *not* checked in the real app.
- **Existing PR:** after pushing, refresh the body if the scope grew.
- **In T3 Code:** call `link_pull_request` with the PR URL.
- **Merging:** don't merge unless the owner asks. If they do, merge with `gh pr merge <n> --squash`; the repo deletes the remote branch automatically. Then switch back to `main`, pull, remove the branch's worktree if it had one and it is clean, and delete the local branch with `git branch -D` after the checks in step 1. Keep and report a branch that fails them, or a worktree with uncommitted work.

Never change repository visibility, and never publish a release (`scripts/release.mjs` without `--dry-run`) unless the owner says to.
