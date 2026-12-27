---
description: Audit and consolidate bloated, mock-only, or redundant tests in one subsystem while preserving behavioral coverage and Trellis suite-coverage invariants.
argument-hint: <subsystem-or-test-path> [--goal]
---

# Test Cleanup: $ARGUMENTS

You are running a targeted **test-diet audit and consolidation pass** on `$ARGUMENTS` (`P51`, adapted from Vincent Koc's OpenClaw subsystem-by-subsystem test cleanup for local Mac Studio and connected Linux laptop execution).

Agent-generated test suites steadily accumulate duplicate micro-tests, mock-wiring assertions, and repeated full-checkout setup ceremony. Left unchecked, test LOC outgrows production code while missing real behavioral regressions. This command shrinks runtime and test LOC **without** sacrificing behavioral coverage.

## Scope & Loop Safety

- **One subsystem or suite slice per pass.** Never rewrite tests across unrelated subsystems in a single unverified batch.
- When invoked with `--goal` across multiple subsystems, declare the three mandatory loop ceilings up front (`core-rules/loop-safety.md`): `max_iterations`, `no_progress_iterations`, and `budget_ceiling_usd`, and commit each green subsystem slice independently before advancing.

## Steps

### 1. Baseline timing, LOC, and coverage

1. Identify the target suite(s) and production module(s) for `$ARGUMENTS`.
2. Measure baseline wall-clock duration and line/branch coverage before editing:
   - Trellis repository suites: `bash scripts/run-tests.sh --test-file=<suite>` (or `bash scripts/run-tests.sh --changed` / `python3 scripts/lib/push-test-map.py --explain <base>..<head>`).
   - Attached project suites: run the project's test/coverage command scoped to the target directory.
3. Record baseline test count, test LOC (`wc -l`), and elapsed seconds.

### 2. Classify every test in the target slice

Group each test case into one of four dispositions:

1. **Keep (load-bearing behavioral contract):** Exercises real production code paths, boundary conditions, security/containment invariants, or regression reproducers that fail when business intent breaks.
2. **Consolidate (duplicate micro-tests → table-driven):** Multiple nearly identical tests varying only an input flag, status code, or string. Collapse into a single parameterized / table-driven test (`test.each`, `pytest.mark.parametrize`, Go table subtests, or a Bats `for` case loop) sharing one setup block.
3. **Prune (mock-only / tautological / wording-mirror):** Tests that mock the unit under test and assert mock call counts, re-assert static constants, or grep prose wording that carries no runtime contract. Delete outright or replace with one real behavioral assertion.
4. **Lighten setup (ceremony reduction, `P50`):** Tests cloning full repositories or re-initializing heavy fixtures per case when an in-memory input, shared read-only `setup_file` fixture, or stateless runner mode (Vitest `isolate: false` / Node `--test`) suffices.

Deletion heuristics:

- **Tombstone / absence-only repo grep:** Delete sweeps that only confirm retired names stay gone. Keep an absence check only when absence is a live security, migration, or compatibility contract.
- **Same-contract duplicate:** Before adding or keeping a sibling case, name the distinct observable contract or boundary it exercises. Delete cases that add neither; table-drive genuinely distinct cases with shared setup.
- **Phrase/wording mirror:** Delete checks that only pin prose or headings. If the text drives behavior, verify the resulting decision or output rather than its wording.

### 3. Execute surgical consolidation

- Apply consolidations and deletions in small, reviewable hunks matching neighbor idioms.
- **Trellis repository invariants (non-negotiable when running inside Trellis):**
  - `scripts/tests/suite-coverage.bats`: every `scripts/tests/*.bats`, `core-rules/hooks/tests/*.bats`, `core-rules/skills/*/tests/*.bats`, `core-rules/pi/tests/*.test.mjs`, and `native/trellis-hooks/tests/*.rs` file is inventoried automatically. Prefer consolidating `@test` blocks *inside* an existing suite; if retiring an entire `.bats` file, verify nothing references it (`scripts/lib/test-suites.sh`, `scripts/lib/push-test-map.py`, `scripts/tests/stage-weights.tsv`) and run `bats scripts/tests/suite-coverage.bats`.
  - `scripts/tests/bats-conditionals-lint.bats`: inside Bats `@test` or helper functions, end a bare `[[ ... ]]` and a one-line list of tests such as `[ a ] && [ b ]` with `|| false`. Bash 3.2 ignores a false `[[ ]]`, and every Bash ignores a false test before the last one in an `&&` list. `python3 -I scripts/lint-bats-conditionals.py --fix` adds it. If a test then fails, that is a real finding: fix the code or the test, never remove the guard. Split lists that span several lines yourself; the lint does not read them.
  - A cleanup pass should produce a **negative** test-LOC diff.

### 4. Prove discriminating power (invert-to-verify)

Green execution alone is not proof that consolidated tests still guard behavior:

1. Re-run the target suite and confirm all cases pass with equal or non-regressed behavioral coverage.
2. Invert a real production condition covered by the consolidated test (or use a frozen production mutant), verify the test **fails**, then restore production. `PROCESS_GATE_MUTATION_SPOTCHECK=1` flips a *test assertion* in JS/Python/Go; it does not mutate production code or cover Bats, and cannot substitute for behavioral proof.
3. Measure after-pass test count, net LOC delta (`git diff --stat`), and wall-clock speedup.

### 5. Report receipt

Emit a concise summary table:

- **Target:** `<subsystem-or-path>`
- **Cases:** `<before> → <after>` (consolidated `<M>`, pruned `<K>`)
- **Net test LOC:** `+<added> / -<deleted>` (net `-<delta>`)
- **Wall-clock:** `<before_s>s → <after_s>s`
- **Verification:** exact baseline and mutant test commands, exit codes, and the assertion the mutant failed.

## What this command does NOT do

- It does not delete security, containment, or regression tests merely because they are slow — optimize their fixture setup instead, or convert combinatorial permutations to property/differential tests (`P38`).
- It does not lower coverage floors (`PROCESS_GATE_COVERAGE_FLOOR`) to force a green gate.
