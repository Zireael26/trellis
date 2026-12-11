# Reference — Per-task verification + tick protocol

This is the step the loop runs once a checkbox's implementation work is complete — whether that box was implemented alone or inside a coherent group — and **before** the box is ticked. Grouping changes who ran the work, never what a tick costs: every box needs green verification evidence that actually covers *its* acceptance before it is ticked. The loop never hand-edits a checkbox — all checkbox mutation goes through `scripts/tick.sh` (see `loop.md` for the loop mechanics, `scripts/tick.sh` for the contract).

Report the evidence in the **transcript** (your turn message): the command, its exit code and the diff lines. The Stop hook (`stop-verify.sh`) does not read chat text; it records its own verification state (`<git-dir>/trellis-local/last-verified.json`) from the checks it runs. `tick.sh` accepts optional `--cmd`, `--exit`, and `--diff` flags, logs them when supplied, and flips the single matching checkbox — changing nothing else in the tasks file.

## Sequence per task

1. **Run the task's verification command.** Capture its exit code.
2. **Compute the diff stat** for the work just done (including any newly-created files — see step 2).
3. **Report the command, exit code and diff in the turn message** (for the user; the Stop hook does not read it).
4. **Tick the box via `scripts/tick.sh`** with the box's section + locator and optional `--cmd` / `--exit` / `--diff` fields. `tick.sh` flips the single box and logs any supplied evidence fields; it writes nothing else into the tasks file.

Step 4 (the tick) is conditional on step 1: **a failed verify never ticks** (see *Failed verify* below).

## 1. Run the verification command

Use what the task or plan specifies:

- **Dialect A** (`specs/NNN/tasks.md`): the task line or its Phase header names the command, or the spec's acceptance criteria do.
- **Dialect B** (`docs/plans/*.md`): the Step / Task block names the command (build, lint, the specific test).

If nothing is specified, run **the minimal command that proves *this* change** — typically the single test file or test name covering the task, not the whole suite. (The full typecheck/lint/test suite is the *turn-level* bar the Stop hook and process-gate enforce; the per-task check only needs to prove the task's own assertion ran.) Prefer a command that fails when the task's business intent is inverted, per `CLAUDE.md` *Definition of done* — running a command only proves it executed, not that it asserts anything load-bearing.

Capture the exit code immediately, before any other command overwrites `$?`:

```bash
# run the task's verify command, then snapshot $? on the SAME line group
"$VERIFY_CMD" ... ; rc=$?
```

### Explicitly opt-in Bash syntax adapter

When verifying shell scripts in the repository, an explicitly opt-in Bash syntax adapter is available under the canonical hooks library (`<same-canonical-hooks-lib>`):

```bash
python3 -I <same-canonical-hooks-lib>/verification-bash.py --cwd <actual-worktree> --harness <actual-harness>
```

Contract and outcomes:
- The adapter emits a structured JSON envelope with status `executed`, `reused`, or `unavailable`.
- **Unavailable**: When dependencies, storage, or execution fail, it exits with status 3 (`status: "unavailable"`).
- **Executed / Reused**: Successful validation returns exit code 0; repeated execution across harnesses with unchanged files and runtime returns `status: "reused"` (exit 0).
- **Parser failures preserved**: Real nonzero parser exit codes (e.g. syntax errors) are strictly preserved and propagated. Failed parsing is never cached or reused as success.
- **Strict bounds**: This adapter is an explicit Bash syntax check only. It is **not** a generic command cache and **never** replaces tests, linters, typechecks, or publication gates.

## 2. Compute the diff stat

The `diff` summary is `git diff --shortstat` reformatted to `+N/-M (K files)`:

```bash
# unstaged working-tree changes:
git diff --shortstat
# → " 3 files changed, 42 insertions(+), 7 deletions(-)"

# staged changes instead (use --cached when the task's work is already staged):
git diff --cached --shortstat
```

**New (untracked) files do not show in `git diff --shortstat` at all** — git only diffs tracked paths, so a task whose entire work is *creating* a file would otherwise produce `+0/-0 (0 files)` and omit its real change. New-file creation is the most common task kind, so this must work. Before computing the stat, **intent-to-add** the new paths so the diff sees them:

```bash
# make newly-created files visible to `git diff` without staging their content:
git add -N path/to/new-file.ts ...   # intent-to-add (-N); leaves content unstaged
git diff --shortstat                 # now counts the new file's lines as insertions
```

(Equivalently, `git diff HEAD --shortstat` after a real `git add` of the new files; `git add -N` is preferred because it does not stage content you may not yet want staged. Either way the new file must reach the diff before you read the stat.)

Map the `--shortstat` numbers to the three summary parts:

| `--shortstat` token | summary part |
|---|---|
| `N insertions(+)` | the `+N` |
| `M deletions(-)` | the `-M` |
| `K files changed` | the `(K files)` |

A field `--shortstat` omits is `0` (e.g. an insertions-only change — the common new-file case — prints no `deletions(-)` → `-0`). Result: `+42/-7 (3 files)`.

## 3. Report the evidence and pass optional fields

The three verification fields map 1:1 to `tick.sh`'s optional flags:

- `--cmd` ← the verification command you ran (step 1)
- `--exit` ← its captured exit code (step 1), a non-negative integer
- `--diff` ← the reformatted shortstat (step 2)

**Report the evidence in the turn message** as prose: the command, its exit code and the diff. The Stop hook does not scan chat text; it records its own verification state from the checks it runs.

For a unit that changes UI, honor `CLAUDE.md` *Definition of done*: logically verified is not visually verified (`ui-verify-core.sh` runs at the turn boundary).

## 4. Call tick.sh

```bash
scripts/tick.sh <tasks-file> <section> <locator> [--cmd <cmd>] [--exit <rc>] [--diff <diff>]
```

- `<tasks-file>` — the `specs/NNN/tasks.md` or `docs/plans/*.md` being walked.
- `<section>` — the **complete header line** that **scopes** the search to a single phase/task block, matched by **exact full-header equality** (`tick.sh` strips leading `#`/whitespace on both the `<section>` arg and each `## ` header, then compares for equality — never a prefix); the scope runs from that matching header to the next `## ` header. A section that equals **no** header → exit 4 (a safe refuse). Pass `""` (empty) to search the whole file. The section is what disambiguates a locator that repeats across the document — a plan that has `Step N: Commit` under every Task, or a file-path that recurs across phases. See `loop.md` for how the loop derives the section.
- `<locator>` — a **fixed string** (not a regex) that, *within the section scope*, matches **exactly one unchecked** checkbox:
  - **LIST locus** (flat `tasks.md`, plan steps, Done-criteria) — Dialect A: the backtick **file-path** substring of the task line; Dialect B: the `Step N:` label. The locator must appear verbatim in the unchecked `- [ ]` line's text.
  - **TABLE locus** (canonical `tasks.md` table) — the task **ID** (e.g. `T7`) that exactly equals the row's first data cell. `tick.sh` matches the first cell by *exact string equality* (`T1` will not match `T10`) and flips the row's **Status** cell.
  - See `loop.md` for how the loop derives the locator and self-checks uniqueness before handing it over. If `tick.sh` finds 0 matches it exits 4; if it finds >1 it exits 5 — in both cases the file is unchanged. Narrow the section or extend the locator and retry; never tick the wrong box.
- `[--cmd <cmd>] [--exit <rc>] [--diff <diff>]` — optional single-line verification fields. `tick.sh` refuses any field containing a newline or a non-integer `--exit` (exit 3, file byte-unchanged), and logs any supplied fields when the box flips. **tick.sh writes nothing into the file but the single checkbox flip.**

### What tick.sh structurally enforces (and what it does not)

`tick.sh` structurally enforces exact section scoping, unique locator resolution, atomic single-box mutation, and single-line/integer hygiene on optional `--cmd`/`--exit`/`--diff` fields. It does **not** enforce that a verification command ran or passed (`--exit 1` or omitted flags are accepted by `tick.sh`). **Not ticking a RED verify (`exit ≠ 0`) is loop discipline enforced HERE, in this verify step** (see *Failed verify* below) — it is not claimed to be enforced by `tick.sh`.

## Failed verify (exit ≠ 0)

If the verification command failed:

- **Do NOT tick.** Do not call `tick.sh`. (Green-only discipline is yours to hold here, not `tick.sh`'s.)
- **Surface the failure** — the command, its exit code, and the relevant output.
- **Decide retry / stop / continue per `autonomy.md`** — defer to its level matrix; do not restate the levels here. The active level governs *who decides*. Regardless of level, the always-on guardrails hold: run and report verification before claiming done, never `--no-verify`, and **never tick a red verify away**.

When the *task itself* is "make this failing test pass", tick only after the **passing** run that completes the task, not the red one that motivated it.

## Worked example — create a new file (the common case; Dialect A, table locus)

Task row (canonical table): `| T7 | Add rate-limiter module `src/mw/ratelimit.ts` | S | T3 | FR-9 | [ ] |`

1. Verify command: `pnpm vitest run src/mw/ratelimit.test.ts` → exit `0`.
2. The module is brand-new, so make it visible to the diff first:

   ```bash
   git add -N src/mw/ratelimit.ts
   git diff --shortstat            # → " 2 files changed, 64 insertions(+)"  → +64/-0 (2 files)
   ```

   (Without the `git add -N`, `git diff --shortstat` would print nothing for the untracked file and the diff stat would be `+0/-0`.)
3. Report the command, exit code (`0`), and diff (`+64/-0 (2 files)`) in the turn message.
4. Tick by table ID (exact first-cell match — `T7`, not a substring; flips the row's Status cell) and pass the evidence fields:

   ```bash
   scripts/tick.sh specs/014/tasks.md 'Phase 1 — Middleware' 'T7' \
     --cmd 'pnpm vitest run src/mw/ratelimit.test.ts' \
     --exit 0 \
     --diff '+64/-0 (2 files)'
   ```

   `tick.sh` finds the one table row whose first cell trims to exactly `T7` with a `[ ]` Status cell, flips that **last** cell `[ ]` → `[x]` — leaving any `[ ]` inside the Task/Covers cells untouched — and logs the supplied evidence fields.
