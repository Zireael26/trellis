#!/usr/bin/env bats
# Tests for lib/code-reviewer.sh — the canonical reviewer ladder (rungs 1/2/3).
# Covers Phase 1 reviewer-core contract:
#   - ladder resolution (rung 1 operator override wins)
#   - rung 2 LLM path (happy + fail-open) via a stubbed `claude`
#   - rung 3 deterministic fallback (committed-secret critical; clean → empty)
#   - JSON-envelope AND raw-diff stdin shapes both accepted
#   - fail-open: ALWAYS exit 0, ALWAYS valid {"findings":[...]} JSON
#   - recursion guard (TRELLIS_REVIEW_IN_PROGRESS=1 skips the LLM rung)
#
# PORTABLE: no absolute machine paths (mirror-clean for the public template).
# Paths resolve from $BATS_TEST_DIRNAME via helpers.bash; temp stubs live under
# $BATS_TMPDIR. The real `claude` on the host PATH is NEVER invoked: rung-3
# tests force-skip the LLM rung with the recursion-guard sentinel, and rung-2
# tests shadow `claude` with a local stub via a prepended PATH dir.

load helpers

LIB="$HOOKS_DIR/lib/code-reviewer.sh"

# A diff line that trips the rung-3 AWS-key critical. AKIA + 16 chars (== the
# AKIA[0-9A-Z]{16} regex). The leading single '+' marks it as an ADDED line.
SECRET_DIFF='diff --git a/conf.py b/conf.py
--- a/conf.py
+++ b/conf.py
@@ -0,0 +1 @@
+aws_key = "AKIAIOSFODNN7EXAMPLE"'

# A clean added-line diff with no secrets / debuggers.
CLEAN_DIFF='diff --git a/app.py b/app.py
--- a/app.py
+++ b/app.py
@@ -0,0 +1 @@
+def add(a, b): return a + b'

# --- stub builders --------------------------------------------------------
# Write an executable `claude` stub into a fresh temp dir; echo that dir so the
# caller can prepend it to PATH. The stub IGNORES stdin/args and prints $1.
# Because main() gates rung 2 on `command -v claude` and run_with_timeout
# exec's `claude` (both PATH-resolved), a prepended stub dir shadows the real
# binary for both.
make_claude_stub() {
  local body="$1" dir
  dir="$(mktemp -d "$BATS_TMPDIR/claudestub.XXXXXX")"
  {
    printf '%s\n' '#!/usr/bin/env bash'
    printf '%s\n' 'cat >/dev/null 2>&1 || true'   # drain stdin like real claude
    printf '%s\n' "$body"
  } >"$dir/claude"
  chmod +x "$dir/claude"
  printf '%s' "$dir"
}

# Build a {diff, autonomy_level, decisions_log} envelope with jq so embedded
# newlines in the diff are escaped correctly.
make_envelope() {
  jq -nc --arg d "$1" '{diff: $d, autonomy_level: 3, decisions_log: ""}'
}

# Run the reviewer while keeping its visible degradation channel separate from
# the one-line stdout envelope. Sets status/output/stderr.
run_reviewer() {
  local input="$1" stderr_file
  stderr_file="$(mktemp "$BATS_TEST_TMPDIR/reviewer-stderr.XXXXXX")"
  if output="$(printf '%s' "$input" | bash "$LIB" 2>"$stderr_file")"; then
    status=0
  else
    status=$?
  fi
  stderr="$(cat "$stderr_file")"
  rm -f "$stderr_file"
}

# Write a reviewer stand-in that records execution before behaving like a hung
# child. The timeout-runner failure guards must reject it before this body runs.
make_hanging_reviewer() {
  local countfile="$1" stub
  stub="$(mktemp "$BATS_TEST_TMPDIR/hanging-reviewer.XXXXXX")"
  cat > "$stub" <<EOF
#!/usr/bin/env bash
printf x >> "$countfile"
# SAFETY: 2 s is the test-only uncapped-reviewer stand-in; the timeout setup guard must return before the stand-in starts.
sleep 2
EOF
  chmod +x "$stub"
  printf '%s' "$stub"
}

make_perl_free_bindir() {
  local out src cmd
  out="$(mktemp -d "$BATS_TEST_TMPDIR/perlfree.XXXXXX")"
  for cmd in bash sleep; do
    src="$(command -v "$cmd")"
    ln -s "$src" "$out/$cmd"
  done
  printf '%s' "$out"
}

# Assert $output is exactly one single-line JSON object with a .findings array.
# Prefer jq strict validation; fall back to a structural grep when jq is absent
# (the core itself is jq-optional, so the suite must not hard-require jq here).
assert_valid_findings() {
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$output" | jq -e '(type=="object") and (.findings|type=="array")' >/dev/null
  else
    # Structural fallback: leading '{', a "findings" key, an array bracket.
    printf '%s' "$output" | grep -Eq '^\{.*"findings"[[:space:]]*:[[:space:]]*\[.*\][[:space:]]*\}$'
  fi
  # $() already stripped the single trailing newline; internal newlines (a
  # multi-line / multi-value emission, contract violation) would make wc>0.
  [ "$(printf '%s' "$output" | wc -l | tr -d ' ')" -eq 0 ]
}

# =========================================================================
# Rung 1: operator override ($CODE_REVIEWER_CMD) wins.
# =========================================================================
@test "rung1: CODE_REVIEWER_CMD override is exec'd and its output returned" {
  stub_dir="$(mktemp -d "$BATS_TMPDIR/rev1.XXXXXX")"
  cat >"$stub_dir/myreviewer" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null 2>&1 || true
printf '%s\n' '{"findings":[{"severity":"minor","file":"x","line":7,"msg":"from-override","confidence":0.5}]}'
EOF
  chmod +x "$stub_dir/myreviewer"

  export CODE_REVIEWER_CMD="$stub_dir/myreviewer"
  run bash "$LIB" <<<"$SECRET_DIFF"
  unset CODE_REVIEWER_CMD
  rm -rf "$stub_dir"

  [ "$status" -eq 0 ]
  [[ "$output" == *'"from-override"'* ]] || { echo "$output"; false; }
  # Override won, so the rung-3 AWS-key critical must NOT appear.
  [[ "$output" != *"AWS access key"* ]] || { echo "$output"; false; }
  assert_valid_findings
}

# =========================================================================
# Rung 2: LLM happy path — stubbed claude emits valid findings, which are
# returned verbatim (NOT the rung-3 deterministic output). This is the only
# test that proves rung 2 actually executes + normalize_findings works: it
# feeds a CLEAN diff, so a fall-through to rung 3 would yield {"findings":[]}
# and the distinctive "from-llm-stub" assertion would fail.
# =========================================================================
@test "rung2: stubbed claude output is normalized and returned (clean diff)" {
  stub_path="$(make_claude_stub \
    "printf '%s\\n' '{\"findings\":[{\"severity\":\"minor\",\"file\":\"a.py\",\"line\":3,\"msg\":\"from-llm-stub\",\"confidence\":0.4}]}'")"

  PATH_BACKUP="$PATH"; export PATH="$stub_path:$PATH"
  run bash "$LIB" <<<"$(make_envelope "$CLEAN_DIFF")"
  export PATH="$PATH_BACKUP"; rm -rf "$stub_path"

  [ "$status" -eq 0 ]
  [[ "$output" == *'"from-llm-stub"'* ]] || { echo "$output"; false; }
  assert_valid_findings
}

# =========================================================================
# Rung 2 fail-open: garbage from claude → fall through to rung 3, still 0.
# (claude is NOT shadowed away; it runs, emits prose, normalize_findings
# rejects it, ladder degrades to the deterministic rung on the same input.)
# =========================================================================
@test "fail-open: garbage claude output visibly degrades and falls through to rung 3" {
  stub_path="$(make_claude_stub "printf '%s\\n' 'I am not JSON, just chatty prose.'")"

  PATH_BACKUP="$PATH"; export PATH="$stub_path:$PATH"
  run_reviewer "$SECRET_DIFF"
  export PATH="$PATH_BACKUP"; rm -rf "$stub_path"

  [ "$status" -eq 0 ]
  assert_valid_findings
  [ "$(printf '%s' "$output" | jq -r '.status')" = "degraded" ]
  [[ "$stderr" == *'code-reviewer: review degraded'* ]] || { echo "$stderr"; false; }
  # Fell through to rung 3 on the secret diff → the critical is recovered.
  [[ "$output" == *'"critical"'* ]] || { echo "$output"; false; }
  [[ "$output" == *"AWS access key"* ]] || false
}

@test "fail-open: claude nonzero visibly degrades to rung 3 with valid JSON" {
  stub_path="$(make_claude_stub "exit 7")"

  PATH_BACKUP="$PATH"; export PATH="$stub_path:$PATH"
  run_reviewer "$CLEAN_DIFF"
  export PATH="$PATH_BACKUP"; rm -rf "$stub_path"

  [ "$status" -eq 0 ]
  assert_valid_findings
  [ "$(printf '%s' "$output" | jq -r '.status')" = "degraded" ]
  [[ "$stderr" == *'code-reviewer: review degraded'* ]] || { echo "$stderr"; false; }
  [ "$(printf '%s' "$output" | jq -c '.findings')" = '[]' ]
}

@test "timeout runner: Perl unavailable never starts an uncapped reviewer" {
  COUNT="$BATS_TEST_TMPDIR/perl-missing.count"; : > "$COUNT"
  reviewer="$(make_hanging_reviewer "$COUNT")"
  perlfree="$(make_perl_free_bindir)"

  # SAFETY: 1 s is a test-only ceiling; the missing-Perl setup guard must return before the uncapped-reviewer stand-in starts.
  run bash -c 'PATH="$2"; source "$1"; run_with_timeout 1 "$3"' _ "$LIB" "$perlfree" "$reviewer"

  [ "$status" -ne 0 ]
  [ ! -s "$COUNT" ]
  [[ "$output" == *'code-reviewer: review degraded'* ]] || { echo "$output"; false; }
  [[ "$output" == *'Perl'* ]] || { echo "$output"; false; }
}

@test "timeout runner: Perl fork failure never starts an uncapped reviewer" {
  COUNT="$BATS_TEST_TMPDIR/perl-fork.count"; : > "$COUNT"
  reviewer="$(make_hanging_reviewer "$COUNT")"
  perl_hook_dir="$(mktemp -d "$BATS_TEST_TMPDIR/perl-hook.XXXXXX")"
  cat > "$perl_hook_dir/NoFork.pm" <<'EOF'
package NoFork;
sub import { *CORE::GLOBAL::fork = sub { $! = 11; return undef }; }
1;
EOF

  # SAFETY: 1 s is a test-only ceiling; the fork-failure setup guard must return before the uncapped-reviewer stand-in starts.
  PERL5LIB="$perl_hook_dir" PERL5OPT=-MNoFork \
    run bash -c 'source "$1"; run_with_timeout 1 "$2"' _ "$LIB" "$reviewer"

  [ "$status" -ne 0 ]
  [ ! -s "$COUNT" ]
  [[ "$output" == *'code-reviewer: review degraded'* ]] || { echo "$output"; false; }
  [[ "$output" == *'fork'* ]] || { echo "$output"; false; }
}

# =========================================================================
# Rung 3: deterministic fallback. Force-skip the LLM rung with the sentinel
# (most robust — independent of whether a real `claude` is on PATH).
# =========================================================================
@test "143-stop deterministic checks survive early matches in large diffs under pipefail" {
  local kind file="$BATS_TEST_TMPDIR/large.diff"
  for kind in aws pem debugger; do
    case "$kind" in
      aws) printf '+aws_key = "AKIAIOSFODNN7EXAMPLE"\n' > "$file" ;;
      pem) printf '+-----BEGIN PRIVATE KEY-----\n' > "$file" ;;
      debugger) printf '+debugger;\n' > "$file" ;;
    esac
    awk 'BEGIN { for (i=0; i<4000; i++) print "+abcdefghijklmnopqrstuvwxyz0123456789" }' >> "$file"
    run bash -c 'source "$1"; set -o pipefail; deterministic_review < "$2"' _ "$LIB" "$file"
    [ "$status" -eq 0 ]
    case "$kind" in
      aws) [[ "$output" == *'AWS access key'* ]] ;;
      pem) [[ "$output" == *'Private key (PEM)'* ]] ;;
      debugger) [[ "$output" == *'Left-in debugger'* ]] ;;
    esac
    # Exercise the executed ladder too, where it enables pipefail itself.
    run env TRELLIS_REVIEW_IN_PROGRESS=1 bash "$LIB" < "$file"
    [ "$status" -eq 0 ]
    case "$kind" in
      aws) [[ "$output" == *'AWS access key'* ]] ;;
      pem) [[ "$output" == *'Private key (PEM)'* ]] ;;
      debugger) [[ "$output" == *'Left-in debugger'* ]] ;;
    esac
  done
  awk 'BEGIN { for (i=0; i<4000; i++) print "+ordinary source line" }' > "$file"
  run bash -c 'source "$1"; set -o pipefail; deterministic_review < "$2"' _ "$LIB" "$file"
  [ "$status" -eq 0 ]
  [ "$output" = '{"findings":[]}' ]
}

@test "143-stop literal filtering is scoped to each secret value, not the whole line" {
  local line
  for line in '+password = "hunter2" # TODO rotate' \
              '+password = "hunter2"; other = process.env.X' \
              '+password = "REPLACE_ME"; token = "hunter2"' \
              '+password = "hunter2" # <example>'; do
    run bash -c 'source "$1"; set -o pipefail; deterministic_review <<< "$2"' _ "$LIB" "$line"
    [ "$status" -eq 0 ]
    [[ "$output" == *'"severity":"critical"'* ]] || { echo "$line: $output"; false; }
  done
  for line in '+password = "REPLACE_ME" # TODO rotate' \
              '+password = "${SECRET}"' '+api_key = process.env.KEY' '+token = ""'; do
    run bash -c 'source "$1"; set -o pipefail; deterministic_review <<< "$2"' _ "$LIB" "$line"
    [ "$status" -eq 0 ]
    [ "$output" = '{"findings":[]}' ] || { echo "$line: $output"; false; }
  done
}

@test "rung3: planted AWS key in diff → critical finding (sentinel-forced)" {
  export TRELLIS_REVIEW_IN_PROGRESS=1
  run bash "$LIB" <<<"$SECRET_DIFF"
  unset TRELLIS_REVIEW_IN_PROGRESS

  [ "$status" -eq 0 ]
  assert_valid_findings
  [[ "$output" == *'"severity":"critical"'* ]] || { echo "$output"; false; }
  [[ "$output" == *"AWS access key"* ]] || false
}

@test "rung3: clean diff (no secrets) → {\"findings\":[]}" {
  export TRELLIS_REVIEW_IN_PROGRESS=1
  run bash "$LIB" <<<"$CLEAN_DIFF"
  unset TRELLIS_REVIEW_IN_PROGRESS

  [ "$status" -eq 0 ]
  [ "$output" = '{"findings":[]}' ]
  assert_valid_findings
}

# =========================================================================
# Rung 3 PRECISION (the E1 review fix). A credential-named key is critical ONLY
# when assigned a QUOTED, non-empty, non-placeholder LITERAL. Unquoted TYPE
# ANNOTATIONS / struct / GraphQL fields, env-var refs, and empty/placeholder
# values must NOT trip a (false) critical — rung 3 is the SOLE reviewer when
# claude is absent, so a false critical is a false hard-block.
# =========================================================================
@test "rung3 precision: quoted credential literal → critical" {
  export TRELLIS_REVIEW_IN_PROGRESS=1
  run bash "$LIB" <<<'+password = "hunter2"'
  unset TRELLIS_REVIEW_IN_PROGRESS
  [ "$status" -eq 0 ]
  assert_valid_findings
  [[ "$output" == *'"severity":"critical"'* ]] || false
}

@test "rung3 precision: unquoted type annotations / struct fields → NOT critical" {
  export TRELLIS_REVIEW_IN_PROGRESS=1
  for line in '+  password: string' '+def login(password: str):' '+  apiKey: ApiKey' '+  api_key: String,' '+  password: String!'; do
    run bash "$LIB" <<<"$line"
    [ "$status" -eq 0 ]
    [ "$output" = '{"findings":[]}' ] || { echo "FALSE CRITICAL on: $line -> $output"; return 1; }
  done
}

@test "rung3 precision: empty / placeholder / env-ref values → NOT critical" {
  export TRELLIS_REVIEW_IN_PROGRESS=1
  for line in '+password = ""' '+password = "REPLACE_ME"' '+token = "${SECRET}"' '+api_key = process.env.KEY'; do
    run bash "$LIB" <<<"$line"
    [ "$status" -eq 0 ]
    [ "$output" = '{"findings":[]}' ] || { echo "FALSE CRITICAL on: $line -> $output"; return 1; }
  done
}

# =========================================================================
# stdin contract: both envelope shapes accepted at rung 3.
# =========================================================================
@test "envelope: JSON {diff,autonomy_level,decisions_log} stdin is accepted" {
  export TRELLIS_REVIEW_IN_PROGRESS=1
  run bash "$LIB" <<<"$(make_envelope "$SECRET_DIFF")"
  unset TRELLIS_REVIEW_IN_PROGRESS

  [ "$status" -eq 0 ]
  assert_valid_findings
  # The .diff inside the envelope is extracted and scanned → key is found.
  [[ "$output" == *'"critical"'* ]] || { echo "$output"; false; }
  [[ "$output" == *"AWS access key"* ]] || false
}

@test "envelope: raw-diff (non-JSON) stdin is accepted" {
  export TRELLIS_REVIEW_IN_PROGRESS=1
  run bash "$LIB" <<<"$SECRET_DIFF"
  unset TRELLIS_REVIEW_IN_PROGRESS

  [ "$status" -eq 0 ]
  assert_valid_findings
  [[ "$output" == *'"critical"'* ]] || false
}

@test "envelope: clean JSON envelope → empty findings" {
  export TRELLIS_REVIEW_IN_PROGRESS=1
  run bash "$LIB" <<<"$(make_envelope "$CLEAN_DIFF")"
  unset TRELLIS_REVIEW_IN_PROGRESS

  [ "$status" -eq 0 ]
  [ "$output" = '{"findings":[]}' ]
}

# =========================================================================
# Recursion guard: with the sentinel set, the LLM rung is skipped even when a
# `claude` stub that WOULD have emitted findings is on PATH. Proof: the stub's
# distinctive payload must be ABSENT (the deterministic rung ran instead).
# =========================================================================
@test "recursion-guard: TRELLIS_REVIEW_IN_PROGRESS=1 skips the LLM rung" {
  stub_path="$(make_claude_stub \
    "printf '%s\\n' '{\"findings\":[{\"severity\":\"critical\",\"file\":\"z\",\"line\":1,\"msg\":\"from-llm-stub\",\"confidence\":0.9}]}'")"

  PATH_BACKUP="$PATH"; export PATH="$stub_path:$PATH"
  export TRELLIS_REVIEW_IN_PROGRESS=1
  run bash "$LIB" <<<"$CLEAN_DIFF"
  unset TRELLIS_REVIEW_IN_PROGRESS
  export PATH="$PATH_BACKUP"; rm -rf "$stub_path"

  [ "$status" -eq 0 ]
  # LLM rung skipped → stub payload never appears; deterministic rung on a
  # clean diff yields the empty verdict.
  [[ "$output" != *"from-llm-stub"* ]] || { echo "$output"; false; }
  [ "$output" = '{"findings":[]}' ]
}

# =========================================================================
# hc cross-family path: never fall through to same-family Claude.
# =========================================================================
@test "hc: an hc terminal skips the claude rung (no Anthropic fallback)" {
  local claude_count="$BATS_TEST_TMPDIR/claude.count" pi_count="$BATS_TEST_TMPDIR/pi.count"
  stub_path="$(make_claude_stub \
    "printf x >> '$claude_count'; printf '%s\\n' '{\"findings\":[{\"severity\":\"minor\",\"file\":\"a.py\",\"line\":3,\"msg\":\"from-llm-stub\",\"confidence\":0.4}]}'")"
  printf '#!/usr/bin/env bash\nprintf x >> "%s"\n' "$pi_count" > "$stub_path/pi"
  chmod +x "$stub_path/pi"
  local private_home="$BATS_TEST_TMPDIR/hc-home"
  mkdir -m 700 "$private_home"
  [ ! -e "$private_home/.trellis/state/roles-resolved.json" ]

  PATH_BACKUP="$PATH"; export PATH="$stub_path:$PATH"
  unset CODE_REVIEWER_CMD
  HOME="$private_home" \
    HC_SCOPE=fixture-scope HC_TERMINAL_ID=fixture-terminal \
    run_reviewer "$CLEAN_DIFF"
  export PATH="$PATH_BACKUP"; rm -rf "$stub_path"

  [ "$status" -eq 0 ]
  [[ "$output" != *"from-llm-stub"* ]] || { echo "$output"; false; }
  [ "$output" = '{"status":"degraded","findings":[]}' ]
  assert_valid_findings
  [ "$stderr" = 'code-reviewer: deciding artifact is unavailable or invalid; deterministic fallback applies' ] || { echo "$stderr"; false; }
  [ ! -e "$claude_count" ]
  [ ! -e "$pi_count" ]
}

# =========================================================================
# Direct unit test of the pure rung-3 function. Run in a subshell (bash -c) as
# defence-in-depth; the file applies `set -euo pipefail` only inside its
# run-as-main guard, so sourcing it does not contaminate the bats shell.
# =========================================================================
@test "unit: deterministic_review (sourced) flags planted AWS key" {
  run bash -c 'source "$1"; printf "%s" "$2" | deterministic_review' _ "$LIB" "$SECRET_DIFF"
  [ "$status" -eq 0 ]
  [[ "$output" == *'"severity":"critical"'* ]] || { echo "$output"; false; }
  assert_valid_findings
}

@test "unit: deterministic_review (sourced) on empty stdin → empty findings" {
  run bash -c 'source "$1"; printf "%s" "" | deterministic_review' _ "$LIB"
  [ "$status" -eq 0 ]
  [ "$output" = '{"findings":[]}' ]
}

# =========================================================================
# Deciding-artifact readers must not import repo-cwd code. The hook cd's to
# the repo under review before invoking this ladder, so a stdin python
# reader without -I would import a repo-root json.py as the user.
# =========================================================================
@test "python isolation: repo-root json.py shadow does not run in deciding readers" {
  local repo="$BATS_TEST_TMPDIR/pyiso-repo" home="$BATS_TEST_TMPDIR/pyiso-home" ran="$BATS_TEST_TMPDIR/shadow-ran"
  mkdir -p "$repo" "$home/releases/rel-1/payload/core-rules/skills/herdr-foreman"
  # The shadow leaves a file, so its run cannot hide behind a handled error or
  # be mistaken for text in a random temporary path.
  printf 'open(%s, "w").close()\nraise SystemExit(99)\n' "'$ran'" > "$repo/json.py"
  printf '{"active_cli_release":"rel-1"}\n' > "$home/config.json"
  printf '{}\n' > "$home/releases/rel-1/payload/core-rules/skills/herdr-foreman/roles.json"
  run bash -c 'cd "$0" && unset PYTHONPATH && export TRELLIS_HOME="$1" && source "$2" && reviewer_roles_config' "$repo" "$home" "$LIB"
  [ "$status" -eq 0 ] || { echo "status=$status output=$output"; false; }
  home="$(cd "$home" && pwd -P)"
  [ "$output" = "$home/releases/rel-1/payload/core-rules/skills/herdr-foreman/roles.json" ] || { echo "$output"; false; }
  [ ! -e "$ran" ] || { echo "the repo-root json.py shadow ran"; false; }
  # Not vacuous: the same shadow does run for a reader without -I.
  run bash -c 'cd "$1" && printf "import json\n" | python3 -' _ "$repo"
  [ -e "$ran" ] || { echo "control reader did not import the shadow: $output"; false; }
}

# =========================================================================
# Rung-2b routing (core-rules/hooks.md § Reviewer ladder): Haiku xhigh for a
# payload of at most 5 file sections and 400 changed lines, Opus medium above
# either ceiling. Each file's first changed row is a removed "-- note" line,
# which renders as "--- note": counting it as a header, or the real ---/+++
# headers as changes, moves the 400-line boundary and fails these cases.
# =========================================================================
make_sized_diff() {
  local f i
  for f in $(seq 1 "$1"); do
    printf 'diff --git a/f%s.sql b/f%s.sql\n--- a/f%s.sql\n+++ b/f%s.sql\n@@ -1 +1,%s @@\n--- note\n' \
      "$f" "$f" "$f" "$f" "$(($2 - 1))"
    for i in $(seq 2 "$2"); do printf '+row %s\n' "$i"; done
  done
}

route_of() {
  bash -c 'source "$1"; printf "%s" "$2" | review_route' _ "$LIB" "$(make_sized_diff "$1" "$2")"
}

@test "route: diff at both Haiku ceilings (5 files, 400 lines) routes to Haiku xhigh" {
  [ "$(route_of 5 80)" = "haiku xhigh" ]
  [ "$(route_of 3 2)" = "haiku xhigh" ]
}

@test "route: one line or one file over the ceiling routes to Opus medium" {
  [ "$(route_of 1 401)" = "opus medium" ]
  [ "$(route_of 6 1)" = "opus medium" ]
}

@test "route: REVIEW_HAIKU_MAX_* override the ceilings; invalid values keep the defaults" {
  [ "$(REVIEW_HAIKU_MAX_FILES=2 route_of 3 1)" = "opus medium" ]
  [ "$(REVIEW_HAIKU_MAX_LINES=1000 route_of 1 401)" = "haiku xhigh" ]
  [ "$(REVIEW_HAIKU_MAX_FILES=x REVIEW_HAIKU_MAX_LINES=-1 route_of 5 80)" = "haiku xhigh" ]
}

@test "route: rung 2b passes the routed model, effort and budget to claude" {
  local dir="$BATS_TEST_TMPDIR/routestub" args
  mkdir -p "$dir"
  cat > "$dir/claude" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
printf '%s ' "$@" > "$CLAUDE_ARGS"
printf '%s\n' '{"findings":[]}'
EOF
  chmod +x "$dir/claude"
  export CLAUDE_ARGS="$BATS_TEST_TMPDIR/claude.args"
  PATH="$dir:$PATH" run_reviewer "$(make_envelope "$(make_sized_diff 3 10)")"
  [ "$status" -eq 0 ] && [ "$output" = '{"status":"completed","findings":[]}' ] || false
  args="$(cat "$CLAUDE_ARGS")"
  [[ "$args" == *"--model haiku --effort xhigh "* ]] || { echo "$args"; false; }
  [[ "$args" == *"--max-budget-usd 0.50 "* ]] || { echo "$args"; false; }
  PATH="$dir:$PATH" run_reviewer "$(make_envelope "$(make_sized_diff 2 250)")"
  args="$(cat "$CLAUDE_ARGS")"
  [[ "$args" == *"--model opus --effort medium "* ]] || { echo "$args"; false; }
  [[ "$args" == *"--max-budget-usd 1.00 "* ]] || { echo "$args"; false; }
}

# Fix round 1 (Neon review). A raw diff with a non-UTF-8 byte must not abort
# BSD awk under a UTF-8 locale (which handed claude an empty --model/--effort);
# a non-empty payload with no diff sections (a jq-less JSON envelope) must not
# route to Haiku; and any failed route must fail safe to Opus medium.
@test "route: a non-UTF-8 diff byte under a UTF-8 locale still reaches claude with a routed model" {
  local dir="$BATS_TEST_TMPDIR/latin1stub" args
  mkdir -p "$dir"
  cat > "$dir/claude" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
printf '%s ' "$@" > "$CLAUDE_ARGS"
printf '%s\n' '{"findings":[]}'
EOF
  chmod +x "$dir/claude"
  export CLAUDE_ARGS="$BATS_TEST_TMPDIR/claude.args"
  LC_ALL=en_US.UTF-8 PATH="$dir:$PATH" run_reviewer "$(printf 'diff --git a/x.py b/x.py\n--- a/x.py\n+++ b/x.py\n@@ -0,0 +1 @@\n+x = "caf\351"\n')"
  [ "$status" -eq 0 ] || { echo "status=$status stderr=$stderr"; false; }
  [[ "$stderr" != *towc* ]] || { echo "$stderr"; false; }
  args="$(cat "$CLAUDE_ARGS")"
  [[ "$args" == *"--model haiku --effort xhigh "* ]] || { echo "$args"; false; }
}

@test "route: a non-empty payload with no diff sections fails safe to Opus medium" {
  local envelope
  envelope="$(make_envelope "$(make_sized_diff 10 50)")"
  [ "$(bash -c 'source "$1"; printf "%s" "$2" | review_route' _ "$LIB" "$envelope")" = "opus medium" ]
  [ "$(bash -c 'source "$1"; printf "not a diff\n" | review_route' _ "$LIB")" = "opus medium" ]
}

@test "route: a failed review_route falls back to Opus medium with the \$1.00 cap" {
  local dir="$BATS_TEST_TMPDIR/failroute" args
  mkdir -p "$dir"
  cat > "$dir/claude" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
printf '%s ' "$@" > "$CLAUDE_ARGS"
printf '%s\n' '{"findings":[]}'
EOF
  chmod +x "$dir/claude"
  export CLAUDE_ARGS="$BATS_TEST_TMPDIR/claude.args"
  run env PATH="$dir:$PATH" bash -c 'source "$1"; review_route() { cat >/dev/null; return 2; }; llm_review "$2"' _ "$LIB" "$(make_envelope "$(make_sized_diff 1 2)")"
  [ "$status" -eq 0 ] || { echo "status=$status output=$output"; false; }
  args="$(cat "$CLAUDE_ARGS")"
  [[ "$args" == *"--model opus --effort medium "* ]] || { echo "$args"; false; }
  [[ "$args" == *"--max-budget-usd 1.00 "* ]] || { echo "$args"; false; }
}
