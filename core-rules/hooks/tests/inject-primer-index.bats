#!/usr/bin/env bats
# inject-primer-index.bats — library and on-demand `/primer-check` coverage for
# core-rules/hooks/lib/inject-primer-index-core.sh.

load helpers

setup() {
  export TRELLIS_ROOT="${HOOKS_DIR%/core-rules/hooks}"
  setup_project_dir
  CORE="$HOOKS_DIR/lib/inject-primer-index-core.sh"
  CLAUDE_DEPS="$HOOKS_DIR/lib/deps.sh"
  CODEX_DEPS="$CODEX_HOOKS_DIR/lib/deps.sh"
}

teardown() {
  teardown_project_dir
}

run_core_claude() {
  local payload='{"source":"startup"}'
  [ "$#" -eq 0 ] || payload="$1"
  run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash "$CORE" "$CLAUDE_DEPS" claude <<< "$payload"
}

run_core_codex() {
  local payload='{"source":"startup"}'
  [ "$#" -eq 0 ] || payload="$1"
  run env CODEX_PROJECT_DIR="$PROJECT_DIR" CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash "$CORE" "$CODEX_DEPS" codex <<< "$payload"
}

@test "SessionStart inject-primer-index.sh wrappers are removed while the core library remains" {
  [ ! -e "$HOOKS_DIR/inject-primer-index.sh" ]
  [ ! -e "$CODEX_HOOKS_DIR/inject-primer-index.sh" ]
  [ -f "$CORE" ]
}

@test "codex-only attachment loads its manifest-rendered agents primer index" {
  mkdir -p "$PROJECT_DIR/.agents/primers"
  printf '%s\n' '- [native](./native.md) — native primer' > "$PROJECT_DIR/.agents/primers/INDEX.md"
  printf '%s\n' '# Native primer' > "$PROJECT_DIR/.agents/primers/native.md"
  run env CODEX_PROJECT_DIR="$PROJECT_DIR" bash "$CORE" "$CODEX_DEPS" codex <<< '{"source":"startup"}'
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.hookSpecificOutput.hookEventName == "SessionStart" and (.hookSpecificOutput.additionalContext | contains("native"))'
  if grep -q MISSING_FILE <<< "$output"; then false; fi
}

@test "codex keeps existing shared primer authority when both indices exist" {
  mkdir -p "$PROJECT_DIR/.agents/primers" "$PROJECT_DIR/.claude/primers"
  printf '%s\n' '- [native](./native.md)' > "$PROJECT_DIR/.agents/primers/INDEX.md"
  printf '%s\n' '- [shared](./shared.md)' > "$PROJECT_DIR/.claude/primers/INDEX.md"
  printf '%s\n' '# Shared primer' > "$PROJECT_DIR/.claude/primers/shared.md"
  run env CODEX_PROJECT_DIR="$PROJECT_DIR" bash "$CORE" "$CODEX_DEPS" codex <<< '{"source":"startup"}'
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.hookSpecificOutput.additionalContext | contains("shared") and (contains("native") | not)'
}

@test "v031: skips silently when INDEX.md absent" {
  run_core_claude
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "v031: emits FRESH for a primer pinned to HEAD" {
  mkdir -p "$PROJECT_DIR/.claude/primers"
  echo "hello" > "$PROJECT_DIR/foo.txt"
  ( cd "$PROJECT_DIR" && git add foo.txt && git commit -q -m "seed" )
  SHA=$( cd "$PROJECT_DIR" && git rev-parse HEAD )

  cat > "$PROJECT_DIR/.claude/primers/INDEX.md" <<EOF
- [foo](./foo.md) — sample
EOF

  cat > "$PROJECT_DIR/.claude/primers/foo.md" <<EOF
---
slug: foo
pinned_to: $SHA
---
## Entry points
- \`foo.txt\`
EOF

  run_core_claude
  [ "$status" -eq 0 ]
  [[ "$output" == *"foo — FRESH"* ]] || false
}

@test "C04: fast index mode marks differing entry points CHANGED without counting commits (both harnesses)" {
  local harness deps
  mkdir -p "$PROJECT_DIR/.claude/primers"
  echo "v1" > "$PROJECT_DIR/foo.txt"
  ( cd "$PROJECT_DIR" && git add foo.txt && git commit -q -m "seed" )
  SHA=$( cd "$PROJECT_DIR" && git rev-parse HEAD )

  for i in $(seq 2 13); do
    echo "v$i" > "$PROJECT_DIR/foo.txt"
    ( cd "$PROJECT_DIR" && git add foo.txt && git commit -q -m "bump $i" )
  done

  cat > "$PROJECT_DIR/.claude/primers/INDEX.md" <<EOF
- [foo](./foo.md) — sample
EOF
  cat > "$PROJECT_DIR/.claude/primers/foo.md" <<EOF
---
slug: foo
pinned_to: $SHA
---
## Entry points
- \`foo.txt\`
EOF

  for harness in claude codex; do
    deps="$CLAUDE_DEPS"
    [ "$harness" = claude ] || deps="$CODEX_DEPS"
    run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" bash "$CORE" "$deps" "$harness" <<< '{"source":"startup"}'
    [ "$status" -eq 0 ]
    [[ "$output" == *"foo — CHANGED"* ]] || { echo "$harness: $output"; false; }
    [[ "$output" == *"/primer-check"* ]] || { echo "$harness: $output"; false; }
    [[ "$output" != *"STALE"* && "$output" != *"WARM"* && "$output" != *"commits"* ]] || { echo "$harness still counts commits: $output"; false; }
  done
}

@test "C04: entry points churned and restored to the pinned content stay FRESH" {
  mkdir -p "$PROJECT_DIR/.claude/primers"
  echo "v1" > "$PROJECT_DIR/foo.txt"
  ( cd "$PROJECT_DIR" && git add foo.txt && git commit -q -m "seed" )
  SHA=$( cd "$PROJECT_DIR" && git rev-parse HEAD )
  echo "v2" > "$PROJECT_DIR/foo.txt"
  ( cd "$PROJECT_DIR" && git add foo.txt && git commit -q -m "churn" )
  echo "v1" > "$PROJECT_DIR/foo.txt"
  ( cd "$PROJECT_DIR" && git add foo.txt && git commit -q -m "restore" )

  cat > "$PROJECT_DIR/.claude/primers/INDEX.md" <<EOF
- [foo](./foo.md) — sample
EOF
  cat > "$PROJECT_DIR/.claude/primers/foo.md" <<EOF
---
slug: foo
pinned_to: $SHA
---
## Entry points
- \`foo.txt\`
EOF

  run_core_claude
  [ "$status" -eq 0 ]
  [[ "$output" == *"foo — FRESH"* ]] || { echo "$output"; false; }
}

@test "C04: fast index mode never walks the commit graph and finishes despite a hanging walk" {
  local harness deps start elapsed
  mkdir -p "$PROJECT_DIR/.claude/primers"
  echo "v1" > "$PROJECT_DIR/foo.txt"
  ( cd "$PROJECT_DIR" && git add foo.txt && git commit -q -m "seed" )
  SHA=$( cd "$PROJECT_DIR" && git rev-parse HEAD )
  echo "v2" > "$PROJECT_DIR/foo.txt"
  ( cd "$PROJECT_DIR" && git add foo.txt && git commit -q -m "bump" )
  printf -- '- [p%s](./p%s.md) — primer\n' 1 1 2 2 3 3 > "$PROJECT_DIR/.claude/primers/INDEX.md"
  for i in 1 2 3; do
    printf -- '---\nslug: p%s\npinned_to: %s\n---\n## Entry points\n- `foo.txt`\n' "$i" "$SHA" \
      > "$PROJECT_DIR/.claude/primers/p$i.md"
  done

  REAL_GIT=$(command -v git)
  GIT_LOG="$BATS_TEST_TMPDIR/git-argv.log"
  FAKE_BIN="$BATS_TEST_TMPDIR/fake-hanging-walk"
  mkdir -p "$FAKE_BIN"
  cat > "$FAKE_BIN/git" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$GIT_LOG"
case " \$* " in
  *" rev-list "*|*" log "*|*" merge-base "*) sleep 10 ;;
esac
exec "$REAL_GIT" "\$@"
EOS
  chmod +x "$FAKE_BIN/git"

  for harness in claude codex; do
    deps="$CLAUDE_DEPS"
    [ "$harness" = claude ] || deps="$CODEX_DEPS"
    : > "$GIT_LOG"
    start=$(date +%s)
    run env PATH="$FAKE_BIN:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" \
      bash "$CORE" "$deps" "$harness" <<< '{"source":"startup"}'
    elapsed=$(( $(date +%s) - start ))
    [ "$status" -eq 0 ]
    [ "$elapsed" -lt 4 ] || { echo "$harness took ${elapsed}s"; false; }
    if grep -E '(^| )(rev-list|log|merge-base)( |$)' "$GIT_LOG"; then
      echo "$harness walked the commit graph in fast index mode"; false
    fi
    [[ "$output" == *"p1 — CHANGED"* && "$output" == *"p3 — CHANGED"* ]] || { echo "$harness: $output"; false; }
  done
}

@test "C04: fast index summary stays within the 1,500-char cap" {
  local i ctx
  mkdir -p "$PROJECT_DIR/.claude/primers"
  : > "$PROJECT_DIR/.claude/primers/INDEX.md"
  for i in $(seq 1 80); do
    printf -- '- [primer-with-a-long-slug-%02d](./primer-with-a-long-slug-%02d.md) — x\n' "$i" "$i" \
      >> "$PROJECT_DIR/.claude/primers/INDEX.md"
  done
  run_core_claude
  [ "$status" -eq 0 ]
  ctx="$(printf '%s' "$output" | jq -r '.hookSpecificOutput.additionalContext')"
  [ "${#ctx}" -le 1500 ] || { echo "context is ${#ctx} chars"; false; }
  [[ "$ctx" == *"...[trimmed]" ]] || false
}

@test "v031: emits MISSING_PATHS when entry-point file deleted" {
  mkdir -p "$PROJECT_DIR/.claude/primers"
  echo "x" > "$PROJECT_DIR/gone.txt"
  ( cd "$PROJECT_DIR" && git add gone.txt && git commit -q -m "seed" )
  SHA=$( cd "$PROJECT_DIR" && git rev-parse HEAD )
  rm "$PROJECT_DIR/gone.txt"
  ( cd "$PROJECT_DIR" && git add -A && git commit -q -m "rm gone.txt" )

  cat > "$PROJECT_DIR/.claude/primers/INDEX.md" <<EOF
- [g](./g.md) — sample
EOF
  cat > "$PROJECT_DIR/.claude/primers/g.md" <<EOF
---
slug: g
pinned_to: $SHA
---
## Entry points
- \`gone.txt\`
EOF

  run_core_claude
  [ "$status" -eq 0 ]
  [[ "$output" == *"MISSING_PATHS"* ]] || false
}

@test "v031: source=compact is a no-op" {
  mkdir -p "$PROJECT_DIR/.claude/primers"
  echo "- [x](./x.md) — sample" > "$PROJECT_DIR/.claude/primers/INDEX.md"

  run_core_claude '{"source":"compact"}'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "v031: emits NO_ENTRY_POINTS when primer file lacks Entry points section" {
  mkdir -p "$PROJECT_DIR/.claude/primers"
  ( cd "$PROJECT_DIR" && git commit -q --allow-empty -m "seed" )
  SHA=$( cd "$PROJECT_DIR" && git rev-parse HEAD )

  cat > "$PROJECT_DIR/.claude/primers/INDEX.md" <<EOF
- [n](./n.md) — sample
EOF
  cat > "$PROJECT_DIR/.claude/primers/n.md" <<EOF
---
slug: n
pinned_to: $SHA
---
## Purpose
no entry points section by design
EOF

  run_core_claude
  [ "$status" -eq 0 ]
  [[ "$output" == *"NO_ENTRY_POINTS"* ]] || false
}

@test "v031: skips fenced code-block content in INDEX.md" {
  mkdir -p "$PROJECT_DIR/.claude/primers"
  ( cd "$PROJECT_DIR" && git commit -q --allow-empty -m "seed" )

  cat > "$PROJECT_DIR/.claude/primers/INDEX.md" <<'EOF'
# Primers Index

Format example:

```
- [<slug>](./<slug>.md) — <one-line description>
```

- [real](./real.md) — actual entry
EOF

  SHA=$( cd "$PROJECT_DIR" && git rev-parse HEAD )
  cat > "$PROJECT_DIR/.claude/primers/real.md" <<EOF
---
slug: real
pinned_to: $SHA
---
## Purpose
real
EOF

  run_core_claude
  [ "$status" -eq 0 ]
  [[ "$output" == *"real"* ]] || { echo "$output"; false; }
  [[ "$output" != *"<slug>"* ]] || false
}

@test "v031: skips template-placeholder slugs containing angle brackets" {
  mkdir -p "$PROJECT_DIR/.claude/primers"
  ( cd "$PROJECT_DIR" && git commit -q --allow-empty -m "seed" )

  cat > "$PROJECT_DIR/.claude/primers/INDEX.md" <<'EOF'
- [<placeholder>](./<placeholder>.md) — example
EOF

  run_core_claude
  [ "$status" -eq 0 ]
  [[ "$output" != *"<placeholder>"* ]] || false
}

@test "v031: skips example rows inside a multi-line HTML comment" {
  mkdir -p "$PROJECT_DIR/.claude/primers"
  ( cd "$PROJECT_DIR" && git commit -q --allow-empty -m "seed" )

  cat > "$PROJECT_DIR/.claude/primers/INDEX.md" <<'EOF'
# Primers Index

<!-- Primers start below. Example:

- [marketing-chatbot-core](./marketing-chatbot-core.md) — Core persona/dispatch pipeline
- [persona-system](./persona-system.md) — Persona definition and selection logic

Delete the comment and example lines above when you add your first real primer.
-->

- [real](./real.md) — actual entry
EOF

  SHA=$( cd "$PROJECT_DIR" && git rev-parse HEAD )
  cat > "$PROJECT_DIR/.claude/primers/real.md" <<EOF
---
slug: real
pinned_to: $SHA
---
## Purpose
real
EOF

  run_core_claude
  [ "$status" -eq 0 ]
  [[ "$output" == *"real"* ]] || false
  [[ "$output" != *"MISSING_FILE"* ]] || false
  [[ "$output" != *"marketing-chatbot-core"* ]] || false
  [[ "$output" != *"persona-system"* ]] || false
}

@test "v031: handles entry-point paths containing spaces" {
  mkdir -p "$PROJECT_DIR/.claude/primers"
  mkdir -p "$PROJECT_DIR/has space"
  echo "v1" > "$PROJECT_DIR/has space/file.txt"
  ( cd "$PROJECT_DIR" && git add -A && git commit -q -m "seed" )
  SHA=$( cd "$PROJECT_DIR" && git rev-parse HEAD )

  cat > "$PROJECT_DIR/.claude/primers/INDEX.md" <<EOF
- [s](./s.md) — sample
EOF
  cat > "$PROJECT_DIR/.claude/primers/s.md" <<EOF
---
slug: s
pinned_to: $SHA
---
## Entry points
- \`has space/file.txt\`
EOF

  run_core_claude
  [ "$status" -eq 0 ]
  [[ "$output" == *"s — FRESH"* ]] || false
}

# --- v032 guards: no-git, drift-comparison error, multiline comment -----------

@test "v032: no-git yields UNKNOWN not FRESH (both harnesses)" {
  local harness deps
  mkdir -p "$PROJECT_DIR/.claude/primers"
  echo "x" > "$PROJECT_DIR/entry.txt"
  ( cd "$PROJECT_DIR" && git add -A && git commit -q -m "seed" )
  SHA=$( cd "$PROJECT_DIR" && git rev-parse HEAD )
  cat > "$PROJECT_DIR/.claude/primers/INDEX.md" <<EOF
- [p1](./p1.md) — primer one
- [p2](./p2.md) — primer two
EOF
  for slug in p1 p2; do
    cat > "$PROJECT_DIR/.claude/primers/$slug.md" <<EOF
---
slug: $slug
pinned_to: $SHA
---
## Entry points
- \`entry.txt\`
EOF
  done
  FAKE_BIN="$BATS_TEST_TMPDIR/fake-no-git"
  mkdir -p "$FAKE_BIN"
  cat > "$FAKE_BIN/git" <<'EOS'
#!/usr/bin/env bash
echo "fake git unavailable" >&2
exit 1
EOS
  chmod +x "$FAKE_BIN/git"

  for harness in claude codex; do
    deps="$CLAUDE_DEPS"
    [ "$harness" = claude ] || deps="$CODEX_DEPS"
    run env PATH="$FAKE_BIN:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" \
      bash "$CORE" "$deps" "$harness" <<< '{"source":"startup"}'
    [ "$status" -eq 0 ]
    [[ "$output" != *"FRESH"* ]] || { echo "unexpected FRESH in no-git $harness: $output"; false; }
    [[ "$output" == *"p1 — UNKNOWN"* ]] || { echo "p1 not UNKNOWN $harness: $output"; false; }
    [[ "$output" == *"p2 — UNKNOWN"* ]] || { echo "p2 not UNKNOWN $harness: $output"; false; }
  done
}

@test "v032: drift-comparison failure yields UNKNOWN not FRESH (both harnesses)" {
  local harness deps
  mkdir -p "$PROJECT_DIR/.claude/primers"
  echo "v1" > "$PROJECT_DIR/entry.txt"
  ( cd "$PROJECT_DIR" && git add -A && git commit -q -m "seed" )
  SHA=$( cd "$PROJECT_DIR" && git rev-parse HEAD )
  cat > "$PROJECT_DIR/.claude/primers/INDEX.md" <<EOF
- [p1](./p1.md) — primer
EOF
  cat > "$PROJECT_DIR/.claude/primers/p1.md" <<EOF
---
slug: p1
pinned_to: $SHA
---
## Entry points
- \`entry.txt\`
EOF
  REAL_GIT=$(command -v git)
  FAKE_BIN="$BATS_TEST_TMPDIR/fake-difftree"
  mkdir -p "$FAKE_BIN"
  cat > "$FAKE_BIN/git" <<EOS
#!/usr/bin/env bash
if [[ "\$*" == *"diff-tree"* ]]; then
  echo "simulated diff-tree failure" >&2
  exit 1
fi
exec "$REAL_GIT" "\$@"
EOS
  chmod +x "$FAKE_BIN/git"

  for harness in claude codex; do
    deps="$CLAUDE_DEPS"
    [ "$harness" = claude ] || deps="$CODEX_DEPS"
    run env PATH="$FAKE_BIN:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" \
      bash "$CORE" "$deps" "$harness" <<< '{"source":"startup"}'
    [ "$status" -eq 0 ]
    [[ "$output" != *"FRESH"* ]] || { echo "unexpected FRESH on diff-tree error $harness: $output"; false; }
    [[ "$output" == *"p1 — UNKNOWN"* ]] || { echo "p1 not UNKNOWN on diff-tree error $harness: $output"; false; }
  done
}

@test "v032: codex multiline HTML comment does not produce phantom MISSING_FILE" {
  mkdir -p "$PROJECT_DIR/.claude/primers"
  ( cd "$PROJECT_DIR" && git commit -q --allow-empty -m "seed" )
  cat > "$PROJECT_DIR/.claude/primers/INDEX.md" <<'EOF'
# Primers Index
<!-- Primer examples:
- [phantom1](./phantom1.md) — should be ignored
- [phantom2](./phantom2.md) — also ignored
-->
- [real](./real.md) — actual entry
EOF
  SHA=$( cd "$PROJECT_DIR" && git rev-parse HEAD )
  cat > "$PROJECT_DIR/.claude/primers/real.md" <<EOF
---
slug: real
pinned_to: $SHA
---
## Entry points
- \`real.txt\`
EOF
  echo "content" > "$PROJECT_DIR/real.txt"
  ( cd "$PROJECT_DIR" && git add -A && git commit -q -m "add real" )
  run_core_codex
  [ "$status" -eq 0 ]
  [[ "$output" == *"real"* ]] || { echo "real missing: $output"; false; }
  [[ "$output" != *"phantom1"* ]] || { echo "phantom1 incorrectly parsed: $output"; false; }
  [[ "$output" != *"phantom2"* ]] || { echo "phantom2 incorrectly parsed: $output"; false; }
  [[ "$output" != *"MISSING_FILE"* ]] || { echo "unexpected MISSING_FILE from phantom: $output"; false; }
}

# --- audit-1202 F7: heading case, brace and glob spans, backticked identifiers ---

_seed_entry_primer() {
  mkdir -p "$PROJECT_DIR/.claude/primers"
  ( cd "$PROJECT_DIR" && git add -A && git commit -q --allow-empty -m "seed" )
  SHA=$( cd "$PROJECT_DIR" && git rev-parse HEAD )
  printf '%s\n' '- [e](./e.md) — sample' > "$PROJECT_DIR/.claude/primers/INDEX.md"
  printf -- '---\nslug: e\npurpose: sample primer\npinned_to: %s\n---\n%s\n%s\n' "$SHA" "$1" "$2" > "$PROJECT_DIR/.claude/primers/e.md"
}

@test "F7: '## Entry Points' heading matches case-insensitively (both harnesses)" {
  local harness deps
  echo "v1" > "$PROJECT_DIR/entry.txt"
  _seed_entry_primer '## Entry Points' '- `entry.txt`'
  for harness in claude codex; do
    deps="$CLAUDE_DEPS"
    [ "$harness" = claude ] || deps="$CODEX_DEPS"
    run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" bash "$CORE" "$deps" "$harness" <<< '{"source":"startup"}'
    [ "$status" -eq 0 ]
    [[ "$output" == *"e — FRESH"* ]] || { echo "$harness: $output"; false; }
  done
}

@test "F7: brace span is present when any expansion exists, missing when none does" {
  mkdir -p "$PROJECT_DIR/src"
  echo "a" > "$PROJECT_DIR/src/a.ts"
  _seed_entry_primer '## Entry points' '- `src/{a,gone}.ts` — handlers'
  run_core_claude
  [ "$status" -eq 0 ]
  [[ "$output" == *"e — FRESH"* ]] || { echo "present brace: $output"; false; }

  printf -- '---\nslug: e\npinned_to: %s\n---\n## Entry points\n- `src/{x,y}.ts`\n' "$SHA" > "$PROJECT_DIR/.claude/primers/e.md"
  run_core_claude
  [ "$status" -eq 0 ]
  [[ "$output" == *"e — MISSING_PATHS (src/{x,y}.ts"* ]] || { echo "absent brace: $output"; false; }
}

@test "F7: glob span is present when it matches, and a change under it is CHANGED" {
  mkdir -p "$PROJECT_DIR/src/routes"
  echo "v1" > "$PROJECT_DIR/src/routes/one.ts"
  _seed_entry_primer '## Entry points' '- `src/routes/*.ts`'
  run_core_claude
  [ "$status" -eq 0 ]
  [[ "$output" == *"e — FRESH"* ]] || { echo "glob fresh: $output"; false; }

  echo "v2" > "$PROJECT_DIR/src/routes/one.ts"
  ( cd "$PROJECT_DIR" && git add -A && git commit -q -m "bump" )
  run_core_claude
  [ "$status" -eq 0 ]
  [[ "$output" == *"e — CHANGED"* ]] || { echo "glob changed: $output"; false; }
}

@test "F7: backticked identifiers in Entry points are not paths" {
  mkdir -p "$PROJECT_DIR/src"
  echo "v1" > "$PROJECT_DIR/src/returns.ts"
  _seed_entry_primer '## Entry points' '- `src/returns.ts` — service
  - `returnsService`
  - `credit_notes`'
  run_core_claude
  [ "$status" -eq 0 ]
  [[ "$output" == *"e — FRESH"* ]] || { echo "$output"; false; }
}

@test "F7: a 10-group brace span is capped: finishes fast, never MISSING_PATHS" {
  mkdir -p "$PROJECT_DIR/src"
  echo "v1" > "$PROJECT_DIR/src/real.ts"
  _seed_entry_primer '## Entry points' '- `src/real.ts`
- `src/{a,b,c}{a,b,c}{a,b,c}{a,b,c}{a,b,c}{a,b,c}{a,b,c}{a,b,c}{a,b,c}{a,b,c}.ts`'
  run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" perl -e 'alarm shift; exec @ARGV' 2 bash "$CORE" "$CLAUDE_DEPS" claude <<< '{"source":"startup"}'
  [ "$status" -eq 0 ] || { echo "status $status: $output"; false; }
  [[ "$output" != *"MISSING_PATHS"* ]] || { echo "$output"; false; }
  [[ "$output" == *"e — FRESH (1 entry span over the brace cap, unchecked)"* ]] || { echo "$output"; false; }
}

@test "F7: more than 256 expanded entry paths report UNKNOWN, unchecked" {
  mkdir -p "$PROJECT_DIR/src"
  echo "v1" > "$PROJECT_DIR/src/a1.ts"
  _seed_entry_primer '## Entry points' '- `src/{a,b,c,d,e,f,g,h}{1,2,3,4,5,6,7,8}.ts`
- `lib/{a,b,c,d,e,f,g,h}{1,2,3,4,5,6,7,8}.ts`
- `app/{a,b,c,d,e,f,g,h}{1,2,3,4,5,6,7,8}.ts`
- `bin/{a,b,c,d,e,f,g,h}{1,2,3,4,5,6,7,8}.ts`
- `etc/{a,b,c,d,e,f,g,h}{1,2,3,4,5,6,7,8}.ts`'
  run_core_claude
  [ "$status" -eq 0 ]
  [[ "$output" == *"e — UNKNOWN (over 256 entry paths, unchecked; trim Entry points)"* ]] || { echo "$output"; false; }
}

@test "F7: a primer whose only entry span is over the brace cap reports UNKNOWN" {
  _seed_entry_primer '## Entry points' '- `src/{a,b,c}{a,b,c}{a,b,c}.ts`'
  run_core_claude
  [ "$status" -eq 0 ]
  [[ "$output" == *"e — UNKNOWN (1 entry span over the brace cap, unchecked)"* ]] || { echo "$output"; false; }
}

# --- On-demand `/primer-check` (`--check`) coverage --------------------------

@test "on-demand --check reports empty or template-only projects cleanly" {
  run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash "$CORE" --check
  [ "$status" -eq 0 ]
  [ "$output" = "no primers, nothing to audit" ]

  mkdir -p "$PROJECT_DIR/.claude/primers"
  cp "$TRELLIS_ROOT/core-rules/commands/templates/primer-index-template.md" "$PROJECT_DIR/.claude/primers/INDEX.md"
  run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash "$CORE" --check
  [ "$status" -eq 0 ]
  [ "$output" = "no primers, nothing to audit" ]
}

@test "on-demand --check reports FRESH, WARM and STALE drift flags grouped most-broken first" {
  local i sha_stale sha_warm sha_fresh stale_line warm_line fresh_line
  mkdir -p "$PROJECT_DIR/.claude/primers"
  echo "v0" > "$PROJECT_DIR/stale.txt"
  echo "v0" > "$PROJECT_DIR/warm.txt"
  echo "v0" > "$PROJECT_DIR/fresh.txt"
  ( cd "$PROJECT_DIR" && git add -A && git commit -q -m "seed" )
  sha_stale=$( cd "$PROJECT_DIR" && git rev-parse HEAD )

  for i in $(seq 1 11); do
    echo "s$i" > "$PROJECT_DIR/stale.txt"
    ( cd "$PROJECT_DIR" && git add stale.txt && git commit -q -m "stale $i" )
  done
  sha_warm=$( cd "$PROJECT_DIR" && git rev-parse HEAD )

  for i in $(seq 1 3); do
    echo "w$i" > "$PROJECT_DIR/warm.txt"
    ( cd "$PROJECT_DIR" && git add warm.txt && git commit -q -m "warm $i" )
  done
  sha_fresh=$( cd "$PROJECT_DIR" && git rev-parse HEAD )

  cat > "$PROJECT_DIR/.claude/primers/INDEX.md" <<'EOF'
- [fresh-one](./fresh-one.md) — fresh
- [stale-one](./stale-one.md) — stale
- [warm-one](./warm-one.md) — warm
EOF
  cat > "$PROJECT_DIR/.claude/primers/fresh-one.md" <<EOF
---
slug: fresh-one
purpose: fresh primer
pinned_to: $sha_fresh
---
## Entry points
- \`fresh.txt\`
EOF
  cat > "$PROJECT_DIR/.claude/primers/warm-one.md" <<EOF
---
slug: warm-one
purpose: warm primer
pinned_to: $sha_warm
---
## Entry points
- \`warm.txt\`
EOF
  cat > "$PROJECT_DIR/.claude/primers/stale-one.md" <<EOF
---
slug: stale-one
purpose: stale primer
pinned_to: $sha_stale
---
## Entry points
- \`stale.txt\`
EOF

  run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash "$CORE" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"STALE"*"stale-one"*"(11 commits since pin)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"WARM"*"warm-one"*"(3 commits since pin)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"FRESH"*"fresh-one"* ]] || { echo "$output"; false; }

  stale_line=$(printf '%s\n' "$output" | grep -n '^STALE' | cut -d: -f1)
  warm_line=$(printf '%s\n' "$output" | grep -n '^WARM' | cut -d: -f1)
  fresh_line=$(printf '%s\n' "$output" | grep -n '^FRESH' | cut -d: -f1)
  [ "$stale_line" -lt "$warm_line" ]
  [ "$warm_line" -lt "$fresh_line" ]
}

@test "on-demand --check flags BROKEN, UNREACHABLE_PIN, MISSING_PATHS and INDEX_DRIFT" {
  local sha
  mkdir -p "$PROJECT_DIR/.claude/primers"
  echo "ok" > "$PROJECT_DIR/ok.txt"
  ( cd "$PROJECT_DIR" && git add ok.txt && git commit -q -m "seed" )
  sha=$( cd "$PROJECT_DIR" && git rev-parse HEAD )

  cat > "$PROJECT_DIR/.claude/primers/INDEX.md" <<'EOF'
- [broken-pin](./broken-pin.md) — missing pin
- [bad-sha](./bad-sha.md) — unreachable sha
- [missing-ep](./missing-ep.md) — missing path
- [ghost](./ghost.md) — missing primer file
EOF

  cat > "$PROJECT_DIR/.claude/primers/broken-pin.md" <<'EOF'
---
slug: broken-pin
purpose: missing pinned_to
---
## Entry points
- `ok.txt`
EOF

  cat > "$PROJECT_DIR/.claude/primers/bad-sha.md" <<'EOF'
---
slug: bad-sha
purpose: unreachable commit
pinned_to: deadbeefdeadbeefdeadbeefdeadbeefdeadbeef
---
## Entry points
- `ok.txt`
EOF

  cat > "$PROJECT_DIR/.claude/primers/missing-ep.md" <<EOF
---
slug: missing-ep
purpose: missing entry point file
pinned_to: $sha
---
## Entry points
- \`vanished.txt\`
EOF

  cat > "$PROJECT_DIR/.claude/primers/unindexed.md" <<EOF
---
slug: unindexed
purpose: exists on disk without an INDEX.md row
pinned_to: $sha
---
## Entry points
- \`ok.txt\`
EOF

  run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash "$CORE" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"BROKEN"*"broken-pin"*"(no pinned_to frontmatter)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"UNREACHABLE_PIN"*"bad-sha"*"(sha deadbee not in repo)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"MISSING_PATHS"*"missing-ep"*"(vanished.txt)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"INDEX_DRIFT"*"ghost"*"(listed in INDEX.md but file missing)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"INDEX_DRIFT"*"unindexed"*"(file exists but not in INDEX.md)"* ]] || { echo "$output"; false; }
  [[ "$output" != *"FRESH"* ]] || { echo "unindexed primer leaked into FRESH: $output"; false; }
}

@test "on-demand --check audits .agents/primers in a codex-only attachment" {
  local sha
  mkdir -p "$PROJECT_DIR/.agents/primers"
  echo "v1" > "$PROJECT_DIR/app.py"
  ( cd "$PROJECT_DIR" && git add app.py && git commit -q -m "seed" )
  sha=$( cd "$PROJECT_DIR" && git rev-parse HEAD )
  echo "v2" > "$PROJECT_DIR/app.py"
  ( cd "$PROJECT_DIR" && git add app.py && git commit -q -m "touch" )

  printf '%s\n' '- [codex-p](./codex-p.md) — codex primer' > "$PROJECT_DIR/.agents/primers/INDEX.md"
  cat > "$PROJECT_DIR/.agents/primers/codex-p.md" <<EOF
---
slug: codex-p
purpose: codex primer
pinned_to: $sha
---
## Entry points
- \`app.py\`
EOF

  run env CODEX_PROJECT_DIR="$PROJECT_DIR" bash "$CORE" --check codex
  [ "$status" -eq 0 ]
  [[ "$output" == *"WARM"*"codex-p"*"(1 commit since pin)"* ]] || { echo "$output"; false; }
}

@test "on-demand --check accepts YAML-quoted frontmatter scalars" {
  local sha
  mkdir -p "$PROJECT_DIR/.claude/primers"
  echo "v1" > "$PROJECT_DIR/app.py"
  ( cd "$PROJECT_DIR" && git add app.py && git commit -q -m "seed" )
  sha=$( cd "$PROJECT_DIR" && git rev-parse HEAD )
  printf '%s\n' '- [quoted](./quoted.md) — q' '- [squoted](./squoted.md) — s' > "$PROJECT_DIR/.claude/primers/INDEX.md"
  cat > "$PROJECT_DIR/.claude/primers/quoted.md" <<EOF
---
slug: "quoted"
purpose: "Auth: login and refresh"
pinned_to: "$sha"
---
## Entry points
- \`app.py\`
EOF
  cat > "$PROJECT_DIR/.claude/primers/squoted.md" <<EOF
---
slug: 'squoted'
purpose: 'Single: quoted purpose'
pinned_to: '$sha'
---
## Entry points
- \`app.py\`
EOF
  run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash "$CORE" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"FRESH"*"quoted"*"squoted"* ]] || { echo "$output"; false; }
  [[ "$output" != *"BROKEN"* && "$output" != *"UNREACHABLE_PIN"* ]] || { echo "$output"; false; }
}

@test "on-demand --check flags unclosed frontmatter as BROKEN" {
  local sha
  mkdir -p "$PROJECT_DIR/.claude/primers"
  echo "v1" > "$PROJECT_DIR/app.py"
  ( cd "$PROJECT_DIR" && git add app.py && git commit -q -m "seed" )
  sha=$( cd "$PROJECT_DIR" && git rev-parse HEAD )
  echo "v2" > "$PROJECT_DIR/app.py"
  ( cd "$PROJECT_DIR" && git add app.py && git commit -q -m "bump" )
  printf '%s\n' '- [unclosed](./unclosed.md) — u' > "$PROJECT_DIR/.claude/primers/INDEX.md"
  cat > "$PROJECT_DIR/.claude/primers/unclosed.md" <<EOF
---
slug: unclosed
purpose: no closing delimiter
pinned_to: $sha
## Entry points
- \`app.py\`
EOF
  run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash "$CORE" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"BROKEN"*"unclosed"*"(malformed frontmatter)"* ]] || { echo "$output"; false; }
  [[ "$output" != *"WARM"* ]] || { echo "$output"; false; }
}

@test "on-demand --check flags non-SHA pinned_to as BROKEN" {
  mkdir -p "$PROJECT_DIR/.claude/primers"
  echo "v1" > "$PROJECT_DIR/app.py"
  ( cd "$PROJECT_DIR" && git add app.py && git commit -q -m "seed" )
  echo "v2" > "$PROJECT_DIR/app.py"
  ( cd "$PROJECT_DIR" && git add app.py && git commit -q -m "bump" )
  printf '%s\n' '- [headpin](./headpin.md) — h' > "$PROJECT_DIR/.claude/primers/INDEX.md"
  cat > "$PROJECT_DIR/.claude/primers/headpin.md" <<'EOF'
---
slug: headpin
purpose: pinned to a ref name
pinned_to: HEAD
---
## Entry points
- `app.py`
EOF
  run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash "$CORE" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"BROKEN"*"headpin"*"(pinned_to 'HEAD' is not a SHA)"* ]] || { echo "$output"; false; }
  [[ "$output" != *"FRESH"* ]] || { echo "$output"; false; }
}

@test "on-demand --check exports GIT_OPTIONAL_LOCKS=0 to its git calls" {
  local real_git fake_bin git_log
  real_git=$(command -v git)
  fake_bin="$BATS_TEST_TMPDIR/fake-git-locks"
  git_log="$BATS_TEST_TMPDIR/git-locks.log"
  mkdir -p "$fake_bin"
  cat > "$fake_bin/git" <<EOS
#!/usr/bin/env bash
printf '%s\n' "\${GIT_OPTIONAL_LOCKS:-unset}" >> "$git_log"
exec "$real_git" "\$@"
EOS
  chmod +x "$fake_bin/git"
  run env PATH="$fake_bin:$PATH" GIT_OPTIONAL_LOCKS=1 CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash "$CORE" --check
  [ "$status" -eq 0 ]
  [ -s "$git_log" ]
  if grep -qv '^0$' "$git_log"; then
    echo "git calls saw GIT_OPTIONAL_LOCKS!=0:"; cat "$git_log"; false
  fi
}

@test "on-demand --check keeps INDEX.md last slug when file lacks trailing newline" {
  local sha
  mkdir -p "$PROJECT_DIR/.claude/primers"
  echo "v1" > "$PROJECT_DIR/app.py"
  ( cd "$PROJECT_DIR" && git add app.py && git commit -q -m "seed" )
  sha=$( cd "$PROJECT_DIR" && git rev-parse HEAD )
  printf -- '- [aaa](./aaa.md) — a\n- [unclosed](./unclosed.md) — unclosed' > "$PROJECT_DIR/.claude/primers/INDEX.md"
  for s in aaa unclosed; do
    cat > "$PROJECT_DIR/.claude/primers/$s.md" <<EOF
---
slug: $s
purpose: $s primer
pinned_to: $sha
---
## Entry points
- \`app.py\`
EOF
  done
  run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash "$CORE" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"FRESH"* ]] || { echo "$output"; false; }
  [[ "$output" != *"INDEX_DRIFT"* ]] || { echo "$output"; false; }
}

@test "on-demand --check does not hide orphan .claude primers behind .agents fallback" {
  local sha
  mkdir -p "$PROJECT_DIR/.claude/primers" "$PROJECT_DIR/.agents/primers"
  echo "v1" > "$PROJECT_DIR/app.py"
  ( cd "$PROJECT_DIR" && git add app.py && git commit -q -m "seed" )
  sha=$( cd "$PROJECT_DIR" && git rev-parse HEAD )
  cat > "$PROJECT_DIR/.claude/primers/orphan.md" <<EOF
---
slug: orphan
purpose: orphan primer without an index
pinned_to: $sha
---
## Entry points
- \`app.py\`
EOF
  printf '%s\n' '# Primers' > "$PROJECT_DIR/.agents/primers/INDEX.md"
  run env CLAUDE_PROJECT_DIR="$PROJECT_DIR" bash "$CORE" --check
  [ "$status" -eq 0 ]
  [[ "$output" == *"INDEX_DRIFT"*"orphan"*"(file exists but not in INDEX.md)"* ]] || { echo "$output"; false; }
  [[ "$output" != *"no primers, nothing to audit"* ]] || { echo "$output"; false; }
}
