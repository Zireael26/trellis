# Spec <NNN> — <one-line headline>

**Slug** `<slug>` · **Date** YYYY-MM-DD · **Status** draft <!-- draft | reviewed | active | shipped | superseded -->

---

## 1. Problem

*What hurts today, who sees it, and what evidence shows it?* Keep this concrete and free of proposed solutions.

## 2. Decisions

*Recorded choices and direction.* Quote the owner verbatim where owner decisions exist, with date and context.

- <decision or quoted owner instruction>

## 3. Success criteria

*Measurable outcomes, each paired with the exact command, diff, or artifact that checks it.* Attached fixtures or mockups sit beside `spec.md` in `specs/<NNN>-<slug>/` and are referenced by relative path.

| ID | Criterion | How it is checked |
|---|---|---|
| SC-1 | <measurable outcome> | <command, test suite, or fixture path> |

## 4. Non-goals

*Work deliberately excluded so scope does not creep.*

- <non-goal>

## 5. Constraints

*Hard technical, operational, compatibility, or machine limits this work must respect.*

- <constraint>

## 6. Invariants

*Properties that must hold before, during, and after the change.*

- <invariant>

## 7. Hard-to-undo list

*Irreversible or high-blast-radius actions (schema or storage changes, auth/billing/credentials, releases/deploys outside standing orders, gate config, repo settings, destructive operations, external messages) that always go to the owner before execution. Write "None" if every step is reversible.*

- <owner-gated item, or None>

## 8. Design

*Files touched, technical approach, data/state migration, and backwards compatibility.*

### Files
- `<path>` — <what changes>

### Migration and compatibility
- <how existing state, mixed versions, or in-flight work behave>

## 9. Tasks

*Ordered work items. Each task is 4 hours or less, names its dependencies, and cites the success criteria (`SC-*`) it covers. Tick checkboxes directly in this file (`- [x]`) as tasks complete.*

- [ ] **T1** <imperative task summary>. (~1h) · Depends: none · Covers: SC-1

## 10. Verification

*Exact targeted and end-to-end commands that prove the spec's criteria and invariants before merge.*

- `<verification command>` — <expected result>

## 11. Rollout and rollback thresholds

*Staged rollout order (if any), pre-registered trip conditions, and exact rollback steps.*

| Metric / check | Baseline | Trip condition | Rollback |
|---|---|---|---|
| <signal> | <baseline> | <when to roll back> | <how to revert cleanly> |

## 12. Open questions

*Unresolved questions whose answers change the design or scope. Mark them explicitly here — never guess silently. Write "None" once all are answered.*

- <open question, or None>

## 13. Deferred items

*Adjacent findings or out-of-band improvements noticed during design or implementation and parked for later.*

- <deferred item, or None>
