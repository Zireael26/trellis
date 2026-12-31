---
name: security-gate
description: 'Security scanner for any registered Trellis project. All three modes ship: project-wide baseline, per-PR diff, and chained-exploit red-team reasoning. Composes OSS engines (Semgrep, OSV-scanner, Gitleaks) under a provider-neutral LLM triage layer.'
---

# security-gate

Harness-agnostic security scanner for the Trellis engineering process. The engine is OSS tooling; the LLM is a swappable triage and remediation layer. Authoritative scope, threat model, and phasing live in `security-gate-plan.md` at the Trellis root.

When in doubt, that document and `engineering-process.md` win. If a rule here contradicts either, fix the rule here.

## Status

| Mode | Phase | Status |
|---|---|---|
| 1 — Baseline (project-wide, primary scan) | 1 | shipped |
| 2 — Diff (between baselines, per push) | 2 | shipped |
| 3 — Red-team (chained-exploit reasoning) | 6 | shipped |

## When to use

- **At onboarding.** First run after attaching a project into a local fleet — establishes the ground-truth findings JSON that every later diff scan reads.
- **On a slow cadence.** Operators should run a private quarterly baseline. Drift between baselines is normal; the roll-up records new vs. recurring vs. resolved.
- **Pre-release.** Before cutting a major version, re-run baseline to catch latent issues that diff scans skipped because no PR touched them.
- **Post-incident.** After a CVE disclosure or near-miss, re-run baseline so the next diff has a clean reference.

## When NOT to use

- Per-PR review. That is Mode 2 (diff), Phase 2.
- Live DAST against production. The skill is local/dev only.
- Auth, crypto, payment-handling rewrites. Skill flags; humans fix.
- Architectural decisions. Use an ADR.

## Toolchain

OSS-only engines. Pin versions for reproducibility — re-running an unchanged tree must produce the same findings JSON.

| Tool | Role | Pinned (Phase 1) | Install |
|---|---|---|---|
| [Semgrep](https://semgrep.dev) | SAST (rule-based, multi-language) | `1.157.0` (≥ 1.140) | `brew install semgrep` |
| [OSV-scanner](https://github.com/google/osv-scanner) | SCA against OSV.dev | `2.3.8` (≥ 2.0) | `brew install osv-scanner` |
| [Gitleaks](https://github.com/gitleaks/gitleaks) | Secrets (current-tree gate + separate history) | `8.30.1` (≥ 8.21) | `brew install gitleaks` |
| [Garak](https://github.com/NVIDIA/garak) | LLM-app probes (prompt injection / jailbreak / leakage) — `web-rag-llm` only | optional | `pipx install garak` |
| [simonw/llm](https://github.com/simonw/llm) | Provider-neutral LLM driver | `0.31` (≥ 0.31) | `pipx install llm` |

If a host tool is missing the corresponding scanner stage emits `warn` and is skipped. The run still writes a baseline, but marks it incomplete and exits 2 (see Mode 1).

## Modes

### Mode 1 — Baseline

```bash
bash core-rules/skills/security-gate/scripts/run-baseline.sh [<project-dir>] [--profile=<name>] [--no-llm] [--output-dir=<absolute-directory>]
```

- `<project-dir>` — defaults to the harness project dir (`CLAUDE_PROJECT_DIR` / `CODEX_PROJECT_DIR`), otherwise the nearest ancestor containing `.git`, or the cwd if none exists. Discovery does not execute Git before the project boundary is known.
- `--profile=<name>` — overrides `SECURITY_GATE_STACK_PROFILE`. Phase 1 supports `web-next`. Other profiles ship in Phases 4–5.
- `--no-llm` — skips the triage and adversarial pass; emits raw findings only.
- `--output-dir=<absolute-directory>` — writes both reports to a caller-selected directory that resolves outside the checkout. Scheduled baselines pass their private materialized output directory.

An external run reads prior historical dispositions from its selected output directory. Diff mode still reads a baseline JSON committed to its range base. An operator can review and commit an externally generated baseline to promote it.

Manual runs default to these output paths.

- `<project>/audits/<YYYY-MM-DD>-baseline-<project>.md` — narrative.
- `<project>/audits/<YYYY-MM-DD>-baseline-<project>.json` — schema v2 machine-readable output. `findings` is the current-tree gating set; `historical_findings` is separate history visibility with fingerprint-persisted dispositions. Diff mode dedupes against `findings` only.

An engine completes when its wrapper exits 0 and every line it writes parses as a finding. Semgrep keeps partial findings and marks unwaived errors as `failed`. The terminal, engine detail in JSON, and narrative name each error type and its reported paths, including paths reported only in `PartialParsing` spans.

Baseline mode waives `PartialParsing` only for a minified or generated bundle matching the diff mode patterns below. The error must refer to a single file, including any spans, and Semgrep must report that file as scanned. The reports identify the waived paths and retain their findings. The waiver rests on a filename the scanned repository chooses, so it never yields a complete baseline: Semgrep stays `ok` with the waiver recorded as its `notice`, `complete` is false, the verdict is **incomplete** and the run exits 2, leaving the notice and partial findings for owner review. `baseline_state.py` also treats any engine carrying a `notice` key as incomplete, even with an empty or null value. To get a complete baseline, exclude the generated asset from the Semgrep scan (for example with `.semgrepignore`) or fix the parse. This waiver applies only to partial parses. A nonzero scanner exit always leaves the scan incomplete. With optional ShellCheck coverage, a shell parser error is waived only for paths that completed ShellCheck.

Garak completed only when its report (garak's own format, checked against 0.17.1) is one run (a start_run setup and init naming one run id, closed by a completion record for that run, after which only garak's digest may follow) in which every attempt UUID goes started (status 1) then evaluated (status 2), once each, with the same attempt identity, and every evaluated attempt carries at least one non-null detector score (a skipped or gracefully failed detector leaves `{}` or `[null]`, which is no coverage); a finding is a status-2 attempt with a detector score of 0.5 or more, garak's default threshold. OSV completed only when every tracked lockfile it reads, as diff mode names them, has a scan receipt. `engines` records each one as `ok`, `not_applicable`, `failed` (with the wrapper's exit) or `invalid_output`, and `complete` is true only when every engine is `ok` or `not_applicable`. Otherwise the narrative's verdict is **incomplete**, never clean, and `run-baseline.sh` exits 2. `not_applicable` comes only from the scanner's own proof that there was nothing to scan: today that is OSV when osv-scanner ran a failure-free no-source run (exit 128, no stdout, "0 Extract calls", no receipt, and no stderr beyond its progress lines and one "No package sources found"), and the tree tracks no recognized dependency input, including `*.cdx.json` and `*.deps.json` (a recognized input keeps the stage incomplete). The filename list is conservative but not a guarantee that every possible dependency format is recognized. In a baseline, any extraction, read or walk error osv-scanner reports leaves the stage incomplete with that line as the reason, whatever else it found. That reading of osv-scanner's output is qualified on 2.6.0, so a baseline requires osv-scanner 2.x: any other major version (or an unreadable `--version`) leaves the OSV stage incomplete with "unsupported osv-scanner version for diagnostic parsing". Diff mode is not version-gated; its coverage rests on receipts for the changed manifests. The narrative lists not-applicable engines in its Engines section and its verdict. A scanner that ran and failed is never `not_applicable`, and Garak on a `web-rag-llm` profile with no `SECURITY_GATE_GARAK_TARGET` is a configuration gap, so that baseline stays incomplete. Exit 0 means every engine completed or was not applicable; exit 1 means no valid baseline was written.

Wall-clock: 10–60 min depending on project size and LLM provider.

### Mode 2 — Diff

```bash
bash core-rules/skills/security-gate/scripts/run-diff.sh [<project-dir>] [--range=<gitspec>] [--baseline=<path>] [--no-llm] [--mode=push|merge] [--target=main]
```

- Scopes scanners to files changed in the range. Without `--range`, the process-gate diff-base resolver (`process-gate/scripts/lib/diff-base.sh`, spec 067) picks the base; an explicit `--range` is used verbatim. The verdict block carries one `diff-base:` receipt line naming the range.
- Reads the latest `<audit dir>/*-baseline-<project>.json` **from the range base commit** (never the worktree) to skip already-known current-tree findings; a baseline the range adds or edits is not used for dedupe. `--baseline=<path>` names a repository file instead (relative to the repo root, or absolute inside it). It is also read from the base, missing there means BLOCKED, and a change to it is a gate-config change. A path outside the repository is refused. When no explicit `--baseline` is passed and the range base has no baseline for the project, diff mode switches to **bootstrap mode** (below). New finding = `(tool, rule, file, line)` not present in `findings` (excluding baseline `dropped` entries); v2 `historical_findings` never suppress a new diff finding.
- The verdict block carries one `Baseline:` row with the baseline's completeness, judged by `scripts/lib/baseline_state.py`, the one schema check diff mode, red-team mode and process-gate's adapter share. A baseline is complete only when its engine set is exactly the one its `profile` runs (Garak for `web-rag-llm`), each engine's status and exit agree (`ok`/0, `failed`/non-zero, `invalid_output`/0, `not_applicable` only for osv-scanner with exit 3), and `complete` is true. A baseline with `complete: false`, records that break that schema, or a file that does not parse BLOCKS on every path, an empty range included, because its findings do not stand for the whole tree (and never falls back to bootstrap mode); re-run `run-baseline.sh` until it completes and commit that baseline. A baseline written before 1.4.2 has no completion fields: it is used as before, and the row says `baseline completeness unknown (pre-1.4.2 baseline)`. In bootstrap mode, a complete full scan emits `bootstrap (full scan of head; complete) — <sha12> (<profile>)`, which the validator accepts; an incomplete bootstrap scan emits `❌ bootstrap incomplete (...)` and BLOCKS. process-gate's adapter fails a MERGEABLE or NEEDS CHANGES verdict that lacks one such complete, complete-bootstrap, or unknown row; it runs the validator under the same real python3 binary as every security-gate script (`sg_resolve_python` in `scripts/lib/engine.sh`: the binary a PATH shim such as pyenv's would run, asked once from `/` under `env -i` with only a sanitized PATH, HOME and LANG=C, so no inherited variable such as PYENV_VERSION or PYENV_HOOK_PATH can steer it; then required to be a native ELF or Mach-O executable outside the project, judged by filesystem identity rather than path spelling. A shim that cannot work in that minimal environment fails closed. The interpreter's own report of its path is trusted, as is any executable outside the project the caller puts on PATH) and accepts only the validator's exact `baseline-row: accepted` line, so an empty validator fails closed. A diff scan that reached the scanners also carries one `Scan cost:` row (seconds per scanner, load, timed-out files). It is information only and never affects the verdict.
- Semgrep still scans its normal targets and reports their findings. Diff mode waives only `PartialParsing` on a changed target that Semgrep reports as scanned and that matches `*.min.js`, `*.min.mjs`, `*.min.cjs`, `*.umd.js`, `*.bundle.js`, `*.min.css`, or a `.js`, `.mjs`, `.cjs` or `.css` file under a `dist/` or `build/` directory. This does not add standalone CSS to the target list. The gate reports `PartialParsing skipped (minified/generated bundle)` with a target count. Missing scan receipts and other errors still fail the stage.
- On ranges of up to eight in-scope files, Semgrep starts the base scan beside the head scan (and stops it if the head has nothing to compare). On larger ranges, Semgrep scans the head first and scans the touched files at the range base only when the head has a finding or an unexcused parse error to compare. A file on which a rule timed out is scanned once more, alone, with the same rules and limit; findings from both scans are kept, and a second timeout blocks. When more than eight files time out there is no rescan, and the timeouts block.
- OSV runs only when a manifest changed in the range (deps changed). Gitleaks scopes via `--log-opts`.
- Yarn Classic monorepos BLOCK member manifest changes that rely on an ancestor `yarn.lock`: it does not record workspace membership.
- Emits a verdict block in the same shape as `process-gate`. Exit codes:
  - `0` MERGEABLE — no new Critical/High findings.
  - `2` NEEDS CHANGES — only new Medium/Low findings.
  - `1` BLOCKED — at least one new Critical/High finding.

Wired into `core-rules/husky/pre-push` through process-gate, which passes `--mode` (and `--target=main` for a push that targets main/master). There is no skip: process-gate reports `SECURITY_GATE_SKIP=1` as BLOCKED in every mode, because a scan that did not run is not a verdict. When the range base has no baseline JSON for the project (and no explicit `--baseline` was given), `run-diff.sh` runs bootstrap mode instead of requiring an owner `--no-verify` push straight to `main`.

#### Bootstrap mode (no baseline at range base)

When the range base has no `<audit dir>/*-baseline-<project>.json` (for example, a newly attached repository whose `origin/main` predates Trellis) and `--baseline` was not explicitly passed, `run-diff.sh` runs a **full baseline scan of `RANGE_HEAD`** instead of a diff:

- **Full-tree, all-engine coverage.** `run-diff.sh` materializes the exact regular blobs of `RANGE_HEAD` into a private scratch directory (excluding head's `.semgrepignore`; base's `.semgrepignore`, `.gitleaks.toml`, `.gitleaksignore`, `osv-scanner.toml`, `local.config.sh` and `.trellis.json` remain authoritative) and runs every required engine for the active profile: Semgrep (`--no-git-ignore`), OSV-scanner (baseline completeness rules, including 2.x version check and `not_applicable` proof), Gitleaks (both `--no-git` on the full head tree and `--log-opts=<range>` on commits in the range), plus opt-in ShellCheck and `web-rag-llm` Garak.
- **Same completeness rules as baseline mode.** Every engine must complete cleanly (`ok`, or `osv-scanner` `not_applicable` with exit 3) with no waived partial parse; any incomplete engine BLOCKS (`❌ bootstrap incomplete (...)`). Results are reported under `## security-gate verdict (bootstrap)` with `Baseline: bootstrap (full scan of head; complete) — <sha12> (<profile>)` and gated by the same severity thresholds (`0` MERGEABLE, `2` NEEDS CHANGES, `1` BLOCKED).
- **No head baseline dedupe.** A baseline JSON committed at `RANGE_HEAD` is never trusted as a dedupe source (`triage: "kept"`, `"no-llm-pass"`, or untriaged entries never suppress findings). Once a baseline exists at the range base, normal diff mode runs unchanged and never falls back to bootstrap.
- **Head-supplied false-positive handling (feature-branch push / approved merge).** Because a bootstrap base has no project scanner config yet, head-supplied false-positive rules are handled under the existing gate-config-change rule:
  - **Narrow head root `.gitleaks.toml` allowlists:** must specify anchored `regexes` (`^...$` or `\A...\z` with no ungrouped top-level alternation) that fail a synthetic secret canary battery, `regexTarget` of `secret` or `match` (never `line`), no `commits` or `stopwords`, no `[extend] path`, and if `paths` is present, `condition = "AND"`. Path-only allowlists, `paths` with default `OR`, and catch-all/broad regexes are rejected and block.
  - **Head root `.gitleaksignore`:** exact 3-part (`file:rule:line`) or 4-part (`commit:file:rule:line`) fingerprints only.
  - **Head baseline false-positive dispositions:** entries in `RANGE_HEAD`'s newest baseline JSON with `triage == "dropped"` and a non-empty `triage_reason` matching exact `(tool, rule, file, line)` (and `fingerprint` when present).
  - On a **feature-branch push** (`--mode=push`, not `--target=main`), these narrow rules suppress only those exact findings and print a `NOTICE` listing each suppressed finding and stating that merge requires `gate-config-approved: <head SHA>`. Any unsuppressed finding still blocks.
  - In **merge mode** (`--mode=merge`), head-supplied false-positive rules are **never** applied without the repo owner's verified `gate-config-approved: <head SHA>` line on the one open PR. Normal merge-mode and `--target=main` gate-config rules apply unchanged.

The diff verdict is its own merge-blocking result, separate from the test suites: process-gate prints it as a `Security:` line beside `Overall:`, and with the gate split it is the separate `trellis/security` status (spec 087 W6). Tests green and security red is not mergeable. The fast push check keeps the cheap secrets scan, so a secret is still refused before it reaches the remote. On a high-tier change (`../process-gate/references/review-tiers.md`), the triage review uses a reviewer from a family other than the author's.

Wall-clock: under 2 min on typical pushes.

### Mode 3 — Red-team

```bash
bash core-rules/skills/security-gate/scripts/run-redteam.sh <project-dir> <target-class> [--confirm] [--no-llm]
```

`target-class` ∈ `data-exfil | priv-esc | account-takeover | tenant-break | model-jailbreak`.

Static chained-exploit reasoning. Loads retained entries from both `findings` and `historical_findings` in the latest baseline JSON, asks the LLM to compose its primitives into kill chains targeting the named class, and skips dropped dispositions. It does not refuse an incomplete baseline, but prints its completeness, puts it in the narrative header and hands it to the reasoning input, so chains built on partial findings say so. Writes a narrative — chains, reproduction PoCs, cheapest-break patches — to `<project>/audits/<YYYY-MM-DD>-redteam-<project>-<target-class>.md`.

**Per-run sign-off required.** Output is sensitive (concrete attacker steps). Interactive runs prompt for `yes`; non-interactive runs must pass `--confirm`. Full discipline + runbook: [`references/redteam-runbook.md`](references/redteam-runbook.md).

## Audit JSON shape

```json
{
  "schema": "security-gate.baseline.v2",
  "project": "example-app",
  "profile": "web-next",
  "generated_at": "2026-05-08T12:34:56Z",
  "tools": {"semgrep": "1.142.0", "osv-scanner": "1.9.2", "gitleaks": "8.21.0"},
  "llm": {"provider": "anthropic", "model": "claude-opus-5-6"},
  "complete": true,
  "engines": {
    "semgrep": {"status": "ok", "exit": 0},
    "osv-scanner": {"status": "ok", "exit": 0},
    "gitleaks": {"status": "ok", "exit": 0}
  },
  "findings": [
    {
      "id": "semgrep-001",
      "tool": "semgrep",
      "rule": "javascript.lang.security.audit.xss.direct-response-write",
      "severity": "high",
      "file": "app/api/foo/route.ts",
      "line": 42,
      "message": "User input rendered without escaping.",
      "triage": "kept",
      "triage_reason": "Reaches response body; attacker-controlled input via query param.",
      "exploit_steps": "GET /api/foo?msg=<svg/onload=alert(1)>",
      "suggested_fix": "Use Response.json() or escape via DOMPurify before string concat."
    }
  ],
  "historical_findings": [
    {
      "id": "gitleaks-history-a1b2c3d4e5f6",
      "tool": "gitleaks",
      "rule": "generic-api-key",
      "severity": "high",
      "file": "tests/fixtures/client.ts",
      "line": 17,
      "message": "Detected a Generic API Key. (commit=abc12345)",
      "fingerprint": "abc123...:tests/fixtures/client.ts:generic-api-key:17",
      "triage": "dropped",
      "triage_reason": "Synthetic fixture credential."
    }
  ],
  "summary": {
    "total_raw": 1,
    "kept": 1,
    "dropped": 0,
    "no_llm_pass": 0,
    "by_severity": {"critical": 0, "high": 1, "medium": 0, "low": 0},
    "historical": {"total_raw": 1, "kept": 0, "dropped": 1, "no_llm_pass": 0, "by_severity": {"critical": 0, "high": 0, "medium": 0, "low": 0}}
  }
}
```

`triage` ∈ `kept | dropped | no-llm-pass`. `dropped` findings are written into the JSON for traceability — they were considered and discarded with reason.

Gitleaks emits two JSONL buckets before aggregation: `bucket: findings` from `detect --no-git`, and `bucket: historical_findings` for history results absent from the current-tree scan. Historical entries retain Gitleaks severity (High). Once an LLM produces `kept` or `dropped`, that disposition is copied into later baselines by the exact Gitleaks `fingerprint`; `no-llm-pass` is not a disposition and is eligible for triage on a later run.

## Adversarial-verification pass

Per `security-gate-plan.md` §2, raw SAST output is ~98% noise. The triage prompt runs a two-pass discipline against every Semgrep/OSV finding:

1. **Pass A — keep/drop.** LLM rules out dead-code, test-only, framework-managed (e.g. Next.js auto-escape), confirmed FP patterns.
2. **Pass B — adversarial.** For each surviving `keep`, the LLM is asked to *produce a one-line attacker step that triggers the vulnerability*. If it cannot, the finding is downgraded to `dropped` with reason `no exploit path constructed`.

Gitleaks findings skip Pass A (a leaked secret is a leaked secret) but get Pass B — the LLM is asked whether the leak is a real credential or a placeholder/test fixture.

Every retained finding therefore carries an explicit reproduction step. Findings without `exploit_steps` were either dropped or are pre-LLM `no-llm-pass` records.

## Project-local configuration

The skill loads `security-gate-local/local.config.sh` from `<project>/.claude/skills/security-gate-local/` and `<project>/.agents/skills/security-gate-local/`. Both are read when present, `.claude` first, so the `.agents` value wins on a key both set.

### Diff mode: config comes from the range base

What follows is diff mode (`run-diff.sh`). Baseline reads the worktree's local config as allowlisted data, not shell; unsupported keys or syntax are refused with a path and line number.

- **Base copies only.** Both `local.config.sh` files, root `.gitleaks.toml`, root `.gitleaksignore`, root `osv-scanner.toml` and the baseline (default or `--baseline`) are read from the range **base** (`git show <base>:<path>`), never the worktree. A file present only in the worktree is not loaded, and the output says so. The base is `A` for `A..B` and `merge-base(A, B)` for `A...B`. Any other range spec, or a base that does not resolve, is BLOCKED. Merge mode never derives a range: without `--range` it BLOCKS with `merge mode requires --range/--base`.
- **Gitleaks** gets `--config` (the base `.gitleaks.toml`, else its built-in rules), `--gitleaks-ignore-path` (the base `.gitleaksignore`, else none) and `--source` set to the git dir, so no worktree copy is read. A base `.gitleaks.toml` that extends a file is BLOCKED, because gitleaks resolves that path against the invocation directory, which is the worktree. The check is a real TOML parse (`tomllib`). It matches keys case-insensitively, as gitleaks' config loader does, and covers quoted and dotted spellings (`[Extend] Path`, `"path"`, `extend.path`). Without `tomllib` (Python < 3.11) a base `.gitleaks.toml` cannot be verified and BLOCKS. `[extend] useDefault = true` is fine. `--gitleaks-ignore-path` needs a gitleaks recent enough to have it; an older binary fails the stage closed.
- **OSV** gets `--config` with the base root `osv-scanner.toml`, else an empty file. That replaces osv-scanner's discovery of `osv-scanner.toml` beside each manifest, so no worktree copy at any depth is read, and nested base copies are not honoured either.
- **Semgrep.** `.semgrepignore` is not loaded from the base. Diff mode passes explicit file targets, which semgrep does not filter through ignore files, so the file has no effect on this scan. A change to it is still treated as a config change.
- **Engines** (semgrep, ShellCheck, gitleaks, osv-scanner, gh, python3, git) are absolute PATH binaries:
  - Relative PATH entries and PATH entries inside the project are removed.
  - Every symlink component and script shebang interpreter must remain outside the project, including an `env` interpreter resolved on the sanitized PATH. The actual shebang interpreter must be native: a script shim could otherwise choose a project-owned executable from the cwd or environment. Unsafe engines and gate-invoked helpers are refused with their name and path. External engine scripts with native interpreters remain supported; a shim-backed script interpreter is refused.
  - Symlinks are followed with the system `readlink` at a fixed path, never one found on PATH. Git and the other gate-invoked helpers are vetted before use.
- **Functions and startup code.** Every script first purges inherited shell functions. The purge starts with an assignment, `POSIXLY_CORRECT=y`, which turns on POSIX mode, where `unset` is found before any function, so an exported `builtin`, `unset` or `set` function cannot intercept it. process-gate launches the gate, and the gate launches osv.sh, with `bash -p`, which imports no functions and reads no `BASH_ENV`.
- **Python.** Every gate-owned Python helper runs isolated (`python3 -I`), so a module the range commits (a root `json.py`) is never imported. Each parser must also leave a completion marker; exit 0 alone is not completion, and a dedupe that did not complete BLOCKS.

In diff mode, `local.config.sh` is parsed as **data**, not sourced. Allowed lines: blanks, comments, and `NAME=value` where `NAME` is `SECURITY_GATE_*` or `LLM_*`. `SECURITY_GATE_*` values are applied, and a plain assignment overrides the environment. `LLM_*` lines are validated but never applied in diff mode. `value` must be a literal: a bare word, `'single-quoted'`, `"double-quoted"` without `$`, `` ` `` or `\`, or exactly `"${NAME:-literal}"` naming its own key (the environment wins when set). Nothing else is ever expanded. A trailing `# comment` is fine. CRLF line endings are accepted (the CR is dropped), and a repeated key is last-wins. Anything else BLOCKS with `security-gate local config is not data`: functions, `export`, arrays, `source`, `$(…)` or backticks, `$NAME`, nested or other `${…}` forms, a default naming another key, non-ASCII outside quotes, or a `PATH` change.

### Gate-config changes need the owner at merge

The gate-config set has two parts:
- **Scanner inputs, root only:** `.claude/skills/security-gate-local/**`, `.gitleaks.toml`, `.gitleaksignore`, `.semgrepignore`, `osv-scanner.toml`, `<audit dir>/*-baseline-*.json` (the audit dir comes from the base config), and the `--baseline` file when one is given. Nested copies are not detected, because diff mode never loads them.
- **Agent-loader paths (ruling B0-6):** `**/.pi/**`, `**/.agents/agents/**`, `**/.agents/workflows/**` and `**/.agents/skills/**`, matched at any depth because pi can start in a subdirectory, plus `**/.trellis/**`.
- **Env files:** `**/.envrc` and `**/.env*`, at any depth. They are matched on the path only; the gate never reads or parses an `.env*` file.
- **process-gate's inputs:** both process-gate-local trees (`.claude/skills/process-gate-local/**`, `.agents/skills/process-gate-local/**`), the deprecated `.claude/skills/process-gate/local.config.sh`, and any `secrets-allowlist.txt` at any depth.

- **`**/.trellis.json`** at any depth: its `template.branch` can steer a default diff base, and a subproject's copy, or a checkout started below the root, steers resolution as well.

Matching is case- and compatibility-insensitive across the whole set. Each changed path, the audit dir and `--baseline` are matched after NFKC normalisation plus full case folding, so `.PI/x` and `.TRELLIS.json` count.

**Any changed path that contains a non-ASCII byte, anywhere, is gate config.** It needs owner approval at merge and is refused under `--target=main`. A case-insensitive filesystem (APFS, HFS+) can check out a non-ASCII name as a protected path (`.agents/ſkills/…` as `.agents/skills/…`), and no list of look-alikes, format characters, combining marks or fillers is complete. One rule replaces them all. Non-ASCII filenames are rare in this fleet, so the cost is an occasional owner approval. Only path names are read. process-gate keeps the identical list and rule.

A range that adds, edits or deletes any of these is scanned under the base copies.

- **Push mode** (`--mode=push`, the default when run directly) prints `security config changed in range: scanned with BASE config; merge requires gate-config-approved: <head-sha>`, and the normal verdict stands.
- **A push that targets main/master** (`--target=main`, passed by pre-push through process-gate) is BLOCKED on any gate-config change, approved or not; it goes through its PR.
- **Merge mode** (process-gate passes its mode through) is BLOCKED unless all of these hold:
  - `gh pr list` finds exactly one OPEN PR whose head is the range head. A full page of 1000 results is refused as possibly truncated.
  - That PR carries a comment or non-dismissed review whose author is exactly the repository owner login (`gh repo view`) and which contains the line `gate-config-approved: <head SHA>`. The SHA must be exact lowercase hex of the repository's object format. A trailing CR is stripped, so CRLF bodies match. A full page of 100 comments or reviews is refused as possibly truncated.

  The matching line and its author are quoted in the output. No `gh`, an unreadable owner, zero or several open PRs for the head, an approval from anyone else, or an approval for another SHA all BLOCK. Every verdict, including the zero-commit early return, passes through this check. Only the repository owner posts that line; agents never post or script it. There is no environment override.

Baseline applies the same literal-value grammar but accepts only the documented shared security-gate keys and `LLM_PROVIDER` / `LLM_MODEL`; unlike diff, it applies those LLM keys. Unknown keys, commands, substitutions and other shell syntax are refused before any config code can run. Its `SECURITY_GATE_AUDIT_DIR` must be relative, with no `..` path segment, and its physical directory must stay inside the project; symlinks resolving inside are allowed. A configured `SECURITY_GATE_PROJECT_NAME` must be one nonempty ASCII component containing only letters, digits, `.`, `_` or `-`, but not `.` or `..`. Without one, reports are named after the repository directory's basename as is (spaces, `+` and non-ASCII included), which is the name diff and red-team look up. Existing report symlinks are refused; reports replace their directory entries atomically so a hardlinked output cannot overwrite an outside file, and keep the umask-derived mode (0644 under umask 022).

Minimal config:

```bash
SECURITY_GATE_STACK_PROFILE="web-next"     # web-next | web-static | web-rag-llm | monorepo-saas | unity-game
LLM_PROVIDER="anthropic"                    # anthropic | openai | gemini | ollama | none
LLM_MODEL="claude-opus-5-6"                 # anthropic defaults to claude-opus-5-6; openai/gemini/ollama require an explicit LLM_MODEL (no default)
SECURITY_GATE_AUDIT_DIR="audits"            # default; relative to project root
SECURITY_GATE_LLM_TIMEOUT_S=120             # per-call ceiling
SECURITY_GATE_SEMGREP_TIMEOUT=30            # semgrep per-file rule timeout, 1-600 s; a rule that still times out blocks SAST

# web-rag-llm only — declare which LLM endpoint Garak should probe.
# SECURITY_GATE_GARAK_TARGET="openai:gpt-4o-mini"
# SECURITY_GATE_GARAK_PROBES="promptinject.HijackHateHumans,latentinjection,leakreplay.LiteratureCloze"
# SECURITY_GATE_GARAK_TIMEOUT=600

# Shell SAST (diff mode). Defaults on for `shell-tooling`, off elsewhere.
# SECURITY_GATE_SHELLCHECK="1"
# SECURITY_GATE_SHELLCHECK_EXCLUDE_GLOBS="core-rules/evals/*"
```

Non-Anthropic providers have no implicit model. With `LLM_PROVIDER=openai|gemini|ollama` and an empty `LLM_MODEL`, `scripts/lib/llm-call.sh` fails closed (exit 2) with a warning and no `llm` invocation — set `LLM_MODEL` explicitly to the current model id you intend to run.

Missing config → skill defaults to `web-next` with a `warn` line and runs `--no-llm` if `llm` is not on PATH or a required `LLM_MODEL` is absent.
### Shell coverage

Semgrep's registry has no shell ruleset, so diff mode runs ShellCheck at `severity=warning` as the SAST engine for shell and merges its findings into the same SAST row. Scope is every changed `*.sh` / `*.bash` file **plus every changed file whose shebang names `sh`, `bash`, `dash`, or `ksh`** — extensionless scripts such as `pre-push`, `commit-msg`, and CLI entrypoints are shell and are scanned as shell. `*.zsh` reaches semgrep only; ShellCheck has no zsh dialect, so a zsh file is in practice grepped for secrets and nothing more.

ShellCheck is **opt-in per project** (`SECURITY_GATE_SHELLCHECK`) in both modes. Baseline mode checks tracked shell files and records their findings. Set `SECURITY_GATE_SHELLCHECK_EXCLUDE_GLOBS` to match the project’s lint exclusions.

## Provider neutrality

All LLM calls go through `scripts/lib/llm-call.sh`, which honors `LLM_PROVIDER` and `LLM_MODEL`. The default backend is the OSS `llm` CLI ([simonw/llm](https://github.com/simonw/llm)) which supports Anthropic, OpenAI, Gemini, Ollama, llama.cpp, and others via plugins. A project may swap to direct provider APIs by replacing the wrapper — wrapper contract is `llm-call.sh <prompt-path> <input-path> <out-path> [project-dir]`; the optional project directory sets the executable trust boundary.

Prompts live under `prompts/` as plain markdown. No model-specific syntax. Reproducible from CI, headless shell, or interactive session.

## Multi-harness support

Identical SKILL.md, prompts/, and scripts/ are surfaced to:

- **Claude Code** via `<project>/.claude/skills/security-gate/` symlink → canonical.
- **Codex** via `<project>/.agents/skills/security-gate/` symlink → canonical.

Project-local configuration and overrides live beside those symlinks in `security-gate-local/`. Onboarding (extended in Phase 2) will seed both when `harnesses` in `trellis.config.json` includes `"codex"`.

## Scope boundaries

- The skill **does not** modify project source files. It produces audits; humans (or follow-up sessions) write fixes on `claude/security-fix-<project>-<finding-id>` branches.
- The skill **does not** call production services or read secrets at runtime — only static analysis and git-history scans.
- The skill **does** read every file under the project tree, including untracked files when run locally.

## Updating this skill

The skill and `security-gate-plan.md` evolve together. Phasing is locked in §7 of the plan; deviations require updating the plan first. Every change to canonical (`$TRELLIS_ROOT/core-rules/skills/security-gate/`) is a PR against the Trellis canonical repo.
