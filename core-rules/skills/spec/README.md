# spec skill — quick reference

Authoritative instructions live in [`SKILL.md`](./SKILL.md).

## Overview

The `spec` skill scaffolds and authors one optional `specs/<NNN>-<slug>/spec.md` document for multi-change, cross-cutting, or unclear work. No spec is required for any change, and there is no diff-size gate or multi-file triad.

## Quick start

```bash
# Scaffold specs/<NNN>-<slug>/spec.md in the current branch/worktree
# (picks the next number across local specs/ and all git refs; never switches branches)
scripts/new-feature.sh webhook-replay
```

Then fill `specs/<NNN>-webhook-replay/spec.md` using the 13 sections from [`references/spec-template.md`](./references/spec-template.md):

1. Problem
2. Decisions (quoting the owner where decisions exist)
3. Success criteria (measurable, each with how it is checked)
4. Non-goals
5. Constraints
6. Invariants
7. Hard-to-undo list (items that go to the owner)
8. Design (files, migration, compatibility)
9. Tasks (`- [ ]` checkboxes, each ≤ 4 h, with dependencies and covered `SC-*` criteria; tick in place as work lands)
10. Verification
11. Rollout and rollback thresholds
12. Open questions (marked, never guessed)
13. Deferred items

Place any attached fixtures or mockups in `specs/<NNN>-<slug>/` beside `spec.md`. Existing historical triads under `specs/` remain as history.
