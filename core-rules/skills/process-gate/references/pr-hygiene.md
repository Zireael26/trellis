# Reference — PR hygiene

Authoritative source: `engineering-process.md` §6 (Git workflow) and §7 (Definition of done).

## Branch name

- Pattern: `<type>/<kebab-slug>`. Type ∈ `codex`, `feature`, `feat`, `fix`, `chore`, `docs`, `refactor`, `test`, `perf`, `build`, `ci`, `revert`.
- Examples: `codex/agent-parity`, `feature/portable-multi-fleet-setup`, `feat/avatar-rotation-gesture`, `fix/wardrobe-zoom-reset`, `chore/upgrade-next-15`.
- `feature` is present because the `spec`, `plan`, and `tasks` skills mandate `feature/<slug>`. A branch that followed the canonical pipeline must not fail the gate for doing so.
- Anything else: **notice** (exit 0, non-blocking; rename if the branch is short-lived).

## Commit messages

- Conventional Commits, imperative mood. The Tier-3 `commit-msg` hook enforces header shape and no AI attribution (hard fail) and emits a stderr warning (exit 0) when a header exceeds 72 characters; this gate also checks the PR commit range.
- Subject: `<type>(<scope>): <subject>` — ≤ 72 characters, no trailing period.
- Body: optional. Blank line between subject and body. Use the body for *why*, not *what* (the diff is the *what*).
- Footers: `BREAKING CHANGE:`, `Refs: #123`, and `Co-authored-by:` for a human co-author only.

## No AI attribution

No commit message, PR title or PR body carries AI attribution: a `Co-authored-by:` naming an AI or a bot (Claude, Anthropic, Codex, OpenAI, Gemini, Google AI, Copilot, Cursor, Muse, Meta AI, any `[bot]`, any `@anthropic.com` or `@openai.com` address), a `Claude-Session:` or other agent session line, a "Generated with/by" or "written by" line naming an AI or an agent, or a robot-emoji footer. Each form counts only where it opens a line (after any bullet, emoji or punctuation), so prose that names the rule passes, and a human `Co-authored-by:` passes. Lines are normalised before matching: NFKC (so fullwidth letters count), zero-width and other format characters dropped, Unicode dashes folded, inline HTML tags such as `<sub>` and Markdown wrappers (`**`, backticks, quotes, brackets) removed, whitespace collapsed, case folded. Vendor words may come between "generated with" and the name ("Generated with GitHub Copilot"), and versioned or compound names count (`Claude3.5`, `GPT4`, `ClaudeCode`, `CursorBot`). Without python3 a sed pass handles the ASCII part only.

- `commit-msg` rejects it at commit time. Comment lines are checked too, because `git commit -m` keeps them; only Git's own verbose scissors block (the scissors line followed by "Do not modify or remove the line above.") ends the message.
- `check-pr.sh` fails AI attribution in the PR title or body at merge, and in push mode on an explicit `--pr-title` or any commit message in the range (`run-all.sh` never downgrades `ai-attribution:` findings in push mode). A push of a feature branch reads only the messages it adds: a commit that a branch on the remote already holds is left out, because rewording it would rewrite published history. The managed push check asks the remote for its branches at that moment and never trusts local remote-tracking refs; without an answer, for a branch tip that was not fetched yet, or when the repository's own Git config sets how a remote is reached, every commit in the range is judged; merge does not re-read commits, because reviewed history is never rewritten.

Allowed types: `feat`, `fix`, `refactor`, `chore`, `docs`, `style`, `test`, `perf`, `build`, `ci`, `revert`.

Scopes are optional. If the project declares a scope allowlist (e.g., monorepo package names) the gate enforces it. Otherwise unscoped commits pass.

In a reviewed range, a `Merge ` subject is accepted only on a commit with at least two parents; a standard `Revert "…"` is accepted only with a `This reverts commit <sha>.` body naming an existing commit. Autosquash and `Applying ` subjects must not land in a reviewed range. The local commit-message hooks separately allow verified active Git merges, reverts and `git am`, and autosquash subjects whose target exists on the branch; the text alone is not an exemption.

Violations: **fail** (except commit subjects over 72 characters that otherwise conform to Conventional Commits, which emit **notice**, exit 0, and never block merge).

## PR title

- Conventional Commits format (`<type>(<scope>): <subject>`), ≤ 72 characters preferred.
- Checked when `--pr-title=<title>` is passed to `check-pr.sh`, and in merge mode on the open PR whose head is the gated range head when `origin` is a GitHub remote. Push mode (`--mode=push` or `PG_MODE=push`) makes no `gh` call.
- Missing, multiline, or non-conventional PR titles and AI attribution: **fail**. Conventional titles over 72 characters: **notice** (exit 0, non-blocking).

## Reading the PR at merge

In merge mode on a GitHub `origin`, `check-pr.sh` reads the title and body of the single open PR whose head is the gated head SHA with one bounded `gh pr list` call (`PROCESS_GATE_GH_TIMEOUT`, default 10 s). It **fails closed** when `gh` is missing, fails or times out, when no open PR or more than one has that head, or when a search with no match returned 100 results (it may be truncated). An origin that is not GitHub has no PR, so the step is skipped there.

The first push to an empty repository can have no PR either. The lookup (and the Review row) is waived only when the owner set `TRELLIS_ALLOW_MAIN_PUSH=1`, the push is exactly one new ref, `main` or `master`, and the managed dispatcher's live, bounded `git ls-remote` found no refs at all. That lookup asks the address Git gave the hook, outside the repository, with the system's `git` and `ssh`, and takes only the credential settings of the owner's user-level Git (SSH uses its own agent and config). No other Git setting and no `GIT_*` variable reaches it. If the repository's own Git config says how to reach a remote (`core.sshCommand`, `remote.*.uploadpack`, `url.*`, `http.*` and similar), nothing is waived and the output names the setting. The gate prints `open-PR rule waived: …`. A failed, timed-out or unclear lookup waives nothing. Every other row still runs and blocks, and gate config such as `.trellis.json` cannot be part of that push.

## PR description checklist

Every PR must include these sections in this order:

1. **Why** — 1–3 sentences on motivation.
2. **What changed** — bullet list, user-visible first, implementation second.
3. **Testing** — what ran, where, with exit codes.
4. **Risk** — the computed review tier (`review-tiers.md`), what could break, and any flag or staged rollout.
5. **How to revert** — the revert command or steps, and any data or settings a revert does not undo.

Optional sections (when applicable):

- **Preview URL** — for projects that auto-deploy preview environments.
- **Screenshots** — before/after for visual changes.
- **ADRs / design docs** — sections touched, or "none".
- **Breaking changes** — what callers must change.

`check-pr.sh` checks Testing, Risk and How to revert at merge: a heading at any level whose text is the section name (case-insensitive, a trailing colon allowed). A section runs to the next heading of the same or a higher level. Missing or empty required sections (nothing but blank lines and HTML comments): **notice** (exit 0, surfaced in `## Findings` for the reviewer; never blocks merge).

## Review requirements

Trellis defaults:

- Direct push to `main`: **forbidden** at three layers (Tier-3 `pre-push` hook, GitHub branch protection, this gate).
- All changes go through a PR.
- Review follows the tier the merge gate computes from the changed paths (`review-tiers.md`): **high** needs a cross-family `APPROVE` and the owner's `owner-approved: <head sha>`; **ordinary** needs one fresh-context verdict from any family and a green gate. Every verdict and approval names the exact head, so a new push lapses them; PR text cannot lower a tier.
- Self-review discipline: write the PR description as if explaining to a stranger.
- Merge style: **merge commit** by default — preserve the full per-commit history of every PR. Do **not** squash-merge, and do not rebase-merge unless the branch's commit history is intentionally clean and linear and the user has explicitly approved that mode for the PR. Squash-merge is forbidden because it discards intermediate review state, agent attribution, and bisect resolution.

Sole-maintainer projects: GitHub branch protection blocks self-approval, so "required reviewers" cannot be set without making the project undeployable. The functional gate is the local `pre-push` guard + CI + the PR window.

Multi-maintainer projects: declare reviewer requirements in the project's own `CLAUDE.md` and `local.config.sh`. The gate reads `PROCESS_GATE_REQUIRED_REVIEWERS` to enforce.

## Agent-authored PRs

Each verdict is a line `review: <tier> <family>/<model> <APPROVE|CHANGES|DEGRADED> <head sha>` posted as a PR comment or review (never in the PR body, which the author edits) by a reviewer whose context did not author the change (`review-tiers.md`). A Claude reviewer of Claude-produced work writes `DEGRADED`.

A PR with no verdict for its head: **fail**. Only the owner writes `owner-approved:` or `gate-config-approved:`; an agent never posts, applies or scripts either line.

## History preservation

- Preserve PR commits with the merge-commit default above.
- Reconcile a feature branch with current `main` before merging; preserve published review history.
- Don't amend published commits without `--force-with-lease` on the feature branch.
- Never force-push `main`. Blocked at three layers regardless.
