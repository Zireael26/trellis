# Changelog

All notable changes to Trellis are documented here.

The format follows [Keep a Changelog 1.1.0](https://keepachangelog.com/en/1.1.0/), and this project uses Conventional Commits. Portable Trellis releases use semantic versions and annotated immutable tags. Earlier dated entries remain as historical records.

## [Unreleased]

## [1.12.0] - 2027-01-01

1.12.0 moves the remaining Bash hooks into the native `trellis-hooks` program: the end-of-turn checks, session start, compaction, the save before compaction, post-edit checks and the pull request recorder. The hooks decide as before; no commands or features are added. The full list of intended differences is in `specs/088-rust-only-hooks/spec.md` and, for Stop, in `native/trellis-hooks/src/stop/PORT.md`.

### Changed

- Stop (`attach-verdict`, `save-context-log`, `stop-verify`, `ui-verify`), SessionStart, PreCompact, PostCompact, PostToolUse (`post-edit-verify`, `slop-tripwire`, `hookspath-guard`) and the pull request recorder run inside the native program on arm64 macOS and x86_64 Linux. On other hosts Claude and Codex keep the shell hooks; Antigravity needs a native program.
- Bash still runs in these cases: the screenshot check of a project that has a hook `config.sh`; the expansion of a `UI_SHOT_CMD` with wildcards; PreCompact when the installed release's save-hook files differ from the built-in ones; the launcher's fallback when hook files differ; the worktree create and remove hooks; an installed release's own attach check; Pi's dispatcher; and, on Linux, a project tool whose script has no `#!` line.
- Version probes for Node and Python, and Git while the toolchain is chosen, end after 10 seconds and then count as no answer. Other Git calls and helpers of Stop end after 280 seconds, and that Stop is refused; the TypeScript scope probe and screenshots have their own limits. When a hook is stopped, or its worker ends without a decision, every process in the worker's session is ended.
- The hook members inside the native program no longer need `jq`, Perl or Python, and where the Bash hooks used jq they read JSON as jq 1.7.1 does on every platform, apart from the exceptions in the spec. The launcher and the Bash cases above still need `jq`.
- Stop is stricter in four unusual cases: an octal-looking fail counter such as `08`, a `TODOS_FILE` that starts with `-`, an attachment owner file with two documents, and a `-0` count in the last record.

### Fixed

- The reproducible-build test finds the Rust packages during a push check. It could not pass there before, which refused the 1.11.3 tag push.
- The README no longer names old release versions.
- Two causes of false failures when `trellis merge` runs this repository's full tests on macOS. `scripts/run-tests-local.py` now gives the planner and shards `LANG=C` when `LC_ALL` and `LANG` are both unset or empty, because Homebrew Bash sometimes crashes with no locale. It also drops the merge gate's own `CLAUDE_PROJECT_DIR` and `PROCESS_GATE_HEAVY_LAUNCHER`, which hook and merge tests picked up. The registry admission test pins `awk` and `jq` too, and a worktree test cleanup no longer fails when the attach status job is still writing.

## [1.11.3] - 2026-12-30

1.11.3 ships lean verification-loop improvements evaluated across the fleet: write-time behavioral-test guidance and invariant replay hygiene in on-demand references (keeping `core-rules/AGENTS.md` unchanged at 5,244 bytes), a `ui-verify` exit-code bug fix with manual computer-use recovery guidance and an opt-in loopback headless Chrome pilot adapter, and `stop-verify` fixes for local ESLint resolution and Python/no-remote checkouts.

### Fixed

- `ui-verify` now requires exit code `0` in addition to a valid non-empty in-root screenshot file on both dev-server and static capture paths, and unlinks partial/unverified artifacts on nonzero exits, timeouts, or partial multi-page static failures instead of treating nonzero exits with partial bytes as a pass (`core-rules/hooks/lib/ui-verify-core.sh`).
- `ui-verify` no-tool advisories now direct manual computer-use verification on the affected route/viewport without claiming hook pass when Playwright is unavailable.
- `stop-verify` now resolves a locally installed `node_modules/.bin/eslint` before checking whether `npx` is on `PATH`, matching TypeScript binary resolution (`core-rules/hooks/lib/stop-verify-core.sh`).
- `stop-verify` separates explicit pytest configuration (`pytest.ini`, `.pytest.ini`, `conftest.py`, `[tool.pytest*]`, `[tool:pytest]`, `[pytest]`) from bare `test_*.py`/`*_test.py` files, naming the latter `Python tests (runner unspecified)` instead of assuming `pytest`, and advises running local checks directly (reporting command, result, and nonzero test count for test suites) when local Git metadata confirms zero configured remotes while keeping the unverified receipt and future push-gate obligation intact.
- Fixed stale wording in `core-rules/skills/process-gate/references/tests.md` that implied `stop-verify` runs tests.

### Changed

- Updated the on-demand Definition of Done test bullet in `core-rules/references/root-detail.md` with write-time behavioral-test guidance (real public boundary, fake external dependencies, assert observable behavior rather than markup/class regexes/stub calls).
- Extended the on-demand Risk-to-test rule in `core-rules/skills/process-gate/references/tests.md` with domain invariant triggers and minimized failing input / seed replay hygiene (keeping randomized fuzzing out of Stop).
- Added opt-in pilot adapter `scripts/ui-shot-chrome.sh` for `UI_SHOT_CMD` on server-only sessions using installed headless Chrome/Chromium with a fresh disposable profile, no remote debugging port, and strict loopback `http://` URL enforcement (rejecting `file://` and non-loopback hosts).
- Cut over all active Opus and Sonnet routes to `claude-opus-5-6` and `claude-sonnet-5-6` (replacing `claude-opus-5-5` and `claude-sonnet-5-5` on the `opus` verdict and `sonnet` seats, updating the `security-gate` Anthropic default from `claude-opus-5` to `claude-opus-5-6`, adding operator-only `opus-5-6-high`/`medium`/`low` seats, keeping the `high` owner cap, and holding `opus-5-6-*` seats out of unattended Conductor stages), fenced retired `claude-opus-5-5`/`claude-sonnet-5-5` entries in existing machine rosters as `retired-model` without crashing hydration until `trellis roster discover` refreshes them (preserving restrictive `fleets` policies on unambiguous same-seat/harness/provider upgrades and holding ambiguous replacements unconfirmed), split `claude_roles.routing` into `consequential` (`opus high`) and `routine` (`opus medium`, escalating to `high`), regenerated the SessionStart roster digest in `core-rules/hooks/lib/session-context-core.sh`, synced model-routing/roster/prompting-delta/orchestrate/foreman/red-team docs, and added boundary-checked `opus-5-6` / `sonnet-5-6` token pricing in `scripts/token-report.py`. Upgrade note: run `trellis roster discover --write` after adoption so local machine rosters replace retired `5.5` routes with `5.6` — explicit `5.5` Claude Code routes are replaced with provisional unconfirmed `claude-opus-5-6` routes (`opus:unconfirmed-route`) until verified/confirmed rather than carrying 5.5 confirmation forward, while catalog-following routes that omit `native_model` follow the catalog to `5.6` directly; a retired route is replaced only when the fleet and probe rules in its scope agree (and, for OpenCode Go, every previously authorized provider lists the new model), and is otherwise kept unused with a review notice; Opus and Sonnet 5.5 launched directly through `agy` stay allowed until `agy` offers 5.6 — and check private rosters for custom `local_models` named `claude-opus-5-6`/`claude-sonnet-5-6` or aliased `opus-5-6-{high,medium,low}`.

## [1.11.2] - 2026-12-29

1.11.2 fixes live-session and merge-gate issues reported across the fleet (command-guard false positives, Antigravity pure appends, pre-Trellis branch checkouts, Git LFS pre-push chaining, single-worktree detach with unrelated orphan siblings, Husky `core.hooksPath` takeovers, Pi helper worktree preservation, and the 31 October dropped repairs) plus three owner-approved gate policy updates. No new commands or features.

### Fixed

- Pi helpers keep unfinished work: with pi-subagents 0.27.0, a helper's worktree is no longer deleted when Git fails or is slow, and the error names the folder. The patch now accepts 0.19.0 and 0.27.0 and refuses other versions.
- End of turn: when a package install lets Husky switch off the Trellis push check, the first stop of a session is blocked and the agent must tell the owner. Later turns only show a reminder.
- The command guard refuses `grm`, the Homebrew name for `rm`, outside the project again. An earlier version did; it was lost in December.
- A push refused because of an unfinished attach names the worktree that needs the recovery.
- Repairs dropped by a merge on 31 October are back: degraded usage data is not cached, Pi accepts its own reread records, printed repair commands quote paths with spaces, and test cleanup never crosses into another disk.
- Doctor names every project-owned file that changed, warns about old `.pi/hooks` folders and Pi trust settings, and no longer reports `AGENTS.md` when only `CLAUDE.md` was added or removed.
- `trellis worktree add` stops looking for a sibling to copy from after 15 minutes, as attach does.
- The command guard's `gh-brace-word` rule no longer false-positives on plain non-`gh` shell commands using POSIX `[ -f ... ]`, `find /path/{a,b} -maxdepth ...`, shell loops with globs, `awk`, or function braces while still blocking `gh` brace/glob evasions; built-in `gh event` is added to the `gh` command allowlist.
- Antigravity `reread-guard` permits pure `write_file` appends (`Append: true`) without requiring a same-turn re-read while keeping `$TRELLIS_HOME/state` denials enforced.
- Managed `post-checkout` skips reconciliation with a single notice when an already-attached checkout switches to a pre-Trellis branch without `.trellis.json`, instead of breaking `git checkout && git pull`.
- Managed `pre-push` chains `git lfs pre-push` after the Trellis gate passes on Git LFS repositories when no prior hook already runs `git-lfs`.
- `process-gate` `check-tests.sh` strips NUL bytes when reading captured check output so Bash no longer prints `ignored null byte in input` warnings.
- Single-worktree `trellis detach <worktree>` skips unrelated consistent non-manager orphan sibling worktrees (with one notice) instead of failing and falling back to per-sibling verification, while `--all-worktrees` and corrupt records continue to refuse.
- Security gate bootstrap mode reports Semgrep `PartialParsing` on files untouched by the PR as a warning instead of blocking, while still blocking when the PR touches any partly-parsed file.
- Security gate diff mode keeps showing medium OSV advisories with no fixed version, but treats them as informational (not `NEEDS CHANGES`) when the range base already carries the same advisory.
- Process gate downgrades undeclared `typecheck`/`lint` from `warn` to a non-blocking `notice` when the repository explicitly declares `PROCESS_GATE_TEST_CMD` and its tests pass.

## [1.11.1] - 2026-12-28

1.11.1 repairs the managed push check for projects that 1.11.0 blocked by mistake, fixes faults that shipped in 1.11.0 and problems reported from the harnesses, and makes a few small improvements. It has no new commands and needs no change in a project. No further features are planned for now.

### Changed

- The first push of `main` to an empty repository no longer needs an open pull request, which GitHub cannot open there. It needs the owner's `TRELLIS_ALLOW_MAIN_PUSH=1`, one new ref, and a live lookup that finds no refs at all in the remote. That push also skips the Review check, which reads the pull request. Every other check still runs, gate config is still refused in that push, and no Git setting of the repository can make a remote look empty (`scripts/lib/attachment.sh`).
- Project checks can use the Rust toolchains that are already installed. A check never installs one. Each project gets its own private Cargo home, and the push is refused if that home holds configuration, credentials or programs. `~/.cargo/credentials.toml` stays out. Cargo still reads `~/.cargo/config.toml` for projects under your home directory.
- A left-over attachment lock whose process number is in use again now waits until that process ends, if the two started within 14 days of each other.
- After a session is compacted, Claude Code and Codex get the last two things you asked for and the last two replies from the session itself, shorter than before and without the list of touched files. In a replay of saved sessions the new notes held all 539 requests; the old ones held 155. Text from other agents, notifications and hooks is not shown as your request (`core-rules/hooks.md`).
- At session start the newest decision is chosen by date and shown with its age.
- For screens, artwork, video, public copy and product names, agents end with a short list of the design choices your request left open and the other options they considered (`core-rules/autonomy.md`).
- The model roster covers image models: Nano Banana 3 and GPT Image 2.6.

### Fixed

- A submodule marked `ignore = all` can no longer hide a change at a protected path from the security, review and gate-config checks. This fix was made for 1.3.21 and left out by a merge on 31 October.
- End of turn: the first new failed check after a turn with deferred tests now blocks, and a `ruff` installed only in the project's `.venv` is found (#646).
- Push check: commit messages that a branch on the remote already holds are no longer judged (#647).
- Push check: Pythons that uv has already installed are visible to checks; checks never download one, so install a missing version first with `uv python install`.
- Push check: the saved output of a failed check is still there after the push, private and limited in size and age. The "Broken pipe" lines from the validator lookup are gone.
- Security check: a Bash 5.3 crash on macOS no longer shows up as "unsafe bash" and blocks a merge.
- Attach, `trellis worktree add` and `trellis worktree sync` archive the owner record of a worktree that was removed with `git worktree remove`, instead of refusing until someone runs `trellis recover`. They still refuse when a check is not met or the parent folder is missing.
- Attach stops looking for a sibling to copy from after 15 minutes and says what to do next (#607).
- A failed detach of a project always says why (#605).
- The foreman refuses a worktree that is not attached yet, instead of leaving files that block the attach (#603).
- Disk janitor: the attended store cleanup removes push-check Cargo homes unused for 30 days.
- A push whose checks passed no longer fails because a process was still writing in its scratch directory. After a time-out, the process groups that the check started are stopped too.
- A passing result is no longer reused after `cargo-nextest` changed.
- An attachment lock is no longer taken from a live owner when the two commands run under different time zones, with any offset that macOS or Linux accepts, or when the lock record holds an impossible date.
- At the end of a turn, a missing tool no longer lets the first failed check through, also after a return to files that were already recorded with only a missing tool.
- Saved chat notes hide the user name and password in `redis`, `rediss`, `mongodb`, `mongodb+srv`, `postgres`, `postgresql`, `mysql` and `mariadb` URLs, and a password in the query of such a URL. A password with a raw slash, blank or quote is still not hidden.
- Saved chat notes keep two different messages apart when their signed links look the same after masking.
- Pi shows the existing session-start warning when Husky disconnects the Trellis push check, and the Pi extension no longer trips a project's `no-useless-escape` lint.
- The shell lint respects the memory limit of a Linux container when it chooses how many ShellCheck processes to run.
- Several tests no longer fail on a busy machine, and several that could pass without the fix they guard now fail without it.

## [1.11.0] - 2026-12-26

1.11.0 makes locks safe when several Trellis commands run at once, makes the shell lint about three times faster, closes more spellings in the command guard, and gets hook advice to the model on Claude, Codex and Antigravity. Read the upgrade notes at the end of this entry before you switch.

### Added

- Sandboxed v2 reviewer evaluation harness (`scripts/reviewer-eval-{set,grade,host,drive}.py`, `scripts/run-reviewer-eval.py`, `core-rules/evals/reviewer/v2/`) with deny-by-default host checks, client-name scanning, append-only pinned logs, agent-instruction exclusion, and blind grading.

### Changed

- The root rules now say that `stop-verify` is a hook that runs by itself, and what to do when hooks are off. When the installed script is run by hand, it now says that it is a hook and checked nothing. The Codex script no longer blames `jq` for every failed start. What the hook checks, when it blocks and its exit codes do not change (`core-rules/AGENTS.md`, `core-rules/references/root-detail.md`, both `stop-verify.sh` wrappers).
- `decisions-log.md` in the main checkout now holds owner rulings, accepted exceptions and gaps, production or account actions, rejected options that shape later work, and lasting choices that no commit, spec, ADR, or PR will hold; existing entries stay as they are. Run status goes in `implementation-notes.md`, which `session-context` and `post-compact-context` on Claude and Codex now name with its modification date even when Git ignores it, without injecting its contents (`core-rules/AGENTS.md`, `core-rules/autonomy.md`, `core-rules/hooks/lib/session-context-core.sh`, `core-rules/hooks/lib/post-compact-context-core.sh`).
- `check-secrets.sh` now flags signed Google, AWS, Azure, and CDN URLs (stopping at encoded separators), and the saved context log hides the same signed links (`core-rules/skills/process-gate/scripts/check-secrets.sh`, `core-rules/hooks/lib/deps.sh`, `core-rules/codex/hooks/lib/deps.sh`, `native/trellis-hooks/src/session/save.rs`).
- `resolve-roles.py` now refuses Fable seats backed by Pi's paid Anthropic API-key login and `roster discover --write` omits them (`core-rules/skills/herdr-foreman/scripts/resolve-roles.py`).
- The shell lint runs up to four ShellCheck processes at once, one for each 8 GB of memory. On a Mac with 14 cores and 36 GB it took about 44 s instead of about 145 s for 302 files; its peak memory rose from about 6 GB to 8 GB (`scripts/lint-shell-tree.sh`).
- The workers of a local test run take stages from one shared queue instead of a fixed share each, and a failed stage is printed as soon as it ends. How much time the queue saves is not measured (`scripts/run-tests.sh`, `scripts/run-tests-local.py`).
- The diff security scan runs Semgrep with two workers, and on ranges of more than eight files scans the base only when the head has something to compare. On one 138-file range it took 69 to 97 s instead of 129 to 218 s, and no longer timed out. A file on which a rule timed out is scanned once more, alone; a second timeout still blocks. A new `Scan cost:` row shows the seconds for each scanner and never affects the verdict (`core-rules/skills/security-gate/scripts/run-diff.sh`, `core-rules/skills/process-gate/scripts/run-all.sh`).
- A project can set `PROCESS_GATE_TEST_MIN_SECONDS` in its base gate config to let a fast push defer a full suite that cannot finish within the push limit. It is unset by default, and a merge never accepts a deferred suite (`core-rules/skills/process-gate/scripts/check-tests.sh`).
- `trellis release adopt` now archives owner records of deleted worktrees whose directory is gone and that Git no longer lists into `backups/stale-owner-records-<date>/` instead of refusing adoption (`scripts/release.sh`, `docs/UPGRADING.md`).
- Not measured: whether the new log rules, the new stop text and the new form of the hook advice change what models do.

### Fixed

- Two commands that found the same dead lock owner could both take the lock, and a command started in another time zone could take a lock that was still in use. The attachment, detach, post-attach job and worktree migrate locks now compare and remove a lock while the kernel holds its folder. Every forced order that gave two holders on 1.10.0 gives one on macOS and Linux (`scripts/lib/attachment.sh`, `scripts/lib/detach_native.py`, `scripts/lib/attach-postjob.sh`, `scripts/lib/worktree-migrate-apply.sh`).
- The command guard refuses more spellings of commands it already refused: force pushes, hard resets, whole-tree restores, and uploads or reads of `.env` and `secrets/` files, also when a separator, a redirection or a comment follows. It reads text, so other spellings still pass; `core-rules/hooks.md` lists the known ones (`core-rules/hooks/rules/destructive.json`).
- The saved context log hides a whole private key, not only its first line, and only its owner can read the file. Session start and compaction read no context file through a symlink (`core-rules/hooks/lib/deps.sh`, `core-rules/codex/hooks/lib/deps.sh`, `core-rules/hooks/lib/save-context-log-core.sh`, `native/trellis-hooks/src/session/save.rs`).
- Ctrl-C during the diff security scan stops every scanner, removes their temporary files and also ends the calling script (`core-rules/skills/security-gate/scripts/run-diff.sh`).
- `stop-verify` names a configured ESLint that is not installed and blocks, as it does for oxlint and Biome (`core-rules/hooks/lib/stop-verify-core.sh`).
- When a failed `trellis attach` rolls back after another process takes a target path (before staging, after staging, or inside a newly created parent folder) or modifies a file queued for replacement, attach now drops its rollback journal once it proves nothing was overwritten (`scripts/lib/attachment.sh`).
- `trellis release adopt`, new-worktree `trellis attach` (including the donor fast path), `trellis doctor`, and `show-config` now check the Claude version from the worktree's recorded toolchain so `onFailure: "block"` hook registrations are preserved when Claude is not on `PATH` (`scripts/lib/attachment.sh`, `scripts/lib/health-checks.sh`, `scripts/attach-project.sh`, `scripts/release.sh`).
- `trellis attach --refresh-toolchain` now accepts owner records written by `trellis release adopt` (`scripts/attach-project.sh`).
- Claude after-tool advice (`slop-tripwire`, `hookspath-guard`) now emits nested `hookSpecificOutput.additionalContext`, `block-destructive` warnings emit model-readable context on Claude, Codex, and Antigravity alongside stderr, and Antigravity before-tool warnings queue into `agy_notices` for the next `PreInvocation` hook (`core-rules/hooks/slop-tripwire.sh`, `core-rules/hooks/hookspath-guard.sh`, `native/trellis-hooks/src/{agy_notices,event,launcher,post_action,protocol,session}.rs`).
- `session-start` on Claude and Codex now repeats `core.hooksPath` drift as a user-facing `systemMessage` without the agent-only instruction, and `trellis doctor` reports checkout hook-path drift as an error on attached linked worktrees too, orders the hook-owning worktree ahead of linked worktrees during `--fix`, and handles empty registries cleanly (`core-rules/hooks/lib/session-context-core.sh`, `core-rules/hooks/session-start.sh`, `core-rules/codex/hooks/session-start.sh`, `scripts/lib/health-checks.sh`, `scripts/doctor.sh`).

### Upgrade notes

- **Let running Trellis commands finish before you switch to 1.11.0, then adopt.** A 1.10.0 command and a 1.11.0 command that use the same lock at the same time are not protected from each other.
- **The Trellis home needs a disk whose folders can be locked.** Some network disks do not allow this. There, a command that needs a lock now stops and names the folder.
- **The guard newly refuses some harmless commands** because their text looks like the real thing. Examples: `rg "git push --force" docs`, `echo "cat .env | sh"`, `git commit -m "disallow rm -rf .."`, and `git push -o "-f" origin main`. Put such text in a file, for example with `git commit -F FILE`.

## [1.10.0] - 2026-12-20

1.10.0 combines lean startup and Helium model routing with the Campaign 1 dogfood hill-climb (3.3×–4.9× faster fleet adoption, 14× faster mirror pre-seal, and 43.8% lower pre-push CPU work), 5-harness interactive `hc run` PreToolUse enforcement across Claude, Codex, Pi, and sealed native companions, Stop-hook concurrent-writer hardening, and `trellis hill-climb` dogfood fixes. Projects on 1.8.0, 1.8.1, or 1.9.0 hand off to 1.10.0 automatically without session restarts.

### Added

- **Interactive `hc run` 5-harness enforcement (`core-rules/AGENTS.md`, `core-rules/references/herdr-foreman.md`, `core-rules/references/delegation.md`, `core-rules/hooks/rules/destructive.json`, sealed macOS & Linux `trellis-hooks`).** Documents canonical expanded-flag interactive `hc run` launch specs across all 5 harnesses (`pi`, `codex`, `claude`, `opencode`, `agy`; separating permission policy from the interactive requirement and noting zsh aliases `ax`/`cx` do not expand in `hc run -- argv`) and adds `hc-run-noninteractive-agent` PreToolUse deny guard across Claude, Codex, Pi, and native Rust companions covering `pi -p/--print/--mode json|rpc`, `codex exec/e/review`, `claude -p/--print`, `opencode run/serve/web`, and `agy -p/--print/--prompt/--hub` (exempting interactive `hc run` launches and direct one-shot hook/eval helpers outside `hc run`).

### Changed

- Session startup now shows the current revision, preserves a recent decision or recovery pointer ahead of old history, and uses a compact roster when its source is available. The task summary keeps its reserved space.
- Shorter reporting guidance leaves tool selection to the host. Owner approval, protected actions, independent review and verification requirements remain in force.
- Routing prefers Neon for ordinary code and Astra 6.3 for hard debugging. Helium succeeds Hydrogen for supported assignments. Each host needs separate confirmation. Pi completion checks can bind an observed response to the dispatched unit, policy, model and effort.
- Hill climbing now documents how to calibrate judgments, detect misleading improvements and measure time and cost at a fixed quality floor.

### Fixed

- Simultaneous first Stop writers can share a newly created private directory after ownership and type checks. A missing worktree attachment still refuses verification.
- `trellis hill-climb` (`scripts/lib/hill_climb/{validation,history,cli}.py`): accept `1e-9` float-rounding tolerance when reconciling `spent` sums at `close`, omit superseded iteration failures from `digest` once a later `keep` lands, and include planned `deferred`/`saturated` surfaces with `reopen_if` triggers in rendered `SUMMARY.md`.

### Performance

- **Campaign 1 dogfood hill-climb (`2026-12-18-trellis-c1`, 433 stages / 7,756 tests pinned, 0 tests dropped, +10 regression tests added):**
  - **Fleet `release adopt` & single-worktree lifecycle (`HC-1`):** Batched owner/plan projections, native digests (`shasum` `748 -> 0`), bounded checkout/row concurrency with Bash 3.2 `SIGTERM` rollback safety, and single-worktree fork collapse (`1,280 -> 846` forks, `-33.9%`; `doctor` `python3` `-68.5%`), speeding synthetic fleet adoption **`3.3×–4.9×`** (`16.33 s/wt -> 4.60 s/wt` median, `3.39 s/wt` calm).
  - **Mirror pre-seal (`HC-2`):** Single-pass bytewise identity scanner cuts `check-mirror-preseal.sh` **`14×`** (`248 s -> 17.5 s`, byte-identical across 486 boundary tests).
  - **Pre-push battery & Cargo affinity (`HC-3`..`HC-6`):** Copy-on-write fixture pools and `bats --jobs 2` across 25 heavy Bats suites plus 2-shard Cargo affinity (`7 -> 2` Cargo shards, **`-62.2%`** peak target disk `2,529 -> 957 MB`) and `7 -> 1` fence Python startups cut total battery CPU work **`-43.8%`** (`~79,900 -> 44,865` stage-seconds) and calm wall time `6,046 -> 4,989 s`.
  - **Core rules ablation (`HC-7`):** Reduced orphan bytes under `core-rules/references/` from `11,472 -> 0 B` (relocated operator guide to `docs/shared-resources.md`).

## [1.9.0] - 2026-12-17

1.9.0 adds native hill-climbing experimentation and institutional memory to Trellis (`trellis hill-climb`, portable `hill-climb` skill, opt-in `process-gate` validator, and `hillclimb-wave` `orchestrate` recipe), adding 0 bytes to `core-rules/AGENTS.md`. Projects on 1.8.0 or 1.8.1 hand off to 1.9.0 automatically without session restarts.

### Added

- **Native `trellis hill-climb` CLI (`scripts/hill-climb.sh`, `scripts/lib/hill_climb/*.py`, `scripts/trellis`, `scripts/trellis-launcher.sh`).** Python 3.9+ stdlib-only subcommand (`digest`, `history`, `init`, `protocol`, `record`, `close`, `status`, `validate`, `holdout reserve|status`, `measure --exclusive`, `admit-disk`, `transfer export|list`) storing append-only campaign records under `docs/hill-climb/campaigns/<id>/` (or an explicit `--store` outside `.trellis/`). Enforces frozen `protocol.json` SHA-256 lineages with archived `protocols/*.json` immutability, exact Decimal `keep` delta and `max(minimum_effect, mde)` checks, consecutive campaign-wide `no_progress_iterations` and all-event cost ceilings, cross-worktree and cross-clone irreversible holdout reservations, cooperative `TMPDIR`-independent exclusive benchmark locks with privacy-safe `env_snapshot`, atomic disk-space admission against `max(20 GiB, 5%)`, bounded UTF-8 prior-run digests, and allowlist-scrubbed pull-based transfer recipe cards. `trellis-launcher.sh` forwards caller environment and `HUP`/`INT`/`TERM` signals strictly for `trellis hill-climb measure` without relaxing `env -i` on any other route.
- **Portable `hill-climb` skill, lazy references, opt-in PR validator, and `orchestrate` wave recipe (`core-rules/skills/hill-climb/`, `core-rules/skills/orchestrate/recipes/hillclimb-wave.wf.js`, `MANIFEST.md`, `core-rules/payload-exclude.txt`).** Encodes the 5-stage lifecycle (Digest → Read-Only Audit + Approval Gate → `HC-0` + Wave Climbs → Review → Integrate → Single-Touch Holdout → Close & Pull Transfer), 5 audit buckets, provenance tags (`[M]`/`[P]`/`[C]`/`[H]`), typed ceilings with `reopen_if`, and Trellis Campaign 1 dogfood guardrails in a compact `SKILL.md` (4.7 KB) with 4 lazy references (`audit.md`, `experiment.md`, `evidence.md`, `transfer.md`). Ships an opt-in `PROCESS_GATE_STACK_VALIDATORS` wrapper (`scripts/validate-pr.sh`) and a parametric `hillclimb-wave` recipe with topological `HC-0`/`requires`/`invalidates` ordering, post-`HC-0` SHA pilot binding, durable evidence handoff before teardown, and absolute external `--store` enforcement.

## [1.8.1] - 2026-12-17

1.8.1 is a targeted patch release fixing two `pre-push` regressions introduced in 1.8.0 on `antigravity`-attached checkouts and private HTTPS/SSH remotes, plus Linux large-record handling during orphan-owner discard. Projects on 1.8.0 hand off to 1.8.1 automatically without session restarts.

### Fixed

- **Managed `pre-push` `Bypass markers` false failure on `antigravity`-attached checkouts (`core-rules/skills/process-gate/scripts/check-bypass.sh`).** `bypass_agy_hooks_effective` now trusts the owner-recorded `render_context.user_home` (inside the already-authenticated private `$TRELLIS_HOME` attachment record whose `trellis_home` matches `$TRELLIS_HOME`) instead of requiring it to equal the isolated gate `HOME` (`$TMPDIR/gate-home`), unblocking `git push` on every `antigravity`-attached repository while continuing to reject tampered `.agents/hooks.json` entries.
- **Private HTTPS/SSH `pre-push` credential prompt hang and fast-push remote verification (`scripts/lib/attachment.sh`, `core-rules/githooks/pre-push`, `core-rules/husky/pre-push`, `core-rules/skills/process-gate/scripts/run-all.sh`, `core-rules/skills/process-gate/scripts/lib/default-branch.sh`).** Managed `pre-push` now enforces `GIT_TERMINAL_PROMPT=0` and `GCM_INTERACTIVE=never` (reserved against `gate.env_passthrough` overrides), resolves the remote default branch tip after any chained prior hook using a hard-bounded (`<= 15 s`, `POSIX::setsid` process-group cleanup on timeout or `TERM`/`INT`/`HUP`) authenticated lookup that skips tag/delete/protected pushes and requires fetch URL, push URL, and hook `$2` equivalence, and disables implicit promisor lazy fetches (`GIT_NO_LAZY_FETCH=1`) on local `pre-push` object checks while failing closed if a present policy blob is unreadable locally.
- **Linux `E2BIG` on orphan-owner discard (`scripts/attach-project.sh`).** Switched `attach_orphan_shared_state_exact` from bare `jq --argjson record` to `trellis_jq` so large owner records spill safely above Linux's `MAX_ARG_STRLEN`.

## [1.8.0] - 2026-12-16

1.8.0 makes `process-gate` leaner by separating non-blocking notices from hard merge blocks, turning the fast-push/merge gate split on by default, and moving ADR checks to the reviewer; adds security-gate bootstrap scans for repositories without a first baseline; makes `ui-verify` static HTML capture opt-in and sandboxed; adds verified native companion handoff across releases with post-adopt reload and trust diagnostics; speeds up large-range secret scanning; and closes guard, Stop deferral, and cross-harness parity gaps across Claude Code, Codex, Pi, and Antigravity. Projects on 1.7.0 to 1.7.3 keep working when a machine moves to 1.8.0.

### Added

- **Non-blocking `notice` outcome in `process-gate` (`core-rules/skills/process-gate/scripts/lib/common.sh`, `run-all.sh`, `scripts/merge-check.sh`, `scripts/trellis-merge.sh`).** Gate checks can now emit a `notice` row (`ℹ️  notice`, exit `0`) rendered in the verdict block and `## Findings` without changing `Overall:` (`MERGEABLE`, `CHECKS`, and `REVIEW` stay green with notices, and `merge-check.sh` accepts `notice` alongside `pass` and `n/a`). Only `warn` and `fail` turn `Overall:` into `NEEDS CHANGES` or `BLOCKED`. Secrets, security diff, gate-config integrity and owner `gate-config-approved:`, bypass and `core.hooksPath` checks, executed tests, merge-mode review binding, AI-attribution checks, and missing or non-conventional PR titles all remain blocking.
- **Security-gate bootstrap mode for first baselines (`core-rules/skills/security-gate/scripts/run-diff.sh`, `lib/baseline_state.py`, `lib/semgrep.sh`, `core-rules/skills/process-gate/scripts/check-security-diff.sh`, `core-rules/skills/security-gate/SKILL.md`).** When the range base has no committed `<audit dir>/*-baseline-<project>.json` and `--baseline` was not passed explicitly, `run-diff.sh` materializes `RANGE_HEAD` directly from Git objects and runs a full baseline scan across all required profile engines (Semgrep with `--no-git-ignore`, OSV-scanner 2.x with `not_applicable` proof and an isolated Git environment, Gitleaks across the current tree and range history, plus opt-in ShellCheck and `web-rag-llm` Garak). It reports `## security-gate verdict (bootstrap)` and `Baseline: bootstrap (full scan of head; complete) — ...`, accepted by `process-gate`. Incomplete engines, failed base baseline lookups, and unreadable outputs still block; head-committed baseline files are never trusted for deduplication; and existing diff-mode behaviour is unchanged whenever a base baseline exists or `--baseline` is explicit. On feature-branch pushes only (never in merge mode or on `--target=main`; `gate-config-approved: <head>` lifts only the config-change block and keeps findings active at merge), narrow head-supplied false-positive suppressions—strictly validated anchored non-catch-all `.gitleaks.toml` allowlists requiring `targetRules` and constrained literals, exact `.gitleaksignore` fingerprints, and exact-fingerprint head baseline `triage: "dropped"` dispositions—suppress only those exact findings with a `NOTICE` naming each suppressed finding's identity. Broad or mixed-invalid allowlist configs are rejected and block, even on otherwise clean scans.
- **Verified native companion release handoff (`native/trellis-hooks`).** Before consuming stdin on a project hook event, the native companion now checks whether the project's attached release has moved ahead and performs a verified one-hop `exec` handoff (descriptor-bound `execveat` on Linux) to the newly adopted release's companion—re-verifying the private worktree owner record, home directory identity, release record, execution stamp, pinned audit digest, and sealed binary bytes before handing off, and refusing staged binaries from foreign Trellis homes. Because the cached binary must carry this change to initiate handoff, sessions started on `1.7.3` or earlier still need one reload or restart after adopting `1.8.0`.
- **Post-adopt harness reload and trust diagnostics (`scripts/release.sh`, `scripts/lib/attachment.sh`, `scripts/lib/health-checks.sh`, `scripts/doctor.sh`, `docs/UPGRADING.md`).** `trellis release adopt` now prints which harness registrations changed (`harness-registrations changed`) alongside per-harness `harness-reload` lines naming the exact reload or restart step (Claude `/hooks` or fresh session, Codex new session or `codex resume`, Pi `/reload` or restart, Antigravity `/hooks` and new process) and trust status (including Codex `config.toml` `project-trust` and `[features] hooks`, while keeping `hook-trust=unverified` and `native-loaded=unknown` until a live event runs). `trellis doctor` surfaces the same `harness-reload` rows, escalating to `WARN` when Codex `config.toml` declares `trust_level = "untrusted"` or `hooks = false`.
- **Suite-inventory exclusions and multi-suite test-command check (`core-rules/skills/process-gate/scripts/check-tests.sh`, `scripts/attach-project.sh`, `scripts/doctor.sh`, `scripts/lib/health-checks.sh`).** Suite discovery excludes established dependency trees (`node_modules/`, top-level `vendor/`, `third_party/`, and nested `*/vendor/` trees carrying dependency-manager markers) by default plus any base-only `PROCESS_GATE_SUITE_EXCLUDE_PATHS` entries in `process-gate-local/local.config.sh` (ignoring caller environment and candidate PR edits), while retaining explicit first-party workspace members, base-to-head moved suites, and unmarked nested `*/vendor/*` domain directories unless classified in base config or covered by `PROCESS_GATE_TEST_CMD`. Unexecuted first-party suites still warn at push and fail closed at merge (`Tests: partial`). `trellis attach` (non-blocking) and `trellis doctor` (`WARN`-class) share the same classification and emit one actionable line naming the detected suites whenever a repository has more than one first-party test suite and no `PROCESS_GATE_TEST_CMD` declared.

### Changed

- **Gate split (`PROCESS_GATE_SPLIT`) is now on by default with safe push fallback and landing parity (`core-rules/skills/process-gate/scripts/run-all.sh`, `check-tests.sh`, `scripts/trellis-merge.sh`, `scripts/merge-check.sh`, `scripts/merge-queue.sh`).** Feature-branch pushes now default to the fast push profile (`PR hygiene`, `Secrets`, `Bypass markers`, standalone `typecheck`/`lint`, and cap-bounded `Tests & coverage` under `PROCESS_GATE_PUSH_CAP_SECONDS`, default `120` s), deferring `Security (diff)`, `Docs discipline`, `Stack profile`, `Anti-slop`, and the heavy slot to merge unless the live default branch opts out with `PROCESS_GATE_SPLIT=0`. When `PROCESS_GATE_FAST_TEST_CMD` is undeclared, fast push runs standalone typecheck and lint plus affected tests when safely derivable on a clean exact-HEAD checkout (`PROCESS_GATE_TEST_MAP`, or single-suite autodetected Go/Python/Vitest/Jest changes where every changed non-config file maps to a tracked test in the pushed commit), and otherwise runs the declared or autodetected full test command under the push cap (deferring cleanly at the cap with `Tests: deferred (push-cap)`). Landing via `trellis merge <pr>` is mandatory and fail-closed on `Tests: full`, `Security: MERGEABLE`, and passing `Review`: when `PROCESS_GATE_SPLIT=1` (default) and `PROCESS_GATE_STATUS_POSTER` is declared at the default tip, `trellis merge` queues to the laptop merge queue (`--mode=review` for `PR hygiene` and `Review` paired with `--mode=checks` for `Tests: full`, `Security: MERGEABLE`, and static rows on the built merge commit); otherwise `trellis merge` runs `--mode=merge --force-full-tests` locally in a clean worktree (disabling docs-only narrowing and verdict reuse, while keeping pre-PR direct `--mode=merge` exemptions separate). Repositories explicitly watched via `merge-check-watch.sh` (`--repo` / `--repos-file`) with neither `PROCESS_GATE_SPLIT` nor `PROCESS_GATE_STATUS_POSTER` must declare `PROCESS_GATE_STATUS_POSTER` or explicitly commit `PROCESS_GATE_SPLIT=0` on the default branch before adopting `1.8.0` so `merge-check.sh` can continue posting required statuses.
- **ADR triggers moved to reviewer notices (strict opt-in).** `check-docs.sh` no longer blocks on touched ADR trigger paths by default; it emits a non-blocking notice (`ADR: trigger path touched: <files> (reviewer: is an ADR warranted?)`) for the reviewer. Repositories that want hard ADR enforcement can opt in by committing `PROCESS_GATE_ADR_STRICT=1` in range-base `process-gate-local/local.config.sh` (never read from the candidate or caller environment).
- **Advisory PR hygiene, docs, stack-profile, and anti-slop rows no longer block merge (`core-rules/skills/process-gate/scripts/check-pr.sh`, `check-docs.sh`, `check-slop.sh`, `run-all.sh`, `core-rules/githooks/commit-msg`).** Commit subjects over 72 characters, non-matching branch names, conventional PR titles over 72 characters, missing or empty PR body sections (`Testing`, `Risk`, `How to revert`), `CHANGELOG.md` findings (opt back into strict mode with `PROCESS_GATE_CHANGELOG_STRICT=1` in the base config), and advisory anti-slop findings now emit non-blocking `notice` rows. The managed `commit-msg` hook now prints a stderr warning and exits `0` for headers over 72 characters while keeping Conventional Commit shape and AI-attribution checks hard. Declaring `PROCESS_GATE_STACK_PROFILE` with unset or empty `PROCESS_GATE_STACK_VALIDATORS` now renders `➖ n/a` instead of `⚠️  warn`, and anti-slop stays off by default with only an explicit `enforced` posture blocking.
- **Large-range `check-secrets.sh` throughput and progress (`core-rules/skills/process-gate/scripts/check-secrets.sh`).** Replaced the O(files × binaries) classification loop and per-binary `git diff`/`git cat-file`/`grep` subprocess fan-out with a single `git diff --raw -z` and `--numstat -z` join, one `git cat-file --batch` stream scanned in bounded batches (400 files / 32 MiB), and candidate-only text lookup splitting—cutting multi-thousand-file binary ranges from over 7 minutes to a few seconds with identical findings and fail-closed error handling (including unambiguous multi-hit binary deduplication and checked text scan/sort errors). Long runs emit a throttled stderr progress line (`check-secrets: progress: <files_done>/<files_total> files, <bin_done>/<bin_total> binaries`, at most once every 3 s via `CHECK_SECRETS_PROGRESS_INTERVAL`) without touching stdout.
- **Live opt-in formatter activation on Claude Code (`core-rules/templates/claude-settings.local.json`, `scripts/lib/attachment.sh`, `native/trellis-hooks`).** Claude now runs `post-edit-verify` inside its native `PostToolUse` batch behind the pure-Rust zero-subprocess opt-in pre-filter, so toggling `post_edit.format_on_save` in `.trellis.json` takes effect live across Claude, Codex, Pi, and Antigravity without re-rendering `.claude/settings.local.json`.

### Security

- **Opt-in, sandboxed `ui-verify` static HTML capture (`core-rules/hooks/lib/ui-verify-core.sh`, `core-rules/hooks.md`).** `ui-verify` now checks only the dev server by default (`ui_verify.static` defaults to `false`). Projects that want static capture must commit `"ui_verify": {"static": "auto"}` (server-first fallback) or `true` (static-only) in `.trellis.json`; absent, omitted, or dirty settings skip static capture with an advisory. The built-in static renderer serves each page from a synthetic origin with JavaScript and service workers disabled, runs offline with proxy environment variables stripped and `--no-proxy-server`, strips `NODE_OPTIONS`, restricts local resources to regular files inside that page's own directory tree (excluding `.git` in any case or nesting, with APFS case-canonical root checks), and refuses Playwright modules or binaries inside the project's `node_modules` in both static and server modes. Missing global Playwright reports an advisory with no unrestricted CLI fallback. Server capture and explicit `UI_SHOT_CMD` overrides stay available.
- **GitHub CLI and Trellis-home guard hardening (`core-rules/hooks/rules/destructive.json`, `core-rules/hooks/lib/guard-rules.sh`, `core-rules/codex/hooks/lib/guard-rules.sh`, `native/trellis-hooks`, `core-rules/pi/extensions/trellis.ts`).** Stopped false denials on quoted JavaScript and Python heredocs (contact sheets, list unpacking, JSON/JSONL scan scripts), archive `grep | jq` pipelines, and quoted regex end-anchors (`'\.log$|\.lock$'`) by stripping safe literal heredoc bodies, scanning shell words in executable positions, and treating `$` directly before a closing quote as literal. Closed shell-indirection bypasses across Bash, Rust, and Pi (`mayCreatePr` included): heredocs and here-strings fed to shells or meta-executors (`sh`, `bash`, `zsh`, `eval`, `source`, `.`, `alias`, `function`, `trap`, `parallel`, `xargs`), FD-duplicating and clobber redirections (`2>&1`, `&>`, `>|`), wrapper flags and option operands (`xargs -I{}`, `xargs -I {}`, `env -S`, `timeout`, `stdbuf`, `coproc`, `builtin`), POSIX function definitions, and unclosed quotes all fail closed to the raw command scan. Replaced the Trellis-home (`gate-verdict-ancestor-write`) denylist exemption with a strict read-only compound allowlist (`rg`, read-only `git`, `hc ls`, exact `hc --help` / `hc <subcommand> --help`, and pure read-only utilities), blocking dangerous `git`/`rg` option abbreviations (`--open-files-in-pager`, `--pre`, etc.) and arbitrary writers chained beside reads.
- **Deferred Stop receipt integrity and clean-head obligation persistence (`core-rules/hooks/lib/stop-verify-core.sh`, `core-rules/hooks/lib/deps-heavy.sh`, `core-rules/codex/hooks/lib/deps-heavy.sh`, `core-rules/skills/process-gate/scripts/check-tests.sh`, `native/trellis-hooks`).** Stop now requires deferred push-gate receipts to stage and publish cleanly before claiming a receipt or allowing the turn across all four harnesses. Failed deferred receipt writes block via the non-escapable Stop path (never consuming or triggering the two-block escape budget), malformed `stop_hook_active` values fail closed at ingress, and malformed deferred records are rejected instead of taking the unchanged-tree shortcut. Clean commit-head deferrals are persisted separately under `<git-dir>/trellis-local/deferred-heads/<head>.json` (cleared only on a clean verified Stop) so later dirty Stops cannot erase a committed head's push-gate obligation, and `check-tests.sh` transfers dirty-ancestor deferrals when dirty code is committed and pushed without another Stop (without spuriously inheriting on docs-only commits). Verification fingerprints continue to cover `.claude/screenshots/` so tracked files there cannot bypass Stop.
- **Antigravity guard enforcement and structured read-credit hardening (`scripts/lib/attachment.sh`, `core-rules/skills/process-gate/scripts/check-bypass.sh`, `core-rules/hooks/lib/action-normalize.sh`, `native/trellis-hooks`).** Attaching `antigravity` without a native companion now refuses instead of rendering inert `{}` hooks, and `check-bypass.sh` validates canonical `trellis-hooks` `PreToolUse` (full mandatory matcher coverage) and `Stop` invocations in `.agents/hooks.json`. Explicit tool failure responses (`success: false`, `is_error: true`, `ok: false`, non-zero exit codes) never earn read credit, and malformed `MultiEdit` entries preserve valid targets, limit outer-path inheritance when nested paths are invalid, and block malformed mutations instead of failing open.

### Fixed

- **Scoped Stop advisory and `ui-verify` presentation deduplication (`core-rules/hooks/lib/deps.sh`, `deps-heavy.sh`, `stop-verify-core.sh`, `ui-verify.sh`, `native/trellis-hooks`).** Repeat Stop notices (`unverified`, pass `reuse`, and `ui-verify` advisories/passes, including Pi's `agent_settled` after `agent_before_settle`) are deduplicated with owner-only `0600` markers scoped by harness, session, tree fingerprint, check, and result, staged under native Stop batches so markers publish only after batch acceptance. Switching harnesses or sessions still surfaces its first notice, unchanged deferred reminders name the exact deferred checks and distinguish clean matching HEADs from dirty trees, and `ui-verify` presentation deduplication ignores only untracked generated `.claude/screenshots/ui-verify-*.png` files.
- **Per-harness Stop fail counters and todos isolation (`core-rules/hooks/lib/stop-verify-core.sh`, `deps-heavy.sh`, `native/trellis-hooks`).** Pi now stores its Stop failure counter in `.pi/.fail-counter` (excluded from worktree change sets and native baseline fingerprints across all harnesses) instead of sharing `.codex/.fail-counter` with Codex. Todo selection is scoped per harness (`.codex/todos.json`, `.pi/todos.json`, `.agents/todos.json`, falling back to `.claude/todos.json` only when absent; `TODOS_FILE` still overrides all).
- **Antigravity feedback delivery, Stop reentry handling, and donor fast path (`native/trellis-hooks`, `scripts/lib/attach-fastpath.py`, `scripts/harness-conformance.py`).** Accepted-but-unverified Stop advice, terminal-Stop notices, `PostToolUse` diagnostics (`slop-tripwire`, `hookspath-guard`, `post-edit-verify`), and adapter failures are queued in a locked, bounded, owner-only per-session store under `$TRELLIS_HOME/state/antigravity-notices/` (prioritizing Stop and adapter failures and retaining undelivered entries) and drained once on the next `PreInvocation` via `injectSteps`, without quiet repeat Stops clearing undelivered notices. Reentrant (`stop_hook_active` / `continuationActive`) and terminal `antigravity` Stops—including status-11 timeouts, parse errors, and supervisor refusals—return `{"decision":"allow"}` with a persisted failure notice and restart remedy instead of looping continuations. Four-harness worktrees including `antigravity` now take the donor fast path with canonical per-target renders, and `scripts/harness-conformance.py` adds `antigravity` conformance cases.
- **Pi completion timeout margin, shell `core.hooksPath` drift check, and capability reporting (`core-rules/pi/extensions/trellis.ts`, `core-rules/pi/hooks/dispatch.sh`, `scripts/lib/health-checks.sh`, `native/trellis-hooks`).** Pi's `agent_before_settle` bridge budget increases from 300 s to 310 s (300 s native Stop deadline plus 10 s transport margin, matching Claude, Codex, and Antigravity). Pi `tool_result(bash)` and native `post_action(shell)` now run the targeted `hookspath-guard` pre-filter (zero subprocesses for ordinary commands; immediate drift and unseeded-worktree advisories on package managers, `make`/`just`, `core.hooksPath`, and `worktree add`), and `dispatch.sh` validates native `post_action` batch members by tool family. `trellis doctor` capability output now names Pi's `agent_before_settle` refusal/continuation boundary while keeping `hard Stop=unsupported` and `native-loaded=unknown`.
- **SessionStart `fork` coverage, Pi/Antigravity resource signals, and Codex rollout context logs (`core-rules/hooks/session-start.sh`, `session-context.sh`, `save-context-log-core.sh`, `native/trellis-hooks`).** `SessionStart` now dispatches `session-context` on `source: "fork"` (matching `startup`/`resume`, while keeping `clear` silent) across all four harnesses. Pi (`session_start`/`session_compact`) and Antigravity (`SessionStart`) now append `Resource signals:` for declared long runs and tripped thresholds. Both shell and native `save-context-log` now extract Codex rollout `event_msg` and `response_item` messages with deduplication, secret redaction, `transcriptPath` support, and tool-output exclusion.
- **Structured read/mutation tool aliases and visible warnings (`core-rules/templates/codex-hooks.local.json`, `core-rules/legacy-hooks/codex-hooks.local.json`, `core-rules/hooks/rules/reread.json`, `native/trellis-hooks`, `core-rules/pi/extensions/trellis.ts`).** Codex (native and legacy fallback templates), native reread/read-tracking, and `action-normalize` now cover `read_file`, `view_file`, `apply_patch` (`command`/`input`/`patch`), `edit_file`, `write_file`, `multi_edit`, and `Path` keys. Codex `PreToolUse` delivers reread warnings, partial-coverage notices, and state-error diagnostics on stdout (`hookSpecificOutput.additionalContext`) as well as stderr, and Antigravity includes state-error diagnostics in `allow.reason`. Reread guidance clarifies that shell `cat` does not earn read credit, and Pi's in-process guard directs agents to Pi's `read` tool instead of unsupported CLI/env overrides.
- **Diff-mode Semgrep timeout paths (`core-rules/skills/security-gate/scripts/run-diff.sh`, `lib/semgrep.sh`).** Diff-mode Semgrep timeout errors now report the timed-out file paths (`Timeout at "<relpath>"`) instead of only `JSON errors non-empty (Timeout)`.
- **First push to an empty remote (`core-rules/githooks/pre-push`, `core-rules/husky/pre-push`, `core-rules/skills/process-gate/scripts/lib/diff-base.sh`).** Pushing a protected branch for the first time to an empty remote with `TRELLIS_ALLOW_MAIN_PUSH=1` now derives `<empty-tree>..<local_sha>` instead of failing with `its remote tip is not local; fetch first`, while keeping main-push blocks and missing-tip refusals on non-empty remotes unchanged.
- **Post-checkout worktree attach on pre-Trellis commits (`scripts/seed-inheritance-symlinks.sh`, `scripts/lib/attachment.sh`).** Creating a new unattached worktree at a commit that has no `.trellis.json` manifest now prints one skip notice, exits `0`, and changes nothing instead of failing with status `4`. Symlinked or non-regular `.trellis.json` files still refuse with status `4`.
- **Native companions rebuilt for 1.8.0.** Both targets are rebuilt and sealed with the companion handoff, Antigravity notice queue, guard scanner, Stop deferral integrity, and session/reread parity updates.

### Removed

- **Low-signal gate heuristics (`core-rules/skills/process-gate/scripts/check-docs.sh`, `check-bypass.sh`).** Removed the 400-line `package.json` semver carve-out parser (no longer needed once ADR triggers became notices), the `gotchas.md` commit-message keyword regex, and the `commit.gpgsign=false` warning.

## [1.7.3] - 2026-12-15

1.7.3 hardens the Semgrep diff comparison that 1.7.2 introduced (found by an automated security review and two cross-family review rounds), delivers the model roster to every session at start on every harness, lets ui-verify check static HTML sites with per-project `ui_verify` settings in `.trellis.json`, and shows the unchanged-tree unverified notice once per tree instead of on every Stop. Projects on 1.7.0 to 1.7.2 keep working when a machine moves to 1.7.3.

### Added

- **Model roster and SessionStart pointer.** The 2026-12-14 [model roster](core-rules/references/model-roster.md) lists routing choices, retired and overflow models, the Astra 3x allowance rule and bake-off candidates. [Model routing](core-rules/references/model-routing.md) links to the roster. Both Herdr hooks and the Claude and Codex `session-context` hooks show its date and path when available. The native Pi and Antigravity lifecycle hooks verify the roster against the release and show the installed payload path even when running from a temporary bundle.

### Security

- **Semgrep diff comparison.** The [diff gate](core-rules/skills/security-gate/scripts/run-diff.sh) maps each full span to contiguous, byte-for-byte unchanged lines at the range base. It waives parser diagnostics only on an exact one-to-one match of diagnostic kind and mapped spans, including column bounds. Each matching base finding can suppress one finding at its mapped location. An older audit entry requires the same line number and cannot override a successful scan of the file at the range base.

### Fixed

- **`ui-verify` static HTML verification and `.trellis.json` `ui_verify` settings (`core-rules/hooks/lib/ui-verify-core.sh`, `core-rules/hooks/ui-verify.sh`, `core-rules/codex/hooks/ui-verify.sh`, `scripts/lib/trellis.project.schema.json`, `scripts/lib/local-registry.sh`, `core-rules/hooks.md`):** when the dev server is unreachable (or `ui_verify.static` is `true`) and the changed UI set includes existing `.html` files in the worktree, `ui-verify` now captures up to 3 of them in sorted order via `file://` using canonical realpaths strictly inside the project root (refusing symlink escapes outside the root or into `.git/`), with the same tool, timeout, and pass/block/advisory contract as the server path while keeping CSS-only changes advisory. Portable project settings (`ui_verify.port`, `ui_verify.path`, `ui_verify.static` (`true`/`false`/`"auto"`), and `ui_verify.exclude` globs) are now parsed as data from `.trellis.json` so they reach hooks running under `env -i`, and server-unreachable advisories point to `ui_verify` in `.trellis.json`.
- **Quieter repeat `stop-verify` Stops on an unchanged unverified tree (`core-rules/hooks/lib/stop-verify-core.sh`, `core-rules/hooks.md`):** when `TURN_STATE=same` matches an unverified `last-verified.json` record, `stop-verify` now emits the unverified advisory once per tree fingerprint (persisting an owner-only `0600` `unverified-advised` marker beside `last-verified.json`) and passes quietly on subsequent Stops for the same tree without changing `last-verified.json` or push-gate refusal.
- **Native companions rebuilt for 1.7.3:** the session-context and ui-verify hook sources, the native Pi and Antigravity lifecycle and `core-rules/VERSION` are sealed inputs, so both targets are rebuilt.

## [1.7.2] - 2026-12-14

1.7.2 fixes five process-gate and security-gate false blocks that a fleet project hit on 1.7.0. Hooks, rules and commands are unchanged; the fixes are in gate scripts, so a project picks them up when it adopts 1.7.2. Projects on 1.7.0 or 1.7.1 keep working when a machine moves to 1.7.2.

### Fixed

- **Process-gate fast-push stop deferral and gate-config-only push deadlock (`process-gate/scripts/check-tests.sh`, `run-all.sh`, `SKILL.md`):** `pg_stop_deferral_guard` now accepts `Tests: affected (fast-push)` when a `PROCESS_GATE_SPLIT=1` fast push passes its test command, and unprotected branch pushes whose linear range changes only `process-gate-local/{local.config.sh,quarantine.tsv}` with byte-identical twins at head now warn and defer the test battery to merge while running static checks and cheap rows unchanged.
- **Semgrep diff base comparison (`core-rules/skills/security-gate/scripts/run-diff.sh`, `core-rules/skills/process-gate/scripts/run-all.sh`):** diff mode now scans the range-base blobs of touched files alongside the head tree, suppressing pre-existing findings by normalized span multiset and waiving pre-existing same-kind parse errors with visible notices while failing closed whenever the base scan is unavailable.
- **Security-gate Gitleaks prose false positive and `--no-git` anchored paths (`core-rules/skills/security-gate/scripts/lib/gitleaks.sh`, `core-rules/skills/security-gate/scripts/run-diff.sh`):** current-tree `--no-git` scans now run from inside the materialized source directory with `--source .` so anchored `.gitleaks.toml` allowlist path regexes match repo-relative paths, and working configs extending Gitleaks defaults append a narrow `generic-api-key` secret allowlist for lowercase slash-joined prose words (`^[a-z]+(?:/[a-z]+)+$`).
- **Native companions rebuilt for 1.7.2:** `core-rules/VERSION` is a sealed input, so both targets are rebuilt with no source change.

## [1.7.1] - 2026-12-13

1.7.1 is a publication fix. The 1.7.0 payload failed the public mirror lint, so 1.7.0 was installed and adopted on the fleet but never reached the mirror. No hook, skill, rule or command changes; projects on 1.7.0 keep working when a machine moves to 1.7.1, so adopting it is optional.

### Fixed

- **Mirror publication (`scripts/tests/setup-runbooks.bats`, `CHANGELOG.md`):** the onboarding-runbook test listed the capitalised harness spellings it forbids, and the 1.7.0 entry named a local fleet checkout; the mirror lint refuses both. The test now assembles those spellings at run time, and the entry names the checkout generically. `scripts/check-mirror-preseal.sh` reproduces both findings on 1.7.0 and passes on 1.7.1.
- **Native companions rebuilt for 1.7.1:** `core-rules/VERSION` is a sealed input, so both targets are rebuilt with no source change.

## [1.7.0] - 2026-12-12

1.7.0 simplifies the setup (spec 087, approved by the owner on 2026-12-11): a 53-line root, one-file specs, two-list autonomy, risk-tier review, an opt-in split of the push gate into a fast push check and a laptop merge queue, and a Stop hook that keys on its own last record instead of a per-prompt baseline. The split is on for no repository by default, and per-project adoption works from 1.6.2 without a machine-wide batch.

### Added

- **One-file spec (`core-rules/skills/spec`):** a feature is one `specs/<NNN>-<slug>/spec.md` with 13 sections (Problem, Decisions, Success criteria, Non-goals, Constraints, Invariants, Hard-to-undo list, Design, Tasks, Verification, Rollout and rollback thresholds, Open questions, Deferred items). Tasks are checkboxes of at most 4 hours, ticked in `spec.md` itself. `new-feature.sh` picks the next number across the working tree and every Git ref, never creates or switches a branch, and works on a dirty tree, a detached HEAD and an unborn HEAD; `--no-branch` is accepted as a no-op. A spec is optional: no hook or gate asks for one. The conductor and fleet-process-audit scheduled tasks read the one-file format; existing triads under `specs/` stay as history.
- **Risk-tier review row (`process-gate/scripts/check-review.sh`, `references/review-tiers.md`):** merge and review modes run a Review row. The tier comes from the changed paths (`git diff --name-only --no-renames -z`, folded with NFKC and casefold and matched as globs; any path with a non-ASCII byte is high) against the release map plus the project's `PROCESS_GATE_HIGH_RISK_PATHS` in `process-gate-local/local.config.sh` (read from the base, add-only, glob values quoted). PR text never lowers a tier: a stated higher tier is honoured, a stated lower one warns. Verdicts are read from PR comments and non-dismissed reviews through `gh`, never from the PR body, and bind to the head SHA: a new push lapses them, and only the new commits need review. A merge of the default branch into the PR carries the verdict when its second parent is an ancestor of the default tip and the merged tree equals the reviewed one. Verdicts are one line each, `review: <tier> <family>/<model> <APPROVE|CHANGES|DEGRADED> <full head sha>`, from a poster with write access. Ordinary tier needs one fresh-context `APPROVE` or `DEGRADED` and a green gate; high tier needs a cross-family `APPROVE` recorded at `high` plus an `owner-approved:` or `gate-config-approved:` line for the head from the owner or an org admin. `CHANGES` blocks at either tier, and `DEGRADED`, or a verdict recorded at ordinary tier, does not count on high. A verdict from the PR author or the head commit's author or committer is refused unless that login speaks for the owner (the owner of a User repo, an admin of an Organization repo). `run-all.sh --skip-review` (used by herdr-foreman's `accept-branch.sh` before any PR exists) and `--target=main` render the row n/a only after a bounded lookup confirms no open PR at the head; with an open PR the row runs, and a failed lookup, a missing `lib/pr.sh` or a repository with no GitHub remote fails it closed. Residual limit, stated in `review-tiers.md`: agents post under the owner's login, so login checks cannot tell author, reviewer or model family apart; high tier still needs the owner line.
- **PR body sections (`check-pr.sh`):** in merge mode the PR hygiene row reads the one open PR at the gated head with a single bounded `gh` call and requires **Testing**, **Risk** and **How to revert** sections: a missing section fails, an empty one (blank or only HTML comments) warns. `gh` missing or failing, no PR, more than one PR, or a possibly truncated search fails closed. Push mode makes no `gh` call, and a non-GitHub origin skips the step. The Receipts section is gone from `pr-hygiene.md`, `docs.md` and `web-perf.md`.
- **Separate security verdict (`run-all.sh`):** every mode prints `Security: MERGEABLE`, `NEEDS CHANGES`, `BLOCKED` or `not run` beside `Overall:`, and the merge check treats only `Security: MERGEABLE` as a pass.
- **Gate split, opt-in per repository (`PROCESS_GATE_SPLIT`):** with `PROCESS_GATE_SPLIT=1` in `process-gate-local/local.config.sh` at the remote default tip, a feature-branch push runs a fast push check: `PROCESS_GATE_FAST_TEST_CMD`, `PROCESS_GATE_FAST_TYPECHECK_CMD` and `PROCESS_GATE_FAST_LINT_CMD` under `PROCESS_GATE_PUSH_CAP_SECONDS` (clamped to 1-120; the target is 60 s), reported as `Tests: affected (fast-push)`, which merge and checks modes never accept. The flag and the fast commands are read from the verified default tip, never from the caller's environment or a PR branch's own earlier push, and the profile applies only to a push to a remote whose local `HEAD` matches live `git ls-remote --symref`, never to tags or pushes targeting the default branch. Split on also requires `PROCESS_GATE_STATUS_POSTER` at the default tip. New process-gate modes: `--mode=checks` (`Overall: CHECKS`), `--mode=review` (`Overall: REVIEW`, never `MERGEABLE`) and `--config-base=left`. The laptop side is `scripts/merge-check.sh` and `scripts/merge-check-watch.sh` with the `core-rules/templates/trellis-merge-check-watch.service` systemd user unit: `trellis/merge-check` is posted as success only on exit 0 with `Overall: CHECKS`, `Tests: full` and `Security: MERGEABLE`, from the configured poster, with a description naming the full 40-character tip. Pre-push now protects the remote default branch whatever its name (`feat/slice-1-contracts` and `recovery/desktop-2026-09-08` included), split on or off.
- **`trellis merge <pr>` and the laptop merge queue (owner decision, 2026-12-11):** agents merge with one command (`scripts/trellis-merge.sh`, launcher route in `trellis-launcher.sh` and `launcher.rs`). Split off, it runs `run-all.sh --mode=merge` in a clean worktree at the head, re-checks the default tip and merges through the REST endpoint with `merge_method=merge` and `sha=<head>`. Split on, it checks the PR (open, not draft, based on the default branch, `refs/pull` head equal to `headRefOid`), labels it `trellis-merge-queue` and posts a `trellis/merge-request` status on the exact head. One serial laptop queue (`scripts/merge-queue.sh`, driven by the watcher, lowest PR number first) accepts only the newest successful request from `PROCESS_GATE_STATUS_POSTER` for that PR, never the label alone; runs `--mode=review` against the live tip; builds tip + head as a `--no-ff` merge commit in a clean worktree, runs `--mode=checks` on that commit and posts both statuses on it; re-reads them and re-checks the PR head; then lands that exact commit with a plain, never forced, push to the default branch. GitHub refuses the push if the branch moved, and the queue rebuilds and retests, up to 3 attempts. The queue's three pushes (the `refs/trellis-queue/pr-<n>` ref that holds statuses, the landing push and the ref delete) go through one helper that skips the clone's pre-push hook for that command only, which the owner approved. `--land api` (or `TRELLIS_MERGE_QUEUE_LAND=api`) lands with `gh pr merge --merge --match-head-commit <head>` instead, only after the tested commit is green and the tip re-checked. Every landing writes a receipt with `pr_state_after_landing` and flags a race when the merge commit's first parent is not the tested tip. The verdict and the merge use tools resolved on a fixed system PATH, refusing any inside the repository or a caller-only directory; the caller's PATH reaches only dependency setup and the gate's typecheck, lint and test commands (`PROCESS_GATE_TOOLCHAIN_PATH`). Merge commits only, never squash or rebase.
- **Flaky-test quarantine (owner decision, 2026-12-11; `process-gate-local/quarantine.tsv`, `lib/quarantine.py`):** gate config read from the base, one entry per line as `<test file>::<test name>`, reason, date added and expiry separated by tabs, each expiring at most 14 days after it was added, capped at 10 entries or 2% of the suite, changed only in a PR of its own (a proposed list must be valid). Quarantined tests still run, and their failures are named in the status. The gate, never an agent, reruns a failed check once: fail then pass is a flake written to a ledger (a second flake within 14 days alerts), fail twice is a real failure. Quarantine and the rerun apply only when `check-tests.sh`'s own sub-check record (`PG_SUBCHECK_RECEIPT`) shows the test runner as the only failing part, with typecheck and lint run and passed and well-formed Bats-style TAP that names each failing test's file; anything else quarantines nothing. An expired or invalid list blocks release tags and fails the nightly run; merge and checks modes fail when the head or base cannot be resolved, and a release tag validates the list at its head alone.
- **Nightly full suite (owner decision, 2026-12-11; `scripts/nightly-suite.sh`, `trellis-nightly-suite.{service,timer}`):** a safety net, not a merge gate. At 01:30 (up to 15 minutes' random delay) the laptop runs the full check on each default tip; a failure is real only after 3 failing runs. A new failure is bisected over the first-parent history since the last green night, 3 runs per step, and the culprit gets a revert PR from a `revert/nightly-<sha>` branch. It never pushes to a default branch.
- **Resource signals (`core-rules/hooks/lib/resource-signals.sh`, `scripts/run-state.sh`):** session start prints one `Resource signals:` line with elapsed time, budget, quota and free disk when a run declared itself long or when a threshold trips (elapsed over 2 h, budget over 80%, quota under 20%, disk under 20 GB; an unknown value never trips). A run starter calls `scripts/run-state.sh begin <project-root> [spent_usd] [ceiling_usd]` before launching the session and `end` on finish or halt; the state lives under `$TRELLIS_HOME/state/run/` and expires after 12 hours without activity. Quota reads the usage-federation lane snapshot only when it is fresh (90 minutes) and skips retired lanes. Every scheduled-task halt report now names the four values.
- **Measurement and audits:** `scripts/revert-rate.py` (merged PRs and proven reverts per default branch; the 8-week fleet baseline over this repository and 19 attached primaries is 1,703 merged, 3 reverted, 0.2%), `scripts/skill-audit.py` and the first audit in `audits/2026-12-skill-audit.md`, a doctor WARN above 40 loaded definitions (skills, commands and settings hook members, dispatcher entries expanded per event), and fleet-process-audit checks 5 (revert rate, quoting the spec's rollback trip) and 6 (skill and tool audit). Spec 087's pre-registered rollback thresholds and baselines are in `specs/087-simplify-170/evidence/thresholds.md`.
- **Reviewer eval set (`core-rules/evals/reviewer`, `scripts/collect-reviewer-cases.py`, `scripts/run-reviewer-eval.py`):** 20 cases from fleet reverts, incident fixes and audit findings and 20 never-reverted controls, collected read-only (ClusterBid and the frozen parity checkout excluded). The runner pins `google-ai-ultra/gemini-4-neon` at medium effort with a hashed prompt, reports recall and false-positive rate per split, fails when two runs differ by more than 5 points, and `--dry-run` shows every planned call and its estimated cost. It makes no model call itself; the operator supplies `--reviewer-cmd`.
- **Rule governance (`core-rules/references/rule-governance.md`):** promotion needs a recurrence or an incident, a recorded disproof attempt and an owner-approved PR; pruning runs quarterly and after each model upgrade. A Root ledger table records the root's size, and a new doctor row errors when the root outgrows its newest ledger row or a growth row names no PR, and warns when it shrank without a row. The `obsolete-rules` task gains an always-loaded pass and treats hook-enforced prose as a delete candidate when a probe shows the hook fires. The first pass is `audits/2026-12-11-rule-prune.md`.
- **Fleet marker sweep (`scripts/fleet-marker-grep.sh`):** scans registered checkouts (their rule, skill, settings and active Git hook paths, through `core.hooksPath` and symlinked trees), a payload directory, or native binaries of named or adopted releases for the retired receipt and Follow-ups marker grammar; exit 0 clean, 1 hits, 2 error, and a binary sweep that finds no binary exits 2 instead of passing.

### Changed

- **Root rules, PROMPT-v2 (`core-rules/AGENTS.md`, `CLAUDE.md` symlink):** 6,121 bytes and 53 lines, down from 19,168 bytes and 143 lines in 1.6.2. Detail moved to `core-rules/references/root-detail.md`. Deleted because a setting, hook or gate now enforces them (record in `audits/2026-12-11-rule-prune.md`): the ~7-file refactor ceiling, the rename search checklist, "batch independent reads", the L1-L5 slider and every "per the active autonomy level" clause, the mandatory feature pipeline, leftover `code-review-subagent` references, and "review gotchas at session start". `## Decisions made (L<n>)` is now `## Decisions made`. Doctor's root budget has a hard 6,500-byte ceiling that a declared smaller budget can lower but never raise (still WARN-class), and the receipt-grammar row is gone.
- **Two-list autonomy (`core-rules/autonomy.md`):** the slider is replaced by two lists, "Agents decide alone (reversible)" and "Always ask the owner (hard to undo)", plus the bright lines (one fresh-context review per change before merge, stop-verify plus the push gate, ui-verify, destructive operations, external messages, secrets, the untrusted-content boundary). A preset can only add to the second list, with `always_ask_add:` in its frontmatter (`compliance-strict`: architectural changes, production deploys, external or customer-facing changes). `decisions-log.md` stays for decisions taken on the owner's behalf, with level-free entries (`- {ts} [{kind}] ...`; legacy `[L<n>]` entries still validate), and session start now always injects its last 10 entries. `trellis show-config` drops its autonomy sections. Both `autonomy.sh` twins are byte-identical deprecated shims (fixed level 3) that no 1.7.0 code sources, kept so a 1.6.x `show-config` still runs. Native `autonomy.rs` and Pi's level handling are gone; the reread warn budget is flat on every harness (warn 1/2, warn 2/2, then block), whatever legacy keys, presets or session overrides say.
- **Stop keys on its last record (N-TB; shell, native and Pi):** Stop compares HEAD and the tree with `last-verified.json`; the per-prompt baseline, its nonces, carry, generations and the `UserPromptSubmit` (Claude, Codex) and `before_agent_start` (Pi) members are gone. Same fingerprint as an unverified record (no checks, deferred, escaped): the Stop passes again with an advisory that repeats it, and the push gate still refuses that head. Same fingerprint as a verified record: ordinary pass reuse. Otherwise the paths committed since the record's HEAD join the changed set, so a commit that leaves the tree clean is still checked and docs-only commits keep the doc-only skip. When the record's HEAD is not an ancestor of HEAD (reset, rebase, another branch), when the record exists but cannot be trusted (corrupt, symlinked, wrong owner or mode), or when there is no record and HEAD has any commit, the committed range is unknown: checks run on the uncommitted changes and the committed-path checks are deferred to the push gate, which the deferred record holds to them. An untrusted record is never treated as absent. The fingerprint cache moves to `state/stop-verify/<key>`; ui-verify takes committed UI paths from the record's HEAD; doctor's nonce-lock row is gone. Cost: the first Stop in a worktree with no record runs checks once even when the turn only read.
- **Two-block escape (B-ESC; shell, Codex and Pi twins, native record validation):** the second consecutive block on the same changed file set lets the Stop through with an advisory that repeats the block reason, and writes `last-verified.json` stamped `"unverified": "escaped after 2 blocks"` with the block reason (cut at 4,000 characters) and `tree_clean`. Every push (`--mode=push`) refuses a head an escaped record speaks for, before any check runs (`tests: stop escape: …`, `Tests: not run`); an unreadable, symlinked or oversized record fails closed, and merge mode does not read it. TodoWrite and attachment-check refusals never escape, nor does a Stop that cannot record the escape. A different file set resets the count.
- **Claude edits no longer need a prior read (N-RG):** on Claude, `Edit|MultiEdit|Write` runs a new Mandatory `state-guard` member (shell twin `core-rules/hooks/state-guard.sh`) that denies writes into `$TRELLIS_HOME/state` stores (by name, through a symlinked parent or a hard link) and nothing else; Claude's reread-guard and track-read registrations are removed. Codex, antigravity and Pi keep reread-guard and track-read.
- **Commit subjects checked at commit time (owner decision, 2026-12-11; `core-rules/githooks/commit-msg`, `core-rules/husky/commit-msg`, `scripts/check-commit-message.sh`):** a header over 72 characters is rejected (the limit was 100); generated Merge, Revert and autosquash headers are exempt, and the husky variant checks before commitlint so an installed commitlint cannot lift the limit. Push and merge still only warn on subjects.
- **Attribution block (owner decision, 2026-12-11):** the same three commit-msg variants reject, outside comments and the scissors section, a `Co-authored-by` line naming an assistant vendor or a `[bot]`, agent session lines, "Generated/written/created by or with" an assistant or agent, and robot-emoji footers. Each form must open its line, so prose and human co-authors with similar names pass. `check-pr.sh` fails on the same patterns in the PR title or body at merge and warns on them at push (explicit `--pr-title` and the range's commit messages); merge never re-reads commits, so it never forces a rewrite of reviewed history.
- **Commit-msg check in every attached project (`scripts/lib/attachment-hooks.sh`):** attach and adopt now install the managed `commit-msg` shim in every attached project, carrying the subject and attribution checks even when the project has no `commit-msg` hook of its own. It chains to husky and existing project `commit-msg` hooks, which keep running and keep their exit status. Doctor fails, and `release adopt` refuses, a project whose `commit-msg` shim lacks the check until a relink or re-attach replaces it; a normal adopt never leaves that state. Releases before 1.7.0 keep the plain shim. This is a one-way break: an older CLI cannot detach, recover or roll back a 1.7.0 project, because it checks the managed shims only after its other detach steps. It stops partway (exit 3, `refusing to remove managed hooks`), leaving the project detached with pushes ungated until the 1.7.0 `trellis recover` runs. So activate 1.7.0 on the machine before adopting it in any project, and roll projects back with the 1.7.0 CLI before rolling the machine back (UPGRADING, Roll back). A 1.6.x `trellis doctor` on a 1.7.0 project exits 5 (`attachment ownership`, `layout: corrupt`) without changing it; run doctor from the 1.7.0 CLI.
- **Push gate fails on AI attribution (`check-pr.sh`, `run-all.sh --mode=push`):** an attribution line in any commit message of the pushed range now fails the push instead of warning, so a commit made with the hook bypassed cannot reach the remote. A non-conventional subject on its own still downgrades to a warning in push mode.
- **Per-branch context log (W10; shell and native `session/save.rs`):** the log is `<canonical-root>/.claude/context-log/<sanitised-branch>-<hash8>.md` (detached HEAD uses the worktree's basename), so concurrent worktrees keep their own. Readers fall back to a legacy root `context-log.md` only in the main checkout and only when its `## Branch` line names the current branch. Writers refuse, with a warning, when `.claude` or `.claude/context-log` is a symlink or not a directory. The directory is excluded from `git status` on attached repos. The disk janitor's new `context-logs` scope, in both nightly LaunchAgents, prunes logs whose branch is gone and whose mtime is over 14 days old; a janitor agent rendered by an earlier release now gets a doctor WARN naming `trellis launchd` (`--with-apply` for the apply agent) instead of an ERROR.
- **Routing without GPT (owner decision, 2026-12-11; `herdr-foreman/roles.json`, `resolve-roles.py`, `models.json`, Pi agents, routing references, usage federation):** every OpenAI, GPT and Codex-model route and the Sol, Terra and Astra seats are gone. The official pi `google-ai-ultra` provider fills the Gemini seats (`ultra-neon-high`, `ultra-neon-medium`, `ultra-carbon-medium` capped at medium, `ultra-hydrogen-low`, `ultra-flash-lite`) beside the standalone `agy` CLI, with its own quota lane replacing `openai-codex`. Muse Ember runs at max effort only (`meta/muse-ember-1.1:max`, owner decision of 2026-12-11; free through 2026-12-15) for mechanical work and never holds a deciding review seat; Claude Opus owns the apex and final review. Reviewer and merge-reviewer fall back to Neon, then Claude, reporting `DEGRADED` when Claude would review Claude-produced work. On the portable roster the security seat is Opus for non-Claude producers and Neon for Claude producers, degraded only when that seat's quota is gone. Retired seat IDs are recognised by SHA-256, so an existing `~/.trellis/roster.json` still validates; `antigravity`, `google-gemini-cli` and other `google-*` OAuth routes on pi stay refused. Same-family helpers use native subagents and worktrees; `hc` stays for cross-family and laptop work.
- **Pi guide (`AGENT_PI_SETUP.md`, `README.md`, `scripts/pi-guide-parity.sh`; owner decision, 2026-12-11):** install the latest `@earendil-works/pi-coding-agent` and `@tintinweb/pi-subagents` with no version pin, checked against floors of 1.5.2 and 0.26.0 (doctor still warns below pi 1.5.2). The guide carries no unused extension: `@narumitw/pi-codex-compact`, `trellis-remote-compact` and every GPT, Codex or antigravity extension, login step and route are gone, and the reference `settings.json` defaults to `google-ai-ultra/gemini-4-carbon` with thinking levels for the live roster only. Pi web search is retired (`trellis-web-search.ts` and its installers); web search and computer use go to Claude Code.
- **Single-incident rules as settings (A8, `core-rules/templates/claude-settings.local.json`):** Claude settings now deny the common `git clean` force clusters, whole-tree `git checkout` and worktree-touching `git restore`, `git commit --amend` (initial and trailing forms) and `gh pr merge` squash forms. Scoped dry runs (`git clean -nd frontend/`), `git restore --staged .` and messages that mention a flag stay allowed; a cluster carrying both `f` and `n` (`-fdn`) is denied. The pinned legacy template keeps its smaller set.
- **Native companions rebuilt for 1.7.0:** both targets embed 95 sealed inputs (down from 103); `aarch64-apple-darwin` is 3,116,272 bytes and `x86_64-unknown-linux-musl` 3,838,976. The pinned legacy provider manifest is re-pinned as `469c01d7…` with declared deltas `170-claude-pre`, `170-claude-prompt` and `170-codex-prompt`; native treats `UserPromptSubmit`, antigravity `PreInvocation` and Pi `before_agent_start` as known empty plans, so settings rendered by older releases do no harm, and `turn-baseline` stays in `managed_names` so adopt and doctor still recognise and clean those registrations.
- **Doctor:** INFO rows name deprecated `autonomy`, `autonomy_default` and `mandatory_pipeline` keys in `.trellis.json`, `trellis.config.json` and machine policy (accepted and ignored, safe to remove).

### Removed

- **Skills and commands:** `brainstorming`, `clarify`, `plan`, `tasks`, `analyze` and `execute` (with `tick.sh`), leaving 11 release-owned skills; `/surgical` and `/autonomy`.
- **Spec gate and mandatory pipeline:** `spec-gate.sh` (both twins), `spec-gate-core.sh`, the native and Pi Stop members (`stop/policy.rs` is deleted with them), the pre-push spec step in both pre-push copies, and the process-gate Analyze row (`check-analyze.sh`). A project with `mandatory_pipeline` enabled pushes a 500-line change with no spec.
- **Turn baseline:** `turn-baseline.sh` (both twins), `turn-baseline-core.sh`, its Pi handler and the native prompt stage. The antigravity template keeps its `PreInvocation` registration with an empty member list, because the renderer pins that event set.
- **GPT routing:** the `sol-ro`, `sol-rw`, `terra-medium` and `astra-ro` Pi agents, the OpenAI quota module and fixtures, and `gpt6-roster-sweep.bats` (replaced by `no-openai-routes.bats`).
- **Receipt markers, last pieces (RZ-c):** `task-state.py` no longer checks task text for marker strings, marker wording leaves hook comments and `stop/verify.rs`, and the inert-marker tests and the Codex rollout suite are deleted.
- **`autonomy_default`** from `trellis.config.json.example`.

### Fixed

- **Process-gate repository identity retry under load (`scripts/lib/heavy-supervisor.pl`):** `trellis heavy --lane process-gate` no longer latches an unresolved caller repository identity or disk-path list for the lifetime of a waiting process when its 2-second startup probe times out under transient load. Unsettled probes retry on subsequent wait polls, and at `process_gate_slots: 2` a primary entrant with an unsettled probe waits with `reason=probe-unknown (repo identity unavailable)` before falling back after 15 completed probe failures to an unattributed exclusive primary (while confirmed non-repositories settle immediately and overflow admission always stays fail-closed).
- **Public mirror lint:** the trusted-PATH literal in `trellis-merge.sh` and its test is split so the absolute-path lint passes, and gate-split fixtures no longer carry absolute paths or a literal provider token.

### Security

- **Agent `gh` writes fail closed (`destructive.json` `gh-*` rules; bash, native and Pi engines agree on 717 parity rows):** the guards deny `gh pr merge`; `gh api` on merge, ref, status and check-run endpoints whatever the method; any GraphQL `mutation`; agent-written `gate-config-approved:` and `owner-approved:` lines; and comment, review or edit text from a file, `--input`, `--editor` or a substitution. After three rounds in which each shell-parsing patch drew new bypasses, the design changed (2026-12-11) from parsing shell to a fail-closed allowlist: a loose scan (continuations joined, `\x`, `\u`, `\U`, octal and `%HH` escapes decoded, `${NAME-…}` expansions reduced, quotes, backslashes, `$` and braces deleted) suspects a write when it finds `gh` in any case and a write marker in any order, and a suspected write must then be one plain line: no backslash, `$`, backquote, comment, here-document, glob, brace or unquoted `; & | ( ) < >`, only whole quote pairs, or `gh-write-not-simple` denies it. Further rules deny gh beside an alias, config or editor setting, a first word that is not a gh command (an alias or extension), `$'...'` escapes and unquoted globs or braces beside gh or a marker. Simple commands are then read as gh sends them (quotes removed, `%HH` decoded, empty and `.` path segments dropped, bundled short flags counted). Read-only gh without a write marker is allowed whatever its escapes. Stated residual limit: these are pattern rules for agents that share the owner's GitHub login; they stop ordinary use, not a deliberate bypass, and do not bind the owner or the web UI. gh writes assembled at run time (variables, `eval`, substitutions building the command), aliases or extensions invoked outside command position, globs that need a matching file, brace expansion applied to both `gh` and its subcommand, and `/../` or `%2e%2e` segments in `gh api` paths are not caught; they are the owner's GitHub-identity decision.
- **Single-incident Git guards (N6, `destructive.json`, all three engines):** deny `git clean` with a force flag, whole-tree `git checkout` (`.`, `./`, `:/`, `:(top)`), whole-tree `git restore` unless that same command carries `--staged`/`-S` (`--worktree`, `--source` or `-W` before or after the path still denies), `git commit --amend`, and hook bypasses (`--no-verify` on commit, push, merge, rebase, am, pull, cherry-pick or revert; `-n` in a commit flag cluster; `-c core.hooksPath=…` or `--config-env core.hooksPath=…`), in any position, through `git -C`, quoted or path-qualified `git`, chains, substitutions and `sudo`/`env` wrappers; unambiguous long-option prefixes count. `git checkout -- <path>` without `--ours`/`--theirs` and `git stash -u`/`--include-untracked`/`--all` warn. Quoted words are single tokens, so a flag inside a quoted `-m` message never matches, while the same flag as its own word (`git commit "--amend"`, an unquoted message word) is denied. Read-only commands such as `git -P log -S commit` stay allowed. These are accidental-damage guards: unusual quoting and backslash-escaped command names are out of scope, and a whole-tree restore chained beside a separate `git restore --staged` on the same line is not denied.

### Known issues

- **Merge queue not yet run live:** the queue is tested with fixtures only. Whether GitHub marks a PR merged when its head lands by plain push, and whether it accepts pushes and statuses on `refs/trellis-queue/*`, is unverified until the first pilot PR; `--land api` is the fallback. Accepted residuals: the caller's PATH still reaches setup and test commands, so a shadowed package manager can fake a passing test command; test code running as the same user could find the sub-check record; and a PR whose tests fail only on their first run reads as a flake. Quarantine works only with Bats-style TAP; other runners get none.
- **Not yet measured:** the paid reviewer eval (T34) has not run, so the reviewer-recall baseline is missing (dry run: 21 calls, about 411,000 input tokens), and the blocked-turn baseline has a push-rate proxy only (123 of 277 pushes, 44.4%). The settings deny rules are verified by a glob-model probe per rule, not yet by a live client in every permission mode.
- **Partly enforced:** cross-family security triage on high-tier changes is stated in `security-gate/SKILL.md` but not checked in code.
- **Loaded definitions:** the skill audit counts 43 loaded definitions after the removals, so doctor's WARN above 40 can fire on this repository.

## [1.6.2] - 2026-12-11

### Added

- **Opt-in post-edit formatter (`post_edit.format_on_save`):** a project opts in with `"post_edit": { "format_on_save": true }` in its tracked `.trellis.json` (or legacy `.trellis.config.json` / `trellis.config.json`); the key is read only from the project's own file, never from the central config, a symlinked config file is ignored, and a linked worktree falls back to its common repository root. When opted in, `post-edit-verify` formats the edited file only: `biome format --write` (else `prettier --write`) for JS/TS, `ruff format`, `rustfmt` and `gofmt -w`. It never runs a linter or `cargo clippy` and never blocks. Claude gets it as a separate `"async": true` `PostToolUse` registration (`Write|Edit|MultiEdit`, timeout 120 s), rendered only for opted-in projects; Claude Code before 2.1.295 gets the shell form. The schema, registry and `migrate-project.sh` validate the key. Toggling it needs a re-render (`trellis release adopt` or detach + attach).
- **On-demand primer drift audit:** `hooks/lib/inject-primer-index-core.sh --check`, behind `/primer-check`, reports `FRESH`, `WARM` (1-10 commits since the pin, or a diverged tree), `STALE` (11 or more), `BROKEN`, `UNREACHABLE_PIN`, `MISSING_PATHS`, `NO_ENTRY_POINTS`, `INDEX_DRIFT` and `UNKNOWN`, most broken first, with a summary line once 50 or more primers are `FRESH`. It keeps the existing brace and glob caps, falls back to `.agents/primers` only when `.claude/primers` holds no primer at all (an orphan primer stays visible as `INDEX_DRIFT`), strips quotes from frontmatter scalars, reports unclosed frontmatter or a `pinned_to` that is not a SHA as `BROKEN`, reads a last `INDEX.md` line with no trailing newline, and runs Git with `GIT_OPTIONAL_LOCKS=0`.

### Changed

- **Per-turn hooks cut (owner re-scope, 2026-12-11):** 1.6.2 is the speed and token release. `decision-receipt` and `code-review-subagent` leave `Stop`: Claude, Codex and antigravity now run the attachment verdict, `spec-gate`, `stop-verify`, `ui-verify` and `stamp-turn` (Codex and antigravity also `save-context-log`), and Pi completion runs `spec-gate`, `stop-verify`, `ui-verify` and `stamp-turn`. `post-edit-verify` no longer blocks on any harness: Claude runs it only through the opt-in async registration above, and Codex, antigravity and Pi keep it as a never-blocking member that exits before any bundle I/O or subprocess when the project has not opted in. Turn-time lint enforcement now comes only from `stop-verify` (plus `slop-tripwire` advisories). The retired hooks are listed under Removed. Legacy shell-form templates record the removals as declared 1.6.2 deltas, and attach accepts exactly the 1.5.x-1.6.1 and 1.6.2 legacy provider manifest digests, so a 1.6.1 rollback and mixed-release fleets still verify. The rebuilt 1.6.2 native companions embed 103 sealed inputs (down from 105): `code-reviewer.sh` and `inject-primer-index-core.sh` stay on disk and in the inheritance manifest but are no longer compiled in.
- **Primer index on demand:** `SessionStart` no longer injects `.claude/primers/INDEX.md` on any harness; it runs `session-context` only. The root rules now say to check `INDEX.md` when a task names a feature, directory or subsystem, and `/primer-check` reports drift. Settings rendered by older releases that still name `claude:inject-primer-index` or `codex:inject-primer-index` start cleanly: the launcher treats both as silent no-ops, like `claude:skill-size-preflight`.
- **Receipts retired from skills and docs:** `execute`'s `tick.sh` no longer takes a `<!-- dod-receipt -->` argument. Optional `--cmd`, `--exit` and `--diff` flags are logged to stderr and, when `TICK_LOG_FILE` names a regular non-symlink file, appended there; a failed append after the tick is a warning, not an error. A newline in any flag or a non-integer `--exit` refuses with the file unchanged. `execute` drops its step-5 in-body review, the `.review-done-<hash>` marker and `TRELLIS_REVIEW_OVERRIDE`. `references/follow-ups.md` is deleted; the tasks template's "Follow-ups" table is now "Deferred items"; `analyze`, `herdr-foreman` (including `templates/HANDOFF.md`), `orchestrate`, `references/anti-slop.md`, `references/loops.md`, `hooks.md` and the steering and routing docs no longer ask for receipts or Follow-ups blocks. `stop-verify`'s `last-verified.json` remains the only receipt.
- **Root rules trimmed:** `core-rules/AGENTS.md` (and its `CLAUDE.md` symlink) is 143 lines and 19,168 bytes, without the receipt, Follow-ups and per-turn review rules. The bright-line list in `AGENTS.md`, `autonomy.md` and `engineering-process.md` now reads: one fresh-context review per change before merge; `stop-verify` plus the push gate; `ui-verify` kept; destructive operations; external messages; secrets; the untrusted-content boundary. UI verification is headless Playwright first, computer-use as fallback. A three-round cap (`loop-safety.md`, "Review loops and the three-round cap") replaces the two-attempt debugging rule and covers check-fix and review-fix loops. A keep-going rule ends runs with **Blocked on me** / **Changed** / **Found**. `decisions-log.md` and the `## Decisions made (L<n>)` format stay. `presets/experimental-loose.md` no longer cites a receipt rule.
- **`release adopt` re-renders owned settings:** adoption between native-bearing releases already rebuilt `.claude/settings.local.json`, `.codex/hooks.json` and `.agents/hooks.json` from the target templates, dropping owned registrations the new template removes, adding new ones, keeping keys outside the owned set, and refusing (changing nothing) when an owned position was edited since attach. A regression test now pins that, `hooks.md` and doctor no longer say adopt never rewrites settings, and doctor's guard-registration rows name `trellis release adopt` (or detach + attach) as the remedy. Legacy-to-legacy adoption is unchanged (add-only).
- **Push-gate speed (`check-secrets.sh`, `lib/common.sh`, security-gate `engine.sh` and `run-diff.sh`):** `check-secrets` classifies the range with one `git diff --numstat`, diffs at most 400 paths per call with exact header and hunk-count attribution, and runs the 11 secret patterns only on ranges a combined prefilter (in the caller's locale) matches. `pg_base_path` resolves the leaf first and caches by immutable base SHA. Helper vetting reads magic bytes and resolves paths in-process instead of about 300 forks per push, and gitleaks runs alongside Semgrep. Measured on recent merged ranges of three fleet projects (medians of 3): `check-secrets` from 0.83-1.66 s to 0.11-0.22 s (about 7.5x), the non-Semgrep security wrapper 45-52% faster, the pre-Tests critical path 16-23% shorter and the sum of static rows and setup 25-36.5% lower. Verdicts, findings and exit codes were byte-identical across all 21 project-row pairs and 3 `check-tests` pre-slot captures. Semgrep startup and registry packs (1.9-3.0 s) are unchanged.
- **Process-gate test budget, commit-subject length and PR titles (`core-rules/skills/process-gate/scripts/check-tests.sh`, `core-rules/skills/process-gate/scripts/check-pr.sh`):** Removed the `+400` net test-LOC budget check (`pg_check_net_test_loc`); projects still setting or exporting `PROCESS_GATE_TEST_NET_BUDGET` or `PROCESS_GATE_TEST_NET_BUDGET_MODE` continue to work with those variables ignored. Conventional Commit subjects over 72 characters in `check-pr.sh` now emit a warning instead of failing the PR hygiene row, while PR titles (`--pr-title` or open-PR `gh` lookup at the gated range head outside `push` mode) continue to fail when non-conventional, multi-line or over 72 characters. The `gh` lookup runs only for GitHub remotes (`github.com`, `ssh.github.com` or `$GH_HOST`, after `url.<base>.insteadOf` rewrites and in any scheme case), from the project directory, bounded by `PROCESS_GATE_GH_TIMEOUT` (default 10 s; zero values fall back to 10), and `--mode=push` on the command line skips it like `PG_MODE=push`. A missing, failing, offline or timed-out `gh`, or a 100-result search with no matching head, warns and names `--pr-title=<title>` instead of passing silently; it never downgrades an existing failure.
- **Local suite concurrency follows the load guard (`scripts/run-tests-local.py`):** the 1.6.1 push gate started all 34 suite workers at once and drove the Mac 1-minute load to 52. Shards are now admitted one at a time while the current 1-minute load plus running shards stays under the guard, never fewer than one: the guard is the heavy supervisor's overflow threshold (`process_gate_overflow_load_per_cpu` x CPUs, default 6) capped by `TRELLIS_LOAD_GUARD` (default 40), which can only tighten it. An invalid `TRELLIS_LOAD_GUARD` exits 64; a symlinked or non-object `config.json`, invalid heavy tuning, or a negative or unreadable load admits one shard at a time.

### Removed

- **Per-turn and dead hooks (Claude, Codex, antigravity, Pi):** `code-review-subagent` (the `Stop` and Pi `agent_before_settle` review, its core, evals and override); `decision-receipt` (`Stop` and Pi); `wiki-skill-suggest` (`PostToolUse` advisory); `primer-capture-nudge` (Pi `agent_settled` advisory); `inject-primer-index` as a `SessionStart` member and its wrapper scripts; the Pi `required-post-action` completion latch (`pi_latch.rs` is a no-op that ignores stale `.pi/.post-action-failures` files); and the unregistered `truncation-check`, `skill-size-preflight` and `propose-rules` scripts with their tests and install evals. About 14,500 lines go. The per-change reviewer core `hooks/lib/code-reviewer.sh` stays for `herdr-foreman` and `orchestrate`, and doctor's `hc_reviewer_resolvable` now checks it. The retired names stay in `deps-heavy.sh` `managed_names` so adopt and doctor still recognise old registrations as Trellis-owned.

### Fixed

- **Native companions bind to the project's own release (the 1.6.1 configure outage):** before 1.6.2, native companions checked Claude, Codex, antigravity and Pi `post_action` project events (every project event on 1.5.0-1.5.2) against `$TRELLIS_HOME/config.json`'s `active_cli_release` instead of the release the project is attached to. When `trellis configure --release 1.6.1` moved the machine ahead, every project still attached to 1.6.0 had its hook events refused by its own 1.6.0 companion with `attachment owner record does not match this project and release`; on `PreToolUse` that denied every tool call until the project was adopted or the machine was configured back. 1.6.2 companions bind every project event to the project's attached release and refuse with `companion release does not match the project attachment` when a staged companion's `bin/native/<version>/` differs from it (`TRELLIS_HOME` canonicalized, so a case-variant spelling cannot bypass the match). `config.json` is still validated on every call; the exec-stamp, owner-record and runtime-anchor checks are unchanged; user-scope `WorktreeCreate`/`WorktreeRemove` still bind the user release. The old companion does the refusing, so the fix only covers moves away from 1.6.2 or later: leaving 1.6.1 or earlier still needs the configure-then-adopt batch in `docs/UPGRADING.md`.
- **Push-gate flakes:** the heavy supervisor (`scripts/lib/heavy-supervisor.pl`) resolves standard checkouts and linked worktrees in-process instead of through a 2-second-bounded `git rev-parse`, which timed out under shard load so that nested process-gate runs refused with `nested process-gate requires the enclosing physical Git repository`; non-standard layouts (`core.worktree`, `core.bare`, includes, unknown extensions, symlinked `.git`, foreign owners, device boundaries) still fall back to `git rev-parse`. `scripts/skill-eval-pi.py` treats Darwin's `EPERM` from `killpg` on a zombie process group as already gone instead of crashing before `generation.json` is written, and drains already-buffered output at the deadline. `release-stamp.bats` fixtures move an incidental whole-millisecond ctime off the boundary the stamp contract refuses.
- **`check-secrets` outside the checkout:** invoked with `CLAUDE_PROJECT_DIR` or `CODEX_PROJECT_DIR` from another directory, it now runs in the project instead of failing with `could not resolve the diff` (git exit 129). A changed path with no diff block names that path without echoing added lines into the gate log.
- **Public mirror lint:** `core-rules/hooks.md` and `docs/UPGRADING.md` use the lowercase `antigravity` token the mirror lint requires. The capitalised form blocked publishing 1.6.1, so the public mirror moves from 1.6.0 to 1.6.2.

### Security

- **serde_json 1.0.157 (RUSTSEC-2026-0649, -0650, -0659):** `trellis-hooks` pins serde_json 1.0.157, which carries the fixes deferred from 1.6.1 (see its Known issues), and both native targets (`aarch64-apple-darwin`, `x86_64-unknown-linux-musl`) are rebuilt with it. None of the three was reachable from hook input on 1.6.1.

## [1.6.1] - 2026-12-09

### Added

- **Text-audit checks (Stage A ruling 2):** the project `commit-msg` templates reject `Co-authored-by: Claude` and `Generated with Claude Code` footers (about 40 ms per commit). `scripts/check-prose-line-citations.sh` runs in CI (quick slice and `conformance.yml`) and fails when runtime text cites the root rules by line number.
- **Retire a removed worktree's owner record:** `trellis recover --discard-orphan-owner WORKTREE_ID SURVIVING_CHECKOUT_PATH` retires the owner record of a worktree that was removed (for example with `git worktree remove`) while still attached. Such a record made `detach --all-worktrees` refuse with `owner-record-invalid`. Detach now refuses it as `owner-root-missing` and names the command. `trellis doctor` prints the command after each `orphan-owner-record ... missing` warning. The command checks that the record binds to the surviving checkout and refuses a present or still-listed root, a malformed record, an in-flight journal or progress log, a held worktree lock, and a record that manages the shared exclude block or hooks dispatcher when no other committed owner verifies them. It then clears only that registry `attachment_id` (the row is kept) and moves the record, bytes and mode kept, to `$TRELLIS_HOME/backups/stale-owner-records-<YYYYMMDD>/`, never overwriting an archive.
- **Registry deregister preview (`--dry-run`):** `trellis registry deregister` now accepts `--dry-run` for every selector (`--project`, `--root`, `--worktree-root`) and with `--force`. It runs the same selection, live-row, and registry validation checks read-only, prints each row that would be removed as `would deregister: <project_id> <worktree_root>`, and writes nothing. Default behaviour without `--dry-run` is unchanged.
- **Shared-resource scripts (`core-rules/references/shared-resources.md`):** `scripts/load-gate.sh` admits a command only while the 1-minute load is under the machine limit (default CPU count; callers may only lower it), the project is not on hold and no priority job waits, in front of `trellis heavy` (ordinary slots unchanged). `scripts/laptop-slot.sh` gives N machine slots with at most one per project, locks under `~/scratch/trellis/locks`; `scripts/migrate-slot-locks.sh` moves existing locks without a gap. `scripts/tc-session.sh` removes only the Testcontainers containers, networks and volumes its own session logged and never prunes. `scripts/docker-endpoint.sh` runs a command with one explicit `DOCKER_HOST` (`--context`, `--host` or `--none`) and refuses a `tc.host` line in `~/.testcontainers.properties`.
- **Lane registry and weekly token report:** `scripts/lane-registry.py` records subagent and workflow lanes (labelled `trellis.order` and `trellis.apex`) in an append-only registry under `$TRELLIS_HOME/state`; `reap` is a dry run unless `--apply`, re-reads each lane, and never touches another apex's lanes or the apex itself. `scripts/token-report.py` writes a 7-day Claude, Codex and Pi token-versus-commits report per project under `$TRELLIS_HOME/reports/token-report`, with unpriced or absent data null, never zero. `core-rules/templates/org.trellis.token-report.plist` is an optional weekly LaunchAgent, installed by hand (`scheduled-tasks/README.md`).

### Changed

- **Pi routing:** Retired Gemini model seats, provider setup, and quota polling. On the portable roster, bounded review comes from a seat outside the producer's family, drawn from Sol, Muse and DeepSeek, and Claude-produced work gets security review from an eligible OpenAI seat whose family is not the bounded reviewer's; when none is eligible, `security_reviewer` is reported DEGRADED, never silently filled. `resolve-roles.py` and `roles.json` are the authoritative rule, and the routing cases in `scripts/tests/herdr-task-routing.bats` are worked examples. Pi web search now uses Codex hosted search through the ChatGPT Codex login.

- Trellis retains project attachment support for the `agy` CLI. Automated roster routing, `roster.py discover --write` and active quota imports exclude the standalone subscription.

- **Operational gotchas:** The Mac runs no container runtime; Colima runs only on the Linux laptop, and Docker-backed suites there are a scoped `colima-laptop-only` skip. Six recurring fleet gotchas are promoted into `references/gotchas-operational.md`: pnpm global virtual store in worktrees, destructive checkout/stash, pipe exit status and self-matching wait loops, zero-test receipts, consumer-wide verification, and test-container teardown.

- **Process-gate fairness (Spec 054 Amendment A3, `scripts/lib/heavy-supervisor.pl`):** With `process_gate_slots: 2`, a gate from another repository now gets the overflow slot once the sole holder has held the gate for `process_gate_max_hold_seconds` (default 1800), whatever the load. Memory, swap use and disk floors still apply. Before that cap, the overflow load threshold is `process_gate_overflow_load_per_cpu` × CPUs (default 6), replacing the fixed 0.65 that a host with baseline load above its CPU count never met. `TRELLIS_HEAVY_GATE_MAX_HOLD_SECONDS` and `TRELLIS_HEAVY_GATE_OVERFLOW_LOAD_PER_CPU` override the keys. An invalid or empty value of either, or an unreadable config, refuses the overflow (`reason=config`) rather than falling back to a default; the primary gate stays usable. The cap also applies when the overflow is the sole holder. The rebuilt 1.6.1 native companions accept the new keys once staged via `trellis configure`.
- **Process-gate overflow denial diagnostics, configurable disk floor, and headroom docs (`scripts/lib/heavy-supervisor.pl`, `scripts/trellis-launcher.sh`, `scripts/heavy.sh`):** Every process-gate overflow denial in `trellis heavy --status` (`last-denial=...`) and waiting heartbeats (`reason=...`) now prints the measured value and governing threshold (for example, `last-denial=disk (free 22.0 GiB < floor 23.0 GiB, 5% of 460.4 GiB)` or `last-denial=load (1m load 140.00 > max 84.00, 6x14 CPUs)`), with `gate-last.json` details sanitized to printable single-line ASCII. Lowered the default process-gate overflow disk floor from `max(30 GiB, 10% of volume)` to `max(20 GiB, 5% of volume)` (23.0 GiB on a 460.4 GiB SSD) and made it machine-local configurable via `process_gate_overflow_disk_floor_gib` (default `20`, `> 0`) and `process_gate_overflow_disk_floor_pct` (default `5`, `0`..`< 100`) in `$TRELLIS_HOME/config.json`, with `TRELLIS_HEAVY_GATE_OVERFLOW_DISK_FLOOR_GIB` / `TRELLIS_HEAVY_GATE_OVERFLOW_DISK_FLOOR_PCT` overrides; invalid values fail closed (`reason=config`) while leaving the primary gate and ordinary slots unaffected. The rebuilt 1.6.1 native companions accept the new keys once staged via `trellis configure`. Documented all overflow headroom floors (`load`, `memory`, `swap`, `disk`, `stagger`, `max_hold`) and their config/environment keys in `scripts/heavy.sh --help`, `core-rules/skills/process-gate/references/tests.md`, and `core-rules/references/shared-resources.md`.

- **Receipt markers retired (owner rulings 1 and 4, 2026-12-07):** `stop-verify` no longer reads `<!-- dod-receipt -->` or `<!-- follow-ups -->` markers, and no longer reads the transcript for receipts. On every harness (Claude, Codex, Pi, Antigravity) the receipt is what the hook records: checks it ran and passed on this Stop, or a matching `last-verified.json`. A code change in a repository with no checks configured no longer blocks: it records `last-verified.json` with `checks_run: 0` and `"unverified": "no checks configured"` and passes with the unverified advisory. `receipts` still blocks when checks are configured but cannot run, when a subtree run has no checks, or when the turn edited or committed a tracked check configuration file. `decision-receipt` no longer treats a marker as making a clean turn substantive. `tick.sh` keeps the `dod-receipt` string as its own argument grammar. The rebuilt 1.6.1 native companions embed the updated `decision-receipt-core.sh`.
- **Deferral is not failure (option A, 2026-12-08):** with markers retired, a test suite, Cargo build or scope deferral no longer blocks `stop-verify`. When every check that ran passed and the only gap is a deferral, the Stop passes, names what was deferred, and records `last-verified.json` as unverified (`checks_run: 0`, `"unverified": "deferred to the push gate"`, the deferred names, `tree_clean`). A deferral never writes, reuses or matches a pass receipt or a verified record, and no record carrying `unverified` or `deferred` matches any more. A missing tool or dependency, a check that cannot run, the retired `stop_checks.fast` override, and uninspected commits with nothing else deferred still block. The push gate's Tests check now refuses a pushed head whose clean-tree Stop record deferred checks it did not run and pass itself (in this run or as its own reused verdict for the tree). The native T30 coordinator in the rebuilt 1.6.1 companions validates the new record shape.
- **Doctor:** `receipt-grammar-present` looks for `last-verified.json` only. `claudemd-budget` uses the byte target the root declares (19,800), capped at 24,000. New per-project `project-rules` row warns when a project `AGENTS.md` is over 5 KB or copies parent rules verbatim. `stop_checks.fast` reports configured entries as retired (INFO) and points to `PROCESS_GATE_TEST_CMD` in `process-gate-local/local.config.sh`.
- **Claude-family routing rule:** `roles.json` encodes it: Opus high for orchestration, implementation and final review, Opus medium for judgement fan-out, Haiku xhigh for mechanical units at or under 100K context, Sonnet high for latency only; Opus and Fable are capped at high. SessionStart prints a roster digest generated from `roles.json` by `scripts/roster-digest.py`, stamped with `core-rules/VERSION`, including the home-directory scratch rule (`core-rules/references/gotchas-operational.md`: use the session scratchpad or `~/scratch/<project>/<YYYYMMDD>-<topic>/`, never a new top-level directory in `~`). Doctor warns when a project `CLAUDE.md`, `AGENTS.md` or Claude memory file restates three or more roster model/effort pairs, and lists what `~/scratch/reap.sh` would reap (dry run only). Loop doctrine adds a 300K orchestrator context budget (a planning target, not a stop) and a three-round review cap; delegation prefers fewer, longer-lived agents.
- **Code-review hook routing:** the rung-2b reviewer runs on Haiku xhigh for payloads of at most 5 file sections and 400 changed lines, Opus medium otherwise (`REVIEW_HAIKU_MAX_FILES`, `REVIEW_HAIKU_MAX_LINES`); the budget cap is $1.00 for Opus and stays $0.50 for Haiku. Trailing whitespace, CR line endings, blank-line hunks and mode-only changes no longer count toward the 3-file/200-line floor or the doc-only skip; indentation still counts. A rename counts as a delete plus an add.
- **Scheduled-task run receipts:** every tracked scheduled-task prompt carries the terminal run receipt section from `scheduled-tasks/README.md`, checked by a contract test, and `audit-report-rollup` counts runs from receipts, so a clean day on a silent-on-clean task is a provable run. `dep-major-upgrade-watch` reads its watchlist from the local registry (`metadata.task_targets`), treating zero, malformed, conflicting or orphaned entries as planned errors; it and `dep-currency` read the dependency baseline from the verified release payload. `test-health` derives host compatibility from a hydrated native dependency, pins each project's Node from `.nvmrc`/`.node-version`, disables pre-run dependency verification (`npm_config_verify_deps_before_run=false`), preserves `HOME`, and skips `testcontainers` suites when default Docker sockets are reachable; `dep-currency` reports mainline (`origin/main`), primary working-tree, and secondary-worktree views, treats npm packages as public unless `.npmrc` or a lockfile URL redirects them, and counts one roster pass as loop progress; `conductor` aligns `targets.md` to on-demand cadence and marks `conductor/backlog.yml` historical.
- **Dependency baseline security floors:** `dependency-baseline.json` moves to the 2026-12-02 security fixes (among them next 16.4.5, undici 7.30.1 and 8.12.2, brace-expansion 1.1.21, 2.1.6 and 5.0.12, sharp 0.35.5, pillow 13.0.0 fleet-wide, and cross-spawn 6.0.8 and 7.1.1 for GHSA-w3gc-668g-rf8f), and adds lanes for wrangler, sharp, playwright, oxlint and `@opennextjs/cloudflare`. No lane sits below a project already ahead of it.
- **Toolchain refresh:** Trellis verification pins Node 26.14.0 in `.nvmrc`, which CI's `setup-node` reads. Pinned GitHub Actions move to `checkout` v7.0.1, `setup-node` v7.2.0 and `upload-artifact` v7.0.2; CI installs ruff 0.17.6, mypy 2.4.1 and bun 1.4.5. The AEO gate wraps `geo-optimizer-skill` 4.31.2. Native `trellis-hooks` pins libc 0.2.191, regex 1.13.2, serde_json 1.0.154, sha1 0.11.0 and sha2 0.11.3. The Pi statusline fork takes `@narumitw/pi-tui-kit` 0.75.1, installs with `npm ci`, and needs Node 26.14.0 or a later 26.x.
- **Spec-gate worktree coverage (audit 2026-12-02 T5):** `spec-gate-diff-base.bats` pins that a linked-worktree branch carrying `clarify.md` and its `decisions-log.md` entry only on the branch gets the same verdict from the pre-push, manual `--gate` and Stop forms at L3 and L4.

### Fixed

- **Orphan worktree Unicode path matching (`scripts/lib/attachment.sh`):** `attachment_owner_orphan_reason` now compares non-exact `git worktree list` entries using Unicode canonical caseless matching (`NFD(casefold(NFD(s)))` via isolated Python 3 selected through `trellis_python_trusted` in a clean shell) instead of ASCII-only `tr`, failing closed as `undetermined` if no trusted Python 3 produces a verified verdict. Non-ASCII case variants (e.g. `Öl` vs `öl`) and NFC/NFD normalization variants (e.g. `café`) on unmounted case- or normalization-insensitive volumes now stay `live`, so `trellis doctor` withholds the retire hint and `trellis recover --discard-orphan-owner` refuses to archive them.
- **Attach `core.hooksPath` drift diagnostics (`scripts/attach-project.sh`, `scripts/lib/health-checks.sh`):** When an existing hooks-enabled owner's `core.hooksPath` has been reset to `.husky/_`, or when managed hooks verification fails in `attach_shared_exclude_state`, exact-owner reconcile, `attach_hooks_install`, or `--refresh-artifacts`/`--refresh-toolchain` because local `core.hooksPath` differs from the recorded managed dispatcher (including Husky `prepare` resets to `.husky/_`, `*/.husky/_`, `.husky`, or `*/.husky`, unset values, non-Husky paths, or duplicate local entries), `trellis attach` now prints the measured `core.hooksPath`, the expected managed dispatcher path, the likely Husky `prepare` cause when a Husky path is present, and the `trellis doctor --fix` remedy without changing what `attach` accepts. Doctor's `git hook authority` row names Husky `prepare` as the likely cause only when `core.hooksPath` is `.husky/_`.
- **Destructive-command guard `rm` word boundary (`core-rules/hooks/rules/destructive.json`):** `rm-outside-cwd` now requires a leading non-word boundary (`(^|[^A-Za-z0-9_])`) before `rm` while keeping the rest of the base pattern intact. Words or paths ending in `rm` (such as `example-platform`, `terraform`, `platform`, `/x/platform`, `firm`, or `storm`) followed by an absolute path, `~`, `$HOME`, or `..` are no longer treated as `rm` invocations, while every existing `rm` denial (including shell keywords like `if`/`while`/`!`, `case` arms, wrapper commands like `timeout`/`doas`/`ssh`, quoted assignments, leading redirections, and `git rm -rf ..`) stays denied. Both generated `guard-rules.sh` copies (`core-rules/hooks/lib/guard-rules.sh` and `core-rules/codex/hooks/lib/guard-rules.sh`) are regenerated from the shared JSON; Pi reads the JSON directly, and the rebuilt 1.6.1 native companions embed the updated rule.
- **Security-gate baseline partial-parse waiver:** A waived Semgrep `PartialParsing` on a generated-asset path no longer yields a complete baseline. The path pattern is chosen by the scanned repository, so the waiver now leaves `complete` false and the run exits 2, with the notice and partial findings kept for owner review; `baseline_state.py` also classifies any engine carrying a `notice` key as incomplete, even an empty or null one, so a baseline edited to `complete: true` still blocks.
- **Linked-worktree attach:** Reusing a shared exclude block no longer fails on the planner's fixed state patterns that end in `/` (`/.claude/.reread-state/`, `/.pi/.reread-state/`), which the compatibility check read as literal paths with an empty component. A new linked worktree that defers a tracked leaf now reuses the shared block; omitted artifact entries must still be exact tracked paths, and a block from a planner older than the state patterns is still refused.
- Claude and Codex Stop checks use the active linked worktree and never run a test suite: each detected suite is named in a visible `tests deferred to the push gate` line. The push gate autodetects what Stop defers, including a Cargo crate or workspace (`cargo test --workspace --locked` and Clippy, against a tracked `Cargo.lock`) and pytest in every layout Stop recognizes, and reports `Tests: partial` or `Tests: not run`, naming each suite its autodetected command did not run, instead of `Tests: full`. A host `stop_checks.fast` command is retired: Stop names it and never runs it, and the push gate reads only tracked commands, so its coverage must come from one. Stop defers `cargo check` and Clippy, which run build scripts, and uses installed mypy without synchronizing the Python environment. Static check configurations can still load project modules. Every Stop launcher, the native review and UI child runner included, gives its tools an unreachable `DOCKER_HOST` and no Docker context. Typecheck and lint stay on the changed files or the selected package; workspace roots (any `pnpm-workspace.yaml`), a TypeScript project whose effective inputs cannot be bounded to one package, changes across Go packages, a Go module manifest change, a deleted project manifest, unreadable path names, changes across manifests (including `requirements/*.txt`) and confirmed non-Git directories defer instead of fanning out or refusing. A deleted event `cwd`, a deleted worktree with relative Git metadata, a worktree that lost its `.git` marker, or a caller directory that is gone never falls back to the primary checkout. Native Claude and Codex Stops show deferrals in their success document. The gate runs mypy on a configured `files` list instead of `.`, including mypy.ini-only projects.
- The security diff gate verifies pnpm 12 workspace members against the project lockfile document that follows the bootstrap document.
- **Attach exclude block:** The managed `.git/info/exclude` block now also covers hook session state (`.pi/.reread-state/`, `.claude/.reread-state/`, `.claude/.fail-counter`, `.claude/session-autonomy`, `.claude/session-surgical`) and leftover `context-log.md.tmp.*` scratch, so attached primaries no longer show `?? .pi/`. The list comes from each release's surface planner, so doctor still accepts blocks written by older releases; `trellis release adopt` rewrites them, and a partial-harness detach keeps whatever the original block had.
- **Machine roster diagnostics (`resolve-roles.py`, `trellis doctor`):** Refusals on `$TRELLIS_HOME/roster.json` now name the exact problem — the observed file or parent directory mode alongside the expected `0600`/`0700`, a symlink refusal, or the exact JSON path of each unknown field, seat, role, or pool (redacting secret-like keys instead of echoing them). `trellis doctor` adds a read-only `hc_machine_roster` check under local machine state that reports all of those problems without rewriting or chmodding the roster.
- **Release executed-file check:** `scripts/check-project-agents-md.sh`, which `trellis doctor` runs for the per-project `project-rules` row, is now verified with the dispatcher's other executed files whenever the release carries it, so a modified copy refuses instead of running.
- **Linked-worktree SessionStart check:** worktrees attached by 1.6.0 (Antigravity or OpenCode harnesses, owner schema 2) are no longer reported as missing their attachment. The harness list comes from `trellis.registry.schema.json`, harness lists must hold strings only, and owner checks are batched (0.7 s instead of 1.6-1.7 s on one project's worktrees).
- **Fleet dependency validator (`scripts/fleet-dependencies.mjs`):** a failed fetch, an unresolvable ref, or an unreadable manifest or lock marks that project incomplete, naming the file, instead of aborting the run or warning in JSON only. Worktrees of one clone at the same commit are evaluated once; a required `*` lane is now checked; `--fetch` refreshes the evaluated `origin/<branch>` instead of always `main`; `--snapshot` accepts only a listing beside a matching ready materialization and refuses symlinks. Node pins are also read from `.node-version` and `.tool-versions`, and pnpm 12 and workspace lockfiles are read.
- **Fleet dependency registry scoping:** a `--project` run reports a sibling project's unreadable registry row as `registry-state-outside-selection` info, in text and JSON, and leaves the row as is, instead of failing. Fleet-wide runs still fail on it (class 4), and a mistyped selector stays a usage error.
- **Security-gate baseline reporting:** the terminal, JSON engine detail and narrative name each Semgrep error type and its reported paths, including paths reported only in `PartialParsing` spans. With `SECURITY_GATE_SHELLCHECK` set, baseline mode also checks tracked shell files. `run-baseline.sh --output-dir=<absolute-directory>` writes the reports outside the checkout, and the scheduled `security-baseline` task uses its private output directory, so scheduled runs no longer write into project checkouts; promoting a baseline stays an operator review and commit.
- **Primer index:** `inject-primer-index` matches `## Entry points` in any case, `{a,b}` braces and globs, and skips bare identifiers, which were reported as `NO_ENTRY_POINTS` or `MISSING_PATHS`. Brace expansion is capped at 2 groups and 64 results per span and 256 pathspecs per primer; an over-cap span is reported unchecked and an over-cap primer `UNKNOWN`. `/primer`, `/primer-refresh` and `/primer-check` share one purpose-length rule (value under 200 characters, 180 target).
- **Context-log scratch cleanup:** `save-context-log`, shell and native, removes its `context-log.md.tmp.*` scratch directory when killed by SIGHUP, SIGINT or SIGTERM.
- **`trellis show-config`:** a registry file changed by a concurrent writer during a read is retried instead of refused; other guarded inputs must still stay unchanged.
- **`trellis lean-audit`:** inside a Git checkout it scans `git ls-files -co --exclude-standard` instead of walking ignored build output. An empty or failed listing falls back to the walk (`file_source: walk-fallback`), and zero scanned files exits 4 `failed` instead of reporting clean. The summary adds `oversized_files` and `file_source`; `--max-files` and `--timeout` stop with status `truncated` (exit 3); Python resolves through `trellis_python`. SvelteKit routes and hooks, stories, `.d.ts`, `.e2e.` files and alembic `versions/` count as convention entries.
- **Process-gate slot lease (audit 2026-12-02 T4):** the pre-push carrier exports its `git push` as `TRELLIS_HEAVY_OWNER_PID` and the heavy supervisor treats that process's exit as a hangup, so a killed push no longer leaves its gate waiting for or holding the shared slot. `trellis heavy --status` shows the gate holder's commit.
- **Decision-receipt validation (audit 2026-12-02 T2):** refusals name the problem, the offending line, the accepted kinds, the entry format and the terminator rule. The block ends at its first non-entry line; after it, any list item carrying `[L<n>]` or an ISO timestamp, or an unmarked line opening with `<timestamp> [L<n>]` or `[L<n>] [`, blocks up to the next `##` heading, while timestamped prose and inline format examples pass.

### Known issues

- **serde_json 1.0.154 advisories (RUSTSEC-2026-0649, -0650, -0659), deferred to 1.6.2:** `trellis-hooks` pins serde_json 1.0.154; the fixes are in 1.0.156 and 1.0.157. None is reachable from hook input. The crate builds serde_json with default features only, so `raw_value` is off: RawValue does not exist (0649), and the `$serde_json::private::RawValue` key in hook stdin is an ordinary string key. A probe on 1.0.154 parsed the advisory's payload at 2,000 layers without error (0650). No type uses a `bool` map key (0659). 1.6.2 bumps the pin and rebuilds both native targets.

## [1.6.0] - 2026-11-28

### Added

- **Verification signal (Spec 081):** The process gate warns when a diff adds or changes a Bats test that only greps for something retired. The test-diet guide now explains when to drop these tests, duplicate checks, and wording mirrors. Trellis's own repo blocks test-budget overruns (`PROCESS_GATE_TEST_NET_BUDGET_MODE="block"`); attached projects still default to warning.
- **Layer ablation (Spec 082):** `measure-turn1-context.py` inventories modeled context bytes, and skills over 300 lines now get a soft warning. `ablate-layer.py` runs isolated comparisons against a frozen six-task corpus. The six raw receipts did not justify promoting either A1 or A2, so both remain eval-only overlays. `log-papercut.py` and the A4 protocol support an opt-in, 14-day friction trial; the trial has not run yet.

### Changed

- **Canonical hooks (Spec 083):** Twelve Claude/Codex pairs now use shared cores across seven families: `reread-guard`, `decision-receipt`/`turn-baseline`, `track-read`, `session-context`, the five lifecycle/primer/gate hooks, `code-review-subagent`, and `stop-verify`. Existing hook entrypoints stay in place. Spec 083 cut 6,709 net lines, including the undelivered `code-reviewer.md` duplicate and its `code-reviewer-parity.bats` mirror; the runtime reviewer prompt stays.
- **Test pruning (Spec 081):** Removed `no-legacy-herdr.bats` and pruned wording and retired-ID sweeps from `fleet-process-audit.bats` and `live-model-roster.bats`. Kept behavior checks, including live rejection of legacy `HERDR_*` routing and the 58-case reread corpus.
- **Web agent readiness:** Refreshed the quarterly reference for Cloudflare Markdown for Agents, Search for Agents, and RFC 10008 HTTP `QUERY`. It now points to the Spec 049 operator skill store for optional tooling.
- **Roster priority through 2026-12-05:** `gpt-6.2-sol:xhigh` leads `implementer`, `deep_worker`, and `scout`, plus `reviewer`, `merge_reviewer`, and `refuter` for non-OpenAI work. Cross-family review still applies. Terra is out of automatic chains, and `sol-low` takes over its post-expiry `scout` slot.

### Fixed

- **Fleet process audit:** L4 now uses a `jq` evidence threshold for unlogged consequential decisions instead of treating a missing decision-log row as a finding by itself.
- **Stop verification and doctor:** `stop-verify-core.sh` now reads the final record even without a trailing newline. Doctor checks legacy direct-link Codex projects for drift in every shared shell library declared in the inheritance manifest.
- **Guard locale crash and quote-escaping cost:** Removed `local LC_ALL=C` from `_gr_with_rules` to avoid repeated-call crashes on Bash 5.3.20. On Bash 3.2, 256-character slices cut the dense-quote regression case from over 12 seconds to about 48 ms; a watchdog guards the budget.

## [1.5.10] - 2026-11-26

### Fixed

- **Opt-in ShellCheck baseline completeness validation (`core-rules/skills/security-gate/scripts/lib/baseline_state.py`):** Recognizes `shellcheck` as an optional opt-in baseline engine so baselines produced with `SECURITY_GATE_SHELLCHECK=1` classify as `complete` when `shellcheck` succeeds (`status=ok, exit=0`) while still failing closed on failed, invalid-output, or bogus-exit `shellcheck` records.
- **Malformed `PartialParsing` span container rejection (`core-rules/skills/security-gate/scripts/{run-diff.sh,lib/semgrep.sh}`):** Structured list `type` diagnostics (`["PartialParsing", ...]`) now fail closed whenever the span container is malformed instead of falling back to a top-level shell `path`.
- **Detached worktree rows during multi-worktree release adoption (`scripts/release.sh`):** `adopt_registry` now explicitly reports and skips available worktree rows that have no `attachment_id` and whose owner record and `.trellis/runtime` anchor are positively proven absent (`adoption_path_proven_absent`), while continuing to fail closed on orphan owners, lingering runtime anchors, corrupt attached rows, or zero-adoptable selections (`scripts/tests/release-store-part4.bats`).

## [1.5.9] - 2026-11-26

### Fixed

- **Organization-owned repository security-gate config approval (`core-rules/skills/security-gate/scripts/run-diff.sh`):** Mirrors `process-gate/scripts/run-all.sh` by resolving `.owner.type` via REST `gh api repos/<nwo>` when `gh repo view` omits it (failing closed on lookup failure), and for `Organization`-owned repositories accepting `gate-config-approved: <head>` from a collaborator with `admin` permission on `repos/<nwo>/collaborators/<login>/permission` (preserving exact owner login matching for `User`-owned repos).
- **macOS Bash 3.2 `SIGTRAP: 5` during multi-worktree release adoption (`scripts/release.sh`):** Removed all 24 `< <(...)` process substitutions inside `scripts/release.sh` (replaced with local variable here-strings and a trap-cleaned temp file for NUL-delimited `jq -j`) to prevent Apple `/bin/bash` 3.2.57 xzone-malloc heap corruption after 254 cumulative process substitutions inside subshell functions (`adopt_group`, `recover_adoptions`), with a regression guard in `scripts/tests/release-stale-stage.bats`.
- **Test hermeticity (`scripts/lib/disk-janitor-host.sh`, `core-rules/skills/process-gate/tests/check-tests.bats`):** `dj_host_tmp_root` now checks `${DJ_DARWIN_TMPDIR_OVERRIDE+x}` so empty test overrides suppress scanning host `DARWIN_USER_TEMP_DIR`, and `check-tests.bats` `setup()` unsets 6 leaked `PROCESS_GATE_*` variables.

## [1.5.8] - 2026-11-24

### Fixed

- **Organization-owned repository gate-config approval (`core-rules/skills/process-gate/scripts/run-all.sh`):** `gh repo view --json owner,nameWithOwner` queries GitHub GraphQL where `RepositoryOwner` omits `.owner.type`, leaving `otype` defaulted to `User` and blocking org-admin `gate-config-approved:` comments on every Organization-owned repository. `gate_config_approval` now resolves `.owner.type` via `gh api repos/<nwo> --jq '.owner.type // empty'` when `gh repo view` omits it (failing closed if lookup fails), and the `config-approval.bats` fixture mirrors real `gh repo view` output.
- **Pre-seal execution snapshot & exec-stamp on release install/upgrade (`scripts/trellis-launcher.sh`):** After `trellis release install|verify|adopt VERSION` or `trellis upgrade VERSION` installs a persistent-snapshot release (`1.4.0+`), the launcher pre-seals `releases/.exec/VERSION-<sha256>` and `state/exec-stamps/VERSION-<sha256>.json` immediately (including when a multi-row adopt partially fails) so live native hooks do not fail with `no execution stamp names this release.json` when `active_cli_release` switches.
- **Linux `trellis upgrade` SHA-256 portability (`scripts/upgrade.sh`):** `upgrade_adopt_with_pair` now falls back from `shasum -a 256` to `sha256sum` when `shasum` is not installed (e.g. minimal Linux hosts).
- **Process-gate overflow admission on local-socket Docker/Colima hosts (`scripts/lib/heavy-supervisor.pl`):** `gate_disk_paths` now resolves local `unix:///` `DOCKER_HOST` sockets to their backing directory instead of returning `probe-unknown` when `TRELLIS_HEAVY_GATE_SCRATCH_DIRS` is unset (preserving fail-closed behavior for remote `tcp://`/`ssh://` daemons), unblocking `process_gate_slots=2` concurrent push gates on Colima hosts.
- **Security-gate Semgrep span-only `PartialParsing` and baseline parity (`core-rules/skills/security-gate/scripts/{run-diff.sh,run-baseline.sh,lib/semgrep.sh}`):**
  - `run-diff.sh` now recognizes Semgrep's real `["PartialParsing", [{"path": ...}]]` span-only error payload (where top-level `"path"` is omitted) when transferring shell parse coverage to ShellCheck, while still failing closed on empty or mixed shell/non-shell spans.
  - `run-baseline.sh` and `lib/semgrep.sh` now match `run-diff.sh` with `--timeout` defaulting to `30s` (honoring `SECURITY_GATE_SEMGREP_TIMEOUT` and `.trellis.json` `security_gate.semgrep_timeout` `1–600s`) and add an opt-in ShellCheck stage (`SECURITY_GATE_SHELLCHECK=1`) that baselines ShellCheck findings, records `shellcheck` in `engines`, and transfers shell parse errors from Semgrep to ShellCheck (fail-closed default preserved when off or incomplete).

### Added

- **`trellis disk-janitor` sweep, speed, and visibility improvements (`scripts/disk-janitor.sh`, `scripts/lib/disk-janitor-*.sh`):**
  - **Per-repo `gh pr list` cache (`dj_branch_merged`):** Caches `gh pr list --state merged --limit 1000 --json headRefName,number` once per `git-common-dir` per janitor run (falling back to single-branch lookup only on `>=1000` truncation or stub fallback), eliminating N-way GitHub API round-trips across multi-worktree fleets.
  - **Opt-in idle dirty-tree dehydration (`--dehydrate-dirty` / `disk_janitor.dehydrate_dirty`):** Removes strictly gitignored regenerable directories (including `apps/web/build/t15b-*` fixtures) inside idle dirty worktrees after verifying zero tracked modifications and zero non-ignored untracked files reside inside each target directory; default `--dehydrate` preserves clean-only behavior.
  - **Pi worktree-root scratch cleanup (`pi-scratch`):** `--apply --scopes pi` now reaps aged known-scratch directories (`_dj_tmp_name_ok` patterns without `.git`, no open handle) inside `~/.pi-worktrees` and `~/.trellis/pi-worktrees` while keeping registered non-`pi-agent-*` worktrees and arbitrary files intact.
  - **Leaked agent/browser cache auto-reap (`tmp` scope):** `--apply --scopes tmp` now reaps aged non-in-use `~/.codex/plugins/.marketplace-plugin-source-staging`, `~/Library/Application Support/Google/Chrome-headless`, and superseded `~/.local/share/claude/versions/*` binaries (always retaining both the active `~/.local/bin/claude` symlink target and the newest installed version).
  - **Docker stopped/exited container visibility (`docker` scope):** Surfaces stopped/exited container counts and bytes from the existing `docker system df -v` snapshot as report-only (preserving Spec 059's strict no-volume/no-container-deletion invariant).

## [1.5.7] - 2026-11-23

### Fixed

- **`trellis launchd` macOS `~/Library/Logs` stock ACL:** `scripts/install-disk-janitor-launchd.sh` accepts macOS's stock single-ACE `0: group:everyone deny delete` extended ACL on `$HOME/Library/Logs` (matching `$HOME` and `$HOME/Library`) while continuing to reject any other ACL entry.
- **`trellis disk-janitor` `bun pm cache rm` outside package roots:** `scripts/lib/disk-janitor-host.sh` invokes `bun pm cache rm -g` (falling back to `bun pm cache rm`) so `--apply --scopes stores` succeeds when run from LaunchAgents or directories without a `package.json`.

### Added

- **`trellis disk-janitor` sweep & visibility expansion (`scripts/lib/disk-janitor-host.sh`):**
  - Expanded `tmp` scope to reap aged `fastembed_cache`, `mypy-*`, and dead per-session `<tmpdir>/claude-<uid>/<project>/<session>` directories (descriptor-relative, chmod-tolerant, skipping fresh and in-use sessions).
  - Added report-only `stores` visibility rows for `~/.gradle/caches`, `~/Library/Caches/pnpm`, `~/.codex/plugins/.marketplace-plugin-source-staging`, `~/.local/share/claude/versions`, and `~/Library/Application Support/Google/Chrome-headless`.

## [1.5.6] - 2026-11-19

### Added

- **Gemini 4 Neon roster promotion & `/de-slop` workflow (`docs/adr/2026-11-19-gemini-4-neon-roster-and-deslop.md`):**
  - Promoted Gemini 4 Neon (`low`, `medium`, `high`, `xhigh` effort tiers) into the canonical portable catalog and role routing while retiring `gemini-4-argon`, `sol-max`, `hydrogen-medium`, and `hydrogen-high`, and preserving `gemini-3.8-flash` for Google AI Pro subscriptions without Hydrogen or Neon access.
  - Added `/de-slop` command (`.claude/commands/de-slop.md`), multi-harness `.agents/workflows/test-cleanup.md` and `.agents/workflows/de-slop.md` wiring (`antigravity`, `codex`, and `pi`), and `test_diet` telemetry in `trellis lean-audit`.
- **Heavy concurrency & docs-only process-gate policy:**
  - `scripts/lib/heavy-lane.sh` adds `process_gate_slots` (default `2`) with borrow-from-ordinary-slot pressure probes (`vm_stat` / `sysctl` / `/proc/meminfo` + load average) so two non-conflicting `pre-push` gates can proceed concurrently on low-load machines without exhausting RAM or starving ordinary heavy slots.
  - `core-rules/skills/process-gate/scripts/lib/docs-policy.py` and `check-tests.sh` harden docs-only test skipping with configurable `gate.docs_only_tests` in `.trellis.json` (`auto` / `never` / `push-only`) and explicit scope receipts.
- **Scheduled-tasks cadence ledger & zero-cost lane-freshness LaunchAgent:**
  - Added `scheduled-tasks/cadence.json` with fail-closed README/cadence parity, consolidated `fleet-process-audit` and `lean-trend` templates, and added `core-rules/templates/org.trellis.lane-freshness.plist` (300s payload collector at zero model cost) while retiring 9 redundant/legacy templates (23 → 16) and deleting the frozen `scripts/full-audit-sweep-ledger.mjs`.
- **Disk hygiene & opt-in APFS CoW worktrees:**
  - `scripts/worktree.sh` adds opt-in `--cow-deps` APFS copy-on-write dependency hydration and `.metadata_never_index` Spotlight suppression.
  - `scripts/disk-janitor.sh` expands `tmp` scanning across both `$DARWIN_USER_TEMP_DIR` and `/private/tmp` (9 scratch patterns, chmod-tolerant removal), prunes `$TRELLIS_HOME/state/gate-xdg/cache/uv` and `npm` caches, reports `trellis gc --dry-run`, `vm.swapusage`, active-worktree `>2 GiB` bloat, and `antigravity-cli` / `opencode` transcripts.

### Changed

- `roster.py` and `resolve-roles.py` discover user-installed harness CLIs across standard user `PATH` locations instead of requiring pre-populated login shell paths.
- Relaxed the L4/L5 `spec-gate` interview-artifact check so `decisions-log.md` is no longer required at `pre-push` for any autonomy level; logging decisions is left solely to the operating model's judgment.
- Restricted Gemini 4 Carbon strictly to `medium` effort only (`antigravity/gemini-4-carbon:medium`; retired `carbon-high` and enforced `medium`-only in `resolve-roles.py` so `low`, `high`, and `xhigh` are refused before selection).

### Fixed

- **Native `trellis-hooks` `antigravity` / `agy` reliability & slop-patterns SIGPIPE:**
  - Bounded `stop/baseline.rs` `turn-baseline` fingerprinting to an 8s deadline with a 20k untracked-file cap, streaming NUL-cap enforcement, in-flight poison markers, and advisory-only timeout/crash handling for `NeverBlocks` hooks (`PreInvocation` / `UserPromptSubmit`) so large workspaces no longer fail with 20s timeouts.
  - Emitted explicit `{"decision":"allow"}` for `antigravity` `PreToolUse` allows in both native `trellis-hooks` and `core-rules/native/hook-adapter.sh` (preventing empty-reason denials under `agy >= 1.5.12`), updated native adapter exit/launch-failure handling, and eliminated a SIGPIPE-prone pipe in `slop-patterns.sh`.
- **Worktree-isolated `spec-gate` & minified-bundle `security-gate` carve-out:**
  - Scoped `spec-gate` surgical markers (`.claude/session-surgical`) to the active worktree root so concurrent worktrees no longer clobber each other's surgical declarations.
  - `security-gate` skips Semgrep `PartialParsing` false positives on minified/generated bundles (`*.min.js`, `*.umd.js`, `dist/`, etc.) with explicit carve-out reporting.
- **Scheduled-task 5-harness materializer, PID sidecars, & `trellis gc` sprawl sweep:**
  - Derived the admitted harness union in `scripts/lib/local-registry.sh` and `scripts/materialize-scheduled-task.sh` directly from `trellis.registry.schema.json` (fixing 5-harness `antigravity`/`opencode` materialization failures), wrote `<stage>.owner.json` PID sidecars on task stages, updated `run-test-health-host.sh` to materialize first with a `$5` budget default, fixed `scripts/check-schedule-freshness.mjs`, and extended `trellis gc` to sweep leaked `state/scratch/.cmd.*` (with `chmod u+w` for read-only Go caches and `lsof +D` + full-tree mtime guards), orphaned `tasks/<fleet>/.*.tmp.*` + `.owner.json` sidecars, and `pi-worktrees.test.*` strays.
- **`trellis launchd` macOS ACL & test portability:**
  - `trellis launchd` (`scripts/install-disk-janitor-launchd.sh`) accepts macOS's stock single-ACE `0: group:everyone deny delete` extended ACL on `$HOME/Library` (matching `$HOME`) while continuing to reject any other ACL entry.
  - Replaced a synthetic private-project fixture identifier in `core-rules/hooks/tests/stop-verify-receipts.bats` with `sample-fx` and pinned `LC_ALL=C` on BSD `pgrep` survivor probes in `scripts/tests/trellis-latency-bench.bats`.

## [1.5.4] - 2026-11-18

### Added

- **Machine-specific model roster & stateless OpenCode Go pool balancer (`spec 077`, `docs/adr/2026-11-18-machine-local-roster.md`):**
  - Canonical portable catalog (`core-rules/skills/herdr-foreman/models.json`, 6 model families including `zhipu` `glm-5.3` + `harnesses.json` across `pi`, `claude-code`, `codex`, `cursor`, `agy`, `opencode`) paired with private `$TRELLIS_HOME/roster.json` (`0600` in `0700` parent, `scripts/lib/trellis.roster.schema.json`) and `trellis roster` (`discover`, `show`, `gaps`, `probe`, `latch`, `unlatch`, `classify`, `migrate`).
  - Deterministic `hrw-v1` rendezvous pool selection across OpenCode Go accounts with shared `$TRELLIS_HOME/state/prepaid-latch.json` `429` cooldown latching, `not-on-machine` / `topology` vs `quota` degradation diagnostics, and defensive `red_teamer` (`--classify red-team`) routing while preserving inline `roles.json` fallback when `roster.json` is absent.
- **`trellis lean-audit`, `/lean-sweep`, and `/red-team`:**
  - Read-only mature-repository bloat, giant-file (`>500` LOC), and redundant-test audit CLI (`scripts/lean-audit.sh`, `scripts/lean-audit.py`) plus `.claude/commands/` and `.agents/workflows/` commands (`lean-sweep.md`, `red-team.md`).
- **5-harness `trellis worktree launch` & Antigravity global skill linking:**
  - Added `trellis worktree launch --harness <claude|codex|pi|antigravity|opencode>` enforcing centralized `~/projects/worktrees/` placement and linked `~/.gemini/config/skills/herdr-foreman` under `harnesses.user.links` (with matching `sync-to-template.sh` and `mirror-lint.sh` private projection guards).

### Fixed

- `trellis launchd` (`scripts/install-disk-janitor-launchd.sh`) accepts macOS's stock single-ACE `0: group:everyone deny delete` extended ACL on the operator home directory while continuing to reject every other ACL entry.
- `trellis gc` (`scripts/gc.sh`) reaps orphaned `$TRELLIS_HOME/releases/.exec/.lock.*` lockfiles alongside stale execution snapshots.
- Replaced synthetic private-project string literals in two `.bats` fixtures so `trellis mirror` privacy lint passes cleanly.

## [1.5.3] - 2026-11-18

### Added

- **Full Antigravity (`antigravity` / `agy` >= 1.5.9) and OpenCode (`opencode` >= 2.0.25) harness compatibility (`spec 076`):**
  schema-3 `inheritance-manifest.json`, explicit `--harness antigravity|opencode` selectors, contextual `.agents/hooks.json` Option B native companion rendering (`Harness::Antigravity` across `SessionStart`, `PreInvocation`, `PreToolUse`, `PostToolUse`, `Stop`), non-deferrable `.agents/AGENTS.md`, `.opencode/opencode.json` merging with sibling JSONC drift guards, and Pi roster isolation under `.pi/agents`.
- **`trellis gc` (`scripts/gc.sh`):** safe, dry-run-by-default garbage collector for stale/missing registry worktrees, unreferenced release artifacts, and orphaned local runtime state.
- **Verification & Local CI Modernization (`P37`–`P51`):**
  - `P37`: structural `<git-dir>/trellis-local/last-verified.json` (`0600` in `0700` dir) written by `stop-verify` when checks pass so Claude, Codex, and Antigravity Stop turns succeed without fragile HTML comment scraping.
  - `P39`/`P40`: base-branch `REVIEW.md` loading (`git cat-file blob "$MERGE_BASE:REVIEW.md"`), 3-round critical repair escalation (`REVIEW_MAX_ROUNDS=3`), and advisory `test-hardcoded-sleep` anti-flake detection in `slop-tripwire`.
  - `P43`: `.claude/settings*.json`, `.agents/hooks.json`, and `.opencode/opencode.json` inline secret scanning plus zero-subprocess secret redaction in `save-context-log`.
  - `P45`–`P51`: `tsrs` -> `tsgo` -> `tsc` and `oxlint` -> `biome` -> `eslint` auto-detection, parallel static process-gate rows (`run-all.sh`) and parallel `typecheck` + `lint` + `tests` (`check-tests.sh`), superseded local test-run cancellation (`scripts/run-tests-local.py`), reverse import-graph test selection (`push-test-map.py --explain`, `run-tests.sh --changed`), `+400` net test-LOC growth ratchet, and `/test-cleanup`.
- **Scheduled `ai-dev-trends` audit (`2026-11-17`):** latest landscape report, dashboard index, and adopt ledger.

### Changed

- **OpenAI GPT-6.2 Sol & Astra roster cutover:** upgraded all live Sol (`sol`, `sol-xhigh`, `sol-max`, `sol-ro`, `sol-rw`, `security-reviewer`) and Astra (`astra`, `astra-ro`) routes from `gpt-6.1-sol` / `gpt-6-astra` to `gpt-6.2-sol` and `gpt-6.2-astra` (`Terra` remains `gpt-6.1-terra`), with Pi setup and Codex preflight defaults updated to `gpt-6.2-sol` (`codex-cli >= 0.169.0`, `pi >= 1.5.2`, `272K` standard-pricing context cap).
- **Canonical rules switched from `CLAUDE.md` to `AGENTS.md`:** `core-rules/AGENTS.md` is now canonical (`core-rules/CLAUDE.md -> AGENTS.md` retained as compatibility symlink), `antigravity` and `opencode` attachments leave root `<project>/AGENTS.md` untouched via non-deferrable `.agents/AGENTS.md`, `codex`/`pi` retain deferrable root `AGENTS.md` linking, and `trellis release adopt` atomically retargets `CLAUDE.md` symlinks to `AGENTS.md`.
- **Voluntary L4/L5 decision logging:** dropped forced per-turn `## Decisions made (L<n>)` blocks on routine turns where no consequential decision was taken; `decision-receipt` validates voluntary blocks when emitted while preserving `.trellis.json` schema and canonical `decisions-log.md` integrity.
- **Node `26.13.1` LTS baseline & project-pinned toolchain resolution:** bumped `dependency-baseline.json` to Node `26.13.1` LTS, updated Pi floor to `1.5.2` (`@tintinweb/pi-subagents@0.26.0`), and resolved project `.nvmrc` / `.node-version` / `engines.node` + Python `>=3.10` into private shims across `Stop`, `PostToolUse`, `pre-push`, `trellis heavy`, and `trellis attach --refresh-toolchain`.
- **Retired 800/1200-line PR size cap & purged 64 dead zombie files:** removed `pr-size.py` and size-waiver ADRs, deleted retired legacy `rollout-*.sh` scripts and `0.85` Pi patches, wired 4 orphaned Python test suites, and slimmed `release-store-part1.bats` by ~78%.

### Fixed

- Pi `agent_before_settle` skips success completion gates when a provider error terminates a turn before any tool call (`fix/pi-error-completion`).
- Linked-worktree `trellis attach --refresh-toolchain` preserves `git_hooks.enabled == false` instead of coercing boolean `false` to `true` under `jq`'s `//` operator.

- Test module imports and process-gate verdict helpers no longer leave Python
  bytecode in writable source checkouts. The test runner fails on remaining
  `__pycache__` directories instead of silently accepting the pollution.
- Process-gate's default test ceiling is 90 minutes rather than 25, allowing
  full suites and database-lock waits; typecheck and lint retain their own cap.
- An old native Stop bundle missing `deps-heavy.sh` still blocks, but now tells
  the user to restart the session rather than retry hook synchronisation.
- Home resolution and related byte-validation helpers avoid runtime locale
  changes that can crash Bash 5.3 when the caller has no locale variables.
  Assignment lint blocks reintroduction; native-pinned SemVer and the guard
  regex wrapper remain explicit, digest-bound follow-ups.
- Managed pre-push hooks resolve the caller's current Docker context before HOME
  isolation when no explicit host or context is set, forwarding only its endpoint
  as `DOCKER_HOST`. Explicit values keep precedence; post-checkout avoids the new
  lookup. Re-adopt on 1.5.3+ to update existing rendered hooks.
- Heavy launcher test hooks use exact-line Bash matching instead of early-exiting
  grep pipelines, preventing broken-pipe diagnostics without changing hook
  output, flag gating or pause precedence.
- Surgical and emergency declarations validate against their canonical branch
  scope on later update pushes, retaining branch/worktree and declaring-commit
  binding. Spec-gate discounts proven whole-path protected imports from both
  floor and cumulative-ceiling counts, with raw/discounted/anchor receipts;
  mixed-file and uncertain cases conservatively retain the full count.
- Rebuild both native companions (T71 rebuild 15, superseding 14) with the
  repaired embedded spec-gate and launcher test-hook inputs, retaining
  source-bound records and the pinned toolchain.
- Pi completion and lifecycle bind to the project's attached release even when
  the management CLI has another release active. Native Pi session verification
  uses bundled stamp and full-verification helpers, not helpers from the payload
  being diagnosed; both native companions are rebuilt for these changes.
- 1.5.3 post-E fixes: the latency recorder waits while a detached postjob's lock
  exists even if its process-identity probe is temporarily unavailable. Saved
  T73a qualification fixtures are regenerated against that producer.
- The local test runner retains its 7,200-second default and permits explicit
  deadline overrides up to 14,400 seconds. Deadline transport no longer prevents
  exact-input verdict reuse; a timed-out run still cannot publish a pass.
- Bash 3 test assertions now fail explicitly, doctor batch-parity fixtures use a
  fixed reference clock, and T45 stage weights reflect the retained runs.
- Gate fixtures isolate doctor HOME/Codex state and npm grammar inputs, disable
  detached Git maintenance before snapshot copies, include the real attachment
  filesystem module in rollout payloads, and join postjobs despite non-UTF-8
  process arguments. The npm fixture change adds isolation and diagnostics; the
  historical full-gate failure's trigger has not been identified.

## [1.5.2] - 2026-11-13

**Highlights.** This release reduces repeated work in read-only doctor, registry
classification, sync and native Stop, and includes the reviewed worktree-create
changes. Existing attachments remain pinned until explicitly adopted. See
`docs/UPGRADING.md` for direct 1.5.0 and 1.4.x upgrade paths.

### Fixed

- Doctor's read-only usage probes no longer write Python bytecode caches to the
  user's home or an inspected library. Attach and detach also avoid bytecode
  caches beside `attachment_fs.py` in a writable source checkout.
- Native detach sends shell-leaf arguments over stdin rather than argv, avoiding
  Linux `E2BIG` for large inputs. Portability and detached-job test fixtures were
  also corrected.
- Owner-batch locale setup uses an external environment instead of a temporary
  locale assignment inside the captured shell path. Qualification fixtures also
  correct the optional checkout helper, split-store expected evidence and
  inherited signal-disposition tests. These fixes do not by themselves establish
  the cause of every prior macOS Bash crash.

### Changed

- **Read-only doctor.** Available owner artifacts are checked together; only
  positive results with matching owner and ancestor identities are reused. Other
  rows follow the existing checks. `doctor --fix` never reuses the batch verdicts.
- **Registry and sync.** Ordinary Git rows are batch-classified; ambiguous rows
  fall back. Sync re-observes the resolver's Git identity at use, and its release
  inventory lookup verifies each release once per sync process. Repair copies
  and emitted command bundles still receive fresh release checks.
- **Worktree creation.** Attach validates donor candidates through the registry
  batch classifier. Candidate identities are re-observed when a slow fallback can
  have changed them; uncertain cases use the canonical checks or refuse. Final
  publication checks and post-Git readiness remain in place. The pre-add shared
  donor/seed verifier, create-release and detach-b work are deferred to 1.5.3.
- **Native Stop.** Default-branch resolution is reused within a verdict and
  decided passes return earlier. There is no spec-gate Stop pass cache; decisions
  are recomputed, including after configuration or attribute changes.

### Development measurements (not release benchmarks)

These are measurements of development revisions, not the final sealed package;
results vary by workload. No new benchmark was run for this release preparation.

- Doctor, one before/after sample each on a Mac with 120 linked worktrees plus
  the main row: **1098.2 → 920.0 s**, identical output and exit status. The
  candidate run's peak one-minute load reached 67.83, so the pair is indicative,
  not a controlled quiet-host benchmark.
- Sync dry-run through the installed launcher on 121 rows: median of three
  alternating runs **34.03 → 27.07 s**; output/status matched. This comparison
  measured the development sync change, not the final package.
- Paired Mac native no-op first-round p50: Claude Stop **822 → 585 ms**, Codex
  Stop **825 → 612 ms**, Pi `agent_before_settle` **850 → 779 ms**. These are
  development builds and fixture events, not a latency guarantee.
- Worktree-create timing was **not measured after the final integrated changes**;
  no release-speed claim is made for that path.

### Known limits

- Read-only doctor's owner-batch proof compares the identities, not timestamps,
  of strict ancestors above `TRELLIS_HOME`. A same-user swap and restore during
  the batch can make a positive verdict describe another tree. Artifact leaves
  and render-context dependencies can also change after batching. This is a
  reporting window, not an atomic integrity audit; `--fix` does not reuse it.
- A nested ACL added after sync's release-inventory prepass can go unreported
  for a row already in sync. Repair rechecks ACLs and content before copying or
  executing; changed releases are refused. Listings and sync are not atomic
  views of concurrent same-user filesystem changes.
- Registry identity proofs fall back for unusual Git layouts, configuration,
  tool shims, coarse timestamps or unavailable safety checks. The older sync
  pin needs an explicit absolute `GIT_CONFIG_GLOBAL` and
  `GIT_CONFIG_NOSYSTEM=1`; otherwise that pin falls back.
- The verified command bundle carries the registry batch program and
  `attachment_fs.py` as manifest-attested data. Some other attachment-repair
  helpers, including `trellis-python.sh` and `owner_verify.py`, still use
  snapshot paths; a changed copied snapshot is refused before execution.

## [1.5.1] - Not published separately; its changes ship in 1.5.2

**Highlights.** The planned 1.5.1 changes, included in 1.5.2, reduce repeated work when switching branches, removing worktrees and adopting a release. They repair upgrade and interrupted-detach problems from 1.5.0, and can reuse a recent passing test result instead of running the same eligible test command again. A worktree is a separate working directory sharing one Git repository. Upgrade directly to 1.5.2 as described in `docs/UPGRADING.md`, “`1.5.0` → `1.5.2`”.

Here, **hooks** are checks invoked by an assistant or Git. An **attachment** is Trellis's managed links and settings for a project or user; its **owner record** tracks those files. **Adoption** switches an existing project attachment to a release. A **symlink** is a filesystem pointer; a **render** is a generated settings file. **Native** means the precompiled program rather than the shell-script fallback.

### What got faster

These are development before/after measurements, not timings of the final published package or promises for another machine. The historical 1.5.1 development asset hashes below are not the 1.5.2 release assets. **N** means timed runs per version; warmups are discarded. **p50** is the median; **p90** is the 90th percentile.

| Operation | Before → after | Machine and conditions |
|---|---|---|
| Claude Code worktree removal callback | p50 **39.65 s → 8.23 s**; p90 **40.47 s → 8.42 s** | Development Mac; hardware model not recorded. N=5 plus 2 warmups per version; separate fresh test environments. 1.5.0 source versus the detach repair. Contended: load average fell from 15.35 to 10.85 during “before”, then to 9.08 during “after”; not a matched quiet-machine comparison or certified end-to-end completion boundary. |
| `git switch` in a linked worktree | p50 **10.47 s → 0.47 s** | Development Mac, 14 CPU cores; hardware model not recorded. One linked sibling; N=5 after 1 warmup. Alternating before/after runs under load average 7.3–10.4. The comparison isolates the branch-switch repair, not the complete release. |
| Security diff check | Median **16.70 s → 12.03 s** | Development Mac, 14 CPU cores; hardware model not recorded. N=3 alternating runs per version, load average 17–21; warmup count not recorded. Same development change range and identical verdict output. ShellCheck, the shell-script analyser, now checks files concurrently, at most four at once. |

Other reductions remove unnecessary work without a final-release timing claim:

- Release adoption verifies each release once within that adoption command instead of repeatedly verifying it in child shells. Explicit `release verify` remains a full check.
- The native launcher keeps directory handles and checks every entry in its verified snapshot by name, avoiding repeated walks through its parent directories. It still checks file identity before reading it.
- Independent after-tool and Pi lifecycle checks run concurrently. Lightweight shell hooks load a small shared helper first; heavier checks load the rest when needed.
- Read-only `doctor`, the attachment diagnostic command, reuses an unchanged checkout-owner scan and release surface plan. Doctor was not re-timed on the final release. A development comparison took **2749 s → 934 s**, one complete run per version, with the same 141 attached rows and identical findings; total registry rows differed (165 versus 189), other tests ran concurrently, and the hardware model was not recorded. This is not a final-release benchmark.
- **Linux, 1.5.0 → 1.5.1 hook events**: one AMD Ryzen 5 4500U laptop (6 logical CPUs, Linux 7.2, Btrfs), N=30 plus 2 warmups per row, rendered fixture events rather than live assistant CLIs, readiness checked only as “no denial”. The 1.5.1 side ran development source `d2718a846` with the x86_64 Linux binary recorded at the rehearsal head (SHA-256 `b099ec1b…`); it predates the final release freeze and is not a final-package timing. The 1.5.0 side's section aborted part-way, so its rows are exploratory. Claude PostToolUse Edit p50 **70.1 → 25.1 ms** and Write **67.6 → 23.3 ms**; Codex PostToolUse Edit **125.5 → 42.5 ms**. **Regression:** PreToolUse Bash p50 **11.8 → 14.0 ms** (Claude) and **11.8 → 14.3 ms** (Codex). Stop has no comparison because the 1.5.0 Stop rows failed readiness, and Pi has no 1.5.0 number because the 1.5.0 native program has no Pi harness.

### Fixed

- **Upgrade and user settings.** The first configure when moving directly from 1.4.x to a fixed 1.5.x release can keep a user-level attachment: it uses the complete shell registrations until the second configure installs the native companion. Identical existing non-hook user settings can be adopted without an extra flag and are restored on detach. Hook arrays and unequal values still require the documented conflict handling.
- **Adopting projects.** Adoption links newly declared missing symlink leaves and records their ownership, including missing parent directories. An existing project file is deferred rather than overwritten; unsafe conflicts refuse. Adoption also starts the attachment-checks job for the new owner, so the next Stop—the assistant's end-of-turn checks—can find the right result. This does not promise that checks have already passed when adoption returns.
- **Doctor false alarms.** Doctor accepts both supported forms of native guard registration, rather than reporting an error solely because adoption could not find the same Claude Code executable.
- **Removed worktrees.** After successful Git removal, the managed removal hook retires the worktree's registry row. If that cleanup fails, it names the command to retry; it does not pretend the worktree still exists or undo its removal.
- **Missing attachment files.** `trellis relink --restore-absent PATH` restores absent owned links, directories and eligible rendered files from their recorded state. A present but changed owned path makes it refuse before creating anything. It is a repair command, not a release selector.
- **Interrupted detach.** Artifact removal and restoration of merged settings use fewer processes while preserving the recovery journal—the private record of completed and pending steps. Removal completion and its phase advance are now one durable write. Recovery also finishes interrupted render claims and cleanup that 1.5.0 could leave stuck. Two older stuck states still need the narrowly checked manual procedures in `docs/UPGRADING.md`.
- **Owner enumeration.** Batched detach validation checks exactly one record for every requested owner file. Empty, whitespace-only or multiple-document files cannot silently disappear from validation. Non-canonical owner paths and repeated paths fall back to the individual checks; malformed records still refuse.
- **Linux attachment checks.** Shell mode checks no longer combine incompatible macOS and GNU `stat` output. A valid stored attachment-checks result is recognised on Linux instead of unnecessarily rerunning the checks. The same probe correction applies to disk-cleanup agent validation.
- **Large spec checks and shell portability.** The specification-completeness check no longer reports a broken pipe on a large changed-file list. Locale settings inside captured shell commands use the crash-safe form on macOS Bash 5.3; skill-size helpers also retain Bash 3.2 compatibility. GNU `stat`, the Linux file-metadata tool, is probed first so failed macOS-style probes cannot contaminate captured mode values.
- **Fresh-process attachment checks.** A child shell no longer inherits a marker falsely saying its libraries are loaded. This repairs false failed adoption checks and a direct attachment entry that could silently do nothing in a custom environment. Unsupported non-Bash or POSIX-mode shell invocation now refuses with a labelled error.
- **Pi read-only turns.** Pi, one of the supported assistant applications, records the checkout state when a prompt starts. An unchanged turn can skip repeated typecheck, lint and test work even in a checkout with earlier edits. Concurrent edits or an uncertain snapshot trigger checks; attachment readiness and other mandatory checks remain.
- **Bounded primer reminders.** The advisory suggesting a reusable project-context summary examines at most 200 reported paths and has a three-second supervision budget. Incomplete scans report a notice; missing Python 3 skips only this advisory with a notice. Ignored files and nested repositories no longer consume an expanded untracked-file scan unnecessarily.
- **Test reliability.** Bash 3.2 assertions now fail when their conditions are false; test drivers load the required helpers before installing fault simulations. Split release tests preserve the reviewed inventory and verify exact Pi link targets and ownership. Rust worktree fixtures use separate Git options accepted by the test fence. Test-run cleanup can remove read-only directories inside a verified, abandoned private environment.

### Changed

- **Reuse of eligible test results is on by default.** The process gate, which checks whether a change is ready to merge or push, can skip an eligible Tests command when its committed files, exact command, gate code, effective toolchain, platform and selected environment values match a recent passing run. The result expires after seven days. Changes to Git refs, general Git configuration and unlisted session variables no longer automatically split results. Other gate checks retain their normal behaviour.
- Reuse is restricted to recognised forms of pytest (Python), Jest/Vitest/`node --test` (JavaScript), Cargo/Cargo nextest (Rust) and Go tests, including supported committed root npm/pnpm/yarn package scripts. Unknown commands, `make`, shell wrappers, command-separating control characters and unsupported options run rather than gaining a reusable result. Old-format results miss once and run again. See `core-rules/skills/process-gate/references/tests.md`, “Verdict reuse”.
- **Conservative input checks.** External settings that replace test executors, custom reporters outside the committed tree, unread subproject configurations, submodules and unsupported tracked symlinks prevent reuse, not test execution. A reporter is code that formats test output and can affect a run. Only runner-specific ignored-directory exceptions apply; there is no universal cache-directory exemption. Some harmless setups therefore always rerun, including directory symlinks, Jest string `projects` entries, Yarn plugins and JavaScript/TypeScript configs mentioning a reporter.
- **Native test preparation.** Source-checkout native tests use private offline Cargo data and independently verify cached dependency archives against the lockfile. Required native stages fail if prerequisites are unavailable; individual native fixtures can explicitly skip, which is not release qualification. Linux local test selection excludes the same macOS-only suites as Linux continuous integration. These are maintainer/test-runner changes; installing the prebuilt release still needs no Rust compiler.
- **Opt out** by merging `"verdict_reuse": false` into the existing `gate` object in `.trellis.json` and committing it. For a machine-wide opt-out, the operator can create `$TRELLIS_HOME/state/gate-verdicts/reuse-disabled` outside an agent session. **Projects relying on `PG_TESTS_BASE`, `PG_TESTS_HEAD` or `PG_TESTS_RECEIPT_FILE` for range selection must opt out.** These variables describe the change range and report what was tested. Generic commands tracked for reuse no longer receive them; the contained local runner and separately selected-range paths keep their existing handling.
- Shell-formatting disagreements from the local `shfmt-check` validator are advisory warnings rather than hard failures. This is not a claim that the source tree has been reformatted.
- Bulk adoption logs default to a fresh private temporary directory, rather than a predictable shared temporary path.

### Security

- Project-command test results live in the guarded Trellis state directory and name a retained execution log whose SHA-256 content hash is checked on lookup. Agent file tools refuse direct edits, including through symlinked parents and hard-link aliases. Shell guards use a conservative read-only command allowlist when a command names the result store or protected Trellis-state paths.
- Recognised test-filter and code-injection environment variables prevent reuse. Forwarded project environment values and their trusted policy are part of the key. External and committed executor settings are checked; permitted committed paths must be tracked and relative. Supported toolchain managers bind the selected executable, not just the manager's proxy program. Native full-battery results also bind the pinned compiler and whether native stages were required by the selected change range.
- An unavailable toolchain identity probe loses reuse, not failure tracking: tests run and a failure still invalidates earlier passes for the same tree and command. Tracked runs register in-progress records before execution; failures invalidate matching passes under a lock, and abandoned runs are resolved as failures at resolution time. An unhealthy store holding old passes is moved aside before a new run; if it cannot be moved, Tests fails without executing the command. If no old passes remain and a fresh store cannot be created, the command may run with a reported store error but cannot publish reusable evidence.
- Linux release checks reject NFSv4 and RichACL access-control attributes and executable file capabilities, in addition to POSIX access-control lists. These are permissions or privileges not fully described by ordinary file mode bits. The NFSv4 behaviour has simulated unit-test coverage, not qualification on a live NFSv4 mount.

### Known limits and residuals

- **Rollback to 1.5.0:** Published 1.5.0 adoption cannot add a missing target-release leaf. In a Linux rehearsal starting with a clean Claude+Codex+Pi attachment, 1.5.1 retired `.agents/agents/luna.md`; configuring back and adopting 1.5.0 returned success but did not restore it, so scoped doctor exited 3. Detach and reattach with the same three harnesses under 1.5.0 restored the leaf and zero-exit doctor in the single-worktree fixture. See `docs/UPGRADING.md` for the exact commands and checkout-group safeguards; never hand-create the link or treat a failed doctor as a verified rollback.
- A reused result is evidence for the **configured command**, not proof of full-project coverage. A committed command can select a package, directory, feature set or even zero Go test repetitions. The gate now prints `Tests: reused: configured command`, not `Tests: full`. No final-release reuse speedup or hit-rate measurement is available.
- The latest focused review confirms the reported reuse repairs; it is not a whole-repository security approval or a final integrated test-battery pass.
- Dependency contents in permitted ignored directories, installed Python packages, external services, time-sensitive data and unlisted environment values can change without changing the reuse key. Committed executable test/configuration code can still depend on external state; the conservative declarative-path checks are not a sandbox for that code. Opt out where these affect correctness; retain uncached release qualification.
- The result store is not isolated from other processes running as your operating-system user. Tests or an agent-written script can still forge a result and matching log. Shell guards recognise command text, not every dynamically constructed path. They can also refuse harmless commands such as `find`, `rg`, `du`, `less`, `file` or Python inspection when a protected path is mentioned. Use an operator shell for necessary state maintenance; do not remove the guards.
- The existing Trellis full-battery runner keeps its separate result store; moving project-command results does not move or newly protect every old gate record.
- Doctor's reused scan is keyed on owner-record changes, not every live artifact it examined. Files and hook authority can change between checking and reporting, especially in a long run. `doctor --fix` does not reuse that scan.
- Adoption adds missing symlink leaves, not newly declared rendered settings files. A release needing a new project render still requires the documented detach/attach procedure with the same intended assistant integrations.
- The primer reminder can miss or misclassify names containing tabs, newlines, quotes or backslashes. Ordinary spaces are supported. Git may internally inspect more paths than it reports before the deadline. Its deadline is not an operating-system sandbox: deliberately detached descendants can escape its process group, and stalled kernel operations can delay cleanup. The unrelated retired rule-proposal hook remains unbounded.
- The qualified full-battery Python wrapper still refuses to start on Linux because its process-containment support requires macOS. Direct Linux runner results are diagnostic, not an equivalent qualified gate pass. The supplied earlier Linux battery contains failures and skips; later focused repairs do not turn that historical run green.
- Worktree removal still takes seconds in the measured fixture; the whole-transaction single-process rewrite is deferred to 1.5.3. Later-development measurements for large-checkout registry, sync and creation work are not 1.5.1 claims.
- Prompt snapshots do not prove that no edit ever occurred: editing and exactly reverting can look unchanged, and a background edit after the final confirmation can miss that turn's checks. The next turn does not receive a valid carry for a mismatching tree.
- Native hooks remain limited to arm64 macOS (Apple silicon) and x86_64 Linux (64-bit Intel/AMD). Intel macOS and aarch64 Linux (64-bit Arm) retain the shell fallback; no new hardware qualification is claimed. Native checks within one event are not individually isolated. The legacy shell re-read override still compares path spellings rather than resolving every alias, as in 1.5.0.
- Native asset SHA-256 content hashes recorded at rehearsal source `da9a4ba27` (recheck against the final freeze before publication): arm64 macOS `43b63d0c1b5ba533d3d52da84f74eef40c287803a6ec05c6c15e0029f7185519`; x86_64 Linux `b099ec1b41ae4a6751d564af062695dd049c91bc06bdb265ee40dfbfc70e2e19`. Final qualification must use the matching shell payload and rebuilt companion; the old 1.5.0 companion does not contain the newly split helpers.

### Upgrade steps

1. Follow `docs/UPGRADING.md`, “`1.5.0` → `1.5.2`”, using the installed launcher and the release remote. Install and verify 1.5.2 before configuring or adopting it.
2. Review test-reuse opt-outs **before the first gate run**, especially for projects using the `PG_TESTS_*` range interface or external state.
3. Configure the machine release, adopt only the reviewed project/fleet scope, then run scoped `doctor`. Restart Claude Code and Codex; reload or restart Pi. Do not edit release payloads or attachment records by hand.
4. For an already interrupted 1.5.0 detach, use the runbook's exact recovery checks; upgrading alone cannot repair every old journal. Keep 1.5.0 installed until verification and any required recovery checks are complete.

## [1.5.0] - 2026-11-10

**Highlights.** Most Trellis hooks now run as one small native program instead of many separate shell commands. This covers Claude Code, Codex and Pi. Every check still runs and still fails closed; the work just happens in one process. Creating a worktree no longer waits for its post-attach checks. 1.5.0 also includes all of the planned 1.4.3 security and correctness hardening, listed further down. Upgrade steps are in `docs/UPGRADING.md` under "`1.4.x` → `1.5.0`".

### What got faster

- **Native hook binary.** A signed, digest-pinned `trellis-hooks` binary ships inside the release payload. It handles PreToolUse, UserPromptSubmit, PostToolUse, PreCompact and Stop for Claude Code and Codex, Claude's UserPromptExpansion, and Pi's post-action, completion and lifecycle events. Session start runs in-process in the launcher. Each event now starts one verified process, where it used to run a chain of bash, jq and Python helpers.
- **Per-event latency.** Measured before/after timings follow after 1.5.0; see "Timings" below.
- **Worktree create.** The donor fast path now works with native settings, and the donor is verified once instead of twice. Create returns as soon as the worktree is attached (see "What changed in behaviour").

#### Timings

Measured before/after timings for 1.5.0 follow after the release. This entry contains no release measurement.

- **Targets (spec 074, not measurements):** tool hooks 20 ms p50, SessionStart 180 ms p50, Stop 75 ms p50.
- **Prototype measurement (not a release result):** during development, a native tool hook took about 19–20 ms, against 72–77 ms for the shell hook it replaces.

### What changed in behaviour

- **Where the native path runs.** arm64 macOS (macOS 13 or later, ad-hoc signed Mach-O) and x86_64 Linux (a static musl binary with no glibc dependency). **Intel (x86_64) macOS and aarch64 Linux stay on the complete legacy shell hooks.** Attach says on stderr that it chose the fallback, and 1.5.0 makes no speed claim for those platforms.
- **Hook inventory.** These registrations go through the native entry:
  - Claude: PreToolUse (`Bash|Skill|Edit|MultiEdit|Write`), UserPromptExpansion, UserPromptSubmit, PostToolUse, PreCompact, Stop, and the user-level WorktreeCreate/WorktreeRemove.
  - Codex: PreToolUse, UserPromptSubmit, PostToolUse and Stop, all through the sealed POSIX adapter.
  - SessionStart, on both harnesses, runs in-process in the launcher.
  - Pi: post_action, agent_before_settle, session_start/compact, and agent_settled/session_shutdown (diagnostics only) go through the binary. Pi's pre-action guards stay in-process in the TypeScript extension.
  - SubagentStop and Codex PreCompact stay unregistered.
- **Shell-form exceptions.** Most native registrations use exec form. Three use shell form, and only to pass the caller's `PATH` along as data:
  - Claude PostToolUse and Stop pass it as `TRELLIS_CALLER_PATH`. Project tools (lint, tests, UI and review checks) search the system directories first, then the caller's absolute `PATH` entries. `git` and `jq` always come from the system. The spec and decision gates use only the system directories.
  - The Claude user-level WorktreeCreate/WorktreeRemove pass it as `TRELLIS_ATTACH_CALLER_PATH`.
- **Worktree create returns once attached.** The post-attach checks job runs in the background. The next Stop or `git push` refuses until it has passed: a pending, missing or failed verdict blocks and is never just a warning. A pending verdict waits up to 60 s, then refuses. A missing or stale verdict, as on worktrees attached before 1.5.0, runs the checks synchronously once, so older worktrees stay pushable. A toolchain-only failure still blocks only the push.
- **Labelled advisories for missing project tools.** If post-edit or Stop verification cannot find a project tool (for example `eslint` or `ruff`), it now prints one labelled advisory line. Before, it skipped the check silently. When `gh` is missing, worktree remove reports `degraded: PR merge check unavailable` and keeps an unpushed worktree.
- **Re-read override.** The re-read guard's escape hatch is now a command: `trellis reread override --session <id> --reason "<why>"`. It writes a private record that lasts 600 s, logs a breadcrumb, and covers only that session. Agents cannot write the record directly; a guard rule denies it. `TRELLIS_REREAD_OVERRIDE` still works on the legacy shell route.
- **Per-event deadlines.** Stop and Pi completion get 300 s, PostToolUse 120 s, and every other event 20 s. The rendered harness timeout is the deadline plus 10 s, which matches the old per-hook budgets.
- **HFS+ and other non-APFS volumes.** Attach no longer fails there. When a volume cannot hard-link a symlink, attach publishes with an exclusive rename instead. If a volume's timestamps are too coarse for the release stamp, the launcher runs the full release verify instead, which is slower but just as safe.

### Known limits

- **Worktree remove is still slow** (tens of seconds; most of the time is the journaled detach). 1.5.0 includes the safe cuts only (about 23% less detach wall time; one `gh` query instead of two). The whole-transaction single-process detach rewrite is deferred to **1.5.3**.
- **Intel (x86_64) macOS is not hardware-qualified in 1.5.0.** It stays on the legacy shell hooks. That route's logic is tested on arm64 macOS with the native target removed, not on Intel hardware.
- Per-member 15 s isolation inside one native event is not in 1.5.0. The event's whole-process deadline still applies.
- On the legacy shell route (Intel Mac), the re-read guard compares override paths lexically, so a symlinked or case-folded alias of the state directory is not caught there. The native and Pi routes resolve real paths.

### Setup changes

- **No Rust toolchain, compiler or host tuning is needed.** The binaries ship prebuilt in the sealed payload, and nothing is downloaded or built when a hook runs.
- The launcher changed. The first hop from 1.4.x needs two `configure` calls, because the 1.4.x configure cannot stage the native companion:

  ```sh
  trellis release install 1.5.0 && trellis release verify 1.5.0
  # Reinstall the launcher from the verified 1.5.0 payload (docs/UPGRADING.md, "Reinstalling the launcher"), then:
  ~/.local/bin/trellis configure --release 1.5.0 \
    --launcher-template "$TRELLIS_HOME/releases/1.5.0/payload/scripts/trellis-launcher.sh"
  trellis release adopt 1.5.0 --all
  trellis doctor
  ```

- Restart running Claude Code, Codex and Pi sessions so they load the new registrations.
- **Roll back** by configuring the retained 1.4.x release and its launcher, then adopting it with the same scope (`trellis release adopt <1.4.x> --all`, then `trellis doctor`). Keep 1.5.0 installed until rollback is verified.

### Added

- **`trellis release remove VERSION [--dry-run | --apply]`.** Deletes an installed release that nothing references any more: its release directory, launcher execution snapshots, their locks and its stamps. The dry-run (the default) lists each with its size and writes nothing. It refuses while anything still uses the version: the active CLI release, an owner record, a registry pin or runtime anchor, a managed Git hook, a project `trellis_version` pin, a pending journal or a running process. It was planned for 1.4.2, which was not released separately; it ships first in 1.5.0. See `docs/UPGRADING.md`, "Remove an installed release".

### 1.4.3 hardening folded into 1.5.0

### Changed

- The 1.5.0 launcher's metadata routes (`--version`, help, `heavy --check` and `heavy --status`) use linear byte-oriented JSON normalization after strict Unicode validation, avoiding quadratic Unicode indexing on Linux Perl. Metadata accepts machine configs up to 32 KiB (32,768 bytes), reads no more than 32,769 bytes, and refuses larger configs with exit 4 before decoding. The diagnostic names the limit, the actual byte count and file, and says command execution is unaffected. This is a named fail-closed metadata-only limit: executable commands and canonical machine-config authority are unchanged. `docs/UPGRADING.md` documents the boundary and recovery guidance.
- Version/help metadata no longer compiles the unused heavy-helper program or loads its Fcntl/MIME::Base64 modules. ASCII metadata avoids loading Encode while retaining every JSON, literal and field check; non-ASCII configs retain the same strict UTF-8/noncharacter rule. Each route now requires only modules it uses: a missing needed module is exit 5, while an unused missing module does not block it.
- Process-gate PR size now warns above 600 countable added/deleted lines and fails above 1200 (subject to the existing new-ADR exception and project overrides). Explicit test paths, fixtures/snapshots, generated files and lockfiles are excluded; both sides of a rename or modification must qualify for the same exclusion. Generated attributes come only from the range base, and `.gitattributes` files themselves always count. Newly added files excluded only by their own marker are reported separately and warn above the size limit. The checker counts text even when Git attributes say binary, treats bare CR as a line break, reports true binaries separately, and warns when binary code changes exceed the soft limit. Binary code includes case-insensitive code extensions (including `.mts` and `.cts`) and files with a shebang on either side. Numstat and blob inspection are batched across the range. Working-tree, local and global attribute overrides are ignored. `pr-hygiene.md` documents the precise rules and their two-step laundering limit.

### Security

- Disk-janitor previews withhold unregistered-worktree sweeps when the registry cannot be read and report unresolvable registry roots; merged-branch deletion does not follow symbolic refs.

- Skill-size resolution recognizes UTF-8 BOM and CRLF frontmatter in the script, Claude and Codex copies. An oversized project Skill can no longer be overlooked in favor of a smaller user Skill solely because its declared name used those encodings; basename-only Skills remain supported.
- Public-mirror lint checks fleet identifiers in path names and underscore-delimited identifiers, and inspects binary-classified content for fleet, proxy and retired-harness tokens. Longer unrelated words remain allowed.
- Public-mirror identity lint no longer exempts a private project when a public project's normalized identifier collides with it; unrelated public identities remain publishable.
- An exported test-only environment variable no longer disables validation of the nightly disk-janitor apply agent. Both installation and agent scanning always run the apply-argument dry run.
- A Codex event without cwd is no longer compared with the hook process's own potentially unrelated cwd. A mismatch actually observed at prompt is still remembered and blocks Stop.
- A configured JavaScript test no longer disappears silently when its selected package manager is absent: Stop blocks with an install remedy, unless the trusted host fast-suite override replaces the detected tests. Projects with no test script and the existing missing-dependencies advisory are unchanged.
- Codex no longer silently verifies an inherited `CLAUDE_PROJECT_DIR` when its event names a different Git worktree and `CODEX_PROJECT_DIR` is unset. The prompt baseline records the mismatch and Stop blocks, including when its own envelope omits cwd. Explicit Codex project selection and subdirectories of the same worktree retain their existing precedence.
- An unreadable project autonomy policy no longer silently discards active preset ceilings and falls back to an unrestricted L5 ceiling. Resolution reports the failure, uses conservative L1 only for non-gating context, and the decision receipt, spec interview and stale-file re-read gates refuse until policy can be read. A genuinely absent policy still uses normal defaults.
- Critical code-review findings are recognized case-insensitively, including `blocker`; unknown severity values cannot mark a diff reviewed. The deterministic fallback no longer loses early AWS keys, private-key headers or debugger findings to SIGPIPE on large diffs, or suppresses a real credential because a separate comment or expression contains a placeholder or environment reference.
- The Claude and Codex Stop verifier now blocks in the harness's own protocol when `jq` or its required dependency library is missing, rather than returning a non-blocking error. The explicit `TRELLIS_NO_JQ_DEGRADE=1` escape still works. A repeated active Stop does not re-block on these infrastructure faults; the same loop guard applies to decision receipts. When the system Perl JSON parser is unavailable, an isolated trusted Python parser handles full Stop envelopes before the minimal-envelope fallback.
- Re-read protection no longer credits a failed Claude edit when an object response contains `is_error` or `tool_use_error` without an `error` key. Codex now protects an existing destination of an `apply_patch` rename as well as its source, and blocks if its action normalizer is missing. New destinations, successful edits and already-read files remain permitted under the existing warn budget.
- The L4/L5 decision-receipt Stop boundary no longer treats a failed `git status` as a clean turn. Missing or unreadable receipt libraries and missing `jq` now block using each harness's Stop protocol rather than returning a non-blocking error; the explicit `TRELLIS_NO_JQ_DEGRADE=1` escape remains unchanged. Clean read-only turns and lower autonomy levels still pass.
- The unregistered `propose-rules` hook refuses L5 persistence when its preset ceiling cannot be verified, including malformed policy, missing runtime or missing preset definitions.
- The unregistered `propose-rules` hook screens quoted JSON credential keys, `SECRET_KEY` variants, Stripe keys and PGP private-key headers before emitting or persisting proposals in either hook tree. Its earlier camelCase and joined-key coverage is retained, and empty credential examples still pass.
- Pi rejects non-builtin tools registered as `read`, `edit`, `write`, or `bash` instead of applying native guards to an untrusted implementation. Real built-ins and the guarded user shell remain supported.
- Qualified Skill resolution checks the named plugin's cache or marketplace root before falling back to an unrelated bare suffix, and the pre-load guards check declared-name competitors when a winning directory declares a different name. Exact identities and cache precedence remain authoritative; unrelated plugin names and correctly named project overrides remain allowed.
- Skill discovery no longer silently drops a root whose path cannot be represented safely. Enumeration refuses, and invocation refuses a matching basename or declared name; unrelated and unknown skills remain allowed.
- At L4–L5, the spec gate requires a complete branch token in `decisions-log.md`; an entry for a longer or prefixed branch no longer satisfies another branch's interview requirement. Plain and Markdown-wrapped branch names remain supported.
- The spec gate classifies renamed paths by their destination when counting changed lines. Moving an excluded document into feature code can no longer hide its edits; ordinary renames still count only their changed lines.
- The spec gate's protected-branch exemption uses the diff resolver's base-side default-branch authority, not `template.branch` from the branch under test. A feature branch can no longer exempt itself by editing its own policy.
- The mandatory spec gate blocks when its core cannot load, a required function is missing, or the verdict fails or has an unknown shape, instead of treating an absent verdict as a pass. Documented advisory verdicts and Stop-hook re-entrancy remain unchanged.
- Skill size guards recognize declared frontmatter names with CRLF, a UTF-8 BOM, or padded fences, so a lower-priority small skill cannot hide an oversized declared-name match.
- Skill invocation guards refuse matching events when their project or home directory cannot be inspected, rather than silently allowing them. The slash guard also uses Claude's blocking exit 2 when `jq` is missing; unrelated events still pass when the parser is available.
- Release removal refuses when attachment-owner, managed-hook, journal or adoption namespaces cannot be searched or listed, rather than treating an inaccessible namespace as empty. Runtime-anchor, project-config and unavailable-owner lookups also distinguish absence from traversal failure. Stray non-record files such as `.DS_Store` beside record directories do not block removal; links and unreadable records still refuse.
- Release verification and the stable launcher now resolve intermediate symlinks when checking payload links, refusing chains that leave the sealed payload while retaining contained chains.
- Full release verification, release listing and the stable launcher now inspect ACL entries explicitly, including when macOS displays an xattr marker instead of the ACL marker. An unreadable ACL scan is refused; a harmless xattr without an ACL remains allowed.
- Release-store and launcher Python control programs now run in isolated mode, including record hashing, snapshot copying, atomic publication and verified bundle assembly. A `hashlib.py`, `json.py` or other module in the invocation directory can no longer run before verification or supply its digest.
- Machine configuration validation now requires exactly one JSON object. A preceding invalid document can no longer be hidden by a valid final document and then contribute extra fleet values.
- Release payload construction and verification now use repository-root paths even when invoked from a subdirectory, and refuse an exclusion list with no files. Previously an unfiltered payload could be built and accepted from a subdirectory.
- Machine-home lock recovery no longer treats an unsignalable holder as dead when `ps` is unavailable. It reclaims a lock only when a separate isolated probe establishes that the PID is gone; an unavailable or indeterminate probe leaves the lock held and names the missing or failed `python3` probe.
- Registry validation now enforces every global checkout and root ownership invariant instead of only the discovery-ignore check. Registry files and project manifests must each contain exactly one JSON document, and project IDs cannot contain newlines; a later valid document could previously hide invalid state.
- Attachment claim-namespace checks now refuse if the parent directory cannot be listed. Both the shell and Python transaction paths previously treated a failed listing as proof that no foreign claim existed.
- Generated Git pass-through shims now fail the Git operation when their `previous-hooks-path` record is missing, symlinked, unreadable or malformed, rather than silently skipping the project hook. An empty recorded path and a missing or non-executable prior hook still succeed.
- The pi web-search installer refuses an unreadable block list and refuses removal when it cannot inspect the extensions directory, rather than reporting success without the required check.
- Trusted-Python absence probes run their resolver and filesystem check in a clean child, so exported Bash functions cannot forge the interpreter decision.
- Pi hook dispatch requires exactly one decision followed by a complete terminal record bearing a fresh per-call nonce; missing, mismatched, extra or truncated output denies, even when Pi reports a signal-killed dispatcher as exit 0. Killed processes and invalid or signal exit statuses also deny before parsing stdout. A warning or allowance printed before SIGTERM could previously let the action run. Clean completed warnings and existing denial paths are unchanged. Upgrade the attachment to the fixed release (`trellis upgrade VERSION --project ID`, see `docs/UPGRADING.md`), then `/reload` or restart pi. The managed `.pi/extensions/trellis.ts` points into that runtime, so no npm add-on or user-installed `trellis-bash-guard.ts` reinstall is needed for this fix; refresh any manually installed copy of `trellis.ts` from the fixed release before reloading.
- `security-gate` baseline reports cannot be redirected outside the project by local configuration or an audit-directory symlink. Absolute audit paths, `..` path segments and an unsafe configured `SECURITY_GATE_PROJECT_NAME` are refused; the name rule applies to a configured name only, and without one the repository directory's basename is used as before, spaces, `+` and non-ASCII included. Directories are resolved and checked before descendants are created. Report symlinks are refused and report files are atomically replaced, keeping their umask mode, so hardlinks cannot overwrite outside files. A same-user process that swaps an audit directory for a symlink between the check and the write is not defended against.
- process-gate's Security adapter now runs only the security-gate sibling of the executing payload; if that payload is missing, it fails and names the missing path rather than running a gate from the scanned project's `.claude`, `.agents` or `core-rules` tree. Before running the installed gate, it resolves its actual location and checks its engine, OSV wrapper, baseline validator and optional diff-base helper, as well as the adapter's common helper and that helper's own diff-base; any link chain through the scanned project is refused. External helpers are vetted before use. The installed-payload link guarantee applies to adapter-invoked diff runs: direct diff, baseline and red-team entry points do not preflight their payload-file links, and red-team report paths are not contained (a committed report or `audits` symlink can direct its narrative outside the project); both are deferred to 1.4.3. External engines and helpers remain vetted in each mode. For development, a Trellis source checkout explicitly invoking its own adapter can run that checkout's sibling source gate, including on a self-scan; the gate is not discovered from the scanned project root.
- `security-gate` resolves scanner executables, timeouts and gate-invoked helpers outside the scanned project, checking every symlink component by filesystem identity and verifying script shebang interpreters, including `env` lookups on the sanitized PATH. A project-local fake Semgrep, Gitleaks, Garak or timeout could previously run during a baseline; symlinks into the checkout also affected diff and red-team helpers. Unsafe candidates fail closed with their name and path. External scripts with native shebang interpreters remain supported, including Homebrew's Python-script Semgrep; a script shim used as a shebang interpreter is refused because it could select a project-owned executable. Python parsers still require a vetted native interpreter. Project autodetection locates a `.git` ancestor without first executing Git from an unknown checkout. The baseline's version probes use checked paths rather than bare names, and its local config is parsed as allowlisted literal data rather than sourced as shell. Tracked `*.cdx.json` and `*.deps.json` dependency inputs also prevent an OSV exit-128 no-sources run from being reported not applicable.
- `security-gate` baseline: a scan whose engines failed no longer reports a clean tree. With every scanner exiting 42, `run-baseline.sh` wrote "clean current tree" and exited 0 (audit 2026-11-02, P01). The baseline JSON now records each engine as `ok`, `not_applicable`, `failed` (with its exit) or `invalid_output` under `engines`, with `complete` true only when all are `ok` or `not_applicable`. Otherwise the narrative verdict is **incomplete** and the run exits 2. `lib/semgrep.sh` now exits 2 when semgrep exits non-zero or its JSON does not parse; before, it used the partial output and exited 0, the Semgrep error discard first recorded in `decisions-log.md` on 2026-10-10. It now also counts Semgrep's `errors` array, which it ignored at exit 0: a Timeout, or any other error, leaves the stage incomplete with its partial findings kept, and the narrative says why. Baseline treats shell parse errors as incomplete too: it does not run ShellCheck. Diff mode exempts shell parse errors only when its ShellCheck stage is enabled; when ShellCheck is disabled, those errors block. For the diff exemption, a shell file is `.sh`, `.bash`, or a name with no `.` at all and a shell shebang; a shell shebang on a file with another extension does not qualify. `lib/garak.sh` completes only on a report with an attempt record and a completion record after the last one; a report cut at a record boundary, such as one holding only its start record, parsed and was taken for a clean run. It now also reads garak's real report format (checked against garak 0.17.1): it rejected every real report, because attempts are written at status 1 (started) and again at status 2 (evaluated), and it took status 1 for a probe success. A finding is now a status-2 attempt with a detector score of 0.5 or more (garak's default threshold), and an attempt started but never evaluated leaves the stage incomplete. The report is validated in record order as one run: each UUID must be started then evaluated exactly once with the same identity, and an orphan or repeated evaluation, a reused UUID, a second run or init, a completion for another run, or any record after the completion except garak's digest is rejected. An evaluated attempt with no non-null detector score (a skipped detector's `{}`, an empty list, or a failed detector's `[null]`) is not coverage: the stage is incomplete and names it, while real hits are kept. In a baseline, `lib/osv.sh` now needs a scan receipt for every tracked lockfile it reads (the lockfiles diff mode names); `{"results":[]}` at exit 0 with nothing scanned was a complete, clean baseline. A new engine status, `not_applicable`, counts as complete: OSV takes it only on osv-scanner's own proof of a failure-free no-source run: exit 128, no stdout, nothing extracted, no receipt, no stderr beyond its progress lines and "No package sources found", and no known dependency file tracked (a filename list can only hold the stage incomplete). Real osv-scanner 2.6.0 ends a failed extraction (a malformed SBOM) the same way, after an `Error during extraction` line; that, and any extraction, read or walk error in a baseline scan, is incomplete with the line as its reason. A baseline needs osv-scanner 2.x, the dialect that reading is qualified on; any other major version is incomplete ("unsupported osv-scanner version for diagnostic parsing"). The narrative lists it. `web-rag-llm` with no Garak target still gets an incomplete baseline. Diff mode now reads that state before it uses a baseline: `complete: false` BLOCKS, on the empty-range path too, with a `Baseline:` row and a line saying why; a committed incomplete baseline under a docs-only change returned MERGEABLE/0 before. A pre-1.4.2 baseline keeps its behaviour and the row says its completeness is unknown. One schema check, `scripts/lib/baseline_state.py`, now decides completeness for diff mode, red-team mode and the adapter: the engine set the baseline's profile runs, status/exit pairs that match, and `not_applicable` only for osv-scanner at exit 3; a baseline that says `complete: true` but breaks it BLOCKS. process-gate's `check-security-diff.sh` fails a passing verdict that does not carry one complete (or pre-1.4.2) `Baseline:` row, as that validator judges it, run with `-I` under a python3 vetted like run-diff's (never one inside the scanned project) and accepted only on its exact `baseline-row: accepted` line. Security-gate's Python parsers and the adapter now resolve python3 through `sg_resolve_python` (`lib/engine.sh`): a shim found on PATH, such as pyenv's `#!/usr/bin/env bash` shim, is asked once, from `/` under `env -i` with only a sanitized PATH, HOME and LANG=C (so no `PYENV_VERSION`, `PYENV_HOOK_PATH` or other inherited variable reaches it), which binary it runs, by executing the resolved file rather than its lexical path; that binary must be a native ELF or Mach-O executable outside the project and is what runs. Project containment in `lib/engine.sh` is now by filesystem identity (device and inode), so an alternate-case spelling of the project on a case-insensitive volume is still the project. The checkout's `.python-version`, hooks or `.tools/bash` could otherwise choose the interpreter, and red-team mode prints the baseline's completeness and passes it to its reasoning input. `run-baseline.sh` and `run-redteam.sh` now resolve python3 outside the scanned project and run every parser isolated (`-I`); their heredocs ran with the cwd on `sys.path`, so a `json.py` planted in the scanned repository was imported. Both also clear `BASH_ENV` and `ENV` and run their scanner and LLM wrappers with `bash -p`: an inherited startup file could create a wrapper's output and exit 0 before any scanner ran.

### Changed

- Anti-slop runs patterns not covered by installed native engines alongside those engines, so enforced profiles can reject additional findings; native-covered patterns retain the native rules' suppression semantics.

### Fixed

- Hooks in the default `.git/hooks` keep running after attach (spec 074 T68). With no previous `core.hooksPath`, attach pointed it at the managed dispatcher and any executable `pre-commit`, `commit-msg`, `post-merge` (git-lfs) or other standard hook there silently stopped firing. Attach, relink and release adoption now shim each regular executable hook in `<common dir>/hooks` with a default-dir shim that resolves it at run time; symlinked hooks and `*.sample` are never shimmed, and recorded-predecessor shim bytes are unchanged. Default hooks are shimmed for a release whose library expects them, so a rollback or an attach at an earlier release writes none; `release adopt` adds them. The hook digest memo moves to schema 2 with a `default_shims` map, `doctor --fix --adopt-husky` replaces default shims with husky's, and detach still leaves `core.hooksPath` unset. A default hook now runs with the prior-hook environment contract (caller `PATH`, `HOME`, `TMPDIR`, `GIT_*`, `DOCKER_HOST`; nothing else), as recorded-predecessor hooks already do.
- `trellis bench` git-worktree-add now detaches each attached worktree before removing it, so every run after the first no longer exits 3, and a teardown failure fails the bench and keeps its sandbox. The 30-run repeat test is on a new slow tier: it runs only with `TRELLIS_SLOW_TESTS=1`, which the weekly full battery sets (spec 074 T54).
- `trellis release remove --apply` now refuses with exit 4 and preserves every release entry when reference namespaces, hook sidecars, runtime paths, registry projections or process records cannot be inspected. Linux `/proc` ENOENT is benign only for a demonstrably vanished, zombie or dead PID or a descriptor closed between listing and readlink; per-PID EACCES/EPERM skips and counts that process, while other probe failures and an unreadable `/proc` root refuse. A rerun immediately finishes a single interrupted removal stage with a private, valid, current-user owner record and a provably dead PID, even when no installed release, snapshot or stamp remains; live, unknown or ambiguous ownership still refuses. On Linux, finishing a removal now enumerates the pinned stage through a fresh directory description after sizing, so execution snapshots moved into the stage are not missed and left behind with `Directory not empty`.
- `trellis release remove` on Linux no longer refuses every removal. The `/proc` process check treated each PID it could not read as could-not-answer, and no unprivileged user can read root's `/proc/1/fd`, so every removal exited 4 ("cannot check for running processes: /proc/1/fd is unreadable"). The check now covers the invoking user's inspectable processes only, since a release lives under that user's `TRELLIS_HOME`. A PID whose `/proc/PID` another uid owns, root included, is skipped and counted. Reading another process's links needs ptrace-read access, which Linux refuses whenever credentials, capabilities or dumpability differ, even for the same uid (`systemd --user`, ssh-agent, sshd-session on the Linux replay host). So an EACCES or EPERM on the PID directory or any of its entries (fd, cwd, root, exe, a descriptor link or maps) skips that process too, and stderr lists each by pid and comm. Residual: a process the kernel will not let us inspect can still use the release. A normal process of this user, including every one Trellis launches, is always readable. Any other error still refuses (exit 4), as does an unreadable or unlistable `/proc` root, and a PID that exited between listing and reading, or a descriptor that closed between the fd listing and its readlink (busy desktops hit this), is benign. The macOS `lsof` snapshot has the same scope: it is now read with `-Fpun`, and records of other uids are skipped and counted, while stderr, a process record without exactly one uid field, and a snapshot with no path of this user's still refuse.
- `trellis release remove` on Linux no longer refuses every removal while a zombie or exiting process of the invoking user exists. Once a task drops its filesystem and memory context, reading its `/proc/PID/cwd`, `root` or `exe` link gives ENOENT while `/proc/PID` remains, and the check took that as could-not-answer (exit 4, "cannot check for running processes: /proc/PID/cwd is unreadable"); a terminal or IDE that leaves a `<defunct>` child blocked removal until it was reaped. On ENOENT the check now reads `/proc/PID/stat`: a PID whose stat is gone, or whose state (the field after the last `)`, so a command name containing `) Z` cannot fake it) is `Z` or `X` with no other thread left in `/proc/PID/task`, has exited and is not a holder. EACCES or EPERM on that stat or task listing skips and counts the PID, as on its other entries. A live process with an absent link, a zombie thread-group leader whose other threads still run, a malformed stat, and any other error reading the stat or task still refuse. A process caught between dropping its memory or filesystem context and becoming a zombie still shows a running state with its links gone; the check re-reads its stat and the link over a bounded window (four retries, 150 ms in all) and treats it as exited once it turns `Z` or `X` or vanishes, checks a link that resolves, and refuses only if it stays alive with the link gone. A kernel thread (`PF_KTHREAD` in the stat flags) has no executable and is not a holder. Before, these made `release remove` flaky on a busy Linux host.
- `trellis release remove` ignores a stray file beside the record directories of `state/attachments` and `state/git-hooks`, such as the `.DS_Store` Finder leaves in any directory it opens. Before, it was walked as a checkout directory and made every removal refuse (exit 4). Only a regular file whose name is not a record (`*.json`, `release-payload`) is ignored; an unreadable record, a link or any other entry there still refuses.
- `trellis release remove` matches references ignoring ASCII case. On a case-insensitive volume (the macOS default) a runtime anchor, hook sidecar, journal path or process path spelled `Releases/1.0.0`, or an owner record, registry pin, project pin or `active_cli_release` naming `1.0.0-RC.1`, is the same release, but a byte comparison ruled it out and the release was deleted. A case-variant match now refuses on every volume.
- Doctor warns with the affected path when a user skill root cannot be read or searched, instead of reporting the harness skill roots clean.
- Disk janitor reports pi worktrees whose parent repository cannot be checked as candidates, naming the parent, instead of labelling them reclaimable orphans. That unknown verdict does not enter the pi-worktree delete path; a parent proven absent under a readable directory remains reclaimable.
- Legacy doctor now fails when `registry.md` is missing, unreadable or lacks a valid active-project table. Valid empty registries and all-blacklisted fleets are reported as no projects checked rather than healthy; ordinary active projects are still checked.
- Disk janitor now excludes every registered worktree from unregistered-worktree sweep and dehydration, including rows skipped from scan targets for a non-canonical root. It compares physical roots and persisted worktree IDs across fleets, and rechecks registry ownership under lock before mutation.
- Skill-name discovery now reads at most a 4 KiB frontmatter prefix plus one boundary byte per manifest. Frontmatter without a complete closing fence in that prefix falls back to the directory basename, avoiding unbounded reads of oversized single-line manifests.
- An unreadable LaunchAgents directory is now reported as uninspectable and blocks disk-janitor agent installation, rather than being mistaken for an empty directory. The diagnostic does not suggest unloading or renaming the directory.
- Disk janitor no longer treats an unsearchable Trellis state directory as proof that there are no attachment owners. The shared owner-set probe now fails closed while still accepting a genuinely absent state directory under an accessible home.
- Doctor and disk janitor now distinguish an unreadable or unparseable `turbo.json` (or missing `jq`) from scoped outputs. The recurrence checks warn with the file and diagnostic instead of reporting a clean result; they remain advisory and do not alter cleanup decisions.
- Disk janitor now treats release-staging reap refusals as failures and reports bytes from the actual removal receipt, not the planned total. If the receipt is unavailable it reports the reclaimed amount as unknown.
- Disk janitor's pi-worktree removal check now keeps worktrees containing ignored local data, which `git worktree remove` would otherwise delete even when tracked and untracked files are clean.
- Disk janitor's Claude Code worktree sweep binds merged-branch deletion to the merged PR's head commit rather than its branch name. Newer commits, reused branch names, an unavailable PR head and checked-out or changed refs are kept; the branch deletion compares the proved tip atomically and cleans up its Git config. Squash-merged PRs still qualify when their head contains the local tip, and the existing unmerged/no-unique-commits path keeps the branch.
- The disk-janitor LaunchAgent installer refuses to load its nightly apply agent when the janitor script is missing or not executable; the agent scan reports that unverified state as degraded instead of a match.
- `trellis doctor --fix` no longer clears unrelated row errors after a successful runtime relink. A failed attachment check, for example, still makes the summary and exit status fail even when the runtime repair itself verifies.
- Disk janitor's worktree cleanliness gates now explicitly enumerate untracked files, even when Git's `status.showUntrackedFiles` is set to `no`. The broader reap gate also sees ignored local files under that setting, so it does not treat a worktree containing local data as clean.
- Anti-slop fails an enforced or unknown posture when `jq` is unavailable instead of reporting an unrun scan as n/a. Off remains n/a; advisory remains n/a but explicitly says the scan did not run; malformed posture remains an advisory warning. The posture-only fallback uses a vetted system interpreter, not a project or caller-PATH Python.
- Anti-slop no longer misses Python casts and module patches or TypeScript `any` signatures merely because the native linter runs successfully. Strict mypy's `unused-ignore` finding is retained for bare ignores but not coded ones; the documented coverage gap for a module-level ignore remains. A failing native-output parser now restores the full pattern lane instead of silently suppressing native-covered patterns. Git no-prefix or external-diff configuration can no longer hide added lines, and a `SAFETY:` comment separated by unchanged code cannot suppress a later hunk.
- Process-gate warns and reports partial auto-detected tests when a mixed-language project has additional detected suites that were not run. A declared project-wide `PROCESS_GATE_TEST_CMD` remains authoritative.
- Commit-message hooks no longer exempt authored text merely because it starts with a Git-generated prefix. Merge, revert, autosquash and `git am` subjects require matching Git context, in both standalone hook templates and the repository checker. PR-range checks accept real merge commits and verified standard reverts while rejecting landed autosquash subjects.
- Process-gate scalar overrides now replace earlier array values from the other harness instead of retaining stale array elements.
- PR-size accounting exempts exact lockfile basenames, not arbitrary filenames ending in a lockfile name.
- Mirror preseal checks binary content and bare home paths for private paths, including those after punctuation, inside URLs and in nested, quoted or escaped-space paths. Invalid UTF-8 cannot hide home paths or routable IP literals, Unicode usernames remain detectable, and punctuation-only placeholders are not usernames. The previously pinned relative route, glob and variable forms remain allowed without exempting other home names; an ambiguous quoted command ending in a home-like segment is a known fail-closed false positive.
- The disk janitor build guard recognizes more bundlers, Node options with values, implicit builds and project builds launched from global, cached, symlinked or relative paths by their process cwd; an unavailable cwd fails closed and identifies the process and project. Unrecognized Node options cannot hide later build markers. Recognized tools default to busy except explicit non-building forms, so a busy or uncertain project is skipped for that scan rather than waited on.
- Shell-tree enumeration fails on traversal or shebang-read errors and recognizes CRLF shell shebangs; excluded eval and worktree subtrees are pruned rather than traversed. The test runner also refuses to run or list stages if its suite enumerator cannot be loaded.
- The gate-inventory guard now protects suite-coverage setup and other non-test content, including redefinitions appended to an added test's closing brace on a separate or shared line, while allowing blank separators around added tests. It recognizes non-ASCII protected paths and rejects extra payload-scan edits even when their contents look like diff headers.
- Foreman branch acceptance understands the gate's advisory jq-unavailable notice and partial-test scope, while still rejecting partial-test warnings.
- Conformance checks now inspect absolute checkout references and path-bearing commands, and refuse unreadable or NUL-bearing documents instead of reporting an unscanned file as clean.
- The decisions-log validator rejects unclosed fenced blocks or HTML comments instead of silently passing entries hidden to end of file, and checks hash-prefixed lines that are not Markdown headings.
- Stop verification rejects unreadable, non-regular, truncated or malformed cached index-flag records instead of treating them as an empty change set. Valid flagged and unflagged caches remain reusable.
- UI verification filters changed filenames in one pass instead of launching grep for each path, while retaining escaped control-byte matching and advisory behavior on inspection failure.
- Index visibility checks filter ordinary tracked entries in one process instead of running a shell loop for every file. Stop shares the candidate scan during one evaluation, invalidating it when the index identity changes, capturing flags independently of sparse-checkout configuration, and rechecking sparse-file presence each time. A Perl-free fallback keeps unflagged repositories usable, and flagged-file checks retain their existing safety behavior.
- Preserve the existing `test` check ID in durable JavaScript execution receipts. The hook parity, Codex no-jq output-contract and guarded-library inventory tests now match the hardened hook behavior.
- UI verification now uses a separate session-scoped prompt baseline to detect UI changes committed before Stop, even after the DoD verifier consumes its own baseline. A blocked UI check keeps that state for retry; unavailable state produces an advisory. Retained UI baselines are capped at 64 entries and 24 hours; eviction, stale state or concurrent writes are treated as unknown, never as a complete turn history. Unarmed projects retain the legacy worktree-only check.
- Turn baselines and Stop verification no longer miss edits to tracked files marked `assume-unchanged` or `skip-worktree`. They inspect a private index copy, including same-size edits, without changing the real index; clean flag toggles and expected sparse-checkout absences remain non-edits.
- UI verification now detects tracked and untracked UI paths containing non-ASCII characters, quotes, backslashes or other bytes that Git would otherwise quote in line-oriented output. Non-UI paths still skip visual verification.
- Code-review thresholds and payloads now include staged files before the first commit and untracked files across the whole worktree, even when launched from a subdirectory. NUL-delimited enumeration also preserves non-ASCII, quoted and other unusual untracked paths, so a completed review does not certify a tree while silently omitting those files.
- Per-edit ESLint verification finds supported `.cjs`, `.mts` and `.cts` flat configs and configs in the edited file's workspace. It runs an installed local or hoisted ESLint even when `npx` is absent; repo-wide Stop lint recognizes the same flat-config extensions. Files without an applicable config remain unlinted.
- Stop receipt detection now includes both sides of staged and unstaged renames and staged files in an unborn repository. An unreadable Git change list no longer looks like a documentation-only change; genuine documentation-only changes remain exempt.
- Claude and Codex Stop verification now run every detected fast test suite in mixed JS, Python, Rust and Go roots instead of letting `package.json` shadow the other languages. These suites run serially with Cargo build checks to avoid shared-fixture conflicts. The trusted host `stop_checks.fast` override still replaces the detected suites. A local ESLint executable is no longer dropped when its version probe fails: lint still runs, the failure is disclosed, and that Stop cannot reuse a pass receipt.
- The process-gate no longer treats `no-verify` in a commit subject as proof that hooks were bypassed. Git reflog does not record invocation flags; the bypass checker and aggregate verdict now say they cannot verify hook execution post-hoc. Authenticated hook-run receipts remain future work.
- Process-gate PR size counts lockfile lookalikes and edited code renamed into a lockfile as code, subtracts lockfile changes from the same rename-aware diff as the total, and rejects malformed size thresholds instead of silently skipping them.
- The process-gate requires a changelog for deleted code and code paths Git would quote. ADR references must resolve to tracked regular ADR files at the gated head; unpadded numbers, optional `ADR-` filename prefixes, and literal paths to date-named ADRs remain usable, but directory README and template files do not qualify.
- The process-gate secrets scan checks the complete new blob of a Git-binary diff for the same byte patterns as text, instead of reporting every binary as incomplete or passing it unscanned. An unreadable blob fails closed; benign binaries pass. An empty allowlist pattern or a missing colon no longer exempts matching findings.
- The process-gate inspects linked Husky directories and hook files, recognizes `exit 0` short-circuits after leading comments and no-ops, and refuses unverifiable sibling attachment owners, including malformed schemas, missing hook-enable flags and mismatched worktree identities, instead of treating them as unmanaged Git hooks. Valid linked hooks, no-ops followed by real checks, and disabled owners remain allowed. Checker and aggregate output identify short-circuit detection as a heuristic.
- Bypass override-trailer warnings survive large commit messages rather than disappearing when an early-exiting grep gives Git SIGPIPE. The advisory analyze gate also resolves touched spec paths with Git-quoted characters instead of reporting that no spec was touched.
- Anti-slop's TypeScript fallback detects wrapped `any` parameters in simple named function declarations when their added lines include the declaration. Diff gaps reset signature context so unrelated object properties do not become findings.
- Anti-slop's enforced Python fallback catches wrapped `Any` parameters with trailing comments without flagging typed assignments.
- Anti-slop's enforced Go scan no longer lets a checked assertion suppress an unrelated unchecked assertion on the next line; the checked assertion remains exempt.
- PR-base recording skips commands with unquoted command or process substitution inside PR flags rather than overwriting the wrong branch's cache; literal quoted text, ordinary redirection and substitutions in later commands remain supported.
- Pi web search rejects streams that end without a `STOP` completion or report a non-completion reason, rather than presenting partial answers as complete.
- Worktree creation records pending population before adding a checkout; retries refuse an interrupted population or likely unpopulated index without resetting user files. Failed adds clear their marker when the target is absent, and stale empty markers for removed targets can be retried under a per-path creation lock. Registered-project retries restart a missed sync while avoiding a duplicate running sync.
- Worktree removal reports inaccessible paths as failures instead of claiming they are already gone.
- Worktree removal now distinguishes a genuinely absent owner record from an owner lookup error or an incomplete record, keeping the worktree rather than orphaning its attachment.
- Worktree layout refuses empty, malformed or structurally invalid local registries rather than treating registered projects as unregistered.
- Worktree removal inspects ignored regenerable directories for nested `.env`, `.env.*`, and `*.db` files, and keeps the worktree if inspection fails. Ordinary regenerable build files remain removable.
- Project migration rechecks snapshot state before each forward action, refuses a newly created portable manifest instead of overwriting it, and keeps verified pre-action file backups that rollback restores. A change between the final check and rename/unlink, or a write through an already-open file descriptor after backup, can still race; cooperative writer locking remains follow-up work.
- Worktree migration keeps recently missing worktrees with a repair hint rather than immediately pruning their Git administration. It passes the repository's `gc.worktreePruneExpire` (default `3.months.ago`) explicitly to Git; `--prune-recent` opts in to immediate pruning and is shown in the plan. Before pruning, it compares Git's full dry-run with the plan and refuses unlisted admin entries, including corrupt entries hidden from `git worktree list`. A checkout moved outside the scanned roots for longer than the expiry can still be pruned; repair it before then.
- Worktree migration stops and exits non-zero when a journal append fails instead of continuing to later steps or entries and reporting success. The current journal records completed steps rather than write-ahead intent: a step that completed immediately before the failed append may still be unrecorded and needs manual inspection; a durable write-ahead recovery protocol remains follow-up work.
- Worktree migration now refuses to plan, prune, move or revert when attachment-owner records or their directories cannot be read or validated. A corrupt record no longer disappears from the owner inventory and exposes an attached worktree to pruning or an untracked move.
- Worktree migration now holds a checkout when Git index flags hide tracked edits from `git status`, instead of classifying it as clean and potentially removing it. Unchanged flagged files and absent sparse-checkout entries remain eligible for the normal classification.
- `trellis release verify` without a version and release listing now distinguish a genuinely absent or empty store from one that cannot be searched or listed. An inaccessible store no longer reports a clean result.
- Previously released Git pass-through shims are recognized by their exact per-hook digests. Adoption, upgrade and relink replace them with the current shim, while detach removes them; modified shims are still refused.
- Hook and merge-gate sync pass their verified snapshot to relink, so repairing a project with a previous hooks path works without caller-supplied payload variables. The post-checkout verifier includes the trusted Python helper among executed files.
- `trellis skills import` validates each skill's harness configuration and all import names before moving sources or removing copies. Malformed configuration, a collision with the last release skill name, and duplicate arguments previously could be detected only after mutation or not at all.
- Inheritance planning and donor fast-path preflight check expanded user skill links and renders for duplicate harness exposure and project shadowing. They retain the exemption for manifests that predate the project-shadow contract and ignore absent optional renders.
- Attachment no longer treats a file as project-authored when comparison with its canonical payload fails. Such a file stays in preflight and is refused instead of being silently deferred.
- Detach and recovery refuse unreadable owner or pending-journal inventories, symlinked owner records, and unparseable detach journals instead of reporting an incomplete inventory as already detached.
- Attach refuses a pending group-adoption marker even when it is a file or dangling symlink, matching the artifact-refresh guard.
- Donor fast-path attachment treats a symlinked project `CLAUDE.md` as absent, like the full planner, so `AGENTS.md` uses the release fallback instead of following a project-controlled symlink.
- Hook rollout and Claude/Codex hook sync reject explicitly empty project selectors instead of silently widening a scoped operation to the whole fleet. Unscoped commands remain available.
- Preset rollout preserves the prior-release verifier's exit status: unverifiable release targets now fail, while foreign links remain untouched with a warning.
- Scheduled-task eligibility now requires one checkout to be both non-excluded and available; an excluded available sibling no longer hides an unavailable project.
- Legacy blacklist import refuses indented or missing-leading-pipe exclusion rows instead of silently dropping them; ordinary explanatory prose remains accepted.
- `trellis skills unlink` refuses unrecorded links that still expose the store skill and recorded links that were retargeted, instead of silently leaving exposure or discarding ownership records. Intact owned links and already-absent links retain their previous behavior.
- Legacy registry import distinguishes row rejection from a fatal parser I/O error, so a truncated output cannot be accepted as a complete import.
- Registry deregistration no longer treats an inaccessible checkout as absent; without `--force`, an uninspectable root is refused and a demonstrably missing root remains removable.
- Template mirroring refuses a failed clean-checkout probe or reference-check temporary-file creation. Filtered releases are recognized from the already-verified tree, so a failed Git object probe cannot silently skip restoring their tests.
- User detach preserves its owner and recovery journal when an external-render progress read fails, instead of completing while renders remain unpublished.
- `trellis recover` and `trellis detach` no longer exit `3` with no output on an interrupted detach. Both took the checkout lock with a single try, so while a post-attach job or `seed-inheritance-symlinks` held it they failed silently; they now wait up to 900 s, as attach and adoption do, and name the lock if it stays held. A detach journal killed at any step, including phase 8 with its removal claim journaled and its leaf already gone, is finished by either command.
- `trellis recover` now names library refusals (`trellis recover: refused (<code>): <path>`). It never set its action, so those library refusals on the recovery path were dropped. Some command-level refusals still use `trellis attach:` and do not carry a code.
- The remaining bare conflicts on the detach and recovery path are named: a held or unreadable worktree attachment lock, a render that changed mid-detach, a render deleted or reverted before its turn, a journal step its phase does not allow, a second `core.hooksPath` value, a managed hooks directory that no longer matches the recorded dispatcher, and a tampered exclude block during recover. An unrecognised hooks-directory entry receives the generic dispatcher-mismatch message, not an entry-specific refusal. Each refusal keeps the journal. `docs/UPGRADING.md` "Finishing an interrupted detach" lists the library codes and remedies, and describes the remaining uncoded command-level messages.
- Local gate recovery keeps an earlier-boot run record until that run's sandbox is gone. `sweep_records` unlinked the record first, so a cleanup failure left a sandbox nothing pointed to, under a receipt that said `record=retained` (audit 2026-11-02, P02). The record now goes only after the sandbox does, so the receipt is true and the next sweep retries. A failed sweep's receipt now reports what is on disk: `record=retained` only while the record exists, `record=deleted-unsynced` when the root and record are gone but the directory fsync after the unlink failed (a durability failure, which still holds admission for that attempt), and a new `root=present|absent|unknown` field. The #606 restore of owner write inside sealed sandboxes, lost since, is not restored here, and a failed earlier-boot cleanup still blocks admission as before.
- `trellis-bash-guard.ts` (pi): a bash command that begins with the guard's own marker comment is capped like any other. The guard took that comment as proof the command was already wrapped, so a model could write it and skip the output cap: 16 bytes got through a 10-byte cap (audit 2026-11-02, P03). The guard now skips only exact text it wrapped itself in this pi process. A replayed wrapper from another process is wrapped again, which nests the cap and keeps its output, status and signals. The timeout and the destructive-command guard are unchanged. The guard is a user-installed copy, so reinstall `~/.pi/agent/extensions/trellis-bash-guard.ts` from the release (`AGENT_PI_SETUP.md`). `trellis doctor` warns while the installed copy differs.

### Changed

- Managed-hook installation, recreation and strict verification now refuse and name an uninspectable previous hooks directory instead of assuming it is empty. A missing or readable empty directory still requires no pass-through shims; detach remains drift-tolerant. Readable, searchable nonempty directories use a process-free enumeration; empty-looking directories are confirmed by the fail-closed scanner.
- Classifying an apparently absent pi-search extensions directory during removal, or an apparently absent registry root during deregistration, now requires a trusted fixed-location `python3` selected by `scripts/lib/trellis-python.sh`; PATH shims and inherited interpreter overrides cannot decide absence. If the helper or interpreter is unavailable, the command refuses and names the path. Preloaded attachment code likewise refuses previous-hooks directory classification when an older verified payload lacks the helper or its trusted resolver, rather than guessing.

### Added

- `trellis release remove VERSION [--dry-run | --apply]` deletes an installed release that nothing references: its directory, launcher execution snapshots with their flock files, and release and exec stamps. Dry-run is the default and lists each entry with its size. It refuses, naming the reason and path, while the version is the active CLI release, is named by an attachment owner record, a registry release pin, a runtime anchor (literal or resolved target), a managed Git hook sidecar, a project `trellis_version` pin or a pending attachment or adoption journal, while a registry row fails identity validation, while an unavailable registry row records the version or records no release, while a process runs from it, or while the release-store lock is held; a probe that cannot answer refuses too. `--apply` renames the release to a `.tmp.remove.*` stage with an owner record before deleting, re-checks references after the rename, and never follows links, so `trellis release reap-tmp --fix` and a rerun finish an interrupted removal. `docs/UPGRADING.md` documents it.
- `trellis recover --discard-superseded-journal UUID PATH` archives a committed full-detach journal whose worktree was attached again before the journal finished. Plain recovery refuses that journal (`owner-changed`) before touching the new attachment's hooks; the registry clear is keyed to the old attachment ID and would reject a new binding rather than remove it. `--discard-orphan-journal` only accepts a vanished root. The discard moves the journal to `~/.trellis/backups/discarded-journals-<day>/` and writes nothing else, and only when a different attachment owns the worktree, the registry binds that attachment there, and the journal's own ID is bound nowhere.

### Tests

- `scripts/tests/release-remove.bats` covers every refusal reason, an unavailable row recording another version that does not block, a removal that leaves other versions intact, an interrupted removal finished by `reap-tmp --fix` and a rerun, a reference appearing mid-apply, and symlinks inside and in place of release entries.
- `scripts/tests/detach-journal-superseded.bats` archives a superseded journal with owner, registry, exclude and hooks unchanged, and refuses each unmet precondition with the journal kept.
- `scripts/tests/detach-journal-recover.bats` SIGKILLs a real detach at each step of the phase-8 removal, the first and last removal, the owner commit, selected render begin/claim/finish steps and each external phase, then finishes it with `recover` or `detach`. `scripts/tests/detach-journal-refusals.bats` covers the lock wait and several named refusals. `detach-project-part1.bats` now asserts that a second detach waits for a held checkout lock and changes nothing meanwhile, where it asserted the old immediate exit 3.

## [1.4.1] - 2026-11-02

**Hotfix.** On 1.4.0, every pi tool call in an attached project was refused with "Trellis guard rules are unavailable". pi loads the extension through the worktree's `.pi/extensions/trellis.ts` symlink, and the guard-rule loader resolved `../../hooks/rules/` from that link, which lands in `<worktree>/hooks/rules`. Claude Code and Codex hooks were unaffected.

### Fixed

- `core-rules/pi/extensions/trellis.ts`: `guardRulesDirectory()` resolves the extension's real path before locating `core-rules/hooks/rules`, so the rules load from the release payload whatever link pi used. The guards stay fail-closed; only the lookup changed.

### Tests

- `core-rules/pi/tests/guard-rules-symlink.test.mjs` loads the extension's rules through the attached symlink chain. Reverting the fix fails it.

## [1.4.0] - 2026-11-01

**Highlights.** 1.4.0 removes most of the waiting Trellis adds to agent work, without dropping a check (spec 072). Guards decide in process or with shell builtins, the launcher and session start stop re-hashing an unchanged release, checkouts skip reconciles they do not need, a passing Stop is reused on an unchanged tree, a second gate queues instead of failing "state busy", and branch pushes can select covering test suites from the range base. `trellis bench` measures all of it on your own machine. The gains ship in the payload and the launcher; `docs/UPGRADING.md` covers the launcher reinstall, the Claude Code floor and rollback. It also moves Trellis's Herdr integration to the Herdr desktop app's core, `hc` (spec 073): the old `herdr` CLI is no longer supported.

### Bench receipt

`trellis bench` at normal load (load average below the core count, no battery running), macOS 27.2 arm64, 14 CPUs, APFS; load 1.85→2.26 for 1.4.0 and 2.33→6.39 for 1.3.21 (an unrelated workload started during 1.3.21's last case, `git-worktree-add`, which this table does not use); no gate or Bats process at start or end, n = 30 per case; p50 unless stated. Before is 1.3.21, after is 1.4.0, same host. Receipt: `specs/072-fast-trellis/evidence/bench-2026-11-01-140-normal.md` (1.3.21: `bench-2026-11-01-1321-normal.md`).

| Measure | 1.3.21 | 1.4.0 | Target |
|---|---:|---:|---:|
| pi policy time per tool call, p50 / p90 | 500 / 505 ms (bash) | 169 / 172 ms (edit) | ≤ 5 / 20 ms |
| Claude, guarded Bash / Edit | 143 / 183 ms | 48 / 89 ms | ≤ 30 ms |
| Claude, Read | 89 ms | 46 ms | ≤ 10 ms |
| Codex, guarded Bash / Edit | 146 / 206 ms | 49 / 90 ms | ≤ 60 ms |
| Reference turn (4 Read, 3 Bash, 2 Edit, 1 Grep, prompt, Stop), pi / Claude / Codex | 4.11 / 1.90 / 2.31 s | 1.02 / 1.07 / 1.08 s | ≤ 0.1 / 0.5 / 1 s |
| `trellis <route>` fixed overhead, CPU / wall | 28 / 47 ms (`version`); `heavy` 10.3 s, `show-config` 36.8 s | 30 / 48 ms (`version`); `heavy` 0.33 s, `show-config` 16.8 s | ≤ 0.3 / 0.5 s |
| Session start inside its timeout, 20 starts per harness | 0 % (every start over its timeout), 13.2 s | 100 %, 0.73 s | 100 %, ≤ 1 s |
| post-checkout, current worktree / file checkout | 39.2 s / 237 ms | 0.44 s / 48 ms | ≤ 1 / 0.1 s |
| Stop on an already verified tree | 374 ms (fixture Stop) | 206 ms (fixture Stop; reuse path not timed) | ≤ 1 s |
| Full battery wall / longest stage | 94 / 94 min | 51 / 50 min | ≤ 40 / 15 min |
| Total stage-seconds | 48,048 s | 31,772 s (−33.9 %) | −35 % |
| Tests row on an already green tree | full battery, 94 min | verdict lookup 0.18 s; a hit skips the battery | ≤ 10 s |

Targets 1.4.0 does not yet meet carry over to spec 074 (1.4.1): pi policy time per call, the guarded and Read hook budgets, the reference turn, battery wall and longest stage, and total stage-seconds.

Of 1.3.21's 4,760 Bats `@test` cases (`69a7a3615`), 4,719 keep their exact name and body (including all 86 tests of `scripts/tests/release-store.bats`, which was moved to `scripts/tests/release-store-original.txt` as the equivalence oracle and split into `release-store-part{1..5}.bats`), and 41 were renamed or replaced to match intentional 1.4.0 contract changes (20 for the `hc`-first migration and retired panel-layout stage, 8 for the Muse/GLM retirement and `argon` move, 4 for the narrowed `gcloud`/`kubectl` secrets allowlist, 4 for the single `session-start` dispatcher route, 3 for the Claude Code 2.1.295 floor and `if`-filtered `pr-gate-shiftleft`, 1 for the reserved `process-gate` heavy slot, and 1 for the shared battery Python resolver; four legacy `herdr` shell/Python test scripts were also removed with their scripts in spec 073); 1.4.0 adds 597 new names for 5,316 cases in total (+556 net). Full battery: two runs on `951aa8194`, 51 min each, failing only `release-tag-consumers` A3.8 (this CHANGELOG's new trace-tools line; re-pinned in `98933c792`), the host's stale pnpm 11.1.2 (`gate-pnpm-setting`), and in one run the load-sensitive `guard-supervise` 200 KiB case and `trellis-latency-bench`; the final green run of the release tree is recorded in the release PR. Linux: replaced by a full Linux battery on Arch Linux (Btrfs, bash 5.3) at `951aa8194`: 294 of 305 suites pass and 3 skip as macOS-only; the rest need tools the host lacks (`lsof`, `zsh`), plus the A3.8 pin and a 1.3.9 launcher Btrfs case fixed in `78f832c31`.

### Added

- `trellis bench [--suite hooks|lifecycle|gate] [--n N] [--out DIR]` copies the active installed release into a private sandbox (fresh HOME, TRELLIS_HOME and TMPDIR), attaches a fixture project and times every registered Claude and Codex hook per tool, pi's `trellis.ts` handlers through a headless host, the launcher, SessionStart and checkout routes and, given `--gate-tsv` and `--gate-wall`, a battery's stage timings. It only reads the caller's store. Receipts replace home, temp and user strings with tokens and record PATH as counts, so they can be shared; p99 appears only at n ≥ 200.
- `trellis disk-janitor --scopes release-tmp` (opt-in, report by default) reclaims orphaned snapshot work, the snapshots and stamps of uninstalled releases, and stale stamp-writer temporaries. Installed and active releases, live owners and snapshots with an open handle are kept; an unknown owner or a failed `lsof` keeps the entry. The `releases` scope still reaps legacy per-run `.tmp.<version>.exec.*` staging.
- `scripts/weekly-full-battery.py` and `docs/WEEKLY-BATTERY.md` run an uncached full battery through the gate's heavy lane with selection overrides scrubbed, snapshotting validated same-tree verdicts before the run (ignoring queue occupancy) and comparing a failure against the tree rather than the scheduler's environment. A failure on inputs that already have a reusable pass raises P1 and disables verdict reuse. No schedule is installed.
- `scripts/trace-full-battery.sh <new-dir> --workers N`, `scripts/trace-release-metadata.py` (`--collect`, `--run`, `--promote-run`), `docs/FULL-BATTERY-TRACE.md` and a base-side `release-metadata` policy class collect and certify which CI Bats suites read `VERSION`, `core-rules/VERSION`, `CHANGELOG.md`, `docs/adr/*` and `/refs/tags`. Collection runs every inventory suite (`100644` and `100755`) under `strace -f -yy -s 4096 -e trace=%file` in isolated sandboxes with canonical in-shim Git/mktemp/Python fence pins and `PI_*`/`XDG_*` scrubbed, joins unfinished/resumed syscalls per PID, resolves `-yy` fd paths, `dirfd` operands, `AT_EMPTY_PATH` and `O_PATH` opens, and fails safe by adding all metadata and tag classes on any unresolved operand or opaque Git object read. Collection and `--run` always emit `complete: false`; only explicit `--promote-run` writes `complete: true` after verifying complete inventory coverage, zero exits, raw log hashes, strict parsing and HEAD source-digest agreement. An independent Bash path floor checks every per-commit path against the allowlist, refuses ranges with a merge commit (`git rev-list --min-parents=2`), and extracts the helper and its local imports from the range base. The committed audit remains `complete: false`, so metadata-only ranges and T31 tag-push reuse still run the full battery until a full Linux trace is promoted.

### Changed

- Trellis drives Herdr only through herdr-core (`hc`), the core of the Herdr desktop app. "Inside Herdr" now means an `hc` terminal (`HC_SCOPE` and `HC_TERMINAL_ID` set). `HERDR_ENV`, `HERDR_PANE_ID` and `HERDR_WORKSPACE_ID` are no longer read. Inside the app the pi cross-family review rung, scoped role decisions and the foreman SessionStart context work again: since the move to the app they had been skipped without warning.
- Scoped role decisions (`~/.trellis/state/roles-resolved.json`) are keyed to `hc_scope`/`hc_terminal_id` instead of `herdr_workspace_id`/`herdr_pane_id`. A decision written by an older release fails closed once; re-run `resolve-roles.py --implementer <agent>` in the apex terminal.
- `foreman-start.sh <worktree> <brief-file> [name]` starts the pi foreman with one `hc run --bg`, as a sub-agent of the calling terminal, with the brief as pi's initial message. The dispatch receipt binds a transcript path chosen before launch (`~/.pi/agent/sessions/trellis-dispatch/<dispatch-id>.jsonl`), with no wait or poll. Output is `{address,name,model,cwd}`.
- Delegated agents no longer need a visible pane. They are listed under their apex in the app's Agents sidebar, and the operator opens one when they want to watch. Workers report and ask questions with `hc send <apex>`, and the apex waits with `hc wait --children`.
- Muse is retired from the herdr-foreman roster: no Meta subscription, and the OpenCode Go catalogues no longer list `muse-spark-1.3-contributor`. The `cheap`, `cheap-1`, `cheap-2` and `muse-meta` catalog agents and their chain rows are gone, and `meta` is no longer declared unmetered. Argon now heads the reviewer chain. The foreman and hard-work chains are Sol xhigh alone, so Codex exhaustion degrades them instead of dispatching a dead route. With three verdict families left, the refuter seats 1 of 3 beside any producer. Details are in `docs/adr/2026-11-01-retire-muse.md`.
- `argon` runs on `antigravity/gemini-4-argon:high`, metered like `gemini`, instead of the unregistered OpenCode Go 2 lane. Every Gemini model runs only on Antigravity. An Antigravity outage beside an OpenAI producer now leaves the reviewer DEGRADED.
- `glm-flash` leaves the herdr-foreman catalog and scout chain. GLM Flash is free-tier, locked to the OpenCode client, and never runs on pi.
- The Muse pi agent files (`cheap-*`, `muse-meta-*`) are removed. `Explore` and `Plan` run on the read-only Haiku route (`haiku-ro`) and `general-purpose` on `haiku`. The pi setup guide's default model is `openai-codex/gpt-6.1-sol`.
- pi evaluates the destructive, reread and skill-size guards and read tracking inside `trellis.ts`, from the same rule data as the bash guards, with closed-schema key validation, POSIX leftmost-longest identifier spans and a runtime parity check against `skill-size.sh`'s 65,536-byte budget. `tool_call` and `user_bash` no longer start a dispatcher, tool families with no handler (grep, find, ls) dispatch nothing before or after, and `before_agent_start` resets per-turn state only on user prompts so custom runs keep read credit and pending context. A missing or malformed rule file, or an unexpected handler error, blocks the call. Handled post-tool advisories (truncation, post-edit verification, slop, wiki) still run.
- pi lifecycle events run their hook group in one Python process with one event parse and no `jq`. Hook order, inputs, environment, warnings and required denials are unchanged; `stamp-turn` stays last.
- Claude and Codex guards take their rules from `core-rules/hooks/rules/*.json`, compiled at release build into a bash include, and match with bash builtins in the C locale and at most one `jq` per call; `reread-guard` and `track-read` read `EPOCHSECONDS` only on Bash 5+ and fall back to `date +%s` on older shells. One shared case table runs through the bash, Claude, Codex and pi paths, and inverting any rule fails a case in every engine.
- The guard supervisor waits on the guard's pipes and a SIGCHLD self-pipe instead of polling every 50 ms, and drains output concurrently. The deadline, process-group kill and one-decision check are unchanged. Codex action normalization has one source.
- Rendered Claude settings use exec form (`/usr/bin/env` + `args`) where no shell is needed, `onFailure: "block"` on the three enforcing PreToolUse guards (`block-destructive`, `reread-guard`, `skill-preload-guard`; the sanitizing supervisor entry and 30 s timeout stay), short timeouts on PreToolUse, PostToolUse and Stop, and `if` filters on advisory hooks, which stay synchronous, when the installed Claude Code (probed with the forwarded caller `PATH`) is 2.1.295 or later. Below 2.1.295, or when `claude --version` cannot be read, attach renders the legacy pre-exec shell-form hook wiring byte-for-byte, and `doctor` accepts the form matching the client.
- Hooks resolve a real CPython from fixed candidates once and cache it, never a version-manager shim. A cached or fixed candidate that fails the owner and mode trust check is not run. Post-edit verification runs a local `eslint` once instead of two `npx` starts.
- The launcher checks schema-2 release stamps (file metadata recorded after a full verify of a single-device release whose every entry has sub-millisecond ctime and whose stamp directory passes a two-step ctime-move calibration) and runs a persistent per-digest snapshot under a validated private `releases/.exec/` directory instead of re-hashing and copying the release on every call. Executed-file ACL and no-symlink checks run before any stamp hit. Any source-stamp miss falls back to the full verify, whose verdict decides, and then re-checks the snapshot stamp; a tampered snapshot is refused, rebuilt under a per-digest `.exec/.lock.<name>` lock with `st_dev:st_ino` retirement verification, and never executed; concurrent first runs leave one snapshot. Payloads that do not declare the snapshot capability, 1.3.21 and older included, still run from a per-run verified copy. `help`, `heavy --check` and `heavy --status` no longer touch the payload, and `show-config` and `doctor` (`release_store_locate`) check for ACLs and read the stamp before falling back to a full verify. On a filesystem with coarse ctime or a schema-1 stamp, the stamp misses and the full verify runs.
- Session start runs one `session-start` dispatcher route through the verified launcher (`trellis hook session-start <harness>`) for session context, post-compact context and the primer index, while `.trellis/runtime` stays diagnosed as data. Each hook's exit and envelope are judged alone, so one failing or malformed hook becomes a one-line notice without dropping the others' context. Release integrity comes from the release stamp instead of a per-file re-hash (never from the post-attach verdict), then the full verify, then an UNCONFIRMED warning; it is never silent. Renders older than 1.4.0 keep calling `trellis hook session-context`, which still works.
- Managed post-checkout runs the prior hook, then returns at once for a file checkout and, for a branch checkout, skips the reconcile when the owner record, runtime link, release stamp, clean `.trellis.json`, owned artifacts and rendered JSON keys (compared with type-strict JSON equality), and managed hook set (compared in process against the owner record and the fail-closed hook digest memo under `state/hook-digests/`, always rebuilt from the generator at attach) are all current, with no case-folded, Unicode-variant or quoted path in the diff touching an owned path. New worktrees and anything not current take the full path. `trellis worktree add` drops its duplicate pre-add verify when the stamp is current.
- Attach and the surface planner decode artifacts with one `jq` per loop and NUL-delimited records instead of one `jq` per item. Owner records and planner output are byte-identical to 1.3.21.
- A passing Stop is reused, and the DoD line says so, only while the tree, the raw exported environment (all of it except `PWD`, `OLDPWD` and `_`), each check's argv and the identity of every tool it runs are unchanged, so a new harness session reruns the checks once. Reuse applies only to checks run by a listed native interpreter (`node`, `nodejs`, `python*`, `perl*`) or an in-worktree script invoked through a `#!` naming one of those interpreters (within a whole first line of at most 4,096 bytes) or an exact `pnpm` 8–11 shim at a plain-byte absolute path in its own directory (covering `tsc`, `eslint` and `vitest` from `node_modules/.bin`, and `pytest` and `mypy` from `.venv`); shell scripts are never parsed, any other native tool (such as native `ruff`) gets a full run, and `cargo`, `go` and `rustc` checks always rerun. Package-manager installations are bound as a whole, with `npm`/`pnpm` config files admitted only under a strict line-by-line ini/YAML grammar, package-manager scripts admitted by an allowlist grammar, the first `--` consumed as `npm` does (forwarding into another `npm`/`pnpm` run refuses), and Vitest's file list bound as canonical JSON. Any `BASH_FUNC_*` exported function, code-selecting environment variable (`NODE_OPTIONS`, `NODE_PATH`, `PYTHONPATH`, `PERL5OPT`, case-insensitive `npm_config_*` relocation keys), or `CARGO_*`/`RUSTC*`/`GO*`/`GIT_*` variable outside the formatting/target safe list refuses reuse. Only a run in which every check passed writes a receipt, and only if the full key still matches afterwards. Typecheck, lint and tests run concurrently. The pre-push and merge gates never read Stop receipts.
- The review hook reviews the delta since the last reviewed tree, sweeps stale markers and retries a failed review on a later Stop with a WARN; nothing reads as reviewed unless a review completed. spec-gate caches a pass for an unchanged HEAD, index and policy. Codex writes its context log on Stop only when the transcript grew.
- An optional `stop_checks.fast` in the machine config names a faster Stop test suite for one project. It is never read from the repository, never reused, and ignored by the pre-push and merge gates. `doctor` lists such projects (INFO) and warns when the hook would ignore the setting.
- A second local battery waits in an ordered queue (pinned by default at `$HOME/.local/state/trellis-gate` regardless of `XDG_STATE_HOME`, while retaining the legacy `lock` flock until close) that shows its position, the holder's head and an estimated start, instead of failing "state busy". A holder or waiter whose heartbeat stops is passed over, and the wait does not count against the run deadline. `--no-wait` and an expired wait still exit 70; a corrupt holder refuses and a corrupt waiter is quarantined.
- The Tests row reuses a runner-written verdict (up to seven days old) only for an identical tree, inventory, suites, runner, fence, toolchain (including npm/npx package metadata without invoking `npm` or `npx`), environment, refs, Git config and platform, when no ignored Bats files sit under discovery globs. It prints the reused run's id and date, and every other row still runs. On a single `release-payload-commit.sh --verify-tag` annotated tag push (`scripts/lib/tag_push_reuse.py`), a validated exact-tree full verdict is reused and only the `tag_reads` suite class from a promoted `complete: true` metadata audit reruns (while the audit is `complete: false`, tag pushes run the full battery). A narrowed, partial, timed-out, failed or tampered run never yields a reusable verdict, and a failed run invalidates older passes.
- `PROCESS_GATE_TEST_MAP="scripts/lib/push-test-map.py"` opts branch-only pushes (`PG_PUSH_TEST_SCOPE=branch`) into a base-side test-file selector. The gate runs the range base's mapper with isolated Python, over-including transitive `source` and Bats `load` dependencies, `shellcheck source=` hints and literal helper/fixture references from both endpoint trees, and passes `--test-file=` arguments to the contained runner, which writes `PG_TESTS_RECEIPT narrowed M` (rendered as `Tests: narrowed: M selected`). Unknown paths, shared `scripts/lib/` or runner-injected fence changes, dependencies reaching core hook/skill suites, a dirty worktree or index, `HEAD` differing from the pushed range head, and tag or mixed pushes fall back to the full battery. Merge and manual gates never use the selector.
- Cheap rows (PR, secrets, bypass, docs, stack, security, analyze, anti-slop) run before Tests. On push, a failing secrets, bypass, stack, security or anti-slop row refuses before the battery starts, and Tests renders `n/a` with the reason. Merge still runs every row; verdict order and exit mapping are unchanged.
- The heavy pool reserves a slot for `--lane process-gate`, so gates serialize without taking ordinary slots. `--lane process-gate --light`, and a gate started under an ordinary heavy or light wrapper, now exit 2 before admission.
- Battery shards run under `nice -n 10` when `nice` is on PATH, recorded in the run's provenance sidecar and on stderr; without it they keep inherited priority and say so.
- `PROCESS_GATE_TEST_COVERS_STATIC` lets a project declare that its full battery already runs the gate's typecheck and lint commands. In full-battery mode the Tests row then skips the duplicate local run and says so; docs-only and narrowed runs keep it.
- Hook and skill suites run as one stage per file (52 and 35 stages). `release-store.bats` is split into five parts (`release-store-part{1..5}.bats`) whose 86 tests are checked byte-identical against the retained original (`release-store-original.txt`), and its five historical releases are built once per battery on the `release-store-part1` shard into a keyed, read-only cache instead of once per file (standalone or stale-key runs fall back to the local builder). Fixtures clone by APFS clone (`cp -cRp`), then reflink (`cp -Rp --reflink=auto`), then plain copy (`cp -Rp`). The test Git fence resolves paths in the shell, the battery pins its Python outside version-manager shims, stage weights come from the median of the last five passing runs, and failed-shard output is pruned after seven days.

### Fixed

- On Linux/Btrfs, snapshot sealing and source rechecks in `scripts/trellis-launcher.sh` and `scripts/lib/release-store.sh` open a fresh `.` directory description relative to the pinned descriptor instead of reusing a descriptor left at EOF by an earlier `os.listdir(fd)` (`a0454d1f2`, `ac0a54412`). In 1.0.0-rc.24 through 1.3.21 (`0d37cf1d3`), the reused cursor missed the populated children, leaving `release.json` mode `0600` so verification refused the snapshot.
- `trellis_verify_release_executed` lists `scripts/lib/release_tmp.py` among the post-checkout executed files so the executed-subset verifier checks it alongside `release-stamp.sh` and `release_stamp.py`.
- Process liveness uses the portable kernel executable name on macOS and Linux, including the Linux main-thread names of Node 24 (MainThread) and 26 (node-MainThread). Runner-path arguments to existing scripts no longer create false ambiguity; relative primary scripts are checked in the process cwd, and unreadable identity still fails closed.
- Latency receipts now call the contention field `gate_or_bats_running`: it includes individual Bats groups, gate runners, and ambiguous or unavailable process probes, not just a full battery. The routed benchmark test expects T10's single Pi exec and warms the launcher's execution snapshot before checking the caller store for writes.
- The live-source identity scan refuses unavailable or empty Git inventories instead of passing vacuously in an archive export.

### Removed

- Support for the old `herdr` CLI (0.9.x): pane splitting, the 1+4 grid and `--tab` placement, shell-readiness polling, the agent-session binding poll, and the `herdr agent prompt` callback.
- `foreman-prompt.sh` (use `hc send`). The `--tab` and direction arguments of `foreman-start.sh`. The "Herdr panel layout" gate stage and its test.

### Security

- Claude's destructive-command guard narrows the secrets exemption for GCP and Kubernetes resource names to a read-only allowlist: `gcloud secrets list|describe`, `gcloud secrets versions list|describe|access` and `kubectl get|describe`, written literally (optionally after one `sudo`), with every simple command on every line allowlisted. Any quote, backslash, `#`, `<` or `>` in the raw text refuses the exemption and restores all original lines, as does a secrets identifier given to a flag, or `-f`. Before 1.4.0 the whole command was exempt when any part of it invoked gcloud or kubectl. The guard targets accidental secret reads by agents; a deliberate same-user bypass is out of scope. Codex and pi never had this exemption.

### Guarantees kept

- No test, assertion or bright-line guard was removed, skipped or turned advisory, and no bypass flag or quick gate mode was added. Merge and tag still need a full green run of the exact tree.
- Enforcing hooks still fail closed on crash, timeout or unavailability on every harness; Codex keeps its wrapper.
- Every stamp, snapshot, receipt and verdict is written only after a full verify or a complete passing run, binds its exact inputs, and falls back to the full path on any miss. Each platform fast path (APFS clone, ctime-based stamps) has a tested portable fallback.

### Tests

- The test Git fence follows physical traversal, so `inside/link/../destination` can no longer reach a repository outside the fence.

### Upgrade notes

- `trellis doctor` warns below Claude Code 2.1.295 (was 2.1.294). At 2.1.295 or later, attach renders exec-form hooks with `onFailure: "block"` on the three enforcing PreToolUse guards; below 2.1.295 (or when `claude` cannot be read) it renders the legacy pre-exec shell-form hook wiring, and the supervisor still fails closed.
- The launcher changed. Reinstall it from the 1.4.0 payload as `docs/UPGRADING.md` describes; until then commands still run, through the 1.3.21 launcher's full verify. The first launcher run per release pays one full verify and writes the stamp and snapshot.
- After adopting 1.4.0, re-run `resolve-roles.py --implementer <agent>` once in each Herdr desktop app apex terminal (`HC_SCOPE` and `HC_TERMINAL_ID` set): decisions written under the old `herdr_workspace_id`/`herdr_pane_id` fields fail closed once.

## [1.3.21] - 2026-10-30

### Fixed

- The 1.3.20 size ADR no longer names local fleet projects, so the release passes the public-mirror lint and publishes. No code changes.

## [1.3.20] - 2026-10-23

### Added

- `trellis --version` reports the configured release without payload preflight.

### Fixed

- Public mirror publication uses neutral project references and withholds the operator-specific task-routing test without changing its live provider IDs. Release preparation now lints the real staged public surface before sealing a payload, refusing findings or an incomplete stage.
- Pi permits `get_subagent_result` and `steer_subagent` only with verified `npm:@tintinweb/pi-subagents` package provenance and a matching canonical nearest package manifest, so background subagents can be collected and steered again. Foreign same-named tools, npm alias/file specs and unclassified extension tools still refuse. Steering requires the parent policy; read-only result retrieval does not. Agent and workflow behavior is unchanged, including the documented child-loading residual.
- Full-renderer attachment refuses modified shared Git-hook dispatchers before publishing worktree artifacts or owner/registry state. Shared ownership and hook refusals name the affected record, and doctor repair hints quote the checkout path and select its Trellis home (#478).
- Already-current attachment retries skip full sibling artifact reconciliation while retaining target, release, shared exclude, registry and hook checks. Non-donor native drift no longer blocks another worktree's attach; donor reuse skips owners with deferred project leaves, and concurrent attaches wait up to 15 minutes for the checkout lock (#593, #478).
- `trellis attach --refresh-artifacts PATH` retires an owned native symlink replaced by a tracked regular project file without changing project bytes or shared exclude ownership. Other artifact drift still refuses repair; doctor names the drifted path, and exclude refusals no longer misreport invalid ownership as absent (#478).
- Project attachment and worktree seeding reuse in-process sealed-release verification across sibling owners instead of re-verifying for every worktree. Both entrypoints discard inherited verification memos; seeding loads the verified release's attach function without a PID-based environment handoff (#593).
- The release store no longer imports or exports its verification memo. Every script that verifies a sealed release, including doctor, show-config, configure, sync, rollout and task materialization, starts with an empty memo, so a stale success verdict handed over by `exec` cannot stand in for verification (#593).
- Reduce `trellis show-config` registry-walk overhead by batching Git and JSON identity reads and preferring native SHA-256 tools; retain all canonical identity checks.
- Release adoption now refreshes a singleton's managed exclude block when the new release changes it, fixing stale Pi hook entries after 1.3.17 → 1.3.18. Unchanged blocks retain their attach-time record; external user bytes survive, block drift still refuses, and interruption restores the previous block and owner record.
- The 1.3.20 CLI repairs stale non-manager after-images left by any group adoption run by an older CLI, whether or not the block changed. Re-adoption derives each owner's after-image from its unchanged restoration snapshot while preserving the live file's surrounding user bytes. Deregister confirmed dead rows and make 1.3.20 the active management CLI before re-adopting; installing the target alone is not enough. No detach/fresh attach is needed for this metadata fault. `docs/UPGRADING.md` gives the ordered hotfix steps and explains informational surrounding-byte drift.
- Surgical-marker gate tests bind fixture markers to physical worktree paths and isolate HOME/TRELLIS_HOME, so symlinked temporary directories (such as macOS `/tmp`) no longer cause false R21 and legacy-marker failures. Regression coverage exercises both spec-gate twins and the pre-push carrier through a symlinked fixture.

## [1.3.19] - 2026-10-22

### Fixed

- Pi release adoption refuses a reverse pin move to a release requiring retired `.pi/hooks` links before changing the checkout, and prints exact detach/attach recovery commands. Ordinary forward adoption is unchanged.
- Pi hook-directory cleanup removes only directories recorded as owned parents; pre-existing unowned empty directories stay in place with an operator notice.
- Interrupted-adoption coverage now proves exact restoration of distinct non-default modes on `.pi/hooks` and `.pi/hooks/lib`.
- Pi migration tests use independent assertions instead of non-final shell AND-lists, so unexpected hook directories or missing links cannot silently pass.
- Automatic security review prefers Sol at xhigh, then Opus; Astra remains available only by explicit operator selection. Verdict-independence rules are unchanged, so OpenAI producers still require Opus for the security seat.
- Session and worktree advisories that name a repair command (`trellis doctor --fix`, `trellis worktree sync`, the `core.hooksPath` restore) now lead with "Operator remedy (report it; never run it yourself):", so an agent that receives them as context reports the finding instead of running the repair.
- The task-state reader treats ordinary brackets in a Markdown table row (`[]`, `[docs](a.md)`, `name[i]`, `[WIP]`) as prose instead of refusing the whole file. Checkbox-shaped cells and tokens outside the task form, including padded boxes such as `[ x ]` or `[x ] done`, and bracket-only status cells such as `[DONE]`, still refuse it.
- The local test gate reruns a Bats file with `--jobs 1` after the bats-core 1.14 `wait: pid N is not a child of this shell` race, and that serial run's exit decides; the parallel output is never accepted. The spec-gate test no longer fails on a broken pipe, and the pi-attachment test no longer races its teardown.
- The local test gate classifies known environment errors before rereading full process info and uses short BSD exit status when an unreadable process loses its executable path. Its synthetic scanner also recovers membership after full-info races; wrapper-death fixtures keep their producer alive for the readiness budget instead of timing out after ten seconds.
- The local test gate recovers membership from an independent short BSD read when full process info is unavailable, so unrelated same-user processes no longer poison teardown. Unknown identities in the run's groups, sessions or structural boundary still fail closed; transient retries wait briefly within the scan budget.
- `release-store-verify` checks batched and total `hash-object` counts without dumping a potentially large call log.
- `disk-janitor-apply` tests use local `lsof`/`df` shims and readiness markers instead of host-load-sensitive waits.
- Worktree removal reports its background PID; local-gate signal and worktree-removal tests wait on observed readiness or completion while their producer remains alive, with a 120-second backstop, rather than short fixed polling windows.
- The process gate saves full failing-check output in private, bounded-retention `failed-shards` entries and reports the path plus buried TAP failures.
- The Go mutation-check test uses the gate's 30-second bounded control timeout instead of the fixture's 3-second default.
- The heavy-slot failed-`ps` test and guard-supervisor pass-through tests wait for observed work or use the shipped 20-second test-copy deadline, avoiding load-sensitive short waits without relaxing their assertions.

## [1.3.18] - 2026-10-18

### Fixed

- Pi no longer stalls at startup on a keypress for the deprecated `.pi/hooks` directory. Trellis stops rendering it: the Pi dispatcher runs the release-owned Codex hooks from the runtime payload, and adoption retires the owned `.pi/hooks` links and removes the emptied directories, restoring both if interrupted. Files Trellis does not own are left in place and named. Doctor and the bypass check derive the required Pi leaves from each checkout's pinned release.

## [1.3.17] - 2026-10-18

### Fixed

- SessionStart accepts managed symlinks into the sealed payload instead of checking the symlink's own mode, avoiding false "Trellis attachment is missing" warnings in attached worktrees.
- The spec-gate excludes root `CLAUDE.md` and `AGENTS.md` from its gated diff. Nested instruction files still count.
- The usage store keeps schema/version checks on every open, but runs full data checks after creation or migration and otherwise at most once per day, recording the last clean check durably. Failed checks still refuse the store; append-only history and retention are unchanged.
- Managed pre-push refuses a pending adoption before the chained project's suite starts, preserving the refusal text and exit status. Carrier verification and pending-operation checks still run after the prior hook, before the gate.
- Claude and Codex Stop verification report `verification unavailable: dependencies not installed` before running JS checks when the dependency directory is absent. Hoisted installations and Yarn PnP are recognized; installed-project failures and receipt/Todo enforcement are preserved. Verification-directory selection is unchanged.
- Pi keeps successful file read results byte-exact when the only notice concerns unsupported/advisory capability. Those notices use a separate once-per-session context message; genuine context and warn/deny advisories retain their existing transport.

### Upgrade notes

- Worktrees installed under the private gate's pnpm config before 1.3.16 can fail `verify-deps-before-run` when 1.3.16 starts mirroring the user's `enableGlobalVirtualStore=true`. Repair each affected worktree once with `pnpm install --frozen-lockfile` from the normal shell, never the gate's config.
- After `trellis worktree add`, install fresh-worktree dependencies from the normal shell with `pnpm install --frozen-lockfile --ignore-scripts`, so Husky's `prepare` cannot reset the shared `core.hooksPath`.

### Known issue

- Pi still treats rendered `.pi/hooks` as deprecated and may wait for a startup keypress. Dismiss that prompt and wait for the footer before sending the first prompt, or it may be lost. The directory migration is deferred to the next release.

## [1.3.16] - 2026-10-17

**Highlights.** 1.3.16 fixes the gate and attachment failures the fleet hit on 2026-10-17: lost Docker contexts, husky resetting hooksPath, pnpm store mismatches, stale journals and registry-lock timeouts. It adds a project-declared gate env passthrough and semgrep timeout, safe orphan-journal recovery, and a hardened secrets skip list. Projects adopt it by pin move.

### Fixed

- Managed dispatchers resolve an explicit caller `DOCKER_CONTEXT` to its endpoint before isolation when `DOCKER_HOST` is unset, then forward only `DOCKER_HOST` to the pre-push prior hook and gate. An explicit host (including empty) is preserved; failed resolution warns once and leaves it unset. Context metadata stays outside the gate, and passthrough shim bytes are unchanged for existing attachments.
- `trellis doctor --fix` can restore the managed `core.hooksPath` when an unattached sibling shares it, breaking the donor/doctor deadlock without relaxing donor verification. It names each sibling's sync command; that sibling's pushes stay refused until synced. Session start reports the exact restore command when the live hooks path has reverted to the recorded previous value; hooks never perform the repair themselves.
- The shared diff-base resolver follows a valid remote default (`origin/HEAD`) ahead of the runtime template's fallback branch, even when `origin/main` also exists. Explicit caller and protected-base project policies still win, so stacked spec-gate ranges exclude already-landed changes without letting branch-local policy choose its own base.
- Both Stop verifiers honor `pyproject.toml` `[tool.mypy] files` instead of overriding it with a positional `.`. The existing default remains when no files are configured or a higher-priority mypy ini file is present; venv/uv/global tool precedence and each harness's failure transport are unchanged.
- Both Stop verifiers skip heavy checks for an authenticated unchanged turn or known docs-only changes, rather than rerunning the full suite for pre-existing dirt. Committed code, code-to-doc renames and unknown baselines remain checked; Todo and receipt enforcement stay in place.
- `trellis recover --discard-orphan-journal UUID <surviving-checkout-root>` archives prepared attach or detach journals at any phase when their recorded root and owner are gone. Shared exclude and dispatcher state must verify against another committed owner of the same checkout. The command clears only the exact registry attachment ID and preserves journal/progress-log bytes and modes in dated backups; unsafe or ambiguous state still requires restoring the recorded root.
- Attachment registry writers wait through contention with capped backoff and a 300-second retry budget. Registry-lock timeouts report unavailable state instead of corruption, post-checkout preserves the cause without calling the worktree unsafe, and deferred checks stay pending for retry. Unsafe locks still refuse immediately; permanent registry failures retain their actual exit code.
- The cross-project process audit accepts `AGENTS.md` or `CLAUDE.md` and a valid codebase map in either. A doctor-verified managed dispatcher no longer requires project-local `.husky/*` or tracked hook files; effective merge-gate wiring and unmanaged hook checks remain enforced.
- The nine writable pi roster profiles leave isolation to the caller instead of forcing `worktree`. Read-only profiles keep their explicit `off` veto, and launch-time roster copies remain byte-identical; the setup guide no longer reinstalls the forced policy.
- `foreman-prompt.sh` confirms brief submission without waiting for a turn-state transition, avoiding false timeouts after delivery. It submits only once, treats the following status as a snapshot, and still fails explicitly on rejected prompts, invalid briefs or broken status receipts.
- Managed gates mirror the caller's global pnpm `enableGlobalVirtualStore` boolean into their private XDG config, avoiding dependency-state mismatches after normal-shell installs. False, unset defaults and workspace overrides are preserved; caller config stores and credentials are not forwarded. An unreadable setting (offline Corepack, for example) prints a warning and the gate continues on pnpm's default.
- Recovery ignores journals consistently bound to other checkouts before their live-root validation, while same-checkout corruption and unsafe entries still refuse. Full detach clears its exact registry binding before owner unlink, so an exhausted registry timeout retains the owner and journal for retry; a durable clear needs no second lock acquisition to finish.

- The secrets checker honors `PROCESS_GATE_SECRETS_SKIP_PATHS` globs from range-base project config for both path and pattern findings. Excluded duplicates no longer hide the same hit in a non-excluded file; environment-only skip values are ignored. Paths come from Git's NUL-delimited name list and each remaining literal path is scanned separately, so added diff-header text cannot redirect attribution. `*` stays within one segment; `**` supports any depth. Literal paths are rooted at the repository even from a subdirectory, and a nonbinary added/modified path with an empty diff refuses as an incomplete scan.

- Receipt begin/accept/bind failures include a stable cause code and bounded, sanitized exception class/message instead of an undiagnosable generic error; receipt arguments remain redacted and exit 5 is preserved.
- Pi source-checkout validation accepts canonical `.agents/skills/<name>` links only when the complete source skill matches the protected base and contains no untracked files, symlinks or hardlinks.

- Pi bridge events use bounded private JSON files (0600 files inside 0700 directories), not argv payloads, so image-sized results and large inputs no longer fail with `E2BIG`. Unsafe files refuse, and completion, cancellation and spawn errors clean up the owned transport.

- New worktrees that track `AGENTS.md` can reuse the exact verified shared exclude block, retaining its harmless old ignore line without rewriting sibling ownership. Every omitted entry must be an exact tracked path; unaccounted drift still refuses.

- Managed gates forward only exact exported environment names approved in the protected-default `.trellis.json` manifest, preserving empty/unset values while denying secret and control namespaces. Values reach the gate and heavy child, never prior hooks or the control interpreter; passthrough shim bytes stay unchanged. `security_gate.semgrep_timeout` now reads a validated 1–600-second setting from the gated range BASE.

### Tests

- Pin #477's native gitleaks allowlist behavior: the scanner receives `.gitleaks.toml` from the range BASE, never candidate or worktree config. This already worked; no new overlay format or runtime change.
- Pin #476's first-Stop receipt behavior: a pending envelope receipt passes before its message reaches the transcript, while a missing receipt still blocks. The runtime fix already shipped in 1.3.15.

## [1.3.15] - 2026-10-16

**Highlights.** 1.3.15 fixes the hook problems found during a downstream project's parallel build, routes the Herdr roster to models that work today, and stops one expired account from blocking every route. Projects adopt it without a detach or fresh attach.

### Added

- OpenCode Go 2 registers Gemini 4 Argon (`gemini-4-argon-contributor`, Gemini wire) and GLM 5.3 Flash (`glm-5.3-flash`, Chat Completions), each with the `x-opencode-session` header. The roster adds `argon` (google family) to the reviewer and refuter chains and `glm-flash` to the scout chain only.

### Changed

- Every live GPT-6 Sol route uses GPT-6.1 Sol (`openai-codex/gpt-6.1-sol`); agent names, efforts and chains are unchanged.
- The process gate gives tests 1,500 s by default, enough for a 900 s shared test-database lock wait plus the battery, and reports lock starvation as an infrastructure failure instead of a failed test.
- A second worktree add now waits up to 300 s for the post-attach checkout lock instead of failing and leaving the worktree unattached.
- The security gate passes semgrep a per-file rule timeout of 30 s (semgrep's own default is 5 s), settable as `SECURITY_GATE_SEMGREP_TIMEOUT` (1-600) in `security-gate-local/local.config.sh`. A rule that still times out leaves the scan partial and blocks SAST, as before. Reported by a downstream project, where a loaded machine timed out two large test files.

### Fixed

- `session-context` accepts the registry's schema-valid `legacy_path` on discovery-ignore entries. It had rejected the whole registry, so every linked worktree was told its attachment was missing, and the message told agents to run `trellis worktree sync`. The message now tells the agent to report to the operator.
- The turn fingerprint and changed-file sets ignore checkout-local hook state (`.claude/.fail-counter`, `.claude/.reread-state/`, review markers, `session-surgical`, `spec-gate-audit.log`, `.pi/.reread-state/`), so a no-op turn no longer looks changed, demands a receipt, or starts the heavy test tier.
- The process gate's validator source guard applies only to validator code, project code and inline scripts. A toolchain program outside those, such as the bash program behind a pyenv shim sourcing its `pyenv.d` hooks, is no longer refused, so a validator that runs `python3` through pyenv shims passes (reported by a downstream project). A project script still may not source a file outside the trusted tree.
- The spec gate no longer counts a project's root `gotchas.md`, `decisions-log.md` or their archives as feature code, so archiving old records does not demand a spec triad.
- Shipped pi agents (`general-purpose`, `Explore`, `Plan`, `cheap-ro`, `cheap-rw`) and the `cheap` catalog entry no longer route to the OpenCode free tier, which only the OpenCode app may call; they use Go 2 Muse.
- `resolve-roles` resolves prepaid and unmetered routes when OpenUsage is unavailable; metered roles stay degraded. `trellis usage` runs on Python 3.12 or newer instead of an older `python3` on `PATH`.
- `stop-verify` reads the receipt from the Stop envelope's `last_assistant_message` as well as the transcript. Claude Code could fire Stop before the final message was written to the transcript, so valid receipts in that message were rejected.
- `stop-verify` counts a receipt only in text the user saw. A receipt inside a non-string envelope value, a thinking block, or tool input or output no longer passes the check.
- The OpenUsage adapter no longer rejects the whole usage feed when an error names a second login of a provider (`claude@<account>`). That error now drops only that entry, so one expired secondary account cannot stop `resolve-roles` from approving a roster.

## [1.3.14] - 2026-10-12

### Changed

- Test fixtures use neutral names so the public mirror can publish; no runtime change.

## [1.3.13] - 2026-10-11

**Highlights.** 1.3.13 puts every harness worktree under `~/projects/worktrees` and reclaims disk unattended. `trellis worktree add` creates only at `<central-root>/<project>/<branch-slug>`; `trellis worktree migrate` (dry run by default) inventories every registry checkout plus every repo under the known parents and classifies each worktree exactly once — prune (registered but missing), remove (clean, merged, idle, regenerable-only), move (detach, `git worktree move`, repair, attach) or hold with a reason — never deleting dirty, untracked or non-regenerable files, never wrapping an attach in a timeout. Claude Code worktrees are created and cleaned up by Trellis user-level `WorktreeCreate`/`WorktreeRemove` hooks: creation populates by `reset --hard` (no checkout hook) and a detached background `trellis worktree sync` follows to attach. pi subagent worktrees move to `~/projects/worktrees/_pi` behind a bash guard (command wrapper, tool_call handler, corpus-tested); the duplicate `web_search` alias is gone, only `trellis_web_search` remains. pnpm shares one global virtual store (`enableGlobalVirtualStore`, via `trellis doctor --fix`) and uv shares its cache, so a new worktree stops re-paying the full dependency cost. The disk janitor gains dehydrate/host scopes (orphans, logs, tmp, transcripts, pi TTL), a nightly safe set with a dry-run argv gate, and a 60 s truncate-only pi-spill watchdog (`trellis launchd --with-pi-watchdog`); each skill delivers exactly once through the user surface (`~/.agents/skills/`). Adopting 1.3.13 needs a detach and fresh attach of each checkout group; see `docs/UPGRADING.md` (`1.3.12` → `1.3.13` adoption).

### Added

- **Worktree convention and `trellis worktree migrate` (spec 069 A).** Central root `~/projects/worktrees/<project>/<branch-slug>` (detached HEAD becomes `detached-<shortsha>`); sanctioned roots are the central root, `~/projects/worktrees/_codex` (Codex app), `~/projects/worktrees/_unregistered/<repo>/` and each repo's main checkout. `trellis worktree root-init` creates the root with the Spotlight/Time Machine exclusions; doctor reports the layout. Migrate's journaled apply engine covers prune, remove, preserve and move under `--apply` (limitable to one path with `--only`, resumable with `--resume`); review the dry-run plan first and apply nothing machine-wide without owner go-ahead. `worktrees.known_parents` defaults to the measured parent list; `worktrees.push_owners` scopes which preserves may push.
- **Claude Code worktree hooks (spec 069 A7).** User-level `WorktreeCreate` (creates `cc-<name>` on branch `worktree-<name>`, populates with `reset --hard`, then a detached background `trellis worktree sync` attaches) and `WorktreeRemove` (removes only clean worktrees, deletes the branch only if merged). The janitor sweeps idle clean `cc-*` worktrees with no unique commits.
- **pi bash guard and `_pi` root (spec 069 C).** pi subagent worktrees live under `~/projects/worktrees/_pi`; the installed bash guard (wrapper + tool_call handler + env overrides) bounds runaway output and commands that never exit. Doctor verifies the guard installation.
- **pnpm/uv sharing (spec 069 B).** Doctor reports pnpm shared-store and uv rows; `trellis doctor --fix` writes the user-level pnpm `enableGlobalVirtualStore` setting. New worktrees reuse the shared stores instead of copying `.venv`s.
- **Janitor dehydrate/host scopes, nightly safe set, watchdog (spec 069 D, DH, DS).** Ignored worktree content splits into regenerable vs kept (D1); `--dehydrate` reclaims regenerable weight under the registry lock with re-validation. New scopes cover orphans, logs, tmp, transcripts and pi state; the nightly apply argv runs only the safe set behind a dry-run gate. The pi-spill watchdog truncates runaway bash spill logs; install with `trellis launchd --with-pi-watchdog` (report agent only — nightly `--with-apply` stays owner-gated).
- **Tool and skill hygiene (spec 069 E, F).** pi registers only `trellis_web_search`; the duplicate `web_search` alias and its ~134 prompt tokens are gone. Each skill delivers exactly once through the user surface (`~/.agents/skills/`); project leaves that repeat a user skill are excluded and refused.

## [1.3.12] - 2026-10-10

**Highlights.** 1.3.12 makes everyday turns faster and the hook set smaller,
and moves the gates' trust anchor to the protected base. `gh pr create` no
longer runs the full process gate; it records the PR base, and the full gate
runs once, at push. A Stop asks for a DoD receipt only when the turn actually
changed the tree. A docs-only range can narrow the Tests row under a policy
read from the base. pi's reread and read-credit checks run in-process
instead of spawning the dispatcher on every tool call. Attach publishes its artifacts from one
process (200 artifacts: 179.3 s down to 0.90 s), hands its slower checks to a
background job, and a new worktree reuses its sibling's verified render.
SessionStart no longer probes live usage or walks history: a Herdr session
start with a hung usage feed drops from 20.9 s to 0.6 s, and the primer index
from 0.63 s to 0.40 s. Four advisory hooks and pi's computer-use and
session-messaging tooling are gone from the default install, and the public
mirror now carries the pi 1.1.0 setup guide. On the
security side, both gates now read their own configuration from the range
base as data, a change to that configuration needs the repository owner's
approval at merge, required scanners must complete, bright-line guards can no
longer be timed out into an allow, and pi refuses to start over
branch-controlled project configuration. Adopting 1.3.12 needs a detach and
fresh attach of each checkout group; see `docs/UPGRADING.md`
(`1.3.11` → `1.3.12` adoption).

### Added

- **Claude Haiku 5.5 on the pi roster, ahead of Luna.** New pi agents `haiku`,
  `haiku-xhigh` and the read-only `haiku-ro` are brief-bound: named files, a
  yield under 2K tokens. `haiku-xhigh` and `haiku` now head the implementer
  chain, `haiku` follows Gemini as scout, and `haiku-xhigh` follows Sol as deep
  worker. Haiku sits in no verdict chain, so independence rule 1 keeps Opus off
  Haiku-produced work. A catalog entry may now declare `metered: unmetered`;
  such a route skips provider usage reports, but a disabled credential still
  refuses it. `sonnet` is an exact operator selection only.

- **A shared diff-base resolver (spec 067).**
  `process-gate/scripts/lib/diff-base.sh` decides which base a branch is
  judged against, in this order: an explicit range used verbatim, the cached
  PR base, the parent recorded when the branch was created, an upstream that
  names another branch, a merge-base refined by fork-point, and the remote
  default last. Every consumer prints one receipt line naming what it judged:
  `diff-base: <base> <ref> via <source> (<reason>) range=<a>..<b> head=<branch>`.
  `run-all.sh`, the security diff, the AEO adapter and `accept-branch.sh` all
  use it, and `run-all.sh` gains `--base=<ref>` (gates
  `merge-base(<ref>, HEAD)..HEAD`). The managed `post-checkout` dispatcher,
  `scripts/worktree.sh` and `new-feature.sh --from` record a new branch's
  creation base, never overwriting an existing record. Operators can inspect
  or correct the record with `diff-base.sh show`, `set <parent-ref>` and
  `clear`; `diff-base.sh sync` caches the PR base from `gh` and is kept off
  every gate path.

- **`trellis release reap-tmp [--fix]`.** Lists leaked `.tmp.*` release
  scratch under `TRELLIS_HOME/releases`; `--fix` removes dead-owner scratch
  older than 1 h and ownerless scratch older than 24 h, re-checking each entry
  just before removal. Links, mount points, anything outside the releases
  directory and anything inside an installed release are refused. `doctor`
  reports the count and size.

- **Docs-only ranges can narrow the Tests row (C08).** A project opts in with
  `docs-only-tests.policy` in its `process-gate-local` directory. The policy is
  read from the range base, never from the range or the checkout. When every
  path in every commit of the range is a passive Markdown record that the
  policy allows and the built-in floor admits, the battery is skipped or
  replaced by the policy's `tests` command, and the verdict says
  `Tests: narrowed (docs-only: N files)`. Any doubt runs the full battery.
  Trellis ships its own policy for its docs, spec and top-level Markdown.

- **`disk-janitor.sh --scopes pi` (report-only).** An opt-in scope that lists
  stale pi state: temp files older than 3 days, aged orphan worktrees (no
  attachment owner record and not registered with their repository), and pi's
  bash spill logs (`pi-bash-*.log`) older than 1 day or over 1 GiB. Nothing in
  use (per `lsof`) is listed. In 1.3.12 `--apply` refuses this scope and
  nothing under a pi root is deleted; remove what it lists by hand.

- **Failing test shards keep their output.** `run-tests-local` copies a
  failing shard's TAP and timing rows to `<state>/failed-shards/<token>/`
  (mode 0700) and prints the path, so a failure can be named without a full
  re-run. `--runs-reap` prunes those copies after 7 days.

- **An operator surface for the deferred attachment checks (A4).** `doctor`
  gains an `attachment checks` row per worktree (ok, not recorded, stale,
  pending or running, FAILED with the failing check and its remedy, or blocked
  by an unfinished Trellis operation), and `doctor --fix` runs the checks
  synchronously. `SessionStart` prints one warning line when a worktree's
  checks FAILED or are blocked. The managed `pre-push` refuses while the
  checks are FAILED or blocked by a pending journal or adoption marker, passes
  on `ok`, and otherwise runs the read-only checks inline.

- **New `doctor` rows.** A Claude Code version row warns below 2.1.294; a
  missing `perl` is an ERROR; a bright-line guard registration that is not
  supervised, is shorter than 30 s, or names a missing supervisor is a WARN; a
  pi version row is described under Changed.

### Changed

- **`pr-gate-shiftleft` records the PR base and no longer runs the gate (C03).**
  On `gh pr create` the hook now only records a literal `--base` as the
  branch's PR base for the resolver and prints
  `pr-gate-shiftleft: recorded PR base <base>; the full process gate runs at push`.
  It never runs process-gate, so creating a PR no longer waits on a full gate
  run. The managed `pre-push` gate remains the authoritative local check. The
  `PR_GATE_SHIFTLEFT_*` runner, range and timeout overrides are gone.

- **The DoD receipt is demanded only when the turn changed the tree (C01).**
  A new `UserPromptSubmit` hook, `turn-baseline.sh` (Claude Code and Codex),
  fingerprints HEAD, the index and every changed or untracked path at the
  start of a turn, outside the worktree under `TRELLIS_HOME`. `stop-verify`
  compares the end state against it and skips the receipt demand when nothing
  changed. A changed tree, a commit that left the tree clean, or a missing or
  unreadable baseline still demands the receipt. Todos and
  typecheck/lint/test are not narrowed. Requires Claude Code 2.1.294 or later
  and Codex 0.116.0 or later. Two accepted residuals are documented in
  `core-rules/hooks.md` and `docs/UPGRADING.md`.

- **The recommended pi setup supports pi 1.1.0 and above.** `AGENT_PI_SETUP.md`
  installs `@earendil-works/pi-coding-agent@1.1.0` (was 0.87.1), and its step 1
  check accepts 1.1.0 or later. `settings.json` turns off pi's built-in MCP
  client (`"extensions": ["-builtin:mcp"]`). Step 6 has the foreman launcher
  write the project `.pi/subagents.json` that turns workflows on; the
  interactive `pi()` refuses a hand-written one. The 0.85.x compaction patches
  are marked legacy. `trellis doctor` gains a pi version row: WARN below 1.1.0
  or when pi is missing but a registered checkout selects the pi harness, INFO
  when pi is neither installed nor selected or its version is unreadable
  (`pi --version` runs with stdin closed and a 10 s timeout).
- **The pi web-search extension publishes to the public mirror.** The spec 056
  hold on `core-rules/pi/extensions/trellis-web-search.ts` is lifted after the
  spec 053 C7 cross-family re-review, so it leaves `payload_no_publish` and
  `delist_prune`. Its tests under `core-rules/pi/extensions/tests` stay
  withheld because the mirror lint rejects them. A new check fails if the
  tracked extension is ever on `trellis-web-search.blocked.sha256`.
- **The pi 1.1.0 setup guide publishes to the public mirror.** The spec 053 C7
  hold on `AGENT_PI_SETUP.md`, `docs/PI-COMPUTER-USE.md` and
  `docs/PI-COMPUTER-USE-UPGRADE-PROMPT.md` is lifted, so all three join the
  sync allowlist. `scripts/pi-guide-parity.sh`, which the guide names,
  publishes with it; its bats suite stays withheld. The guide's web-search
  text now describes the 056 extension: credential from pi's model registry,
  no fallback provider, a 20-call default budget and a 90 s deadline.
- **Pi no longer carries computer use or session messaging (C20).** The
  recommended pi setup installs no MCP adapter, no `cua` server, no
  `mcp.json` and no session-messaging (intercom) package; its step 5 has four
  OAuth logins. The `trellis-computer-use` pi skill is now a routing rule: a
  unit that needs a browser page or a desktop app goes to Codex CLI in a Herdr
  pane or to Claude Code. `SubagentWorkflow` is off in the global pi
  settings; `foreman-start.sh` turns it on for the foreman's worktree only by
  writing exactly `{"workflowsEnabled": true, "toolDescriptionMode": "compact"}`
  to `<worktree>/.pi/subagents.json`. It refuses to write through a symlinked
  or hardlinked `.pi` path or over a tracked file.

- **pi's durable worktree root moves to `~/.pi-worktrees`; command temp files
  go to `$TMPDIR/pi`.** pi writes its bash spill logs to the same temp root as
  its subagent worktrees, and a recursive search over `~/.trellis` once read
  its own growing spill log until the disk filled. The interactive `pi()` and
  `foreman-start.sh` now use `~/.pi-worktrees` (created 0700; a symlinked or
  foreign-owned root is refused) and pass a private `$TMPDIR/pi` as
  `TRELLIS_PI_TMPDIR`, which the guide's `settings.json` `shellCommandPrefix`
  makes the `TMPDIR` of each command pi runs. A `TMPDIR` of `/`, a path
  inside either pi worktree root, or a path inside the checkout falls back to
  the per-user temp dir; a `TMPDIR` that is the home directory itself is
  refused and pi does not start. Worktrees under the pre-1.3.12 root `~/.trellis/pi-worktrees` stay where
  they are until their work is merged.

- **Pi required native checks run before action in-process.** Existing-file
  edit/overwrite reread checks and successful read/mutation credit no longer
  spawn the dispatcher. The no-op pre-read spawn is gone; runtime, dispatcher,
  parent-policy and skill-manifest checks remain fail-closed. Skill manifests
  exceeding 65,536 bytes or invalid UTF-8 refuse before native read or slash
  expansion. Restart/new-turn boundaries require fresh read credit; the pi
  in-process reread guard no longer honors `TRELLIS_REREAD_OVERRIDE`.
- **Pi refuses unmediated MCP/local/unknown tools and PowerShell.** Pure builtin
  searches remain available; ambiguous/multi-target mutation envelopes refuse
  until a complete adapter exists. Exact Agent/SubagentWorkflow retain their
  parent-policy gate, but child extension loading is not proven by this unit.
  Child sessions must load Trellis independently; `isolated:true` is forbidden.
  Bash writes remain outside structured reread coverage. See
  `docs/pi-dispatch-parity.md` for these residuals and child skill preloads.
  Destructive Bash/user-bash checks remain pre-action and process-backed;
  post-action lint and other advisories retain their existing behavior.
- **Push mode never gates only the last commit.** With no `--range` or
  `--base`, push mode gates the base the resolver derives. When it cannot
  derive one, it keeps 1.3.11's superset fallback, every commit not on the
  local `main` (else `master`), receipted `via fallback`; with neither branch
  the run refuses before any check. The `HEAD~1..HEAD` fallback is removed in
  every mode, including a security diff run without process-gate beside it.
  Merge mode accepts `--base` as well as `--range` and still refuses with
  neither.

- **spec-gate judges the pushed commit.** Given `--ref`/`--head`, spec-gate
  reads branch identity, merge-base, the spec triad, `decisions-log.md` and
  project policy from that commit's objects, not the working tree, and its
  audit line names the commit. The managed `pre-push` passes the pushed
  branch; a push of tags alone skips spec-gate.

- **The managed `pre-push` ranges stacked and multi-ref pushes more strictly.**
  - A first push whose resolved parent branch is not on the push remote gates
    the range from the remote default instead, names the parent in the
    receipt, and prints a hint to push the parent first.
  - With `TRELLIS_ALLOW_MAIN_PUSH=1`, a push of `main` beside another branch
    on a different range now refuses before any gate (in 1.3.11 main's range
    won).
  - Protected targets are `main`, `master`, the `template.branch` of the remote
    default's tree and that of the pushed tree. A pushed tree can add
    protection but never remove it.
  - Block messages name `TRELLIS_ALLOW_MAIN_PUSH` as owner-only break-glass and
    tell agents to stop and report; the BLOCKED line no longer suggests any
    gate bypass.

- **`doctor` compares the remote default with the policy branch.** The
  `remote-default` row is now `remote-default-not-protected`: INFO (never
  WARN) when `origin/HEAD` differs from the project's `template.branch`
  (default `main`), silent when they match, with the remedy
  `git remote set-head origin <policy>`. `remote-default-unresolved` stays a
  WARN and now lists `origin/<policy>` for a non-`main` policy.

- **SessionStart no longer probes or walks history (C04).** The Herdr
  `herdr-foreman-session` hook no longer runs the role resolver or its live
  usage and credential probes, and never adopts a cached roster: a cached
  `roles-resolved.json` for this pane is removed, one scoped to another pane is
  left alone, and the roles are reported undecided with the exact resolver
  command to run in the pane. The visible-pane rule line is unchanged and
  still first. With a hung usage feed, the hook's SessionStart time drops from
  20.9 s to 0.6 s. `inject-primer-index` compares each primer's entry-point
  trees at its pinned commit and at HEAD (FRESH, CHANGED or UNKNOWN when git
  fails) instead of counting commits since the pin; `/primer-check` still
  sizes drift as WARM or STALE on demand. It drops from 0.63 s to 0.40 s.

- **Grok is retired from the herdr-foreman roster; Astra takes security
  review.** xAI has returned 403 since 2026-10-07. The `grok` and xai
  `security-reviewer` catalog agents, every chain row naming Grok, and the
  `grok-ro` and `grok-rw` pi agents are removed, and `xai` is no longer declared
  unmetered. `security_reviewer` now opens on Astra (`gpt-6-astra`, high,
  never xhigh), then Opus, then Sol xhigh; the `security-reviewer` pi agent now
  pins Astra at high. Gemini 3.8 Flash at high keeps its refuter seat.
  **The refuter role is now permanently degraded:** it still requires three
  seats (`required_seats` stays 3), but with four model families left only two
  can sit beside any producer, so it reports `DEGRADED: refuter has 2/3` and
  `approval_ready` is false. Changing the seat count, or adding a fifth family,
  is deferred. Details are in `docs/adr/2026-10-08-retire-grok.md`.

- **Faster attach and new worktrees (workstream A).** End-to-end attach and
  new-worktree latency on real projects is measured in the 1.3.12 final
  report.
  - **A3, one-process commit (journal v2):** attach's commit phase publishes
    every remaining artifact from one `python3 -I` process through the same
    pinned stage, identity and claim steps, and appends each transition to a
    progress log under `state/attachment-progress` instead of rewriting the
    journal. Committing 200 artifacts dropped from 179.3 s to 0.90 s. Commit,
    rollback and recover fold the log back into the v1 journal shape under the
    transaction lock, so a folded journal reads under any release; a release
    without v2 refuses a marked journal instead of rolling back a prefix it
    cannot see. For a v2 journal, the delegated-recovery binding
    `--expected-journal-sha256` is the SHA-256 of
    `trellis-attachment-journal-v2\n<journal sha256>\n<progress-log sha256, or none>\n`;
    a v1 journal is still bound by its own digest. Residuals are listed in
    `docs/UPGRADING.md`.
  - **A2:** attach and the worktree wrapper no longer repeat the group pass
    and the release lookups (five release lookups per attach down to two). A
    stale exclude is diagnosed only when a delegated attach fails, and a new
    worktree's attachment is checked after it is added, so a missing runtime
    or owner falls back to seeding or refuses loudly.
  - **A4, deferred attachment checks:** attach hands its slower checks
    (hooksPath reassertion, full release verify, owner artifacts, exclude
    block, toolchain, registry) to one detached job per worktree and returns.
    The job records `pending`, `running`, `ok`, `failed` or
    `blocked-by-journal` in
    `$TRELLIS_HOME/state/attachment-status/<checkout>/<worktree>.json`; a
    status recorded for an earlier attachment state reads as stale. See the
    operator surface under Added.
  - **A5b, new-worktree fast path:** a new worktree reuses the rendered leaves
    and owner metadata of a verified sibling worktree of the same checkout,
    publishing them through the locked registry API, and falls back to the
    full attach on any doubt, including a stale donor render or an exact
    repair binding.
  - **A1:** the managed `post-checkout` skips file checkouts and verifies only
    the payload files the attach actually executes (now including the
    fast-path and post-attach helpers), and refuses when one is missing. Its
    read-only check reads ACL entries rather than the `+` in the mode column,
    so a write ACL hidden behind a macOS extended attribute is caught.

### Fixed

- **Shell parse errors no longer block the Semgrep diff scan.** Syntax,
  partial-parsing and lexical errors for paths in the ShellCheck scope are
  counted visibly and left to ShellCheck, the shell SAST engine. Non-shell
  parse errors, other scanner errors and missing covered targets still block.

- **The release-tag consumer review covers the 1.3.11 notes.** The 1.3.11
  CHANGELOG and UPGRADING text describing the pre-push ref refusal matched the
  consumer patterns that the A3.8 check pins, which left that check red on
  `main` after the cut. Both lines are reviewed as prose and pinned.
- **`herdr-foreman` is delivered once, by the user surface.** Project
  attachments also linked it into `.claude/skills` and `.agents/skills`, so pi
  preferred a project copy pinned to the project's older release over
  `~/.agents/skills/herdr-foreman` and logged a skill collision, and Codex
  listed it twice. The project skill expansions now exclude it, and the
  planner rejects a manifest whose project leaves repeat a user skill in the
  same discovery root. The source checkout's `.pi/settings.json` excludes it
  from `core-rules/skills` too. A project that only attaches, with no
  `trellis attach --user`, no longer gets the skill. Detach then attach at
  this release removes an existing project leaf; adoption alone does not.

- **Codex spec-gate reads autonomy from the pushed commit.** 1.3.12's
  project-policy reader was added to the Claude Code copy of
  `lib/autonomy.sh` only, so a Codex-deployed spec-gate still read autonomy
  from the worktree's `.trellis.json`. The Codex copy is now identical to the
  Claude Code copy and honours the spec-gate policy reader.

- **Prerelease releases order by semver precedence (R27).** Exact-owner
  reconcile split versions on dots and failed on a prerelease id such as
  `1.3.12-a`, so a prerelease runtime never found its historical inventory and
  refused. The legacy doctor pin check ranked `1.3.12-a` above `1.3.12`. Both
  now use semver precedence.

- **Release-store waits follow the holder's liveness (R39).** A case-lease
  waiter that sees its holder exit between two reads now retries and takes the
  lease instead of failing as stale, and release barriers wait as long as the
  release process lives instead of a fixed 20 s cap. Both waits print the
  holder pid and elapsed seconds at least every 60 s of wall clock.

- **Test suites no longer read the real `~/.trellis` (LB-8).** `run-tests.sh`
  exports a fenced `TRELLIS_HOME`, the suites that run SessionStart hooks set
  their own, and a guard suite fails when a suite reaches the real home.

### Removed

- **Four advisory hooks are unregistered (E-15).** `skill-size-preflight`
  (Claude Code `SessionStart`), `truncation-check` (`PostToolUse`),
  `propose-rules` and `primer-capture-nudge` (`Stop`) are dropped from every
  Claude Code and Codex manifest and template. The scripts stay in the
  payload for project-local opt-in. For compatibility, the 1.3.12 dispatcher
  still answers the Claude Code `skill-size-preflight` SessionStart route as a
  silent no-op, so a project still rendered by an earlier release does not
  error at session start; any other unknown route is refused. Because every
  release through 1.3.11 renders that route, an active 1.3.12 refuses
  `trellis attach --release 1.3.11` (or earlier) without writing anything;
  attach an older release with that release's own CLI. The Skill size budget is still enforced at use by
  `skill-preload-guard` and `skill-slash-guard`. The pi dispatcher is
  unchanged.

- **`SECURITY_GATE_SKIP` is no longer honoured.** process-gate reports
  `SECURITY_GATE_SKIP=1` as BLOCKED in every mode, because a scan that did not
  run is not a verdict.

- **The pi MCP adapter patch.** `apply-pi-mcp-adapter-patch.py` and its patch
  file are gone with the computer-use profile.

- **The unused `pg_diff_stats` helper.** It turned a failed `git diff` into a
  successful zero-size measurement and had no caller.

### Security

- **security-gate diff mode takes its configuration from the range base, as
  data (B0-3).**
  - Both `security-gate-local/local.config.sh` files, root `.gitleaks.toml`,
    `.gitleaksignore`, `osv-scanner.toml` and the baseline are read from the
    range base, never the worktree. `local.config.sh` is parsed as data
    (`SECURITY_GATE_*` and `LLM_*` literals only); anything else BLOCKS with
    `security-gate local config is not data`.
  - Scanner engines must be absolute binaries outside the project; inherited
    shell functions are purged; gate Python runs isolated (`python3 -I`); the
    gate and `osv.sh` start under `bash -p`.
  - A base `.gitleaks.toml` that extends another file BLOCKS, and so does any
    base `.gitleaks.toml` without Python 3.11's `tomllib`.
  - A range that changes gate config is scanned with the base copies. In push
    mode the verdict notes it. In merge mode it is BLOCKED unless the
    repository owner has posted `gate-config-approved: <head SHA>` on the one
    open PR for that head; agents never post that line. There is no
    environment override.
  - Gate config is: the scanner inputs above plus root `.semgrepignore`
    (never loaded in diff mode, but a change to it counts), the agent-loader
    paths
    `**/.pi/**`, `**/.agents/agents/**`, `**/.agents/workflows/**`,
    `**/.agents/skills/**` and `**/.trellis/**`, `**/.trellis.json`,
    `**/.envrc` and `**/.env*` (matched by path only; never read), both
    `process-gate-local` trees, the deprecated
    `.claude/skills/process-gate/local.config.sh` and any
    `secrets-allowlist.txt`. Paths match
    after NFKC normalisation and case folding, and any changed path that
    contains a non-ASCII byte is gate config.

- **process-gate takes its configuration from the range base, as data (B0-4).**
  `process-gate-local/local.config.sh` is parsed as data from the range base
  (`PROCESS_GATE_*` literals and arrays only); anything else BLOCKS with
  `process-gate local config is not data`. The secrets allowlist is read from
  the base, so a range cannot allowlist its own secret. Stack validators and
  the helpers named in `PROCESS_GATE_VALIDATOR_DEPS` are copied out of the
  base into a private trusted root (`PG_TRUSTED_ROOT`) and run from there,
  with cwd set to the checkout under test and `PROCESS_GATE_PROJECT_DIR` set
  to its absolute path. A gate-config change follows the same owner-approval
  rule as the security gate. A push that targets `main`/`master` passes
  `--target=main`, and any gate-config change in it is BLOCKED, approved or
  not: it must merge through its PR. Every bash the gate starts runs under
  `bash -p` with `BASH_ENV` and `ENV` cleared.

- **Required scanners must complete (B0-1).** Each diff scan prints a status
  line per engine (`<engine>: ran= exit= parsed= scanned=`). A required
  scanner that is not installed, exits abnormally, emits malformed or partial
  output, or does not cover every changed target now BLOCKS its row
  (`<engine> did not complete: <reason>`) instead of passing. OSV coverage is
  bounded to tracked sources and checked for workspace and ancestor-lockfile
  membership (Cargo workspace members and excludes, Go `go.sum`, every JS
  lockfile); a Yarn Classic member manifest that relies on an ancestor
  `yarn.lock` BLOCKS.

- **The diff base comes only from the base side (BGSEC-A6).** The resolver
  reads `template.branch` from the remote default's tree (else the local
  `main`/`master`), never from the checkout under test, and refuses a value
  that does not name a real branch instead of narrowing the range. spec-gate
  resolves from the base policy, never the head tree. On a first push, the
  managed `pre-push` gates from the remote default whenever the resolved base
  is not on the push remote, and says so.

- **Bright-line guards cannot be timed out into an allow (B0-5).** Claude Code
  lets a `PreToolUse` command hook that hits its timeout fall through to the
  normal permission flow. `block-destructive`, `reread-guard` and
  `skill-preload-guard` are now registered at 30 s through a sanitising `sh`
  entry and a supervisor, `lib/guard-supervise.pl`, which denies on its own
  20 s budget, on a signal, on an exec failure, on an unexpected exit, and on
  output that is not exactly one valid decision. Bright-line guards refuse
  without `jq`. The pi dispatcher runs its required guards through the same
  supervisor. The rendered `.claude/settings.local.json` adds a
  `permissions.deny` backstop for the plain destructive `rm`, force-push and
  `git reset --hard` forms.

- **pi refuses to start over branch-controlled project configuration (B0-6).**
  Every Trellis pi launcher first runs `core-rules/pi/lib/validate-project-pi.sh`,
  which refuses anything pi or pi-subagents would load from `<cwd>/.pi` or
  `<cwd>/.agents` that the protected base has not approved: untracked or
  branch-modified settings, extensions, skills, prompts, agents or
  `subagents.json`, and any symlink or hardlink there. Launchers take the home
  directory from the account's passwd entry and run the validator with a
  clean environment.

- **An unmet cross-family review never mints the review marker (B0-2).** Any
  reviewer route that fails or is unavailable now reports
  `"status":"degraded"`, and the Claude Code and Codex Stop hooks treat a
  missing status as completed only for an operator override. An unmet review
  writes no marker, so the next Stop retries it.

## [1.3.11] - 2026-10-08

### Fixed

- **Secrets allowlist moves to project-owned `process-gate-local` (G1).**
  `check-secrets.sh` read `$PROJECT_DIR/.claude/skills/process-gate/secrets-allowlist.txt`,
  but that directory is linked read-only to the release runtime at attach time, so a
  project keeping an allowlist there could not attach at all (exit `3`:
  `attachment destination is project-owned`). The allowlist is now read from the
  project-owned overlay `<dir>/secrets-allowlist.txt`, resolved like `run-all.sh`
  resolves local validators (`.agents/skills/process-gate-local` or
  `.claude/skills/process-gate-local`, active harness first). The legacy
  `.claude/skills/process-gate` path (and its `.agents` twin) is still honoured
  read-only with a one-line stderr deprecation notice naming both paths; when both
  exist the overlay wins and the legacy file is ignored, with the same notice.
  See `docs/UPGRADING.md` (`1.3.10` → `1.3.11` adoption).

- **Attach names a missing or non-executable launcher (G2).**
  `attachment_contextual_render_context` returned `5` (`TRELLIS_EX_UNAVAILABLE`)
  with no message when `$HOME/.local/bin/trellis` was missing, and `4`
  (`TRELLIS_EX_STATE`) when it was not executable. Each now emits exactly one
  diagnostic line via `_attachment_diag` naming the expected path and the remedy
  (`docs/UPGRADING.md` "Reinstalling the launcher"). Return codes are unchanged.

- **An exported `DOCKER_HOST` now reaches the process-gate payload (A).**
  The managed dispatcher carried the caller's `DOCKER_HOST` only to prior
  hooks and passthrough shims; `trellis_run_gate_payload` ran the gate under
  `env -i` without it, so a pre-push gate running `docker` could not reach a
  context-based daemon (colima) even with `DOCKER_HOST` exported. The gate
  payload now receives it exactly when the caller had it set (empty-but-set
  stays set, unset stays absent), reusing the same set/unset pair as the
  prior-hook path and never exporting it into the control-plane process.

- **`doctor` warns about Docker reachability in hooks (B).**
  New host-level `docker-host-unset-for-hooks` (docker CLI on `PATH`,
  `DOCKER_HOST` unset, active context not `default`, with the export remedy)
  sits alongside the unchanged colima-fleet `docker-context-not-colima` row,
  and new per-row `docker-not-on-recorded-toolchain` warns when `docker`
  resolves on the caller `PATH` but not on the recorded toolchain `PATH` the
  gate runs with, naming the missing directory. See `docs/UPGRADING.md`
  (`1.3.10` → `1.3.11` adoption, "Docker inside managed hooks").

- **Merge mode refuses without an explicit range (fail-closed).**
  `run-all.sh --mode=merge` defaulted to `main..HEAD`, else `master..HEAD`,
  else `HEAD~1..HEAD`, so a scratch clone with no local `main`/`master`
  gated only the last commit while reporting a merge verdict. Merge mode now
  refuses without `--range` (exit `1`, `merge mode requires --range/--base`,
  before any check); `pg_parse_range` can no longer return `HEAD~1..HEAD` in
  merge mode either. Exit `1` is the BLOCKED code deliberately: the pre-push
  mapping lets exit `2` through as warn, so only `1` fails an ambiguous push
  closed. Push mode and explicit-`--range` invocations are unchanged. See
  `docs/UPGRADING.md` (`1.3.10` → `1.3.11` adoption).

- **A multi-ref push gates every new commit it carries.**
  The managed pre-push derived one range per pushed ref but fell back to
  run-all's default `main..HEAD` when the refs disagreed, so a push from a
  checkout with a stale local `main` (52 commits behind) swept already-merged
  code into the gate. Each branch range is now derived from what the push adds,
  every tag range not covered by a pushed branch tip is gated in turn (tag-only
  pushes gate each tag in turn), and the hook refuses instead of guessing:
  two non-main branch updates with different ranges (a main-targeting ref's
  range wins over other branches), a branch whose remote tip is not local
  (`fetch first`), a new branch with no resolvable remote default or no
  merge-base with it, an underivable tag, and any ref update outside
  `refs/heads/*` and `refs/tags/*` (deleting such a ref is allowed). A push that
  only deletes refs gates nothing; a run with no ref lines on stdin (a direct
  invocation) keeps the default gate. Caveat: a new branch is still ranged from
  its merge-base with the remote-tracking default (`refs/remotes/origin/HEAD`,
  else `origin/main` or `origin/master`); if that ref is stale the range
  over-includes merged commits, which over-gates but never under-gates. Fetch
  before pushing.

- **The secrets allowlist is read from the gated commit.**
  `check-secrets.sh` reads the project allowlist from the gated head's git
  object, not the working tree, so an uncommitted allowlist edit cannot clear a
  finding in the pushed range.

## [1.3.10] - 2026-10-07

### Fixed

- **The stable launcher bundles the group exclude planner; reinstall it after installing
  1.3.10.** The launcher's verified `release` and `upgrade` bundle now also loads
  `scripts/lib/surface-plan.sh` and `scripts/attach-project.sh` from the active CLI payload
  when that payload ships them. `release install` and `configure` never replace a differing
  installed launcher, so on a machine still running the 1.3.9 launcher, adopting a real
  checkout group refuses with `group exclude planner unavailable; use the verified 1.3.10 CLI
  to adopt` (exit 5); singleton adoption is unaffected. This is a launcher change: after
  activating 1.3.10, reinstall `~/.local/bin/trellis` from the release payload and confirm it
  with `grep -c`; see [UPGRADING.md](docs/UPGRADING.md#139--1310-adoption).

- **`usage-federation.bats` T48 runs foreman-start in a private worktree (spec 066, defect l).**
  T48 passed the checkout root as the worktree argument, so a full gate left about 19
  untracked `.agents/agents/*.md` files in the gated clone. It now uses a per-case worktree
  and asserts the root's porcelain status is unchanged.

- **All owner-recorded Pi auxiliaries fail closed (1.3.10 item s).**
  Check-bypass and doctor share presence, ownership and content-hash checks for
  required/advisory hooks, helpers and dormant executables. Symlink bytes must
  match the sealed release's Git blob hashes; files retain recorded SHA-256.
  Literal parent directories are checked separately for real-directory type,
  owner rwx, no group/world write, setuid or sticky bits, and no redirected
  parents (setgid is allowed). Project-authored Pi leaf deferrals fail closed,
  including native registrations, and report "deferred to project file — " with
  a repair hint: move the project file aside, then detach and attach again.

- **Security scans fail closed in unattached clones (1.3.10 item q).**
  Process-gate runs the executing payload's security skill first; project copies
  are fallbacks only. A missing security-gate skill or baseline now FAILs instead
  of warn-skipping, including at pre-push for attached projects. Run
  `run-baseline.sh` before adopting 1.3.10; see [UPGRADING.md](docs/UPGRADING.md#1310-security-baseline-prerequisite).
  Commit the generated baseline JSON so clones and worktrees see it.
  Bypass's pre-attachment warning, the explicit security override and missing
  scanner-binary behaviour are unchanged; the latter is a separate follow-up.

- **Fail-closed gate fixtures match the runner and installed payload.** Pi
  attachment tests isolate global Git signing policy; tag-push fixtures install
  security-gate and commit its baseline; moved rollout fixtures carry the shared
  Pi validator and seal both native registrations without relaxing assertions.

- **Adopted checkout groups can add fresh worktrees (spec 066, t/u).** Adoption
  reconciles the exact shared managed exclude block and every owner's hashes,
  preserving external bytes and original detach restoration data, even at the
  already-selected version. Incompatible deferrals, tamper and competing writes
  refuse; interrupted group publication is recovered by retrying adoption.
  Pre-add checks reject predictable stale plans before Git creation; sync and
  quiet reconciliation print distinct actionable exclude/donor/artifact reasons.
  Existing roots' missing native leaves still require whole-group detach/attach.
  Per spec 066 §2.5(u), every owner's managed block gains the selected release's
  new native-leaf entries and current hashes, while those leaves are not
  materialized in existing roots. A checkout with one owner record adopts without
  group exclude planning. A pending group adoption blocks `attach`, `worktree sync`
  and `worktree add` until `release adopt` is retried with the same selector; a
  `--project` selector without `--fleet` resolves its fleet before recovery, and an
  ambiguous one refuses before any journal is touched. A signal after the
  shared-exclude publication restores the prior bytes, and planning or publication
  refusals name the exclude file and a remedy.

- **Exact-owner idempotent attach reconciles stale registry releases (spec 066 r).**
  When every live sibling has exact ownership at the same release, attach aligns
  only the checkout registry release under checkout/registry locks, preserving
  UUIDs, harnesses, retained unavailable inventory and unrelated writes. Journaled
  recovery rolls forward; foreign bindings, modified owners and mixed live
  releases refuse with named reasons. A second attach makes no registry write.
  The harness selection is read from the checkout's registry binding, not inferred
  from owned paths, so a bound harness with no owned artifacts still reconciles.
  An adopted sibling whose recorded inventory is the complete plan of an older
  installed release for the same harnesses is accepted (adoption does not add
  native leaves); a newly attached tree must match the full current plan, and an
  arbitrary subset, foreign leaf or changed target refuses. A retried attach
  finishes an interrupted managed-hook installation before reconciling.

- **Release-bound test receipts capture provenance at START (spec 066, process).**
  `run-tests-local.py` and direct/shard `run-tests.sh` record UTC timestamp, exact
  head/argv, bash/bats/jq/git/Node/pnpm executable paths and versions, the read-only
  active CLI release pointer and caller PATH before setup/planning. Shards also
  record the effective fenced PATH before tests. JSONL sidecars preserve the timing
  TSV schema and retain START on setup failure, red, timeout or signal; missing
  tools/releases are explicit, not inferred from end-of-run state. Inventory
  `--list`/`--plan` never probe or write sidecars, and runner-owned receipt
  bindings do not leak into nested stages. Probes preserve PATH shim identity,
  use stdout only, and stay killable with the caller's group. Unavailable Python
  or failed capture emits degraded provenance without replacing existing exits.

- **`check-bypass.bats` fixtures pass the public-mirror lint.** Two fixtures named a launcher
  under a fixture home's `.local/` directory, which the mirror's absolute-path lint reads as a home
  directory for a user called `.local`, so `trellis mirror` refused to publish 1.3.9. They now
  use `/fixture/user-home/`.

- `trellis relink --user` restores missing, already-owned symlinks through the
  attachment journal before relinking or release activation. Repairs verify the
  recorded release and HOME safety boundaries, preserve the committed owner,
  and refuse modified destinations or missing sources. Diagnostics distinguish
  missing user destinations from modified ones. Repair recovery discards pinned
  links/stages and re-plans, including after another external deletion; non-signal
  repair failures do not leave a blocking journal.
  **1.3.9 → 1.3.10 caveat:** an interrupted activation can leave a repair journal
  the still-active 1.3.9 runtime cannot recover. Run
  `"$TRELLIS_HOME/releases/1.3.10/payload/scripts/attach-project.sh" relink --user --home "$TRELLIS_HOME" --release 1.3.10`
  directly, then retry `trellis configure --release 1.3.10`. Interruption diagnostics
  print the exact release-specific remedy; see [UPGRADING.md](docs/UPGRADING.md#139--1310-user-surface-activation).

## [1.3.9] - 2026-10-03

### Fixed

- **The managed dispatcher and doctor close the remaining hook-authority gaps (item 8,
  dispatcher).** Prior hooks run with `pnpm_config_verify_deps_before_run=error` (without
  skipping the operator's husky hook). After both the prior hook and the carrier, including when
  the carrier is unavailable, the generated pre-push dispatcher checks that the local setting is
  exactly one literal managed path and the effective value matches, and fails hard on drift
  with the same restore commands. Doctor's local reader keeps a trailing empty value, so a
  managed value plus an empty one is no longer reported as current, and doctor now names multiple
  local `core.hooksPath` values with an exact `git config --replace-all` remedy.

- **A guarded push no longer disarms the managed hooks (item 8, carrier).** The managed pre-push
  (`core-rules/githooks/pre-push` and its byte-identical husky twin) runs verification with
  `HUSKY=0` and `pnpm_config_verify_deps_before_run=error`, so on pnpm 11 a stale
  `node_modules` fails instead of running `prepare: husky`. That install used to rewrite the
  shared `core.hooksPath` to `.husky/_` and leave the next push unguarded. For managed
  attachments, the carrier checks hook authority on every exit once its post-check is armed,
  including early exits and HUP/INT/TERM: the local setting must be exactly one literal managed
  path and the effective value must match, or the push fails hard, printing a command restoring
  the same owner-recorded path that doctor's repair writes and, for worktree overrides, the
  command to clear them. Relative `TRELLIS_HOME` is refused for managed attachments.

- **`check-bypass.sh` distinguishes local attachment from a portable manifest.**
  Reads this worktree's owner record under `TRELLIS_HOME` (default `~/.trellis`)
  instead of assuming `.trellis.json` means Claude is attached. A manifest-only
  clone or CI checkout now warns `not attached`; an attached checkout requires
  its declared harnesses' registrations. Claude accepts hooks in either settings
  file and Codex accepts its rendered `.codex/hooks.json`, but all owner-recorded
  hook events, matchers and commands must match (or the recorded file hash must
  match); an arbitrary surviving command cannot mask stripped hooks. Every
  attached harness pins the owner-recorded runtime anchor. Pi also pins surface
  parents and requires recorded symlinks to resolve to their recorded files
  inside the runtime payload; regular-file artifacts must match recorded hashes.
  Empty, stripped, replaced or deleted registrations still fail, including
  tampering alongside another valid harness. Git discovery ignores exported
  identity variables; project roots must match the owner-recorded worktree path,
  and a nested Git toplevel cannot hide an attached ancestor. Invalid or lost
  ownership and missing expectation baselines fail closed; private owner records
  are opened without following symlinks and must have mode 0600. Regression
  fixtures isolate the Trellis home and cover ownership identity, per-harness
  registration, resolved Pi targets and pre-attachment warnings while preserving
  the unattached Claude cases.

## [1.3.8] - 2026-10-03

### Fixed

- **Local-source mirror publication.** `trellis mirror --source-repo` now works
  with `--apply` and `--push`, using the same commit, tree and parent verification
  as the release remote. Historical changelog entries no longer name local fleet
  projects, so the fleet-identity lint permits publication.

## [1.3.7] - 2026-10-03

### Added

- **Partitioned Trellis source gate with qualified process containment (Spec 064, Spec 062
  Amendment 2).** `scripts/run-tests-local.py` now runs the complete canonical inventory in
  eight LPT shards under a 7200-second deadline (7260 s outer `PROCESS_GATE_TEST_TIMEOUT`
  default), with productive work stopping 60 s early for teardown. `doctor-fix.bats` is split
  into four byte-identical parts plus `doctor-fix-common.bash`. Gate-owned work is bounded by a
  five-signal boundary (registered process groups held as unreaped leaders, an inherited
  sentinel descriptor, the run's own output files, `TRELLIS_GATE_RUN_ID` in the environment,
  files under the run's private tmp) read in-process through libproc/sysctl. Teardown runs
  on every exit and needs two consecutive empty scans; foreign or ambiguous processes are
  never signaled. New exit classes: 70 (containment unavailable or a slot quarantined before
  launch) and 71 (boundary not empty at the end of the reserve). A durable owner-private run
  record under `${TRELLIS_GATE_STATE_DIR:-~/.local/state/trellis-gate}/runs/` is the slot
  quarantine; `scripts/gate-runs.sh status|reap` reads and sweeps it.
  `scripts/check-gate-inventory.sh <base> <head> <aggregate>` proves a gate aggregate covers
  the full inventory and that the doctor split is a pure file split. A red run now keeps its
  aggregate receipt as evidence.

- **`trellis heavy [--lane NAME] [--timeout SECONDS] -- <cmd...>`, a machine-wide slot gate
  for heavy test runs (spec 054).** A run waits for one of `heavy_slots` slots (optional key in
  `$TRELLIS_HOME/config.json`, integer >= 1, default 2, re-read on every 5 s poll), then runs the
  command in its own process group and holds the slot until that whole group has exited — a
  background grandchild still counts. Slots are `flock(2)` locks on
  `$TRELLIS_HOME/locks/heavy/slot-<i>.lock`, so a dead holder frees its slot by dying and there
  is no reclaim protocol. The supervisor is a perl process that never returns to a shell: it keeps
  the group leader an unreaped zombie until the group is empty, so teardown signals cannot reach
  a reused group ID; a `ps` probe that fails or omits the leader is read as unknown, never as an
  empty group, so the slot stays held. INT, TERM, HUP and `--timeout` (counted from launch, not from the wait) send
  TERM to the group, then KILL after `TRELLIS_HEAVY_KILL_AFTER` (default 10 s); exits are the
  command's status, `128+signal`, or `124`; INT, TERM and HUP stay blocked from acquisition until
  the launch is armed, so a cancellation is always `128+signal`. A nested call inside a held slot
  is verified against a dup of the inherited lock descriptor and takes no second slot: the holder
  publishes an ownership token under its lock and removes it before releasing, and a nested call
  must present that token, be granted the lock on the inherited description, and still find the
  token unchanged afterwards, so ownership is proven continuous rather than merely current. `--check` exits 78 on a bad config;
  `--status` lists every slot, including retired slots above a reduced `heavy_slots`. The gate is
  accounting for well-behaved workloads, not a sandbox: a descendant that calls `setsid` escapes.
- **`trellis heavy --light`, a separate light pool (spec 054 Amendment A1).** `light-<i>.lock`
  slots, `heavy_light_slots` in the machine config (integer >= 1, default 4), never borrowed by or
  from the heavy pool. It is for single-file or targeted runs expected to take under 2 minutes;
  a light run past 120 s prints one advisory stderr line naming the threshold and keeps running.
  Holders export `TRELLIS_HEAVY_POOL`, and nested verification takes the pool from that marker,
  so a nested call in either pool inside a holder of either pool takes no slot, at any depth.
  `--status` lists both pools. The process gate stays on the heavy pool.
- **The process gate's test battery runs through `trellis heavy`.** `check-tests.sh` runs
  `trellis heavy --check` first; on 0 the battery waits for a slot and its timeout starts once the
  slot is held, and on anything else (or no launcher) it keeps the old bounded path and prints
  `process-gate: notice (heavy-gate-unavailable: <reason>)`. A failing battery is never re-run.
  `PROCESS_GATE_HEAVY_LAUNCHER` overrides the launcher path.

### Changed

- **Visible Herdr panes are mandatory for delegated agent work.** Workers, reviewers,
  consults, foremen, research, and one-shot `pi -p`/`codex exec` use visible panes;
  only harness-native subagents and Dynamic Workflow agents are exempt. Inject
  the owner rule before SessionStart degradation and document registered one-shot
  panes with exit-preserving output capture and teardown.
- **Pi 1.0 launch forms and adoption.** Document the context-safe reviewer command,
  worktree context/trust rules, fullscreen capture, opt-in codemode/Durable decisions, and
  Gemini 3.8 Flash tool use (0.7.0 panes `--no-tools`; on pi-antigravity 0.9.0 the synthetic
  read-only fixture ran 16/16 correct with tools) in the [adoption ADR](docs/adr/2026-10-02-pi-1.0-adoption.md).
- **The stable launcher relays the caller's environment to `trellis heavy` only.** Every other
  route still starts under `env -i`; the heavy route carries `env -0` as an opaque blob that only
  the supervisor decodes, for the wrapped command, so PATH entries, `DOCKER_HOST` and the rest
  reach the workload. The launcher also forwards HUP, INT and TERM to a heavy run, each as
  itself, instead of deferring them until the run finishes. The child resets the INT and QUIT
  dispositions Bash leaves ignored and acknowledges; a signal that lands before that is queued
  and replayed once it has. This is a launcher change: re-run `trellis configure` to
  refresh `~/.local/bin/trellis`; an older launcher is refused with exit 78 rather than silently
  stripping the environment.
- **`heavy_slots` and `heavy_light_slots` join the machine config's closed key set** in all
  three validators (`trellis-home.sh`, the launcher, `health-checks.sh`) and the machine schema.
  Only `trellis heavy --check` types them, so a bad value disables the heavy gate and nothing
  else.
### Fixed

- **Detach and adopt work on large checkout groups.** `trellis detach` used to exit 4 with
  `jq: Argument list too long` once a checkout's owner records passed macOS's 1 MiB argument
  limit (about 11 worktrees; large multi-worktree projects were affected). State builders now call
  `trellis_jq` (`scripts/lib/trellis-home.sh`): it runs plain `jq` with the original arguments when
  the `--arg`/`--argjson` values total under 64 KiB, and above that passes them through private
  temporary files (`--rawfile`/`--slurpfile`) with byte-identical output.

- **The disk-janitor never deletes Docker volumes.** Every volume-removal path is gone; the
  `docker` scope lists unattached anonymous volume IDs under a report-only heading, and its only
  mutation is the BuildKit cache prune. `trellis launchd` refuses to install, and `trellis doctor`
  reports an error, while any `org.trellis.disk-janitor*.plist` differs from the installer's exact
  ProgramArguments and schedule; renamed agents are reported as disabled. The launchd ACL refusal
  now names the `ls -led` / `chmod -a#` remedy. Spec 059.

- **`detach` and `release adopt` refused silently.** Two projects' pi rollouts stalled
  on `trellis detach` exiting 3 or 4 with nothing on stderr, so nobody could tell owned-file
  drift from a corrupt record or a registry mismatch. The detach refusal sites, and the
  owned-artifact check that adopt shares with detach, now print one line,
  `trellis <detach|adopt>: refused (<code>): <path>`, and keeps its exit class. The codes are
  `owned-file-drift`, `owned-symlink-drift`, `owner-record-invalid`, `owner-path-mislocated`,
  `render-missing`, `render-not-regular`, `render-mode`, `render-reverted`,
  `owned-key-value-changed`,
  `registry-id-mismatch`, `plan-failed`, `journal-invalid`, `journal-mismatch`,
  `artifact-changed`, `parent-not-removable` and `owner-changed`. Artifacts are checked in
  sorted path order, so the path a refusal names is deterministic. A symlinked owner directory
  used to report `already detached` and exit 0; it now refuses with exit 4
  (`owner-dir-symlink`). A detach whose records exist but whose `--harness` matches nothing
  keeps its `already detached` stdout and exit 0, and adds one stderr notice,
  `trellis detach: notice (no-matching-harness): <root>`. Adopt still keeps the attach-time
  owner snapshots, so detach stays fail-closed after adopt.
- **An orphaned owner record blocked attaching a sibling worktree behind a misleading
  message.** A record left behind by a pruned worktree made `trellis attach` print a
  vanished-root line and then `managed exclude block has no matching committed checkout
  ownership`, which points at the wrong cause. Attach now classifies each record against
  `git worktree list` for the checkout the record names and, for a record Git no longer lists,
  prints `trellis attach: refused (orphan-owner-record): <record> (worktree_root <path>
  missing|not-a-worktree); move it to $TRELLIS_HOME/backups/stale-owner-records-<YYYYMMDD>/`,
  one line per record, and exits 3. It never deletes or skips the record. A listed worktree is
  live even while its directory is absent, and a checkout Git cannot list is left to the
  existing checks. When the orphan was the checkout's only record and the managed exclude block
  is still present, a second line (`orphan-owner-sole`) points at the new
  `docs/UPGRADING.md` "Ownerless exclude block" recovery. `trellis doctor` now scans
  `$TRELLIS_HOME/state/attachments/*/*.json` without going through the registry and reports
  each orphan as an `orphan-owner-record` warning, using the same predicate as attach.
- **`foreman-start.sh` keeps panes visible without taking the caller's focus, and aborts a
  failed overflow move.** Panes are created with `--no-focus`, so the operator's focus and
  tab stay put. If moving a pane to an overflow tab fails, the launcher closes it and exits 5
  before any receipt or agent start, instead of leaving a sixth pane in a full tab. Spec 043
  amendment; PR #502.
- **Codex Stop hooks now block as a continuation instead of failing as a hook error.** The
  Trellis Codex Stop hooks printed block JSON and exited 2 with empty stderr, which Codex
  0.157.1 reports as a hook error. They now exit 0 with one `{"decision":"block","reason"}`
  object. PreToolUse/PostToolUse exit-2 blocks write their reason to stderr, `stop-verify`
  reads Codex rollout transcripts (every Codex turn was blocked as `transcript-unusable`),
  and the pi bridge keeps such blocks `enforced`. Claude hooks are unchanged. Spec 045
  amendment; PR #504.

- **The public pi guide did not reproduce the live pi setup (Spec 053 Unit C).** Step 12
  expected `trellis_web_search`, `web_search` and the `cua_*` tools, but no step installed the
  web-search extension, wrote the `cua` server into `mcp.json`, or made the first `/mcp`
  connection that caches the `cua` tool list; an "optional" computer-use row sent readers to a
  0.85.1 version check that fails on the pinned base; and the pins had drifted (pi 0.87.0 →
  0.87.1, `pi-intercom` 0.13.0 → 0.15.0, `pi-meta-oauth` 0.6.1 → 0.7.0). `settings.json` is
  now written whole, including the GPT-6 `modelThinkingLevels`, and step 12 attributes
  `web_search`, `generate_image` and `mcpScript` to the extension, `pi-antigravity` and
  `pi-mcp-adapter` instead of pi built-ins. `core-rules/pi/extensions/trellis-web-search.ts`
  and `opencode-go-2.ts` are tracked byte-identical to the live copies, and the guide installs
  them from there. Every block that writes a file is tagged `<!-- pi-guide:file <path> -->`;
  the new `scripts/pi-guide-parity.sh` replays only those blocks into a temporary HOME. It
  runs no shell: each line must be an allowlisted file operation (`mkdir -p`, a heredoc, `cp`
  or `install` from the repository, `chmod`, `rm -rf` of the tagged path itself) with every
  destination resolved inside the temporary HOME and confined to its tagged path (`mkdir -p`
  included, which may create only the tagged path or its ancestors). Repository sources may
  contain no symlink at all, an unquoted heredoc expands `$HOME` only at a variable boundary,
  and only a passing render is emitted. So a wrapped `env security …` or
  `command npm …`, arbitrary code, or a `~/../..` tag is refused. It checks JSON (lockfiles
  included), secrets, residual `/Users/` paths and byte identity with the tracked sources, and
  with `--against-live` compares the six rendered files with `~/.pi/agent` read-only. The
  replay covers 8 tagged blocks. Step 4's `auth.json` block is a Python merge that preserves
  existing OAuth objects, which the allowlist refuses by design, so it is untagged and relies
  on its own Verify block. Step 3
  now ends each Keychain command in a bare `-w`, so `security` prompts for the key and it
  never enters a process argument list. The mirror lint's path-scoped allowance covers exactly
  the tracked extension with four exact tokens (`Antigravity`, `ANTIGRAVITY`,
  `antigravityError`, `searchAntigravity`) and no prefix class.
- **Held from the public mirror pending security review (Spec 053 C7).** The cross-family
  review of `trellis-web-search.ts` returned BLOCK: its fallback runs a general local Codex
  agent with the operator's credentials on a model-written query, raw error text reaches the
  model, an aborted request still launches the fallback, there is no call budget, and the
  query is passed without `--`. The file stays byte-identical to the live copy (changing it is
  an operator decision) and is added to `payload_no_publish`, with the parity script and its
  tests. `AGENT_PI_SETUP.md` and `docs/PI-COMPUTER-USE.md` leave the sync allowlist without a
  prune, so the previously published copies of both stay public, unchanged, until approval;
  the computer-use doc's update describes the held guide's base, so it cannot publish alone
  without the public docs disagreeing. Step 12 now states what the fallback runs.

## [1.3.6] - 2026-09-27

### Changed

- **The herdr-foreman roster moved to GPT-6, and GPT-5.6 Terra was retired** (spec 052, operator
  directive 2026-09-27).
  - Catalog agents: `sol` (`gpt-6-sol:high`) is the workhorse for well-specified coding and for
    reviews of non-OpenAI output; `sol-xhigh` is the foreman seat; `sol-max` is an exact
    selection. `luna` is pinned at max. `astra` (`gpt-6-astra:high`) takes hard work only.
  - Every `gpt-5.6`/Terra id left the live roster, the pi agents, recipes and routing docs. A
    sweep test with a checked-in record allowlist keeps it that way.
  - Claude Opus 5.5 joins the catalog as the `opus` verdict seat, with harness `claude-code`.
    Receipts carry `launcher: apex` for it, and it is never dispatched on pi. The OpenUsage
    `claude` report now maps to provider `anthropic`, so the seat obeys real quota.

### Fixed

- **The `AEO contract, static, and entrypoint` stage failed every PR gate on a host whose
  `ruff` resolved to 0.16.7.** Both gate rows — the `aeo_static_and_python` stage in
  `scripts/run-tests.sh` and `PROCESS_GATE_LINT_CMD` — ran bare `ruff check`, so the rule set
  was whatever the resolved binary enabled by default. With no config file and no `RUFF_*`
  variable anywhere, 0.16.7 enables a wider set than 0.15.5 (the version CI pins) and reported
  `Found 35 errors` (TRY004 21, UP035 5, I001 4, RUF100 2, SIM117 2, BLE001 1) that 0.15.5
  does not. Both rows now pin the rule set on the command line: `ruff check --isolated
  --select E4,E7,E9,F`, and the stage runs `ruff format --isolated --check`. No config file
  ships, so the installed `aeo-gate` skill does not override consumers' lint settings. The
  stage also prints `ruff: <path> <version>` so every gate receipt names its binary. New
  `scripts/tests/ruff-rule-pin.bats` asserts both command strings literally and that the skill
  ships no ruff config; removing either pin turns it red on any machine. Spec 058.

- **The weekly `test-health` launchd job halted without auditing anything.** Its runner fed the
  raw `scheduled-tasks/test-health/prompt.md` template to `claude -p`, so the
  `{{TASK_ROOT}}`/`{{OUTPUT_ROOT}}` placeholders reached the model unfilled and the 2026-09-21
  run stopped at its own preflight. The installer resolves and pins home, fleet, checkout and
  stable launcher in the plist. Each scheduled fire locks before re-materializing through that
  launcher, validates a ready manifest with no planned errors and a placeholder-free prompt,
  then dispatches the exact materialized bytes from the canonical checkout. `--smoke` checks
  the existing materialization without locking, materializing or invoking Claude. The old
  `--smoke` passed against the broken prompt; the regression suite now exercises each refusal.
- **Managed project gates now have a per-run private writable HOME.** macOS turbo and Vercel CLI auth lookups could not use `HOME=/dev/null` despite writable XDG directories, blocking pre-push checks. The gate HOME is mode 700 inside the command scratch and is removed with it; failed creation refuses the gate before running project code. Control payloads retain `HOME=/dev/null`, prior hooks retain the caller HOME, and Git/XDG/Corepack isolation remains unchanged.
- Forward caller `DOCKER_HOST` (but never `DOCKER_CONTEXT`) to prior pre-push
  hooks and passthrough project hooks, so Colima socket settings survive Trellis
  hook isolation. Doctor now reports macOS Docker CLI/context hazards and
  informational Docker Desktop/Colima states; the operational gotcha documents
  the Colima-only setup.

- **SessionStart reported `merge_reviewer: NONE` and `refuter 1/3` in every session, whatever
  the quota.**
  - Cause: every verdict seat had to be distinct from every other one. Beside an OpenAI
    producer that needs six other families, and the roster had three.
  - The rule is now per role: each verdict excludes the producer's family; the security
    reviewer differs from the reviewer; the refuter's three seats are pairwise distinct and
    exclude the reviewer's family. It applies to every eligible trail entry, not only the
    chosen row, and resolution order is explicit rather than JSON key order.
  - One fixture set of 18 crafted artifacts runs through the resolver, both SessionStart hooks
    and the Stop-hook code reviewer.
  - `resolve-roles.py --panel … --finding-author` implements the refuter quorum (a seat in the
    finding author's family is recused).
  - Live resolve with every provider healthy: no DEGRADED role for any producer family.

## [1.3.5] - 2026-09-22

### Fixed

- **`doctor` reported `skill_roots_for_harnesses: command not found` against every 1.3.0
  attachment, failing three checks that were not actually broken.** The launcher emits
  `TRELLIS_LIBS_PRELOADED=1` and preloads the libraries in its `LIBRARIES` tuple; every library
  guarded by that flag skips sourcing its own dependencies when it is set. Spec 049 made
  `skill-roots.sh` a dependency of `surface-plan.sh` and added it to the surface-plan bundle's
  `SOURCES`, but not to `LIBRARIES` — so in the launcher's main shell the flag promised a
  definition nobody loaded, and `managed excludes`, `native surfaces` and `manifest leaves`
  each reported the payload as invalid. The bundled subprocess path was always correct, which
  is why `release install` and `release verify` passed and only `doctor` failed. Measured on a
  live 1.3.0 adoption: 3 of 7 doctor errors on the one adopted project, cleared by adding the
  one entry. Two regression tests, both proven to fail with the entry removed: a closure check
  that every `TRELLIS_LIBS_PRELOADED`-guarded dependency appears in `LIBRARIES` — which catches
  the class, not just this library — and a live source of exactly the preloaded set, read from
  `LIBRARIES` rather than hardcoded, asserting `skill_roots_for_harnesses` resolves afterwards.
- **`pre-push` judged a feature branch's entire history instead of what the push adds.** The
  hook derived a `--range` only for refs targeting `main`/`master`; every other push left it
  empty, so `run-all.sh` fell back to `main..HEAD` (or `master..HEAD`) and gated every commit
  on the branch. In one attached project that blocked a feature push on 1,134 pre-existing
  lint errors and old placeholder credentials the push never touched. Every pushed ref now
  derives its own range: an update gates `<remote_sha>..<local_sha>`, a new branch gates from
  its merge-base with the remote's default branch (resolved from `refs/remotes/<remote>/HEAD`,
  then `<remote>/main`, then `<remote>/master` — never assumed), and a deletion is skipped.
  Fail-closed behaviour is kept: a remote tip missing locally, an unresolvable default branch,
  or a multi-ref push whose refs disagree on a range leaves `--range` unset so `run-all.sh`
  scans its broader default. A `main`/`master`-targeting ref still selects `--mode=merge` and
  its range wins. Both hook copies (`core-rules/githooks`, `core-rules/husky`) stay identical.
  Nine regression cases in `scripts/tests/pre-push-range.bats` run against both copies; five
  fail on the previous hook.

## [1.3.4] - 2026-09-22

### Fixed
- **Public-mirror publication unblocked.** Removes a fleet project identifier from a `spec-gate.bats` comment (introduced in #494), which failed the mirror publication lint and blocked every publish. Supersedes 1.3.3, which was tagged instance-side only and never published to the mirror; it carries the 1.3.3 pi setup parity payload (guide at pi 0.87.0, `omp-statusline` fork source) unchanged.

## [1.3.3] - 2026-09-22

### Fixed
- **Pi setup guide parity with the operator machine.** `AGENT_PI_SETUP.md` now pins pi `0.87.0`, the six active npm packages (`pi-intercom` 0.13.0, disabled upstream statusline 0.50.2, `pi-codex-compact` 0.53.3, `pi-meta-oauth` 0.6.1, `pi-antigravity` 0.7.0) plus the local `pi-mcp-adapter` path, the `openai-responses` account-2 provider, five OAuth flows, the 19-segment `omp-statusline` footer config, and the 22-tool surface. The `omp-statusline` fork source ships at `core-rules/pi/statusline/omp-statusline/` so the guide's copy step resolves. Previously a mirror checkout following the guide rendered the old 11-segment footer with no usage row.

## [1.3.2] - 2026-09-19

### Fixed
- **First-class `pi` harness support.** The scheduled-task snapshot
  canonicalizer, portable policy loader, legacy config validator,
  `show-config` policy check, and `onboard --harness` now all admit `pi`
  alongside `claude`/`codex` (the registry schema, registry write path, and
  attach flow already did). Previously a single pi-attached row made every
  task materialization fail closed with `invalid strict registry snapshot`,
  so no audit in the fleet could run. `onboard-project.sh` also accepts
  `--harness pi` and forwards it to attach.

## [1.3.1] - 2026-09-18

Spec 050 (`specs/050-lean-enforcement/`): gate rows must not render clean over work that never ran.

### Fixed
- **process-gate aggregator (C7-F18).** An unset, empty or blank-only `PROCESS_GATE_STACK_VALIDATORS`
  with a declared profile renders the Stack profile row `warn`, never `pass`; a `check-slop.sh` that
  exits nonzero or prints a token outside the contract fails the Anti-slop row instead of `n/a`.
- **check-slop.sh (C7-F15).** An unresolvable `--range` fails visibly; scanner, native-parser and
  ratchet/sort failures degrade the row and are named, never swallowed by `|| true`.
- **check-tests.sh (C7-F17 residual).** The coverage command runs under the portable timeout with
  its exit captured; mutation clone/checkout, control and mutant stderr reach the warning.
- **Review hooks (Claude and Codex).** The `.review-done-<hash>` marker is keyed on the full diff,
  not the 200,000-byte reviewer payload; an over-cap diff reports the review incomplete and writes
  no marker, so the next Stop re-reviews.
- **herdr-foreman probes (C7-F02, C7-F03, C7-F28).** Roster check asserts set equality; the
  durability probe runs under a temporary HOME; the three identical RPC cleanup blocks live in
  `tests/probe_lib.sh`; dead `read_probe`, an unreachable render fallback and `tick.sh`'s unused
  `SKILL_DIR` block are gone. `roles.json`'s `harness` property is kept: a test reads it.

### Added
- **Push-callback protocol.** A worker's or foreman's final act is `herdr agent prompt <apex-pane>`;
  the apex waits with a backgrounded `herdr agent wait`, never a sleep loop. Live probe receipt in
  `specs/050-lean-enforcement/CALLBACK-PROBE-2026-09-18.md`; `foreman-start.sh`'s session-binding
  poll now uses `herdr agent wait`, and its two remaining bounded backoffs carry `SAFETY:` lines.
- **Broken-tool fixtures** for every live anti-slop native lane (oxlint, ruff, mypy) and the dormant
  Go fragment: a crashing engine degrades, never renders clean.
- **Advisory `actionlint` and `shfmt -d` validators** for the Trellis repository itself
  (`.claude/skills/process-gate-local/validators/`, repo-local, not a payload leaf). With the binary
  absent they render `unavailable` (warn), never pass. Promotion to required is a separate posture
  change after the observation period.


### Changed
- **Loop budget rates are standard list prices, not promotional ones.** Trellis runs on
  subscriptions rather than metered API keys, so a promotional API rate is never what the
  fleet is charged and a ceiling derived from one over-buys work the moment the promotion
  lapses. `usd_per_mtok` moves 25.00 → **50.00** (Claude Fable 5.1 output, verified
  2026-09-18): the fleet runs Opus 5 ($25/MTok) and Fable 5.1 ($50/MTok), and the
  documented rule is to price the most expensive model a loop may reach, so the $1000
  fallback ceiling now maps onto 20,000,000 output tokens instead of 40,000,000.
  `codex_usd_per_mtok` moves 10.00 → **50.00** (GPT-6 Astra standard output); GPT-5.6
  Sol's published $4/$20 is promotional at least through 2026-11-21 with no published
  post-promotional price, so the GPT lane is deliberately metered at Astra's standard rate.
  Also corrects a stale note: Sonnet 5's scheduled rise to $15 on 2026-09-01 was cancelled.

## [v1.3.0] — 2026-09-17

### Added

- **User skills are stored by Trellis, not copied into each harness.** Skills a harness loads
  from the home directory now have two canonical locations: Trellis-authored skills stay in the
  verified release payload, and third-party skills live as real directories under
  `$TRELLIS_HOME/skills/<name>`. Harness skill directories hold only Trellis-owned symlinks.
- **One harness table for user skills** (`scripts/lib/skill-roots.sh`): `claude` →
  `~/.claude/skills`; `codex` and `pi` together → `~/.agents/skills` (one shared link); `pi`
  alone → `~/.pi/agent/skills`; `codex` alone → `~/.codex/skills`. A live probe of Codex 0.154.0
  confirmed it discovers both `~/.agents/skills` and `~/.codex/skills` and lists a name present
  in both twice. The manifest validator rejects a user skill link that would expose one name
  twice to a harness.
- **`trellis skills list|import|link|unlink`.** `import` moves a skill directory into the store,
  deletes other same-name copies in harness roots only when they are identical
  (`diff -r`, ignoring `.DS_Store`), replaces harness symlinks that pointed at the source, and
  links it per its optional `trellis-skill.json` harness set (default all three). Any differing
  copy or unowned path refuses before mutation. Links are recorded in
  `$TRELLIS_HOME/state/user-skills.json`; nothing unowned is replaced.
- **`doctor` reports user skill roots.** It warns on real directories (stray copies), dangling
  or foreign links, and a name visible twice to one harness. Claude.ai-synced skills and Codex
  system skills are exempt. Report-only.

### Changed

- The user surface now links `trellis-computer-use` into `~/.pi/agent/skills` from the release
  (`core-rules/pi/computer-use`, which gains the cursor-overlay guidance), replacing the hand-copy
  step in `docs/PI-COMPUTER-USE.md`. A hand-placed identical copy migrates with
  `trellis attach --user --adopt-identical`.

## [v1.2.1] — 2026-09-08

### Fixed

- **`check-docs.sh` no longer fails a release gate from a SIGPIPE race.** Three membership tests
  piped the whole changed-file list into `grep -q`. Under `set -o pipefail` `grep -q` exits at the
  first match, `printf` then takes SIGPIPE and returns 141, and the pipeline reports 141 — so the
  check concluded "not found" *because* the match succeeded early. On a 669-path, 59,153-byte range
  this produced a spurious `CHANGELOG.md: not updated despite code changes` in 19 of 200 trials and
  blocked the 1.2.0 gate. All three sites now use a herestring: 0 of 200 with the target present,
  and still 0 of 50 false positives with the target genuinely absent, so the checks are not no-ops.
  This fixes **these three sites only**, not the class; the other pipe-into-`grep` sites in the gate
  were assessed and carry single-line payloads that cannot fill a pipe buffer.
- **The public web-search guide now publishes with the adapter.** `docs/pi-web-search.md`
  carries the opt-in configuration and the stated limitations, and
  `core-rules/skills/herdr-foreman/SKILL.md` references it, but it was absent from the mirror's
  sync allowlist — so the adapter would have shipped publicly with its documentation
  unreachable. Added as a single allowlist entry. Its provider prose uses the lowercase
  provider id, and the lint scope covers this one guide for the literal environment names it
  documents; another docs page carrying the same name still fails, so this is not a docs-wide
  allowance. Three links into the private instance repository are named rather than linked,
  since those targets are not part of the mirror, and the "release candidate until published"
  line is removed because publication makes it false. The four frozen adapter hashes are
  unchanged.
- **The public mirror can publish the Spec 047 web-search adapter.** `lint_mirror` flagged the
  adapter's own public contract as a stale retired-harness reference: its environment-variable
  names, its exported transport symbol, the provider host fragment, the wire `ideType` value and
  the provider's standard spelling. The allowance is **path-scoped** to
  `core-rules/pi/web-search/**` and `scripts/pi-web-search-tests.sh` and enumerates exact whole
  tokens; a global relaxation was rejected because it would let a retired-harness reference through
  anywhere in the tree. `AntiGravity`, the retired harness's distinctive spelling, still fails
  everywhere including inside the scoped paths. No path is skipped and no rule is disabled: the
  private-path, fleet-identity and proxy-token guards are untouched.

## [v1.2.0] — 2026-09-08

### Added

- An opt-in Pi web-search adapter backed by the registered Antigravity OAuth owner. It obtains an in-memory token and project envelope through Pi's supported owner API only, never opening or mutating a credential store, confines production file I/O to one explicitly selected bounded regular config file, issues a single request with no retry and no fallback endpoint, model, auth owner or header variant, fails closed on unsupported platform tuples, and never fetches a received URL. Its cost receipt excludes the query, the answer, source URLs and titles, citations, raw stream and token or project values.
- An honest session cost and efficiency disclosure adjacent to the existing digest and guidance output. It reports a modeled output subtotal with its configured rate and the actual meter scope, marks unavailable fields unavailable rather than inventing a zero, and makes no total, bill or lower-bound claim.
- A registered stage covering the Pi web-search adapter's deterministic tests through a fenced offline runner, so the adapter's 175 Node tests run in the normal local gate rather than resting on retained receipts.

### Fixed

- Report an unparseable test summary as a result with a receipt instead of aborting the fenced runner: the summary parse ran under `set -e` with `pipefail` and exited before writing its diagnostic or receipt.
- Pin the Node test reporter the fenced runner parses and strip `NODE_OPTIONS` and `NODE_TEST_CONTEXT` inside the fence, so an inherited reporter cannot silently change the output protocol or make Node reject the run.
- Escape the fenced runner's JSON receipt fields, and hash files from stdin, so a path containing a quote or backslash no longer produces an unparseable receipt or a digest shifted one character left while the fence-versus-source comparison still passed.

### Documentation

- Document the opt-in Pi web-search profile, its owner boundary and the routes actually verified: the Meta parent is the only qualified route; the native Codex and Luna parents are registered unrun; the Gemini and OpenAI parent families are unverified.

## [v1.1.0] — 2026-09-07

### Added

- An opt-in Pi computer-use skill routing web tasks to a dedicated headless browser and native-app tasks to Cua Driver, with explicit background delivery and observed UI verification.

### Fixed

- Make the real-manifest publication test validate both private source manifests and already-projected public manifests, retaining missing-source checks and every-harness closure assertions.
- Preserve structured MCP results alongside text and images in the qualified Pi adapter, so Cua snapshot tokens and active-app flags reach the model. The optional installer checks package identity and complete source digests before replacing a file; regression tests cover content preservation, idempotence and refusal on drift.

### Documentation

- Preserve the add-only render and template-removal delivery contract in the portable inheritance guide, so the gotchas cleanup does not leave it only in a private archive. Point its documentation check at the portable guide.
- Add an opt-in Pi 0.85.1 computer-use profile with Cua Driver 0.23.2, a patched pi-mcp-adapter 2.32.1, and agent-browser 0.36.0. Keep tools in a separate locked prefix, preserve existing Pi settings, and document background verification, multi-monitor overlay and macOS Spaces limitations, and rollback. Trellis attachment does not install or grant these tools automatically.
- Rewrite the public and operator READMEs with architecture and upgrade diagrams, and add a verified 1.0.0 migration procedure covering stable launcher replacement, explicit Pi selection and shared worktree preservation. Correct current setup and upgrade examples to select Pi.

## [v1.0.0] — 2026-09-06

### Added

- A shared behavior contract for Claude Code, Codex and Pi, with native action normalization, Pi extension and worker context, portable verification receipts and task recovery.
- Capability reports that distinguish observed enforcement, advisory behavior, unsupported features and unknown native state.
- Evaluation cohort identities, wiki proposal refinement and native Pi evaluation adapters. The held-out pilot found equal pass rates with and without the skill; it did not justify skill promotion.
- Canonical skill discovery in the management checkout without attaching it to a mutable runtime.

### Fixed

- Preserve shared attachment ownership, registry agreement and project-authored surfaces through partial detach, recovery, repair and explicit release adoption.
- Allocate managed command scratch under the verified local home. Preserve native hook arguments, stdin and prior-hook status through the managed dispatcher.
- Reject failed or empty hook generation before publishing attachment or adoption dispatchers. Refuse blank hooks during ownership validation; malformed adoption targets leave the current hooks and release intact.
- Reconcile scheduled inputs, usage estimates, routing guidance and proven obsolete consumers. Export the portable Pi surfaces through the public projection.
- Confine test Git mutations and fixture cleanup to disposable roots. Restore real release dependencies in fixtures and bound the local runner to four shards, with two concurrent cases in ten audited suites and a one-hour deadline.

## [v1.0.0-rc.54] — 2026-09-04

### Fixed

- **The same jq `//` false-collapse in the managed-exclude check, surfaced by fixing the first one.** `exclude.managed_by_attachment` was read as `.managed_by_attachment // empty`, so every worktree that does not own the shared exclude block — one owner per checkout, so all the others — reported `managed excludes: owner managed-block state is invalid`. It was invisible while the hook-authority failure short-circuited the rest of the row: at rc.52 only 13 of 21 rows evaluated the exclude check at all. Both boolean reads now go through one `hc_json_bool` helper; a sweep found no other boolean read through `// empty`.

## [v1.0.0-rc.53] — 2026-09-04

### Fixed

- **Every secondary worktree in a multi-worktree checkout reported a phantom ownership error.** The shared-hook-authority scan read `.git_hooks.enabled // empty`, and jq's `//` treats `false` as absent — so the non-hook-owning worktree the scan exists to bless collapsed to empty and fell through to `corrupt`. Their hooks were live all along (shared `core.hooksPath`, executable `pre-push`); the error was a false positive that also masked real findings in the same field. Two worktrees in one consumer and one in another now report `shared`.

- **Owned-artifact verification refused with a bare `return 3` naming nothing.** Locating which of ~200 owned leaves had drifted required `bash -x` on the whole detach — which is what made the affected consumer's stall at rc.46 take hours. It now names the artifact and its recorded kind, and separately names an owner record whose worktree root no longer exists, the state `registry deregister` creates by design when it leaves owner records behind as recover evidence.

- **`registry deregister` could not remove the row that broke the listing.** It selected through the strict reader, which fails the whole listing on any row whose path is present but unresolvable as a canonical Git worktree — the exact row deregister exists to remove. Selection now uses the diagnostic reader; the write still re-reads under the lock and stays strict.

## [v1.0.0-rc.52] — 2026-09-04

### Fixed

- **Attach durability: silent `exit 3`/`exit 4` paths in attach, detach, recover and adoption now name what failed.** The managed exclude block, pending detach journals, detach owner-transfer mismatches, `core.hooksPath` races and dead registry rows all had bare `return "$TRELLIS_EX_CONFLICT"` with no message; each now prints the path, the expected and actual hashes or the phase counters that explain the refusal. `registry deregister --fleet NAME (--project ID | --root PATH | --worktree-root PATH) [--force]` removes registered worktree rows, refusing a row whose path still exists unless forced — the missing tool for the dead rows that block a whole checkout group from adopting. `adopt` names the offending rows and points at it. Detach now verifies it actually restored `core.hooksPath` and warns loudly when the restored path leaves pushes UNGATED until re-attach. Adoption reports owned keys the new template no longer carries as `left in place (no longer in template)` instead of showing no drift.

- **Release verification was `O(entries)` process spawns and ran up to six times per adopted row.** `release_store_verify_path` shelled out per manifest entry (10,000+ `ls`/`git hash-object` spawns over a 2,821-entry tree), which is what made `release adopt --all` take 2h10m for 16 projects. Hashing and permission collection are now batched through one `git hash-object --stdin-paths` and one `xargs ls`, and a successful verification is memoized for the shell process that performed it. **57.852s → 5.581s** on a sealed copy of live rc.40 (2,834 entries), with what is verified unchanged: tampered bytes, tampered oids and extra payload files are still refused, failures are never memoized, and each memo key carries the owning shell's `$$` so a forked child re-verifies rather than inheriting a stale success verdict across a process boundary.

- **`attach` refused every normal interactive PATH on macOS.** The attach-durability work hard-refused any PATH entry with a symlinked component, and `/System/Cryptexes/App/usr/bin` is line 2 of `/etc/paths` on macOS 13+ behind a symlinked `/System/Cryptexes/App` — so `trellis attach` exited 5 on a stock login shell, which is the defect that work set out to remove. Symlinked and trailing-slash entries are canonicalized again, with the entry, its resolved target and the symlinked component named on stderr. Relative entries, control characters, real non-directories, unresolvable directories and a resolved target that is itself non-canonical still refuse; a symlink dangling at any component is skipped like any other missing entry.

- **Spec 044 de-slop, cohorts C6 and C8: evidence-doctrine sweep over `core-rules/hooks` and the Claude/Codex hook twins.** ~10,000 lines across 195 files, every hunk tracing to an approved unit in `specs/044-de-slop` (71 scan units and 2,164 rows in phase 1, triaged to 236 approved fix units with per-unit operator decisions in phase 2). C6 and C8 ship together because a twin pair must change together: landing a hook fix without its twin is exactly the Claude/Codex drift the twins exist to prevent, and it is invisible to typecheck, lint and tests — it surfaces only when a session runs under the other harness. Size exception recorded in `docs/adr/2026-09-04-de-slop-c6c8-single-pr.md`.

- **Skill I/O now fails closed instead of swallowing incomplete data (de-slop C7).** Quota reports missing `stale`, expiry, or `errors` are dropped with a diagnostic rather than treated as healthy; PR hygiene, secrets scan, wiki `mark-stale` writes, and security scanners (garak/gitleaks/llm-call) propagate git/scanner/lock failures instead of exiting 0; foreman prompt failures surface to the caller. Wiki write tests cover unavailable `fcntl` and rollback/temp-cleanup errors. Tick path in the foreman HANDOFF template is `core-rules/skills/execute/scripts/tick.sh`; roles state stays at `~/.trellis/state/roles-resolved.json` after the main merge.
- **Managed git-hooks dir now passes through every previous project hook.** Attach set `core.hooksPath` to `~/.trellis/state/git-hooks/<checkout-id>/`, which held only the `post-checkout` and `pre-push` dispatchers, so every other project hook under `previous-hooks-path` (husky `pre-commit`, `commit-msg`) went silently inert. Attach, relink, and release adoption now write a deterministic pass-through shim for each executable standard hook name found under `previous-hooks-path` (relative paths resolve against the checkout root); each shim re-executes the previous hook with the caller's `PATH`/`HOME`/`TMPDIR`/`TMP`/`TEMP`/`LC_ALL` plus every `GIT_*` variable present at entry (`GIT_INDEX_FILE`, `GIT_AUTHOR_*`, … so lint-staged/husky partial commits keep working) — the exact prior-hook delegation contract, with `env -i` semantics for everything else and no control-plane sanitization — and exits 0 when the previous hook is missing or non-executable. Validators accept the shims as managed files (regenerated and compared like the dispatchers, fail-closed on tampering), detach removes them, and any gain or loss under `previous-hooks-path` is re-synced by the next attach, relink, or release adoption — there is no background watcher. Doctor's `git hook authority` drift line now names the likely cause (``husky`` ``prepare`` after a package install resets `core.hooksPath`) alongside the absolute-path remedy.

## [v1.0.0-rc.51] — 2026-09-04

### Fixed

- **`pi auth check` is not a liveness probe, and trusting it produced a wrong roster "fix" in rc.50.** It does not load user packages or extensions, so it answers `provider_not_found` for every plugin-registered provider even while that provider dispatches fine. Probing by actual dispatch (`pi -p --model <id>`) gives the real picture: `antigravity/gemini-3.8-flash`, `opencode-go-2/muse-spark-1.3-contributor`, `xai/grok-4.6`, `meta/muse-spark-1.3-contributor` and `opencode/muse-spark-1.3-contributor-free` all answer; only `xai-oauth/...` and `google-antigravity/...` are genuinely not found, and `opencode-go` answers with a 401 credits error. rc.50 moved `cheap-2` from `opencode-go-2` to `opencode-go` on the strength of the bad probe, pointing a working lane at the one account with no balance. Reverted. The `xai-oauth` to `xai` half was correct and stands.

- **`PROVIDER_NAMES` in the usage adapter is an allowlist, not a rename table, and antigravity fell out of it.** A provider missing from that map is dropped with `provider-dropped: unmapped-provider`, so it can never report quota. The roster's `provider` field is also the dispatch prefix — `resolve-roles.py` refuses any model that is not `<provider>/...` — so when the roster was corrected to pi's `antigravity/` prefix, the adapter's `google-antigravity` output stopped matching and a provider sitting at 99% headroom was refused as `no-report`. Now mapped to itself. The same diagnostic showed **`opencode` had never been mapped at all**, so the Zen lane's real session/weekly/monthly budgets were invisible to the resolver and the route passed only on its `metered: prepaid` declaration; it now reports properly ($12 per 5h session, $30 weekly, $60 monthly, all provider-wide).

- **The Meta Muse Code subscription and the OpenCode Go 1 account are now roster lanes.** `muse-meta` (`meta/muse-spark-1.3-contributor:xhigh`, the subscription reached through `pi-meta-oauth`) and `cheap-1` (`opencode-go/...`) join the foreman, implementer and deep-work chains as reportless Muse fallback for when Codex quota is exhausted. Neither publishes an OpenUsage report. `cheap-1` is placed LAST in every chain: Go account 1 answers `401 CreditsError: Insufficient balance` today, and a `metered: prepaid` candidate is eligible without a usage report, so ahead of a working lane it hands the foreman a route that dies on its first call — which is exactly what happened twice on 2026-09-04. `muse-meta`'s 5h window is small: a single foreman exhausted it in ~50 minutes on 09-03, so it sits behind the two Go/Zen lanes rather than ahead of them.

- **`xai` declared unmetered, by operator ruling.** It publishes no OpenUsage report, and refusing it as `no-report` left every verdict role degraded whenever Codex was exhausted — which is most of the time this week. `UNMETERED` is an operator assertion of headroom, not a measurement, which is why it is set by ruling and named in the code comment.

Net effect on the resolver, live: degraded roles drop from five (`foreman`, `hard_implementer`, `security_reviewer`, `merge_reviewer`, `refuter`) to two. `scout` and `reviewer` resolve to `antigravity/gemini-3.8-flash:high` at 0.99 reported headroom; `hard_implementer` and `security_reviewer` to `xai/grok-4.6:xhigh`. `merge_reviewer` and `refuter` remain degraded because only three families are reachable with Codex exhausted and each verdict role must draw a distinct one — honest scarcity, not a defect.

## [v1.0.0-rc.50] — 2026-09-04

### Fixed

- **The process gate's main checks ran unbounded on macOS, turning a hung command into a silent multi-hour `git push`.** `run_check` in `core-rules/skills/process-gate/scripts/check-tests.sh` guarded its ceiling with `command -v timeout` and had no fallback, so on any host without GNU timeout — every stock macOS box — typecheck, lint and tests ran with no limit at all. Measured 2026-09-04: two pushes from the affected consumer sat in the test leg for 3h17m and 3h45m against a half-dead Docker daemon whose client calls never returned; `git push` simply never came back, with no tell in the session. The portable `run_with_timeout` (perl process-group + SIGALRM) already existed in the same file for the mutation probe and is now shared. Where no bounded runner is reachable at all the check still RUNS and the gate emits one warn naming the condition — refusing to run was tried first and is worse, since it turns the gate into a silent skip whenever PATH is minimal. Exit 124 (GNU timeout) and 142 (the perl path) are reported as "exceeded Ns and was killed" rather than "exited 124", which reads like a test failure. Also un-skips the ceiling test that was gated on `command -v timeout` — skipped on exactly the platform where the ceiling was not being applied. `check-tests.bats` 31/31.

- **The reader guard denied every `gcloud`/`kubectl` output pipeline.** GCP and Kubernetes resource identifiers embed a literal secrets-directory segment (`projects/<num>/…`, `namespaces/<ns>/…`), and those appear as *arguments* to `grep`/`sed`/`awk` when post-processing command output, where no file is read. `core-rules/hooks/block-destructive.sh` denied all of them. The affected consumer had worked around it by replacing its owned hook symlink with a local copy — the right fix in the wrong place, since it also blocks detach. Upstreamed, and tightened against a hole the local version had: it stripped any path containing a segment literally named `projects` or `namespaces`, so a genuine read of `/Users/<me>/projects/<app>/…/creds.json` was silently allowed. Two guards close that — the command must actually invoke `gcloud` or `kubectl`, and the identifier must start at a token boundary. `block-destructive.bats` 34/34, six new tests.

- **Three roster entries named providers pi does not register, and the foreman role had no eligible candidate at all.** Probed against the live install: `xai-oauth`, `opencode-go-2`, `meta` and `antigravity` all return `provider_not_found`, while `opencode`, `opencode-go`, `openai-codex` and `xai` are ready. `grok` and `security-reviewer` move to `xai`; `cheap-2` moves to `opencode-go` (same model id, the registered account). That is the silent-drift defect logged on 09-03, where the resolver still returned `dispatchable: true` and two dispatches ran into silence. `meta` and `antigravity` are left alone — genuinely absent from pi despite installed plugins and stored credentials, and guessing another id would be a silent substitution rather than a correction. Separately, `sol` is Codex-weekly-exhausted and `grok` publishes no usage report, so `foreman-start.sh` refused with `no foreman candidate has quota`; the chain is now `sol -> cheap -> cheap-2 -> grok` and resolves to `opencode/muse-spark-1.3-contributor-free:xhigh`. The first attempt at `opencode-go` failed with `401 CreditsError: Insufficient balance` — the prepaid blind spot, where `metered: "prepaid"` grants eligibility without a usage report and `pi auth check` returns ready on the mere presence of an API key. `security_reviewer`, `merge_reviewer`, `hard_implementer`, `reviewer` and `refuter` remain degraded and are reported as such.

- **The user settings template imposed operator preferences, and `attach --user` refused because of it.** `core-rules/templates/claude-user-settings.json` renders through an `explicit-json` merge, so every top-level leaf it declares is an owned key the attach transaction will not overwrite. `outputStyle` forced "Trellis Orchestration" over whatever style the operator had chosen, and `hooks.SessionStart` wired `herdr-foreman-session.sh` over any hand-wired SessionStart hooks. Both collided, `attach --user` exited 3, and `~/.claude/skills/herdr-foreman` stayed pinned to the **rc.35** payload — which is why the rc.49 1+4 foreman layout never reached a live session, and why a session reading that link found OMP prose that rc.49 does not contain (rc.49 `SKILL.md`: zero OMP references; rc.35: nine). The template now declares only `workflowSizeGuideline`, which is Trellis policy; the output-style file and the hook script both still ship as owned leaves, so nothing is lost but the imposition. `user-surface.bats` 20/20, `doctor.bats` explicit-json drift 1/1.

- **The mirror's payload-prune `rm -rf` had no empty-path guard.** `preflight_payload_no_publish_prunes` in `scripts/sync-to-template.sh` rejected absolute paths and `..` but not an empty entry, so a blank line made it run `rm -rf "$stage/"` and delete the staged payload. Both prune loops now use `${stage:?}` / `${path:?}`. This was SC2115, the only finding blocking the gate's lint leg on this repo since PR #442, so every PR here inherited a red gate for it.

## [v1.0.0-rc.49] — 2026-09-03

### Changed

- **Foreman panels render 1+4, not 2x2 — the orchestrator keeps the full-height left third.** The old grid gave pane one a quarter of the tab, but the orchestrator is the pane the operator reads and coordinates through; workers are glanced at. `foreman-start.sh` now splits the orchestrator right at ratio 0.3333 and fills the right two-thirds as a 2x2, so a panel holds five panes before overflowing to a new tab (capacity thresholds 4 → 5). `--ratio` is the fraction the split *target* keeps, confirmed in a probe tab rather than assumed: the resulting geometry on an 291x81 tab is orchestrator 97x80 and four workers at 97x40. Doctrine updated in `core-rules/skills/herdr-foreman/SKILL.md` and `core-rules/references/herdr-foreman.md` § Panel layout and teardown.

### Fixed

- **`Read()` deny removal now reaches attached projects.** rc.48 emptied `permissions.deny` in both settings templates, but nothing propagated it: the settings render merges with `merge_missing` (`scripts/attach-project.sh:1191`), which writes only template keys the destination lacks, and `release adopt` replays the owner record's recorded owned-key value. Both leave an existing populated array untouched, so a template change that *removes* entries is undeliverable to an already-attached project by either path. Detach followed by a fresh attach is the only mechanism that renders the new template — the same remedy `doctor` prescribes for drifted manifest leaves. Recorded here because the rc.48 entry claimed a fix that no attached project had received.

## [v1.0.0-rc.48] — 2026-09-03

### Fixed

- **Settings templates no longer ship `Read()` deny rules, which were costing a non-bypassable approval prompt on ordinary `grep` calls.** `core-rules/templates/claude-settings.json` and `claude-settings.local.json` carried a 35-entry `permissions.deny` list — `node_modules`, `.next`, `dist`, `build`, `out`, `target`, `vendor`, `.venv`, caches, lockfiles — that had propagated verbatim to 25 project settings files. It was context hygiene, not security: no `.env`, no secrets, no credentials. Claude Code 2.1.259 escalates to a manual prompt whenever a Bash read target **cannot be statically resolved** *and* a `Read()` deny rule is configured (reason codes `cd-compound-read`, `deniedPathInsideDirectory`), and that escalation is in the same non-auto-approvable class as `cd-compound-write`, `cd-compound-redirect`, `cd-multi-positional`, `shell-expansion`, and unenumerable globs — so `--dangerously-skip-permissions` does not suppress it. Every subagent work order shaped `cd <worktree> && grep -n <pat> <rel/path>` stalled on an approval prompt in every attached project. `deny` is now `[]` rather than absent: `scripts/tests/doctor.bats` ("portable doctor accepts retained explicit-json values after template changes") pins `["permissions","deny"]` as an owned key and needs the template to keep shipping it, the same way pinning `effortLevel` broke when that key stopped being shipped. Deny rules remain the right tool for paths that would be an incident if read; they are the wrong tool for keeping build output out of context.

## [v1.0.0-rc.47] — 2026-09-03

### Fixed

- **Registries with legacy `omp` rows no longer fail validation.** Every registry row written before rc.46 carries `["claude", "codex", "omp"]`, which the retired-harness schema rejects, so `trellis registry list`, release adopt, and doctor failed with `registry failed schema-aware validation` (exit 4). Registry loads now drop the retired `omp` token from each checkout's `harnesses` with a one-line stderr notice; reads never rewrite the persisted file, and the next registry write persists the normalized form. `local_registry_normalize_harnesses` likewise drops `omp` instead of erroring, so attach, adopt, and annotate succeed on legacy rows. Unknown harness tokens still error as before.

## [v1.0.0-rc.46] — 2026-09-03

### Changed

- **OMP retired, pi is the sole foreman/worker harness.** The supported triad is now `codex` (GPT web-search/computer-use), `pi` (default foreman/worker, GPT and non-GPT), `claude code` (Claude-family). `core-rules/omp` (adapter `trellis.ts`, global `AGENTS/RULES`, `eval-workflow` skill, `deepseek` agent), `core-rules/templates/omp-*.yml`, `hooks/lib/omp-reviewer.sh` and `omp-review-route.bats` are deleted; `code-review-subagent.sh`/`lib/code-reviewer.sh` route cross-family review through `pi -p --no-session … --model $model` with validated `~/.trellis/state/roles-resolved.json`, `herdr-foreman-session.sh` (both harnesses) lists `pi` Herdr agents and uses `~/.trellis/state`; `inheritance-manifest.json` valid harnesses are `claude,codex` (+`user`), `pi` rides the `codex` `.agents` block.

- **GLM-family and DeepSeek-family removed from the roster everywhere.** No ban language — they simply do not appear in any roster, catalog, fixture, or doc. `lane-catalog.json`/`schema.json` lose `glm`/`deepseek` lanes and `openrouter` route classes (remaining 4 routes byte-identical to `config.py` `_CANONICAL_OPENROUTER_ROUTES`); `conductor.wf.js` omits `deepseek` from `AGENT_FAMILIES`; fixtures `herdr-task-routing/exhausted.json` and `usage-federation` scenarios use live `muse`/`luna`/`grok`/`flash`/`sol` agents.

### Added

- **Lane-freshness poller (30 m).** `scripts/lane-freshness.py` GETs OpenUsage `127.0.0.1:6736/v1/limits`, normalizes `remaining` by time-elapsed and `min(session, weekly)`, writes atomically to `~/.trellis/state/lane-availability.json` (`remaining`, `resetsAt`, `utilization`, `fetchedAt`, `errors`; stale >90 m, fail-open never deletes). Scheduled via `scheduled-tasks/lane-freshness` (30 m cadence, materializer-bound) and surfaced as one deterministic `Lane availability: … (age …)` line in `session-context.sh`/`env-echo.sh` for every orchestrator session.

## [v1.0.0-rc.36] — 2026-08-31

### Added

- **Usage Federation schema v5 records pi dispatch acceptance.** Dispatch receipts now admit `harness='pi'`, while immutable `acceptance_records` bind base, head, checker, verdict, and timestamp provenance to the originating dispatch; the private `receipt accept` command writes the relation and a reversible migration preserves existing receipts and bindings.
- **Trellis now runs commit-time git hooks on itself.** `.git/hooks` previously held fourteen `.sample` files and nothing else, so every commit to the repository that authors the process gate was unchecked at the git boundary; the verdict blocks in its own pull requests were real only because an operator ran the scripts by hand. `.husky/commit-msg` and `.husky/pre-commit` fail closed when a required checker is missing or not executable, naming both the path they looked for and the remedy, and `scripts/check-commit-message.sh` validates conventional-commit shape, subject length, and description form. There is deliberately **no** `command -v node` carve-out: the checkers are pure shell apart from `lint-recipe-routing.sh`, which owns its own Node prerequisite, so a blanket guard would have skipped three working checks on a node-less machine and printed a reassuring line — the same silent fail-open these hooks exist to remove. `scripts/install-commit-hooks.sh` prints its resolved destination before any mutation and refuses a destination outside the current worktree unless one is passed explicitly, because `git rev-parse --git-path hooks` resolves to the **main checkout** when run from a linked worktree. `pre-push` is deliberately not installed and `install-commit-hooks.bats` asserts its absence: the managed dispatcher still hardcodes `PATH`, so installing it now would make this checkout unpushable. Both bats suites are hermetic — each hook runs in a temporary pseudo-repository against stubbed binaries, touching no real index — and `TRELLIS_HOOK_SOURCE_ROOT` allows a hook extracted from any revision to be proven against.

- **Usage Federation's committed operator surface is repository-local and CLI-only.** `scripts/trellis usage` forwards argv to `usage-federation.py`; query, refresh, backfill, strip, report, foreground watch, and doctor use on-demand commands only—no resolver integration, HTTP/socket service, daemon, or background collector. `strip --json` is stdout-only, while human strip/report/watch output uses stderr; Ctrl-C from watch returns 130. Visibility and doctor open an existing schema-v4 WAL store read-only and never create, migrate, or fchmod it. Persistent requested-versus-actual dispatch evidence binds only exact normalized Herdr `agent_session.value`/OMP canonical paths or remains unresolved; reconciliation states are `match`, `fallback_promoted`, `mismatch`, `dispatched_unobserved`, `unreported_requested`, and `stale` at the 600-second boundary, separate from spend and headroom. `real_nanos` and `notional_nanos` remain separate observations and are never summed or used to fill each other. Public strip/report/watch output excludes prompts, completions, keys, raw paths, receipt IDs, and session identities; operator-local query/doctor JSON remains private. T35's accepted machine-1 federation p95 is `36.973167 ms` versus immutable OpenUsage command-per-query `52.347458 ms`; the loaded interleaved window was not reproducible and is not the gate. T39/T41 remain gates, OpenUsage has not been stopped, and no completed cutover is claimed.
- **`scripts/check-decisions-log.sh` validates the canonical decisions-log grammar fail-closed.** Its denominator is every meaningful content line, excluding only headings, HTML comments, blank lines, and fenced examples, so timestamp-space, indented-bullet, and asterisk-bullet files cannot disappear into `0 == 0`. Free prose and Markdown table rows intentionally fail; annotations must use a `#` heading, HTML comment, or fenced block. Candidate-versus-valid counting rejects the captured 52/0 total failure and 75/74 unlisted-kind case. Human diagnostics name the first failing component, cap samples at five lines, and end with a verdict-bearing summary; JSON stays exhaustive and identifies its scope as `file`. Missing or empty logs pass with an explicit warning that file validation cannot prove a decisions block appeared in a reply. The optional surfaced audit count treats all-architectural `SUSPICIOUS` as advisory rather than manufacturing an audit claim.

### Fixed

- **Process-gate liveness checks no longer identify work from flattened argv text.** The relayed
  reminder previously embedded the same full-command matcher it asked every session to run, so a
  `herdr agent prompt` containing that reminder reported a gate that did not exist.
  `scripts/check-process-liveness.sh` now anchors on the executing binary, treats exact script/action
  argv as secondary context, deduplicates process groups, and serves both gate coordination and the
  disk-janitor build guard. Live doctrine names the helper instead of copying its matcher, and a tracked
  source guard rejects full-argv process-name and process-table pipelines.
- **Process-gate hooks no longer fail open from linked worktrees.** The native pre-push hook preserves installed project-local runners, then resolves this repository's tracked skill or an attached project's main-checkout skill via Git's common directory; a missing runner now blocks with per-candidate diagnostics. The advisory PR pre-flight hooks use the same two worktree fallbacks.

- **`foreman-start.sh` no longer aborts every dispatch when `TRELLIS_HOME` is unset.** Spec 039's fail-closed
  dispatch-receipt begin calls a CLI that refuses to run without an absolute private `TRELLIS_HOME`, but an
  interactive session does not export one, so every foreman start exited 4 with
  `dispatch receipt begin failed; aborting before agent start`. The script now resolves the home the way the
  rest of Trellis does — explicit env wins, else `$HOME/.trellis` — so the fail-closed path reports real
  receipt failures instead of a missing variable. The regression escaped because every case in the
  `foreman start records before spawn` test pre-set `TRELLIS_HOME`; the suite now also exercises a caller
  environment without it, and its fake receipt CLI mirrors the real one's refusal.

- **Current Claude and OMP transcript records ingest without collapsing every lane to schema error.** Metadata-only Claude prefixes remain behind the durable watermark until real session context is checkpointable, and OMP HTTP 402 failures persist as `payment_required` serving evidence without counting failed-request usage. Redacted current-record fixtures cover both shapes.
- **Delegated prior hooks now retain the caller's hook environment.** Generated dispatchers capture caller `PATH`, `HOME`, and `TMPDIR` before the outer `env -i` boundary; third-party prior hooks receive those values, use the caller temp path for `TMP`/`TEMP`, and can read caller global/system Git configuration instead of inheriting Trellis's Git-config isolation pins. Trellis-owned control payloads remain under their fixed-PATH `env -i` boundary with `GIT_CONFIG_NOSYSTEM=1` and `GIT_CONFIG_GLOBAL=/dev/null`, and receive no caller-only values.
- **Managed pre-push gates now receive the attachment's recorded toolchain PATH without weakening control-plane hermeticity.** Attach resolves the caller PATH into ordered canonical directories and persists it through the existing plan, journal, and owner state. The pre-push gate revalidates every recorded directory and names `toolchain moved, re-attach: <entry>` before execution; post-checkout reconciliation and dispatcher generation keep the fixed `/usr/bin:/bin:/usr/sbin:/sbin` PATH.

## [v1.0.0-rc.35] — 2026-08-27

### Added

- **WikiSkill promotion is contract-first and human-landed.** An on-demand pattern catalog, explicit `wiki-maintain` and `wiki-skill-propose` skills, stdlib validators, an eight-column impact ledger with exact nine-field sidecars, strict accepted-best evaluation, durable rejection history, and paired advisory hooks now cover proposal preparation without granting any validator, hook, or skill commit, push, PR, merge, release, or user-global authority.

### Changed

- **Herdr routing now uses GLM-5.3 Flash through `glm-flash-go` then prepaid `glm-flash`.** The roster, resolver, and fixtures share the `zai` family; prepaid no-report availability is explicit and display-only.

### Fixed

- **Managed attachment excludes tolerate foreign bytes outside Trellis's block.** Verification and doctor now authorize exactly one byte-identical managed block from `managed_block_sha256`; whole-file drift is advisory, detach removes only the managed block, and foreign lines such as Claude Code's runtime excludes survive.
- **Hook-authority refusals name the repair.** When an enabled attachment loses `core.hooksPath` ownership, detach and doctor report the current value, the managed dispatcher, and the exact `git -C <root> config core.hooksPath <managed>` remedy without auto-repairing.

## [v1.0.0-rc.34] — 2026-08-27

### Fixed

- **Measured rc.32-to-rc.33 defect:** rc.32-managed dispatcher verification under the rc.33 CLI broke detach and recovery because commit `10dd211e` changed the dispatcher common body; recorded-release generators now remain authoritative for their dispatcher bytes, and phase-3 restore recovery finalizes.

## [v1.0.0-rc.33] — 2026-08-26

### Fixed

- **Default cross-family verdict routing now derives the implementer's family instead of waiting to be told.** Before the cause fix, the refuter and implementer chains both led with the same three stealth routes (then `ox-alpha/openrouter`, `ox-alpha-go/opencode-go`, and `ox-alpha-zen/opencode-zen`, all `families.stealth`), and `resolve()`'s cross-family filter fired only when the caller passed `--implementer` — so on the default roster the refuter was the implementer's own family by construction: reproduced on the 0bffd6f module, a default call resolved implementer=`ox-alpha` (stealth) + refuter=`ox-alpha-go` (stealth), same-family, while the identical chain only diverged when told (`--implementer ox-alpha` → refuter=`cheap`, trail `ox-alpha-go:same-family`). Six earlier commits widened the detector/refusal/panel surfaces (`family_collapse`, unmapped-agent refusals, `--panel`) but did not remove this default construction. The final fix (fa7b7d8) resolves the implementer first in a filter-off pre-pass and constrains the verdict roles {reviewer, security_reviewer, merge_reviewer, refuter} against the family it actually landed on; the same default call now resolves refuter=`cheap` (meta), cross-family, with the `ox-alpha-go:same-family` trail applied without any flag. An explicit `--implementer` still wins; a derived implementer missing from the central `agents` catalog deliberately leaves the filter off so `family_collapse()` reports it rather than breaking the default path (ruling at `decisions-log.md:355`).

- **Collapse and unmapped-roster failures are findings and refusals, not silent skips.** `family_collapse()` inspects the *resolved* roster — each verdict role against the default producer's family, plus a reviewer==security_reviewer check — and emits `FAMILY COLLAPSE` stderr findings and a `family_collapse` JSON key, reporting rather than repairing and scoped to the default producer so by-design pairings don't warn always-on; the checked verdict tuple includes `reviewer`, `security_reviewer`, `merge_reviewer`, and `refuter`. An agent absent from the central `agents` catalog is no longer skipped: a seat with no catalog entry becomes an explicit finding ("collapse cannot be checked for it"), and an explicitly named `--implementer` missing from `cfg['agents']` raises `SystemExit` instead of short-circuiting `impl_fam=None` into skipping the filter for every candidate. Provider-exhaustion limits are scoped to the model they govern, removing the unscoped-limit failure mode that first collapsed a whole roster. Measured: synthetic all-`xai` roster → four findings including the refuter seat; healthy resolved roster → `[]`; unmapped refuter seat → "refuter agent 'nous-stealth' has no entry in agents"; `provider_state` returns 0.41/`reported` for `gpt-5.6-sol` under Spark's exhausted scoped window where the 0bffd6f code returned 0.0/`exhausted:spark5h`.

- **Verdict-role degradation routes to the Claude apex — an instruction, never a substitution.** With OpenAI at 11% and xAI at 5% (measured 2026-08-23), both review seats fall below `min_remaining` and the only remaining candidates are the implementer's own family, so the honest roster is DEGRADED for verdict roles. `main()` now reads `claude_roles.claude_reviewer` from roles.json and prints the route (`route <roles> to the Claude apex: feature-dev:code-reviewer subagent: second-family review when implementer was OpenAI/xai/stealth`) plus `Do NOT accept a verdict from a degraded roster instead`; the resolver still emits `DEGRADED` and never fills a verdict seat itself, and the JSON output gains `degraded_verdict_roles` so `--json` consumers can join the route. Doctrine at `SKILL.md:79`, ruling at `decisions-log.md:356`.

- **The newly governed OMP policy template and executable Herdr roster stay private in the public mirror.** `skills/herdr-foreman` is excluded and exactly paired in `delist_prune`, so stale published copies are removed during simulation and `--apply`; `core-rules/templates/omp-project-policy.yml` is likewise governed but excluded through `payload_no_publish`. The earlier roster contained six OpenRouter selectors; the current max-only routing cutover removes them, while the subtree remains private because provider routing is operator-specific. Publication lint now permits the exact live `google-antigravity` provider identifier while still rejecting bare, noncanonical-case, embedded, and mixed-line retired AntiGravity-harness references. Executable preflights enforce both prune pairings and safe path validation; 26/26 mirror-lint and 18/18 publication Bats cover provider-token discrimination, no-mutation refusal, and stale-subtree removal.

- **A qualified analyze PASS is a PASS again.** `check-analyze.sh`'s whitespace-stripping normalizer turned `## Verdict: PASS (1 warning)` into the literal `PASS(1WARNING)`, which matched no case arm and fell through to "no recognizable '## Verdict:' line" → warn (exit 2). The parser now accepts `PASS|PASS\(*`; `NEEDS-REVISION`/`BLOCKED` stay exact-match by decision (no qualified form exists; loosening would admit typos), and the advisory invariant holds — the gate exits 0 or 2, never 1. 20/20 `check-analyze.bats`, including the four new qualified-verdict cases (qualified pass exit 0, multi-word qualifier exit 0, qualified NEEDS-REVISION still warn).

- **The managed pre-push dispatcher forwards `TRELLIS_ALLOW_MAIN_PUSH` / `SECURITY_GATE_SKIP`.** Hermetic `env -i` in `_attachment_hooks_dispatcher_common_body` and `trellis_run_managed_payload` dropped the operator environment, making the documented overrides (`core-rules/githooks/pre-push:47`, `check-security-diff.sh:26`) unreachable — the parent commit contained zero occurrences of either name. The generated dispatcher now allowlist-forwards both via `${VAR-}` (empty-if-unset, expanded before the wipe) through the outer `exec env -i` and the managed-payload `env -i`, exports them in the body without `readonly`, keeps `trellis_run_prior_hook` closed, and preserves `HOME=/dev/null` hermeticity. 10/10 `managed-dispatcher-env.bats` (new 228-line suite): child visibility, unset-no-spurious-value, hostile `BASH_ENV`/`CONTEXT_POISON`/`EVIL` stripping, pinned PATH.
- **Deterministic routing now prevents the cheap→DeepSeek fallback incident.** A central catalog and finite task-shape classifier keep an explicit `cheap`/Muse request exact, permit only capability/family-safe pre-dispatch fallback, and require an observed actual-model+effort receipt; generic model/usage-aware fallback and the task→DeepSeek chain are removed. Regression coverage verifies exact cheap resolution and rejects observed `opencode-go/deepseek-v4-flash:max` with `runtime_match=false` (the incident returned 401).
- **The full local merge gate no longer serializes the repository battery into a two-to-three-hour run.** `scripts/run-tests-local.py` drives all 72 pre-existing stages plus the new regression stage (73 total; none removed) through four concurrent `run-tests.sh --scope=local --shard=I/4` processes, isolates their output and timing receipts, replays output deterministically, merges one aggregate TSV, and terminates every shard process group at a 3,600-second wall-clock deadline. Direct `run-tests.sh` invocations now write private temporary timing receipts instead of dirtying the checked-in baseline. 10/10 wrapper Bats and 6/6 suite-coverage Bats verify failure propagation, timeout and signal cleanup, complete four-way partitioning, and no coverage reduction; final full-battery wall time is measured during the release gate rather than predicted. Round-robin was measured unbalanced (shard 1 approximately 5,000 s versus ideal 2,343 s) and was replaced by weight-balanced LPT over a checked-in table.

### Added

- **`resolve-roles.py --panel A,B,C` counts distinct families, not seats, and refuses collapsed or unmappable panels.** A multi-seat panel was a shape `family_collapse` could not see — three refuter seats are three names in a role with room for one. `panel_families()` counts only seats with an exact central `agents` catalog entry, prints `panel: N seats -> M distinct families`, names collapsing and unmappable seats on stderr, and exits 1 on any finding so a foreman cannot bank "3/3 agreed" from a pipeline that ignored the warning; it reads only roles.json and short-circuits before `load_usage` (fully offline). Measured: `--panel cheap,ox-alpha-go,ox-alpha` → 3 seats → 2 distinct families, exit 1 (both stealth seats share one prior); `--panel cheap,flash,deepseek` → 3 distinct families, exit 0; an unmapped seat is a finding, never counted.

### Changed

- **Ox Alpha routing is max-only and excludes OpenRouter.** Automatic roles now use the real OMP agent names for Nous Portal (`ox-alpha`), OpenCode Go (`ox-alpha-go`), and OpenCode Zen (`ox-alpha-zen`); every selector ends in `:max`. OpenCode's official Zen model list and OMP's registry both identify `x-preview-f-free` as Ox Alpha Free. OpenRouter is removed from all role chains because its measured 68% hard-failure rate and `xhigh` ceiling violate the reliability and max-effort invariants.

- **Authorized spec backlog closed: exactly eight specs zeroed with honest receipts, 037 explicitly left open.** The wave spans two commits: f95cd3e closed the verified 014/017/034 trio with receipts; 7cac890 zeroed every task row in exactly 001, 005, 006, 008, 011, 012, 016, and 035-repository-debloat (open rows 0/66, 0/5, 0/32, 0/16, 0/33, 0/24, 0/22, 0/13). Closure statuses mix satisfaction receipts, obsolete dispositions, and operator-recorded `closed_with_shortfall` rulings where a green receipt never existed — 001 reconciled 17 rows (14 satisfied + 3 obsolete, receipts at 0f6bd698/05fec4e2/2d44cb4f); 006 certified deployment (merge 83d7e888, sync 7daf0e73, tag 070ac65, fleet 9/9, manifest-hook 81/81) while its historical gate stayed 7/8 NEEDS CHANGES; 011 Phase B closed-with-shortfall at D7 expiry; 035 ships `specs/035-repository-debloat/dod-receipt.json` with `closure.status: closed_with_shortfall` and `green_claim: false`. 037 is deliberately NOT closed: `specs/037-anti-slop/analyze-2.md` flipped PASS → NEEDS-REVISION, T18 stays open (`specs/037-anti-slop/tasks.md`) — the mirror stages from the sealed release commit (d48ce986), so no mirror-clean receipt exists until rc.33 is sealed ("a merge is not a rollout"), and no green mirror receipt is claimed; the anti-slop doctrine also hardened to report only verified counts and state thresholds as thresholds. Gate: 213/213 serial changed-contract Bats plus a cross-family deciding review (`decisions-log.md:352`). A full-suite follow-up corrected the routing tripwire from 12 to the measured 14 inherited `agent()` sites after 7cac890 added two conductor sites; 13 still fails, keeping additions deliberate.

- **Shell-lint carves `.claude/worktrees/*` out of its tree scan; the worktree triage inventory ships alongside.** `shell_tree_files()` appends `-not -path '.claude/worktrees/*'` to both finds — the `*.sh`/`*.bash` suffix pass and the extensionless-shebang pass — so detached worktrees (21 `wf_*` trees, ~3400 shell files as of 2026-08-19) can no longer poison or floor the process-gate shellcheck, while `.claude/skills`, hooks, and settings remain linted: a precise carve-out, not a wholesale `.claude` drop. 7/7 `shell-lint-tree.bats`: planted `wf_fake` defects in all three shapes are absent from the tree list and a real SC2034 under `wf_fake` leaves the run at status 0, while a planted `.claude/skills` file stays listed. `audits/2026-08-19-wf-worktree-triage.md` inventories all 21 trees (path/branch/dirty/last-commit/action); no trees deleted.

- **Release adoption now treats explicit JSON ownership as key-scoped.** Unowned local keys survive, missing or drifted owned keys are restored to their recorded attachment values, and absent or invalid target files fail closed with a named reason instead of disappearing into comparator failure.
- **Bulk release and doctor failures reach the caller.** Eligible adoption failures determine the final exit class while unavailable inventory rows remain report-only when an eligible target exists, and `doctor` summary errors now return nonzero.
- **Attachment upgrades preserve operator hook authority.** Managed hook payloads can advance without replacing an operator-owned `core.hooksPath`.
- **Legacy fleet migration preserves private routing transactionally.** Top-level `gptx` state is retained through the supported migration path, rollback metadata is integrity-checked, and file identity/link-count probes use the host platform's `stat` dialect.

### Added

- **Release-owned user orchestration surface (spec 038).** `attach`, `detach`, `relink`, and `configure` operate from immutable releases with exact rollback.
- **Persistent fan-out system prompt (spec 038).** Claude Code selects the release-owned `Trellis Orchestration` output style; the OMP adapter appends the same body through `before_agent_start`, with explicit inline guards.

### Changed

- **`doctor` coverage.** Detects user-surface drift and missing inheritance leaves.
- **Resolver hardening.** Scoped-away quota remains unknown instead of fabricated as 100%; the refuter now exposes three executable, pairwise-independent seats or marks the roster `DEGRADED`.

### Fixed

- **OMP Stop reviews are non-Anthropic.**
- **Security-gate model routing.** Non-Anthropic providers require an explicit model, and `local.config.sh` provider/model values now reach child tools and audit provenance.
- **Independent workflow review.** Digest triage uses a separate skeptical verifier; conductor auto-spec/review/execute stages require explicit distinct-family routing or return `DEGRADED/HOLD`.

## [v1.0.0-rc.32] — 2026-08-23

### Fixed

- **Silent model misroute promoted cheap legs to the session model.** The `herdr-foreman` `scout` role pointed at `google/gemini-3.7-flash:high`, but no `google` credential exists — only `google-antigravity`. Standalone the route hard-errors; inside an OMP `eval` the retry layer catches it and promotes the leg to the **session model**, the priciest route in the roster. Three read-only scan legs cost $12.15 on Sol; the same class of work correctly routed cost $0.91. `resolve-roles.py` now rejects any chain row failing `model.startswith(provider + "/")`, in both the selection and overflow passes, so the role walks down its declared chain instead of sideways onto the expensive route.
- **GPT-5.6 ran on the 1M premium context window.** OpenAI bills requests over 272K input tokens at 2x input and 1.5x output for the *entire* request. `extendedContext: false` caps exactly the models with a premium tier — measured across all 44 enabled selectors, only `openai-codex/gpt-5.6-{sol,luna,terra}` change (1,000,000 → 272,000); Grok, Muse, Gemini and the flat-rate `github-copilot` variants are untouched.

### Added

- **`doctor` reports missing inheritance leaves and `core.hooksPath` drift** (spec 038 Phase A). Health checks expand the manifest through the project runtime payload's own surface planner and emit every missing skill/command/agent leaf; an `HC_ERROR` row precedes repair eligibility with a detach-then-attach remedy. The hooks-path row compares the exact local value against the verified checkout state, exiting 3 on conflict with no repair attempted.
- **Spec 038 triad** — user-global orchestration inheritance: spec, plan, 31-task breakdown, and three executable checks.
- **Foreman panes fill a 2x2 grid before opening a new tab.** `foreman-start.sh` splits the caller's tab up to four panes and only then creates a tab; targets derive from `herdr pane layout` geometry rather than list order, which is preorder and produced a column. `--tab <label>` remains an explicit override.
- **Specs 005 and 016 operational follow-ups.** Claude and Codex now register paired advisory `pr-gate-shiftleft` (`PreToolUse(Bash)` on `gh pr create`) and `primer-capture-nudge` (edit-heavy `Stop`) hooks across direct and portable-inheritance settings. The schema-backed conductor ceiling remains absent/0 default-off, and L5-only rule proposal persistence is paired across both harnesses. Disk-janitor configuration materializes the operator's report-tuned 50-worktree/100-GB tripwires while the portable template stays default-safe at 25/80; phantom `/sessions`/`/tmp` registrations are eligible only when one exact canonical path is absent, non-main, Git-prunable, registry-owned, and conclusively inactive, then removed with exact `git worktree remove`—never broad prune.

### Changed

- **Pane teardown is per-pane at acceptance**, not batched at the end of a workstream, with reviewers closed before a judge starts (the judge reads their report files, not their sessions). Acceptance means the artifact is on disk and the receipt was re-run — a worker's self-report is never acceptance.
- **Two runtime-verification rules.** A leg whose *resolved* model differs from the requested one is discarded and re-run: the provider/model invariant checks configuration, and only reading the resolved model catches a stale payload, a session-bound override, or a retry promotion. And a knowingly-failing committed test is never an acceptable outcome — a delegated test-migration unit must be told that deleting a spec for a deleted feature is allowed, because language-level gates do not execute Playwright and a green pipeline then proves only that nothing ran.
- **`delegation.md`: a fact in a message decays; a check in a skill does not.** When a finding would change how a future session behaves, the deliverable is the check, not the message.

### Removed

- **cmux tooling** (504 lines): `scripts/cmux-trellis-teams`, its bats suite, `scripts/rollout-omp-cmux.sh`, and `core-rules/templates/cmux.json.example`. The fleet runs Herdr + Ghostty. Historical references under `audits/`, `specs/` and this changelog are deliberately retained.

### Fixed

- **Managed pre-push dispatcher now forwards TRELLIS_ALLOW_MAIN_PUSH / SECURITY_GATE_SKIP.** Hermetic `env -i` in `scripts/lib/attachment.sh:_attachment_hooks_dispatcher_common_body` (~533-563) and `trellis_run_managed_payload` (~926-939) dropped the operator environment, making documented `TRELLIS_ALLOW_MAIN_PUSH=1` (`core-rules/githooks/pre-push:47`) and `SECURITY_GATE_SKIP=1` (`core-rules/skills/process-gate/scripts/check-security-diff.sh:26`) unreachable. The generated dispatcher now allowlist-forwards `TRELLIS_ALLOW_MAIN_PUSH=${TRELLIS_ALLOW_MAIN_PUSH-}` and `SECURITY_GATE_SKIP=${SECURITY_GATE_SKIP-}` through the outer `exec env -i` and the managed-payload `env -i` (empty-if-unset), exports them in the body without `readonly`, and keeps `trellis_run_prior_hook` closed and `HOME=/dev/null`. Fixes #291.

- **Attachment-migration rollout gaps.** `migrate-project.sh` no longer refuses a project whose `AGENTS.md` is an authored, project-owned file — it is skipped (never entering the snapshot plan), while byte-copies and owned symlinks keep their removal classification, with copy-comparison authority now mirroring the symlink policy exactly. `check-bypass.sh` recognizes hook registration in `.claude/settings.local.json` (the portable-attachment home) as well as `.claude/settings.json`, so attached projects' pushes no longer fail the Bypass-markers row; an empty `"hooks": {}` still does not count.

### Added

- **Herdr foreman lane (multi-model orchestration inside Herdr).** New skill `core-rules/skills/herdr-foreman` (expanded to `.claude/skills` and `.omp/skills`): Claude is the apex (briefs, git, executed receipts, acceptance); one OMP foreman pane per worktree drives `eval` workers; roles (`foreman`, `implementer`, `hard_implementer`, `scout`, `reviewer`, `security_reviewer`, `refuter`) resolve from live `omp usage --json` against ordered fallback chains in `roles.json` (`scripts/resolve-roles.py`, 10-min cache, `--implementer` enforces cross-family review, `DEGRADED` surfaced rather than substituted). `scripts/foreman-start.sh` splits a pane with the worktree as cwd and starts OMP on the resolved foreman model; `templates/HANDOFF.md` is the session-survivable brief. Rules in `core-rules/references/herdr-foreman.md`, pointer in `model-lanes.md` (core `CLAUDE.md` is at its byte ceiling). Machine-level pieces stay outside the release by design: the `HERDR_ENV`-gated SessionStart hook in `~/.claude/settings.json` and the OMP foreman contract plus `grok`/`security-reviewer` agents under `~/.omp/agent/`.
- **Anti-slop: evidence-based code doctrine for every fleet language (spec 037).** A language-neutral six-principle doctrine (`core-rules/references/anti-slop.md`) rejecting code that fabricates, obscures, or discards type/contract evidence, adapted from [dmmulroy/anti-slop](https://github.com/dmmulroy/anti-slop) (MIT, vendored per upstream intent). Ships three enforcement layers: generation-time (CLAUDE.md pointer + reviewer **Evidence** axis), turn-time (`slop-tripwire.sh`, an advisory PostToolUse hook over the shared `hooks/lib/slop-patterns.sh` pattern/carve-out contract — never blocks), and gate-time (process-gate row 9 `check-slop.sh`, driven by `.trellis.json` `gate_profiles.anti_slop.posture: off|advisory|enforced`, diff-scoped, native lanes narrowed to profile rules only). Profiles: TypeScript (vendored Oxlint plugin, oxlint 1.78.0 pinned), Python (ruff/mypy ownership split), Go and Rust as dormant fixture-validated templates. `skills/anti-slop/scripts/audit-slop.sh` provides the repo-scoped audit mode consumed by per-project de-slop sessions; doctor gains an info-class presence row.

- **Forward-only high-autonomy decision receipts (GOV-01).** Substantive L4/L5 Stop events now require a canonical `## Decisions made (L<n>)` block whose current-turn entries match the effective autonomy level and exist verbatim in canonical-root `decisions-log.md`; architectural entries must carry `SURFACED INLINE`. Claude Code, Codex, and OMP share one validator core, while L1-L3, clean read-only turns, and all legacy decision-log bytes remain unchanged.
- **Shared local-development infrastructure contract (spec 023).** Trellis now supports an optional configured shared-infra root. When present, it requires registry/manifest parity for every active project (including explicit `services: {}` declarations), coordinates review-gated infrastructure registration through `./scripts/onboard-project.sh --infra-entry`, seeds fixed-port startup preflight, and extends the read-only `./scripts/doctor.sh` surface with shared path, allocation, registry-parity, and port checks.
- Operator documentation for the shared-infrastructure ownership boundary, the external repository contract, onboarding, verification, and recovery.
- **Canonical-clone hygiene policy.** The canonical clone is a published surface, not a workspace: every registered project resolves rules, skills, and hooks through absolute paths into it, so its branch and dirty state are inherited live by all of them. Codifies clean-`main`-only, work-in-worktrees, and makes an off-main or dirty canonical clone a **stop-and-fix condition agents act on unprompted**, with a verified recovery procedure (WIP commit over `git stash`, park in a worktree, `git reset HEAD~1` to restore exact prior state). `trellis-doctor` Tier 0 already checked all three conditions; this makes the response to a Tier 0 failure explicit and blocking rather than advisory. Full procedure in `core-rules/inheritance.md`; one-line pointer in `core-rules/CLAUDE.md`.
- **Native `commit-msg` hook (`core-rules/githooks/commit-msg`).** Validates the conventional-commit header in POSIX `sh` with no Node dependency. Closes a silent hole that was far wider than "non-Node projects": the husky variant shelled out to `./node_modules/.bin/commitlint` and printed `skipping` when absent, and a fleet check found commitlint installed in only **2 of 7** registered projects — so the hook reported success while checking nothing almost everywhere. Both canonical variants now run the native check; husky's still prefers commitlint where it genuinely exists. Header-only by design (type, optional scope, optional `!`, non-empty description, ≤100 chars, no trailing period); merge/revert/fixup/squash/amend headers pass untouched. 15 cases verified. **Projects carrying the old copy keep skipping until they re-seed** — `onboard-project.sh` never overwrites an existing file.
- **Native Oh My Pi (OMP) harness support.** `harnesses` now accepts `"omp"` as the third native value; the private control plane enables `["claude", "codex", "omp"]`. OMP-enabled projects receive exactly five absolute, machine-local, gitignored live links: `.omp/AGENTS.md → <project>/CLAUDE.md`, `.omp/skills → <trellis_root>/core-rules/skills`, `.omp/commands → <trellis_root>/core-rules/commands`, `.omp/agents → <trellis_root>/core-rules/agents`, and `.omp/hooks → <trellis_root>/core-rules/omp/hooks`. The adapter resolves and invokes canonical hooks at runtime, restores project/preset policy for task children, and fails doctor loudly on broken inheritance. The OMP branch is additive and never rewrites Claude Code or Codex surfaces; without `"omp"`, onboarding and doctor impose no `.omp` dependency. Fresh sessions (or an explicit discovery reset/process restart) see canonical changes; there is no full in-process hot reload.

### Removed

- **GPTX-era custom agents.** `codex-worker`, `lane-worker`, `fable-advisor`, and `opus-advisor` are removed from canonical inheritance and active routing. OMP uses only its bundled agents; historical release notes remain below.
- **Retired Codex worker integration.** The unaccepted `codex-worker`, fan-out/recipe preflight, handoff, and probe surfaces are removed; direct CLI, explicitly selected plugin commands, and plugin hook PATH health remain supported.
- **Completed one-off workflow executors.** Five audit and Redis migration runners are removed after their plans retain the completed evidence.

### Deferred

- `native-mobile` security-gate profile (the Swift project, n=1) — the canonical list is entirely web- or game-shaped, and `guess_profile()` proposes `web-next` for a Swift package with no web surface.
- Gated-diff exclusion globs miss Swift test files (the Swift project, n=1) — `FooTests.swift` matches none of `*_test.*`, `*.test.*`, `*.spec.*`, `*.bats`, so the whole `Tests/` tree counts toward `spec_required_diff_lines`. Python and Kotlin conventions miss too; worth one deliberate pass rather than a glob per language as each trips over it. Effect is conservative — more work routed through specs, never less.

### Changed

- **OSV severity normalization is per vulnerability again.** The security-gate adapter now reads OSV-Scanner 2.x package groups, matches each authoritative group score to its vulnerability IDs, and falls back to ecosystem-provided CRITICAL/HIGH/MODERATE/LOW labels when no valid group score exists. CVSS 3 and CVSS 4 scores therefore reach the baseline summary at their real severity without one group's score leaking into another finding; records with no usable severity retain the conservative medium fallback.
- Local applications remain native on macOS; Docker owns shared or project-specific infrastructure only. Project shutdown may stop only project-owned infrastructure and native process helpers, never the shared Compose project.
- Shared-service provisioning is declarative and idempotent on every start rather than first-volume-only. Static onboarding discovery produces evidence and a reviewable proposal but cannot execute project code, read secret values, choose credentials/allocations silently, or mutate the manifest before explicit review.
- The current eleven-project manifest includes `the Flutter monorepo` with `services: {}` and `ports: {}`. Five Vite preview listeners are registered while default `4173` remains deliberately unallocated; the RAG service's evaluation endpoint is `18003`, the monorepo project's native worker health endpoint is `23080`, and the static Astro site's project-owned migration MariaDB is registered on `3307`.
- Infrastructure publication now requires dependency-ordered repository receipts: scoped commit, local gates, PR, merge SHA, and synchronized local `main`.
- **Local-state ignore policy.** Replaced blanket tracked `.claude/` hiding with explicit runtime paths while retaining the canonical clone's intentional machine-local `.claude/` exclusion. The onboarding contract now states that its managed block contains machine-specific symlinks plus the fixed 24-path runtime inventory; other project state remains tracked.

### Fixed

- **The public mirror no longer publishes local fleet identity, and cannot again.** A payload every existing check certified clean carried 80 project-name references and 13 routable IPv4 literals, including an ADR with the production hostname table, an origin IP, and a Cloudflare tunnel id. `lint_mirror` gains two rejections: any local fleet project identifier, and any routable IP literal (private, loopback, link-local and the three RFC 5737 documentation ranges stay allowed). The identifier token set is **read from the machine-local registry, never hardcoded** — a hardcoded list would publish inside the lint the names it exists to suppress, and would go stale on the next onboard — and the check **fails closed** when that state cannot be read. It grants no historical-record exemption for `docs/adr/`, `docs/specs/` or `CHANGELOG.md`, because narrative prose written long after an allowlist decision is exactly where the names accumulated unnoticed. The registry is parsed with `grep`/`sed` rather than `jq`, since `trellis mirror` re-execs through `env -i` with a minimal PATH where a jq-dependent guard would resolve "unreadable" on every real publish. A failed symlink check no longer returns early, so one unresolvable link can no longer short-circuit every content check below it. The retired `registry.md`/`blacklist.md`, `recon.md`, and the hosting ADR are now pruned from any existing mirror rather than left as stale published copies.

- **The mirror identity guard no longer flags an identifier that is already public.** The token set is derived from the machine-local registry, so a project whose id *is* a public domain — a personal site — was reported as a fleet-identity leak wherever the mirror's own README linked to it or used it in the maintainer byline. The mirror could not be certified, and the only two ways out were deleting the byline or deleting the check. A registry row may now carry `metadata.public_identity: true`, set with `trellis registry annotate --metadata-json '{"public_identity": true}'`, and the guard subtracts those identifiers from its token set. The declaration stays machine-local for the same reason the token set is read rather than hardcoded: an allowlist written into the lint would publish, in the mirror, a list of the operator's projects. **Default is closed** — a row that says nothing is private, so nothing can be exempted by omission. The annotation frees only the row it is set on. Parsing keys on the writer's `jq -S` indentation rather than brace depth, because `metadata.legacy` notes carry literal braces inside JSON strings; a source whose shape does not match yields no exemptions, so a format change fails toward flagging more rather than fewer.

- **`trellis mirror --push` can see the SSH agent socket on a stock macOS.** Both the launcher's resolver and the mirror body's re-derivation compared the socket's canonicalised parent against the raw `SSH_AUTH_SOCK` string. Stock macOS spells the launchd agent socket `/var/run/com.apple.launchd.*/Listeners` and `/var` is a symlink to `/private/var`, so the two spellings never matched, the launcher exported an empty marker, and `--push` refused with `requires a verified SSH agent socket` on every default macOS setup — a socket that was there the whole time. Both sites now canonicalise the path and re-assert the safety properties on the canonical form: it must still be a socket, must not be a symlink, and must name the same file (`-ef`) as the path the caller supplied, so only the *spelling* may differ. What is exported and pushed with is the physical path, which is strictly harder to swap under than the raw one it replaces. A socket that is itself a symlink, a non-socket path, and an unclean path (`.`, `..`, `//`) are all still refused.
- **Disk janitor external worktree reaping.** Recoverable linked worktrees registered outside `projects_root` now reap through Git's worktree registry, while the manual `rm -rf` fallback remains restricted to project and temporary roots. Apply summaries now count only successful removals instead of repeating planned bytes after a refusal.
- **August fleet audit remediation.** Hardened dependency and test-health schedules, canonical hook synchronization, pinned Python tool selection, provider-lane failure handling, dependency coverage/disposition controls, and conductor spec-collision verification. Added immutable live OSV and macOS fleet-test evidence under spec 035; project dependency and launch changes remain isolated in their own review branches.
- **OMP/Cmux rollout options.** Removed the advertised `--yes` flag because the rollout has no interactive prompt; the no-op parser state also caused the repository-wide ShellCheck job to fail with SC2034.
- **Mirror lint no longer fails open on a glob-metacharacter mirror path.** `lint_mirror` interpolated the mirror's absolute path directly into every `find -path` pattern, where `*`, `?`, `[`, `]` and `\` are glob syntax rather than literals. A linted directory whose own path contained one of those characters therefore matched no reject term at all: the entire structural private-state scan, the `.git` traversal prunes, and the symlink validation silently passed over a dirty mirror. The root is now escaped once per call and the escaped form used in every pattern, with a fixture linting a bracketed directory name.
- **`trellis show-config` now refuses direct source execution on the same attestation basis as `release`, `upgrade`, and `mirror`.** Its gate was identity-based — it refused only when a consulted machine config named that copy as its `source_root`, and allowed whenever no config answered. That question is undecidable for a copy of the source tree, a git worktree of it, an unpacked tarball, or a clone at a path no config names, so each of those rendered validated local machine state from an unverified copy. The gate now requires the stable launcher's verified payload attestation and refuses otherwise, with no config consulted at all. The gate also runs before argument parsing, as its three siblings do: `show-config.sh -h` previously reached the parser first and exited 0 with usage text out of a copy the launcher had never attested. Only the launcher route changes behaviour for operators; `trellis show-config` through the installed launcher is unaffected.
- **Release-snapshot payload binding no longer accepts a foreign release's execution snapshot.** `sync-to-template.sh` matched the sealed snapshot name with a prefix glob plus a greedy `##*.exec.` strip, so `.tmp.1.2.3.exec.9.exec.SUFFIX` — the snapshot of a release legitimately named `1.2.3.exec.9` — was accepted under a `1.2.3` attestation. The predicate now strips the version delimiters literally at all six sites — the five direct-source gates (`show-config.sh`, the `upgrade.sh` body, both the bootstrap and body of `sync-to-template.sh`, and the launcher body) plus `scripts/lib/release-store.sh`, which carries its own copy because its stated contract is to depend on nothing above `semver.sh` — against one normative definition in `scripts/lib/trellis-home.sh` that `scripts/tests/release-snapshot-predicate.bats` pins all six to. Two name gates took only a name and carried the same greedy strip: `launcher_snapshot_name_is_safe` guarded snapshot creation, copy, bundle emission, and cleanup, and `release_store_snapshot_name_is_safe` guarded snapshot creation, cleanup, and verified attachment-bundle emission — so each accepted a foreign release's snapshot name everywhere it was consulted. Both now take the release store and version and delegate the parse to their pinned copy of the predicate, and `release_store_remove_snapshot` and `release_store_emit_verified_attachment_bundle` take the release version as a required argument so the caller cannot leave the binding unstated.

## [v1.0.0-rc.25] — 2026-08-16

Portable multi-fleet **cutover release** (spec 036, T32). It completes the two-release
rollout begun in `v1.0.0-rc.24`: the compatibility layer that let the tracked control
plane and the machine-local one coexist is withdrawn. Roll back by explicitly adopting
`1.0.0-rc.24` per fleet and restoring the snapshotted local state — see
[`docs/UPGRADING.md`](docs/UPGRADING.md) and [`docs/MIGRATING-LOCAL-FLEETS.md`](docs/MIGRATING-LOCAL-FLEETS.md).

### Changed

- **The machine-local registry is the only fleet inventory.** `trellis registry list` /
  `doctor` / `show-config` are the roster; `trellis registry rebuild --fleet NAME ROOT...`
  reconstructs it from tracked `.trellis.json` manifests under operator-selected roots.
  Documentation, evals, skills, recipes, and the architecture diagram that still named the
  tracked files were repointed at the local registry.
- **Scheduled-task inputs are materialized, not tracked.** `trellis task materialize`
  renders `registry.md`, `blacklist.md`, and `aeo-targets.md` into
  `$TRELLIS_HOME/tasks/<fleet>/<task>/` from one strict local-registry snapshot. Those
  filenames now denote materialized private inputs only; the `aeo-gate` skill's fleet
  command documents the materialized paths.
- **`doctor` diagnoses legacy checkouts instead of repairing them.** Both the portable
  layout classifier (`compatibility-legacy`, `mixed/conflict`) and the explicit
  `TRELLIS_CONFIG` legacy mode still recognize a pre-cutover checkout and name
  `trellis migrate --prepare` as its path. `--fix` no longer seeds direct links,
  re-onboards, or mirrors worktree symlinks; every such row is reported `[manual]`.

### Deprecated

- **Project-local `.trellis.config.json`.** `.trellis.json` is the canonical portable
  project manifest. The old filename remains a read-only fallback in the autonomy,
  package-manager, spec-gate, and process-gate resolvers, retained past cutover solely
  for checkouts explicitly held on the legacy layout; `doctor` reports every such
  checkout and `trellis migrate --prepare` replaces the file. It is removed once no held
  row remains.

### Removed

- **Tracked `registry.md` and `blacklist.md`.** There is no tracked fleet inventory,
  audit roster, or exclusion list. `trellis registry import --registry FILE
  [--blacklist FILE]` still reads a Markdown roster, but only one the operator supplies
  — recover it with `git show <pre-cutover-sha>:registry.md` — and it is no longer a
  repository path. `conformance-check.sh` drops both from its scanned spec-doc and
  single-file sets, and `trellis.config.json` drops them from `template.redact_paths`.
- **Legacy direct-link onboarding.** `onboard-project.sh --legacy` / `--compatibility`
  (and with it `--legacy-relative` and `--infra-entry`) now refuses with exit 2 and names
  `trellis migrate --prepare` followed by `trellis attach`. Nothing in Trellis creates an
  absolute direct link into a mutable source checkout any more. The shared-infrastructure
  `--infra-entry` registration lived only inside that writer and is withdrawn with it;
  re-hosting it on the portable path is the separate reviewed shared-infra PR the plan
  sequences (`plan.md` §4.4 row 73).
- **Legacy worktree mirroring.** `seed-inheritance-symlinks.sh --legacy-mirror` and its
  `--root` spelling refuse with exit 2. The unflagged command reconciles a linked
  worktree from its clone's registration and recorded immutable release, and an
  unregistered clone stays inert.
- **`TRELLIS_ROOT` as a compatibility input.** `config-load.sh` no longer exports the
  source root under that name; callers read `TRELLIS_SOURCE_ROOT`. `TRELLIS_ROOT` keeps
  exactly one meaning: the per-project `.trellis/runtime` anchor that attachment-owned
  hooks receive.

## [v1.0.0-rc.24] — 2026-08-13

### Changed

- **Portable multi-fleet compatibility release.** Immutable annotated releases now install independently of a mutable policy checkout; explicit local-registry project, fleet, or all adoption updates verified attachment-owned runtime anchors only after preflight. Stable launcher, launchd, and mirror publication paths use canonical private machine state, clean reviewed payloads, and never publish operator paths or release, attachment, registry, or task state.

## [v1.0.0-rc.14] — 2026-07-28

### Added

- **Oversized Skill pre-load safety (spec 026).** Model-invoked and direct-slash
  Skills now pass a pre-expansion 65,536-byte UTF-8 root gate. Supported project,
  user, installed plugin-cache, and marketplace roots resolve by explicit
  precedence using declared names or basenames; same-tier ambiguity, invalid
  manifests, and oversized authoritative roots fail closed before `SKILL.md` body
  injection. SessionStart reports warning-only inventory, canonical roots gain a
  hard size linter, and Claude/Codex hook trees remain parity-tested. The normal
  272K GPT context window and auto-compaction policy are unchanged. Unknown future
  loader sources remain an explicit residual boundary.

## [v1.0.0-rc.13] — 2026-07-28

### Added

- **Multi-model lane continuity (spec 021).** A foreign model lane going down or hitting
  its cap no longer ends a delegated unit. `scripts/lane-preflight.sh` is a fail-closed
  probe — always exits 0, reports only, and resolves unknown/error/timeout to unavailable.
  `core-rules/agents/lane-worker.md` pins a first-party model in frontmatter and reaches
  the lane over `Bash`, so the agent works on a stock host instead of hard-failing at
  dispatch; on an unavailable lane it returns a structured `LANE_UNAVAILABLE` receipt and
  the caller re-runs the identical unit locally. `core-rules/references/model-lanes.md`
  carries the proxy-agnostic capability contract. Silent model substitution inside the
  router was considered and rejected — it spends the first-party subscription invisibly;
  see `docs/adr/2026-07-26-multi-model-lane-continuity.md`.

- **Claude 5 alignment (spec 019).** Six parallel audit tracks over the rules,
  skills, references, commands, narrative manual, and steering docs, against a
  distillation of eight published Anthropic sources now committed as
  `docs/research/2026-07-25-claude-5-prompting-corpus.md`. New on-demand
  references carved out of the constitution: `core-rules/references/delegation.md`,
  `core-rules/references/follow-ups.md`,
  `core-rules/references/gotchas-operational.md`, and `core-rules/primers.md`.
- **Unattended-run doctrine.** `core-rules/autonomy.md` gains a section on the
  failure mode that actually breaks long L4/L5 work: ending a turn on a question
  nobody will answer, or on a promise about work not done. It also extends the
  DoD-receipt discipline to the intermediate progress claims a multi-hour run
  makes before it reaches a receipt, and a reporting register that scopes
  terseness by whether anyone is watching.
- **Blind-spot pass and prototype passes in the builder skills.** `clarify` can
  now run a blind-spot pass and prioritizes questions whose answer would change
  the architecture; `brainstorming` permits low-fidelity prototypes with fake
  data where it previously forbade them; `spec` accepts tests, fixtures, rubrics,
  and HTML artifacts as the specification; `execute` gains
  `implementation-notes.md` for logging the conservative choice at each fork,
  scoped so it cannot perturb the diff stat or content hash the gates check.
- **Operator-account identifiers are blocked on the publish path.**
  `scripts/lib/mirror-lint.sh` gains a denylist class reading from
  `local/mirror-denylist.txt`, which lives in a private namespace so the linter
  never publishes the strings it exists to withhold. Absent the file the check
  is a no-op, which is correct for a fresh clone of the public template.

- **Post-remediation fleet audit receipts.** Record the private vulnerability,
  currency, consistency, major-watch, process, hook, host-health, registry,
  conductor, disk, security, lint, inheritance, autonomy, version, and rollup
  reports; close the private finding ledger with evidence and dated manual
  gates. Audit reports and fleet identities remain outside the public mirror.
- **Fleet dependency baseline and remediation ledger (spec 017).** A single
  origin-ref-backed validator now enforces exact shared dependency/toolchain
  lanes, compatible peer ranges, patched transitive security floors, dated
  exceptions, and evidence-backed finding dispositions across npm, pnpm,
  Poetry, and uv projects. `trellis deps` exposes check/snapshot/apply-plan and
  ledger commands; the dependency audits consume the same baseline.

### Changed

- **`core-rules/CLAUDE.md` rightsized: 24,138 → 18,194 bytes, no rule deleted.**
  Four relocations behind the existing on-demand reference mechanism, each
  leaving a pointer. The substantive fixes: the inverted claim that this model
  generation under-dispatches subagents is gone, replaced by a behavior-neutral
  rule that damps rather than encourages; the context-budget countdown is gone,
  being both redundant with a hook-enforced rule and the documented trigger for
  premature wrap-up; "default to no comments" becomes "write code that reads like
  the surrounding code", which is the sentence Anthropic replaced it with. The
  file is model-agnostic throughout, because `AGENTS.md` is a symlink to it and
  every word was reaching the Codex harness as its own instructions. Every
  deterministic gate is byte-identical.
- **`core-rules/references/model-prompting-deltas.md` rewritten** for Opus 5,
  Fable 5 and Mythos 5, Sonnet 5, Haiku 4.5, and the Codex executor path. The
  Sonnet and Haiku rows state that no primary source covers their deltas rather
  than inventing guidance. It also resolves the apparent conflict between the
  Opus 5 instruction to stop using verifier subagents and the Fable 5 finding
  that fresh-context verifiers beat self-critique: the axis is run length, not
  model preference, and deterministic gates are exempt either way.
- **`/doctor` renamed to `/trellis-doctor`.** Claude Code now ships its own
  `/doctor`, which rightsizes skills and `CLAUDE.md` — something this repo wants.
  Blast radius verified as zero seeded symlinks across all nine projects.
- **`docs/opus-4.8-steering.md` renamed to `docs/claude-steering.md`** and made
  generation-neutral with per-model sections, numbering held stable so inbound
  pointers survive. Five unsourced claims about harness mechanics were checked
  against current documentation: four confirmed and sharpened, the fifth deleted
  as unverifiable. The old path joins `DELIST_PRUNE`.
- **Loop budget ceilings are metered against the model the loop runs on.** The
  `usd_per_mtok` constant is correct for Opus 5 at $25/MTok, but Fable 5 and
  Mythos 5 output at $50/MTok, so a Fable loop metered at the Opus rate believes
  it has spent half what it has and sails through the ceiling meant to halt it.
  Also records that Claude 4.7 and later use a tokenizer producing roughly 30
  percent more tokens for the same text, so inherited ceilings need re-deriving.
- **The security-gate finder no longer receives an under-reporting instruction.**
  "Be skeptical, drop aggressively" is gone; current models follow that literally
  and report less. The filter it was reaching for already exists as that prompt's
  two-pass architecture, and over-dropping is now policed as hard as over-keeping.

- **Public dependency bootstrap is runnable without private fleet data.** The
  mirror now receives deterministic, schema-valid empty baseline and ledger
  shells, while sync replaces every private package lane, project name, report,
  and finding before leak checks. Empty registry/blacklist placeholders no
  longer parse as projects, HTML-commented example rows remain inert, and
  executable tests prove `trellis deps check` and `ledger-check` work in a
  fresh public clone. Synced operator docs now keep every public reference
  resolvable without exposing private plan directories, and the public test
  inventory no longer requires deliberately excluded private workflows.

- **Fleet baseline reconciliation.** Pin the published TypeScript 6 compiler-API alias,
  the Node 24 runtime-matched `@types/node` line, Firebase's Node 22 type lane,
  shared globals/PyJWT/FastAPI releases, and ignore generated Vercel output so clean
  remediation heads validate without false drift. Resolve the default projects
  root relative to Trellis so the public mirror contains no maintainer-specific
  absolute path.
- **Fleet audit and conductor fail-closed controls.** `test-health` now halts
  off-host before project access, uses no-optional-lock git reads, and forbids
  dependency hydration. Conductor runs rank-only after any ref-refresh failure,
  blocks all branch/worktree/spec mutation, and accepts credentials only from
  task secrets or Keychain. Auto-spec is temporarily zero while the backlog is
  reconciled; delivered rows and the narrowed the single-app project Loop 5 scope now match main.
- **Permanent blacklist reconciled.** `product-videos` is permanently excluded;
  the obsolete `the multi-frontend app-cc-data` and `DocSynapse` rows were removed while their
  history remains in git.

- **TypeScript compatibility lane corrected to published registry state.** The
  native compiler remains 7.0.2; the compiler-API alias is 6.0.2 because
  `@typescript/typescript6` has no published 6.0.3 release. Fixtures pin the
  same installable side-by-side arrangement.
- **Next lint compatibility lane recorded.** Next projects use ESLint 9.39.2
  while the current `eslint-plugin-react` throws under ESLint 10; non-Next
  projects remain on the 10.4.1 lane until the upstream plugin converges.

### Fixed

- **Workflow required stages now fail closed instead of disappearing as nulls.** Canonical recipes preserve one settled receipt per declared identity, emit structured `workflow_stage_gate` JSON with expected/success/failure counts and IDs, and throw before later required stages when a unit is null, throws, or returns the wrong identity. Valid negative/HOLD verdicts still count as completed receipts. Codex remains optional where intended (`verify-panel`), while a Claude fallback is required and can no longer fail silently. The Workflow test stub now matches production parallel/pipeline failure semantics, including per-item stage skipping and `(previous, originalItem, index)` arguments (spec 024).

### Fixed

- **Hook and gate correctness.** Stop-hook re-entry, Codex pre-push fallback, untracked-file review coverage, nested-review recursion, eslint availability, absolute Go paths, destructive-command bypasses, autonomy resolution/decision receipts, session temp files, and mandatory-pipeline config validation all have executable regressions across both harnesses.
- **Orchestration correctness.** Codex producer and verifier now share the real caller worktree; explicit worktrees cannot collide inside a concurrent wave; dependency-serialized reuse remains valid; conflict repair, target-cwd threading, drift grouping, effort policy, concurrency schema, and no-progress semantics are aligned. Conductor refreshes each project once under a timeout, aborts on partial refresh, and binds ranking/spec worktrees to immutable main SHAs.
- **Fleet tooling correctness.** Eval coverage reconciles active non-blacklisted projects in both check modes while supporting the intentionally private-input-free public mirror. A shared current-format blacklist parser protects fleet mutators; prerelease SemVer ordering, app-server freshness, doctor paths containing spaces, disk-janitor discovery failures, rollout dry-runs, and literal mirror substitutions are covered by focused tests.

## [v1.0.0-rc.12] — 2026-07-14

### Added

- **`core-rules/references/programmatic-tool-calling.md`** — a spike / pattern doc (no tooling) for audits that fan out to **many** tool calls: batch the calls into one `bash`/code pass and reduce the results in the script, so the model pays for the *answer*, not the *fan-out*. Generalizes batching used by the private dependency-vulnerability audit (osv.dev `/v1/querybatch`) and names the API's **programmatic tool calling** (public beta) as the capability-gated platform form. Adopt-loop (spec 008, digest 2026-07-07 P5).

### Changed

- **Audit remediation closeout (spec 015).** All 67 findings from the 2026-07-13 specs/implementation audit now have either a regression-backed fix or an explicit disposition. Shipped specs 005–014, acceptance ledgers, release claims, command references, README census, and the duplicate spec number were reconciled to implementation truth. SPEC 013 is deliberately labelled implementation-shipped / acceptance-partial; its missing live mixed-agent and warm-resume observations are not represented as completed receipts.
- **Public mirror boundary tightened.** `scheduled-tasks/` is no longer published and is pruned from the public tip; current operational examples are genericized. Existing public history is accepted as disclosed rather than force-rewritten, while designated ADR/CHANGELOG/deferred provenance remains intact. Dry-run now lints an apply-equivalent simulated mirror before any mutation.

### Fixed

- **Hook and gate correctness.** Stop-hook re-entry, Codex pre-push fallback, untracked-file review coverage, nested-review recursion, eslint availability, absolute Go paths, destructive-command bypasses, autonomy resolution/decision receipts, session temp files, and mandatory-pipeline config validation all have executable regressions across both harnesses.
- **Orchestration correctness.** Codex producer and verifier now share the real caller worktree; explicit worktrees cannot collide inside a concurrent wave; dependency-serialized reuse remains valid; conflict repair, target-cwd threading, drift grouping, effort policy, concurrency schema, and no-progress semantics are aligned. Conductor refreshes each project once under a timeout, aborts on partial refresh, and binds ranking/spec worktrees to immutable main SHAs.
- **Fleet tooling correctness.** Eval coverage reconciles active non-blacklisted projects in both check modes while supporting the intentionally private-input-free public mirror. A shared current-format blacklist parser protects fleet mutators; prerelease SemVer ordering, app-server freshness, doctor paths containing spaces, disk-janitor discovery failures, rollout dry-runs, and literal mirror substitutions are covered by focused tests.

## [v1.0.0-rc.11] — 2026-07-10

- **Effort band narrowed: xhigh+max only (PR #136, operator directive, temporary).** `medium`/`high` suspended across `docs/codex-routing.md §3`, the codex-worker input contract, all three recipe `EFFORT_ENUM`s, and MANIFEST; revert text carried in §3 + a `follow-ups.md` ledger row. `supportedEfforts` capability floors untouched (capability ≠ policy).
- **No-duplicate-work rule — race-the-legs RETIRED (PR #138, operator directive).** Same work order never dispatches to more than one agent/leg; sequential degrade replaces racing; cross-model review of one produced diff stays legitimate. Speed doctrine now five live patterns; prior same-day ADRs annotated partially-superseded.
- **Sol ultra capability re-ground (PR #138; ADR `2026-07-10-sol-ultra-capability-reground.md`).** Source-verified (`openai/codex` @ rust-v0.144.0): ultra = max effort on the wire + proactive-delegation prompt injection (harness mode, not a deeper tier); CLI default 4 concurrent threads; companion v1.0.5 caps at xhigh so max/ultra are Bash-direct only. Spec 011 D4a prerequisites SATISFIED — telemetry via `turn.completed` usage in `codex exec --json`, ×4 accounting anchored to the 4-thread default in loop-safety, instrumented paired run committed (`specs/011.../research/ultra-probe-2026-07-10/`; ultra vs xhigh 1.38–2.09× tokens). Ultra unlocked for **attended main-loop Bash-direct** dispatch only; recipes keep the hard-reject on surface + visibility grounds.
- **Sandboxless-hatch ban mechanized.** `block-destructive.sh` (both harnesses) denies codex bypass-sandbox + max/ultra compounds; 4 new bats cases (25/25 green).
- **Teammate hook env fixed.** GUI-spawned panes lack nvm in PATH → node-invoking hooks were silently dead; fixed with a `~/.local/bin/node` shim + `PATH` prefix on the codex-plugin `hooks.json` commands and the user-level PostToolUse hook (`env -i` verified). Re-apply after plugin updates (ledger row).
- Adversarial review: 28-agent workflow, 21 confirmed findings (1 blocker: unattended-ultra scoping gap) — all folded pre-merge.

## [v1.0.0-rc.10] — 2026-07-10

### Added
- **GPT-5.6 effort ladder v2 (spec 011 Phase A).** Explicit-effort-or-error on every Codex unit (enum `medium|high|xhigh|max`; omitted = validation error, never a default); `max`/`ultra` exception tiers, opt-in with receipt-logged justification; `ultra` hard-rejected in recipes until token telemetry + ×4 concurrency accounting + one instrumented run exist. Six-field work-order contract + verbatim honest-reporting clause in both runnable prompt builders (5.6 system-card hardening). `supportedEfforts` fail-closed degrade — reject-and-reroute, never clamp. `scripts/codex-effort-preflight.sh` + executable SC3/SC4 matrix (`wf-stub.mjs`) against the real recipes. §2 strength figures untouched behind a dated stale-banner (Phase B re-grounds on ≥2 independent non-OpenAI evals; expiry 2026-08-15). ADR `2026-07-10-gpt-5-6-effort-reground.md`.
- **Follow-ups convention (spec 012).** Prioritized follow-ups at completion boundaries (spec status flip, PR open, DoD receipt), derived zero-exploration, captured in per-spec `## Follow-ups` tables + a root `follow-ups.md` ledger; `<!-- follow-ups: N|none -->` marker beside the DoD receipt; both `stop-verify` hooks warn (non-blocking, warn-stays-warn test-asserted) on receipt-without-marker, with dod-receipt spans stripped pre-scan so a receipt quoting the marker cannot false-satisfy.
- **Blocking `codex-worker` + `codex-fanout` (spec 013; implementation shipped, acceptance partial).** Canonical agent def under `core-rules/agents/` (inherited via `.claude/agents/` symlinks; new projects wired by onboard; `rollout-codex-worker-agent.sh` for the fleet): explicit-background launch, foreground poll chunks, collaboration-tool-ban preamble, bounded stall recovery (cancel + one annotated retry; one-tier-lower on thread-create wedge), receipts with attempts/downgrades/ids. `codex-fanout.wf.js`: mixed Codex/Claude fan-out, config-knob cap (`codex_fanout.concurrency`, default 4), topological `dependsOn` waves, branch-based conflict isolation, anchored receipt STATUS parsing, leak guard with cancel-on-leak. All Workflow dispatch migrated off the fire-and-forget rescue path (now interactive-only). Current speed doctrine is five live patterns — cross-harness pipelined verify, warm-thread pool, primer-fed dispatch, streaming merges, ultra-as-node — plus the no-duplicate-work rule; the original rc.10 race pattern was retired by rc.11. Focused SC2 stall recovery is 2/2 green and the containing runtime recipe suites are 41/41 green; the six-unit stub is structural only, and live SC1/SC3/warm-thread SC5 receipts remain open. `codex-worker-preflight.sh` (CLI ≥0.144, shadowed installs, stale app-servers, pin, companion enum). ADRs `2026-07-10-gpt-5-6-dual-harness-program.md`, `2026-07-10-codex-parallel-orchestration.md`.

### Changed
- **Fan-out doctrine: dynamic workflows preferred over named teammates** on teams-enabled harnesses — teammates never auto-terminate (probe-verified: graceful `shutdown_request` and `TaskStop` both work when invoked, but nothing invokes them automatically) and teammate panes can spawn with hooks dead (`node` absent from PATH). Lifecycle-by-construction over lifecycle-by-discipline (`orchestrate/SKILL.md`).
- `docs/codex-routing.md` §1 topology reframed as policy choice (Codex now has native multi-agent surface); §4.5 canonical Workflow dispatch = `codex-worker`; §6 review invariant precise wording ("never delegated to the executor that produced the diff"); loop-safety gains worker-stall/race/ultra accounting.

## [v1.0.0-rc.9] — 2026-07-09

### Added
- **`writing` — twelfth canonical skill (spec 010).** Drafts and publishes blogs + X threads in the author's or project's voice: voice load → draft → self-review → scriptable validation → publish → receipts. Full auto-post on explicit invocation (`disable-model-invocation: true`; invocation = authorization, named targets bound the scope); posting leg capability-gated with paste-ready degrade; never deletes or edits published content. `core-rules/skills/writing/`.
- **`check-writing.sh` blocking validator** — blog mode (em/en-dashes outside code fences, slop vocabulary, bold-lead-in bullets, antithesis clustering) + thread mode (4–8 tweets, ≤280 chars, no links in tweet bodies — link rides a reply, per the open-sourced ranker). Fixtures + bats. Built by Codex under the 009 pilot (ledger row 2).
- **Dated references:** `ai-tells.md` (clustering-is-the-signal catalog), `x-thread.md` (ranker weights + composer mechanics), `voice.md` (per-target-repo `docs/voice.md` convention — voice files structurally outside the mirror sync).
- `scripts/rollout-writing-skill.sh` (debrief-pattern fleet symlink install); ADR `2026-07-09-writing-skill.md`.

## [v1.0.0-rc.8] — 2026-07-08

### Added
- **Interactive executor delegation (spec 009).** Bounded work-order units may route to a cheap executor leg (Codex via companion, or a cheap Claude worker) from any turn, not only inside orchestrated fan-outs — advisory-first pilot with ledger + flip criteria. Route predicate (work-order vs design, ~20-line soft floor, session-tools + bright-line carve-outs; review never delegated), canonical delegation prompt template, per-unit resume + two-failed-rounds takeover with failure taxonomy, per-dispatch tracking receipt. `docs/codex-routing.md §6`, `orchestrate/references/codex-executor.md`.
- **Ref-integrity guard in `sync-to-template.sh`:** any synced file referencing an unsynced `core-rules/*.md` now fails the sync (dry-run and apply).
- ADR `2026-07-08-interactive-codex-delegation.md`.

### Changed
- **Effort doctrine:** dispatch-time effort ladder for interactive units (xhigh hard/verify, high standard implementation, medium/low mechanical) replaces blanket xhigh; workflow recipes keep xhigh (follow-up named). `docs/codex-routing.md §3`.
- **Routing economics refreshed:** both engines metered; dual-pool quota-headroom rationale; strength claims re-ground only via the 008 model-launch trigger.

### Fixed
- **`core-rules/loop-safety.md` now ships to the public mirror.** It was referenced by 13 synced files (CLAUDE.md § Loops, `references/loops.md`, orchestrate skill + recipes) but absent from SYNC_PATHS — every public fork saw dangling references.

## [v1.0.0-rc.7] — 2026-07-07

Process parity + the mandatory feature pipeline. Makes process enforcement **equal across Claude Code and Codex** and makes the spec pipeline **mandatory for feature-sized changes** — both via one lever: a deterministic pre-push gate keyed on git/filesystem state, so the state (not the model) decides. **Default OFF**; the public template ships off and a fresh install is unchanged. Spec/plan/tasks/clarify: `specs/006-process-parity-and-mandatory-pipeline/`. ADR: `docs/adr/2026-07-07-mandatory-pipeline-and-parity.md`.

### Added

- **The spec-gate** (`core-rules/hooks/lib/spec-gate-core.sh` + `core-rules/hooks/spec-gate.sh` + the byte-identical Codex twin). A pure function of git/fs state: over a size floor, a branch's push is refused unless ONE of — a **spec triad added in this branch's range** (+ an interview artifact), a size-capped **`/surgical`** declaration, or a logged **`/surgical --emergency`** override. Load-bearing teeth at **pre-push** (harness-agnostic git hook = parity by construction); a **Stop-hook** early-warning on both manifests. Fail-**open** on a broken env, fail-**closed** on a present-but-malformed config.
- **`/surgical` command** (`core-rules/commands/surgical.md`) + the marker writer (`spec-gate.sh --mark` / `--mark-emergency`). Writes a branch-bound, size-capped exemption marker; over-ceiling surgical claims and emergency overrides are appended to a gitignored audit log. Inherits to `.claude/commands` + `.agents/commands` + `.agents/workflows`.
- **`mandatory_pipeline` config block** (`enabled` default false, `spec_required_diff_lines` 80, `surgical_max_diff_lines` 400) — in the operator config, the template example, and the JSON schema. Resolution: project-local → central → built-in (off).
- **Doctor Codex-runtime check** (`hc_codex_hooks_enabled`) — warns when Codex is enabled but its runtime hooks are off (`[features] hooks = true`), the condition that would silently no-op the whole Codex enforcement path.
- **Tests**: `scripts/tests/spec-gate.bats` (25 cases incl. default-off, C-CRIT-1/2, surgical/emergency + audit, branch-bound isolation, L4/5 path, fail-open/closed, determinism, Stop-mode block, harness parity) + `scripts/tests/codex-hooks-enabled.bats` (6 cases).

### Changed

- **Doctrine reconciled across 10 files** to one knob-conditional statement (`engineering-process.md` §14.7 authoritative): the `clarify → spec → plan → tasks → analyze` pipeline is **opt-in by default**; when `mandatory_pipeline` is enabled it is **required for above-floor changes**; sub-floor work stays surgical-default at every setting. The old "always opt-in" assertions in `spec`/`clarify`/`analyze`/`execute`/`README`/`inheritance` were rewritten; `brainstorming`'s always-on design-gate is preserved and gains the gate-interaction clause (recognized form required above the floor — no surgical dodge for real features). `CLAUDE.md` Planning + Autonomy and `autonomy.md` state the pipeline is **not** a bright-line guardrail — *who answers* the intake follows the slider (L1–3 `clarify.md`/waiver, L4/5 `decisions-log`).
- **Cross-project process audit** — check 11 reconciled to knob-conditional; new **check 11b** surfaces the gate's audit trail (oversized-surgical + open emergency-overrides with no follow-up spec).

## [v1.0.0-rc.6] — 2026-07-07

Loop-selection doctrine. Integrates the Claude team's *"Getting started with loops"* mental model into Trellis. Spec/plan/tasks: `specs/007-loop-selection-doctrine/`. ADR: `docs/adr/2026-07-07-loop-selection-doctrine.md`. Pure doctrine — no new hook, command, or mechanism.

### Added

- **`core-rules/references/loops.md`** — the loop-*selection* layer Trellis lacked. Maps the four loop types (turn-based / goal-based / time-based / proactive) to Trellis primitives with a decision table, and for each **hands off halting to `loop-safety.md`** rather than restating the ceilings. Grounding confirmed Trellis already *leads* the blog on loop safety (the three-ceiling halting contract, dollar + no-progress ceilings, the merge bright-line) but had no doc answering *which* loop to reach for.
- **Orchestrate norms** (`orchestrate/SKILL.md`) — the **pilot-before-a-large-fan-out** norm (validate a recipe on a 2-3 target subset before scaling) and the canonical **proactive-loop five-stage shape** (detect → triage → resolve-in-parallel → adversarial-review → respond), cross-referencing the recipes that already embody stages (conductor, `drift-holdpr`, `verify-panel`).

### Changed

- **`loop-safety.md`** gains a cross-link (which-loop → `loops.md`; how-it-halts → itself) and a "start simplest — reach for the simplest primitive with a real stop condition" restraint line, the loop-analogue of surgical-default. The blog's operating practices (verification, adversarial review, encode-the-fix, budget awareness) are folded into `loops.md` as **pointers to machinery Trellis already ships** (`stop-verify`/DoD, `verify-panel`, `gotchas`/`propose-rules`/rule-of-three, the three ceilings), not re-authored.

## [v1.0.0-rc.5] — 2026-07-05

SE-board modernization, agent-skills fold-in, and automation-first. Spec/plan/tasks: `specs/005-se-modernization-and-skill-foldin/`. Built cross-model (Codex adversarially reviewing Claude's work through the tracked wrapped path) — the P0 review caught a HIGH prune-safety bug before it landed.

### Added

- **Sync-hardening (Workstream D).** `scripts/lib/mirror-lint.sh` greps the **whole** public mirror — including the public-only files the allowlist sync never touches (`README.md`, `SETUP.md`, `AGENT_SETUP.md`) — for absolute-path leaks (hard-fail anywhere) and stale `antigravity` outside the historical record (`docs/adr/`, `docs/specs/`, `CHANGELOG.md`, the removal tooling); maintainer name + github user are deliberately **not** denylisted (legitimate public attribution / clone URLs). `sync-to-template.sh` gains a `DELIST_PRUNE` register (path-safety-guarded `git rm` of renamed/retired paths — never a blanket unsynced-delete) and a fail-closed post-apply lint that aborts before any commit/push. This guards the exact RC.4 stale-AntiGravity regression. Tests: `mirror-lint.bats` (16), `hook-parity.bats` (bidirectional Claude↔Codex).
- **Cross-model verify-panel recipe** (`core-rules/skills/orchestrate/recipes/verify-panel.wf.js` + reference) — per hard finding, a Claude reviewer and a Codex reviewer judge in parallel and merge into a consensus (`agree-real` / `agree-not-real` / `split` / `single-model`), degrading to single-model when Codex is absent. Realizes the reserved "second-opinion → the other model" routing and the parked `hooks.md` v2 multi-angle reviewers.
- **Process primitives folded from `addyosmani/agent-skills`** (process-only; domain knowledge stays reference-only, per the lean-spine decision): new `core-rules/references/` — `doubt-driven-development` (CLAIM→EXTRACT→DOUBT→RECONCILE→STOP), `source-driven-development`, `versioning`, `deprecation-and-migration`. Nuggets folded into existing skills: `clarify` (hypothesis + confidence per question, predict-to-stop), `tasks` (vertical / contract-first / risk-first slicing taxonomy), `brainstorming` (idea-refine divergent lenses).
- **Automation-first, safe tier.** **C1** — the daily digest now emits a tiny `<root>/.claude/audit-digest.md` that the `session-context` SessionStart hook injects (a push of unresolved findings when work begins, not the pull of a cron report); the `daily-project-digest` task is migrated on-disk. **C5** — `execute` capability-gates execution-heavy bounded units to the Codex executor via the tracked wrapped path (verify + review-of-actual-diff + DoD receipt run identically on a Codex diff).
- **Automation-first, Component-D tier — shipped behavior defaults OFF (current behavior preserved).** **C2** `drift-holdpr` recipe (opt-in, inert until invoked): mechanical drift → a `[HOLD]` PR per project, never merging, never touching project main, refusing non-mechanical divergence, under its own loop-safety ceilings. **C7** gotchas-rollup `auto_promote_pr` (default off = recommend-only; on = a clean n≥3 cluster opens a `[HOLD]` rule-of-three PR against core-rules). **C8** conductor `auto_execute_top_n` was documented in scheduled-task prose but did not ship as a canonical config/schema-backed executable knob; it remains deferred. The **merge bright-line is absolute at every shipped setting** — no knob crosses it.

### Changed

- **Reviewer coverage contract now lives in the prompt string** (A1). The `code-reviewer` prompt gains one explicit line — "report every finding including low-severity/low-confidence; coverage is your job, filtering is not" — in both byte-identical copies, guarded by a new `code-reviewer-parity.bats`. (Grounding found the shipped prompt was already correct on coverage; this makes the contract live in the string, not only the prose.) Five-axis review framing (correctness/readability/architecture/security/performance, review-tests-first, net-health) added to the reviewer **prose**.
- **Edit-safety rule corrected** (S2): the "Edit fails silently on stale `old_string`" premise is retired (the tool errors loudly and the harness tracks file state); the non-hook-backed post-edit re-read is dropped, the `reread-guard`-enforced before-edit re-read kept. **Debugging** now escalates reasoning effort (`/effort max` / ultracode) at the two-attempts stuck-point (A5). **The "max 7 files per phase" cap is now an autonomy-scoped soft ceiling** that widens at L4/L5 (S4).
- **`docs/gpt-5.5-steering.md` → `docs/gpt-5.x-steering.md`** (A6/S3): the effort §1 that contradicted `codex-routing` (Codex `xhigh`-default, plan/analyze → Claude) is dropped and deferred to `codex-routing.md`; verbosity, `update_plan`, and the progress-floor survive.
- **The wrapped tracked path is now Trellis's *prescribed* Codex dispatch** (§4 + `codex-routing.md` §4.5 + `codex-executor.md`): dispatch Codex via `agent(prompt, { agentType: 'codex:codex-rescue' })` inside a Workflow (a first-class harness-tracked node) as the canonical method — there is no wrapper-free path (Claude Code spawns Claude models only; the plugin ships no MCP server). The recipe now **forces synchronous** and detects a background job-handle result to degrade it — closing a real bug where a backgrounded Codex unit silently dropped its result from a fan-out. `check-docs.sh` now implements the advertised "CHANGELOG entry added" warn (closing a reference↔script gap).

### Deferred (to rc.5.1, documented — not dropped)

- **C3** (pr-gate shift-left) + **C6** (primer-capture nudge) — advisory nudge hooks needing dual-manifest wiring. **C4** (L5 auto-append to `gotchas.md`) — a write gate best built after extracting the autonomy-level resolution into a shared lib. Tracked in `specs/005-.../tasks.md` Follow-ups.

## [v1.0.0-rc.4] — 2026-07-05

### Added

- **Cross-harness orchestration — Claude as orchestrator, Codex as a dispatchable executor node.** Trellis previously ran Claude and Codex as pure *parity* harnesses (byte-identical rules, each agent working alone). This release adds the ability for Claude, while driving a dynamic workflow or loop, to dispatch execution-heavy bounded units of work to **Codex as an executor node**, routing each unit to the model whose documented strengths fit it — Claude keeps planning, review, and synthesis; Codex takes the token-cheaper, faster, autonomous execution bulk. The strength-routing policy ships as durable steering **intent** in the new **`docs/codex-routing.md`** (sourced to the July-2026 community/benchmark consensus, not model recall), and as **one capability-gated clause** in `core-rules/CLAUDE.md §Context management` — never as an in-file model conditional (CLAUDE.md/AGENTS.md remain byte-identical symlinks; ADR 2026-05-08 preserved). Codex is a **runtime-detected capability**, not a hard dependency: presence is gated via `codex-companion.mjs setup --json`, and a failed / absent / limit-hit Codex unit degrades cleanly back to the orchestrator (a limit-hit and a failure are the same signal — there is no quota API). The framework is inert on the public mirror without the `openai-codex` plugin. Both models default to `xhigh` effort (Codex's ceiling is `xhigh`, no `max`). ADR: `docs/adr/2026-07-05-dual-harness-orchestration.md`; plan: `docs/plans/2026-07-05-codex-claude-dual-harness-integration.md`.
- **`codex-executor` orchestrate recipe** (`core-rules/skills/orchestrate/recipes/codex-executor.wf.js` + `references/codex-executor.md`) — the reusable mixed-harness fan-out: route `execute`-kind units to Codex when available, keep `plan`/`review`/`synthesize` units on the orchestrator, degrade to Claude-only when Codex is absent. Documents both dispatch paths — Bash-direct from the main loop (zero wrapper) and the in-engine `codex:codex-rescue` forwarder (cheapest in-Workflow path) — and carries a loop-safety `safety` block plus the Component-D guardrails (HOLD-only PRs, own autonomy ceiling, bright-lines on every Codex unit, bypass-perms for overnight runs). Built and reviewed **cross-model**: a bidirectional review (Codex reviewing Claude's work and vice versa) caught two real bugs in the recipe before it landed.
- **Per-model loop budget rate.** `core-rules/loop-safety.md` and the `loop_safety` config block gain an optional **`codex_usd_per_mtok`** so a cross-harness loop attributes Codex-unit spend at the Codex rate instead of the Opus `usd_per_mtok`; absent, it falls back to the single rate (backward compatible).

### Removed

- **AntiGravity harness support (fully stripped).** AntiGravity was admitted as a third harness in v0.4.0 with native hooks deferred, but never became competitive with Claude Code + Codex and was not enabled in any active instance. Removed from the `harnesses` enum (`trellis.config.schema.json`), the onboard + rollout script gates (dropping only the `|| antigravity` disjunct — **Codex parity and the shared `.agents/` surface, including `.agents/workflows/`, are untouched**, since Codex reads them too), the `process-gate` branch-name allowlist, `health-checks` (its `.agents/workflows` check relocated into the Codex path), and the narrative docs. `docs/antigravity-steering.md` is deleted and removed from the public-mirror sync set. The ADR `docs/adr/2026-05-20-antigravity-third-harness.md` is marked **Superseded** by the dual-harness ADR (history preserved). Historical records (`audits/`, `specs/001-*`) are left as-is.

## [v1.0.0-rc.3] — 2026-07-04

### Added

- **Loop-safety contract — the canonical halting guarantee for every Trellis loop.** Trellis is already a loop system (the 16 `scheduled-tasks/` cron loops, the `orchestrate` fan-out workflows, `/loop` and `/goal`), but had no single named contract that every loop halts — halting logic was scattered across the Workflow token budget, `autonomy.md`, and ad-hoc per-task caps. The contract requires every loop to **declare and honor three ceilings and halt on any one**: `max_iterations` (baseline 100), `no_progress_iterations` (baseline 3, keyed on a per-loop **progress signal** — commit/PR, file delta, new finding, work-list drain, or the catch-all state-hash change; a one-shot fan-out with no rounds declares `null`), and `budget_ceiling_usd` (baseline 1000, mapped onto the Workflow engine's token-native `budget.total` via a documented usd-per-MTok rate). Safe-by-default: a loop authored with no thought still halts, and a loop in a broken/misconfigured context falls back to documented built-in constants identical to the baselines. The ceiling **values** live in a new optional `loop_safety` block in `trellis.config.json` (and its schema), resolved most-specific-first — per-loop `safety` override → project-local `.trellis.config.json` → central config → built-in fallback — mirroring the `autonomy` resolution pattern. On a trip the loop hard-stops (never auto-continues) and emits a structured halt report (which ceiling tripped, last progress marker, work done); unattended / cron / `--run-in-background` loops surface the halt in their run report rather than dying silently. This ships as **doctrine + declared fields, not a mechanical enforcement hook** (engine interception is explicitly deferred); compliance is kept honest by a drift check folded into the weekly `cross-project-process-audit`. The policy lives in the new `core-rules/loop-safety.md`, is discoverable to agents through a new `## Loops` section in the always-loaded `core-rules/CLAUDE.md`, and is cross-referenced from `autonomy.md`; the `orchestrate` recipe template and `fanout-verify.wf.js` carry a `safety` block and each scheduled-task prompt declares its stanza. The foundational sub-project of the loop-safety trio (the nesting-depth budget and the "Mayor" loops-supervising-loops recipe extend it). Design: `docs/specs/2026-06-09-loop-safety-contract-design.md`; research: `docs/research/2026-06-09-agent-loops-and-nested-subagents.md`.
- **`scripts/rollout-debrief-skill.sh`** — idempotent per-project installer for the `debrief` skill symlink, modeled on `rollout-builder-skills.sh`. Honors `harnesses` (`.agents/` parity for Codex/AntiGravity), reads the registry, and backs up any pre-existing directory before linking. Used to roll `debrief` out to all 8 registered projects (both surfaces). Deliberately does **not** touch `.gitignore`: the stale per-project fragments already omit `execute`/`brainstorming`/`orchestrate`, so debrief joins a pre-existing fleet-wide drift rather than a new one — refreshing those fragments is a separate, batched re-onboard concern.
- **`scripts/rollout-orchestrate-skill.sh`** — idempotent per-project installer for the `orchestrate` skill symlink, the exact analog of `rollout-debrief-skill.sh`. `orchestrate` (the tenth canonical skill) was seeded by `onboard-project.sh` going forward but never backfilled onto the four projects onboarded before it landed (the monorepo project, the multi-frontend app, the RAG service, the polyglot monorepo), so they were running 9-of-10 canonical skills. This script closes that gap: registry-driven, `harnesses`-gated `.agents/` parity, backs up any pre-existing directory before linking. Rolled `orchestrate` out to all 8 registered projects (both surfaces) — the fleet now carries the full canonical skill set.

### Changed

- **Codex harness parity with Claude Code.** Codex now carries the default-on
  `propose-rules` Stop hook, receives the same shared reviewer/UI hook cores
  during onboarding and sync, and is checked by `doctor` for hook manifest,
  hook-lib, reviewer-core, and `process-gate-local` parity. The parent drift
  audit scope now treats Codex hook assets and shared reviewer cores as
  first-class rollout artifacts.
- **`scripts/onboard-project.sh` — the `.gitignore` Trellis block is now GENERATED, not appended (closes the fleet-wide stacking drift).** The old `ensure_gitignore_fragment` cat-appended a static template whenever a version sentinel changed and never removed prior blocks, so projects accumulated stacked, stale Trellis blocks that omitted newer symlinks — the four `execute`/`brainstorming`/`orchestrate`/`debrief` links showed up as untracked across the whole fleet. Replaced by `write_gitignore_block`: `seed_symlink` records every absolute-target link it creates, and at the end of the run the block is regenerated in full, listing exactly those machine-absolute symlinks (the relative `AGENTS.md` → `CLAUDE.md` link is excluded, so it stays tracked — the user's rule "ignore only the hardcoded-symlink paths"). The block is **version-agnostic** (no skill-count sentinel) and self-healing: each run strips all prior Trellis-managed blocks (every historical sentinel + the legacy `end SE Core fragment` end-marker variant) plus any orphaned canonical-symlink lines stranded between stacked blocks, collapsing them into one clean block. Stripping is **per-block** (not span-based) and the orphan sweep matches only exact Trellis-owned strings, so project-authored `.gitignore` content — even when interleaved between stacked Trellis blocks (e.g. the polyglot monorepo) — is preserved. Rolled out to all 8 registered projects, one PR each. ADR: `docs/adr/2026-06-05-gitignore-generated-block.md`.
- **`engineering-process.md` + `scripts/rollout-{feature-skills,builder-skills,process-gate-skill,presets}.sh`** — onboarding narrative and operator hints updated to describe the generate-and-replace mechanism; the obsolete "paste the fragment yourself" advice is replaced with "re-run `onboard-project.sh`".
- **`core-rules/CLAUDE.md` (and its `AGENTS.md` symlink) — genericized project-name attributions in the always-loaded parent rules.** The four rules promoted into the parent surface from `deferred.md` (worktree-safety, code-asset pairing, cloud-provisioning region check, ADR convention) carried parenthetical project-name attributions (`(the monorepo project, the portfolio site, the polyglot monorepo, the RAG service)`, etc.) — the only project names anywhere in the always-on surface that ships verbatim to the public mirror. Replaced with counts (`(observed across N projects)`), preserving the "grounded in real incidents" evidential weight without naming private projects in the every-session surface. Full provenance (which projects, n-counts, incident dates) is retained in `core-rules/deferred.md`, the CHANGELOG, and the ADRs. Unblocks the public-mirror sync of the post-RC core-rules promotion.

### Removed

- **`core-rules/templates/project.gitignore.fragment`** — deleted. The Trellis `.gitignore` block is now generated by `onboard-project.sh` from the symlinks it creates rather than cat-appended from a static template, so the template is obsolete. Its references in `engineering-process.md` and the rollout-script hints are updated in lockstep.

## [v1.0.0-rc.2] — 2026-06-05

**Dynamic-workflow adoption — Trellis already lived ~80% of the "harness for every task" doctrine (parallel subagent fan-out, verifiable-goal framing, the code-review subagent as adversarial verification, phase decomposition), but the genuinely-new orchestration patterns were unnamed and the ad-hoc `.wf.js` scripts were bespoke one-shot runs, not a reusable library. This release names the patterns, canonicalizes the recipes into a capability-gated `orchestrate` skill that ships through the existing skill-symlink rail to both harnesses, and folds one capability-conditional clause into the always-on parent rules — without leaking Claude-specific surface into the shared Codex prompt.** Design: `docs/specs/2026-06-03-dynamic-workflows-design.md`. The audit-remediation auto-fan-out (Component D) is split to its own follow-up spec, given its higher unattended-autonomy ceiling.

**`debrief` — the teach-it-back skill (eleventh canonical skill).** A member of the Claude Code team's "wise teacher" `CLAUDE.md` prompt, ported to a single harness-neutral, explicit-invoke-only skill: after autonomous work the agent teaches the change back so the human retains the mental model — the deliberate counterweight to the L4/L5 autonomy slider. The port neutralizes the source's Claude-specific surface (gendered voice → neutral; `AskUserQuestion` quiz → capability-gated with a numbered-inline degrade; the `/goal` "don't stop until understood" → the verifiable-goal rule in `CLAUDE.md`, no CLI dependency), and `disable-model-invocation: true` carries the never-auto-fire intent directly — collapsing the originally-planned command+skill pair after Claude Code's command/skill name-collision rule (the skill wins, shadowing the command) made that shape unworkable. Design: `docs/specs/2026-06-05-debrief-skill-design.md`. ADR: `docs/adr/2026-06-05-debrief-teach-it-back-skill.md`.

### Added

- **`orchestrate` — the dynamic-workflow orchestration skill (tenth canonical skill).** Spec-primary architecture: `SKILL.md` is the durable, harness-neutral specification — when-to-use, the pattern catalog, the capability gate, the two-level graceful degrade, the recipe index, and the authoring guide. The `.wf.js` files under `recipes/` are one implementation of that spec (the implementation for a workflow-orchestration tool), and double as a readable stage spec for harnesses that have no such tool. The pattern catalog (`references/patterns.md`) cross-references the four patterns the parent rules already carry (fan-out-and-synthesize, adversarial-verification, generate-goal/loop-until-done, phase-decomposition) and teaches only the two genuinely-new shapes as first-class entries — **tournament** (N candidates compete via pairwise comparison at a scale one context can't hold) and **generate-and-filter** (generate many candidates cheaply, then filter by an explicit quality metric). Ships generic, parametric skeletons — `template.wf.js` (blank starting point: `meta` block, structured-output schema stub, fan-out/verify/verdict scaffolding), `fanout-verify.wf.js` (fan-out-per-target → verify on host → structured verdict), and a `MANIFEST.md` recipe index — not the bespoke one-shot scripts. Every shipped file is parametric and path-neutral; targets come from the registry and dates/scope from `args` or a sidecar config, never baked literals.
- **Capability-conditional orchestration clause in the parent rules.** A single clause folded into the existing parallel-dispatch rule in `core-rules/CLAUDE.md` (the always-on, every-session surface, mirrored to Codex/AntiGravity via the `AGENTS.md` symlink): *if the harness exposes a tool that spawns and coordinates subagents, prefer orchestrating multi-stage work through it (decompose → fan-out → adversarially verify → synthesize); otherwise run the same stages yourself.* Gated on **capability, not harness identity** — the condition is genuinely correct for both harnesses and self-activates the day Codex ships its own workflow runner, with no Trellis change. No new pattern catalog lands in the always-loaded rules; the catalog and recipes are paid for only when orchestration is relevant.
- **`debrief` — the teach-it-back skill.** A single explicit-invoke-only skill (`disable-model-invocation: true`) under `core-rules/skills/debrief/` (`SKILL.md` + `references/quiz-and-degrade.md`), inherited to both harnesses via the existing skill-symlink rail. Gated incremental teaching: restate-first diagnosis, three understanding tiers (problem·branches / solution·edges / broader impact), drill-the-whys, an ELI ladder, a capability-gated quiz (shuffled, no early reveal), and a verifiable stop condition — every checklist item demonstrated, with a bounded defer/abandon escape hatch mirroring the open-todos rule. Ships to the public mirror like every canonical skill — Trellis publishes identical features to both private and public; the eleventh canonical skill.

### Changed

- **`scripts/onboard-project.sh`** — seeds the `orchestrate` skill symlink into both `.claude/skills/` and `.agents/skills/`, following the exact pattern used for the existing canonical skills. The two `untrack_if_tracked` lists and the skill-summary comments are updated in lockstep.
- **`core-rules/inheritance.md`** — the canonical skill count is bumped from nine to ten; `orchestrate` is named alongside the existing skills with the historical count preserved.
- **`scripts/onboard-project.sh`** — seeds the `debrief` skill into both `.claude/skills/` and `.agents/skills/`, and **fixes a pre-existing seed gap**: `execute` and `brainstorming` were carried in the `untrack_if_tracked` lists but never seeded on either surface, so every freshly-onboarded project silently missed them. The version sentinel and skill-census comments are bumped to the 11-skill set in lockstep. (Per the design decision, the seed-gap fix is folded into the `debrief` change and called out here so the bundle is explicit.)
- **`core-rules/templates/project.gitignore.fragment`** — adds the `debrief` symlink entries and bumps the `10-skill set` → `11-skill set` sentinel so it matches the onboard matcher (a stale sentinel would have made the fragment append on every re-onboard).
- **`README.md` / `core-rules/inheritance.md`** — skill census bumped to eleven (private and public ship the same set); `debrief` named in the inline lists, the skills table, and the architecture-tree comment.

## [v1.0.0-rc] — 2026-06-03

**The process-enforcement program — Trellis's first release candidate. The system could already detect drift (the audit fleet), enforce at the turn (hooks), and gate the merge boundary (pre-push), but enforcement was not uniform: a rule could be wired in one harness and missing in the other, or gated at one layer and not the layer that mattered. This release is a thirteen-phase pass that makes every rule fire the same way across both harnesses (Claude Code and Codex) and all three enforcement layers (skills, hooks, gates), then rolls the result out to all seven registered projects and verifies it with a two-tier health check.** The matrix is feature-complete and fleet-deployed; 1.0.0 follows after a few weeks of audit-fleet soak.

### Added

- **`reread-guard` — PreToolUse hook, both harnesses.** Blocks an edit to any file the agent has not read in the current session, the failure mode where an edit lands on stale lines because the file changed underneath the agent or it is working from a two-turn-old mental model. Shipped with `track-read` (records reads) and `stamp-turn` (the per-turn clock the guard reads); the trio lands atomically so a project can never end up half-wired.
- **`execute` — the canonical builder skill.** The load-bearing build step that turns an approved plan into commits without stepping outside the process, emitting the machine-readable `dod-receipt` marker the Stop hooks check. Resolves identically in Claude Code (`.claude/skills/`) and Codex (`.agents/skills/`).
- **Cross-harness pre-push merge gate.** One canonical gate that runs the same `process-gate` check regardless of how a project wires its hooks (husky for Node projects, native `.githooks/` for the rest), replacing per-project wiring that had drifted into three different behaviors. `scripts/sync-merge-gate.sh` re-points each project at the canonical gate safely, skipping any project that carries a custom pre-push it does not recognize rather than overwriting it.
- **Brownfield settings reconciliation.** `scripts/sync-hooks.sh` now wires the canonical `.hooks` block into an existing `settings.json` via `scripts/lib/settings-hooks-merge.sh`, a preserving merge that applies the canonical wiring and re-appends any project-specific hook entry the canonical set does not carry (verified on the monorepo project, whose hand-tuned module-boundary hook survives). The hook-resolution logic is shared with `scripts/lib/prepush-target.sh`.
- **`propose-rules` Stop hook, default-on.** Scans a finished edit-heavy turn for correction signals and proposes a single `gotchas.md` candidate; never blocks.
- **Two-tier doctor preconditions.** `scripts/doctor.sh` Tier 0 now gates on the canonical control plane itself (on main, clean, in sync with origin, doc-path conformance, VERSION-matches-CHANGELOG, receipt-grammar present) before Tier 1 walks every project's inheritance. Green across both tiers is the fleet-wide proof the matrix is intact.

### Fixed

- **`hc_prepush_wired_runall` honors `core.hooksPath`** (PR #97). The check probed only `.husky/pre-push` and `.git/hooks/pre-push`, so native-git-hooks projects (`core.hooksPath=.githooks`) were mis-reported as having no merge gate despite a correctly-wired one. It now resolves the hook git actually runs, keyed on `core.hooksPath`, with a red-green `doctor.bats` case.
- **Reviewer `claude -p` hardened** (DL-SEC-01). The code-review subagent no longer runs with `--dangerously-skip-permissions`; the diff review runs under normal permissions.

## [v0.9.0] — 2026-06-02

**Disk janitor — a single unscoped `turbo.json` `outputs[]` glob (`.next/**` with no `!.next/cache/**` negation) caused turbo to re-archive the entire `.next` tree on every run, accumulating 148 GB over two days on one fleet machine before the disk filled; this release adds a report-first host CLI that scans the fleet for reclaimable build caches, stale worktrees, and package stores, a daily launchd report agent, and an always-run doctor tripwire for the recurring misconfiguration — nothing ever auto-deletes.** ADR: `docs/adr/2026-06-02-disk-janitor.md`.

### Added

- **`scripts/disk-janitor.sh` + `scripts/lib/disk-janitor-lib.sh` — the `trellis disk-janitor` host CLI.** A host operation, not a scheduled-task audit: the audit sandbox cannot measure the real host filesystem, so disk reclamation lives on the host. Scans the active fleet (`registry.md` minus `blacklist.md` minus `disk_janitor.skip_projects`) across three scopes — build caches (`.turbo/cache`, `.next/cache`, `.next/dev`), stale `git worktree` checkouts, and package stores. `--report` (default) prints a human report and writes `audits/YYYY-MM-DD-disk-janitor.md` with a tripwire (free space vs floor, largest cache vs ceiling) and a recurrence pre-pass flagging unscoped-`turbo.json` landmines; `--dry-run` prints the exact deletion plan (per-row human bytes + why-safe, worktrees with their gate verdict) and mutates nothing; `--apply` confirms **per category** (mandatory `y/N` unless `--yes`) before deleting. Flags: `--project <name>`, `--scopes caches,worktrees,stores`, `--yes`, `--help`. **Never auto-deletes** — every deletion path requires a `--dry-run` preview into a confirmed `--apply`. Cache prune refuses any path not resolving under `PROJECTS_ROOT` and ending in a known cache basename; a build is guarded by a running-process check so an active `.next`/`.turbo` is never reaped. A worktree is reaped only when all four gates hold: non-main, older than `worktree_stale_days`, working tree clean (untracked included), and verified-merged. Merge detection avoids `git branch --merged` (blind to the fleet's squash-merge history) — it checks `gh pr list --head <branch> --state merged` then a `[gone]` remote-tracking signal after `git fetch --prune`, and reports an **unverified** branch as a candidate that is never reaped (fail-safe over fail-blind). Bash 3.2, shellcheck-clean; the deletion functions carry explicit guards reviewed line-by-line. `scripts/trellis` dispatches `disk-janitor` alongside `doctor`/`worktree`.
- **Launchd report agent + installer.** `core-rules/templates/org.trellis.disk-janitor.plist` (label `org.trellis.disk-janitor`) runs `trellis disk-janitor --report` daily off-peak via `StartCalendarInterval`, `RunAtLoad` false, logging under the user home. **Report-only — the agent never runs `--apply`.** `scripts/install-disk-janitor-launchd.sh` renders the template with the real `TRELLIS_ROOT`/home substituted, installs into `~/Library/LaunchAgents/`, reloads idempotently, and supports `--uninstall`. Turns the silent-accumulation failure mode into a daily `audits/` artifact so the next runaway cache surfaces days before a full disk.
- **`scripts/lib/health-checks.sh` `hc_turbo_outputs` — report-only doctor guard.** New Tier-1 per-project check wired into `scripts/doctor.sh`: for a project whose `turbo.json` carries the unscoped-`outputs` glob, returns `HC_WARN` and prints the canonical one-line fix (`!.next/cache/**` + `!.next/dev/**` negations); no turbo.json or already-scoped → `HC_OK`. **Report-only — deliberately gets no `doctor --fix` action**: `turbo.json` is a user-owned project file and doctor never auto-edits user-owned files (the same boundary that keeps `--fix` from rewriting a project's `CLAUDE.md` `@`-import). The fix-hint string has one source of truth in the disk-janitor library so the doctor message and the CLI's recurrence pre-pass cannot drift. Minimal additive edit to the 962-line `doctor.sh`; doctor's existing checks and `--fix` machinery are untouched.
- **`disk_janitor` config object** — optional block in `scripts/lib/trellis.config.schema.json` (not in `required[]`, so absence still validates) with an example in `core-rules/templates/trellis.config.json.example`. Keys + defaults: `enabled` (true), `cache_ttl_days` (14), `worktree_stale_days` (30), `free_space_floor_gb` (30), `cache_ceiling_gb` (20), `skip_projects` (`[]`). A clone with no `disk_janitor` block runs on the defaults.
- **Fail-closed `core-rules/` sync-coverage pre-flight** — `scripts/sync-to-template.sh` now aborts before staging if any `core-rules/<name>/` subdir is neither published (listed in `SYNC_PATHS`) nor explicitly kept private (listed in the new `CORE_RULES_NO_SYNC` register). SYNC_PATHS is a positive allowlist with no completeness check, so a newly-added subdir could be silently dropped from the public template — the exact failure that bit PR #78 (`core-rules/githooks/` missing, mirror lacked the new git hook). The check runs in every mode including dry-run, names each unclassified subdir with an actionable message, and is covered by `scripts/tests/sync-coverage.bats`. Logic lives in the pure, sourceable `scripts/lib/sync-coverage.sh`.

## [v0.8.0] — 2026-06-02

**Worktree inheritance seeding — `git worktree add` silently loses all Trellis inheritance (parent rules, 7 skills, 5 commands, presets, `.agents` mirror) because gitignored symlinks are never recreated in a new worktree; this release adds a four-trigger seeder that mirrors the main checkout's inheritance symlinks into every linked worktree, ensuring no project ever fails silently.** ADR: `docs/adr/2026-06-02-worktree-inheritance.md`.

### Added

- **`scripts/seed-inheritance-symlinks.sh`** — idempotent core seeder. Enumerates the inheritance symlinks already present in the project's main checkout (the symlinks `onboard-project.sh` created) and recreates each at the same relative path with the same target in the target worktree. Mirrors rather than re-derives the list, so it owns no symlink inventory and cannot drift from onboard; new skills, presets, and `.agents` entries are covered automatically with no seeder change. Interface: `[--target <dir>] [--root <dir>] [--quiet] [--verify-only]`; exit `0` all present/created, `1` missing (verify-only) or hard error; never aborts its caller for a single bad symlink. Root resolved from the main checkout's `.claude/rules/trellis.md` symlink target — machine-local, teammate-safe on every clone.
- **`core-rules/githooks/post-checkout`** — eager post-checkout hook (thin, harness-agnostic). Fires on `git worktree add` (and branch switches, where seeding is idempotent + cheap): detects a linked worktree via `git rev-parse --git-common-dir` vs `--git-dir`; seeds only in a linked worktree; always `exit 0` so seeding failure never aborts the worktree creation. Installed only on projects whose `core.hooksPath` points at a **tracked** directory — native-`.githooks` projects (the Unity project, the polyglot monorepo) and plain-git. **Not installed on husky projects**: husky v9 sets `core.hooksPath=.husky/_` and `.husky/_/.gitignore` is `*` (husky-generated), so `.husky/_` never materializes in a linked worktree — any hook placed there is dead (verified live on the monorepo project). `onboard-project.sh` gains one additive step: installs the hook for native-hooks projects; the symlink phase is untouched.
- **`scripts/worktree.sh` + `trellis worktree` subcommand** — the universal eager front door, stack-independent. `trellis worktree add <path> [git-args...]` runs `git worktree add` then calls the seeder on the new path; `trellis worktree sync [<path>]` re-seeds an existing worktree (default `$PWD`). Works on every project, including husky projects where the eager git hook is dead. Discoverable via `trellis help`.
- **`scripts/lib/health-checks.sh` `hc_worktree_inheritance`** — new Tier-1 doctor check. Enumerates `git worktree list` for the current repo; for each linked worktree runs the seeder in `--verify-only` mode and reports any missing core inheritance symlinks. `doctor --fix` (gated by the existing Tier-0 canonical-on-main guard) runs the seeder on each offending worktree.
- **SessionStart worktree safety-net** — when `session-context.sh` detects it is running inside a linked worktree with missing inheritance symlinks: (1) runs the seeder (repairs for the *next* session — skills are enumerated at process init before SessionStart hook filesystem changes land, so the current session cannot be healed, verified); (2) emits a loud `additionalContext` warning naming the gap and instructing the operator to restart. Converts the silent-drop failure mode into a visible, self-repairing event for any worktree born without the eager hook (e.g. a husky project on raw `git worktree add`, or a pre-ship clone).

### Changed

- **`core-rules/hooks/session-context.sh`** (+ codex mirror `core-rules/codex/hooks/session-context.sh`) — gained the worktree detect/seed call: at session start, checks whether cwd is a linked worktree and if so runs `seed-inheritance-symlinks.sh --verify-only`; on failure, runs the seeder and emits the loud restart warning. Guard is a no-op outside of linked worktrees and in fully-seeded worktrees.
- **`scripts/onboard-project.sh`** — one additive step: after the symlink phase (untouched), installs `core-rules/githooks/post-checkout` into the project's hook home when the hook home is a tracked directory (native-hooks projects only); husky and plain-git detection logic selects the correct install path or skips as described above.

## [v0.7.2] — 2026-05-31

**Settings-wiring doctor check tolerates project extensions.** `trellis doctor`'s per-project settings check no longer false-positives on projects that legitimately extend their `.claude/settings.json`.

### Changed

- **`scripts/lib/health-checks.sh` `hc_settings_wiring`** — was an exact `.hooks` block match, which flagged any project that added its own wiring (e.g. the monorepo project's project-specific `check-module-boundary.sh` PreToolUse hook, or a bumped `stop-verify` timeout) as drift. Now uses **superset semantics**: each settings file is flattened to `(event, matcher, command)` wirings and the check warns only when a **canonical** wiring is *absent* from the project — extra project hooks and differing timeouts are allowed. Missing wirings are named in the message. Backward-compatible: projects that exactly match the template still pass.

## [v0.7.1] — 2026-05-31

**Package-manager-agnostic hooks + tooling-baseline doctor check.** Hooks that run project scripts no longer assume a package manager, and `trellis doctor` now guards the non-login-shell toolchain regression that bit the fleet twice. Motivated by the 2026-05-31 incident: git hooks run in a non-login shell, resolved Homebrew Node 26 (no pnpm) instead of the nvm Node 24, silently breaking enforcement (see `gotchas.md` 2026-05-31).

### Added

- **`trellis.config.json.package_manager`** (new, optional; schema in `scripts/lib/trellis.config.schema.json`). Resolution: project-local `<project>/.trellis.config.json.package_manager` → fleet `trellis.config.json.package_manager` → `"auto"`. `"auto"` (the default when the key is **unset**) is byte-identical to the previous lockfile detection (`pnpm-lock.yaml`→pnpm, `bun.lock(b)`→bun, `yarn.lock`→yarn, `package-lock.json`→npm), so this key is **purely additive** — no behavior change for any existing consumer, npm projects included. The npm fallback is preserved.
- **`core-rules/hooks/lib/pm.sh`** — shared resolver (`trellis_resolve_pm`, `trellis_pm_available`), auto-propagated to projects via `sync-hooks.sh`. Codex mirror at `core-rules/codex/hooks/lib/pm.sh`. Mirrored (by deliberate anti-coupling) in process-gate `common.sh` (`pg_resolve_pm`) and inlined in `husky/pre-push` (git-level hooks cannot reliably source the synced lib).
- **`scripts/doctor.sh` `== Tooling baseline ==` section** — flags any tool present interactively but missing in a non-login shell (the exact incident signature) and any registered project whose `.nvmrc` major diverges from the running Node. WARN-only — dev-env hygiene, never gates inheritance. New check `hc_tooling_noninteractive_path` in `health-checks.sh`.
- **`engineering-process.md` §13.4 "Local toolchain baseline"** — codifies the machine-level baseline that is otherwise untracked (Node 24 via nvm, the `~/.nvm/default-node` symlink + `~/.zshenv` PATH prepend for non-login shells, standalone pnpm, brew Node kept-but-shadowed as a `summarize` dep, `.nvmrc`-hint vs loose `engines.node`-floor split) + the `gotchas.md` 2026-05-31 root-cause entry.

### Changed

- **`core-rules/hooks/stop-verify.sh`** (+ codex mirror) — the test step's hard-coded `npm test --silent` is replaced by the resolved package manager (`<pm> run test`); a configured-but-absent manager makes the step **skip** rather than hard-fail. This was the one site that ran `npm` regardless of a project's actual manager — wrong on the all-pnpm fleet.
- **`core-rules/husky/pre-push`** — package-manager resolution made config-aware (inlined resolver mirror); `run_script` simplified to `"$PM" run`; added a `command -v "$PM"` guard so a missing manager skips typecheck/test instead of blocking the push.
- **`core-rules/skills/process-gate/scripts/check-tests.sh`** — inline lockfile detection replaced by `pg_resolve_pm` (now config-aware). Invocation form unchanged.

## [v0.7.0] — 2026-05-30

**`trellis doctor`** — a deterministic, on-demand inheritance health-check + repair command that unifies the existing check and fix engines behind one front-end and runs (read-only) after every update. Motivated by two 2026-05-30 drift incidents: a project (`the multi-frontend app`) silently running with zero parent rules (no rules symlink, dead cross-machine `@`-import), and the canonical checkout left on a feature branch silently feeding *every* project stale rules. ADR: `docs/adr/2026-05-30-trellis-doctor.md`.

### Added

- **`scripts/lib/health-checks.sh`** — shared deterministic check library (single source of truth for "what healthy looks like"). Pure functions taking explicit path args (no cwd assumptions); Tier-0 functions probe the canonical clone via `git -C "$TRELLIS_ROOT"` resolved from config, never the caller's cwd. Status codes `HC_OK/HC_ERROR/HC_WARN/HC_INFO`.
- **`scripts/doctor.sh`** — the engine. Read-only by default: Tier-0 global preconditions (canonical on `main` + clean — ahead-of-origin is normal, behind is at most INFO; conformance-check passes; VERSION/CHANGELOG coherent) and Tier-1 per active project (rules symlink resolves to canonical, `@`-import resolves + matches, skills/commands/harness-artifact symlinks, hook + settings drift, version-pin lag). Per-project `✓/⚠/✗` table + deduplicated suggested actions; exit `0` healthy, `1` on ERROR, `2` on bad args. `--project <name>` scopes to one project.
- **`scripts/doctor.sh --fix [--dry-run] [--fix-hooks]`** — repairs by delegating to the idempotent never-clobber treatments (`onboard-project.sh` + a bounded `rm` of known-bad trellis-managed symlinks). `--dry-run` prints the per-project repair plan and mutates nothing. Hook re-sync is gated behind `--fix-hooks` (it changes enforcement behavior). Dead `@`-imports, `settings.json` drift, and Tier-0 issues are reported as manual-only — never auto-editing a user-owned file or the canonical clone.
- **`docs/UPGRADING.md`** — agent-followable upgrade runbook. Leads with the Tier-0 canonical-on-`main` precondition and encodes the two incident lessons (verify canonical-is-on-main before trusting inheritance; resolve symlink targets rather than assuming).
- **`core-rules/commands/doctor.md`** — `/doctor` slash-command (read-only by default; repair only when asked).
- **`scripts/trellis`** — thin dispatcher (`trellis doctor | onboard | upgrade | sync`) so "trellis doctor" reads naturally.

### Changed

- **`scripts/upgrade.sh`** — after a successful `--opt-in` pin adoption, auto-runs `doctor` read-only and prints the exact `--fix` command on drift. Check-only (never mutates projects), exit-neutral for the adoption itself, degrades gracefully if `doctor.sh` is absent (`TRELLIS_SKIP_DOCTOR=1` escape hatch for CI).
- **`engineering-process.md`** — new §14.6 "Updating Trellis" (the canonical upgrade sequence + `doctor` as the verification gate), distinct from §14.5's version-pin machinery. Following §14.x subsections renumbered; live cross-references updated.
- **`scheduled-tasks/cross-project-process-audit/prompt.md`** — runs `scripts/doctor.sh` first for the deterministic inheritance/symlink/hook checks, focusing the audit's LLM judgment on what a script cannot mechanically check.
- **`scripts/conformance-check.sh`** — `SPEC_DOCS` extended to validate the new docs' inline path references.

## [v0.6.5] — 2026-05-29

Opus 4.8 prompting best-practices incorporation. Anthropic's consolidated [Prompting best practices](https://platform.claude.com/docs/en/build-with-claude/prompt-engineering/claude-prompting-best-practices) guide (Opus 4.8 release) was gap-analyzed against Trellis; the guide largely *validates* the existing regime, so the change set is small and targeted. ADR: `docs/adr/2026-05-29-opus-4.8-prompting-best-practices.md`. **Version note:** `feat/antigravity-third-harness` merged first and claimed `v0.6.0`; per that overlap's documented carve-out the later release re-versions, so this Opus 4.8 work ships as `v0.6.5`.

### Added

- **`docs/opus-4.8-steering.md`** — Opus 4.8 steering reference: the deltas between Anthropic's guide and Trellis, plus a reusable prompt-snippet library (overengineering, investigate-before-answering, parallel tool calls, default-to-action, hard-code-to-tests, code-review coverage, short frontend snippet, model identity), each mapped to the Trellis surface that already implements it. Verbose snippets live here rather than in the always-injected parent `CLAUDE.md`.
- **`docs/adr/2026-05-29-opus-4.8-prompting-best-practices.md`** — records what was incorporated, what was deliberately skipped (API-only mechanics, forced `alwaysThinkingEnabled`, the deprecated long pre-4.8 frontend snippet), and the restraint rationale on parent-rule bloat.

### Changed

- **`core-rules/templates/claude-settings.json` — `"effortLevel": "xhigh"`.** The guide's highest-value 4.8 lever. Verified against the Claude Code [model-config docs](https://code.claude.com/docs/en/model-config): `effortLevel` is a real settings field (`low|medium|high|xhigh`; `max` and `ultracode` are session-only and rejected there). Opus 4.8's Claude Code default is `high`; `xhigh` is recommended for coding/agentic work and degrades to `high` on models without it (Sonnet 4.6, Opus 4.6), so the template is fleet-safe. Reaches a project on its next scaffold or settings re-sync; existing projects are unaffected until then.
- **`core-rules/CLAUDE.md` — three surgical rule deltas.** (a) Code quality: no speculative defensive code — validate only at system boundaries, trust internal callers and framework guarantees. (b) Debugging: never claim anything about code you haven't opened; read a referenced file before answering, not after. (c) Context management: noted that Opus 4.8 *under*-dispatches subagents and tools by default (the reverse of 4.6's over-spawning), so the existing dispatch triggers must be honored even when inlining feels easier, and independent tool calls batched in one message. Each delta changes behavior beyond text already present; everything else the guide recommends as a parent-rule line was already in place.
- **`core-rules/autonomy.md` — "Opus 4.8 alignment" section.** Documents that the L1–L5 slider is the guide's `<default_to_action>` ↔ `<do_not_act_before_instructions>` spectrum expressed as a setting, and that the bright-line guardrails implement its balancing-autonomy-and-safety advice (confirm before destructive / shared / external actions; never `--no-verify` as a shortcut).
- **`engineering-process.md`** — §8.6 testing bar gains a general-solutions / don't-hard-code-to-tests rule; §14.3 gains "write rules for the current model" (4.8 literalism → explicit scope, positive > negative examples, sparing `CRITICAL:`/`MUST`); §5.2 gains a code-review coverage-not-filtering note; References lists the steering doc.
- **`core-rules/hooks/code-review-subagent.sh` — reviewer-prompt guidance in the header contract.** The hook is the filter (`severity == "critical"` blocks, the rest advisory); the project-local reviewer should be prompted for coverage, not filtering — report every finding with severity and an optional confidence. Comment-only; the hook's behavior is unchanged (it remains an unwired skeleton).
- **`scripts/sync-to-template.sh` — public-mirror parity.** SYNC_PATHS extended so the public template reaches full 0.6.0 parity, publishing formerly instance-only artifacts: `core-rules/autonomy.md`, `core-rules/presets/`, `recon.md`, `docs/opus-4.8-steering.md`, and the autonomy design spec. The `2026-05-08` meta-audit stays private (it maps per-project security gaps); its lone example citation in `references/secrets.md` was genericized so no synced spec doc dangles on it.

## [v0.6.0] — 2026-05-20

Add AntiGravity (Google's `agy` CLI / standalone Antigravity 2.0 desktop app)
as Trellis's third first-class harness. Shares the existing `AGENTS.md` +
`.agents/{rules,skills,primers}/` inheritance surface with Codex (rules and
skills are byte-identical between the two engines); adds AntiGravity-specific
`.agents/workflows/*.md` slash-command symlinks. **AntiGravity native hook
integration is deferred** — public docs as of 2026-05-20 do not describe a
workspace hook envelope and the standalone desktop app's Customizations panel
does not expose hooks UI; Tier-1 and Tier-2 enforcement on AntiGravity
sessions relies on parent rules + skills + Tier-3 git hooks until the API
ships.

### Added

- **`antigravity` admitted to the `harnesses` enum** in
  `scripts/lib/trellis.config.schema.json`. `scripts/lib/config-load.sh`'s
  jq-fallback error message updated to list all three canonical values.
- **Three-gate onboarding shape in `scripts/onboard-project.sh`.** The
  former Codex-only `if pg_has_harness codex` block is refactored into
  (a) shared `.agents/` surface gated on `codex || antigravity`,
  (b) Codex-only `.codex/` + `.agents/commands/` block,
  (c) AntiGravity-only `.agents/workflows/{primer,primer-refresh,primer-check,explore}.md`
  symlink block. Untrack-legacy and Next-echo blocks updated to match.
- **Rollout scripts honor the shared-surface gate.**
  `scripts/rollout-process-gate-skill.sh`,
  `scripts/rollout-feature-skills.sh`, and `scripts/rollout-presets.sh` all
  change their inner Codex gate to `codex || antigravity` for `.agents/`
  artifacts. Codex-only assets (hook envelope, `commands/` slash commands)
  remain Codex-gated.
- **Branch-name regex extension.**
  `core-rules/skills/process-gate/scripts/check-pr.sh` adds `antigravity` to
  the allowed branch-name prefix regex; the doc at
  `core-rules/skills/process-gate/references/pr-hygiene.md` is updated to
  match, in one commit (cross-file consistency risk).
- **Gitignore fragment carries four new workflow symlinks.**
  `core-rules/templates/project.gitignore.fragment` adds
  `.agents/workflows/{primer,primer-refresh,primer-check,explore}.md`. The
  sentinel header bumps to include `antigravity workflows`; the
  `current_sentinel` literal in `scripts/onboard-project.sh` updates in
  lockstep so re-onboarding is idempotent.
- **Example config and template heredoc updated.**
  `core-rules/templates/trellis.config.json.example` shows
  `["claude", "codex", "antigravity"]`. `scripts/sync-to-template.sh`'s
  embedded comment mentions AntiGravity alongside Codex.
- **Documentation sweep.** `README.md` Codex/AntiGravity setup section + harness bullets + requirements;
  `AGENT_ONBOARD_PROJECT.md` Step 2 + Step 3 + Step 7 verification block; `engineering-process.md` §3,
  §3.2, §5.5 (now tri-harness matrix), §10.3 first-commit checklist;
  `core-rules/inheritance.md` Multi-harness section (now covers three
  harnesses) plus new "Known gap: AntiGravity native hooks deferred"
  subsection.
- **ADR.** `docs/adr/2026-05-20-antigravity-third-harness.md` records the
  decision to admit AntiGravity now and defer hooks, modeled on the
  2026-05-04 Codex parity ADR.
- `core-rules/VERSION` 0.5.0 → 0.6.0 (minor bump — new canonical surface).

### Known gap

- **AntiGravity native hooks not implemented.** Public docs as of 2026-05-20
  do not describe a workspace hook envelope, and the standalone Antigravity
  2.0 desktop app does not expose hooks UI. Tier-1 and Tier-2 enforcement
  on AntiGravity sessions is not available; rules + skills + Tier-3 git
  hooks remain in effect. Gap surfaced in `core-rules/inheritance.md`
  "Known gap" subsection, this CHANGELOG entry, the `onboard-project.sh`
  final-echo block when antigravity is enabled, and the new ADR. Re-evaluate
  when Google publishes a workspace hook API.

## [v0.5.0] — 2026-05-20

MEDIUM-severity remediation pass against `audits/2026-05-08-se-core-meta-audit.md`. Eleven items triaged; six required code or doc changes, three verified already closed, two CI workflows brought back to green. New parked rule lifted from the n=2 `gotchas-rollup` clusters.

### Added

- **`core-rules/deferred.md` — "Code-asset pairing rule" entry (n=2).** From `audits/2026-05-01-gotchas-rollup.md`: the RAG service shipped a TS rename in `apps/api-gateway/src/lib/openapi.ts` without regenerating the checked-in `docs/api/02-openapi.yaml`; the Unity project authored MonoBehaviours in `Assets/Scripts/` without wiring them into `Assets/Scenes/SampleScene.unity`. Both failed only at runtime / integrity-test time; static checks (typecheck, build, lint) were blind to the drift. Parked as an n=2 candidate with graduation criterion "a third project independently reports a bug whose root cause is a code change landing without its paired non-code artifact" — phrasing of the eventual lift (narrow "regenerate generated artifacts" vs. broader "code-asset pairing" invariant with per-project hooks) deferred to the n=3 instance.
- **Bats coverage for the MEDIUM hook + process-gate fixes.** New `core-rules/hooks/tests/session-context.bats` (11 cases — gotchas regex against heading / status-field / bold-tag positives, free-text negatives, Codex parity, 5K-log injection size sanity). New `core-rules/skills/process-gate/tests/` directory with `check-pr-subject.bats` (8 cases including `codex:` and audit-closure for `!` / empty-scope), `check-bypass.bats` (6 cases for active-bypass config detection), `check-secrets.bats` (5 cases for the locator-rewrite). Both suites run from `bats core-rules/hooks/tests/` (45/45 pass) and `bats core-rules/skills/process-gate/tests/` (19/19 pass).

### Changed

- **Collapsed three sources of truth for the canonical hook manifest into two by-design sources.** Audit §2.3 flagged that `scheduled-tasks/parent-hook-drift/prompt.md` inlined the full hook+event+matcher table while `engineering-process.md` §5.2 carried a parallel narrative table and `core-rules/templates/claude-settings.json` was the actual deployment. Three edits to add a hook. Now: `core-rules/hooks/README.md` is the authoritative inventory (names + tiers + origin), and `core-rules/templates/claude-settings.json` is the authoritative event/matcher wiring. `parent-hook-drift/prompt.md` no longer duplicates the manifest — it enumerates canonical scripts from `core-rules/hooks/*.sh` at audit-runtime and iterates the template's `hooks` block for the registration check (with a new finding shape for "canonical manifest disagreement between disk and template" when those drift). `engineering-process.md` §5.2 keeps its narrative "Responsibility" column but gains a preamble citing README.md + template as canonical, marking the table as non-authoritative narrative. Adding a hook is now two edits (README.md + settings.json template) plus an optional narrative row; the audit prompt requires no change.
- **`core-rules/hooks/session-context.sh` and `post-compact-context.sh` — context-log read windows reconciled with documented rationale (audit §2.1).** Session-start budget raised from `head -c 800` to `head -c 1200` (cap is the hook's own 2000-char `additionalContext` ceiling; 1200 leaves room for the branch + commits + gotchas sections that share the budget). Post-compact rehydration budget raised from `head -c 4000` to `head -c 8000` (no overall cap there; `save-context-log.sh` regularly emits 6–10K of branch + open-todos + transcript snippets, so 4K was undersized). Inline comments at each `head -c <N>` document the rationale + cross-reference the other hook's value. Codex parity copies updated.

### Fixed

- **Gotchas "unresolved" detector no longer false-positives on free-text (audit §2.1).** `session-context.sh:73` was `grep -inE 'unresolved'` — case-insensitive substring match anywhere on a line, so prose like "this issue is now resolved (was unresolved on …)" tripped the detector. New regex anchors to line-start and matches ATX headings (`## Unresolved`, `### Unresolved gotchas`), bold status tags (`**unresolved**`), or status fields (`Status: unresolved`). Codex parity copy patched. Bats fixtures in `session-context.bats` cover the three positive shapes and the free-text negative.
- **`check-pr.sh` commit-subject regex now allows the `codex` type (audit §2.2).** Branch-name regex on line 24 already accepted `codex/<slug>`; the subject regex on line 35 did not. A commit `codex: foo` would fail the gate even though `codex/foo` was a valid branch. One-line fix adds `codex` to the leading alternation. Audit's original concerns about `!` breaking-change marker and empty scope were verified CLOSED by the new bats fixture (`feat!: bang` passes, `fix(api)!: scoped bang` passes, `feat(): empty` fails).
- **`check-bypass.sh` now detects active `core.hooksPath` / `commit.gpgsign` bypasses (audit §2.2).** New §3a: `git config --get core.hooksPath` returning `/dev/null` / `/dev/zero` / empty-after-set fires a fail-level finding "core.hooksPath: actively set to disable hooks". New §3b: `git config --get commit.gpgsign` returning `false` fires a warn-level finding "commit.gpgsign: actively disabled via persistent config" (warn, not fail — many projects legitimately disable signing). One-shot bypasses (`git -c commit.gpgsign=false commit`, `git commit --no-gpg-sign`) leave no trace post-hoc and are documented as undetectable in an inline comment block — only branch-protection or pre-commit trapping can catch them.
- **`check-secrets.sh` collapsed the per-pattern-hit O(N×M) diff re-walk (audit §2.2).** The locator that resolved each pattern hit to `file:line` re-ran `git diff --no-color --unified=0 "$RANGE"` per hit, walking the full diff once per match. Now a single awk pass builds a `<file>\t<lineno>\t<content>` lookup table in a `mktemp` temp file; per-hit resolution becomes a single `awk -F'\t' -v h="$hit" 'index($3, h) {print $1":"$2; exit}'` against the small temp file. Bash 3.2-portable (no `declare -A`, no `mapfile`). Trap on EXIT preserves the script's exit code. Wall-clock benchmark on a 1K-line diff with 49 distinct secrets: ~290ms vs ~455ms before (~37% faster); on the audit-named 5K/1-secret case the table-build overhead slightly dominates the savings (~135ms vs ~118ms) — the improvement only manifests when hit count grows, which is the audit's scaling concern. Pre-existing bash-3.2 empty-array bug in `is_allowed` (which crashed the script under `set -u` when the allowlist file was absent and any finding had a non-empty `file`) fixed inline.
- **Shellcheck CI gate green again.** Three warnings on `main` blocking the workflow: `scripts/rollout-presets.sh:162` (SC2155 declare-and-assign), `scripts/rollout-presets.sh:225` (SC2010 ls-pipe-grep), `scripts/onboard-project.sh:229` (SC2034 unused `harness_dir` in `seed_presets()`). Fixed in place; `shellcheck --severity=warning` over the workflow's full `find` invocation now exits 0.
- **Conformance CI gate green again.** Five missing-reference findings on `main`: `engineering-process.md:526` brace `web-{perf,a11y,seo,agent-readiness}.md` and `monorepo-polyglot.md:205` brace `core-rules/husky/{commit-msg,pre-push}` rewritten as individual inline-code paths (all eight target files exist); `monorepo-polyglot.md:246` references to `docs/adr/0001-slice-1-bundle.md` / `docs/adr/0002-slice-2-bundle.md` and `:288` reference to `docs/engineering/repo-structure.md` were prose pointers to the polyglot monorepo-external ADRs / docs not present in Trellis canonical — inline-code markers stripped to remove the false signal to the conformance checker while preserving the prose. Final scan: `clean (19 spec docs, 154 refs scanned)`.

### Verified

Three MEDIUM items were checked against current code and confirmed already closed by earlier remediation cycles. Documented for the audit ledger; no code changes required.

- **Duplicated repo-root helpers (audit §2.1).** P3.5 (v0.1.0) extracted `_se_repo_root` into `core-rules/hooks/lib/deps.sh:50-61` and re-sourced it from `session-context.sh`, `save-context-log.sh`, `post-compact-context.sh` on both harnesses. Grep confirms no inlined `__se_repo_root` definitions remain — every hook reads through the shared lib.
- **Process-gate PR-size lockfile handling (audit §2.2).** `check-pr.sh:56-66` already iterates the diff file list, calls `pg_is_lockfile` (defined in `scripts/lib/common.sh`) per file, and subtracts the lockfile add/del lines from the countable total. Documented as a §1.2 win in the original audit; verified still in force.
- **Remediation-report filename convention (audit §2.3).** P3.8 (v0.1.0) documented the 4-class taxonomy in `scheduled-tasks/README.md:152-166`. Convention: `YYYY-MM-DD-<source-audit>-remediation.md`. `audits/2026-04-27-cross-project-process-audit-remediation.md` follows the convention; `audits/2026-04-27-three-audits-remediation.md` is grandfathered as a multi-source rollup. The `-remediation.md` suffix is load-bearing for `audit-report-rollup` parsing.
- **`core-rules/hooks/README.md` — `inject-primer-index.sh` added to the Tier 1 table.** The v0.3.1 backfill (PR #66) added the hook on disk and wired it into `core-rules/templates/claude-settings.json` and the inline manifest of `scheduled-tasks/parent-hook-drift/prompt.md`, but missed updating the Tier 1 table in `core-rules/hooks/README.md`. This is exactly the kind of canonical-manifest disagreement the v0.5.0 source-of-truth consolidation surfaces — caught and closed in the same release. Tier 1 table now lists all six Tier-1 hooks including `inject-primer-index.sh`.

## [v0.4.5] — 2026-05-20

Autonomy slider — L1–L5 responsibility-slider that controls *who answers* Trellis's interactive gates (user vs. agent) at each gate-hit. Default L3 = current behavior; all gates and quality controls remain mandatory at every level. Independent feature scope from v0.4.0 (rule calibration / audit sweep) — slotted as a minor bump.

### Added

- **Autonomy slider (L1–L5, default L3).** Five-level responsibility slider that controls who answers Trellis's interactive gates — user (lower) or agent (higher). All gates and quality controls fire at every level; the level only changes *who decides*. L1 Pedagogical (ask + explain), L2 Cautious (ask with recommendation), L3 Standard (current behavior), L4 Initiative (single plan-approval, batched questions, architectural decisions still inline), L5 Autonomous (silent decision-making + decision log). Bright-line guardrails (hard hooks, destructive ops, external messages, secrets, DoD receipts, code-review subagent) remain mandatory at every level; PR creation flexes. Architectural decisions surface inline mid-turn even at L5 (reversibility cliff). Defaults to L3 ⇒ no regression for existing projects.
- **`core-rules/autonomy.md`** — canonical level matrix, guardrail list, resolution algorithm, decision-log schema. Imported by `core-rules/CLAUDE.md` via cross-reference.
- **`/autonomy N` slash command** at `core-rules/commands/autonomy.md` — validates 1–5, resolves preset ceiling, clamps with one-line warning if needed, writes `<canonical-root>/.claude/session-autonomy` (gitignored), acknowledges. Session-scoped; survives `/compact` and worktree boundaries.
- **`scripts/lib/trellis.config.schema.json`** gains `autonomy_default` (fleet, 1–5) and `autonomy` (project-local override, 1–5) fields. Both optional. Schema-validated by ajv when available, jq-fallback otherwise.
- **Preset frontmatter** — `compliance-strict.md` declares `autonomy_ceiling: 2` (audit-grade discipline requires human-in-the-loop). `experimental-loose.md` declares `autonomy_ceiling: 5, autonomy_default: 4` (throwaway work; decisions cheap to undo). `core-rules/presets/README.md` documents the new optional frontmatter fields.
- **`<canonical-root>/decisions-log.md`** — new agent-authored file at the canonical project root capturing decisions made at L4/L5. Append-only by agent during turns. Renders into end-of-turn message + PR description body (when PR is created). Separate file (NOT inside `context-log.md`) so it survives `save-context-log.sh`'s overwrite cycle on every PreCompact. Git-tracked by default; storage policy documented in `core-rules/autonomy.md`.
- **`core-rules/hooks/session-context.sh`** extended to inject `Level: L<n> (<name>)` into the session-start context block. At L4/L5, also injects the last 10 entries from `decisions-log.md`. Bats test suite at `core-rules/hooks/tests/session-context-autonomy.bats` (6 tests).
- **`core-rules/hooks/code-review-subagent.sh`** reads autonomy level + passes `decisions-log.md` content as part of the reviewer JSON payload `{diff, autonomy_level, decisions_log}`. At L4/L5 the reviewer is expected to flag implicit decisions present in the diff that are missing from the log.
- **`core-rules/skills/process-gate/SKILL.md`** — code-review subagent prompt at L4/L5 gains a decision-log-completeness clause: implicit decisions present in the diff but missing from the log are flagged as findings. Incomplete logs are no longer free.
- **`scheduled-tasks/autonomy-drift/`** — new weekly audit (Mon 11:30, ahead of preset-drift at 12:00). Flags silent L4/L5 (decisions missing on edit-heavy weeks), chronic override (config probably under-set), ceiling friction (repeated clamp events), schema issues. Read-only; remediation through config edits.
- **`scripts/show-config.sh`** — pretty-prints resolved autonomy level (after fleet + project + session + clamp), active presets with their ceilings/defaults, approved_mcps list. Discoverability without a UI; the deferred UI/TUI work is parked.
- **ADR** at `docs/adr/2026-05-20-autonomy-slider.md`; design spec at `docs/specs/2026-05-20-trellis-autonomy-design.md`; implementation plan at `docs/plans/2026-05-20-trellis-autonomy.md`.
- **`engineering-process.md` §14.8** — narrative for the autonomy slider (why it exists, layers, guardrails, decision log, audit, references).

### Changed

- **`core-rules/CLAUDE.md`** — new `## Autonomy` section cross-referencing `core-rules/autonomy.md`. No behavior change at default L3.
- **`scripts/onboard-project.sh`** — symlinks `core-rules/commands/autonomy.md` into project `.claude/commands/` and `.agents/commands/`. Sentinel bumped to `7-skill set + presets + primer/explore/autonomy commands`.
- **`scripts/rollout-presets.sh`** — `--dry-run` output now surfaces each preset's `autonomy_ceiling` / `autonomy_default` so operators see ceiling clamps at-a-glance.
- **`core-rules/templates/trellis.config.json.example`** — example carries `autonomy_default: 3` with a comment explaining the levels.
- **`core-rules/templates/project.gitignore.fragment`** — gitignores `.claude/session-autonomy` (per-developer state).
- **`core-rules/VERSION`** bumped to `0.4.5` (additive, no breaking change since default L3 preserves current behavior).

### Notes for operators rolling out v0.4.5

- After pulling v0.4.5 into a Trellis clone, run `scripts/sync-hooks.sh --apply` to propagate the extended `session-context.sh` and `code-review-subagent.sh` into registered projects. Without this, the autonomy level + decision-log injection only fires inside the canonical clone.
- Existing projects that want the `/autonomy` slash command available locally should re-run `scripts/onboard-project.sh <project>` (it now symlinks `core-rules/commands/autonomy.md` into `.claude/commands/` and `.agents/commands/`).
- Presets gained `autonomy_ceiling` / `autonomy_default` frontmatter. If your project declares `compliance-strict` or `experimental-loose`, no action needed — the rollout-presets script reads the frontmatter live.

### Implementation note (one-off)

The 20-task plan was executed via the superpowers:subagent-driven-development skill. On ~half the tasks classified as mechanical (single-line edits, pure-prose markdown), the standalone spec-compliance and code-quality reviewer subagents were skipped — the implementer's report plus controller-side bash verification (jq/grep/bats) served as the spec compliance check, and there was no separable code-quality surface beyond what spec compliance covered. Full review machinery ran on substantive code tasks (hook extensions, shell scripts, audit prompts). This was a one-off speed compromise; do not treat it as a new convention for future plans.

## [v0.4.0] — 2026-05-20

Rule calibration for the modern Claude 4.7 / Sonnet 4.6 era plus a 17-audit
sweep confirming the audit backlog is clean. Two behavioral shifts in the
parent layer (context thresholds at 500K-effective-ceiling; parallel-subagent
rule reframed around wall-clock speed and context-isolation), one residual
hook bug fixed, and explicit verification that every prior audit's
Trellis-repo-scoped finding has been resolved.

### Changed

- **Rule calibration for 500K effective context ceiling.** Nominal context is 1M for Opus 4.7 / Sonnet 4.6, but model performance degrades past ~500K — rules now anchor on the empirical limit. Threshold updates across `core-rules/CLAUDE.md`, `engineering-process.md`, `recon.md`, `core-rules/hooks.md`, `security-gate-plan.md`, `scheduled-tasks/obsolete-rules/prompt.md`, plus both Claude and Codex `truncation-check.sh` copies: re-read trigger moved from "after 10+ messages" to "when ctx use ≥40% OR after 25 messages, whichever first"; chunked-read threshold raised from `>500 LOC` to `>1500 LOC`; tool-result truncation threshold raised from `50K` to `100K`; refactor phase cap raised from `max 5 files` to `max 7 files`. Compact-trigger stays env-var configured at 500K for Claude models (no rule change required). Subagent-dispatch threshold (`>5 files`) deliberately preserved — the value is right for the new framing (see next entry).
- **Parallel-subagent rule reframed: speed + context-isolation, not context-bloat avoidance.** `core-rules/CLAUDE.md` and `engineering-process.md` §8.3 now lead with wall-clock parallelism and fresh-context-per-subagent quality, not with cost or main-context-bloat rationale. The cost frame (Anthropic's published "multi-agent costs 10-15× tokens, start single") is a public-API stance for production volume; interactive personal-project development wins on latency and per-subagent context isolation. Triggers unchanged: ≥2 independent searches/fetches/analyses, >5 files, edit-heavy turns. Removed the now-redundant "Token cost is real" follow-up sentence at `core-rules/CLAUDE.md:30` that contradicted the new framing.

### Fixed

- **`code-review-subagent.sh` doc-only skip was too broad.** The previous skip pattern `grep -vE '\.(md|mdx|rst|txt)$|^docs/'` skipped *any* file under `docs/` regardless of extension, so non-doc files like `docs/scripts/setup.sh`, `docs/examples/app.ts`, and `docs/data.json` were wrongly classified as docs and the code-review subagent never fired on them. Pattern tightened to `(^|/)[^/]+\.(md|mdx|rst|txt)$` — only the final path segment's extension decides "doc," so a doc anywhere in the tree still counts as a doc and a non-doc under `docs/` no longer slips through. Applied to both Claude (`core-rules/hooks/code-review-subagent.sh`) and Codex (`core-rules/codex/hooks/code-review-subagent.sh`) variants.

### Verified

- **17-audit sweep (2026-04-26 → 2026-05-11): all Trellis-scoped findings closed.** Direct file-level verification confirmed every critical defect from prior audits is already resolved in tree:
  - `audits/2026-05-08-se-core-meta-audit.md` — six criticals all closed: jq-missing guard via `core-rules/hooks/lib/deps.sh:19-28` (`_se_require_jq` with `TRELLIS_NO_JQ_DEGRADE=1` escape hatch); `block-destructive.sh:45` rm-rf regex tail rewritten to match through whitespace/EOL; `block-destructive.sh:71-72` DELETE-without-WHERE inverted-regex fixed (line 70 comment documents the prior broken `[^;]*$` form); `stop-verify.sh:102-118` runs the TodoWrite check before the dirty-tree skip at line 120-131 (inline comment documents the deliberate ordering); `save-context-log.sh:91-95` JSONL parser filters to `(.message.content | type) == "string"`, excluding tool-result array wrappers; `scripts/onboard-project.sh:193-207, 391` defines and calls `seed_claude_hooks()`.
  - `audits/2026-05-02-dep-major-upgrade-watch.md` — TypeScript / Vite / Unity watchlist bumps already landed: `scheduled-tasks/dep-major-upgrade-watch/watchlist.md` carries TypeScript `^6` (was `~5.7`), Vite `^8` (was `^7`), Unity `6000.4 LTS` (was `2022.3 LTS`).
  - `audits/2026-04-26-parent-hook-drift.md`, `audits/2026-04-27-cross-project-process-audit.md`, `audits/2026-04-27-three-audits-remediation.md`, `audits/2026-04-28-bypass-tripwire.md`, `audits/2026-05-01-audit-rollup.md` — all closed; remediation work landed downstream and on-canonical between 2026-04-27 and 2026-05-11.
  - `audits/2026-05-11-sync-tool-rca.md` — closed; sync-hooks provenance breadcrumbs + worktree-source warning + `--from-main-only` opt-in shipped in `scripts/sync-hooks.sh`.
  - `audits/2026-05-01-dep-currency.md`, `audits/2026-05-01-dep-vulnerabilities.md`, `audits/2026-05-01-dep-major-upgrade-watch.md` — sandbox-skipped runs only (host-execution required); no findings to action.
  - `audits/2026-05-01-gotchas-rollup.md` — first monthly rollup proposed one deferred-rule candidate (code-asset pairing, n=2); deferred for separate work since adding it is process-improvement, not defect-resolution.
  - `audits/2026-04-27-registry-blacklist-health.md`, `audits/2026-04-27-test-health.md` — closed for Trellis scope; the remaining test-health open item (4 Node projects fail at module load in linux-arm64 sandbox vs darwin-arm64 `node_modules`) is scheduled-task MCP configuration, not Trellis-repo code.
- **Pre-existing remediations re-confirmed in tree.** Several fixes from prior internal remediation work that had not been explicitly audited-against-current-code since landing were re-verified during this sweep (see `audits/2026-05-08-se-core-meta-audit.md` defect list above). No drift detected.

## [v0.3.1] — 2026-05-19

Primer freshness loop. Makes the v0.3.0 primer system close the loop on
updates and usage without per-turn LLM cost.

### Added

- **`inject-primer-index` SessionStart hook (both harnesses).** Deterministic
  shell hook reads `<canonical-root>/.claude/primers/INDEX.md`, computes
  drift per primer (FRESH / WARM / STALE / MISSING_PATHS / UNREACHABLE_PIN
  / BROKEN / NO_ENTRY_POINTS) via `git rev-list <pinned>..HEAD -- <entry-points>`,
  and injects a compact ~300-token INDEX-with-flags block into every session.
  Skips silently when INDEX absent (opt-in projects unaffected). Wired in
  `core-rules/templates/claude-settings.json` and `core-rules/codex/hooks.json`
  alongside `session-context.sh` and `post-compact-context.sh`. Bats
  coverage at `core-rules/hooks/tests/inject-primer-index.bats` (7 cases).
  Added to the `parent-hook-drift` canonical manifest (now Ten canonical hooks).
- **`primer-drift` Tier-1 scheduled task.** Weekly Monday 12:15 (after
  preset-drift). Same checks as the SessionStart hook, fleet-wide, one
  audit file per run. Backstop for projects no one's touched recently.
  `scheduled-tasks/primer-drift/{prompt.md,targets.md}`. Scheduled-tasks
  README count bumped to Sixteen.
- ADR `docs/adr/2026-05-19-primer-freshness-loop.md` documenting the
  SessionStart-injection + weekly-backstop architecture and rejected
  alternatives (post-commit LLM hook, PostToolUse dirty-marker, eager-
  load every primer).

### Changed

- **Parent `core-rules/CLAUDE.md` Feature-primers block:** "lean toward
  loading" → "MUST read primer when task names a primer-listed
  feature/dir". Auto-injection means INDEX is always in context; the rule
  shifts "available" → "used". Loading policy line updated:
  agent-decides → auto-injected (since v0.3.1).
- `core-rules/VERSION` 0.3.0 → 0.3.1.

### Note on landing path

This v0.3.1 entry was written on 2026-05-19 and synced to the public mirror
(`Zireael26/trellis@v0.3.1`) but the corresponding private commits were lost
when `chore/v0.3.1-primer-freshness-loop` was reset to `origin/main` instead
of merged. Backfilled into the private source repository on 2026-05-20
alongside the v0.4.0 release; the public mirror tag was already correct.

### Notes for operators rolling out v0.4.0

- After pulling v0.4.0 into a Trellis clone, run `scripts/sync-hooks.sh --apply` to propagate the extended `session-context.sh` and `code-review-subagent.sh` into registered projects. Without this, the autonomy level + decision-log injection only fires inside the canonical clone.
- Existing projects that want the `/autonomy` slash command available locally should re-run `scripts/onboard-project.sh <project>` (it now symlinks `core-rules/commands/autonomy.md` into `.claude/commands/` and `.agents/commands/`).
- Presets gained `autonomy_ceiling` / `autonomy_default` frontmatter. If your project declares `compliance-strict` or `experimental-loose`, no action needed — the rollout-presets script reads the frontmatter live.

### Implementation note (one-off)

The 20-task plan was executed via the superpowers:subagent-driven-development skill. On ~half the tasks classified as mechanical (single-line edits, pure-prose markdown), the standalone spec-compliance and code-quality reviewer subagents were skipped — the implementer's report plus controller-side bash verification (jq/grep/bats) served as the spec compliance check, and there was no separable code-quality surface beyond what spec compliance covered. Full review machinery ran on substantive code tasks (hook extensions, shell scripts, audit prompts). This was a one-off speed compromise; do not treat it as a new convention for future plans.

## [v0.3.0] — 2026-05-18

Anthropic large-codebase best-practices bundle plus the late-2026-05 follow-ups
(frontend-quality references, Codex `[features].hooks` rename, brand-sweep
cleanup, Obsidian dep retire). Tagged on the public mirror at
`Zireael26/trellis@v0.3.0`.

### Added

- **Anthropic best-practices bundle — ten changes mapping the Claude blog onto Trellis.** Ten commits land the changes from the 2026-05 Anthropic "How Claude Code works in large codebases" guide that Trellis didn't already cover. Grouped into three phases:
  - **Phase 1 (quick wins).** (1A) `permissions.deny` baseline in `core-rules/templates/claude-settings.json` covering `node_modules`, `.next`, `dist`, `build`, `out`, `target`, `vendor`, `.venv`, `__pycache__`, every cache dir, and every lockfile, plus a new `scripts/rollout-settings.sh` that jq-merges canonical + project-local entries idempotently. New projects pick it up via `onboard-project.sh`; existing projects converge via the rollout script. (1B) Mandatory `## Codebase map` section in project `CLAUDE.md` for any project with ≥5 top-level directories — one line per top-level dir, role only; sub-threshold projects skip the section. Convention added to `engineering-process.md` §9.1 and the `AGENT_ONBOARD_PROJECT.md` Step 4 playbook. (1C) New quarterly `obsolete-rules` audit (Q1/Q2/Q3/Q4 1st 09:00). Walks `core-rules/CLAUDE.md`, presets, `engineering-process.md`, and every project `CLAUDE.md` + `gotchas.md`; classifies each rule as load-bearing / model-compensating / harness-compensating / stylistic / process; surfaces model-or-harness-compensating rules that have aged out of usefulness. Removal-only audit — never proposes additions; gotchas-rollup retains promotion ownership.
  - **Phase 2 (monorepo scoping).** (2D) `stop-verify.sh` is now subtree-aware: when every changed file in a turn sits under one subdirectory carrying its own manifest (`package.json`, `go.mod`, `pyproject.toml`, `Cargo.toml`), the hook `cd`s into that subtree before typecheck / lint / test. Mixed-subtree changes and missing nested manifests fall back to repo root. Escape hatch: `PROCESS_GATE_FORCE_ROOT=1`. Patched in both Claude and Codex parity copies. (2E) Optional `scope.json` convention for project-local skills — `{ "paths": ["services/**"], "reason": "..." }` next to a non-canonical `SKILL.md` limits auto-invocation to matching paths. Engine-unenforced; agent-followed via `core-rules/CLAUDE.md` directive. Canonical skills stay global. (2F) `cross-project-process-audit` extended with check 10: warning when a ≥5-top-level-dir project lacks a `## Codebase map` heading; info when the heading exists but the list is stub-only; warning when the listed dirs no longer exist.
  - **Phase 3 (subagent + LSP + governance).** (3G) New `/explore <subsystem>` canonical slash command — read-only subagent maps a subsystem and writes the summary to `<canonical-root>/.claude/primers/_explore/<slug>-<sha>.md`; editing session loads it before touching code. Ephemeral counterpart to `/primer`. Symlinked into `.claude/commands/` and `.agents/commands/` by `onboard-project.sh`; sentinel bumped to "7-skill set + presets + primer/explore commands". (3H) LSP recommendation for polyglot projects added to `engineering-process.md` §8.3 — install per-language LSP binaries (`gopls`, `typescript-language-server`, `pyright`, etc.) plus a Claude Code LSP plugin for ≥2-language repos. Recommendation only; no audit, no hook coupling. (3I) New experimental Tier-2 hook `propose-rules.sh`. Opt-in via `PROCESS_GATE_PROPOSE_RULES=1`. Dispatches a one-shot `claude -p --max-turns 1` subagent at end of turn to read transcript tail + project `gotchas.md` and propose a single candidate entry (or `NONE`). Three layers of cost control: opt-in gate, `stop_hook_active`/pure-chat guards, and a transcript-tail heuristic that only fires the subagent when an explicit-correction signal ("no", "don't", "actually", "stop doing", "that's wrong", "never do") appears in the last ~200 lines. Pairs with `gotchas-rollup` (monthly) — propose-rules surfaces n=1 candidates per turn; the rollup clusters n≥3 into parent-rule promotions. `parent-hook-drift` accepts absence of a settings.json entry for experimental hooks. (3J) Optional `approved_mcps` field added to `scripts/lib/trellis.config.schema.json` and the example config — array of `{ name, purpose, scope: "fleet" | "per-project" }` entries. Documentation-only today; reserved for a future parked `mcp-drift` audit. Sized for solo-DRI use: explicit allowlist now, audit when n=2 projects diverge.
- **Frontend-quality references bundle** — four sibling reference docs at `core-rules/skills/process-gate/references/web-{perf,a11y,seo,agent-readiness}.md`, synthesizing Lighthouse (Performance, Accessibility, Best Practices, SEO, Agentic Browsing), web.dev Learn Accessibility / pa11y / axe-core, Google's AI Optimization Guide, and Cloudflare's `isitagentready.com` scorecard into a single Trellis-stamped checklist. Closes the previously-empty frontend-guidelines slot (gate #6 in `process-gate/SKILL.md:36` is the destination for any future automation). Three-way disagreement on `llms.txt` between Google (debunks), Lighthouse Agentic Browsing (rewards), and Cloudflare (rewards implicitly) explicitly resolved in `web-agent-readiness.md` — Trellis adopts `llms.txt` as a hedge for projects with substantive public docs and skips the speculative WebMCP / MCP-card / x402 / UCP / ACP protocol layer until n=2 ships an agent-served API. a11y tool stance is **axe-core canonical, pa11y fallback for static-HTML projects** — matches the single-app project's existing project-local `check-a11y.sh`; rationale (WCAG 2.2 support, Deque-maintained, Chrome DevTools Issues panel, `@axe-core/react`, shared rule engine with Lighthouse) documented in `web-a11y.md`. Automation (Lighthouse CI, axe-core in CI) remains deferred per `core-rules/deferred.md:57` until Rule of Three; the new references cite that deferral so future agents don't accidentally promote prematurely. Wired in via one cross-profile section appended to `stack-profiles.md` and a new §9.6 in `engineering-process.md`. No parent `CLAUDE.md` edit, no new skill / command / hook / scheduled audit / primer. Capture date 2026-05-16; `web-perf.md`/`web-seo.md`/`web-a11y.md` re-verify semi-annually, `web-agent-readiness.md` quarterly (fastest-shifting axis).

### Changed

- **Codex feature-flag rename: `[features].codex_hooks` → `[features].hooks`.** Codex CLI 0.129+ emits a deprecation warning when it sees `[features].codex_hooks` in `$CODEX_HOME/config.toml`; the canonical key is now `[features].hooks`. The legacy key still works as an alias but should not be used in new installs. Doc references updated across `README.md`, `AGENT_ONBOARD_PROJECT.md`, `engineering-process.md` (§5a hook-tier section and §10.3 onboarding checklist), `core-rules/inheritance.md`, and the `scripts/onboard-project.sh` post-onboarding echo. Each touch points new operators at `hooks = true` while noting the alias for users who still have the legacy key in their config. The bash function name `seed_codex_hooks()` (script-internal — copies `.codex/hooks/*.sh`) is unaffected — it describes a category of hooks, not the deprecated TOML key.
- **Retired Obsidian dependency from the `monthly-documentation-audit` description.** The the monorepo project-scoped monthly doc audit in `scheduled-tasks/README.md` no longer claims to check "Obsidian sync" — the audit covers EPM currency and ADR coverage; doc-write target is the project filesystem (already mounted), so the MCP path is unnecessary overhead.
- **Brand sweep follow-ups.** `security-gate-plan.md` had three stale "SE Core" / `se-core` mentions left over from the 2026-05-12 rebrand (§1 purpose paragraph, §3 infrastructure reuse line, §11 per-project flow); all three now read "Trellis" / "Trellis instance". Historical references in `CHANGELOG.md` (rebrand entry), audit filenames under `audits/`, ADR PR URLs at `Zireael26/se-core`, and `scripts/rollout-rebrand.sh` (whose purpose is the migration itself) are intentionally preserved.


### Added

- **Feature primer system — canonical `commands/` slot + opt-in primer infra.** A primer is a compact, hand-validated context document (~150 lines max) pinned to a commit SHA. Future sessions read the primer instead of re-exploring the feature — the goal is replacing 350K-token exploration runs with 30–50K-token primer-assisted runs for testing, debugging, and extending stable features. Three new canonical commands at `core-rules/commands/{primer.md,primer-refresh.md,primer-check.md}` — first occupants of the new `core-rules/commands/` distribution slot, parallel to `core-rules/skills/`. Templates at `core-rules/commands/templates/{primer-template,primer-index-template}.md`. Reference docs at `docs/primers/{plot-md-integration,handoff-integration}.md`. Parent `core-rules/CLAUDE.md` gains a `## Commands` section and a Feature primers block (cascades to all managed projects via `@`-import — no per-project CLAUDE.md edits required). `scripts/onboard-project.sh` extended to symlink the three commands into `.claude/commands/` and `.agents/commands/` (Codex parity) and seed an empty `.claude/primers/INDEX.md` (copied, not symlinked — primer INDEX is project-state and tracked in git, individual primers too). `core-rules/templates/project.gitignore.fragment` sentinel bumped to `(7-skill set + presets + primer commands)`; covers the three new symlinked commands per harness while explicitly preserving primer content files. `scripts/sync-to-template.sh` SYNC_PATHS gains `core-rules/commands/` and `docs/primers/`. Primer files resolve via `git rev-parse --git-common-dir` (canonical-root convention, same pattern as `context-log.md`) so worktree sessions see the same primer set as the main checkout. The three context-log hooks remain untouched. Opt-in per project: projects without `.claude/primers/INDEX.md` skip primer logic entirely. Forward-looking integrations (`active_primers:` in local `plot.md`, post-commit refresh hooks) documented in `docs/primers/` but not implemented in this phase. Each preset is a single markdown file at `core-rules/presets/<name>.md` that layers on top of the parent rules. Two example presets ship: `compliance-strict` (mandatory ADR per architectural change, two-human PR sign-off, no `--no-verify`, hard-fail secrets, mandatory CHANGELOG, deploy SHA encoding) and `experimental-loose` (direct commits to main, skip the spec-kit pipeline, optional CHANGELOG, PR-size warn-only, test coverage optional; time-bound). Projects opt in via the `presets` array in their own `<project>/.trellis.config.json`. Schema (`scripts/lib/trellis.config.schema.json`) carries an optional `presets` field with kebab-case validation + uniqueItems. Per-project preset selection is read directly by `onboard-project.sh` and `scripts/rollout-presets.sh` from each project's own `<project>/.trellis.config.json` — not via the parent `config-load.sh` loader (presets are a per-project concept). `scripts/rollout-presets.sh` (new, idempotent) installs the declared symlinks under `.claude/rules/preset-<name>.md` and `.agents/rules/preset-<name>.md` and prunes ones no longer declared. `onboard-project.sh` extended with `seed_presets()` (no-op when no project-local config). `core-rules/templates/project.gitignore.fragment` sentinel bumped to `(7-skill set + presets)`; covers `preset-*.md` symlinks via glob. `scheduled-tasks/preset-drift/` runs weekly (Mon 12:00) catching declared-vs-installed mismatches across the registry. Narrative documentation: `engineering-process.md` §14.7 + `core-rules/inheritance.md` extended with the skills-vs-presets symmetry table. (spec-kit Phase D, plan: `docs/plans/2026-05-12-spec-kit-adoption.md`)

### Changed

- **Repo rebrand: SE Core → Trellis.** Full sweep across config files, env vars, JSON keys, scripts, scheduled-tasks prompts, core-rules docs, audit prompts, hook libs, husky pre-push, ADRs, and root docs. Highlights: `se-core.config.json` → `trellis.config.json` (with schema + example); JSON root key `se_core_root` → `trellis_root`; env vars `SE_CORE_ROOT`, `SE_CORE_CONFIG`, `SE_CORE_CONFIG_PATH`, `SE_CORE_TEMPLATE_DIR`, `SE_CORE_SKIP_SECURITY_BASELINE`, `SE_CORE_ALLOW_MAIN_PUSH`, `SE_CORE_NO_JQ_DEGRADE` → `TRELLIS_*`; in-project symlink `.claude/rules/se-core.md` → `.claude/rules/trellis.md` (existing projects re-linked by `scripts/rollout-rebrand.sh`); hardcoded `__USER_HOME__/projects/se-core/` paths → `__TRELLIS_PATH__/`; public mirror remote → `__GITHUB_USER__/trellis`; default `TRELLIS_TEMPLATE_DIR` → `$USER_HOME/projects/trellis`; brand text "SE Core" / "Software Engineering Core" → "Trellis" everywhere except (a) historical audit filenames under `audits/`, (b) the historical PR URLs in `docs/adr/0001-...md` (the legacy `__GITHUB_USER__/se-core` GitHub repo still resolves those references).

### Added

- **Versioning + upgrade flow (spec-kit Phase A)** — `core-rules/VERSION` is the canonical semver pin (initial value `0.1.0`). Optional `trellis_version` field added to `scripts/lib/trellis.config.schema.json` for downstream consumers to pin against. `scripts/upgrade.sh` compares the pinned version to the highest `v*.*.*` tag on `origin` (or `template.remote` fallback) and prints a stat diff of `core-rules/`; `--opt-in` rewrites the pin in config and revalidates against the schema; `--check` exits non-zero on drift for CI. `scheduled-tasks/version-drift/` runs weekly (Mon 11:45) classifying each project as current / no-pin / patch-drift / minor-drift / major-drift / ahead / malformed — only major-drift is critical. `core-rules/templates/trellis.config.json.example` is the first reference config template. `config-load.sh` exports `TRELLIS_VERSION`. `core-rules/VERSION` bumped from `0.1.0` to `0.2.0` on the rebrand commit; `v0.2.0` is the next release tag on the public mirror (`v0.1.0` was already taken by the 2026-05-08 meta-audit wrap-up). (spec-kit Phase A, plan: `docs/plans/2026-05-12-spec-kit-adoption.md`)
- **Eval harness runner** — `scripts/run-evals.sh` discovers fixtures under `core-rules/evals/<project>/<id>/`, invokes `claude -p` headless per fixture (n times each, default 5), evaluates `expected.json` assertions against `git status --porcelain` of the seed snapshot, and emits a pass-rate JSON. Supports `--check` (schema-only validation; no model invocation), `--dry-run`, `--filter <glob>`, and `--changed-only`. Workflow `.github/workflows/evals.yml` always runs `--check` on PRs and runs the full suite when `ANTHROPIC_API_KEY` is wired (deferred to P4.5). (P4.3)
- **Eval fixture schema** — `core-rules/evals/SCHEMA.md` is the canonical specification; `core-rules/evals/template/` is a real, executable reference fixture. Required manifest fields: `version`, `id`, `project`, `prompt`. (P4.1)
- **the monorepo project fixture set** — `core-rules/evals/the monorepo project/` ships 10 fixtures grounded in `audits/2026-04-26-parent-hook-drift.md` and `audits/2026-05-01-audit-rollup.md`: 6 install-canonical-hook regressions (block-destructive, post-edit-verify, stop-verify, truncation-check, ui-verify, code-review-subagent), 2 rebase-drifted-hook regressions (session-context, block-destructive), 1 husky pre-push-guard install, and 1 negative fixture protecting the project-local `check-module-boundary.sh`. Runner now passes `--add-dir <repo-root>` so fixtures can reference the live canonical via repo-rooted paths. (P4.2)
- **the single-app project fixture set** — `core-rules/evals/the single-app project/` ships 10 canonical-conformance fixtures using the same install/rebase/pre-push pattern as the monorepo project. Negative fixture protects the project's `CLAUDE.md` from being modified during hooks work. (P4.2)
- **the multi-frontend app fixture set** — `core-rules/evals/the multi-frontend app/` ships 10 canonical-conformance fixtures using the same install/rebase/pre-push/preserve-claude-md pattern as the monorepo project/the single-app project. (P4.2)
- **the RAG service fixture set** — `core-rules/evals/the RAG service/` ships 10 canonical-conformance fixtures using the same install/rebase/pre-push/preserve-claude-md pattern as the rest of the fleet. (P4.2)
- **the Unity project fixture set** — `core-rules/evals/the Unity project/` ships 10 canonical-conformance fixtures using the same install/rebase pattern. The pre-push fixture targets `.githooks/pre-push` (native git hooks) instead of `.husky/pre-push`, since the Unity project is a Unity project without husky per `core-rules/inheritance.md`. (P4.2)
- **the portfolio site fixture set** — `core-rules/evals/the portfolio site/` ships 10 canonical-conformance fixtures using the same install/rebase/pre-push pattern as the monorepo project. Negative fixture protects the project's `CLAUDE.md` from being modified during hooks work. (P4.2)

### Changed

- **audit-report-rollup picks up eval pass-rate** — `scheduled-tasks/audit-report-rollup/prompt.md` now reads `core-rules/evals/.results/<timestamp>.json` files and surfaces a per-project eval pass-rate table with 7-day trend. Implements the "promote rule changes only if pass-rate doesn't regress" guidance from audit §6 P4.4. Until `ANTHROPIC_API_KEY` is wired (P4.4a), the rollup emits a placeholder noting the harness shipped but runtime data is unavailable. (P4.4)
- **Pre-merge eval gate** — `.github/workflows/evals.yml` adds a `gate` summary job combining validate + run results into one status check. The job passes when validate succeeds and run either succeeded or skipped (no secret); fails when run failed (fixture regression). Maintainer wires `evals / gate` as a required status check on `main` per the P4.5 plan instructions. (P4.5)
- **`core-rules/CLAUDE.md`: drop stale `[new policy]` marker** — Definition of done section was tagged "[new policy]" when the receipts-required + Stop-hook-completion-guard rules first landed in 2026-04. Two weeks later, standing policy. First parent-rules edit shipped through the Phase 4 eval gate. (P4.6)
- **Eval schema** — flipped `bare:` default from `false` to `true` for reproducible runs (host isolation). Runner re-injects parent rules via `--append-system-prompt`. Added optional `max_budget_usd` field as per-run dollar cap. (P4.3)

### Fixed

- **Bats CI runner** — `.github/workflows/bats.yml` now configures a default git identity before invoking the suite. Without it, every `setup_project_dir` aborted with `fatal: empty ident name … not allowed` and all 34 tests failed. (P4.1a)
- **Shellcheck CI gate** — `.github/workflows/shellcheck.yml` runs at `--severity=warning` so info+style findings (SC1091 source-file not-following, SC2181 `$?` style, SC2016 single-quoted regex, etc., all intentional patterns) don't fail the gate. The four SC2295 (info) sites — unquoted `${var#$X/}` — are fixed in `scripts/onboard-project.sh`, `scripts/conformance-check.sh`, `scripts/rollout-process-gate-skill.sh`, `core-rules/skills/process-gate/scripts/check-bypass.sh`. (P4.1a)

## [v0.1.0] — 2026-05-08

First tagged checkpoint. Covers everything up to the close of the
2026-05-08 Trellis meta-audit remediation cycle (Phases 0–3 of
`audits/2026-05-08-se-core-meta-audit-plan.md`).

### Added

- **Security-gate skill** — `core-rules/skills/security-gate/` shipped through six phases per `security-gate-plan.md`:
  - Phase 1 — baseline engine + `web-next` profile (Semgrep + OSV-scanner + Gitleaks under a provider-neutral LLM triage layer; default backend: `simonw/llm`).
  - Phase 2 — diff mode + husky `pre-push` wiring; `scripts/onboard-project.sh` symlinks security-gate and runs initial baseline.
  - Phase 3 — quarterly `scheduled-tasks/security-baseline/` (host-pinned, fleet rollup with new/recurring/resolved deltas).
  - Phase 4 — `web-rag-llm` profile: prompt-injection + MCP-tool-misuse Semgrep rules; Garak wrapper.
  - Phase 5 — `unity-game` profile: C# rules covering PlayerPrefs credentials, save HMAC, BinaryFormatter, TLS bypass, hardcoded API keys, in-client IAP; project-local validator spec.
  - Phase 6 — Mode 3 red-team (`scripts/run-redteam.sh`, `prompts/redteam.md`, `references/redteam-runbook.md`) with per-run sign-off.
- **Codex parity** — root `AGENTS.md`, `.agents/` inheritance, canonical `.codex/` hooks, active-project rollout scripts. ADR documenting the oversized parent-layer Codex parity PR.
- **Schema + ADRs** — JSON schema for `trellis.config.json`; `docs/adr/0001-security-gate-stack-consolidation.md` (first ADR; size carve-out for the security-gate consolidation PR).
- **Onboarding installs Claude Tier 1+2 hooks** — `scripts/onboard-project.sh` now seeds `.claude/hooks/*.sh` and `.claude/settings.json` from a canonical template (`core-rules/templates/claude-settings.json`), mirroring `seed_codex_hooks`. (P2.1)
- **Bats regression suite** — `core-rules/hooks/tests/` covers the four Phase 1 hook fixes plus jq fail-closed across all 18 hooks; CI workflow `.github/workflows/bats.yml`. (P3.1)
- **Shared hook lib** — `core-rules/hooks/lib/deps.sh` exposes `_se_require_jq` (replaces the inline P1.5 block in 18 hooks) and `_se_project_dir`. `sync-hooks.sh` / `sync-codex-hooks.sh` / `onboard-project.sh` extended to ship the lib alongside scripts. (P3.5)
- **Self-hosted process-gate against the Trellis canonical clone** — `.claude/skills/process-gate-local/local.config.sh` declares the config stack profile so the gate runs cleanly on the Trellis canonical clone itself. First MERGEABLE verdict. (P3.4)
- **Prompt-shell linter** — `scripts/lint-prompt-shell-blocks.sh` + `.github/workflows/prompt-shell-lint.yml`: extracts ` ```bash` / ` ```sh` blocks from `scheduled-tasks/**/*.md` and `bash -n` syntax-checks each. (P3.9)
- **Audit file taxonomy** — documented 4-class taxonomy (regular audit, remediation report, plan, source audit) in `scheduled-tasks/README.md`; `audit-report-rollup` parser updated to treat each class separately. (P3.8)
- **Recon gap status snapshot** — `recon.md` Status as of 2026-05-08 table marks G1 shipped (TodoWrite-completion guard), G2/G3 skeleton, G4 policy + partial enforcement. (P3.11)
- **Six backfilled ADRs** under `docs/adr/`: bypass-tripwire weekday-only cadence, Tier 2 promotion criteria, test-health host-pinned vs. dep-sandbox walk-back, mypy regex bracket-escaping (fabricated-finding lesson), CLAUDE.md-primary-not-AGENTS.md (D1), rmrf-rule-absolute-outside-cwd (D3). (P3.10)
- **Spec-vs-impl conformance check** — `scripts/conformance-check.sh` + `.github/workflows/conformance.yml`: scans 14 spec docs for inline-code path refs, asserts each resolves at repo root or doc-relative. Current run: clean (114 refs, 0 misses). (P3.6)
- **Shellcheck CI** — `.github/workflows/shellcheck.yml` + `.shellcheckrc`. Resolved all 21 existing violations inline; new violations fail CI. (P3.2)
- **trellis.config.json schema validation on load** — `_pgcfg_validate()` in `scripts/lib/config-load.sh` tries `npx ajv` first, falls back to a jq-based check that enforces `required[]` + non-empty strings + `harnesses minItems=1`. Stripped configs error loudly with a list of missing fields. (P3.3)

### Changed

- Process-gate, onboarding, audits, and template sync now understand Claude Code plus Codex without dropping existing Claude Code hooks.
- `scripts/onboard-project.sh` — also symlinks `security-gate` (Claude Code + Codex paths) and runs the initial Mode 1 baseline at onboarding (`TRELLIS_SKIP_SECURITY_BASELINE=1` to opt out).
- `scheduled-tasks/parent-hook-drift/targets.md` — collapsed inline canonical hook list to single-source-of-truth reference (`core-rules/hooks/README.md` for names, `prompt.md` for matchers). Editing the canonical list now touches one file. (P3.7)
- `core-rules/hooks.md:21` — `block-destructive` rm-rf rule wording updated to "any **absolute path**, `~`, `$HOME`, or `..`" matching the post-P1.1 regex semantics. (P1.1 / D3)

### Fixed

- `core-rules/skills/process-gate/scripts/check-tests.sh` — replaced `[ ... ] && cmd` short-circuit with explicit `if`-block. Previous form returned non-zero from the `run_check` helper when `$worst` was already non-`pass`, which `set -e` propagated and aborted the gate before later checks ran.
- `core-rules/hooks/block-destructive.sh:42` — `rm -rf` rule now blocks absolute paths outside cwd (`rm -rf /Users/me/foo`, `rm -rf ~/work`, `rm -rf $HOME/cache`, `rm -rf ../sibling`). Earlier tail char-class missed any path beyond `/etc`-like roots. Allows `rm -rf .`, `rm -rf ./build`, `rm -rf node_modules`. (P1.1)
- `core-rules/hooks/block-destructive.sh:67-71` — DELETE-without-WHERE now triggers on terminated SQL (`DELETE FROM users;`). Earlier `[^;]*$` clause required no semicolon to EOL — the rule was dead code in production. Handles backticked / double-quoted / schema-qualified table names. (P1.2)
- `core-rules/hooks/stop-verify.sh` — TodoWrite check now runs **before** the dirty-tree skip. Pure-chat turns that close pending todos via TodoWrite no longer slip past the receipts-required guard. (P1.3)
- `core-rules/hooks/save-context-log.sh` — JSONL filter now distinguishes real user prompts (string content) from tool-result wrappers (array content with `tool_result` items). Adds envelope validation: `PROJECT_DIR` must be a directory and `transcript_path` (if present) must exist; loud failure on malformed envelope. (P1.4)
- **jq-missing now fails closed across all 18 hooks** — `if ! command -v jq; then exit 0` replaced with stderr install-help + `exit 1`. `TRELLIS_NO_JQ_DEGRADE=1` opt-out preserves graceful degradation with an audit-trail breadcrumb. (P1.5)

### Project-side (this loop session)

Per Phase 2's hook propagation + onboarding completeness work, the
following landed in fleet projects via per-project PRs: all 9 canonical
hooks + `settings.json` synced to the monorepo project, the single-app project, the portfolio site, the RAG service,
the Unity project; `.gitignore` discipline sweep on the single-app project / the RAG service / the portfolio site
(the multi-frontend app deferred — broken husky pre-push shim); ~25 leaked global
Anthropic skills removed from `the RAG service/.agents/skills/`; the portfolio site's
`.gitignore` `.claude/` over-ignore corrected to allow per-file
unignore.

### Notes

- Phase 4 (eval harness) is paused per plan decision D4 — requires
  explicit human go-ahead. Phase 5 (strategic adoption) is opportunistic.
- the multi-frontend app rollout-process-gate-skill PR remains deferred (P0.2a):
  branch conflicts with main + dirty local worktree blocks safe sync.

## Conventions

- One entry per change. Dated section header `## [YYYY-MM-DD]` when cutting a checkpoint.
- Sections: Added · Changed · Deprecated · Removed · Fixed · Security.
- Each entry links the canonical artifact path so future readers can navigate from changelog to source without searching.
