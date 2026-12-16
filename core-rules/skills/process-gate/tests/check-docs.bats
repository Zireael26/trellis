#!/usr/bin/env bats
# Tests for check-docs.sh:
#   - CHANGELOG findings default to notice (exit 0); PROCESS_GATE_CHANGELOG_STRICT=1
#     in the range-base local.config.sh restores fail/warn behaviour.
#   - ADR trigger paths default to a reviewer notice:
#     "trigger path touched: <files> (reviewer: is an ADR warranted?)" (exit 0);
#     only PROCESS_GATE_ADR_STRICT=1 from the range-base config makes it block.
#   - The package.json semver carve-out and gotchas.md keyword regex are deleted.
#   - Large changed-file sets, ADR resolution, and fail-closed git enumeration stay verified.

setup() {
  SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/scripts/check-docs.sh"
  PROJECT_DIR="$(mktemp -d)"
  (
    cd "$PROJECT_DIR" || exit 1
    git init -q -b main
    git config user.email "test@example.com"
    git config user.name "test"
    printf '# Changelog\n\n## Unreleased\n' > CHANGELOG.md
    printf '# Gotchas\n' > gotchas.md
    printf '{"name":"fixture","dependencies":{"runtime":"^1.2.3"}}\n' > package.json
    git add CHANGELOG.md gotchas.md package.json
    git commit -q -m "chore: seed fixture"
  )
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR"
  unset CODEX_PROJECT_DIR PROCESS_GATE_ADR_STRICT PROCESS_GATE_CHANGELOG_STRICT
}

teardown() {
  if [ -n "${PROJECT_DIR:-}" ] && [ -d "$PROJECT_DIR" ]; then
    rm -rf "$PROJECT_DIR"
  fi
}

seed_base_config() {
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local"
  printf '%s\n' "$@" > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  git -C "$PROJECT_DIR" add .claude/skills/process-gate-local/local.config.sh
  git -C "$PROJECT_DIR" commit -q -m "chore: seed base gate config"
}

commit_all_and_check() {
  (
    cd "$PROJECT_DIR" || exit 1
    git add -A
    git commit -q -m "chore: update fixture"
  )
  run bash -c "cd '$PROJECT_DIR' && '$SCRIPT' --range=HEAD~1..HEAD"
}

# --- ADR triggers: notice by default, strict opt-in from base config -------

@test "ADR trigger path emits reviewer notice (exit 0) by default, including package.json patch bumps" {
  printf '{"name":"fixture","dependencies":{"runtime":"^1.2.4"}}\n' > "$PROJECT_DIR/package.json"
  printf 'export default {}\n' > "$PROJECT_DIR/vite.config.ts"
  commit_all_and_check

  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == notice\ Docs\ discipline* ]] || { echo "$output"; false; }
  [[ "$output" == *"trigger path touched: package.json, vite.config.ts (reviewer: is an ADR warranted?)"* ]] || { echo "$output"; false; }
}

@test "ADR trigger deletion emits reviewer notice (exit 0) by default" {
  rm "$PROJECT_DIR/package.json"
  commit_all_and_check

  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == notice\ Docs\ discipline* ]] || { echo "$output"; false; }
  [[ "$output" == *"trigger path touched: package.json (reviewer: is an ADR warranted?)"* ]] || { echo "$output"; false; }
}

@test "PROCESS_GATE_ADR_STRICT=1 from env or candidate tree does NOT block; only range-base config blocks" {
  # Env alone must not activate strict ADR blocking.
  printf '{"name":"fixture","dependencies":{"runtime":"^2.0.0"}}\n' > "$PROJECT_DIR/package.json"
  git -C "$PROJECT_DIR" add package.json
  git -C "$PROJECT_DIR" commit -q -m "chore: bump dep"
  run env PROCESS_GATE_ADR_STRICT=1 bash -c "cd '$PROJECT_DIR' && '$SCRIPT' --range=HEAD~1..HEAD"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == notice\ Docs\ discipline* ]] || { echo "$output"; false; }

  # Candidate-added local.config.sh must not activate strict ADR blocking.
  mkdir -p "$PROJECT_DIR/.claude/skills/process-gate-local"
  printf 'PROCESS_GATE_ADR_STRICT=1\n' > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  printf '{"name":"fixture","dependencies":{"runtime":"^3.0.0"}}\n' > "$PROJECT_DIR/package.json"
  commit_all_and_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == notice\ Docs\ discipline* ]] || { echo "$output"; false; }

  # Now local.config.sh IS in the range base (HEAD~1): the next commit blocks!
  printf '{"name":"fixture","dependencies":{"runtime":"^4.0.0"}}\n' > "$PROJECT_DIR/package.json"
  commit_all_and_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == fail\ Docs\ discipline* ]] || { echo "$output"; false; }
  [[ "$output" == *"trigger path touched: package.json"* ]] || { echo "$output"; false; }

  # Candidate trying to disable PROCESS_GATE_ADR_STRICT=0 still blocks (base wins).
  printf 'PROCESS_GATE_ADR_STRICT=0\n' > "$PROJECT_DIR/.claude/skills/process-gate-local/local.config.sh"
  printf '{"name":"fixture","dependencies":{"runtime":"^5.0.0"}}\n' > "$PROJECT_DIR/package.json"
  commit_all_and_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == fail\ Docs\ discipline* ]] || { echo "$output"; false; }
}

@test "package.json semver carve-out is deleted (patch bump blocks under PROCESS_GATE_ADR_STRICT=1)" {
  seed_base_config 'PROCESS_GATE_ADR_STRICT=1'
  printf '{"name":"fixture","dependencies":{"runtime":"^1.2.4"}}\n' > "$PROJECT_DIR/package.json"
  commit_all_and_check

  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == fail\ Docs\ discipline* ]] || { echo "$output"; false; }
  ! grep -Fq 'package_json_has_maintenance_only_changes' "$SCRIPT"
}

@test "invalid or stale range fails closed" {
  run bash -c "cd '$PROJECT_DIR' && '$SCRIPT' --range=HEAD..refs/heads/does-not-exist"

  [ "$status" -eq 1 ]
  [[ "$output" == *"ADR: unable to enumerate trigger paths"* ]] || false
}

# --- CHANGELOG findings: notice by default, strict restores fail/warn ------

@test "missing CHANGELOG.md emits notice by default and fails under PROCESS_GATE_CHANGELOG_STRICT=1" {
  rm "$PROJECT_DIR/CHANGELOG.md"
  commit_all_and_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == notice\ Docs\ discipline* ]] || { echo "$output"; false; }
  [[ "$output" == *"CHANGELOG.md: missing"* ]] || { echo "$output"; false; }

  seed_base_config 'PROCESS_GATE_CHANGELOG_STRICT=1'
  git -C "$PROJECT_DIR" commit --allow-empty -q -m "chore: check missing changelog strict"
  run bash -c "cd '$PROJECT_DIR' && '$SCRIPT' --range=HEAD~1..HEAD"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == fail\ Docs\ discipline* ]] || { echo "$output"; false; }
  [[ "$output" == *"CHANGELOG.md: missing"* ]] || { echo "$output"; false; }
}

@test "unupdated CHANGELOG.md emits notice by default and fails under PROCESS_GATE_CHANGELOG_STRICT=1" {
  mkdir -p "$PROJECT_DIR/src"
  printf 'code\n' > "$PROJECT_DIR/src/app.ts"
  commit_all_and_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == notice\ Docs\ discipline* ]] || { echo "$output"; false; }
  [[ "$output" == *"CHANGELOG.md: not updated despite code changes"* ]] || { echo "$output"; false; }

  # Touched CHANGELOG without a bullet/subhead: notice by default.
  printf 'code2\n' > "$PROJECT_DIR/src/app.ts"
  printf '\n' >> "$PROJECT_DIR/CHANGELOG.md"
  commit_all_and_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == notice\ Docs\ discipline* ]] || { echo "$output"; false; }
  [[ "$output" == *"CHANGELOG.md: touched but no new entry added"* ]] || { echo "$output"; false; }

  # Under base-config PROCESS_GATE_CHANGELOG_STRICT=1: missing update fails, no-bullet warns.
  seed_base_config 'PROCESS_GATE_CHANGELOG_STRICT=1'
  printf 'code3\n' > "$PROJECT_DIR/src/app.ts"
  commit_all_and_check
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == fail\ Docs\ discipline* ]] || { echo "$output"; false; }
  [[ "$output" == *"CHANGELOG.md: not updated despite code changes"* ]] || { echo "$output"; false; }

  printf 'code4\n' > "$PROJECT_DIR/src/app.ts"
  printf '\n' >> "$PROJECT_DIR/CHANGELOG.md"
  commit_all_and_check
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == warn\ Docs\ discipline* ]] || { echo "$output"; false; }
  [[ "$output" == *"CHANGELOG.md: touched but no new entry added"* ]] || { echo "$output"; false; }
}

# --- gotchas keyword regex is deleted --------------------------------------

@test "gotcha keyword regex is deleted: hint phrases in commit messages do not trigger a finding" {
  mkdir -p "$PROJECT_DIR/src"
  printf 'x\n' > "$PROJECT_DIR/src/a.ts"
  printf '\n- fixed bug\n' >> "$PROJECT_DIR/CHANGELOG.md"
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" commit -q -m "fix: turns out it silently surprised us and took two hours"

  run bash -c "cd '$PROJECT_DIR' && '$SCRIPT' --range=HEAD~1..HEAD"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == pass\ Docs\ discipline* ]] || { echo "$output"; false; }
  [[ "$output" != *"gotchas.md"* ]] || { echo "$output"; false; }
  ! grep -Fq 'gotcha_phrases' "$SCRIPT"
}

# --- large-payload membership: the SIGPIPE regression ----------------------

seed_wide_change() {
  local subject="$1"
  shift
  (
    cd "$PROJECT_DIR" || exit 1
    mkdir -p scripts
    i=0
    while [ "$i" -lt 900 ]; do
      printf 'x\n' > "scripts/generated-$i.sh"
      i=$((i + 1))
    done
    for target in "$@"; do
      mkdir -p "$(dirname "$target")"
      printf '\n- entry %s\n' "$(date +%s)" >> "$target"
    done
    git add -A
    git commit -q -m "$subject"
  )
  run bash -c "cd '$PROJECT_DIR' && '$SCRIPT' --range=HEAD~1..HEAD"
}

@test "changelog membership is found in a large changed-file set" {
  seed_wide_change "chore: wide change" CHANGELOG.md

  [ "$status" -eq 0 ]
  [[ "$output" == pass\ Docs\ discipline* ]] || { echo "$output"; false; }
  [[ "$output" != *"CHANGELOG.md: not updated despite code changes"* ]] || false
}

@test "changelog absence is still reported as notice in a large changed-file set" {
  seed_wide_change "chore: wide change"

  [ "$status" -eq 0 ]
  [[ "$output" == notice\ Docs\ discipline* ]] || { echo "$output"; false; }
  [[ "$output" == *"CHANGELOG.md: not updated despite code changes"* ]] || false
}

@test "EPM membership is found when the trigger is in the checked range" {
  (
    cd "$PROJECT_DIR" || exit 1
    printf '# process\n' > engineering-process.md
    git add engineering-process.md
    git commit -q -m "chore: seed EPM"
    mkdir -p .claude/skills
    printf 'x\n' > .claude/skills/trigger.md
  )
  export PROCESS_GATE_PROJECT_EPM="engineering-process.md"

  seed_wide_change "chore: wide change" CHANGELOG.md engineering-process.md

  [ "$status" -eq 0 ]
  [[ "$output" != *"engineering-process.md: process trigger paths changed"* ]] || false
}

@test "EPM absence is still reported when the trigger is in the checked range" {
  (
    cd "$PROJECT_DIR" || exit 1
    printf '# process\n' > engineering-process.md
    git add engineering-process.md
    git commit -q -m "chore: seed EPM"
    mkdir -p .claude/skills
    printf 'x\n' > .claude/skills/trigger.md
  )
  export PROCESS_GATE_PROJECT_EPM="engineering-process.md"

  seed_wide_change "chore: wide change" CHANGELOG.md

  [ "$status" -eq 2 ]
  [[ "$output" == *"engineering-process.md: process trigger paths changed"* ]] || false
}

@test "no membership test against changed_files pipes into an early-exiting grep" {
  run grep -nE 'printf "%s.n" "\$changed_files" \| *grep [^|]*-[A-Za-z]*q' \
    "$BATS_TEST_DIRNAME/../scripts/check-docs.sh"

  [ "$status" -ne 0 ]
}

@test "143-pg: quoted code filenames trigger a changelog notice without rejecting docs-only changes" {
  printf 'docs\n' > "$PROJECT_DIR/notes.md"
  commit_all_and_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == pass\ Docs\ discipline* ]] || { echo "$output"; false; }
  mkdir -p "$PROJECT_DIR/src"
  printf 'code\n' > "$PROJECT_DIR/src/café.ts"
  commit_all_and_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == notice\ Docs\ discipline* ]] || { echo "$output"; false; }
  [[ "$output" == *"CHANGELOG.md: not updated despite code changes"* ]] || false
}

@test "143-pg: deleted code triggers a changelog notice but docs deletion does not" {
  mkdir -p "$PROJECT_DIR/src"
  printf 'code\n' > "$PROJECT_DIR/src/old.ts"
  printf 'docs\n' > "$PROJECT_DIR/old-doc.md"
  git -C "$PROJECT_DIR" add src/old.ts old-doc.md
  git -C "$PROJECT_DIR" commit -qm 'seed files'
  git -C "$PROJECT_DIR" rm -q old-doc.md
  commit_all_and_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == pass\ Docs\ discipline* ]] || { echo "$output"; false; }
  git -C "$PROJECT_DIR" rm -q src/old.ts
  commit_all_and_check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == notice\ Docs\ discipline* ]] || { echo "$output"; false; }
  [[ "$output" == *"CHANGELOG.md: not updated despite code changes"* ]] || false
}

@test "143-pg-r2: unpadded reference resolves Trellis numbered ADR (under strict mode)" {
  seed_base_config 'PROCESS_GATE_ADR_STRICT=1'
  local trellis_root
  trellis_root="$(cd "$BATS_TEST_DIRNAME/../../../.." && pwd -P)"
  mkdir -p "$PROJECT_DIR/docs/adr"
  cp "$trellis_root/docs/adr/0001-security-gate-stack-consolidation.md" "$PROJECT_DIR/docs/adr/"
  git -C "$PROJECT_DIR" add docs/adr
  git -C "$PROJECT_DIR" commit -qm 'seed real numbered ADR'
  printf '{"dependencies":{"new":"1.0.0"}}\n' > "$PROJECT_DIR/package.json"
  git -C "$PROJECT_DIR" add package.json
  git -C "$PROJECT_DIR" commit -qm 'change dependencies' -m 'Refs: ADR-1'
  run bash -c 'cd "$1" && exec bash "$2" --range=HEAD~1..HEAD' fixture "$PROJECT_DIR" "$SCRIPT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == pass\ Docs\ discipline* ]] || { echo "$output"; false; }
}

@test "143-pg-r2: full path cites Trellis date-named ADR without accepting prefixes (under strict mode)" {
  seed_base_config 'PROCESS_GATE_ADR_STRICT=1'
  local trellis_root path='docs/adr/2026-10-18-retire-astra-routing.md'
  trellis_root="$(cd "$BATS_TEST_DIRNAME/../../../.." && pwd -P)"
  mkdir -p "$PROJECT_DIR/docs/adr"
  cp "$trellis_root/$path" "$PROJECT_DIR/$path"
  git -C "$PROJECT_DIR" add "$path"
  git -C "$PROJECT_DIR" commit -qm 'seed real dated ADR'
  printf '{"dependencies":{"new":"1.0.0"}}\n' > "$PROJECT_DIR/package.json"
  git -C "$PROJECT_DIR" add package.json
  git -C "$PROJECT_DIR" commit -qm 'change dependencies' -m "Refs: [decision]($path)"
  run bash -c 'cd "$1" && exec bash "$2" --range=HEAD~1..HEAD' fixture "$PROJECT_DIR" "$SCRIPT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  printf '{"dependencies":{"other":"2.0.0"}}\n' > "$PROJECT_DIR/package.json"
  git -C "$PROJECT_DIR" add package.json
  git -C "$PROJECT_DIR" commit -qm 'change dependencies again' -m "Refs: ${path}-not-the-adr"
  run bash -c 'cd "$1" && exec bash "$2" --range=HEAD~1..HEAD' fixture "$PROJECT_DIR" "$SCRIPT"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"trigger path touched: package.json"* ]] || false
  printf '{"dependencies":{"prefix":"3.0.0"}}\n' > "$PROJECT_DIR/package.json"
  git -C "$PROJECT_DIR" add package.json
  git -C "$PROJECT_DIR" commit -qm 'change dependencies with prefixed path' -m "Refs: x${path}"
  run bash -c 'cd "$1" && exec bash "$2" --range=HEAD~1..HEAD' fixture "$PROJECT_DIR" "$SCRIPT"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"trigger path touched: package.json"* ]] || false
  printf '{"dependencies":{"another":"3.0.0"}}\n' > "$PROJECT_DIR/package.json"
  git -C "$PROJECT_DIR" add package.json
  git -C "$PROJECT_DIR" commit -qm 'change dependencies once more' -m 'Refs: ADR-2026'
  run bash -c 'cd "$1" && exec bash "$2" --range=HEAD~1..HEAD' fixture "$PROJECT_DIR" "$SCRIPT"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"trigger path touched: package.json"* ]] || false
}

@test "143-pg-r3: literal paths must name ADRs, not README or template files (under strict mode)" {
  seed_base_config 'PROCESS_GATE_ADR_STRICT=1'
  mkdir -p "$PROJECT_DIR/docs/adr"
  local name i=0
  for name in README.md template.md 0042-decision.md ADR-0043-decision.md adr-0044.md 2026-10-18-decision.md; do
    printf '# fixture\n' > "$PROJECT_DIR/docs/adr/$name"
  done
  git -C "$PROJECT_DIR" add docs/adr
  git -C "$PROJECT_DIR" commit -qm 'seed ADR directory'
  for name in README.md template.md; do
    i=$((i + 1))
    printf '{"dependencies":{"new":"%s.0.0"}}\n' "$i" > "$PROJECT_DIR/package.json"
    git -C "$PROJECT_DIR" add package.json
    git -C "$PROJECT_DIR" commit -qm 'change dependencies' -m "Refs: docs/adr/$name"
    run bash -c 'cd "$1" && exec bash "$2" --range=HEAD~1..HEAD' fixture "$PROJECT_DIR" "$SCRIPT"
    [ "$status" -eq 1 ] || { echo "accepted $name: $output"; false; }
    [[ "$output" == *"trigger path touched: package.json"* ]] || false
  done
  for name in 0042-decision.md ADR-0043-decision.md adr-0044.md 2026-10-18-decision.md; do
    i=$((i + 1))
    printf '{"dependencies":{"new":"%s.0.0"}}\n' "$i" > "$PROJECT_DIR/package.json"
    git -C "$PROJECT_DIR" add package.json
    git -C "$PROJECT_DIR" commit -qm 'change dependencies' -m "Refs: docs/adr/$name"
    run bash -c 'cd "$1" && exec bash "$2" --range=HEAD~1..HEAD' fixture "$PROJECT_DIR" "$SCRIPT"
    [ "$status" -eq 0 ] || { echo "rejected $name: $output"; false; }
    [[ "$output" == pass\ Docs\ discipline* ]] || { echo "$output"; false; }
  done
}

@test "143-pg-r2: numbered ADR filenames may carry ADR prefixes (under strict mode)" {
  seed_base_config 'PROCESS_GATE_ADR_STRICT=1'
  mkdir -p "$PROJECT_DIR/docs/adr"
  printf '# ADR\n' > "$PROJECT_DIR/docs/adr/ADR-0042-decision.md"
  printf '# ADR\n' > "$PROJECT_DIR/docs/adr/adr-0043-decision.md"
  git -C "$PROJECT_DIR" add docs/adr
  git -C "$PROJECT_DIR" commit -qm 'seed prefixed ADRs'
  local number
  for number in 42 43; do
    printf '{"dependencies":{"new":"%s.0.0"}}\n' "$number" > "$PROJECT_DIR/package.json"
    git -C "$PROJECT_DIR" add package.json
    git -C "$PROJECT_DIR" commit -qm 'change dependencies' -m "Refs: ADR-$number"
    run bash -c 'cd "$1" && exec bash "$2" --range=HEAD~1..HEAD' fixture "$PROJECT_DIR" "$SCRIPT"
    [ "$status" -eq 0 ] || { echo "$output"; false; }
    [[ "$output" == pass\ Docs\ discipline* ]] || { echo "$output"; false; }
  done
}

@test "143-pg-r2: symlink ADR cannot satisfy a reference but a tracked regular ADR can (under strict mode)" {
  seed_base_config 'PROCESS_GATE_ADR_STRICT=1'
  mkdir -p "$PROJECT_DIR/docs/adr"
  ln -s ../../missing "$PROJECT_DIR/docs/adr/0042-link.md"
  git -C "$PROJECT_DIR" add docs/adr/0042-link.md
  git -C "$PROJECT_DIR" commit -qm 'seed symlink ADR'
  printf '{"dependencies":{"new":"1.0.0"}}\n' > "$PROJECT_DIR/package.json"
  git -C "$PROJECT_DIR" add package.json
  git -C "$PROJECT_DIR" commit -qm 'change dependencies' -m 'Refs: ADR-0042'
  run bash -c 'cd "$1" && exec bash "$2" --range=HEAD~1..HEAD' fixture "$PROJECT_DIR" "$SCRIPT"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"trigger path touched: package.json"* ]] || false
  unlink "$PROJECT_DIR/docs/adr/0042-link.md"
  printf '# Real ADR\n' > "$PROJECT_DIR/docs/adr/0042-link.md"
  git -C "$PROJECT_DIR" add docs/adr/0042-link.md
  git -C "$PROJECT_DIR" commit -qm 'make ADR regular'
  printf '{"dependencies":{"new":"2.0.0"}}\n' > "$PROJECT_DIR/package.json"
  git -C "$PROJECT_DIR" add package.json
  git -C "$PROJECT_DIR" commit -qm 'change dependencies again' -m 'Refs: ADR-0042'
  run bash -c 'cd "$1" && exec bash "$2" --range=HEAD~1..HEAD' fixture "$PROJECT_DIR" "$SCRIPT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == pass\ Docs\ discipline* ]] || { echo "$output"; false; }
}

@test "143-pg-r2: changelog path enumeration failure is independently fatal" {
  git -C "$PROJECT_DIR" commit --allow-empty -qm 'chore: no changes'
  run bash -c 'cd "$1" && exec bash "$2" --range=HEAD~1..HEAD' fixture "$PROJECT_DIR" "$SCRIPT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  local mock_bin="$BATS_TEST_TMPDIR/mock-git" real_git
  real_git="$(command -v git)"
  mkdir "$mock_bin"
  printf '%s\n' '#!/bin/bash' \
    'case " $* " in *" --name-only --no-renames --diff-filter=ACMRDT -z "*) exit 73 ;; esac' \
    'exec "$REAL_GIT" "$@"' > "$mock_bin/git"
  chmod +x "$mock_bin/git"
  run env PATH="$mock_bin:$PATH" REAL_GIT="$real_git" \
    bash -c 'cd "$1" && exec bash "$2" --range=HEAD~1..HEAD' fixture "$PROJECT_DIR" "$SCRIPT"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"CHANGELOG: unable to enumerate changed paths"* ]] || false
}

@test "143-pg: ADR reference must resolve to an existing tracked ADR (under strict mode)" {
  seed_base_config 'PROCESS_GATE_ADR_STRICT=1'
  mkdir -p "$PROJECT_DIR/docs/adr"
  printf '# Existing ADR\n' > "$PROJECT_DIR/docs/adr/0001-decision.md"
  git -C "$PROJECT_DIR" add docs/adr/0001-decision.md
  git -C "$PROJECT_DIR" commit -qm 'seed existing decision'
  printf '# Untracked\n' > "$PROJECT_DIR/docs/adr/0099-untracked.md"
  printf '{"dependencies":{"new":"1.0.0"}}\n' > "$PROJECT_DIR/package.json"
  git -C "$PROJECT_DIR" add package.json
  git -C "$PROJECT_DIR" commit -qm 'change dependencies' -m 'See ADR-0099'
  run bash -c 'cd "$1" && exec bash "$2" --range=HEAD~1..HEAD' fixture "$PROJECT_DIR" "$SCRIPT"
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"trigger path touched: package.json"* ]] || false
  printf '{"dependencies":{"new":"1.0.0","another":"2.0.0"}}\n' > "$PROJECT_DIR/package.json"
  git -C "$PROJECT_DIR" add package.json
  git -C "$PROJECT_DIR" commit -qm 'change dependencies again' -m 'See ADR-0099 and ADR-0001'
  run bash -c 'cd "$1" && exec bash "$2" --range=HEAD~1..HEAD' fixture "$PROJECT_DIR" "$SCRIPT"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == pass\ Docs\ discipline* ]] || { echo "$output"; false; }
}
