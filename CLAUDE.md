@AGENTS.md

# Claude-specific notes

`AGENTS.md` above is shared with Codex, Gemini and opencode and stays provider-neutral. This part holds only what is specific to Claude Code: the Claude app and T3 Code both run it on this repo.

## Instruction files

- Claude Code loads `AGENTS.md` only through the import above, because this project has a `CLAUDE.md`. Keep every rule that all agents need in `AGENTS.md` or, for detail, in the `docs/agents/` file its "Read before you change" map points to. Those files are not imported: read the mapped file before changing what it covers.
- Claude's auto-memory is only for facts about this machine and session history. A rule every agent should follow goes in `AGENTS.md` (or its `docs/agents/` files), or Codex and Gemini threads in T3 will never see it.
- **No Codex from 2026-11-14:** the owner's Codex subscription has ended. Don't hand anything to Codex or GPT models (`delegate_task` with the `codex` provider, or the `codex` CLI): reviews, implementation, research, device walks and computer use go to Claude subagents, Claude delegates or your own tools. Older memories and docs that send work to Codex or Sol are history.

## Skills and commands

- `/ship`: commit, push and open or update the PR the owner's way. Runs only when invoked.
- `/code-review` and `/security-review`: the independent review must come from a reviewer that didn't write the code. Use a fresh Claude subagent (or a Claude `delegate_task` in T3).
- `/simplify`: cleanup pass after a feature lands.
- `unslop` (checked in under `.claude/skills/`, with the same copy for Codex under `.agents/skills/`; its source and licence are in its `SOURCE.md`), `frontend-design` and other generic design skills are subordinate to the design language in `docs/agents/design.md`. The marketing site uses the Mac app's language; on `site/`, follow the marketing site section, which says what a web page adds. When a skill disagrees (gradients, decorative dots, busy copy, glass, grain, engravings, section numbers, condensed all-caps), follow `docs/agents/design.md`.

## T3 Code

- T3 tools (`delegate_task`, `link_pull_request`, `t3_thread_launch`, previews) exist only when this runs inside T3, not in the Claude app. Don't assume them.
- Call `link_pull_request` for every PR you open or work on.
- T3 creates its own worktrees under `~/.t3/worktrees/`, separate from Claude Code's `.claude/worktrees/`. Remove a worktree and its local branch once its branch has merged or been pushed to `main`.
- For parallel work, give each delegated agent its own worktree (`isolation: "worktree"`). It starts from the last local commit, so commit what it needs first.
