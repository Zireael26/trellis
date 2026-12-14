# core-rules / hooks

Canonical shell implementations of the spec in `../hooks.md`. Portable
inheritance links these files into `.claude/hooks/` and renders
`.claude/settings.local.json`; the Codex twins and rendered hook manifest live
under `.codex/`. The direct-copy settings manifests remain canonical legacy
surfaces.

## Scripts

**Tier 1 — fast-local (every turn)**

| Script | Event | Origin |
|---|---|---|
| `block-destructive.sh` | PreToolUse (Bash) | upstream, extended |
| `pr-gate-shiftleft.sh` | PreToolUse (Bash, `gh pr create`) | new |
| `skill-preload-guard.sh` | PreToolUse (Skill) | new |
| `skill-slash-guard.sh` | UserPromptExpansion (slash command) | new |
| `reread-guard.sh` | PreToolUse (Edit/Write/MultiEdit); no Claude route since 1.7.0 N-RG, kept for the parity corpus (Codex, antigravity and Pi run their own) | new |
| `state-guard.sh` | PreToolUse (Edit/Write/MultiEdit; Claude: denies only writes into the `$TRELLIS_HOME/state` stores) | new |
| `post-edit-verify.sh` | PostToolUse (Edit/Write/MultiEdit) | upstream, extended |
| `slop-tripwire.sh` | PostToolUse (Edit/Write/MultiEdit) | new |
| `track-read.sh` | PostToolUse (Read/Write/Edit/MultiEdit); no Claude route since 1.7.0 N-RG, as `reread-guard.sh` | new |
| `session-start.sh` | SessionStart (the one registered command; dispatches `session-context.sh` and `post-compact-context.sh` by source) | new |
| `session-context.sh` | SessionStart (startup/resume, via `session-start.sh`) | new |
| `save-context-log.sh` | PreCompact | new |
| `post-compact-context.sh` | SessionStart (compact, via `session-start.sh`) | new |
| `env-echo.sh` | SessionStart (environment probe) | new |
| `core-rules/hooks/hookspath-guard.sh` | PostToolUse (Bash, advisory: core.hooksPath drift) | new |
| `core-rules/codex/hooks/hookspath-guard.sh` | PostToolUse (Bash, advisory: core.hooksPath drift) | new |

**User-global** (linked into `~/.claude/hooks/` by the user surface, wired in `templates/claude-user-settings.json`)

| Script | Event | Origin |
|---|---|---|
| `herdr-foreman-session.sh` | SessionStart (Herdr app / hc terminal, user-global) | new |
| `trellis-worktree-create.sh` | WorktreeCreate (central-root `cc-<name>` worktree, detached attach) | new |
| `trellis-worktree-remove.sh` | WorktreeRemove (refuses unsaved work; detach, `git worktree remove`, merged-branch delete) | new |

The local-template-only twin's inventory basename is `hookspath-guard.sh`; its
exact Claude and Codex paths are listed above.

**Tier 2 — heavy-gated (wrap-up)**

| Script | Event | Origin |
|---|---|---|
| `stop-verify.sh` | Stop | upstream, extended |
| `ui-verify.sh` | Stop (UI diff) | new |
| `stamp-turn.sh` | Stop | new |

Tier 3 (husky) lives outside this directory.

## Attribution

The three scripts marked "upstream, extended" are derived from
[iamfakeguru/claude-md](https://github.com/iamfakeguru/claude-md) (MIT).
Extensions vs upstream are documented in each script's header.

## How projects pick these up

`core-rules/inheritance-manifest.json` links the Claude and Codex hook trees and
renders `core-rules/templates/{claude-settings.local,codex-hooks.local}.json`
into each attached project. The direct-copy surfaces use
`core-rules/templates/claude-settings.json` and `core-rules/codex/hooks.json`.
The `hookspath-guard.sh` twins are intentionally
registered only by those attach-rendered local templates, not by either legacy
direct-copy manifest. `hookspath-guard.sh` is rendered behind
`[ -f "$h" ] || exit 0`, so a rollback to a payload without it leaves Bash
working; it is the only hook with that guard, because it is advisory.
Override project-local tooling through the harness hook `config.sh` files (for
example `TODOS_FILE` or `UI_PORT`; see script headers).

## Dependencies

All scripts assume `jq` on PATH. Tool-specific checks (eslint, ruff,
clippy, etc.) degrade gracefully when the tool isn't installed.
