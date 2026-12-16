# Reference — Docs discipline

Authoritative source: `engineering-process.md` §9 (Documentation standards).

## What the gate checks

| Check | Posture |
|---|---|
| `CHANGELOG.md` updated when code under tracked dirs changed | **notice** (exit 0) by default; set `PROCESS_GATE_CHANGELOG_STRICT=1` in range-base `local.config.sh` to restore **fail** (missing/unupdated) and **warn** (touched without new entry) |
| ADR trigger paths touched (default or declared in `local.config.sh`) | **notice** (`trigger path touched: <files> (reviewer: is an ADR warranted?)`, exit 0) by default; only `PROCESS_GATE_ADR_STRICT=1` in range-base `local.config.sh` makes it **fail** |
| Project EPM (`PROCESS_GATE_PROJECT_EPM`) updated when process trigger paths changed | **warn** (opt-in via `local.config.sh`) |
| Project `CLAUDE.md` updated if rules changed (new commands, new conventions) | reviewer-owned |
| `README.md` `## Quick start` runs as written if any quick-start commands changed | reviewer-owned (manually verify) |

## CHANGELOG.md

Required at project root for every active project. Format: Keep a Changelog 1.1.0 (Unreleased section + dated releases).

The gate enforces the *mechanical floor* (file present; touched when code changed; a new entry line added — the `### Unreleased`/`- ` warn). The *doctrine* behind the number — semver as a promise, the tag as source of truth, entries curated by impact and written with the change — lives in **`core-rules/references/versioning.md`**. Consult it whenever a change involves a version bump or a public-interface change.

Code changes that must update `CHANGELOG.md`:

```bash
# Default trigger paths — override in local.config.sh
PROCESS_GATE_CHANGELOG_PATHS=(
  "src/**" "app/**" "lib/**" "components/**" "packages/**"
  "scripts/**" "content/**"
)
```

PRs that only touch tests, docs, CI config, or lockfiles: changelog entry not required (but allowed).

If `CHANGELOG.md` is missing, not updated despite code changes, or touched without adding a `- ` bullet or `### ` subhead: **notice** (exit 0) by default. Set `PROCESS_GATE_CHANGELOG_STRICT=1` in the range-base `local.config.sh` to restore blocking **fail** on missing/unupdated changelogs and **warn** on entry-less touches.

## ADRs

Architecture Decision Records. Currently parked at parent layer (Rule of Three not met) — the single-app project and the monorepo project use different shapes. Project-local until promoted.

Default or project-declared ADR triggers in `local.config.sh`:

```bash
PROCESS_GATE_ADR_TRIGGERS=(
  "next.config.*" "middleware.*" "package.json" "tsconfig.json"
  "drizzle.config.*" "prisma/schema.prisma" "vite.config."
)
PROCESS_GATE_ADR_DIR="docs/adr"
# Optional: make missing ADR references block (read from range-base config only)
# PROCESS_GATE_ADR_STRICT=1
```

A change (including deletion) to any ADR-trigger path without:
- A new file in `$PROCESS_GATE_ADR_DIR/`, OR
- A reference in the commit message to an existing ADR number (`Refs: ADR-42` or `ADR-0042`), backed by a tracked regular file such as `docs/adr/0042-<slug>.md` or `docs/adr/ADR-0042-<slug>.md` at the gated range's head; or a literal repository-relative path to an existing ADR, such as `docs/adr/2026-10-18-retire-astra-routing.md` (including in a Markdown link). A literal path must name a numbered, optionally `ADR-`/`adr-`-prefixed, or `YYYY-MM-DD-<slug>.md` ADR; `README.md` and `template.md` do not qualify. Date-named ADRs require the path because multiple decisions may share a date. Untracked files and symlinks do not qualify.

…emits a **notice** (`ADR: trigger path touched: <files> (reviewer: is an ADR warranted?)`, exit 0) so the reviewer decides whether an ADR is warranted. Only `PROCESS_GATE_ADR_STRICT=1` set in the range-base `local.config.sh` turns it into a **fail**.

## gotchas.md

Required at project root. Authors and reviewers maintain `gotchas.md` for surprising discoveries, hidden invariants, and postmortems; `check-docs.sh` does not grep commit messages for gotcha keywords.

## EPM / engineering-process.md changes

Changes to the *parent* `engineering-process.md` happen in the Trellis canonical repo, not in projects. Out of scope for project-level process-gate.

Changes to *project-local* engineering-process docs (e.g., the single-app project's `docs/EPM.md`) are project-specific. If declared:

```bash
PROCESS_GATE_PROJECT_EPM="docs/EPM.md"
```

…changes that touch process trigger paths without an EPM update emit a **warn**.

## Testing in PR description

The PR description's "Testing" section (`pr-hygiene.md`) must include:

- Verification commands run, and where.
- Exit codes.

Testing evidence must come from executing or diffing the artifact, never agent self-report; for skill evals, prefer a judge that runs/diffs the artifact over one that reads the transcript.

This gate's PR-description check (in `pr-hygiene.md`) covers presence; the contributor is responsible for content fidelity.

If an untracked `implementation-notes.md` sits at the repo root, the run deviated from its plan (for multi-change work, the task list in `specs/<NNN>-<slug>/spec.md`). Read it — each line names a fork and the branch taken — and fold the substantive entries into the PR description before the file is deleted. It is temporary and untracked by design; `check-docs.sh` does not look for it and its absence means nothing went off-plan.

## Project README

Don't gate on `README.md` content quality (out of scope), but **fail** if any of these are inconsistent:

- `README.md` "Quick start" references commands that don't exist in `package.json` / `Makefile` / equivalent.
- `README.md` "Requirements" mentions a Node version that contradicts `package.json` `engines.node` / `.nvmrc`.

## Templates

Default project file templates live in `$TRELLIS_ROOT/core-rules/templates/`:

- `gotchas.md` — seed format for new projects.
- `context-log.md` — hook-managed; gitignored.

Onboarding (see `engineering-process.md` §10) seeds these via `onboard-project.sh`.
