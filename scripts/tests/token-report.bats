#!/usr/bin/env bats
# Weekly token report: fixture transcripts for three harnesses, fixture repos
# with pinned commit dates, and exact token, cost and per-commit figures.

REPO_ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
REPORT="$REPO_ROOT/scripts/token-report.py"
NOW=2026-12-07T09:30:00Z

setup() {
  SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/token-report.XXXXXX")"
  SANDBOX="$(CDPATH='' cd "$SANDBOX" && pwd -P)"
  export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
  export TRELLIS_HOME="$SANDBOX/trellis"
  FHOME="$SANDBOX/home"
  ALPHA="$SANDBOX/projects/alpha"
  WT="$SANDBOX/wt/alpha-feature"
  OUT="$TRELLIS_HOME/reports/token-report"
  mkdir -p "$FHOME" "$ALPHA"

  # alpha: two commits inside the window (one also touches a lockfile), one
  # before it; a linked worktree of the same repository is listed as well.
  git -C "$ALPHA" init -q -b main
  commit_at() {
    GIT_AUTHOR_DATE="$1" GIT_COMMITTER_DATE="$1" git -C "$ALPHA" commit -q -m "$2"
  }
  printf 'a\n' > "$ALPHA/a.txt"; git -C "$ALPHA" add a.txt; commit_at 2026-11-20T12:00:00Z "feat: old"
  printf 'a\nb\nc\n' > "$ALPHA/a.txt"; git -C "$ALPHA" add a.txt; commit_at 2026-12-01T12:00:00Z "feat: one"
  printf 'x\ny\n' > "$ALPHA/uv.lock"; printf 'a\nc\n' > "$ALPHA/a.txt"; git -C "$ALPHA" add -A; commit_at 2026-12-03T12:00:00Z "fix: two"
  git -C "$ALPHA" worktree add -q -b feature "$WT"

  python3 - "$FHOME" "$ALPHA" "$WT" "$SANDBOX" <<'PY'
import json, os, sys
home, alpha, wt, sandbox = sys.argv[1:]

def put(path, rows):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        for r in rows:
            f.write((r if isinstance(r, str) else json.dumps(r)) + "\n")

def asst(ts, model, mid, usage, cwd=alpha, **extra):
    return {"type": "assistant", "timestamp": ts, "cwd": cwd, "requestId": "req-" + mid,
            "message": {"id": mid, "model": model, "usage": usage}, **extra}

proj = f"{home}/.claude/projects/-fixture"
opus = {"input_tokens": 1000, "cache_creation_input_tokens": 2000, "cache_read_input_tokens": 10000,
        "output_tokens": 500, "cache_creation": {"ephemeral_1h_input_tokens": 2000, "ephemeral_5m_input_tokens": 0}}
put(f"{proj}/s1.jsonl", [
    {"type": "user", "timestamp": "2026-12-01T09:59:00Z", "message": {"role": "user", "content": "build it"}},
    asst("2026-12-01T10:00:00Z", "claude-opus-5-5", "m1", opus),
    asst("2026-12-01T10:00:00Z", "claude-opus-5-5", "m1", opus),  # streamed duplicate
    asst("2026-11-29T10:00:00Z", "claude-opus-5-5", "m0", {"input_tokens": 999999, "output_tokens": 999999}),
    asst("2026-12-02T10:00:00Z", "claude-opus-4-8", "m2", {"input_tokens": 10, "output_tokens": 5}),
    asst("2026-12-02T10:01:00Z", "<synthetic>", "m3", {"input_tokens": 0, "output_tokens": 0}),
    "{not json",
])
put(f"{proj}/s2.jsonl", [
    {"type": "user", "timestamp": "2026-12-02T11:00:00Z",
     "message": {"role": "user", "content": "You are a code reviewer for a single turn's diff. Read the JSON"}},
    asst("2026-12-02T11:00:05Z", "claude-sonnet-5-5", "r1", {"input_tokens": 100, "cache_creation_input_tokens": 400,
                                                             "cache_read_input_tokens": 1000, "output_tokens": 200}),
])
put(f"{proj}/s1/subagents/agent-a.jsonl", [
    asst("2026-12-01T10:05:00Z", "claude-haiku-5-5", "h1", {"input_tokens": 200, "cache_creation_input_tokens": 800,
                                                            "cache_read_input_tokens": 4000, "output_tokens": 100},
         cwd=f"{sandbox}/projects/worktrees/beta/feat", isSidechain=True),
])
put(f"{home}/.codex/sessions/2026/12/01/rollout.jsonl", [
    {"type": "session_meta", "timestamp": "2026-11-29T08:00:00Z", "payload": {"cwd": alpha}},
    {"type": "turn_context", "timestamp": "2026-11-29T08:00:01Z", "payload": {"cwd": alpha, "model": "gpt-6.1-sol"}},
    {"type": "event_msg", "timestamp": "2026-11-29T08:10:00Z", "payload": {"type": "token_count", "info": {"total_token_usage":
        {"input_tokens": 1000, "cached_input_tokens": 400, "output_tokens": 100}}}},
    {"type": "event_msg", "timestamp": "2026-12-03T08:10:00Z", "payload": {"type": "token_count", "info": {"total_token_usage":
        {"input_tokens": 3000, "cached_input_tokens": 1400, "output_tokens": 600}}}},
])
put(f"{home}/.pi/agent/sessions/--fixture--/p1.jsonl", [
    {"type": "session", "timestamp": "2026-12-04T10:00:00Z", "cwd": wt},
    {"type": "message", "timestamp": "2026-12-04T10:00:01Z", "message": {"role": "assistant", "provider": "openai",
        "model": "gpt-x", "usage": {"input": 50, "output": 25, "cacheRead": 0, "cacheWrite": 0}}},
    {"type": "message", "timestamp": "2026-12-04T10:00:02Z", "message": {"role": "assistant", "provider": "anthropic",
        "model": "claude-haiku-5-5", "usage": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 1000, "cacheWrite1h": 1000}}},
])
PY
}

teardown() {
  if [ -n "${SANDBOX:-}" ] && [ -d "$SANDBOX" ]; then rm -rf "$SANDBOX"; fi
}

run_report() {
  run python3 "$REPORT" --home "$FHOME" --now "$NOW" --repo "$ALPHA" --repo "$WT" "$@"
}

# field KEY...: the JSON value at that path in this week's report.
field() {
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1]))
for k in sys.argv[2:]: d=d[k]
print(json.dumps(d))' "$OUT/2026-W49.json" "$@"
}

@test "writes the ISO-week report pair atomically under TRELLIS_HOME" {
  run_report
  [ "$status" -eq 0 ]
  [ -f "$OUT/2026-W49.json" ]
  [ -f "$OUT/2026-W49.md" ]
  [ -z "$(find "$OUT" -name '.*' -type f)" ]
  [ "$(field window since)" = '"2026-11-30T09:30:00Z"' ]
  grep -q '^# Token report 2026-W49$' "$OUT/2026-W49.md"
}

@test "claude: window, dedupe, synthetic skip and 1-hour cache-write pricing" {
  run_report
  [ "$status" -eq 0 ]
  [ "$(field harnesses claude input)" = 1310 ]
  [ "$(field harnesses claude cache_write)" = 3200 ]
  [ "$(field harnesses claude cache_read)" = 15000 ]
  [ "$(field harnesses claude output)" = 805 ]
  [ "$(field harnesses claude skipped_lines)" = 1 ]
  # opus 0.032 (1h writes at 8/M, not 5/M) + sonnet 0.0033 + haiku 0.00021
  [ "$(field harnesses claude cost_usd)" = 0.03551 ]
  [ "$(field models claude-opus-5-5 cost_usd)" = 0.032 ]
  # opus-4-8 has no list price: counted, never priced as zero.
  [ "$(field models claude-opus-4-8 cost_usd)" = null ]
  [ "$(field harnesses claude unpriced_tokens)" = 15 ]
  run field models '<synthetic>'
  [ "$status" -ne 0 ]
}

@test "claude cache hit rate, write share and subagent share" {
  run_report
  [ "$status" -eq 0 ]
  [ "$(field claude_cache hit_rate)" = 0.7688 ]
  [ "$(field claude_cache write_share)" = 0.164 ]
  [ "$(field claude_cache write_1h_share)" = 0.625 ]
  [ "$(field subagent total_tokens)" = 5100 ]
  [ "$(field subagent token_share)" = 0.251 ]
}

@test "codex counts only the growth of its cumulative total inside the window" {
  run_report
  [ "$status" -eq 0 ]
  [ "$(field harnesses codex input)" = 1000 ]
  [ "$(field harnesses codex cache_read)" = 1000 ]
  [ "$(field harnesses codex output)" = 500 ]
  [ "$(field harnesses codex cost_usd)" = null ]
  grep -q '^| codex | ok | 1 | 1,000 | 0 | 1,000 | 500 | unpriced | 2,500 |' "$OUT/2026-W49.md"
}

@test "pi prices anthropic 1-hour writes and leaves other providers unpriced" {
  run_report
  [ "$status" -eq 0 ]
  [ "$(field models anthropic/claude-haiku-5-5 cost_usd)" = 0.0002 ]
  [ "$(field models openai/gpt-x cost_usd)" = null ]
  [ "$(field harnesses pi unpriced_tokens)" = 75 ]
}

@test "projects: worktrees map to their repository and output per commit is exact" {
  run_report
  [ "$status" -eq 0 ]
  # alpha: claude 500+5+200, codex 500, pi 25 (pi ran in the linked worktree).
  [ "$(field projects alpha output_tokens)" = 1230 ]
  [ "$(field projects alpha commits)" = 2 ]
  [ "$(field projects alpha merges)" = 0 ]
  # +2 then -1 in a.txt; the lockfile's +2 is excluded.
  [ "$(field projects alpha ins)" = 2 ]
  [ "$(field projects alpha del)" = 1 ]
  [ "$(field projects alpha output_per_commit)" = 615 ]
  run field projects alpha-feature
  [ "$status" -ne 0 ]
  # beta has no repo given: tokens are reported, commits are unknown, not zero.
  [ "$(field projects beta output_tokens)" = 100 ]
  [ "$(field projects beta commits)" = null ]
  [ "$(field projects beta output_per_commit)" = null ]
}

@test "review-hook sessions are counted from the code-reviewer marker" {
  run_report
  [ "$status" -eq 0 ]
  [ "$(field review_hook sessions)" = 1 ]
  [ "$(field review_hook share_of_main_sessions)" = 0.5 ]
  [ "$(field review_hook output)" = 200 ]
  [ "$(field review_hook cost_usd)" = 0.0033 ]
}

@test "a missing harness is absent and an empty one is no-activity, never zero" {
  rm -rf "$FHOME/.codex"
  rm -rf "$FHOME/.pi/agent/sessions"/*
  run_report
  [ "$status" -eq 0 ]
  [ "$(field harnesses codex)" = '{"status": "absent"}' ]
  [ "$(field harnesses pi status)" = '"no-activity"' ]
  grep -q '^| codex | absent |' "$OUT/2026-W49.md"
}

@test "--repos-file adds repositories and --out-dir redirects output" {
  printf '# fleet\n%s\n' "$ALPHA" > "$SANDBOX/repos.txt"
  run python3 "$REPORT" --home "$FHOME" --now "$NOW" --repos-file "$SANDBOX/repos.txt" --out-dir "$SANDBOX/out"
  [ "$status" -eq 0 ]
  OUT="$SANDBOX/out"
  [ "$(field projects alpha commits)" = 2 ]
}

@test "usage errors exit 2 and write nothing" {
  run python3 "$REPORT" --home "$FHOME" --now yesterday
  [ "$status" -eq 2 ]
  run python3 "$REPORT" --home "$FHOME" --now "$NOW" --repos-file "$SANDBOX/missing.txt"
  [ "$status" -eq 2 ]
  [ ! -e "$OUT" ]
}

# The report calls no model, so its schedule is a LaunchAgent, never an agent
# turn: weekly, not at load, a release-independent script copy, a valid plist.
@test "the token-report LaunchAgent template is weekly, zero-cost and renders valid" {
  local template="$REPO_ROOT/core-rules/templates/org.trellis.token-report.plist"
  local rendered="$SANDBOX/token-report.plist"
  command -v /usr/bin/plutil >/dev/null 2>&1 || skip "plutil not available"
  /usr/bin/sed -e 's|__TRELLIS_HOME__|/fixture/trellis-home|g' \
    -e 's|__USER_HOME__|/fixture/user|g' \
    -e 's|__PYTHON3__|/usr/bin/python3|g' \
    "$template" > "$rendered"
  run /usr/bin/plutil -lint "$rendered"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  run /usr/libexec/PlistBuddy -c 'Print :StartCalendarInterval:Weekday' "$rendered"
  [ "$output" = 1 ]
  run /usr/libexec/PlistBuddy -c 'Print :RunAtLoad' "$rendered"
  [ "$output" = false ]
  run /usr/libexec/PlistBuddy -c 'Print :ProgramArguments:2' "$rendered"
  [ "$output" = /fixture/trellis-home/state/token-report/token-report.py ]
  run grep -E '<string>[^<]*(claude|codex|opencode|antigravity)[^<]*</string>' "$rendered"
  [ "$status" -eq 1 ] || { echo "model binary in plist: $output"; false; }
  grep -q 'budget_ceiling_usd 0' "$template"
  grep -q 'max_iterations 1' "$template"
  grep -q 'no_progress_iterations null' "$template"
  # The job runs from a release-independent copy under TRELLIS_HOME, never a checkout path.
  run grep -E '__TRELLIS_ROOT__|/[U]sers/|/[p]rojects/' "$template"
  [ "$status" -eq 1 ] || { echo "checkout path in plist: $output"; false; }
  # The arguments the template passes are ones the script accepts.
  run /usr/bin/python3 -I "$REPORT" --home "$FHOME" --trellis-home "$TRELLIS_HOME" --now "$NOW" --repos-file /dev/null
  [ "$status" -eq 0 ]
}

# jsonl PATH: write stdin, one JSON object per line, to PATH.
jsonl() {
  mkdir -p "$(dirname "$1")"
  cat > "$1"
}

@test "subagent cost share is null when subagent cost is partly or wholly unpriced" {
  rm -rf "$FHOME/.claude"
  P="$FHOME/.claude/projects/-f"
  jsonl "$P/main.jsonl" <<EOF
{"type": "assistant", "timestamp": "2026-12-01T10:00:00Z", "cwd": "$ALPHA", "requestId": "r-a1", "message": {"id": "a1", "model": "claude-opus-5-5", "usage": {"input_tokens": 1000000}}}
EOF
  jsonl "$P/main/subagents/agent-a.jsonl" <<EOF
{"type": "assistant", "timestamp": "2026-12-01T10:01:00Z", "cwd": "$ALPHA", "requestId": "r-b1", "message": {"id": "b1", "model": "claude-haiku-5-5", "usage": {"input_tokens": 1000000}}}
EOF
  run_report
  [ "$status" -eq 0 ]
  # Fully priced: $0.10 of $4.10.
  [ "$(field subagent cost_share)" = 0.0244 ]
  mv "$P/main/subagents/agent-a.jsonl" "$SANDBOX/agent-a.jsonl"
  jsonl "$P/main/subagents/agent-b.jsonl" <<EOF
{"type": "assistant", "timestamp": "2026-12-01T10:02:00Z", "cwd": "$ALPHA", "requestId": "r-b2", "message": {"id": "b2", "model": "claude-opus-4-8", "usage": {"input_tokens": 5100000}}}
EOF
  run_report
  [ "$status" -eq 0 ]
  # Every subagent token unpriced: no share, never 0%.
  [ "$(field subagent cost_share)" = null ]
  [ "$(field subagent unpriced_tokens)" = 5100000 ]
  grep -q '^- Cost share: n/a (Claude cost is partial: 5,100,000 subagent tokens unpriced)$' "$OUT/2026-W49.md"
  mv "$SANDBOX/agent-a.jsonl" "$P/main/subagents/agent-a.jsonl"
  run_report
  [ "$status" -eq 0 ]
  [ "$(field subagent cost_share)" = null ]
  # alpha: 5,100,000 unpriced claude, 2,500 codex and 75 pi tokens beside a priced $4.10.
  [ "$(field projects alpha cost_usd)" = 4.1002 ]
  [ "$(field projects alpha unpriced_tokens)" = 5102575 ]
  grep -q '^| alpha | .* | \$4.10 (partial: 5,102,575 unpriced tokens) | 5,102,575 |$' "$OUT/2026-W49.md"
}

@test "an absent Claude harness reports review-hook and subagent figures as null, never zero" {
  rm -rf "$FHOME/.claude"
  run_report
  [ "$status" -eq 0 ]
  [ "$(field harnesses claude)" = '{"status": "absent"}' ]
  [ "$(field subagent total_tokens)" = null ]
  [ "$(field review_hook status)" = '"absent"' ]
  [ "$(field review_hook sessions)" = null ]
  [ "$(field review_hook total_tokens)" = null ]
  [ "$(field review_hook cost_usd)" = null ]
  grep -q '^- n/a: no Claude transcripts (claude absent)$' "$OUT/2026-W49.md"
  # Nothing in the review-hook section reads as a measured zero.
  run sh -c 'sed -n "/^## Review-hook sessions/,\$p" "$1" | grep -E "Sessions: 0|Tokens: 0|\\\$0\\.00"' _ "$OUT/2026-W49.md"
  [ "$status" -eq 1 ]
}

@test "claude messages without message.id or requestId are each counted" {
  jsonl "$FHOME/.claude/projects/-fixture/s5.jsonl" <<EOF
{"type": "assistant", "timestamp": "2026-12-02T12:00:00Z", "cwd": "$ALPHA", "message": {"model": "claude-sonnet-5-5", "usage": {"output_tokens": 7}}}
{"type": "assistant", "timestamp": "2026-12-02T12:00:01Z", "cwd": "$ALPHA", "message": {"model": "claude-sonnet-5-5", "usage": {"output_tokens": 11}}}
EOF
  run_report
  [ "$status" -eq 0 ]
  [ "$(field harnesses claude output)" = 823 ]
}

@test "a main transcript with only sidechain messages in the window is not a main session" {
  jsonl "$FHOME/.claude/projects/-fixture/s3.jsonl" <<EOF
{"type": "assistant", "timestamp": "2026-12-02T12:00:00Z", "cwd": "$ALPHA", "isSidechain": true, "requestId": "r-x", "message": {"id": "x", "model": "claude-haiku-5-5", "usage": {"output_tokens": 3}}}
EOF
  run_report
  [ "$status" -eq 0 ]
  [ "$(field review_hook share_of_main_sessions)" = 0.5 ]
}

@test "a 1-hour cache write larger than the recorded total never prices negative" {
  jsonl "$FHOME/.pi/agent/sessions/--fixture--/p2.jsonl" <<EOF
{"type": "session", "timestamp": "2026-12-04T11:00:00Z", "cwd": "$ALPHA"}
{"type": "message", "timestamp": "2026-12-04T11:00:01Z", "message": {"role": "assistant", "provider": "anthropic", "model": "claude-haiku-5-5", "usage": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0, "cacheWrite1h": 1000}}}
EOF
  run_report
  [ "$status" -eq 0 ]
  # Two 1-hour writes of 1,000 at 0.20/M; a negative 5-minute part would give 0.000275.
  [ "$(field models anthropic/claude-haiku-5-5 cost_usd)" = 0.0004 ]
}

@test "prompt text, answers and secrets in transcripts never reach the report" {
  jsonl "$FHOME/.claude/projects/-fixture/s6.jsonl" <<EOF
{"type": "user", "timestamp": "2026-12-02T13:00:00Z", "cwd": "$ALPHA", "message": {"role": "user", "content": "PROMPT-SENTINEL-41 token sk-ant-api03-SECRETSENTINEL"}}
{"type": "assistant", "timestamp": "2026-12-02T13:00:05Z", "cwd": "$ALPHA", "requestId": "r-s", "message": {"id": "s", "model": "claude-opus-5-5", "content": [{"type": "text", "text": "ANSWER-SENTINEL-42"}], "usage": {"output_tokens": 1}}}
EOF
  jsonl "$FHOME/.pi/agent/sessions/--fixture--/p3.jsonl" <<EOF
{"type": "session", "timestamp": "2026-12-04T12:00:00Z", "cwd": "$ALPHA"}
{"type": "message", "timestamp": "2026-12-04T12:00:01Z", "message": {"role": "assistant", "provider": "openai", "model": "gpt-x", "content": [{"type": "text", "text": "PI-SENTINEL-43"}], "usage": {"input": 1, "output": 1}}}
EOF
  run_report --print
  [ "$status" -eq 0 ]
  [ "$(field harnesses claude output)" = 806 ]
  [[ "$output" != *SENTINEL* ]] || false
  run grep -rE 'SENTINEL|sk-ant' "$OUT"
  [ "$status" -eq 1 ] || { echo "leaked: $output"; false; }
}

@test "claude-opus-5-6 and claude-sonnet-5-6 transcripts are priced accurately" {
  jsonl "$FHOME/.claude/projects/-fixture/s-opus56.jsonl" <<EOF
{"type": "assistant", "timestamp": "2026-12-02T14:00:00Z", "cwd": "$ALPHA", "requestId": "r-o56", "message": {"id": "o56", "model": "claude-opus-5-6", "usage": {"input_tokens": 1000000, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 1000000, "output_tokens": 100000}}}
{"type": "assistant", "timestamp": "2026-12-02T14:05:00Z", "cwd": "$ALPHA", "requestId": "r-s56", "message": {"id": "s56", "model": "claude-sonnet-5-6", "usage": {"input_tokens": 1000000, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 1000000, "output_tokens": 100000}}}
{"type": "assistant", "timestamp": "2026-12-02T14:10:00Z", "cwd": "$ALPHA", "requestId": "r-o560", "message": {"id": "o560", "model": "claude-opus-5-60", "usage": {"input_tokens": 1000000, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0, "output_tokens": 100000}}}
EOF
  run_report
  [ "$status" -eq 0 ]
  # opus-5-6: 1M*4.0 + 1M*0.20 + 0.1M*20.0 = 6.20
  [ "$(field models claude-opus-5-6 cost_usd)" = 6.2 ]
  # sonnet-5-6: 1M*2.0 + 1M*0.10 + 0.1M*10.0 = 3.10
  [ "$(field models claude-sonnet-5-6 cost_usd)" = 3.1 ]
  # unknown model sharing a prefix must stay unpriced (null), not match opus-5-6
  [ "$(field models claude-opus-5-60 cost_usd)" = null ]
}
