# Hook specifications

Two tiers: **fast-local** runs on every relevant turn, **heavy-gated** runs on wrap-up. A third tier — **git-boundary portable dispatcher** — catches anything that slipped past the agent. Specs only; native harness surfaces live per project under `.claude/hooks/` and `.codex/hooks/` (pi shares the Codex `.agents` surface). Git-boundary ownership is deliberately local: attachment points `core.hooksPath` at an absolute dispatcher below `$TRELLIS_HOME/state/git-hooks/<checkout-id>/`; `.husky/` never carries Trellis hooks.

The harnesses use different event envelopes, so Trellis keeps two direct script
stacks:

- Claude Code: `core-rules/hooks/*.sh`; the direct-copy manifest is
  `core-rules/templates/claude-settings.json`, while portable inheritance links
  the hook tree and renders `core-rules/templates/claude-settings.local.json` to
  `<project>/.claude/settings.local.json`.
- Codex: `core-rules/codex/hooks/*.sh`; the direct-copy manifest is
  `core-rules/codex/hooks.json`, while portable inheritance links the twin tree
  and renders `core-rules/templates/codex-hooks.local.json` to
  `<project>/.codex/hooks.json`.
- Pi: no separate hook surface; pi agents share the Codex `.agents/agents` tree (`core-rules/pi/agents/`) and run as workflows/subagents.

Any model-backed hook that needs a non-Anthropic model uses pi workflows/subagents via the live role resolver, or skips the model rung and uses the deterministic fallback. It MUST NOT inherit a Claude model default; the canonical shell scripts are implementation assets, not a pi provider selection.

For a hook registered on multiple harnesses, policy intent stays the same.
When Codex has no `CODEX_PROJECT_DIR` and inherits `CLAUDE_PROJECT_DIR`, a prompt or Stop whose cwd resolves to a different Git worktree is a project mismatch: the prompt records a refusal and Stop blocks instead of verifying the inherited tree. A mismatch observed at prompt remains a refusal if Stop omits cwd; a missing event cwd is not inferred from the hook process's own cwd. An explicit Codex project and a cwd inside the same worktree retain the documented environment precedence.
Claude-specific JSON such as `hookSpecificOutput.permissionDecision` stays in
the Claude implementation. Codex Stop blocks emit
`{"decision":"block","reason":"..."}` and exit 0; Codex PreToolUse and
PostToolUse blocks exit 2 with a non-empty reason on stderr (and only
schema-valid JSON, if any, on stdout). Claude hook semantics are unchanged.

## Native entry (spec 074, 1.5.0)

The member specs below describe policy, and they are the same on every route.
From 1.5.0, attach renders most registrations to one native entry:
`trellis-hooks`, a prebuilt binary in the sealed payload under
`core-rules/native/<target>/`, bound by digest in `core-rules/native/artifacts.json`.
That entry proves the release and every member input, runs each member in a
fixed table order (shell members run as their proven bytes from a private
content-addressed bundle), and renders one harness document. A missing, refused
or malformed member denies; it never allows.

- **Targets.** arm64 macOS and x86_64 Linux (static musl) are native. x86_64
  macOS, aarch64 Linux and payloads without native assets render the complete
  pinned legacy surface (`core-rules/legacy-hooks`). An unsupported host is
  labelled on stderr; a payload with no native assets falls back silently.
- **Inventory.**

  | Harness | Event | Route | Members, in order |
  |---|---|---|---|
  | Claude | PreToolUse `Bash\|Skill\|Edit\|MultiEdit\|Write` | native, exec form, `onFailure: block` | block-destructive, pr-gate-shiftleft, skill-preload-guard, reread-guard |
  | Claude | UserPromptExpansion | native | skill-slash-guard |
  | Claude, Codex | UserPromptSubmit | native | turn-baseline |
  | Claude | PostToolUse | native, **shell form** (plus separate `"async": true` shell registration when `post_edit.format_on_save` is `true`) | slop-tripwire, track-read, hookspath-guard (plus async `post-edit-verify` when `post_edit.format_on_save` is `true`) |
  | Codex | PostToolUse | native, sealed adapter | post-edit-verify, slop-tripwire, track-read, hookspath-guard |
  | Claude | PreCompact | native | save-context-log |
  | Claude, Codex | Stop | native, **shell form** (Claude) or sealed adapter (Codex) | attach-verdict, spec-gate, (Codex: save-context-log), stop-verify, ui-verify, stamp-turn |
  | Claude, Codex | SessionStart | launcher `hook session-start`, in process | session-context / post-compact-context |
  | Claude (user) | WorktreeCreate, WorktreeRemove | native, **shell form**, proven by the user home | trellis-worktree-create.sh / trellis-worktree-remove.sh |
  | Pi | post_action, agent_before_settle | native (`event pi …`) | post-action coordinator; completion members: spec-gate, stop-verify, ui-verify, stamp-turn |
  | Pi | session_start/compact, agent_settled, session_shutdown | native lifecycle (the last two diagnostic only) | as the session and settle tables |
  | Pi | pre_action (tool_call, user_bash) | in process in `trellis.ts` | block-destructive, pr-gate, reread-guard |

  SubagentStop and Codex PreCompact are not registered.
- **Shell-form exceptions.** There are three, and each exists only to pass the
  caller's `PATH` along as data, never as the hook's own `PATH`:
  - Claude PostToolUse and Stop pass it as `TRELLIS_CALLER_PATH`. The sealed
    Codex adapter and Pi dispatch forward it too.
  - WorktreeCreate/Remove pass it as `TRELLIS_ATTACH_CALLER_PATH`.

  post-edit-verify, stop-verify and ui-verify search the
  system directories first, then the caller's absolute entries. spec-gate
  uses the system directories only. A project tool that cannot
  be found prints one labelled advisory line. It is never skipped silently.
- **Deadlines.** The supervisor kills the whole worker group at the event's
  deadline: Stop and Pi agent_before_settle 300 s, PostToolUse 120 s, every
  other event 20 s. The rendered harness timeout is the deadline plus 10 s.
- **attach-verdict (Stop, Mandatory).**
  - Worktree create returns once the worktree is attached, and its post-attach
    checks job runs in the background.
  - Stop (native member, and Step 0 of both shell stop-verify twins) and
    pre-push gate on the job's verdict. The verdict is bound to checkout,
    worktree, attachment, owner digest, release and worktree root.
  - Pending waits up to 60 s, then refuses. Failed refuses (a toolchain-only
    failure refuses only at push). Missing or stale runs the checks job
    synchronously and gates on its result.
- **Reread override.**
  - `trellis reread override --session <id> --reason <why>` writes
    `$TRELLIS_HOME/state/reread-overrides/<state key>` (directory 0700, 600 s
    TTL, a breadcrumb row in `log.tsv`).
  - reread-guard honours a live record for that session on the warn/block path
    only, and logs `OVERRIDE:<path>`.
  - Shell writes naming the directory (`reread-override-direct-write`) and
    Write/Edit targets inside it are denied.
  - `TRELLIS_REREAD_OVERRIDE` remains on the legacy shell route only, where
    override paths are compared lexically.
- **Gate verdict store.** `$TRELLIS_HOME/state/gate-verdicts/` holds
  process-gate verdicts, their execution logs and the machine reuse kill
  switch. Every reread-guard (shell, native, Pi) denies Write/Edit targets in
  it, through a symlinked parent, and any other name for a stored file (a hard
  link or symlink, compared by device and inode). Both shell rules are
  allowlists: `gate-verdict-direct-write` denies any command naming a
  `gate-verdicts` path component (so `.`, `..`, `//` and a symlinked parent
  spell it too), and `gate-verdict-ancestor-write` any command naming the
  Trellis home, its `state` directory or a path under `state`, unless every
  simple command is a read-only tool (cat, head, tail, ls, stat, wc, jq,
  sha256sum, shasum, test, grep, cd, echo, printf) with no output redirection
  other than `N>/dev/null` or `N>&M` (`process-gate/references/tests.md`,
  "Verdict reuse").

---

## Git index boundary

Every Claude, Codex and pi shell hook entry, standalone hook wrapper, and native
Git/hook child sets `GIT_OPTIONAL_LOCKS=0`, overriding an inherited value. Clean
child environments explicitly restore it. This suppresses optional index writes
from `git status` and other callers that honor optional locks; status inspection
leaves index bytes and mtime untouched.

Porcelain `git diff` may still refresh the index **stat cache**, even with this
setting. That refresh changes index bytes/mtime, but not index content: staged
entries, modes and object IDs (`git ls-files -s`) remain unchanged. Do not infer
a staged-content change from index mtime alone. We retain ordinary diff semantics:
`diff-index` and disabling `diff.autoRefreshIndex` can report stat-only dirtiness
as content changes, and copying the index on every turn adds unnecessary work.
Required Git writes (including explicitly managed worktree operations and private
scratch-index updates) are not disabled by optional-lock suppression. No hook
verdict logic changes.

## Tier 1 — fast-local (every turn)

Goal: sub-second feedback, zero approval fatigue. If a fast-local hook fails, the active harness surfaces it in the same turn.

### block-destructive
- **Event:** `PreToolUse` on `Bash`
- **Triggers:** command matches any of —
  - `rm` with force flags targeting any **absolute path**, `~`, `$HOME`, or `..` (e.g. `rm -rf /`, `rm -rf /Users/me/foo`, `rm -rf ~/work`, `rm -rf ../sibling`); allows relative-cwd targets (`rm -rf .`, `rm -rf ./build`, `rm -rf node_modules`) so blanket cleanups in build scripts still pass
  - `git push --force` / `-f` / `--force-with-lease` on any branch
  - `git reset --hard` targeting `HEAD`, `HEAD~N`, or `origin/*`
  - SQL `DROP TABLE`, `DROP DATABASE`, `TRUNCATE TABLE`, or `DELETE FROM` without a `WHERE` clause
  - `.env*` file reads via `cat`, `less`, `head`, `tail`, `more`, `source`, `grep`, `sed`, `awk`, `bat`, or `**/secrets/**` glob on any reader
- **Block condition:** trigger matched
- **Return:** Claude emits `{ "hookSpecificOutput": { "hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "<which rule fired, one line>" } }`; Codex emits `{ "decision": "block", "reason": "<which rule fired, one line>" }`.
- **Exit:** Claude exits 0 because PreToolUse decisions ride in the JSON payload. Codex exits 2 for a block with its reason on stderr. Non-blocking paths exit 0.
- **Wrapped commands:** the rules match the command text as written. They deny some `bash -c`, `sh -c` and `eval` forms because the payload is visible in the text; others (a quoted flag, a flag that closes the quote, `$'...'` bodies, stdin-fed `xargs` targets) are known gaps for the argv-parse backlog. `block-destructive.bats` pins both sets.
- **Rule source (also `reread-guard`, `track-read`):** the rules live in `core-rules/hooks/rules/destructive.json`, and the reread warn budget, messages and edit-failure markers in `rules/reread.json`. Patterns stay inside the common subset of POSIX ERE and JavaScript RegExp, so the pi in-process guard reads the same files. `python3 -I scripts/gen-guard-rules.py --write` compiles them into `lib/guard-rules.sh` in both hook trees; `--check` (run by `guard-rules.bats`) fails on drift. The guards match per line with bash builtins in the C locale, so a decision never depends on the host locale, and spawn one `jq` per call. `tests/parity-cases.json` is the shared decision table every guard path runs (`parity.bats`).
- **Stall safety (also `reread-guard`, `skill-preload-guard`, `skill-slash-guard`):** Claude Code lets a PreToolUse command hook that reaches its registered `timeout` fall through to the normal permission flow, so a stalled guard would be an allow; a UserPromptExpansion hook that times out or exits 1 likewise lets the slash command expand. Every template (rendered and legacy direct-copy) registers each bright-line guard through a POSIX `sh -c` entry with a 30 s timeout. The entry starts `perl core-rules/hooks/lib/guard-supervise.pl` with `PERL5OPT`, `PERL5LIB`, `PERLLIB`, `PERL5DB`, `ENV` and `BASH_ENV` cleared, and emits the harness deny itself when perl or the supervisor is missing or the supervisor ends with anything but its own 10/11/12 status. The supervisor's 20 s budget runs from its own process start; it reads the event itself and gives the guard a spooled copy, owns the guard's stdout and stderr, kills the guard's process group and denies on expiry, and denies an exec failure, a signal, an unexpected exit, an exit with stdout still open, oversized output, and output that is not empty or exactly one valid decision for the harness. A Claude guard's own exit 2 (missing `jq`) becomes a deny document. `skill-slash-guard` runs in the supervisor's `claude-expansion` mode: its own `{"decision":"block","reason":…}` passes through with exit 0, and every refusal, the entry's own fallback included, is a block document with the reason on stderr and exit 2. The pi dispatcher runs its required guards through the same supervisor in `pi` mode. The attach-rendered Claude settings start every hook outside SessionStart in exec form (`/usr/bin/env TRELLIS_ROOT=… <script>`, no user shell) and, on Claude Code 2.1.295 or later, add `onFailure: "block"` to the four guards, so a guard that cannot start, times out, or exits with anything but 0 or 2 is also a block at the client. Below 2.1.295, or when attach cannot read `claude --version` (found on the caller PATH first, and run with it), every hook outside SessionStart keeps its previous shell-form registration byte for byte, guards included, and the supervisor alone fails closed, as before. The advisory `pr-gate-shiftleft` runs only on Bash commands that mention `gh` (`if: "Bash(*gh*)"`, 10 s) and stays synchronous. Outside the guarantee: the client's spawn and the `sh` entry before perl starts, and a client environment that already controls `PATH`. `trellis doctor` reports a missing perl as an ERROR, and a guard registration without the supervisor, below 30 s, or (rendered Claude settings on Claude Code 2.1.295+) without `onFailure: "block"` as a WARN; it also warns when Claude Code is below 2.1.295. `release adopt` re-renders owned settings from the new release's template whenever either generation is native-bearing (ships `core-rules/native/artifacts.json`): owned keys the new template drops are removed, keys it adds are rendered in, keys outside the owned set survive, and adoption refuses rather than publishing when an owned position drifted from its recorded value. A legacy-to-legacy adoption never rewrites rendered settings, so a project still on that path keeps its old 5 s, unsupervised registrations, which are not stall-safe, until detach + attach re-renders them or a native-bearing adoption reaches it. A legacy direct-copy install must copy `lib/guard-supervise.pl` beside its hooks; without it every guarded call is denied.
- **No degraded guard:** each bright-line guard requires `jq` and refuses without it: exit 2 on Claude, a block document and exit 2 on Codex, a deny through the supervisor on both. `TRELLIS_NO_JQ_DEGRADE=1`, which turns the advisory and Stop hooks into no-ops when `jq` is missing (`lib/deps.sh`), never applies to `block-destructive`, `reread-guard`, `skill-preload-guard`, `skill-slash-guard` or `spec-gate`. The Codex `reread-guard` also refuses when the shared action normalizer (`lib/action-normalize.sh`) cannot be found, since it cannot then tell which files the edit touches.
- **Client backstop:** the rendered `.claude/settings.local.json` carries `permissions.deny` rules for the plain `rm -rf`/`rm -fr` absolute, `~`, `$HOME` and `..` forms, force pushes and the `git reset --hard` forms above. Deny rules hold in every permission mode, but they don't match inside `bash -c` or `eval`. Attach refuses to render over a project whose existing `.claude/settings.local.json` already owns a `permissions.deny` value (`scripts/attach-project.sh`, owned-leaf overlap); move those rules aside or merge them by hand first. Whether the client matches the literal `$HOME` and `~` rules is not yet probed at runtime (owner item).

### pr-gate-shiftleft
- **Event:** `PreToolUse` on `Bash`, immediately after `block-destructive` in the Claude and Codex manifests.
- **Trigger:** an executable shell command contains `gh pr create`; prose, `echo gh pr create`, other `gh pr` subcommands, and malformed/non-Bash envelopes exit silently.
- **Runs:** nothing beyond recording. It never runs process-gate; the pre-push gate is the authoritative local check. On a literal `--base`, it writes `branch.<head>.trellisPrBase` on the resolved PR head branch, the base cache `diff-base.sh` reads. Head resolution uses only literal flags (`--head`/`-H` included), a leading `cd`, `git -C`, and `--repo` matching origin.
- **Return:** on a recorded base, one stderr line: `pr-gate-shiftleft: recorded PR base <base>; the full process gate runs at push`. An unresolvable PR head emits advisory `hookSpecificOutput.additionalContext`. Both twins; neither ever produces a deny/block decision.
- **Exit:** 0 on every triggered outcome; CI and branch protection remain authoritative.

### post-edit-verify
- **Event:** `PostToolUse` on `Edit`, `Write`, `MultiEdit` (Claude runs it through a dedicated `"async": true` registration outside the synchronous native `PostToolUse` batch; Codex, antigravity and Pi run it as a `NeverBlocks` post-action member)
- **Opt-in:** **Default OFF.** Inert unless the project opts in by setting `"post_edit": { "format_on_save": true }` in its tracked `.trellis.json` (or `.trellis.config.json` / `trellis.config.json`). Without that key, Claude omits the async `PostToolUse` registration altogether and the other harnesses short-circuit immediately with no tool probe and no added turn latency. Toggling `post_edit.format_on_save` in `.trellis.json` requires re-rendering Claude settings (`trellis release adopt` or `detach` + `attach`).
- **Scope:** the touched file only — never the whole repo or workspace. Filter by extension: `.ts`, `.tsx`, `.js`, `.jsx`, `.py`, `.rs`, `.go`. Other extensions exit silently.
- **Runs:** **formatter only**, in place. Linting and type-checking are deferred to `stop-verify` and the pre-push gate; `post-edit-verify` never runs `eslint`, `oxlint`, `ruff check`, `golangci-lint`, `go vet`, or workspace-wide `cargo clippy`.
- **Auto-detection (when `post_edit.format_on_save` is `true`):**
  - JS/TS → walk from the touched file's directory up to its worktree root for `biome.json{,c}`, `.prettierrc*`, `prettier.config.*`, or a `"prettier"` key in `package.json` (`biome` takes precedence over `prettier`). Run the nearest local or hoisted `biome format --write <file>` or `prettier --write <file>` from the config's directory, falling back to `npx --no-install` when available.
  - Python → if `ruff` on path, `ruff format <file>`
  - Rust → if `rustfmt` on path, `rustfmt <file>`
  - Go → if `gofmt` on path, `gofmt -w <file>`
- **Block condition:** none. Formatter failures or missing tools log a diagnostic line on stderr and never block the turn or Pi completion.
- **Return:** empty stdout
- **Exit:** `0` on every format or skip outcome (`1` only if `jq` or a required sibling library is missing, which remains non-blocking). Never exits `2`.

### slop-tripwire
- **Event:** `PostToolUse` on `Edit`, `Write`, `MultiEdit`
- **Scope:** the touched file's **added lines only** — `git diff HEAD` at `-U0` for a tracked file, the whole file when it is untracked (every line of a new file is an added line). One file's diff, never the repo. Extension filter `.ts`, `.tsx`, `.js`, `.jsx`, `.py`, `.go`, `.rs`; other extensions and carved-out paths (test, generated, fixture, migration, vendored, lockfile globs) exit silently. Carve-outs match the **repo-relative** path, so a directory name above the work-tree root cannot silence a whole checkout.
- **Patterns:** never inlined here — the pattern set and the carve-out globs come from `hooks/lib/slop-patterns.sh`, the single source shared with the anti-slop skill's `audit-slop.sh` and the process-gate `check-slop` row, so a tuned pattern lands in all three at once.
- **Triggers:** an added line matches an evidence-doctrine pattern for its language (`as any`, `: Any` on a `def`, `interface{}` in a signature, `.unwrap()`, an unjustified `cast(`, a module-level mock) and carries no suppression — a `SAFETY:` comment or the language's own idiom — on that line or the added line before it.
- **Return:** `{ "additionalContext": "slop-tripwire: <pattern> at <file>:<line> — evidence doctrine: core-rules/references/anti-slop.md" }`, one line per finding, capped at 5 with a `(+N more)` count when it caps.
- **Exit:** 0 on every detection path — advisory only, never blocks, at any `gate_profiles.anti_slop.posture`; blocking on slop lives in the gate row alone. The shared jq check (`lib/deps.sh`) is the one non-zero exit, as in every other hook. A missing sibling lib is a **silent** exit 0, not the loud exit 1 the blocking hooks use: an unsynced `hooks/lib` would otherwise print a re-run-sync-hooks line on every edit of every file type. Absence surfaces where it is actionable instead — doctor's anti-slop presence row.
- **Escape:** `SLOP_TRIPWIRE=off` short-circuits before anything else, jq included.
- **Invariant:** O(diff of one file) — no repo walk, no linter, no network.

### session-start
- **Event:** `SessionStart`, the one registered command (spec 072 U4). Attached projects reach it through the stable launcher's `hook session-start` route under `env -i` with the attach-time `HOME` and `TRELLIS_HOME`, so it runs from the verified payload; the project's `.trellis/runtime` anchor is diagnosed, never executed, at session start.
- **Dispatch:** reads the event once and runs `session-context` for `startup`/`resume` (or no source), `post-compact-context` for `compact`, nothing for `clear`. Primer indices are read on demand rather than injected at session start (`hooks/lib/inject-primer-index-core.sh` backs `/primer-check`). Each hook gets the same event and pinned Git configuration (no system or global config, no fsmonitor, no hooks path).
- **Return:** one `additionalContext` joining the hooks' contexts with a blank line; a hook that fails or prints a malformed envelope is named in a one-line notice in its place, and the others keep their context
- **Exit:** never blocks

### session-context
- **Event:** `SessionStart` (source: `startup` or `resume`), through `session-start`
- **Release integrity (linked worktrees):** the post-attach job's `ok` verdict for the live owner record, else the release stamp, else the full release verify (which stamps), else a warning that integrity could not be confirmed. Never silent.
- **Injects:** current git branch, last 5 commits on the branch, dirty-file count, any `context-log.md` from the last session, any outstanding `gotchas.md` entries tagged unresolved
- **Path resolution:** `context-log.md` and `gotchas.md` are read from the **canonical project root** (resolved via `git rev-parse --git-common-dir`), so worktree sessions still see the repo-level files instead of looking only inside the worktree.
- **Return:** `{ "additionalContext": "<assembled header, <2K chars>" }`
- **Exit:** never blocks

### save-context-log
- **Event:** Claude Code `PreCompact`; Codex `Stop`
- **Writes:** `context-log.md` at the **canonical project root** (resolved via `git rev-parse --git-common-dir`) with — current branch, files touched this session, open todos, last two user asks, last two assistant decisions
- **Worktree behavior:** the log is written to the main checkout regardless of which worktree the session ran in, so worktree cleanup does not destroy the log. Cross-worktree clobbering on the same canonical root is a known limitation pending the per-branch follow-up; same-branch sessions are unaffected.
- **Return:** no stdout needed; file write is the side effect
- **Codex Stop (spec 072 U8):** skips the rewrite when the transcript and `context-log.md` are exactly as its last write left them (stat recorded under `<TRELLIS_HOME or ~/.trellis>/state/context-log/`); a missing transcript, record or stat always writes.
- **Exit:** never blocks

### post-compact-context
- **Event:** `SessionStart` (source: `compact` when provided), through `session-start`
- **Injects:** contents of `context-log.md` if present, read from the **canonical project root** (resolved via `git rev-parse --git-common-dir`)
- **Return:** `{ "additionalContext": "<contents of context-log.md>" }`
- **Exit:** never blocks

---

## Tier 2 — heavy-gated (wrap-up)

Goal: catch "claims done but isn't" before the turn ends. Runs exactly once per stop event, guarded against infinite loops.

### stop-verify
- **Event:** `Stop`
- **Implementation:** Claude and Codex keep their registered `stop-verify.sh` paths and load the same `lib/stop-verify-core.sh`. The native Stop dispatcher bundles the core from verified release bytes. An older native session that lacks the core must restart after adopting the new release.
- **Guard:** if `$stop_hook_active == true`, exit 0 immediately. Also exit 0 if no file edits occurred this turn (pure chat / read-only).
- **Runs, in order:**
  1. **TodoWrite check** — if any task is `in_progress` or `pending`, block. Claude must complete, defer with reason, or abandon with reason. This is the receipts-required enforcement point.
  2. **Typecheck** — use `tsc --noEmit` after the selected compiler lists a project confined to one package. The inventory includes inherited configuration and imports. Prefer the nearest installed binary and defer when the package scope cannot be established. Run installed mypy on changed Python files when its config leaves target selection open. Run Go vet for one changed package. Changes in multiple Go packages or to a module manifest defer `Go vet and golangci-lint` when `golangci-lint` is on `PATH` and `typecheck (go vet)` otherwise.
  3. **Lint** — run Ruff on changed Python files and golangci-lint for one changed Go package. ESLint, oxlint and Biome run in the selected package. Defer `cargo check` and Clippy because they compile build scripts and procedural macros. Stop names both with `cargo test` when it finds a `Cargo.toml`.
  4. **Test** — never runs at Stop; the push gate runs the tests. Each detected suite is named in one visible line, `stop-verify: tests deferred to the push gate, not run at Stop: …`: a package `test` script, pytest when the package has pytest configuration in any file pytest reads it from (`pytest.ini`, `.pytest.ini`, `tox.ini`, `setup.cfg`, `pyproject.toml`), a conftest or test-named files, whatever other manifest it has (a test-file listing Git cannot produce is named as unavailable), `cargo test` for a crate or workspace, and `go test`. The push gate's autodetection covers the same suites (a Cargo crate or workspace through `cargo test --workspace --locked` against a tracked `Cargo.lock`) and reports `Tests: partial` or `Tests: not run`, naming each detected suite its command did not run. JS workspace roots (any `pnpm-workspace.yaml`, npm/yarn workspaces, lerna, nx, turbo, rush) also defer TypeScript and JS lint, which would fan out across members.
- **Worktree and deferral** — Stop uses the active linked checkout, including a detached one, and scopes checks using dirty paths and paths committed during the turn, read NUL-delimited so Unicode, spaces and a leading hyphen stay whole. A path no check can take (one holding a newline), changes spanning separate manifests, and a confirmed non-Git directory defer every check to the gate; a repository Git cannot read still blocks. An absent, empty, relative or non-string event `cwd` means the harness's working directory. A `cwd` below its checkout's top, existing or deleted (a deleted one through its nearest existing directory), binds there only when no registered worktree lies between that top and the `cwd`. Stop refuses a worktree that was deleted or lost its `.git` marker. Stop consults the registered repository when Git finds no checkout or discovers an unrelated enclosure. Stop refuses an unresolved registered lane or an unavailable inventory. The shell verifier also refuses a checkout whose root ends in a newline. Git's NUL-delimited inventory is read without a substitute separator. Relative worktree metadata resolves from its own entry. The native dispatcher refuses a caller working directory that is gone or not UTF-8 before any member runs. A deleted Python or Go file that leaves its package unrepresentable defers mypy or Go. A deleted nested project manifest (`package.json`, `go.mod`, `pyproject.toml`, `pytest.ini`, `Cargo.toml`) defers every check, since its files would fall into the enclosing package; deleting a root manifest falls through to the check-config rule and blocks. `requirements*.txt`, `constraints*.txt`, any `.txt` under a `requirements*/` or `constraints*/` directory, and `CMakeLists.txt` count as build inputs, not docs.
- **Stop execution boundary** — Stop dispatches no test suite or Cargo build and does not synchronize the Python environment (a missing `mypy` defers when `uv.lock` or `pdm.lock` is present, and blocks as a missing tool otherwise). Static checks can load executable configuration such as ESLint flat configs or mypy plugins. Stop launchers give their children `DOCKER_HOST=unix:///nonexistent/docker.sock` with `DOCKER_CONTEXT` and `CONTAINER_HOST` unset. A deferral appears in the Stop output, including as `systemMessage` in native success documents, and prevents creation or reuse of a full Stop pass receipt. Checks that ran still have their execution receipts.
- **Host fast suite** — `projects.<root>.stop_checks.fast` in `<TRELLIS_HOME or ~/.trellis>/config.json` is retired: Stop never runs it. When it is set and trusted, Stop names it as retired and writes no pass receipt; the push gate reads only tracked commands, so its coverage must come from a tracked `PROCESS_GATE_TEST_CMD`. The key is the physical main checkout, so linked worktrees share it. The config file must be regular, owned by the hook's effective uid, and mode 0600 or stricter, in a directory with no group or other write access; malformed or untrusted config is reported. Nothing in the checkout can set it. Trellis doctor reports configured or ignored values. Pre-push and merge gates use their own configurations.
- **Concurrency (spec 072 U8):** steps 2–3 are planned first and then run concurrently. The first failure in the order above blocks, with the same reason and slicing as a sequential run; checks still running at that point are signalled with their descendants and reaped, so none outlives the hook.
- **Pass reuse (spec 072 U8):** after planning checks, a later Stop reuses typecheck and lint results when a pass receipt in `<TRELLIS_HOME or ~/.trellis>/state/stop-receipts/<worktree hash>.<harness>` (directory 0700, file 0600) matches the reuse key exactly. The key binds: the tree fingerprint (HEAD, index, tracked and untracked content, as for C01); each planned command and its directory; the closure of every planned program; the whole exported environment, harness and agent variables (`CLAUDE_CODE_*`, `CODEX_*`, `HC_*`, `SSH_AUTH_SOCK`, …) included, since any check may read any variable — only `PWD`, `OLDPWD` and `_` are left out, because each check's `cd` and exec overwrite them from directories and commands already in the key (so a new harness session reruns once); every git-ignored input, walked recursively by lstat identity (`git status --ignored=matching` lists them, so `.env`, generated code, `node_modules` and `.venv` count at any depth); `.trellis.json`; and the hook files. Every planned program, and the interpreter named by a `#!` program, must be physically inside the worktree (`node_modules/.bin`, `.venv`, both covered above) or a native Mach-O/ELF binary recognised by its magic number and listed as an interpreter (node, nodejs, python*, perl*). Stop plans no package-manager check, and a package manager, launcher (`npm`, `pnpm`, `npx`, `pnpx`, `bunx`, `dlx`, `yarn`, `corepack`, `bun`, `deno`) or Rust or Go toolchain as any word of a check refuses reuse. A shell-form check with an operator, expansion or redirection refuses. A worktree script that execs a bare program (pnpm's `node_modules/.bin` wrappers end in `exec node …`) or starts a line with a bare interpreter has each one resolved on `PATH`; it must be native or in the worktree and its identity is bound (or its absence), so replacing `node` in place reruns. Anything else outside the worktree — `npx`, `yarn`, a global console script, a version-manager shim, executable text without `#!` — runs code the key cannot see, so that Stop never reuses. Nothing is skipped by name: caches (`__pycache__`, `.mypy_cache`, `.ruff_cache`) are bound like any input, so a run that rewrites them earns no receipt until they settle; `.pytest_cache`, which `--lf` reads and pytest rewrites with the same bytes every run, is bound by content; vitest's `.vite/vitest/<hash>/results.json`, rewritten with fresh durations every run, is bound by its version, sorted file list and each file's `failed` flag (durations only order files), and any other shape refuses reuse. An ignored symlink is bound by its text and the physical path its whole chain resolves to, which must be inside the worktree (not `.git/`), inside one release payload (`<TRELLIS_HOME>/releases/<version>/payload`, where `.trellis/runtime` points and the hooks themselves run from; this binds the realpath, the version and the sha256 of that release's `release.json`, and anything else under TRELLIS_HOME or a release with no `release.json` is refused), or a native binary such as a `.venv`'s python, whose identity is then bound. A dangling link, any other target, an unreadable entry, or more than 300000 ignored entries means no reuse. A receipt is written only when every check exits 0 and the full key reads the same after the run as before it, so nothing a check or another process changed mid-run is ever certified; failures are never recorded. A reuse is never silent: it adds "checks reused, not re-run" with the receipt to the advisory. A receipt with the wrong owner, group/other bits, a symlink, extra links or another key is a miss. Same-user forgery is the accepted residual: that user can already edit the hook, and the merge gate never reads a receipt. The spec 045 executed-verification receipts are unchanged: they record each execution and are never a cache, and a reused Stop records none.
- **Receipt (P37, every harness):** `stop-verify` records the receipt itself: checks it ran and passed on this Stop, or `<git-dir>/trellis-local/last-verified.json` (0600 in a 0700 directory) matching the tree. That file holds a verified record only when every planned check passed, nothing was deferred, and the tree held still through a full run, never for a `stop_checks.fast` run. Only a verified record matches: one that carries `unverified` or `deferred` never does, whatever its `checks_run`. Claude, Codex, Pi and the antigravity harness use the same rule. Chat text is never read. Report the command, exit code and diff to the user in prose.
- **Deferral is not failure (option A, 2026-12-08):** a test suite, a check that runs project build code (`cargo check`, Clippy) and a check Stop cannot bound to the lane's changes (the scope deferrals above) are deferred to the push gate by design. When every check that ran at Stop passed and the only gap is a deferral, the Stop passes. Its advisory names each deferral and says completion is unverified until the push gate passes. It writes `last-verified.json` as an unverified receipt in the no-checks shape: `checks_run: 0`, no commands, `"unverified": "deferred to the push gate"`, `"deferred"` listing the deferred checks, and `"tree_clean"` (true when the Stop saw no uncommitted change, so the record speaks for the head commit). A deferral never writes, reuses or matches a Stop pass receipt or a verified record. A degraded Stop records nothing, as on the other paths. Still blocking as `receipts`: a missing tool, dependencies not installed, a configured check that cannot run, the retired `stop_checks.fast` override, and a turn whose commits could not be inspected when nothing else was deferred and no check ran (the no-checks rule below). The native T30 coordinator validates a staged record against the same three shapes (verified, no checks, deferred) before publishing it, and refuses any other.
- **No checks configured (owner ruling 2026-12-07):** a code change in a repository where `stop-verify` plans no check does not block. It writes `last-verified.json` with `checks_run: 0` and `"unverified": "no checks configured"`, and passes with the advisory that completion is unverified. That record never counts as verification. The Stop still blocks as `receipts` when checks are configured but cannot run (dependencies not installed, a tool missing), when the run was scoped to a subtree with no checks of its own, or when the turn edited a tracked check configuration file (`package.json`, `pyproject.toml`, `Cargo.toml`, `go.mod`, `tsconfig*.json`, lint configs, `.trellis.json` and the other files `stop-verify` reads) or committed one.
- **Block condition:** any step fails OR todos are open
- **Receipt trigger (C01):** the receipts check runs only when this turn mutated the tree. The turn-baseline publisher (`UserPromptSubmit` for Claude and Codex, `before_agent_start` for a Pi user prompt) appends a fingerprint of HEAD, the index, and the content of every changed or untracked non-ignored path (including tracked files hidden by Git's assume-unchanged or skip-worktree flags, inspected through a private index copy) to `<TRELLIS_HOME or ~/.trellis>/state/turn-baseline/<worktree hash>/<harness>.<session key>` (mode 0600), with a random nonce also logged to `nonces.log` beside it. The fingerprint is incremental: `fp-cache` beside the baseline (0600) keeps each dirty file's blob id under its lstat identity (device, inode, mode, size, mtime, ctime), so only files that changed since the last fingerprint are re-read; an entry is cached only once its mtime and ctime are over two seconds old, and the resulting hash is the same as an uncached one. `stop-verify` consumes the baseline at Stop and, when the evaluation passes (exit 0 with no block, advisory included), writes the end state back as a carry line (fresh nonce, same file). A blocked Stop writes no carry, so the next Stop finds no baseline and still demands the receipt. A turn that starts without a prompt, such as a background-task notification, compares against that carry; a prompt line takes precedence over the carry when both are present. If the tree still matches every line in force, no receipt is demanded. A changed tree, a commit that left the tree clean, or a missing, malformed, unlogged-nonce or uncomputable baseline all demand the receipt. That includes a skipped prompt hook, a submodule or nested repo, and the first turn with neither a prompt baseline nor a carry. The "unknown" demand applies on every path, clean tree included, once the project's settings register `turn-baseline.sh`; before the re-render that registers it, `stop-verify` behaves as before (receipt on a dirty non-doc tree). Attachment and TodoWrite refusals still run before the unchanged-turn shortcut; a matching baseline skips typecheck, lint and tests. Requires Claude Code ≥ 2.1.294 and Codex ≥ 0.116.0. Nothing checks the Codex floor yet; `trellis doctor`'s Claude Code version row (B0-5) warns below the Claude Code floor.
- **Pi concurrency and failure:** each prompt publishes a baseline in its own session namespace. A failed or interrupted publication is not allowed to reuse an older carry; Stop treats that turn as unknown. A standing failed completion is not rebaselined by the next prompt. The fingerprint covers the shared worktree, not an edit's author: another session changing the checkout during the turn conservatively triggers checks. Use separate worktrees when independent attribution matters.
- **Pi session-instance assumption:** one extension instance serves at most one active Pi session. Its in-memory completion state, baseline-trust flag and attempt counter are not keyed by session ID; a future host that multiplexes sessions through one instance must isolate that state per session before using this shortcut.
- **Residual (accepted, C01):** the baseline and nonce log are ordinary files owned by the agent's own user. An agent that deliberately rewrites both with the current fingerprint can suppress the receipt demand on a turn that changed code. The 0600 mode, the out-of-worktree location and the nonce stop accidental or lazy tampering only. This is the same trust level as the same-user `last-verified.json` record: the demand is a nudge, and real verification stays in the pre-push and merge gates. A turn that edits and then exactly reverts to the entry state also reads as unchanged, because the check compares end states.
- **Residual (accepted, C01): un-arming.** A project counts as armed only while its settings register `turn-baseline.sh`, and `.claude/settings.local.json` is git-ignored. An agent can remove that registration without dirtying the tree. The project then behaves exactly as it did before C01: a dirty non-doc tree still demands the receipt, and a turn that committed its code and left the tree clean, with no baseline, passes, as it always has. Re-attaching re-renders the registration. Same trust level as the residual above.
- **Error slicing on failure:**
  - Typecheck / lint output → **first 30 lines** (compile errors are at the top; the rest is cascade noise)
- **Return on block:** `{ "decision": "block", "reason": "<step name>: <sliced output>" }`
- **Return on pass:** exit 0, no output (an advisory when checks were reused, deferred or unavailable)
- **Budget:** 90s soft cap for typecheck and lint; tests run at the push gate.
- **Subtree scoping:** if every changed non-doc file in the turn sits under one subdirectory that carries its own manifest (`package.json`, `go.mod`, `pyproject.toml`, `pytest.ini` or `Cargo.toml`), the hook `cd`s into that subtree before steps 2-3. Cuts wall time + noise on monorepos. Changes spanning separate manifests (including the root) defer every check to the gate. Escape hatch: `PROCESS_GATE_FORCE_ROOT=1` always plans at the root, where workspace roots still defer.

### ui-verify
- **Event:** `Stop`
- **Guard:** only JSON Boolean `stop_hook_active: true` reenters; strings never bypass verification. Then runs only when the turn's diff touches UI files (project-configured glob — typical: `**/*.{tsx,jsx,vue,svelte,html,css}`)
- **Runs:**
  1. Checks dev server is reachable on configured port. If not, starts it via the `monitor` tool and waits for ready signal (configured regex in stdout, e.g., `ready in \d+ms`).
  2. Takes a screenshot of the affected route(s). Preferred path: computer-use MCP `screenshot` after navigating the user's browser. Fallback path: headless Playwright (`npx playwright screenshot <url> <out>`).
  3. Attaches screenshot path to the response.
- **Block condition:** dev server fails to start, OR screenshot path is empty, OR Claude claimed a UI change without running this hook
- **Return on block:** `{ "decision": "block", "reason": "UI-visible change requires visual verification. <specific failure>" }`
- **Design choice (parked for Phase 2):** fallback policy — do we require computer-use when available and only fall back to Playwright if the user's browser is unreachable, or always prefer Playwright for determinism? Start with: prefer computer-use (matches the "verify what the user sees"), fall back to Playwright silently.

---

## Realized cores — reviewer ladder & ui-verify decision core

This section is the **authoritative implementation interface** for the reusable
reviewer ladder and the Tier-2 `ui-verify` gate: where the
prose above describes intent, the contracts here describe what the shipped
`core-rules/hooks/lib/*.sh` cores actually do. Where they differ, the cores win — the
differences are deliberate and called out inline. Framing convention: every core emits
**exactly one newline-terminated line of JSON**, machine-readable and byte-stable; the
core never decides block/allow. The **caller** maps the payload to its own `emit_block`:
Claude Stop exits 2, Codex Stop exits 0.

### Reviewer ladder (`lib/code-reviewer.sh`)

The realized reviewer is **not** an Agent-tool
dispatch; it is a three-rung ladder that emits one findings line and lets the caller
gate. Resolution order, first that applies wins:

1. **Rung 1 — operator or pi resolver override (`$CODE_REVIEWER_CMD`).** If set
   and resolvable on `PATH` (`command -v`), it is `exec`'d with the untouched
   stdin on fd 0. That command then owns the contract (its own stdout + exit).
   Pi workflows supply the live non-Anthropic reviewer command here via the role resolver when needed;
   unset on Claude Code/Codex → fall through, while unset on pi → skip the
   model rung and use rung 3.
2. **Rung 2 — Claude Code/Codex LLM review (`claude -p`).** This rung is
   available only to those harnesses and is skipped if `claude` is absent or
   the fork-bomb sentinel is set (see below). Pi MUST NOT enter it; pi review uses rung 1 via workflows/subagents. The
   verified invocation is:
   `claude -p --max-turns 1 --output-format text --model <haiku|opus> --effort <xhigh|medium> --tools Read --max-budget-usd <0.50|1.00> "<prompt>"`
   with the JSON envelope piped on stdin, wrapped in a **perl-alarm
   portable-timeout shim** because GNU `timeout` (and `gtimeout`) is absent on
   macOS. The single canonical source for the runtime prompt is the heredoc in
   `core-rules/hooks/lib/code-reviewer.sh`. Output is normalized (jq-strict,
   with a jq-less tolerant fallback) to one compact `{"findings":[…]}` line.
   `review_route` sizes the payload diff: at most 5 file sections and 400
   added+deleted hunk lines (`REVIEW_HAIKU_MAX_FILES` / `REVIEW_HAIKU_MAX_LINES`)
   routes to Haiku xhigh, anything larger to Opus medium. Per the model-routing
   rule, Haiku xhigh suits bounded units (about Opus low's quality at a quarter
   of its cost) and Opus medium suits review that needs cross-file judgement.
   The size is the payload's, so a small delta re-review routes to Haiku.
   A non-empty payload with no file sections (one it cannot size) and a
   failed route both go to Opus medium.
   The budget cap is $0.50 for Haiku and $1.00 for Opus: Opus medium on a
   payload near the 200000-byte cap costs about $0.45-0.65, and a run that
   hits the cap fails as `error_max_budget_usd` after it has been billed.
   Any failure — `claude` nonzero, timeout (perl-alarm exit 142), perl missing,
   parse failure, multi-value or unparseable output — falls through to rung 3.
3. **Rung 3 — deterministic regex fallback.** A pure, side-effect-free scan of
   the raw unified diff. Findings carry `file=""`, `line=0`, `confidence=0.9`
   (a regex scan has no reliable file/line). This is the unit-testable core for
   the bats suite.

**stdin contract:** read once (single-shot), EITHER a JSON envelope
`{diff, autonomy_level, decisions_log}` (jq present and `.diff` non-null → that string is
the diff under review) OR — if not valid JSON, or jq absent — the entire stdin treated
as a raw unified diff. `decisions_log` is populated only at autonomy L4/L5.

**stdout contract:** exactly one line —
`{"findings":[{"severity":"critical|important|minor","file":"path","line":N,"msg":"short","confidence":0.0-1.0}]}`
— or `{"findings":[]}` when nothing is found. `confidence` is **optional / back-compat:
absent is treated as `1.0` by the caller**. Uniform single-`\n` framing across all three
rungs. Built-in LLM success carries `"status":"completed"`; any rung-2 route that fails
or is unavailable (pi absent or failing inside an hc terminal, claude absent or failing outside)
carries `"status":"degraded"` with the deterministic fallback findings. A missing status
counts as completed only for a rung-1 operator override (legacy); otherwise the caller
treats it as incomplete and mints no review marker. Only the recursion-guarded nested run
emits a bare envelope, and the Stop hooks exit on that sentinel before invoking the ladder.

**fail-OPEN on infra vs fail-CLOSED on a real finding.** Every infrastructure failure
(no jq, no eligible reviewer command, timeout, SIGPIPE, unparseable LLM output)
degrades to `{"status":"degraded","findings":[]}` and **exit 0 — never blocks on infra**. Conversely, a
successfully parsed finding with `severity=="critical"` is the one path that makes the
**caller** block (Claude Stop exits 2; Codex Stop exits 0 with block JSON). Severity is
case-insensitive and `blocker` maps to `critical`; `important` and `minor` are advisory.
An unrecognised severity is a malformed, unreviewed result and never earns a review marker;
a critical in the same envelope still blocks before the malformed result is handled.
The same holds for envelope shape: a parseable critical blocks under an unrecognised status,
in a findings object instead of an array, or in a later JSON value.
`critical` is reserved for **exactly three classes**: (1) a security hole introduced
by the diff, (2) data loss, (3) a broken build. Everything else is `important` or
`minor`.

**Fork-bomb sentinel `TRELLIS_REVIEW_IN_PROGRESS`.** The Claude-only rung 2
spawns a child `claude` turn, whose own Stop hook would otherwise re-fire the
reviewer — recursively. The usual `stop_hook_active` guard does **not** help
here: it is `false` in the `claude -p` child, since that child is a fresh,
separate session, not a re-entrant stop. So the reviewer **exports
`TRELLIS_REVIEW_IN_PROGRESS=1` before the `claude` call** and the Stop-side hook
checks it; on entry, if the sentinel is `1`, rung 2 is skipped outright and the
ladder goes straight to rung 3. The sentinel is the only recursion guard on this
Claude-only path.

### ui-verify decision core (`lib/ui-verify-core.sh`)

Refines `ui-verify`. The realized core **ignores stdin** and decides from git state +
env, not from the hook envelope (reading stdin in a sourced lib would hang). It emits one
line — `{"verdict":"skip|advisory|block|pass","reason":"…","artifacts":["…"]}` — and the
caller maps `verdict=="block"` to its own `emit_block` (Claude Stop exits 2;
Codex Stop exits 0 with block JSON). `artifacts` is `[]`
except on `pass`, where it holds the screenshot path. The core itself always exits 0.

In a project registering `turn-baseline.sh`, the prompt hook also writes a separate,
nonce-validated UI baseline under the private turn-baseline state directory. The UI
wrapper reads its session's prompt HEADs independently of `stop-verify`, and the core
includes committed-range paths as well as the current worktree. Multiple prompts before
Stop retain their entry HEADs, up to 64 entries and 24 hours; older entries are evicted
first, and any eviction makes the baseline unknown rather than trusting a partial history.
A UI block keeps the baseline for retry; a skip, advisory or pass consumes it unless a
writer holds its lock. Missing, corrupt, stale or uncomputable state is an advisory rather than a
silent skip, including a promptless turn with no UI baseline. Same-user state forgery is
the accepted residual, as for the DoD baseline. An unarmed project retains the legacy
worktree-only presence check, so a commit-and-clean UI turn can still be missed until
`turn-baseline.sh` is registered.

Decision table (first matching row wins):

| Condition | Verdict |
|---|---|
| No UI files changed this turn (presence gate) | `skip` |
| Armed project with unavailable turn baseline and no visible UI worktree change | `advisory` |
| UI changed, but **no** visual tool available (`UI_SHOT_CMD` unset and `npx --no-install playwright` not found) | `advisory` |
| UI changed, visual tool present, but **dev server not reachable** at `http://localhost:$UI_PORT$UI_PATH` | `advisory` |
| UI changed, tool present, server up, but the screenshot command **timed out** (perl-alarm 142) | `advisory` |
| UI changed, tool present, server up, command ran, **non-empty screenshot produced** | `pass` |
| UI changed, tool present, server up, command ran (not a timeout), yet **produced no artifact** | `block` |

The narrow `block` surface is the key refinement over the Tier-2 prose:

- **`block` fires only when a visual tool IS present and the dev server is up, yet the
  capture produced nothing.** "Tool can't be attempted" is never a block.
- **Server-down is `advisory`, not `block`** — an intentional divergence from the old
  `ui-verify.sh`, which blocked on server-down. "Could not attempt verification" fails
  open; only "attempted and got nothing back" gates.
- **There is no "claimed a UI change without running the hook" detection.** Because the
  core decides from git state rather than from a stdin claim, that third block condition
  from the prose above does not exist in the realized core.

**Env knobs:** `UI_REGEX` (UI-extension egrep; default `\.(tsx|jsx|vue|svelte|html|css)$`),
`UI_PORT` (default `3000`), `UI_PATH` (default `/`), `UI_SHOT_CMD` (override screenshot
command, receives `<url> <out>`; also forces tool detection to report `custom`),
`UI_VERIFY_TIMEOUT` (bounded-probe wall-clock seconds; default `20`), and the
`CODEX_PROJECT_DIR` / `CLAUDE_PROJECT_DIR` / `$PWD` project-dir fallback chain.

---

## Tier 3 — git-boundary (portable clone-local dispatcher)

Goal: last-line defense. If a tier-1 or tier-2 hook misfired, the local git commit/push still catches it. Never the primary gate — Claude should not rely on these running. Ownership, chaining, and recovery follow `core-rules/inheritance.md` §7; this section does not establish a competing install shape.

### Hook authority and drift
- **One owner:** attachment records the prior local `core.hooksPath` and sets the clone's active path to its absolute dispatcher below `$TRELLIS_HOME/state/git-hooks/<checkout-id>/`. The dispatcher is local clone state, not a tracked project artifact, and is the sole Trellis hook owner.
- **Husky boundary:** `.husky/` remains project-owned when present, but it never carries Trellis hooks and is never the active Trellis `core.hooksPath` while attached.
- **Chaining and detach:** the dispatcher invokes an executable prior `post-checkout` hook with its original arguments and standard input before release reconciliation, and it does not hide a prior non-zero result. Detach restores the recorded prior setting only when it still matches; a changed hook configuration is a conflict and is never clobbered.
- **Doctor:** `trellis doctor` verifies that exactly one local `core.hooksPath` equals the recorded dispatcher, and reports drift — including a package installer re-clobbering the setting — as an error. Its messages point to `trellis doctor --fix`, never to a bare `git config` write.
- **The single repair exception (spec 055 R4.6):** `trellis doctor --fix` restores the managed path when husky's `prepare` has set it to `.husky/_`, and in no other case. It takes the checkout lock that attach and detach take (serializing it against Trellis writers, not husky), and writes only when every condition holds: every worktree `git worktree list` knows is attached, exactly one record (the worktree that owns the shared exclude block) has hooks enabled with this managed path, and every other is the `{"enabled":false}` record attach writes for a linked worktree; the local value is exactly one `.husky/_`; the managed dispatcher verifies; and the recorded previous path is `.husky/_`, or null with no hook file in `.husky/` outside `_/`. Otherwise it refuses, changes nothing, and names the failed condition and its remedy. After writing it re-reads: if the value is still exactly the one it wrote but a check failed, it restores the preflight value; any other change is reported, not restored. It prints the value before and after.
- **Adopting husky (spec 055 R4.6a):** `trellis doctor --fix --adopt-husky` is the explicit operator action for a recorded previous path of null while `.husky/` holds project hooks. Under the same lock it records `.husky/_` as the previous path in the hooks-enabled owner record and in the `previous-hooks-path` sidecar every worktree shares (linked worktrees' disabled records are checked, never written), and creates one passthrough shim per passthrough-eligible hook name in `.husky/_/` (never `pre-push` or `post-checkout`). It refuses before writing unless every record of the checkout names one release, that release is the active CLI release and its payload verifies, and every passthrough-named entry in the managed dir is a default hooks dir shim (below), byte for byte. It removes those default shims, since git stops running `.git/hooks` once `core.hooksPath` names `.husky/_`, then writes shims, then the record, then the sidecar; any failure, including a failed repair after it, restores every file to its original bytes and mode, removes the shims it created and puts the default shims back.
- **Default hooks dir as predecessor (spec 074 T68):** with no previous `core.hooksPath` recorded (`previous_hooks_path: null`, empty sidecar), git ran `<common dir>/hooks` (`.git/hooks`, shared by linked worktrees) before attach, so attach, relink and release adoption shim each executable standard hook name there, `*.sample` and Trellis-owned `pre-push`/`post-checkout` excepted. Only a regular file in a real directory counts; a symlinked hook or hooks dir gets no shim, and the shim, which resolves the dir at run time with `git rev-parse --git-common-dir` as the dispatchers do, never follows one. The shim body differs from a recorded predecessor's (`trellis-managed-passthrough-default`), whose bytes are unchanged; strict verification, the post-checkout fast path (hook digest memo schema 2, `default_shims`) and detach treat it like any shim, and drift is a refusal re-synced by the next attach. Detach still unsets `core.hooksPath`, never writing `.git/hooks`. The expected set follows the release: one whose bundled library lacks the `# trellis-capability: default-hooks-dir-shims` marker predates these shims and its own verifier refuses them, so attaching at it, or rolling back to it, writes none (and its memo stays schema 1), while adopting a current release adds them.
- **Harness warnings:** SessionStart (both harnesses) and a `PostToolUse(Bash)` guard after package-manager, `make`/`just`, `core.hooksPath` and `worktree add` commands add one advisory line on drift. Neither writes anything; between the drift and the repair, pushes are ungated because git no longer invokes the dispatcher.
- **Per-install workaround:** `HUSKY=0 pnpm install` (or the npm/yarn equivalent) skips husky's `prepare` for that install. Do not set `HUSKY=0` globally: it also disables husky's own hooks.
- **Installed Trellis handlers:** the dispatcher provides `post-checkout` reconciliation and the `pre-push` gate. Trellis does not install `.husky/pre-commit`, `.husky/commit-msg`, or `.husky/pre-push`.

### pre-push (portable dispatcher → `core-rules/githooks/pre-push`)
- **Runs, in order:**
  1. **PR-flow guard** — blocks direct push to `main` or `master` across all Trellis projects. Commits must land on a branch and merge via PR. Emergency override: `TRELLIS_ALLOW_MAIN_PUSH=1 git push` (use rarely; every invocation should be documented in the project's `gotchas.md` or a commit message trailer). The override bypasses only the PR-flow policy, not the merge gate below — `run-all.sh` still runs in merge mode.
  2. **Mandatory spec gate** — `spec-gate.sh --gate`; disabled by default and blocking only when explicitly enabled.
  3. **AEO warn adapter** — `lib/aeo-gate-warn.sh`; instance-only, disabled by default, relevant-page-only, exactly one non-blocking verdict when enabled.
  4. **The merge gate** — `process-gate/scripts/run-all.sh --mode=<merge|push> --range=<base>..HEAD`, derived from the pushed refs: a push targeting `main`/`master` runs `--mode=merge` (full BLOCKED semantics, no downgrade), a WIP feature-branch push runs the lenient `--mode=push`. Merge mode takes no default range and refuses without an explicit `--range` or `--base`. In push mode with neither flag, the shared diff-base resolver (`process-gate/scripts/lib/diff-base.sh`) picks the base; if it cannot derive one, run-all gates every commit not on the local `main` (else `master`), receipted `via fallback`, and otherwise refuses. There is no `HEAD~1..HEAD` fallback. This single call supersedes the old standalone typecheck+lint+test block (`check-tests.sh` is a strict superset of those). It covers the deterministic gate set: PR-hygiene, secrets, bypass markers, tests, docs, stack profile, security-diff, and analyze. rc 1 → block (exit 1); rc 2 → warn (exit 0); rc 0 → ok.
- **Purpose:** catches anything where `stop-verify` was bypassed (manual commit outside a Claude turn, amended commit, etc.) and enforces Trellis's PR-flow policy + the deterministic merge gate at the git boundary.
- **Stop deferral guard (option A, 2026-12-08):** the Tests gate (`check-tests.sh`) reads `<git-dir>/trellis-local/last-verified.json` (via `python3`, falling back to `jq`). When it is a deferred record that speaks for the pushed head (`tree_clean` true and `head` equal to the pushed commit), the gate fails unless it ran and passed what that Stop deferred, in this run or as a reused verdict of its own for the same tree. A suite, build or scope deferral needs the test stage with scope `full`, `narrowed` or `reused`. A deferred `typecheck (...)` or `lint (...)` (or `cargo clippy`) needs that stage, or a battery declared to cover static checks; for Go, `typecheck (go vet)` (recorded when `golangci-lint` is absent) requires typecheck, `Go vet and golangci-lint` (recorded when `golangci-lint` is on `PATH`) requires typecheck and lint, and `Go vet and tests` requires typecheck and tests. A docs-only, release-metadata, `partial`, `unknown` or `not run` scope does not count, nor does the missing-package-manager early exit; incomplete autodetection downgrades any run scope other than `not run`/`unknown` to `partial` and is also rejected directly by the guard. A record that claims a deferral for the head but breaks the shape binds as `checks (malformed deferred record)`, and an existing `last-verified.json` that is corrupt, oversized or cannot be read by either `python3` or `jq` fails closed as `checks (unreadable deferred record)`. A record for another head, or from a Stop that saw uncommitted changes, does not bind. The finding names the deferral and the unmet stage. Remedy: declare the project's commands (`PROCESS_GATE_TEST_CMD`, `PROCESS_GATE_TYPECHECK_CMD`, `PROCESS_GATE_LINT_CMD`) so the gate runs them. The record is same-user state, like the rest of the receipt: deleting it removes the guard, so this is a backstop that keeps deferred checks from being skipped silently, not a security boundary.
- **Block:** PR-flow guard trips, or `run-all.sh --mode=merge` returns a hard failure.
- **Cross-harness reach.** Git hooks are harness-agnostic — they run under Claude Code and Codex (pi has no separate git-hook surface and shares the Codex surface). This local `pre-push` git hook is therefore the cross-harness merge gate **for the deterministic gate set only** (the eight gates above): it is **fail-closed at push** — but **not un-bypassable**. The only escape is an explicit `--no-verify` / direct-push, itself a logged tripwire that an optional operator bypass audit can surface after the fact. There is **no** ui-verify / receipt gate in `run-all.sh`; those turn-level gates are enforced through each enabled harness's native session path, not at the git boundary.
- **GitHub-side complement:** local guard prevents accidents; branch protection on the remote is the durable gate. Every Trellis project should have `main` branch-protected (require PR, passing status checks, merge-commit only — squash-merge disabled in repo settings to preserve full history). Review-count enforcement is N/A here — sole-maintainer org, GitHub blocks self-approval; the PR window itself + CI is the gate.

### spec-gate (mandatory feature pipeline — spec 006)

The gate that makes "every feature gets specced" enforceable rather than aspirational. **Default OFF** — inert until a project sets `mandatory_pipeline.enabled: true`.

- **Teeth location:** the portable dispatcher invokes the verified release's `core-rules/githooks/pre-push`, which invokes `.claude/hooks/spec-gate.sh --gate` (`.agents/` fallback) **after** the PR-flow guard, **before** the process-gate. A block exits non-zero → the push is refused. This is the load-bearing enforcement point.
- **Parity by construction:** the verdict engine `lib/spec-gate-core.sh` is a **pure function of git + filesystem state** (branch diff size, changed paths, in-range spec triad, bound `/surgical` marker) with **zero model classification**. Same repository state → same verdict on Claude Code and Codex (pi reuses the same core via workflows). Determinism, not prose, does the enforcing.
- **Early-warning:** Claude Code and Codex register the script first in their Stop manifests; pi workflows surface the same block via the role resolver where needed. Each surfaces the block before push, while the git-boundary invocation remains the load-bearing gate.
- **Thresholds** (config, most-specific wins: project-local `.trellis.json` → deprecated project-local `.trellis.config.json` → immutable runtime `trellis.config.json` → built-in): `spec_required_diff_lines` (floor, default **80**) and `surgical_max_diff_lines` (surgical ceiling, default **400**).
- **Gated diff:** net added+deleted in the exact resolved range, with non-feature paths excluded (tests, `docs/`, `specs/`, `audits/`, the root `gotchas.md`/`decisions-log.md` records and their archives, lockfiles, generated, and operational config like `*.yml`/`package.json`/`trellis.config.json`). A protected import is discounted only for a whole non-renamed path whose complete before/after tree entries equal the corresponding protected transition: for range B..H, trusted protected tip T, unique P=merge-base(H,T) and X=merge-base(B,P), require entry(B)=entry(X) and entry(H)=entry(P). Mixed files, renames and missing/ambiguous proof retain the full original count; raw diff failure blocks. Receipts disclose raw count, discounted count and protected anchor SHA when discounted. Below the floor → passes with no spec (surgical-by-default). Above the floor → one of three routes required.
- **The three routes** (above the floor):
  1. **Spec** — a full `specs/NNN-*/{spec,plan,tasks}.md` triad **added or modified in this branch's range** (merely existing on `main` does not count — C-CRIT-1), each file non-template (≥200 bytes, no `<NNN>`/`<slug>`/`TODO-SPEC`/`SCAFFOLD-PLACEHOLDER` — C-CRIT-2), **plus** an interview artifact at L1–3 (`clarify.md` in the triad or a `.claude/spec-waiver`). At L4–5, the triad itself satisfies the gate; writing to `decisions-log.md` is voluntary and left to the operating model's judgment.
  2. **Surgical** — a size-capped exemption via `/surgical "<why>"`, honored only while the gated diff stays ≤ the ceiling.
  3. **Emergency** — `/surgical --emergency "<why>"`, an any-size override that is audit-logged and obligates a post-facto spec.
- **Marker:** `/surgical` writes a branch-bound marker at `<worktree-root>/.claude/session-surgical` (7 fields: branch, worktree, canonical branch base, declaring HEAD, session, mode, reason) via `spec-gate.sh --mark[-emergency]`. Linked worktrees do not fall back to markers in the main checkout. Match the branch/worktree/canonical base, not the remote-old transport base; declaring HEAD must be a full commit identity ancestral to the evaluated end. Later descendant commits retain the declaration; a dropped declaration, base change or worktree move breaks it. The exact pushed range must fit inside the canonical branch scope (an unpublished parent is not implicitly declared). Surgical checks the larger of current push and cumulative branch counts against the ceiling, applying the same protected-import discount to both; emergency still requires its audit append. Never hand-write the marker. Whole-path counting deliberately retains mixed-file false positives; virtual-merge refinement is deferred to 1.5.4.
- **Strict Stop input:** both transports validate the complete envelope before any pass-cache hit. Only JSON Boolean `stop_hook_active: true` short-circuits reentry; a missing key means false, while strings (including `"true"`), null and other non-Booleans block. With a working engine, valid reentry retains its emergency-audit side effects before returning. If jq is missing, the strict Perl/trusted-native-Python fallback still recognizes a genuine Boolean true to prevent a Stop loop; other inputs block with jq named as the missing tool.
- **No Stop pass cache (1.5.2):** every Stop early warning computes the full verdict. Its 1.4 pass cache (spec 072 U8) is removed: no key over files and refs covered every Git-side input (effective configuration, attribute files, replacement objects), and with the default branch resolved once per verdict the cache saved under 50 ms of Stop. A disabled policy, then the protected branch, decide a Stop pass before the diff range is resolved; a block and `--gate` keep their diff-base receipt. Stale entries under `<TRELLIS_HOME or ~/.trellis>/state/spec-gate/` are never read.
- **Audit log:** `sg_valid_marker` appends to `<canonical-root>/.claude/spec-gate-audit.log` — `emergency-override` on every emergency push, `oversized-surgical` when a surgical claim grows past the ceiling. Both are gitignored; `fleet-process-audit` surfaces them (an emergency with no follow-up spec is a visible debt).
- **Fail semantics (SC11):** mandatory-pipeline decisions fail **closed** on broken infrastructure: absent `jq`, Git/diff/triad failures, unavailable baseline and uncertain branch identity block rather than warn. `TRELLIS_NO_JQ_DEGRADE=1` cannot clear this mandatory Stop check. A present malformed policy blocks independently. With readable valid policy, an absent block or `enabled:false` still passes even outside Git; Git is required only when the pipeline is enabled. Protected/sub-floor no-op precedence remains unchanged; `--gate` retains its harness-neutral exit-1 block contract and never uses the Stop cache.
- **Block message:** the three-route remedy prints to stderr on a blocked push; see `sg_remedy_message`.

### AEO diff adapter (spec 033)

`core-rules/hooks/lib/aeo-gate-warn.sh` is the git-boundary adapter for deterministic AEO Mode 2. It is deliberately not a Claude or Codex event hook; both canonical pre-push files call the same library after spec-gate and before process-gate.

- `aeo_gate.enabled` defaults to `false`. Enabling requires `project`, `url`, `marker_file`, `marker`, and an accepted `baseline` path in the repository config.
- Only changed `.html`, `.htm`, `.md`, `.mdx`, `.ts`, `.tsx`, `.js`, or `.jsx` paths invoke the diff runner.
- Evidence lands below `.git/trellis-aeo/<HEAD>` and cannot dirty source.
- PASS, REGRESSION, runner failure, missing baseline, and malformed configuration all exit zero. An enabled relevant invocation emits exactly one `[aeo-gate]` verdict on stderr; absence, disabled state, and irrelevant diffs are silent.
- This is an instance rollout surface, not fleet enforcement. Blocking requires the later operator decision named in Spec 033.

---

## Invariants across all tiers

- **Never skip with `--no-verify`.** If a hook fails, fix the cause. If the hook is wrong, fix the hook and commit that separately.
- **`stop_hook_active` guard is mandatory** on every `Stop` hook. Missing it causes infinite loops when a blocked hook triggers another stop.
- **Exit codes matter:** `0` = pass (continue), `2` = block with stderr shown to Claude, anything else = non-blocking error (logged).
- **JSON return takes precedence over exit code** when both are present.
- **Hooks run with the user's env,** not Claude's sandbox. A hook that needs `node` or `python` assumes the project's local toolchain is installed.
- **Budget discipline:** tier 1 ≤ 3s, tier 2 ≤ 90s (stop-verify) / 60s (review) / project-configured (ui-verify). Over budget → refactor, don't accept.

---

## Project overrides

Each project may override:
- Optional `post_edit.format_on_save` opt-in in `.trellis.json` for `post-edit-verify`
- Typecheck/lint/test commands for `stop-verify` and `pre-push`
- UI file glob and dev-server port/ready-regex for `ui-verify`
- Commit scope allowlist for `commit-msg`

Overrides live in the project's `.claude/hooks/config.sh` and/or `.codex/hooks/config.sh`. The parent hook scripts are read-only; projects point them at their tools via env vars.

---

## Lineage

Core patterns (block-destructive, post-edit-verify, stop-verify) trace back to [iamfakeguru/claude-md](https://github.com/iamfakeguru/claude-md) (MIT). That template was the seed for this fleet's earliest hook stacks. This file extends the template with: the three-tier architecture, `stop-verify`'s TodoWrite guard, `ui-verify`, the `session-context` / `save-context-log` / `post-compact-context` hooks, and the git-boundary tier.
