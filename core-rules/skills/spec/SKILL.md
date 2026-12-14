---
name: spec
description: 'Write one self-contained spec file (`specs/NNN-slug/spec.md`) for multi-change or unclear work, covering problem, owner decisions, measurable success criteria, non-goals, constraints, invariants, hard-to-undo owner items, design, <=4h task checkboxes, verification, rollout/rollback thresholds, open questions, and deferred items.'
---

# spec

Write one optional specification document at `specs/<NNN>-<slug>/spec.md` for multi-change, cross-cutting, or unclear work. One file holds the problem, decisions, criteria, design, task list, verification, and rollout plan together — there is no multi-file triad (`clarify.md`, `plan.md`, `tasks.md`, `analyze.md`) and no size floor or spec gate.

No spec is required for anything. When work is clear and self-contained, build and test directly without creating a `specs/` directory.

## When to use

- Multi-change or cross-cutting work whose design, migration, or rollout benefits from one written plan before code edits.
- Requests with ambiguous requirements, trade-offs, or hard-to-undo steps that need to be surfaced cleanly for review.
- Whenever the owner asks for a spec or write-up.

## When NOT to use

- Bug fixes with a clear reproduction — write the failing test and fix it.
- Routine refactors, single-change features, dependency bumps, or config updates where the diff and PR description speak for themselves.

If it is genuinely unclear whether the owner wants a spec before code, ask in one sentence rather than spawning boilerplate unprompted.

## How to use

1. **Read project context first.** Check `gotchas.md`, relevant `docs/adr/*.md`, `decisions-log.md`, and the code paths under discussion so you do not re-ask questions the repo already answers.
2. **Pick a concise kebab-case slug** (`[a-z0-9-]`, 1–40 chars, e.g. `webhook-replay`, `per-branch-context-log`).
3. **Scaffold `specs/<NNN>-<slug>/spec.md` with `scripts/new-feature.sh <slug>`.**
   - Scans `specs/` in the working tree and across all Git refs (`HEAD`, local branches, remote-tracking refs, tags) to pick the next available number (`NNN`), so parallel branches and worktrees do not collide.
   - Does **not** create or switch branches, and does **not** require a clean `main` checkout — run it directly in your active branch or worktree.
   - Copies `references/spec-template.md` to `specs/<NNN>-<slug>/spec.md` with `<NNN>`, `<slug>`, and today's date filled in.
   - Refuses to overwrite an existing `specs/<NNN>-<slug>` directory.
4. **Fill every required section in `spec.md`:**
   1. **Problem** — concrete pain and evidence, no premature solution.
   2. **Decisions** — recorded choices, quoting the owner verbatim where owner answers exist.
   3. **Success criteria** — measurable outcomes (`SC-1`, `SC-2`, ...), each stating exactly how it is checked (command, test, or diff).
   4. **Non-goals** — explicit exclusions to prevent scope creep.
   5. **Constraints** — compatibility, performance, machine, or policy limits.
   6. **Invariants** — properties that must hold throughout the change.
   7. **Hard-to-undo list** — irreversible or high-risk actions that always go to the owner before execution (per `core-rules/autonomy.md`), or `None`.
   8. **Design** — files changed, technical approach, migration, and backwards compatibility.
   9. **Tasks** — ordered `- [ ]` checkboxes (`T1`, `T2`, ...), each ≤ 4 focused hours, naming its dependencies and the `SC-*` criteria it covers.
   10. **Verification** — exact commands and expected results that prove the criteria.
   11. **Rollout and rollback thresholds** — rollout sequence, pre-registered trip conditions, and how to revert cleanly.
   12. **Open questions** — unresolved decisions marked explicitly, never guessed silently (`None` once settled).
   13. **Deferred items** — adjacent findings parked out of scope (`None` if empty).
5. **Attach supporting artifacts beside `spec.md` when useful.** Fixtures, expected outputs, schemas, or mockups belong in `specs/<NNN>-<slug>/` and are referenced by relative path from §3 or §8.
6. **Work the task list directly in `spec.md`.** During implementation, tick completed tasks (`- [x]`) by editing `spec.md` in place. Revise sections in place if scope or decisions evolve; never delete and re-scaffold an existing spec.

## Authoring rules

- **Keep prose dense and verifiable.** State what changes, why, and how each criterion is checked by running a command or diffing an artifact.
- **Quote owner decisions verbatim.** Do not paraphrase constraints or approvals the owner stated directly.
- **Never guess open questions.** Settle what the codebase and prior records answer; mark genuine unknowns in §12 Open questions and ask when they block irreversible work.
- **Keep tasks small and traceable.** Every task is 4 hours or less, states its dependencies, and maps to at least one `SC-*` criterion.
- **Historical triads stay untouched.** Older `specs/NNN-*/` directories that carry `clarify.md`, `plan.md`, `tasks.md`, or `analyze.md` remain in Git as historical records; new specs always use the single `spec.md` format.
