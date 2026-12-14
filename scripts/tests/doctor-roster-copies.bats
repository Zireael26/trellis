#!/usr/bin/env bats
# Owner direction 2026-12-07: roles.json is the single source of routing rules,
# so doctor warns when project instructions or project memory carry a copy of
# the roster. hc_roster_copies is read-only and prints a row only when it warns.

REPO_ROOT="$(CDPATH= cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
HEALTH_CHECKS="$REPO_ROOT/scripts/lib/health-checks.sh"

setup() {
  PROJ="$BATS_TEST_TMPDIR/work/my.project"
  FAKE_HOME="$BATS_TEST_TMPDIR/home"
  mkdir -p "$PROJ" "$FAKE_HOME"
  MEMORY="$FAKE_HOME/.claude/projects/$(printf '%s' "$PROJ" | sed 's/[^A-Za-z0-9]/-/g')/memory"
}

roster_copies() {
  run env -i HOME="$FAKE_HOME" PATH=/usr/bin:/bin /bin/bash --noprofile --norc -c \
    '. "$1"; hc_roster_copies "$2" "$3"' _ "$HEALTH_CHECKS" "${1:-$PROJ}" "$FAKE_HOME"
}

no_row() {
  [ "$status" -eq 0 ] || { echo "expected no row (0), got $status: $output"; false; }
  [ -z "$output" ] || { echo "expected no row: $output"; false; }
}

warns() {
  [ "$status" -eq 2 ] || { echo "expected WARN (2), got $status: $output"; false; }
  [[ "$output" == 'roster copies: '*"$1"* ]] || { echo "expected WARN naming '$1': $output"; false; }
  [[ "$output" == *'pointer to core-rules/references/model-routing.md'* ]] || false
}

@test "a project CLAUDE.md restating three roster pairs warns and counts the stale one" {
  cat > "$PROJ/CLAUDE.md" <<'EOF'
# Routing
- Workers: Ember high (muse-ember-1.1:high).
- Review: Opus high; fan-out haiku-xhigh.
- Bulk: Ember max.
EOF
  roster_copies
  warns 'CLAUDE.md (4 pairs, 1 not in the current roster)'
}

@test "lines that point at model-routing.md or roles.json never count" {
  cat > "$PROJ/AGENTS.md" <<'EOF'
Routing follows core-rules/references/model-routing.md (Opus high, Opus medium, Haiku xhigh).
The roster lives in roles.json: Sol xhigh foreman, Neon high reviewer.
EOF
  roster_copies
  no_row
}

@test "two pairs and effort-free model mentions stay below the threshold" {
  cat > "$PROJ/CLAUDE.md" <<'EOF'
Use Opus high for design and Haiku xhigh for log triage.
Claude Opus 5.5 at medium effort wrote this; Sol and Neon review it.
EOF
  roster_copies
  no_row
}

@test "a symlinked instruction file is skipped" {
  printf 'Ember high, Opus high, Haiku xhigh, Muse xhigh\n' > "$BATS_TEST_TMPDIR/shared.md"
  ln -s "$BATS_TEST_TMPDIR/shared.md" "$PROJ/CLAUDE.md"
  roster_copies
  no_row
}

@test "a roster copy in the project's Claude memory directory warns" {
  mkdir -p "$MEMORY"
  printf -- '- Pi routes: Ember high workers, Ember max review\n- Opus medium for fan-out\n' > "$MEMORY/reference_roster.md"
  printf -- '- [Roster](reference_roster.md) — see model-routing.md: Ember high, Opus high, Haiku xhigh\n' > "$MEMORY/MEMORY.md"
  roster_copies
  warns 'reference_roster.md (3 pairs, 1 not in the current roster)'
  [[ "$output" == *'~/.claude/projects/'* ]] || false
  [[ "$output" != *'MEMORY.md'* ]] || { echo "pointer-only index flagged: $output"; false; }
}

@test "capitalised effort columns and effort words in ordinary prose do not count" {
  cat > "$PROJ/CLAUDE.md" <<'EOF'
| Model | Cost |
|---|---|
| Opus | High |
| Sonnet | Medium |
| Haiku | Low |
Haiku (low cost), Sonnet (high throughput), Opus (max plan).
Opus 4 high-level design; my_sol high marks.
EOF
  roster_copies
  no_row
}

@test "a verbatim copy of model-routing.md's routing table warns" {
  awk '/^## Claude-family routing rule/{on=1; next} on&&/^## /{exit} on&&/^\| /' \
    "$REPO_ROOT/core-rules/references/model-routing.md" > "$PROJ/CLAUDE.md"
  grep -q '| opus | high |' "$PROJ/CLAUDE.md"
  roster_copies
  warns 'CLAUDE.md (4 pairs, 0 not in the current roster)'
}

@test "slash pairs warn" {
  printf 'Routes: opus/high, opus/medium, haiku/xhigh, sonnet/high.\n' > "$PROJ/AGENTS.md"
  roster_copies
  warns 'AGENTS.md (4 pairs, 0 not in the current roster)'
}

@test "parenthesised, bold and backticked pairs in .claude/CLAUDE.md warn" {
  mkdir -p "$PROJ/.claude"
  cat > "$PROJ/.claude/CLAUDE.md" <<'EOF'
- Opus (high) leads.
- **Haiku** `xhigh` for triage.
| `sonnet` | `high` |
- Bulk on Ember (high).
EOF
  roster_copies
  warns '.claude/CLAUDE.md (4 pairs, 1 not in the current roster)'
}

@test "a project path with a trailing slash still finds the memory copy and shows relative paths" {
  mkdir -p "$MEMORY"
  printf -- '- Ember high workers, Ember max review, Opus medium fan-out\n' > "$MEMORY/reference_roster.md"
  printf 'Opus high, Haiku xhigh, Sonnet high\n' > "$PROJ/CLAUDE.md"
  roster_copies "$PROJ/"
  warns 'CLAUDE.md (3 pairs, 0 not in the current roster)'
  [[ "$output" == 'roster copies: CLAUDE.md ('* ]] || { echo "project file not shown relative: $output"; false; }
  [[ "$output" == *'~/.claude/projects/'*'reference_roster.md (3 pairs'* ]] || { echo "memory copy missed: $output"; false; }
}

@test "the portable doctor runs the check per project" {
  run grep -n 'hc_roster_copies "\$root" "\$HOME"' "$REPO_ROOT/scripts/doctor.sh"
  [ "$status" -eq 0 ] || { echo "doctor.sh does not call hc_roster_copies"; false; }
}
