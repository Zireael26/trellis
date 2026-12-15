#!/usr/bin/env bats

load helpers
bats_require_minimum_version 1.5.0

CORE="$HOOKS_DIR/lib/ui-verify-core.sh"
CANONICAL_HOOK="$HOOKS_DIR/ui-verify.sh"
CODEX_HOOK="$CODEX_HOOKS_DIR/ui-verify.sh"

setup() {
  PROJECT_DIR="$BATS_TEST_TMPDIR/project"
  mkdir -p "$PROJECT_DIR"
  git -C "$PROJECT_DIR" init -q
  printf '%s\n' 'export const View = () => null;' > "$PROJECT_DIR/view.tsx"
  git -C "$PROJECT_DIR" add view.tsx
  git -C "$PROJECT_DIR" -c user.name=test -c user.email=test@example.com commit -q -m init
  printf '%s\n' '// changed' >> "$PROJECT_DIR/view.tsx"
}

run_core() {
  local stderr_file="$BATS_TEST_TMPDIR/core.stderr"
  if output="$(env "$@" /bin/bash "$CORE" "$PROJECT_DIR" 2>"$stderr_file")"; then
    status=0
  else
    status=$?
  fi
  stderr="$(cat "$stderr_file")"
}

json_field() {
  printf '%s' "$output" | jq -r "$1"
}

make_path_without_perl() {
  local out="$BATS_TEST_TMPDIR/no-perl-bin" cmd source
  mkdir -p "$out"
  for cmd in git grep sort awk head jq sed tr; do
    source="$(command -v "$cmd")"
    ln -sf "$source" "$out/$cmd"
  done
  cat > "$out/npx" <<'SH'
#!/bin/sh
: > "$PROBE_MARKER"
exit 0
SH
  chmod +x "$out/npx"
  printf '%s' "$out"
}

make_failing_git_path() {
  local out="$BATS_TEST_TMPDIR/failing-git-bin" cmd source real_git
  mkdir -p "$out"
  real_git="$(command -v git)"
  for cmd in grep sort awk head jq sed tr perl; do
    source="$(command -v "$cmd")"
    ln -sf "$source" "$out/$cmd"
  done
  cat > "$out/git" <<SH
#!/bin/sh
if [ "\${1:-}" = "diff" ]; then
  exit 73
fi
exec "$real_git" "\$@"
SH
  chmod +x "$out/git"
  printf '%s' "$out"
}

deploy_wrapper() {
  local harness="$1" wrapper="$2" deps="$3" deploy
  deploy="$BATS_TEST_TMPDIR/$harness/hooks"
  mkdir -p "$deploy/lib"
  cp "$wrapper" "$deploy/ui-verify.sh"
  cp "$deps" "$deploy/lib/deps.sh"
  cp "${deps%/*}/deps-heavy.sh" "$deploy/lib/deps-heavy.sh"
  cp "$CORE" "$deploy/lib/ui-verify-core.sh"
  printf '%s' "$deploy/ui-verify.sh"
}

run_wrapper() {
  local hook="$1" tool_path="$2" stderr_file="$BATS_TEST_TMPDIR/wrapper.stderr"
  shift 2
  if output="$(printf '%s' '{}' | env PATH="$tool_path:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" \
    UI_SHOT_CMD=/usr/bin/true UI_VERIFY_TIMEOUT=2 "$@" /bin/bash "$hook" 2>"$stderr_file")"; then
    status=0
  else
    status=$?
  fi
  stderr="$(cat "$stderr_file")"
}

@test "T27 R1: only Boolean true suppresses active UI verification on both twins" {
  local harness hook input bin="$BATS_TEST_TMPDIR/strict-ui-tools"
  mkdir -p "$bin"
  cat > "$bin/curl" <<'STRICT_UI'
#!/bin/sh
printf 'probe\n' >> "$PROBE_MARKER"
exit 0
STRICT_UI
  chmod +x "$bin/curl"
  for harness in claude codex; do
    if [ "$harness" = claude ]; then hook=$(deploy_wrapper "$harness" "$CANONICAL_HOOK" "$HOOKS_DIR/lib/deps.sh");
    else hook=$(deploy_wrapper "$harness" "$CODEX_HOOK" "$CODEX_HOOKS_DIR/lib/deps.sh"); fi
    export PROBE_MARKER="$BATS_TEST_TMPDIR/probe-$harness"
    run --separate-stderr env PATH="$bin:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" \
      UI_SHOT_CMD=/usr/bin/true UI_VERIFY_TIMEOUT=10 bash "$hook" <<< '{"stop_hook_active":true}'
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ ! -e "$PROBE_MARKER" ]
    for input in '{"stop_hook_active":"true"}' '{"stop_hook_active":"true\u0000\n"}'; do
      run --separate-stderr env PATH="$bin:$PATH" CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" \
        UI_SHOT_CMD=/usr/bin/true UI_VERIFY_TIMEOUT=10 bash "$hook" <<< "$input"
      if [ "$harness" = claude ]; then [ "$status" -eq 2 ]; else [ "$status" -eq 0 ]; fi
      printf '%s' "$output" | jq -e '.decision == "block" and (.reason | contains("screenshot produced no artifact"))' >/dev/null
      [ -e "$PROBE_MARKER" ]
    done
  done
}

@test "R2 M2: many changed paths use a bounded number of grep processes" {
  local bin="$BATS_TEST_TMPDIR/grep-bin" trace="$BATS_TEST_TMPDIR/grep-trace" real_grep i
  mkdir -p "$bin" "$PROJECT_DIR/many"
  real_grep="$(command -v grep)"
  cat > "$bin/grep" <<'EOF'
#!/bin/sh
printf x >> "$GREP_TRACE"
exec "$REAL_GREP" "$@"
EOF
  chmod +x "$bin/grep"
  git -C "$PROJECT_DIR" checkout -- view.tsx
  for ((i=0; i<250; i++)); do printf 'ordinary\n' > "$PROJECT_DIR/many/file-$i.txt"; done
  : > "$trace"
  run_core PATH="$bin:$PATH" GREP_TRACE="$trace" REAL_GREP="$real_grep"
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = skip ]
  [ "$(wc -c < "$trace" | tr -d ' ')" -le 3 ]
}

@test "R2 L3: an unknown committed range still checks the full uncommitted UI diff" {
  local tools="$BATS_TEST_TMPDIR/unknown-ui-tools"
  mkdir -p "$tools"
  printf '#!/bin/sh\nexit 0\n' > "$tools/curl"
  chmod +x "$tools/curl"
  run_core PATH="$tools:$PATH" UI_TURN_STATUS=unknown UI_SHOT_CMD=/usr/bin/true UI_VERIFY_TIMEOUT=2
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = block ]
}

# record_at <project> <head> — last-verified.json names <head> as the HEAD of
# the last recorded Stop. ui-verify reads only that HEAD.
record_at() {
  bash -c 'source "$1"; _se_last_verified_write "$2" "$3 $(printf "%064d" 0)" claude 1 "" "" x' \
    _ "$HOOKS_DIR/lib/deps.sh" "$1" "$2"
  [ -f "$1/.git/trellis-local/last-verified.json" ]
}

@test "143-stop committed UI changes since the last recorded Stop stay visible until it moves" {
  local tools="$BATS_TEST_TMPDIR/ui-turn-tools" harness hook project event base orphan
  mkdir -p "$tools" "$BATS_TEST_TMPDIR/home" "$BATS_TEST_TMPDIR/trellis"
  export HOME="$BATS_TEST_TMPDIR/home" TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis"
  export TRELLIS_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)"
  printf '#!/bin/sh\nexit 0\n' > "$tools/curl"
  printf '#!/bin/sh\nprintf image > "$2"\n' > "$tools/screenshot"
  chmod +x "$tools/curl" "$tools/screenshot"
  # The production macOS Bash 3.2 must parse both wrappers and the core.
  ln -s /bin/bash "$tools/bash"
  for harness in claude codex; do
    project="$BATS_TEST_TMPDIR/ui-turn-$harness"
    mkdir -p "$project"
    git -C "$project" init -q
    git -C "$project" config user.name test
    git -C "$project" config user.email test@example.invalid
    printf 'export const view = 1;\n' > "$project/view.tsx"
    git -C "$project" add view.tsx
    git -C "$project" commit -qm base
    base="$(git -C "$project" rev-parse HEAD)"
    export CLAUDE_PROJECT_DIR="$project" CODEX_PROJECT_DIR="$project"
    if [ "$harness" = claude ]; then hook="$CANONICAL_HOOK"; else hook="$CODEX_HOOK"; fi
    event='{"session_id":"ui-turn"}'
    record_at "$project" "$base"
    printf 'export const later = 2;\n' >> "$project/view.tsx"
    git -C "$project" add view.tsx
    git -C "$project" commit -qm ui-change
    run --separate-stderr env PATH="$tools:$PATH" UI_SHOT_CMD=/usr/bin/true UI_VERIFY_TIMEOUT=2 /bin/bash "$hook" <<<"$event"
    if [ "$harness" = claude ]; then [ "$status" -eq 2 ]; else [ "$status" -eq 0 ]; fi
    printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null
    # No state is consumed: until a screenshot succeeds, a retry blocks again,
    # in any session.
    run --separate-stderr env PATH="$tools:$PATH" UI_SHOT_CMD=/usr/bin/true UI_VERIFY_TIMEOUT=2 bash "$hook" <<<'{"session_id":"other-session"}'
    printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null
    run --separate-stderr env PATH="$tools:$PATH" UI_SHOT_CMD="$tools/screenshot" UI_VERIFY_TIMEOUT=2 bash "$hook" <<<"$event"
    [ "$status" -eq 0 ]
    [[ "$output" == *'screenshot saved'* ]] || false
    # Once a Stop records the new HEAD, those commits are behind it.
    record_at "$project" "$(git -C "$project" rev-parse HEAD)"
    run --separate-stderr env PATH="$tools:$PATH" UI_SHOT_CMD=/usr/bin/true UI_VERIFY_TIMEOUT=2 bash "$hook" <<<"$event"
    [ "$status" -eq 0 ]; [ -z "$output" ]

    # A recorded HEAD that left the history makes the commits since unknown:
    # an advisory, never a silent no-UI skip.
    orphan="$(git -C "$project" commit-tree -m orphan "$(git -C "$project" hash-object -t tree /dev/null)")"
    record_at "$project" "$orphan"
    printf '// another change\n' >> "$project/view.tsx"
    git -C "$project" add view.tsx
    git -C "$project" commit -qm another-ui-change
    run --separate-stderr env PATH="$tools:$PATH" UI_SHOT_CMD=/usr/bin/true UI_VERIFY_TIMEOUT=2 bash "$hook" <<<"$event"
    [ "$status" -eq 0 ]
    [[ "$output" == *'the commits since the last recorded Stop are unknown'* ]] || false
    [[ "$output" != *'"decision":"block"'* ]] || false
  done
}

@test "143-stop committed UI paths are not inspected without a recorded Stop" {
  export HOME="$BATS_TEST_TMPDIR/home" TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis"
  mkdir -p "$HOME" "$TRELLIS_HOME"
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR"
  export TRELLIS_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)"
  git -C "$PROJECT_DIR" -c user.name=test -c user.email=test@example.com commit -qam ui-change
  local hook
  for hook in "$CANONICAL_HOOK" "$CODEX_HOOK"; do
    run --separate-stderr bash "$hook" <<<'{"session_id":"missing"}'
    [ "$status" -eq 0 ]; [ -z "$output" ]
  done
}

@test "143-stop UI gate detects unusual untracked and tracked filenames" {
  local tools="$BATS_TEST_TMPDIR/ui-tools" file="$PROJECT_DIR/Café.tsx"
  mkdir -p "$tools"
  printf '#!/bin/sh\nexit 0\n' > "$tools/curl"
  chmod +x "$tools/curl"
  git -C "$PROJECT_DIR" checkout -- view.tsx
  printf 'export const café = 1;\n' > "$file"
  run_core PATH="$tools:$PATH" UI_SHOT_CMD=/usr/bin/true UI_VERIFY_TIMEOUT=2
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = block ]
  git -C "$PROJECT_DIR" add 'Café.tsx'
  git -C "$PROJECT_DIR" -c user.name=test -c user.email=test@example.com commit -qm unicode
  printf '// change\n' >> "$file"
  run_core PATH="$tools:$PATH" UI_SHOT_CMD=/usr/bin/true UI_VERIFY_TIMEOUT=2
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = block ]
  git -C "$PROJECT_DIR" checkout -- 'Café.tsx'
  printf 'not a UI file\n' > "$PROJECT_DIR/"$'fake.tsx\nnotes.txt'
  run_core PATH="$tools:$PATH" UI_SHOT_CMD=/usr/bin/true UI_VERIFY_TIMEOUT=2
  [ "$(json_field '.verdict')" = skip ]
  printf 'export const x = 1;\n' > "$PROJECT_DIR/quote\"file.tsx"
  run_core PATH="$tools:$PATH" UI_SHOT_CMD=/usr/bin/true UI_VERIFY_TIMEOUT=2
  [ "$(json_field '.verdict')" = block ]
  run_core PATH="$tools:$PATH" UI_SHOT_CMD=/usr/bin/true UI_VERIFY_TIMEOUT=2 UI_REGEX='\.css$'
  [ "$(json_field '.verdict')" = skip ]
}

@test "143-stop UI gate still skips unusual non-UI filenames" {
  git -C "$PROJECT_DIR" checkout -- view.tsx
  printf 'not a UI file\n' > "$PROJECT_DIR/Café.txt"
  run_core
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = skip ]
}

@test "Codex wrapper selects .pi config only for TRELLIS_HARNESS=pi" {
  local codex tools
  tools="$BATS_TEST_TMPDIR/wrapper-tools"
  mkdir -p "$tools" "$PROJECT_DIR/.codex/hooks" "$PROJECT_DIR/.pi/hooks"
  printf '%s\n' "UI_REGEX='['" > "$PROJECT_DIR/.codex/hooks/config.sh"
  printf '%s\n' "UI_REGEX='\\.never-matches$'" > "$PROJECT_DIR/.pi/hooks/config.sh"
  codex="$(deploy_wrapper codex "$CODEX_HOOK" "$CODEX_HOOKS_DIR/lib/deps.sh")"

  run_wrapper "$codex" "$tools" TRELLIS_HARNESS=pi CODEX_PROJECT_DIR="$PROJECT_DIR"

  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -z "$stderr" ]
}

@test "invalid UI_REGEX produces an advisory rather than a skip" {
  run_core UI_REGEX='['

  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "advisory" ]
  [[ "$(json_field '.reason')" == *"UI_REGEX"* ]] || false
}

@test "git inspection failure produces an advisory rather than a skip" {
  local tool_path
  tool_path="$(make_failing_git_path)"

  run_core PATH="$tool_path"

  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "advisory" ]
  [[ "$(json_field '.reason')" == *"git"* ]] || false
}

@test "missing Perl is advisory and does not invoke an uncapped visual probe" {
  local tool_path marker
  marker="$BATS_TEST_TMPDIR/probe-invoked"
  tool_path="$(make_path_without_perl)"

  run_core PATH="$tool_path" PROBE_MARKER="$marker"

  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "advisory" ]
  [[ "$(json_field '.reason')" == *"Perl"* ]] || false
  [ ! -e "$marker" ]
}

@test "canonical exits 2 and Codex exits 0 with the same block JSON" {
  local canonical codex tools canonical_output canonical_status
  tools="$BATS_TEST_TMPDIR/wrapper-tools"
  mkdir -p "$tools"
  cat > "$tools/curl" <<'SH'
#!/bin/sh
exit 0
SH
  chmod +x "$tools/curl"

  canonical="$(deploy_wrapper canonical "$CANONICAL_HOOK" "$HOOKS_DIR/lib/deps.sh")"
  codex="$(deploy_wrapper codex "$CODEX_HOOK" "$CODEX_HOOKS_DIR/lib/deps.sh")"

  run_wrapper "$canonical" "$tools"
  canonical_output="$output"
  canonical_status="$status"

  run_wrapper "$codex" "$tools"

  [ "$canonical_status" -eq 2 ]
  [ "$status" -eq 0 ]
  [ "$canonical_output" = "$output" ]
  [ "$(printf '%s' "$output" | jq -r '.decision')" = "block" ]
  [[ "$(printf '%s' "$output" | jq -r '.reason')" == "UI-visible change requires visual verification. "* ]] || false
}

@test "sweep-fx1: run_with_timeout kills the whole process group (no orphan)" {
  # shellcheck disable=SC1090
  . "$CORE"
  local _sweep_start _sweep_end _sweep_elapsed
  _sweep_start=$(date +%s)
  run run_with_timeout 1 sh -c 'sleep 47 & wait'
  [ "$status" -eq 142 ]
  _sweep_end=$(date +%s)
  _sweep_elapsed=$((_sweep_end - _sweep_start))
  [ "$_sweep_elapsed" -lt 5 ]
  sleep 0.5
  # An orphaned sleep would be reparented to PID 1; the test harness itself
  # contains "sleep 47" in its command line but with a different PPID, so only
  # PPID 1 counts as an orphan.
  ! ps -eo ppid,command 2>/dev/null | awk '$1==1 && $2=="sleep" && $3=="47" { found=1 } END { exit !found }' || {
    pkill -f "sleep 47" 2>/dev/null || true
    false
  }
  pkill -f "sleep 47" 2>/dev/null || true
}

@test "sweep-fx1: non-numeric timeout falls back to bounded default" {
  # shellcheck disable=SC1090
  . "$CORE"
  run run_with_timeout abc sh -c 'echo hi; exit 7'
  [ "$status" -eq 7 ]
  [[ "$output" == *"hi"* ]] || false
  run run_with_timeout abc sleep 25
  [ "$status" -eq 142 ]
}

@test "u173: static HTML with no server passes via file:// and captures up to 3 sorted pages" {
  local tools="$BATS_TEST_TMPDIR/static-tools" log="$BATS_TEST_TMPDIR/shot.log"
  local proj_real
  mkdir -p "$tools" "$PROJECT_DIR/sub"
  proj_real="$(CDPATH='' cd -P "$PROJECT_DIR" && pwd -P)"
  printf '#!/bin/sh\nexit 7\n' > "$tools/curl"
  cat > "$tools/shot" <<'SH'
#!/bin/sh
printf '%s\t%s\n' "$1" "$2" >> "$SHOT_LOG"
printf 'pngdata' > "$2"
SH
  chmod +x "$tools/curl" "$tools/shot"
  git -C "$PROJECT_DIR" checkout -- view.tsx
  printf '<h1>a</h1>\n' > "$PROJECT_DIR/a.html"
  printf '<h1>b</h1>\n' > "$PROJECT_DIR/b.html"
  printf '<h1>c</h1>\n' > "$PROJECT_DIR/c.html"
  printf '<h1>d</h1>\n' > "$PROJECT_DIR/sub/d.html"
  : > "$log"

  run_core PATH="$tools:$PATH" UI_SHOT_CMD="$tools/shot" UI_VERIFY_TIMEOUT=5 SHOT_LOG="$log"
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "pass" ]
  [ "$(json_field '.artifacts | length')" -eq 3 ]
  [ "$(wc -l < "$log" | tr -d ' ')" -eq 3 ]
  grep -q "^file://${proj_real}/a.html	" "$log"
  grep -q "^file://${proj_real}/b.html	" "$log"
  grep -q "^file://${proj_real}/c.html	" "$log"
  ! grep -q "sub/d.html" "$log"
  local reason
  reason="$(json_field '.reason')"
  [[ "$reason" == *"a.html"* && "$reason" == *"b.html"* && "$reason" == *"c.html"* ]] || { echo "$reason"; false; }
  local art
  for art in $(printf '%s' "$output" | jq -r '.artifacts[]'); do
    [ -s "$art" ]
  done
}

@test "u173: static HTML capture through Claude and Codex wrappers reports captured pages" {
  local tools="$BATS_TEST_TMPDIR/static-wrap-tools" harness hook
  mkdir -p "$tools"
  printf '#!/bin/sh\nexit 7\n' > "$tools/curl"
  printf '#!/bin/sh\nprintf pngdata > "$2"\n' > "$tools/shot"
  chmod +x "$tools/curl" "$tools/shot"
  git -C "$PROJECT_DIR" checkout -- view.tsx
  printf '<h1>page</h1>\n' > "$PROJECT_DIR/index.html"

  for harness in claude codex; do
    if [ "$harness" = claude ]; then
      hook="$(deploy_wrapper claude "$CANONICAL_HOOK" "$HOOKS_DIR/lib/deps.sh")"
    else
      hook="$(deploy_wrapper codex "$CODEX_HOOK" "$CODEX_HOOKS_DIR/lib/deps.sh")"
    fi
    run_wrapper "$hook" "$tools" UI_SHOT_CMD="$tools/shot"
    [ "$status" -eq 0 ]
    [[ "$output" == *"index.html"* && "$output" == *"static"* && "$output" == *"saved to"* ]] || { echo "$harness: $output"; false; }
  done
}

@test "u173: static HTML capture that produces no artifact blocks like the server path" {
  local tools="$BATS_TEST_TMPDIR/static-block-tools"
  mkdir -p "$tools"
  printf '#!/bin/sh\nexit 7\n' > "$tools/curl"
  chmod +x "$tools/curl"
  git -C "$PROJECT_DIR" checkout -- view.tsx
  printf '<h1>page</h1>\n' > "$PROJECT_DIR/index.html"

  run_core PATH="$tools:$PATH" UI_SHOT_CMD=/usr/bin/true UI_VERIFY_TIMEOUT=5
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "block" ]
  [[ "$(json_field '.reason')" == *"screenshot produced no artifact"* ]] || { echo "$output"; false; }
}

@test "u173: CSS-only change with no server stays advisory and names .trellis.json ui_verify" {
  local tools="$BATS_TEST_TMPDIR/css-tools" marker="$BATS_TEST_TMPDIR/css-shot-called"
  mkdir -p "$tools"
  printf '#!/bin/sh\nexit 7\n' > "$tools/curl"
  printf '#!/bin/sh\n: > "$SHOT_CALLED"\nprintf pngdata > "$2"\n' > "$tools/shot"
  chmod +x "$tools/curl" "$tools/shot"
  git -C "$PROJECT_DIR" checkout -- view.tsx
  printf 'body { color: red; }\n' > "$PROJECT_DIR/styles.css"

  run_core PATH="$tools:$PATH" UI_SHOT_CMD="$tools/shot" UI_VERIFY_TIMEOUT=5 SHOT_CALLED="$marker"
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "advisory" ]
  [ ! -e "$marker" ]
  local reason
  reason="$(json_field '.reason')"
  [[ "$reason" == *".trellis.json"* && "$reason" == *"ui_verify"* ]] || { echo "$reason"; false; }
  [[ "$reason" != *"set UI_PORT/UI_PATH"* ]] || { echo "$reason"; false; }
}

@test "u173: static verification refuses symlink escapes outside project root" {
  local tools="$BATS_TEST_TMPDIR/sym-tools" outside="$BATS_TEST_TMPDIR/outside" marker="$BATS_TEST_TMPDIR/sym-shot-called"
  mkdir -p "$tools" "$outside"
  printf '<h1>secret</h1>\n' > "$outside/secret.html"
  printf '#!/bin/sh\nexit 7\n' > "$tools/curl"
  printf '#!/bin/sh\n: > "$SHOT_CALLED"\nprintf pngdata > "$2"\n' > "$tools/shot"
  chmod +x "$tools/curl" "$tools/shot"
  git -C "$PROJECT_DIR" checkout -- view.tsx
  ln -s "$outside/secret.html" "$PROJECT_DIR/escape.html"

  run_core PATH="$tools:$PATH" UI_SHOT_CMD="$tools/shot" UI_VERIFY_TIMEOUT=5 SHOT_CALLED="$marker"
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "advisory" ]
  [ ! -e "$marker" ]
  [[ "$(json_field '.reason')" == *"outside"* || "$(json_field '.reason')" == *"symlink"* ]] || { echo "$output"; false; }

  # Directory symlink escape is also refused.
  rm -f "$PROJECT_DIR/escape.html"
  ln -s "$outside" "$PROJECT_DIR/linked"
  run_core PATH="$tools:$PATH" UI_SHOT_CMD="$tools/shot" UI_VERIFY_TIMEOUT=5 SHOT_CALLED="$marker"
  # Untracked directory symlink: git ls-files reports "linked" (not .html), so also test tracked nested file via dir symlink.
  rm -f "$PROJECT_DIR/linked"
  mkdir -p "$PROJECT_DIR/sub"
  printf '<h1>ok</h1>\n' > "$PROJECT_DIR/sub/page.html"
  git -C "$PROJECT_DIR" add sub/page.html
  git -C "$PROJECT_DIR" -c user.name=test -c user.email=test@example.com commit -qm sub
  rm -rf "$PROJECT_DIR/sub"
  ln -s "$outside" "$PROJECT_DIR/sub"
  printf '<h1>secret</h1>\n' > "$outside/page.html"
  run_core PATH="$tools:$PATH" UI_SHOT_CMD="$tools/shot" UI_VERIFY_TIMEOUT=5 SHOT_CALLED="$marker"
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "advisory" ]
  [ ! -e "$marker" ]
}

@test "u173: ui_verify.exclude globs in .trellis.json exclude generated UI paths" {
  local tools="$BATS_TEST_TMPDIR/excl-tools" log="$BATS_TEST_TMPDIR/excl-shot.log"
  mkdir -p "$tools" "$PROJECT_DIR/dist" "$PROJECT_DIR/docs/artifacts" "$PROJECT_DIR/studios/a/web-astra/dist" "$PROJECT_DIR/src"
  printf '#!/bin/sh\nexit 7\n' > "$tools/curl"
  cat > "$tools/shot" <<'SH'
#!/bin/sh
printf '%s\n' "$1" >> "$SHOT_LOG"
printf 'pngdata' > "$2"
SH
  chmod +x "$tools/curl" "$tools/shot"
  git -C "$PROJECT_DIR" checkout -- view.tsx
  printf '{"schema_version":1,"project_id":"ui-excl","ui_verify":{"exclude":["dist/**","docs/artifacts/**","studios/*/web-astra/dist/**"]}}\n' \
    > "$PROJECT_DIR/.trellis.json"
  commit_manifest
  printf '<h1>gen</h1>\n' > "$PROJECT_DIR/dist/index.html"
  printf 'body{}\n' > "$PROJECT_DIR/docs/artifacts/report.css"
  printf '<h1>gen2</h1>\n' > "$PROJECT_DIR/studios/a/web-astra/dist/page.html"

  run_core PATH="$tools:$PATH" UI_SHOT_CMD="$tools/shot" UI_VERIFY_TIMEOUT=5 SHOT_LOG="$log"
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "skip" ]
  [ ! -e "$log" ]

  # A non-excluded source HTML file is still captured while excluded ones are skipped.
  printf '<h1>src</h1>\n' > "$PROJECT_DIR/src/index.html"
  run_core PATH="$tools:$PATH" UI_SHOT_CMD="$tools/shot" UI_VERIFY_TIMEOUT=5 SHOT_LOG="$log"
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "pass" ]
  [ "$(wc -l < "$log" | tr -d ' ')" -eq 1 ]
  grep -q '/src/index.html$' "$log"
  ! grep -q '/dist/' "$log"
}

@test "u173: ui_verify port, path, and static settings are read from .trellis.json without env vars" {
  local tools="$BATS_TEST_TMPDIR/cfg-tools" curl_log="$BATS_TEST_TMPDIR/curl.log" shot_log="$BATS_TEST_TMPDIR/cfg-shot.log"
  mkdir -p "$tools"
  cat > "$tools/curl" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$CURL_LOG"
exit 7
SH
  cat > "$tools/shot" <<'SH'
#!/bin/sh
printf '%s\n' "$1" >> "$SHOT_LOG"
printf 'pngdata' > "$2"
SH
  chmod +x "$tools/curl" "$tools/shot"
  git -C "$PROJECT_DIR" checkout -- view.tsx
  printf '<h1>home</h1>\n' > "$PROJECT_DIR/index.html"

  # static: false disables static file:// capture and probes configured port/path.
  printf '{"schema_version":1,"project_id":"ui-cfg","ui_verify":{"port":4321,"path":"/app","static":false}}\n' \
    > "$PROJECT_DIR/.trellis.json"
  commit_manifest
  : > "$curl_log"
  run_core -u UI_PORT -u UI_PATH -u UI_STATIC PATH="$tools:$PATH" UI_SHOT_CMD="$tools/shot" UI_VERIFY_TIMEOUT=5 CURL_LOG="$curl_log" SHOT_LOG="$shot_log"
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "advisory" ]
  grep -q 'http://localhost:4321/app' "$curl_log"
  [ ! -e "$shot_log" ]
  [[ "$(json_field '.reason')" == *"http://localhost:4321/app"* ]] || { echo "$output"; false; }

  # static: true skips dev-server probe and captures index.html via file:// directly.
  printf '{"schema_version":1,"project_id":"ui-cfg","ui_verify":{"port":4321,"path":"/app","static":true}}\n' \
    > "$PROJECT_DIR/.trellis.json"
  commit_manifest
  : > "$curl_log"
  run_core -u UI_PORT -u UI_PATH -u UI_STATIC PATH="$tools:$PATH" UI_SHOT_CMD="$tools/shot" UI_VERIFY_TIMEOUT=5 CURL_LOG="$curl_log" SHOT_LOG="$shot_log"
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "pass" ]
  [ ! -s "$curl_log" ]
  grep -q '/index.html$' "$shot_log"
}

commit_manifest() {
  git -C "$PROJECT_DIR" add .trellis.json
  git -C "$PROJECT_DIR" -c user.name=test -c user.email=test@example.com commit -qm manifest
}

setup_capture() {
  local tools="$BATS_TEST_TMPDIR/tools"
  mkdir -p "$tools"
  export SHOT_LOG="$BATS_TEST_TMPDIR/shots" UI_SHOT_CMD="$tools/shot" PATH="$tools:$PATH"
  unset UI_PORT UI_PATH UI_STATIC
  printf '#!/bin/sh\nexit 0\n' > "$tools/curl"
  cat > "$tools/shot" <<'SH'
#!/bin/sh
printf '%s\n' "$1" >> "$SHOT_LOG"
case "$SHOT_MODE" in
  static-only) case "$1" in file://*) ;; *) exit 1 ;; esac ;;
  link) ln -sf "$OUTSIDE" "$2"; exit $? ;;
esac
printf png > "$2"
SH
  chmod +x "$tools/curl" "$tools/shot"
  git -C "$PROJECT_DIR" checkout -- view.tsx
  : > "$PROJECT_DIR/view.html"
}

assert_policy_ignored() {
  run_core SHOT_MODE=static-only
  echo "$output"
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = block ]
  [ "$(tail -1 "$SHOT_LOG")" = http://localhost:3000/ ]
  [[ "$(json_field '.reason')" == *"ignored"*".trellis.json"* ]] || return 1
}

@test "C1 an integer-valued decimal port reaches the server before static fallback" {
  setup_capture
  printf '%s\n' '{"schema_version":1,"project_id":"test","ui_verify":{"port":3000.0}}' > "$PROJECT_DIR/.trellis.json"
  commit_manifest
  cat > "$BATS_TEST_TMPDIR/tools/curl" <<'SH'
#!/bin/sh
case "$*" in *http://localhost:3000/*) exit 0 ;; *) exit 7 ;; esac
SH
  run_core SHOT_MODE=static-only
  echo "$output"
  [ "$(json_field '.verdict')" = block ]
  [ "$(cat "$SHOT_LOG")" = http://localhost:3000/ ]
}

@test "C1 ignored UI settings cannot turn a no-change skip into advice" {
  git -C "$PROJECT_DIR" checkout -- view.tsx
  printf '%s\n' '{"schema_version":1,"project_id":"test","ui_verify":{"static":true}}' > "$PROJECT_DIR/.trellis.json"
  run_core
  echo "$output"
  [ "$(json_field '.verdict')" = skip ]
  [[ "$(json_field '.reason')" != *"ignored"* ]]
}

@test "C1 unrelated manifests preserve both wrappers' single screenshot message" {
  setup_capture
  printf '%s\n' '{"schema_version":1,"project_id":"fx"}' > "$PROJECT_DIR/.trellis.json"
  local hook
  for hook in "$(deploy_wrapper claude "$CANONICAL_HOOK" "$HOOKS_DIR/lib/deps.sh")" \
              "$(deploy_wrapper codex "$CODEX_HOOK" "$CODEX_HOOKS_DIR/lib/deps.sh")"; do
    run_wrapper "$hook" "$BATS_TEST_TMPDIR/tools" UI_SHOT_CMD="$UI_SHOT_CMD" CODEX_PROJECT_DIR="$PROJECT_DIR"
    echo "$output"
    [ "$status" -eq 0 ]
    local msg
    msg=$(json_field '.additionalContext // .systemMessage')
    [[ "$msg" == "ui-verify: screenshot saved to "*".png" ]]
    [ -s "${msg#ui-verify: screenshot saved to }" ]
  done
}

@test "C1 an invalid tracked manifest without a top-level UI key needs no warning" {
  setup_capture
  printf '%s\n' '{"metadata":{"ui_verify":{}}}' > "$PROJECT_DIR/.trellis.json"
  commit_manifest
  run_core
  echo "$output"
  [ "$(json_field '.verdict')" = pass ]
  [[ "$(json_field '.reason')" != *"ignored"* ]]
}

@test "C1 untracked settings cannot switch a blocked server capture to static or skip" {
  setup_capture
  printf '%s\n' '{"schema_version":1,"project_id":"test","ui_verify":{"static":true}}' > "$PROJECT_DIR/.trellis.json"
  assert_policy_ignored
  printf '%s\n' '{"schema_version":1,"project_id":"test","ui_verify":{"exclude":["**"]}}' > "$PROJECT_DIR/.trellis.json"
  assert_policy_ignored
  printf '#!/bin/sh\nexit 7\n' > "$BATS_TEST_TMPDIR/tools/curl"
  run_core UI_STATIC=false
  [ "$(json_field '.verdict')" = advisory ]
  [[ "$(json_field '.reason')" == *"ignored"*".trellis.json"* ]] || false
}

@test "C1 unstaged, staged and assume-unchanged edits cannot supply exclusions" {
  setup_capture
  printf '%s\n' '{"schema_version":1,"project_id":"test"}' > "$PROJECT_DIR/.trellis.json"
  commit_manifest
  printf '%s\n' '{"schema_version":1,"project_id":"test","ui_verify":{"exclude":["**"]}}' > "$PROJECT_DIR/.trellis.json"
  assert_policy_ignored
  git -C "$PROJECT_DIR" add .trellis.json
  assert_policy_ignored
  git -C "$PROJECT_DIR" restore --staged .trellis.json
  git -C "$PROJECT_DIR" update-index --assume-unchanged .trellis.json
  assert_policy_ignored
}

@test "C1 tracked duplicate exclusions cannot suppress the capture" {
  setup_capture
  printf '%s\n' '{"schema_version":1,"project_id":"test","ui_verify":{"exclude":["**","**"]}}' > "$PROJECT_DIR/.trellis.json"
  commit_manifest
  assert_policy_ignored
}

@test "C1 multiple documents and registry-invalid manifests cannot supply settings" {
  setup_capture
  printf '%s\n' '{"schema_version":1,"project_id":"test","ui_verify":{"static":true}}' '{}' > "$PROJECT_DIR/.trellis.json"
  commit_manifest
  assert_policy_ignored
  printf '%s\n' '{"schema_version":1,"project_id":"test","gate":false,"ui_verify":{"static":true}}' > "$PROJECT_DIR/.trellis.json"
  commit_manifest
  assert_policy_ignored
}

@test "C1 both wrappers show ignored policy alongside a successful server screenshot" {
  setup_capture
  printf '%s\n' '{"schema_version":1,"project_id":"test","ui_verify":{"exclude":["**"]}}' > "$PROJECT_DIR/.trellis.json"
  local hook
  for hook in "$(deploy_wrapper claude "$CANONICAL_HOOK" "$HOOKS_DIR/lib/deps.sh")" \
              "$(deploy_wrapper codex "$CODEX_HOOK" "$CODEX_HOOKS_DIR/lib/deps.sh")"; do
    run_wrapper "$hook" "$BATS_TEST_TMPDIR/tools" UI_SHOT_CMD="$UI_SHOT_CMD" CODEX_PROJECT_DIR="$PROJECT_DIR"
    [ "$status" -eq 0 ]
    [[ "$output" == *"ignored"*".trellis.json"*"saved to"* ]] || { echo "$output"; false; }
  done
}

@test "C2 select the first three eligible pages beyond 50 displayed CSS names" {
  setup_capture
  local i name
  for ((i=1; i<=51; i++)); do
    printf -v name 'a%02d.css' "$i"
    : > "$PROJECT_DIR/$name"
  done
  ln -s "$BATS_TEST_TMPDIR/other.html" "$PROJECT_DIR/b.html"
  : > "$BATS_TEST_TMPDIR/other.html"
  for i in w x y z; do : > "$PROJECT_DIR/$i.html"; done
  run_core UI_STATIC=true
  echo "$output"
  [ "$(json_field '.verdict')" = pass ]
  [ "$(sed 's|.*/||' "$SHOT_LOG")" = $'view.html\nw.html\nx.html' ]
  [[ "$(json_field '.reason')" == *"3 of 5"*a50.css* && "$output" != *a51.css* ]] || false
}

assert_output_contained() {
  setup_capture
  local outside="$BATS_TEST_TMPDIR/outside"
  mkdir -p "$PROJECT_DIR/.claude" "$outside"
  ln -s "$outside" "$PROJECT_DIR/.claude/screenshots"
  run_core UI_STATIC="$1"
  echo "$output"
  [ ! -e "$SHOT_LOG" ]
  [ -z "$(ls -A "$outside")" ]
  [ "$(json_field '.verdict')" = advisory ]
  [[ "$(json_field '.reason')" == *"screenshot"*root* ]] || return 1
  unlink "$PROJECT_DIR/.claude/screenshots"
  rmdir "$PROJECT_DIR/.claude"
  ln -s "$outside" "$PROJECT_DIR/.claude"
  run_core UI_STATIC="$1"
  [ ! -e "$SHOT_LOG" ]
  [ -z "$(ls -A "$outside")" ]
}
@test "C3 static output directory cannot escape the root" { assert_output_contained true; }
@test "C3 server output directory cannot escape the root" { assert_output_contained false; }

@test "C3 neither mode accepts an artifact linked to a file outside the root" {
  setup_capture
  local mode
  printf existing > "$BATS_TEST_TMPDIR/outside.png"
  for mode in true false; do
    run_core UI_STATIC="$mode" SHOT_MODE=link OUTSIDE="$BATS_TEST_TMPDIR/outside.png"
    echo "$output"
    [ "$(json_field '.verdict')" = block ]
    [ "$(json_field '.artifacts | length')" = 0 ]
  done
}

@test "C5 tracked and untracked control bytes survive selection and URL encoding" {
  setup_capture
  mv "$PROJECT_DIR/view.html" "$PROJECT_DIR/"$'page\t1.html'
  git -C "$PROJECT_DIR" add .
  git -C "$PROJECT_DIR" -c user.name=test -c user.email=test@example.com commit -qm page
  printf edited > "$PROJECT_DIR/"$'page\t1.html'
  : > "$PROJECT_DIR/"$'page\n2.html'
  : > "$PROJECT_DIR/"'page\t1.html'
  run_core UI_STATIC=true
  echo "$output"
  [ "$(json_field '.verdict')" = pass ]
  [ "$(sed 's|.*/||' "$SHOT_LOG")" = $'page%091.html\npage%0A2.html\npage%5Ct1.html' ]
  [[ "$(json_field '.reason')" == *'page\t1.html'*'page\n2.html'*'page\\t1.html'* ]] || false
}
