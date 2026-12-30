#!/usr/bin/env bats
# Tests for session-context.sh — SessionStart (startup|resume) hook.
# Covers:
#   - the newest decision, by date, in bullet and heading formats
#   - context-log read window large enough to surface meaningful content from
#     a typical 6-10K log written by save-context-log.sh

load helpers

HOOK="$HOOKS_DIR/session-context.sh"
CODEX_HOOK="$CODEX_HOOKS_DIR/session-context.sh"

setup() {
  # Never read the operator's ~/.trellis; hookspath_ctx overrides per call.
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  export TRELLIS_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)"
  setup_project_dir
}

teardown() {
  teardown_project_dir
}

extract_ctx() {
  printf '%s' "$1" | jq -r '.hookSpecificOutput.additionalContext // ""'
}

run_hook() {
  local hook="$1"
  printf '%s' '{"source":"startup"}' | bash "$hook"
}

@test "session context shows active lanes from a pre-retirement availability snapshot" {
  local old_lane=antigravity
  mkdir -p "$TRELLIS_HOME/state"
  printf '{"fetchedAt":"2026-12-02T00:00:00Z","lanes":{"openai-codex":{"remaining":0.9},"%s":{"remaining":1},"Google-%s@old-slot":{"remaining":1}}}\n' \
    "$old_lane" "$old_lane" >"$TRELLIS_HOME/state/lane-availability.json"

  local ctx
  ctx="$(extract_ctx "$(run_hook "$HOOK")")"
  [[ "$ctx" == *"Lane availability: openai-codex (age "* ]] || { echo "$ctx"; return 1; }
}

# --- Newest decision ---

decisions() { cat >"$PROJECT_DIR/decisions-log.md"; }

@test "decision: the newest date wins across bullet and heading entries, with its date and age" {
  decisions <<'EOF'
- 2026-05-20T12:00:01Z [scope] OLD-bullet.

## 2026-06-01 — NEW-heading
Permit release

only after approval.

## Notes
OTHER
EOF
  local hook
  for hook in "$HOOK" "$CODEX_HOOK"; do
    ctx="$(extract_ctx "$(run_hook "$hook")")"
    [[ "$ctx" == *'--- Newest decision on record: 2026-06-01 ('*' days old) ---'* ]] || { echo "$ctx"; return 1; }
    [[ "$ctx" == *NEW-heading* && "$ctx" == *'only after approval.'* ]] || return 1
    [[ "$ctx" != *OLD-bullet* && "$ctx" != *OTHER* ]] || return 1
  done
}

@test "decision: file order, future dates, code samples and day headings do not mislead it" {
  local ctx
  decisions <<'EOF'
## 2026-06-09

- 2026-06-09T09:00:00Z NOT-early
* 2026-06-09T10:00:00Z WANT-late
- 2026-06-09T08:00:00Z NOT-earlier
- 2026-06-01 NOT-older
- 2099-01-01 NOT-typo

```
- 2026-07-01 NOT-sample
```
EOF
  ctx="$(extract_ctx "$(run_hook "$HOOK")")"
  [[ "$ctx" == *'on record: 2026-06-09 '* && "$ctx" == *WANT-late* ]] || { echo "$ctx"; return 1; }
  [[ "$ctx" != *NOT-* ]] || return 1
}

@test "decision: a newest-first file with equal dates gives its first entry" {
  local ctx
  printf '## 2026-06-02 — WANT\na\n## 2026-06-02 — mid\nb\n## 2026-06-01 — old\nc\n' | decisions
  ctx="$(extract_ctx "$(run_hook "$HOOK")")"
  [[ "$ctx" == *WANT* && "$ctx" != *mid* && "$ctx" != *'— old'* ]] || { echo "$ctx"; return 1; }
}

@test "decision: an entry too long to show gives a dated pointer, never part of its text" {
  local ctx
  { printf '## 2026-06-01 — TITLE\nPermit release '; printf '%0900d' 0; printf ' only after approval.\n'; } | decisions
  ctx="$(extract_ctx "$(run_hook "$HOOK")")"
  [[ "$ctx" == *'on record: 2026-06-01'*TITLE*'Title only.'*'Read decisions-log.md line 1'* ]] || { echo "$ctx"; return 1; }
  [[ "$ctx" != *'Permit release'* ]] || return 1
}

@test "startup: no Earlier decisions or Unresolved gotchas block" {
  local ctx
  printf -- '- 2026-06-01 a\n- 2026-06-02 b\n' | decisions
  printf '## Unresolved\nbody\n' >"$PROJECT_DIR/gotchas.md"
  ctx="$(extract_ctx "$(run_hook "$HOOK")")"
  [[ "$ctx" != *'Earlier decisions'* && "$ctx" != *'Unresolved'* ]] || { echo "$ctx"; return 1; }
}

# --- Context-log injection size sanity ---

@test "M2.1: 5K context-log → injection keeps the full 1200-byte log window" {
  # Build a 5K context log whose body is line-numbered so we can prove
  # the 1200-byte window surfaces meaningful content past the header.
  # Spec 087 T35: the log is per branch under .claude/context-log/.
  local log
  log="$(ctx_log_path "$PROJECT_DIR")"
  mkdir -p "${log%/*}"
  {
    printf '# Context log\n_Saved: 2026-05-20T00:00:00Z_\n\n'
    i=0
    while [ "$i" -lt 100 ]; do
      printf 'line %03d body content for read-window verification\n' "$i"
      i=$((i + 1))
    done
  } > "$log"
  ctx="$(extract_ctx "$(run_hook "$HOOK")")"
  [[ "$ctx" == *"context-log.md (previous session)"* ]] || { echo "$ctx"; false; }
  # The whole 1200-byte window must reach the injection. Measure only the log
  # body: stop at the trim marker or the next section header, so blocks the
  # cap appends after the marker are never counted as log. A section reserved
  # inside the 2000-byte cap (the roster digest once was) shrinks this window.
  log_len=$(printf '%s\n' "$ctx" | awk '/^--- context-log\.md \(previous session\) ---$/{flag=1;next} flag&&(/^\.\.\.\[trimmed\]$/||/^--- /){exit} flag' | LC_ALL=C wc -c | tr -d '[:space:]')
  echo "log window bytes: $log_len"
  [ "$log_len" -ge 1190 ]
}

# --- spec 055 R4.1/R4.2: core.hooksPath drift line ----------------------------

# A private TRELLIS_HOME whose owner record for PROJECT_DIR enables git hooks
# with a managed dispatcher path; the local core.hooksPath starts at that path.
hookspath_fixture() {
  local previous="${1:-null}" root checkout worktree
  root="$(cd "$PROJECT_DIR" && pwd -P)"
  HP_HOME="$(cd "$BATS_TEST_TMPDIR" && pwd -P)/trellis-home"
  checkout="$(printf '%s' "$root/.git" | shasum -a 256 | awk '{print $1}')"
  worktree="$(printf '%s' "$root" | shasum -a 256 | awk '{print $1}')"
  HP_MANAGED="$HP_HOME/state/git-hooks/$checkout"
  mkdir -p "$HP_HOME/state/attachments/$checkout" "$HP_MANAGED"
  jq -n --arg managed "$HP_MANAGED" --argjson previous "$previous" \
    '{git_hooks: {enabled: true, managed_hooks_path: $managed, previous_hooks_path: $previous, pre_push_source: "core-rules/githooks/pre-push"}}' \
    > "$HP_HOME/state/attachments/$checkout/$worktree.json"
  git -C "$PROJECT_DIR" config --local core.hooksPath "$HP_MANAGED"
}

# Run <hook> with the fixture home into $ctx; the git config must be
# byte-identical afterwards (R4.2).
hookspath_ctx() {
  local hook="$1" before
  before="$(shasum -a 256 "$PROJECT_DIR/.git/config")"
  ctx="$(extract_ctx "$(printf '%s' '{"source":"startup"}' | TRELLIS_HOME="$HP_HOME" bash "$hook")")"
  [ "$(shasum -a 256 "$PROJECT_DIR/.git/config")" = "$before" ] || { echo "git config changed"; return 1; }
}

@test "R4.1: each core.hooksPath drift warns with trellis doctor --fix and no git config command" {
  local value
  hookspath_fixture
  for value in ".husky/_" "$HP_HOME/state/git-hooks/other"; do
    git -C "$PROJECT_DIR" config --local core.hooksPath "$value"
    hookspath_ctx "$HOOK"
    [[ "$ctx" == *"core.hooksPath is \"$value\""* ]] || { echo "$value: $ctx"; false; }
    [[ "$ctx" == *'`trellis doctor --fix`'* ]] || { echo "$ctx"; false; }
    [[ "$ctx" != *'git config'* ]] || { echo "$ctx"; false; }
  done
  git -C "$PROJECT_DIR" config --local core.hooksPath .husky/_
  hookspath_ctx "$HOOK"
  [[ "$ctx" == *husky*prepare* ]] || { echo "$ctx"; false; }
  # A duplicated managed value is drift as well.
  git -C "$PROJECT_DIR" config --local core.hooksPath "$HP_MANAGED"
  git -C "$PROJECT_DIR" config --local --add core.hooksPath "$HP_MANAGED"
  hookspath_ctx "$HOOK"
  [[ "$ctx" == *'2 values'*'trellis doctor --fix'* ]] || { echo "$ctx"; false; }
  [[ "$ctx" != *'git config'* ]] || { echo "$ctx"; false; }
  # A trailing empty value is the one git honours, which turns the hooks off.
  git -C "$PROJECT_DIR" config --local --replace-all core.hooksPath "$HP_MANAGED"
  git -C "$PROJECT_DIR" config --local --add core.hooksPath ""
  hookspath_ctx "$HOOK"
  [[ "$ctx" == *"2 values (\"$HP_MANAGED\", \"\")"*'trellis doctor --fix'* ]] || { echo "$ctx"; false; }
}

@test "R4.1: the recorded previous value .husky/_ names the exact restore command and changes no config" {
  local root expected
  hookspath_fixture '".husky/_"'
  git -C "$PROJECT_DIR" config --local core.hooksPath .husky/_
  hookspath_ctx "$HOOK"
  root="$(cd "$PROJECT_DIR" && pwd -P)"
  expected="git -C $(printf '%q' "$root") config --local --replace-all core.hooksPath $(printf '%q' "$HP_MANAGED")"
  [[ "$ctx" == *"local core.hooksPath is the recorded previous value \".husky/_\""*"Operator remedy (report it; never run it yourself): $expected"* ]] || { echo "$ctx"; false; }
  [ "$(grep -c 'Trellis git hooks are not running' <<<"$ctx")" -eq 1 ] || { echo "$ctx"; false; }
  [ "$(git -C "$PROJECT_DIR" config --local --get-all core.hooksPath)" = ".husky/_" ]
}

@test "R4.1: the restore command quotes a root and managed path with spaces and metacharacters" {
  local weird expected home root checkout worktree managed out
  weird="$BATS_TEST_TMPDIR/we ird;x"
  mkdir -p "$weird"
  git -C "$weird" init -q
  home="$BATS_TEST_TMPDIR/home d;x"
  root="$(cd "$weird" && pwd -P)"
  checkout="$(printf '%s' "$root/.git" | shasum -a 256 | awk '{print $1}')"
  worktree="$(printf '%s' "$root" | shasum -a 256 | awk '{print $1}')"
  managed="$home/state/git-hooks/$checkout"
  mkdir -p "$home/state/attachments/$checkout" "$managed"
  jq -n --arg managed "$managed" \
    '{git_hooks: {enabled: true, managed_hooks_path: $managed, previous_hooks_path: ".husky/_", pre_push_source: "core-rules/githooks/pre-push"}}' \
    > "$home/state/attachments/$checkout/$worktree.json"
  git -C "$weird" config --local core.hooksPath .husky/_
  out="$(TRELLIS_HOME="$home" bash -c '. "$1"; trellis_hookspath_drift_line "$2"' _ "$HOOKS_DIR/lib/hookspath-check.sh" "$weird")"
  expected="git -C $(printf '%q' "$root") config --local --replace-all core.hooksPath $(printf '%q' "$managed")"
  [[ "$out" == *"Operator remedy (report it; never run it yourself): $expected" ]] || { echo "$out"; false; }
  [ "$(git -C "$weird" config --local --get-all core.hooksPath)" = ".husky/_" ]
}

@test "R4.1: the managed value alone gives no line" {
  hookspath_fixture
  hookspath_ctx "$HOOK"
  [[ "$ctx" != *'core.hooksPath'* ]] || { echo "$ctx"; false; }
}

@test "R4.1: the Codex copy warns in place through the declared runtime" {
  hookspath_fixture
  git -C "$PROJECT_DIR" config --local core.hooksPath .husky/_
  hookspath_ctx "$CODEX_HOOK"
  [[ "$ctx" == *'core.hooksPath is ".husky/_"'*'`trellis doctor --fix`'* ]] || { echo "$ctx"; false; }
  [[ "$ctx" != *'git config'* ]] || false
  git -C "$PROJECT_DIR" config --local core.hooksPath "$HP_MANAGED"
  hookspath_ctx "$CODEX_HOOK"
  [[ "$ctx" != *'core.hooksPath'* ]] || { echo "$ctx"; false; }
}

# additionalContext is shown to the model alone, so an ungated checkout went
# unnoticed for weeks while every session was told. systemMessage is the field
# both clients print to the user.
@test "HC-17: hooksPath drift is also a systemMessage for the user, and only drift is" {
  local hook out line notice
  hookspath_fixture
  # A log that quotes an old warning is history, never a live one.
  printf '# Context log\nTrellis git hooks are not running in this worktree: quoted\n' > "$PROJECT_DIR/context-log.md"
  for hook in "$HOOK" "$CODEX_HOOK"; do
    out="$(printf '%s' '{"source":"startup"}' | TRELLIS_HOME="$HP_HOME" bash "$hook")"
    jq -e 'keys == ["hookSpecificOutput"]' <<<"$out" >/dev/null || { echo "$hook healthy: $out"; false; }
  done
  git -C "$PROJECT_DIR" config --local core.hooksPath .husky/_
  line="$(TRELLIS_HOME="$HP_HOME" bash -c '. "$1"; trellis_hookspath_drift_line "$2"' _ "$HOOKS_DIR/lib/hookspath-check.sh" "$PROJECT_DIR")"
  [[ "$line" == 'Trellis git hooks are not running in this worktree: '*'so pushes are ungated. Operator remedy (report it; never run it yourself): '* ]] || { echo "$line"; false; }
  # The user is the operator: the words that tell an agent to leave the remedy
  # alone stay out of the user's copy.
  notice="${line/ (report it; never run it yourself)/}"
  [[ "$notice" == *'so pushes are ungated. Operator remedy: '* ]] || { echo "$notice"; false; }
  for hook in "$HOOK" "$CODEX_HOOK"; do
    out="$(printf '%s' '{"source":"startup"}' | TRELLIS_HOME="$HP_HOME" bash "$hook")"
    jq -e --arg line "$line" --arg notice "$notice" 'keys == ["hookSpecificOutput", "systemMessage"] and .systemMessage == $notice
      and (.hookSpecificOutput | .hookEventName == "SessionStart" and (.additionalContext | startswith($line)))' <<<"$out" >/dev/null ||
      { echo "$hook drift: $out"; false; }
  done
}

# --- 1.3.12 A4: deferred attachment checks status ------------------------------

# The hookspath fixture's owner gains an attachment ID; the status file is the
# job's, keyed to that ID and to the owner record's digest.
status_fixture() {
  local root checkout worktree tmp
  hookspath_fixture
  root="$(cd "$PROJECT_DIR" && pwd -P)"
  checkout="$(printf '%s' "$root/.git" | shasum -a 256 | awk '{print $1}')"
  worktree="$(printf '%s' "$root" | shasum -a 256 | awk '{print $1}')"
  ST_OWNER="$HP_HOME/state/attachments/$checkout/$worktree.json"
  tmp="$(jq '.attachment_id = "6f1c2a4e-0d7b-4c39-9a51-2b8e7f3d1c05"' "$ST_OWNER")"
  printf '%s\n' "$tmp" > "$ST_OWNER"
  ST_FILE="$HP_HOME/state/attachment-status/$checkout/$worktree.json"
  mkdir -p "${ST_FILE%/*}"
}

# write_session_status <state> [age-seconds] [owner-sha256]
write_session_status() {
  local sha="${3:-$(shasum -a 256 "$ST_OWNER" | awk '{print $1}')}"
  jq -n --arg state "$1" --arg sha "$sha" --argjson at "$(( $(date +%s) - ${2:-0} ))" '
    {schema_version:1,state:$state,checkout_id:"c",worktree_id:"w",
     attachment_id:"6f1c2a4e-0d7b-4c39-9a51-2b8e7f3d1c05",owner_sha256:$sha,updated_at:$at,checks:[],
     failure:(if $state == "failed" then {check:"exclude",code:3,remedy:"restore the recorded exclude block"}
              elif $state == "blocked-by-journal" then {check:"journal",code:3,remedy:"trellis recover /x"}
              else null end)}' > "$ST_FILE"
}

@test "A4: FAILED and blocked attachment checks give one WARN line with the remedy, in both copies" {
  local hook
  status_fixture
  for hook in "$HOOK" "$CODEX_HOOK"; do
    write_session_status failed
    hookspath_ctx "$hook"
    [[ "$ctx" == *'Trellis attachment checks FAILED in this worktree (exclude)'*'restore the recorded exclude block'* ]] || { echo "$hook: $ctx"; false; }
    [ "$(printf '%s\n' "$ctx" | grep -c 'Trellis attachment checks')" -eq 1 ]
    write_session_status blocked-by-journal
    hookspath_ctx "$hook"
    [[ "$ctx" == *'Trellis attachment checks are blocked'*'trellis recover /x'* ]] || { echo "$hook: $ctx"; false; }
  done
}

# Session context reaches agents as instructions. A worker once ran
# `trellis doctor --fix` from the stale advisory against its brief (2026-10-19),
# so every remedy is introduced as an operator remedy, never as an imperative.
@test "every drift and attachment-check remedy is marked as an operator remedy, in both copies" {
  local hook state op='Operator remedy (report it; never run it yourself): '
  status_fixture
  for hook in "$HOOK" "$CODEX_HOOK"; do
    for state in failed blocked-by-journal pending stale; do
      case "$state" in
        stale) write_session_status ok 0 "$(printf '0%.0s' $(seq 64))" ;;
        *) write_session_status "$state" 7200 ;;
      esac
      hookspath_ctx "$hook"
      [ "$(printf '%s\n' "$ctx" | grep -c 'Trellis attachment checks')" -eq 1 ] || { echo "$hook $state: $ctx"; false; }
      [[ "$(printf '%s\n' "$ctx" | grep 'Trellis attachment checks')" == *"$op"* ]] || { echo "$hook $state: $ctx"; false; }
    done
    git -C "$PROJECT_DIR" config --local core.hooksPath "$HP_HOME/state/git-hooks/other"
    hookspath_ctx "$hook"
    [[ "$(printf '%s\n' "$ctx" | grep 'Trellis git hooks are not running')" == *"$op"'`trellis doctor --fix`'* ]] || { echo "$hook drift: $ctx"; false; }
    git -C "$PROJECT_DIR" config --local core.hooksPath "$HP_MANAGED"
  done
}

@test "A4: stale and long-PENDING checks warn; fresh PENDING, ok and a missing status stay silent" {
  status_fixture
  hookspath_ctx "$HOOK"
  [[ "$ctx" != *'Trellis attachment checks'* ]] || { echo "missing: $ctx"; false; }
  write_session_status ok
  hookspath_ctx "$HOOK"
  [[ "$ctx" != *'Trellis attachment checks'* ]] || { echo "ok: $ctx"; false; }
  write_session_status pending 30
  hookspath_ctx "$HOOK"
  [[ "$ctx" != *'Trellis attachment checks'* ]] || { echo "fresh pending: $ctx"; false; }
  write_session_status pending 7200
  hookspath_ctx "$HOOK"
  [[ "$ctx" == *'Trellis attachment checks have been pending for 120 min'*'`trellis doctor --fix`'* ]] || { echo "$ctx"; false; }
  write_session_status running 7200
  hookspath_ctx "$HOOK"
  [[ "$ctx" == *'Trellis attachment checks have been running for 120 min'* ]] || { echo "$ctx"; false; }
  write_session_status ok 0 "$(printf '0%.0s' $(seq 64))"
  hookspath_ctx "$HOOK"
  [[ "$ctx" == *'Trellis attachment checks are stale'*'`trellis doctor --fix`'* ]] || { echo "stale: $ctx"; false; }
}

@test "startup and resume keep the latest decision ahead of long history on both hosts" {
  local log hook ctx i
  log="$(ctx_log_path "$PROJECT_DIR")"
  mkdir -p "${log%/*}"
  printf '%1500s' '' | tr ' ' x > "$log"
  for i in $(seq 1 12); do
    printf -- '- 2026-12-18T10:00:%02dZ [scope] prior decision %02d %150s\n' "$i" "$i" ''
  done > "$PROJECT_DIR/decisions-log.md"
  printf -- '- 2026-12-18T11:00:00Z [scope] Local test only. Release withheld.\n' >> "$PROJECT_DIR/decisions-log.md"
  for hook in "$HOOK" "$CODEX_HOOK"; do
    for source in startup resume; do
      ctx="$(extract_ctx "$(printf '{"source":"%s"}' "$source" | bash "$hook")")"
      [[ "$ctx" == *'Local test only. Release withheld.'* ]] || { echo "$ctx"; return 1; }
      [[ "$ctx" == *'task-context v1:'* ]] || return 1
      [[ "$ctx" != *'Last 5 commits:'* ]] || return 1
      [[ "$ctx" == *'Branch:'* ]] || return 1
    done
  done
}

@test "an oversize decision stays whole on disk instead of becoming a partial instruction" {
  printf -- '- 2026-12-18T00:00:00Z [scope] Permit release %04000d only after approval.\n' 0 > "$PROJECT_DIR/decisions-log.md"
  local ctx
  ctx="$(extract_ctx "$(run_hook "$HOOK")")"
  [[ "$ctx" != *"Permit release"* && "$ctx" == *"Read decisions-log.md"* ]] || return 1
  [[ "$ctx" == *"task-context v1:"* ]] || return 1
}

@test "a symlink cannot supply decision text outside the project" {
  printf -- '- 2026-12-18T00:00:00Z [scope] External decision.\n' > "$BATS_TEST_TMPDIR/external"
  ln -s "$BATS_TEST_TMPDIR/external" "$PROJECT_DIR/decisions-log.md"
  local ctx
  ctx="$(extract_ctx "$(run_hook "$CODEX_HOOK")")"
  [[ "$ctx" != *"External decision"* && "$ctx" == *"task-context v1:"* ]] || return 1
}

# A repository can carry a link to any file this user can read, and session
# start shows the model what it reads, before any permission prompt.
@test "session start and compaction read no context file through a symlink (both hosts)" {
  local link hooks spec event name leaks="" outside="$BATS_TEST_TMPDIR/outside" log
  log="$(ctx_log_path "$PROJECT_DIR")"
  printf '# x\n## Branch\n%s\n## Unresolved OUTSIDE\n' "$(git -C "$PROJECT_DIR" rev-parse --abbrev-ref HEAD)" > "$outside"
  mkdir -p "$BATS_TEST_TMPDIR/dir/context-log"
  cp "$outside" "$BATS_TEST_TMPDIR/dir/audit-digest.md"
  cp "$outside" "$BATS_TEST_TMPDIR/dir/context-log/${log##*/}"
  for link in .claude/audit-digest.md "${log#"$PROJECT_DIR"/}" gotchas.md .claude/context-log .claude; do
    rm -rf "$PROJECT_DIR/.claude" "$PROJECT_DIR/gotchas.md"
    mkdir -p "$(dirname "$PROJECT_DIR/$link")"
    case "$link" in
      .claude) ln -s "$BATS_TEST_TMPDIR/dir" "$PROJECT_DIR/$link" ;;
      .claude/context-log) ln -s "$BATS_TEST_TMPDIR/dir/context-log" "$PROJECT_DIR/$link" ;;
      *) ln -s "$outside" "$PROJECT_DIR/$link" ;;
    esac
    for hooks in "$HOOKS_DIR" "$CODEX_HOOKS_DIR"; do
      for spec in startup:session-context compact:post-compact-context; do
        event="${spec%%:*}" name="${spec#*:}"
        run env CODEX_PROJECT_DIR="$PROJECT_DIR" bash "$hooks/$name.sh" <<<"{\"source\":\"$event\"}"
        [ "$status" -eq 0 ] || { echo "$hooks/$name.sh: $output"; return 1; }
        [[ "$output" != *OUTSIDE* ]] || leaks="$leaks${leaks:+$'\n'}$link ${hooks#"$TRELLIS_ROOT"/} $name"
      done
    done
  done
  [ -z "$leaks" ] || { printf 'read through a link:\n%s\n' "$leaks"; return 1; }
}

@test "plain context files are still read at session start and after compaction (both hosts)" {
  local hooks log
  log="$(ctx_log_path "$PROJECT_DIR")"
  mkdir -p "${log%/*}"
  printf '# Context log\nPLAIN_LOG\n' > "$log"
  printf 'PLAIN_DIGEST\n' > "$PROJECT_DIR/.claude/audit-digest.md"
  printf '## Unresolved PLAIN_GOTCHA\n' > "$PROJECT_DIR/gotchas.md"
  for hooks in "$HOOKS_DIR" "$CODEX_HOOKS_DIR"; do
    run env CODEX_PROJECT_DIR="$PROJECT_DIR" bash "$hooks/session-context.sh" <<<'{"source":"startup"}'
    [[ "$output" == *PLAIN_LOG* && "$output" == *PLAIN_DIGEST* && "$output" != *PLAIN_GOTCHA* ]] || { echo "$hooks: $output"; return 1; }
    run env CODEX_PROJECT_DIR="$PROJECT_DIR" bash "$hooks/post-compact-context.sh" <<<'{"source":"compact"}'
    [[ "$output" == *PLAIN_LOG* ]] || { echo "$hooks: $output"; return 1; }
  done
}

@test "decision: a bold bullet keeps its qualifier and rejects invalid dates and fenced examples" {
  decisions <<'DOC'
- **2026-06-05** Allow publication
  only after review.
- 2026-06-31 NOT-valid
~~~~
```
- 2026-07-01 NOT-a-decision
```
~~~~
DOC
  local ctx
  ctx="$(extract_ctx "$(run_hook "$HOOK")")"
  [[ "$ctx" == *'on record: 2026-06-05 '* && "$ctx" == *'only after review.'* && "$ctx" != *NOT-* ]] || false
}

@test "decision: a long multibyte bullet becomes a dated line pointer without a partial instruction" {
  { printf '# Log\n- 2026-06-01 Permit '; printf 'é%.0s' $(seq 1 420); printf ' only after review.\n'; } | decisions
  local ctx
  ctx="$(extract_ctx "$(run_hook "$HOOK")")"
  [[ "$ctx" == *'on record: 2026-06-01 '* && "$ctx" == *'Read decisions-log.md line 2'* ]] || false
  [[ "$ctx" != *Permit* && "$ctx" != *'Title only'* ]] || false
}

@test "decision: total budget overflow keeps the date and a pointer with the task summary" {
  local ctx
  printf -- '- 2026-06-01 Permit %0700d only after approval.\n' 0 | decisions
  # Leave room for the pointer, but not the complete entry.
  cat >"$BATS_TEST_TMPDIR/warning.sh" <<'WARN'
trellis_hookspath_drift_line() { printf 'Warning %01100d' 0; }
trellis_attach_status_line() { :; }
WARN
  ctx="$(bash -c '
    . "$1/lib/deps.sh"
    . "$1/lib/session-context-core.sh"
    trellis_session_context "$2" "" "$1/lib/task-context.sh" "" "$3"
  ' _ "$HOOKS_DIR" "$PROJECT_DIR" "$BATS_TEST_TMPDIR/warning.sh")"
  [[ "$ctx" == *'on record: 2026-06-01 '* && "$ctx" == *'Too long to show here. Read decisions-log.md before acting.'* ]] || false
  [[ "$ctx" != *Permit* && "$ctx" == *'task-context v1:'* ]] || false
}
