#!/usr/bin/env bats
# fleet-marker-grep.sh (spec 087 W18/T61, SC-21): a payload tree or a
# native binary carrying the retired receipt marker grammar makes the
# sweep exit 1; a clean tree exits 0. Marker strings are built by
# concatenation so this guard file itself carries no marker text.

setup() {
  SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/fleet-marker-grep.XXXXXX")"
  SANDBOX="$(cd "$SANDBOX" && pwd -P)"
  REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
  SCRIPT="$REPO_ROOT/scripts/fleet-marker-grep.sh"
  MARKER='dod''-receipt'
  FOLLOWS='follow''-ups: none'
  mkdir -p "$SANDBOX/clean" "$SANDBOX/dirty" "$SANDBOX/binaries"
  printf 'all good\n' > "$SANDBOX/clean/ok.md"
  printf 'done. <!-- %s cmd="x" exit=0 diff="+1" --> <!-- %s -->\n' \
    "$MARKER" "$FOLLOWS" > "$SANDBOX/dirty/bad.md"
  printf '#!/bin/sh\necho %s\n' "$MARKER" > "$SANDBOX/binaries/trellis-hooks"
}

teardown() { rm -rf "$SANDBOX"; }

@test "fleet-marker-grep: a clean payload tree exits 0" {
  run bash "$SCRIPT" "$SANDBOX/clean"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "fleet-marker-grep: a marker in a payload tree exits 1 and names the file" {
  run bash "$SCRIPT" "$SANDBOX/dirty"
  [ "$status" -eq 1 ]
  [[ "$output" == *"dirty/bad.md"* ]] || false
}

@test "fleet-marker-grep: history dirs, the record file and the changelog stay out" {
  printf '<!-- %s -->\n' "$FOLLOWS" > "$SANDBOX/dirty/follow-ups.md"
  mkdir -p "$SANDBOX/dirty/specs"
  printf '<!-- %s -->\n' "$FOLLOWS" > "$SANDBOX/dirty/specs/old.md"
  printf '<!-- %s -->\n' "$FOLLOWS" > "$SANDBOX/dirty/CHANGELOG.md"
  rm "$SANDBOX/dirty/bad.md"
  run bash "$SCRIPT" "$SANDBOX/dirty"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "fleet-marker-grep: a marker string in a native binary exits 1" {
  run bash "$SCRIPT" --binaries "$SANDBOX/binaries"
  [ "$status" -eq 1 ]
  [[ "$output" == *"trellis-hooks"*"$MARKER"* ]] || false
}

@test "fleet-marker-grep: a clean binary exits 0" {
  printf '#!/bin/sh\necho all good\n' > "$SANDBOX/binaries/trellis-hooks"
  run bash "$SCRIPT" --binaries "$SANDBOX/binaries"
  [ "$status" -eq 0 ]
  [[ "$output" == *"checked 1 native binaries"* ]] || false
  [[ "$output" != *"$MARKER"* ]] || false
}

@test "fleet-marker-grep: symlinked trees below the root are followed" {
  mkdir -p "$SANDBOX/linked/.claude" "$SANDBOX/real/skills"
  printf '<!-- %s -->\n' "$FOLLOWS" > "$SANDBOX/real/skills/bad.md"
  ln -s "$SANDBOX/real/skills" "$SANDBOX/linked/.claude/skills"
  run bash "$SCRIPT" "$SANDBOX/linked"
  [ "$status" -eq 1 ]
  [[ "$output" == *"skills/bad.md"* ]] || false
}

@test "fleet-marker-grep: --releases sweeps only the named release" {
  local old="$SANDBOX/home/releases/1.0.0/payload/core-rules/native/aarch64-apple-darwin"
  local new="$SANDBOX/home/releases/2.0.0/payload/core-rules/native/aarch64-apple-darwin"
  mkdir -p "$old" "$new"
  printf 'old %s\n' "$MARKER" > "$old/trellis-hooks"
  printf 'clean\n' > "$new/trellis-hooks"
  run env TRELLIS_HOME="$SANDBOX/home" bash "$SCRIPT" --releases 2.0.0
  [ "$status" -eq 0 ]
  [[ "$output" == *"checked 1 native binaries"* ]] || false
  [[ "$output" != *"$MARKER"* ]] || false
  run env TRELLIS_HOME="$SANDBOX/home" bash "$SCRIPT" --releases 1.0.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"$MARKER"* ]] || false
}

@test "fleet-marker-grep: a release with no binary reports no binaries checked" {
  mkdir -p "$SANDBOX/home"
  run env TRELLIS_HOME="$SANDBOX/home" bash "$SCRIPT" --releases 9.9.9
  [ "$status" -eq 2 ]
  [[ "$output" == *"no binaries checked"* ]] || false
}

@test "fleet-marker-grep: fleet sweep follows core.hooksPath outside the project" {
  local proj="$SANDBOX/proj" home="$SANDBOX/home" hooks="$SANDBOX/external-hooks"
  mkdir -p "$proj/scripts" "$home" "$hooks"
  cp "$SCRIPT" "$proj/scripts/fleet-marker-grep.sh"
  git -C "$proj" init -q
  git -C "$proj" config core.hooksPath "$hooks"
  printf '#!/bin/sh\n# %s\n' "$MARKER" > "$hooks/commit-msg"
  jq -nc --arg root "$proj" '{projects:{fx:{status:"active",checkouts:{k:{root:$root,release:"9.9.9"}}}}}' > "$home/registry.json"
  run env TRELLIS_HOME="$home" bash "$proj/scripts/fleet-marker-grep.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"$hooks/commit-msg"* ]] || false
  [[ "$output" == *"no binaries checked"* ]] || false
}

@test "fleet-marker-grep: a missing payload path exits 2" {
  run bash "$SCRIPT" "$SANDBOX/no-such-dir"
  [ "$status" -eq 2 ]
}

@test "fleet-marker-grep: run from a linked worktree, the main checkout is swept" {
  local main="$SANDBOX/main" linked="$SANDBOX/linked" home="$SANDBOX/home"
  mkdir -p "$main/.claude/hooks" "$home"
  git -C "$main" init -q
  printf 'seed\n' > "$main/README.md"
  git -C "$main" add README.md
  git -C "$main" -c user.name=fx -c user.email=fx@example.invalid commit -qm seed
  git -C "$main" worktree add -q "$linked"
  mkdir -p "$linked/scripts"
  cp "$SCRIPT" "$linked/scripts/fleet-marker-grep.sh"
  printf '#!/bin/sh\n# %s\n' "$MARKER" > "$main/.claude/hooks/x.sh"
  run env TRELLIS_HOME="$home" bash "$linked/scripts/fleet-marker-grep.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"$main/.claude/hooks/x.sh"* ]] || false
}

@test "fleet-marker-grep: a nested record file below the payload root hits" {
  mkdir -p "$SANDBOX/dirty/core-rules/references"
  printf '<!-- %s -->\n' "$FOLLOWS" > "$SANDBOX/dirty/core-rules/references/follow""-ups.md"
  rm "$SANDBOX/dirty/bad.md"
  run bash "$SCRIPT" "$SANDBOX/dirty"
  [ "$status" -eq 1 ]
  [[ "$output" == *"core-rules/references/follow""-ups.md"* ]] || false
}

@test "fleet-marker-grep: a marker under a nested evals tree hits" {
  mkdir -p "$SANDBOX/dirty/skills/x/evals"
  printf '<!-- %s -->\n' "$FOLLOWS" > "$SANDBOX/dirty/skills/x/evals/case.md"
  rm "$SANDBOX/dirty/bad.md"
  run bash "$SCRIPT" "$SANDBOX/dirty"
  [ "$status" -eq 1 ]
  [[ "$output" == *"skills/x/evals/case.md"* ]] || false
}

@test "fleet-marker-grep: a payload root itself named specs is still swept" {
  mkdir -p "$SANDBOX/rootnamed/specs"
  printf '<!-- %s -->\n' "$FOLLOWS" > "$SANDBOX/rootnamed/specs/bad.md"
  run bash "$SCRIPT" "$SANDBOX/rootnamed/specs"
  [ "$status" -eq 1 ]
  [[ "$output" == *"rootnamed/specs/bad.md"* ]] || false
}

@test "fleet-marker-grep: a marker beside a non-UTF-8 byte hits under a UTF-8 locale" {
  printf 'caf\351 %s\n' "$MARKER" > "$SANDBOX/dirty/latin.md"
  rm "$SANDBOX/dirty/bad.md"
  run env LC_ALL=en_IN.UTF-8 bash "$SCRIPT" "$SANDBOX/dirty"
  [ "$status" -eq 1 ]
  [[ "$output" == *"dirty/latin.md"* ]] || false
}

@test "fleet-marker-grep: a copy of the script in another checkout does not hit itself" {
  mkdir -p "$SANDBOX/other/scripts"
  cp "$SCRIPT" "$SANDBOX/other/scripts/fleet-marker-grep.sh"
  run bash "$SCRIPT" "$SANDBOX/other"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "fleet-marker-grep: one missing release among present ones exits 2" {
  local present="$SANDBOX/home/releases/1.0.0/payload/core-rules/native/aarch64-apple-darwin"
  mkdir -p "$present"
  printf 'clean\n' > "$present/trellis-hooks"
  run env TRELLIS_HOME="$SANDBOX/home" bash "$SCRIPT" --releases 1.0.0,9.9.9
  [ "$status" -eq 2 ]
  [[ "$output" == *"checked 1 native binaries"* ]] || false
  [[ "$output" == *"release 9.9.9"* ]] || false
}

@test "fleet-marker-grep: an empty binary directory among checked binaries exits 2" {
  printf '#!/bin/sh\necho all good\n' > "$SANDBOX/binaries/trellis-hooks"
  mkdir -p "$SANDBOX/empty-binaries"
  run bash "$SCRIPT" --binaries "$SANDBOX/binaries" --binaries "$SANDBOX/empty-binaries"
  [ "$status" -eq 2 ]
  [[ "$output" == *"checked 1 native binaries"* ]] || false
}

@test "fleet-marker-grep: --binaries takes one value, so a following payload dir is swept" {
  printf '#!/bin/sh\necho all good\n' > "$SANDBOX/binaries/trellis-hooks"
  run bash "$SCRIPT" --binaries "$SANDBOX/binaries" "$SANDBOX/dirty"
  [ "$status" -eq 1 ]
  [[ "$output" == *"dirty/bad.md"* ]] || false
}

@test "fleet-marker-grep: a missing registered root exits 2 even with clean binaries" {
  local proj="$SANDBOX/proj" home="$SANDBOX/home" gone="$SANDBOX/gone"
  local rel="$home/releases/1.0.0/payload/core-rules/native/aarch64-apple-darwin"
  mkdir -p "$proj/scripts" "$rel"
  cp "$SCRIPT" "$proj/scripts/fleet-marker-grep.sh"
  git -C "$proj" init -q
  printf 'clean\n' > "$rel/trellis-hooks"
  jq -nc --arg root "$gone" '{projects:{fx:{status:"active",checkouts:{k:{root:$root,release:"1.0.0"}}}}}' > "$home/registry.json"
  run env TRELLIS_HOME="$home" bash "$proj/scripts/fleet-marker-grep.sh"
  [ "$status" -eq 2 ]
  [[ "$output" == *"registered root missing: $gone"* ]] || false
  [[ "$output" == *"checked 1 native binaries"* ]] || false
}

@test "fleet-marker-grep: rendered settings files past the two fixed names are swept" {
  local proj="$SANDBOX/proj" home="$SANDBOX/home"
  mkdir -p "$proj/scripts" "$proj/.claude" "$home"
  cp "$SCRIPT" "$proj/scripts/fleet-marker-grep.sh"
  git -C "$proj" init -q
  printf '{ "note": "%s" }\n' "$MARKER" > "$proj/.claude/settings.custom.json"
  jq -nc --arg root "$proj" '{projects:{fx:{status:"active",checkouts:{k:{root:$root,release:"9.9.9"}}}}}' > "$home/registry.json"
  run env TRELLIS_HOME="$home" bash "$proj/scripts/fleet-marker-grep.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *".claude/settings.custom.json"* ]] || false
}

@test "fleet-marker-grep: a marker under a skill evals tree hits in fleet mode" {
  local proj="$SANDBOX/proj" home="$SANDBOX/home"
  mkdir -p "$proj/scripts" "$proj/.claude/skills/x/evals" "$home"
  cp "$SCRIPT" "$proj/scripts/fleet-marker-grep.sh"
  git -C "$proj" init -q
  printf '<!-- %s -->\n' "$FOLLOWS" > "$proj/.claude/skills/x/evals/case.md"
  jq -nc --arg root "$proj" '{projects:{fx:{status:"active",checkouts:{k:{root:$root,release:"9.9.9"}}}}}' > "$home/registry.json"
  run env TRELLIS_HOME="$home" bash "$proj/scripts/fleet-marker-grep.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"skills/x/evals/case.md"* ]] || false
}
