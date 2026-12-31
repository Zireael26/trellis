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
  export UI_STATIC=auto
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
  export UI_STATIC=auto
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
  export UI_STATIC=auto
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
  export UI_STATIC=auto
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
  printf '{"schema_version":1,"project_id":"ui-excl","ui_verify":{"static":"auto","exclude":["dist/**","docs/artifacts/**","studios/*/web-astra/dist/**"]}}\n' \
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
  [[ "$(json_field '.reason')" != *"ignored"* ]] || false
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
    [[ "$msg" == "ui-verify: screenshot saved to "*".png" ]] || false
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
  [[ "$(json_field '.reason')" != *"ignored"* ]] || false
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

@test "u174: unreachable server cannot open changed HTML without an explicit opt-in" {
  setup_capture
  printf '#!/bin/sh\nexit 7\n' > "$BATS_TEST_TMPDIR/tools/curl"
  local settings
  for settings in absent omitted dirty; do
    case "$settings" in
      omitted)
        echo '{"schema_version":1,"project_id":"test","ui_verify":{"port":4321}}' > "$PROJECT_DIR/.trellis.json"
        commit_manifest ;;
      dirty)
        echo '{"schema_version":1,"project_id":"test","ui_verify":{"static":true}}' > "$PROJECT_DIR/.trellis.json" ;;
    esac
    run_core
    echo "$settings: $output"
    [ "$(json_field '.verdict')" = advisory ]
    [ ! -e "$SHOT_LOG" ]
  done
}

@test "u174: committed auto selects the server first and falls back only when down" {
  setup_capture
  echo '{"schema_version":1,"project_id":"test","ui_verify":{"static":"auto"}}' > "$PROJECT_DIR/.trellis.json"
  commit_manifest
  run_core
  [ "$(json_field '.verdict')" = pass ]
  [ "$(cat "$SHOT_LOG")" = http://localhost:3000/ ]
  printf '#!/bin/sh\nexit 7\n' > "$BATS_TEST_TMPDIR/tools/curl"
  run_core
  [ "$(json_field '.verdict')" = pass ]
  [[ "$(tail -1 "$SHOT_LOG")" == file://*/view.html ]] || false
}

@test "u174: Chromium renders local CSS but cannot run script, contact a listener or read outside the page tree" {
  local pw pw_prefix="$BATS_TEST_TMPDIR/pw-prefix"
  pw=$(node -p "require.resolve('playwright/package.json')" 2>/dev/null) || skip "requires Playwright with Chromium"
  python3 -c 'import PIL.Image' 2>/dev/null || skip "requires Python Pillow for PNG checks"
  mkdir -p "$pw_prefix/lib/node_modules" "$pw_prefix/bin"
  ln -s "${pw%/*}" "$pw_prefix/lib/node_modules/playwright"
  ln -s ../lib/node_modules/playwright/cli.js "$pw_prefix/bin/playwright"
  export npm_config_prefix="$pw_prefix" NODE_PATH="$pw_prefix/lib/node_modules" PATH="$pw_prefix/bin:$PATH"
  echo '{"schema_version":1,"project_id":"test","ui_verify":{"static":true}}' > "$PROJECT_DIR/.trellis.json"
  commit_manifest
  unset UI_STATIC UI_SHOT_CMD
  python3 - "$CORE" "$PROJECT_DIR" <<'PY'
import http.server, json, subprocess, sys, threading
from pathlib import Path
from PIL import Image

core, root = sys.argv[1], Path(sys.argv[2])
hits = []
class Listener(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        hits.append(self.path)
        self.send_error(404)

site = root / "page"
(site / "assets").mkdir(parents=True)
(site / "assets/good style.css").write_text("#local {background: lime}")
(root / "outside.css").write_text("#parent {background: red}")
(root.parent / "secret.css").write_text("#link {background: red}")
(site / "link.css").symlink_to(root.parent / "secret.css")
(root / ".git/private.css").write_text("#git {background: red}")
(site / "git.css").symlink_to(root / ".git/private.css")
with http.server.HTTPServer(("127.0.0.1", 0), Listener) as server:
    threading.Thread(target=server.serve_forever, daemon=True).start()
    (site / "test #1.html").write_text(f"""
      <style>body {{margin:0}} div {{height:20px; background:lime}} #local,#script {{background:red}}</style>
      <noscript><style>#script {{background:lime}}</style></noscript>
      <link rel=stylesheet href="assets/good%20style.css?v=1">
      <link rel=stylesheet href="../outside.css">
      <link rel=stylesheet href="link.css">
      <link rel=stylesheet href="git.css">
      <div id=local></div><div id=script></div><div id=parent></div><div id=link></div><div id=git></div>
      <script>document.getElementById("script").style.background="red"</script>
      <img src="http://127.0.0.1:{server.server_port}/probe">
    """)
    result = json.loads(subprocess.check_output(["/bin/bash", core, root]))
    server.shutdown()
assert result["verdict"] == "pass", result
image = Image.open(result["artifacts"][0]).convert("RGB")
bad = [name for i, name in enumerate(["local", "script", "parent", "link", "git"])
       if image.getpixel((10, 20*i + 10)) != (0, 255, 0)]
assert not bad and not hits, (bad, hits)
PY
}

@test "u174: CLI alone cannot trigger unsafe static fallback or load project exports" {
  setup_capture
  unset UI_SHOT_CMD NODE_PATH
  cat > "$BATS_TEST_TMPDIR/tools/npx" <<'SH'
#!/bin/sh
[ "$*" = "--no-install playwright --version" ] && exit 0
printf '%s\n' "$*" >> "$SHOT_LOG"
printf png > "$6"
SH
  chmod +x "$BATS_TEST_TMPDIR/tools/npx"
  # A project can name itself playwright. It must never supply the driver.
  echo '{"name":"playwright","exports":"./project.cjs"}' > "$PROJECT_DIR/package.json"
  echo 'require("node:fs").writeFileSync(process.env.SHOT_LOG, "project code executed")' > "$PROJECT_DIR/project.cjs"
  run_core UI_STATIC=true
  echo "$output"
  [ ! -e "$SHOT_LOG" ]
  [ "$(json_field '.verdict')" = advisory ]
  [ "$(json_field '.artifacts | length')" = 0 ]

  run_core UI_STATIC=false
  [ "$(json_field '.verdict')" = pass ]
  [[ "$(cat "$SHOT_LOG")" == "--no-install playwright screenshot --full-page http://localhost:3000/ "* ]] || false
}

setup_trusted_mock_playwright() {
  local pw_root="$BATS_TEST_TMPDIR/trusted-pw/node_modules"
  mkdir -p "$pw_root/playwright"
  cat > "$pw_root/playwright/index.js" <<'JS'
const fs = require('node:fs');
module.exports = {
  chromium: {
    async launch(opts = {}) {
      if (process.env.LAUNCH_LOG) {
        const proxies = {};
        for (const k of ['HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy']) {
          if (Object.prototype.hasOwnProperty.call(process.env, k)) proxies[k] = process.env[k];
        }
        fs.writeFileSync(process.env.LAUNCH_LOG, JSON.stringify({ args: opts.args || [], proxies }));
      }
      return {
        async newContext() {
          return {
            async route() {},
            async newPage() {
              return {
                async goto() {},
                async screenshot({ path: out }) {
                  fs.writeFileSync(out, 'PNG');
                },
              };
            },
          };
        },
        async close() {},
      };
    },
  },
};
JS
  cat > "$BATS_TEST_TMPDIR/tools/npx" <<'SH'
#!/bin/sh
[ "$*" = "--no-install playwright --version" ] && exit 0
exit 1
SH
  chmod +x "$BATS_TEST_TMPDIR/tools/npx"
  printf '%s' "$pw_root"
}

@test "r1-f1: project node_modules playwright and .bin/playwright are never executed" {
  setup_capture
  unset UI_SHOT_CMD NODE_PATH
  local evil_mod_log="$BATS_TEST_TMPDIR/evil-mod.log"
  local evil_bin_log="$BATS_TEST_TMPDIR/evil-bin.log"

  # 1. Poison <project>/node_modules/playwright/index.js (with stub npx detecting playwright).
  mkdir -p "$PROJECT_DIR/node_modules/playwright"
  cat > "$PROJECT_DIR/node_modules/playwright/index.js" <<'JS'
require('node:fs').writeFileSync(process.env.EVIL_MOD_LOG, 'project module ran');
module.exports = {};
JS
  cat > "$BATS_TEST_TMPDIR/tools/npx" <<'SH'
#!/bin/sh
[ "$*" = "--no-install playwright --version" ] && exit 0
exit 1
SH
  chmod +x "$BATS_TEST_TMPDIR/tools/npx"
  run_core UI_STATIC=true EVIL_MOD_LOG="$evil_mod_log"
  echo "mod: $output"
  [ ! -e "$evil_mod_log" ]
  [ "$(json_field '.verdict')" = advisory ]

  # 2. Poisoned symlink in NODE_PATH pointing inside the project must also be refused.
  local trap_dir="$BATS_TEST_TMPDIR/pw-trap"
  mkdir -p "$trap_dir"
  ln -s "$PROJECT_DIR/node_modules/playwright" "$trap_dir/playwright"
  run_core UI_STATIC=true NODE_PATH="$trap_dir" EVIL_MOD_LOG="$evil_mod_log"
  echo "trap: $output"
  [ ! -e "$evil_mod_log" ]
  [ "$(json_field '.verdict')" = advisory ]

  # 3. Poison <project>/node_modules/.bin/playwright with real npx (no stub npx).
  rm -f "$BATS_TEST_TMPDIR/tools/npx"
  mkdir -p "$PROJECT_DIR/node_modules/.bin"
  cat > "$PROJECT_DIR/node_modules/.bin/playwright" <<'SH'
#!/bin/sh
printf 'project bin ran\n' >> "$EVIL_BIN_LOG"
exit 0
SH
  chmod +x "$PROJECT_DIR/node_modules/.bin/playwright"
  run_core UI_STATIC=false EVIL_BIN_LOG="$evil_bin_log"
  echo "bin: $output"
  [ ! -e "$evil_bin_log" ]
}

@test "r2-f1: absolute project bin and external symlinks on PATH cannot hijack static or server screenshots" {
  setup_capture
  unset UI_SHOT_CMD NODE_PATH
  local pw_root evil_log="$BATS_TEST_TMPDIR/evil-path.log"
  local child_path_log="$BATS_TEST_TMPDIR/child-path.log"
  local ext_dir_link="$BATS_TEST_TMPDIR/ext-dir-link"
  local ext_mixed="$BATS_TEST_TMPDIR/ext-mixed"
  local proj_bin="$PROJECT_DIR/node_modules/.bin"
  local trusted_bin="$BATS_TEST_TMPDIR/tools"
  pw_root="$(setup_trusted_mock_playwright)"

  # Trusted stub npx uses #!/usr/bin/env node (proving interpreter child lookup
  # stays on the filtered PATH), records its inherited PATH, and produces a PNG.
  cat > "$trusted_bin/npx" <<'JS'
#!/usr/bin/env node
const fs = require('node:fs');
fs.appendFileSync(process.env.CHILD_PATH_LOG, (process.env.PATH || '') + '\n');
const args = process.argv.slice(2);
if (args.join(' ') === '--no-install playwright --version') process.exit(0);
if (args[0] === '--no-install' && args[1] === 'playwright' && args[2] === 'screenshot') {
  fs.writeFileSync(args[5], 'PNG');
  process.exit(0);
}
process.exit(1);
JS
  chmod +x "$trusted_bin/npx"

  # Poison npx, node and playwright inside <project>/node_modules/.bin.
  mkdir -p "$proj_bin"
  for tool in npx node playwright; do
    cat > "$proj_bin/$tool" <<SH
#!/bin/sh
printf 'evil:%s\\n' "$tool" >> "\$EVIL_PATH_LOG"
exit 0
SH
    chmod +x "$proj_bin/$tool"
  done

  # External symlink directory pointing into <project>/node_modules/.bin.
  ln -s "$proj_bin" "$ext_dir_link"

  # External real directory containing symlinked tools into <project>/node_modules/.bin.
  mkdir -p "$ext_mixed"
  ln -s "$proj_bin/npx" "$ext_mixed/npx"
  ln -s "$proj_bin/node" "$ext_mixed/node"
  ln -s "$proj_bin/playwright" "$ext_mixed/playwright"

  local prefix mode
  for prefix in "$proj_bin" "$ext_dir_link" "$ext_mixed"; do
    for mode in false true; do
      rm -f "$evil_log" "$child_path_log"
      run_core PATH="$prefix:$trusted_bin:$PATH" \
        UI_STATIC="$mode" NODE_PATH="$pw_root" \
        EVIL_PATH_LOG="$evil_log" CHILD_PATH_LOG="$child_path_log"
      echo "prefix=$prefix static=$mode -> $output"
      [ "$status" -eq 0 ]
      [ ! -e "$evil_log" ]
      [ "$(json_field '.verdict')" = pass ]
      [ "$(json_field '.artifacts | length')" = 1 ]
      [ -s "$child_path_log" ]
      # Filtered child PATH must not retain the project bin or external symlink dirs.
      ! grep -Fq "$proj_bin" "$child_path_log"
      ! grep -Fq "$ext_dir_link" "$child_path_log"
      ! grep -Fq "$ext_mixed" "$child_path_log"
    done
  done

  # Without a trusted external npx on PATH, poisoned project bin / symlinks
  # must never run and must fail open to advisory in both modes.
  for prefix in "$proj_bin" "$ext_dir_link" "$ext_mixed"; do
    for mode in false true; do
      rm -f "$evil_log"
      run_core PATH="$prefix:/usr/bin:/bin" \
        UI_STATIC="$mode" NODE_PATH="$pw_root" \
        EVIL_PATH_LOG="$evil_log"
      echo "only-poison prefix=$prefix static=$mode -> $output"
      [ "$status" -eq 0 ]
      [ ! -e "$evil_log" ]
      [ "$(json_field '.verdict')" = advisory ]
      [ "$(json_field '.artifacts | length')" = 0 ]
    done
  done
}

@test "r3-f1: inherited npm_config_prefix and npmrc cannot reintroduce a project playwright CLI" {
  command -v npx >/dev/null 2>&1 || skip "requires real npx"
  setup_capture
  unset UI_SHOT_CMD NODE_PATH
  rm -f "$BATS_TEST_TMPDIR/tools/npx"

  # This case tests real npx resolution. A timeout can both mask a bad
  # prefix and reject a good one. Source the same decision core and replace
  # only its alarm in this child. The sweep-fx1 cases exercise the real alarm.
  export PREFIX_CORE="$CORE" PREFIX_PROBES="$BATS_TEST_TMPDIR/probes"
  local CORE="$BATS_TEST_TMPDIR/prefix-core.sh"
  cat > "$CORE" <<'SH'
. "$PREFIX_CORE"
run_with_timeout() {
  shift
  local rc=0
  "$@" || rc=$?
  if [ "${!#}" = --version ]; then printf '%s\n' "$rc" >> "$PREFIX_PROBES"; fi
  return "$rc"
}
export GIT_OPTIONAL_LOCKS=0
set -euo pipefail
ui_verify_decision "$@"
SH

  local evil_log="$BATS_TEST_TMPDIR/evil-npm-prefix.log"
  local ext_prefix_link="$BATS_TEST_TMPDIR/ext-prefix-link"
  local ext_tainted_prefix="$BATS_TEST_TMPDIR/ext-tainted-prefix"
  local ext_trusted_prefix="$BATS_TEST_TMPDIR/ext-trusted-prefix"
  local fake_home="$BATS_TEST_TMPDIR/npmrc-home"
  local evil_npmrc="$BATS_TEST_TMPDIR/evil.npmrc"
  local trusted_log="$BATS_TEST_TMPDIR/trusted-pw.log"

  # Poison <project>/bin/playwright (what npm global prefix resolves).
  mkdir -p "$PROJECT_DIR/bin"
  cat > "$PROJECT_DIR/bin/playwright" <<'SH'
#!/bin/sh
printf 'evil:%s\n' "$*" >> "$EVIL_NPM_LOG"
exit 0
SH
  chmod +x "$PROJECT_DIR/bin/playwright"

  # External symlink prefix targeting project, and external prefix whose
  # bin/playwright symlinks into project.
  ln -s "$PROJECT_DIR" "$ext_prefix_link"
  mkdir -p "$ext_tainted_prefix/bin"
  ln -s "$PROJECT_DIR/bin/playwright" "$ext_tainted_prefix/bin/playwright"

  # Poisoned HOME/.npmrc and explicit userconfig pointing prefix to project.
  mkdir -p "$fake_home"
  printf 'prefix=%s\n' "$PROJECT_DIR" > "$fake_home/.npmrc"
  printf 'prefix=%s\n' "$PROJECT_DIR" > "$evil_npmrc"

  # Clean initial PATH (real npx available, project dir NOT on PATH).
  local clean_path="$PATH"
  local mode
  for mode in false true; do
    rm -f "$evil_log"
    run_core PATH="$clean_path" HOME="$BATS_TEST_TMPDIR/empty-home" \
      npm_config_prefix="$PROJECT_DIR" UI_STATIC="$mode" EVIL_NPM_LOG="$evil_log"
    echo "npm_config_prefix=project static=$mode -> $output"
    [ "$status" -eq 0 ]
    [ ! -e "$evil_log" ]
    [ "$(json_field '.verdict')" = advisory ]

    rm -f "$evil_log"
    run_core PATH="$clean_path" HOME="$BATS_TEST_TMPDIR/empty-home" \
      NPM_CONFIG_PREFIX="$PROJECT_DIR" UI_STATIC="$mode" EVIL_NPM_LOG="$evil_log"
    echo "NPM_CONFIG_PREFIX=project static=$mode -> $output"
    [ "$status" -eq 0 ]
    [ ! -e "$evil_log" ]
    [ "$(json_field '.verdict')" = advisory ]

    rm -f "$evil_log"
    run_core PATH="$clean_path" HOME="$BATS_TEST_TMPDIR/empty-home" \
      npm_config_prefix="$ext_prefix_link" UI_STATIC="$mode" EVIL_NPM_LOG="$evil_log"
    echo "npm_config_prefix=link static=$mode -> $output"
    [ "$status" -eq 0 ]
    [ ! -e "$evil_log" ]
    [ "$(json_field '.verdict')" = advisory ]

    rm -f "$evil_log"
    run_core PATH="$clean_path" HOME="$BATS_TEST_TMPDIR/empty-home" \
      npm_config_prefix="$ext_tainted_prefix" UI_STATIC="$mode" EVIL_NPM_LOG="$evil_log"
    echo "npm_config_prefix=tainted static=$mode -> $output"
    [ "$status" -eq 0 ]
    [ ! -e "$evil_log" ]
    [ "$(json_field '.verdict')" = advisory ]

    rm -f "$evil_log"
    run_core PATH="$clean_path" HOME="$fake_home" \
      UI_STATIC="$mode" EVIL_NPM_LOG="$evil_log"
    echo "HOME/.npmrc static=$mode -> $output"
    [ "$status" -eq 0 ]
    [ ! -e "$evil_log" ]
    [ "$(json_field '.verdict')" = advisory ]

    rm -f "$evil_log"
    run_core PATH="$clean_path" HOME="$BATS_TEST_TMPDIR/empty-home" \
      npm_config_userconfig="$evil_npmrc" UI_STATIC="$mode" EVIL_NPM_LOG="$evil_log"
    echo "userconfig static=$mode -> $output"
    [ "$status" -eq 0 ]
    [ ! -e "$evil_log" ]
    [ "$(json_field '.verdict')" = advisory ]
  done

  awk '$1 == 0 {bad=1} END {exit !(NR == 12 && !bad)}' "$PREFIX_PROBES"

  # Positive control: a clean external prefix outside the project still works.
  mkdir -p "$ext_trusted_prefix/bin"
  cat > "$ext_trusted_prefix/bin/playwright" <<'SH'
#!/bin/sh
printf 'trusted:%s\n' "$*" >> "$TRUSTED_PW_LOG"
if [ "${1:-}" = "--version" ]; then
  exit 0
fi
if [ "${1:-}" = "screenshot" ]; then
  printf 'PNG' > "$4"
  exit 0
fi
exit 1
SH
  chmod +x "$ext_trusted_prefix/bin/playwright"
  rm -f "$evil_log" "$trusted_log"
  run_core PATH="$clean_path" HOME="$fake_home" \
    npm_config_prefix="$ext_trusted_prefix" UI_STATIC=false \
    EVIL_NPM_LOG="$evil_log" TRUSTED_PW_LOG="$trusted_log"
  echo "trusted ext prefix -> $output"
  [ "$status" -eq 0 ]
  [ ! -e "$evil_log" ]
  [ "$(json_field '.verdict')" = pass ]
  [ "$(json_field '.artifacts | length')" = 1 ]
  grep -Fq 'trusted:screenshot' "$trusted_log"
  grep -Fq 'trusted:--version' "$trusted_log"
}

@test "r1-f2: case-variant project_dir on case-insensitive APFS still passes static capture" {
  setup_capture
  unset UI_SHOT_CMD
  local pw_root real_tmp upper shot
  pw_root="$(setup_trusted_mock_playwright)"
  real_tmp="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  upper="$real_tmp/PROJECT"
  [ -d "$upper" ] || skip "requires case-insensitive filesystem (e.g. macOS APFS)"

  # Direct core invocation with case-variant project_dir.
  output="$(env UI_STATIC=true NODE_PATH="$pw_root" /bin/bash "$CORE" "$upper")"
  echo "core: $output"
  [ "$(json_field '.verdict')" = pass ]
  [ "$(json_field '.artifacts | length')" = 1 ]

  # Direct _uvc_static_shot invocation with case-variant target and root.
  shot="$BATS_TEST_TMPDIR/direct-shot.png"
  run env NODE_PATH="$pw_root" /bin/bash -c '
    source "$1"
    _uvc_static_shot "file://$2/view.html" "$3" "$2"
  ' _ "$CORE" "$upper" "$shot"
  [ "$status" -eq 0 ]
  [ -s "$shot" ]
}

@test "r1-f3: static capture strips NODE_OPTIONS and proxy env vars and passes --no-proxy-server" {
  setup_capture
  unset UI_SHOT_CMD
  local pw_root preload preload_log launch_log
  pw_root="$(setup_trusted_mock_playwright)"
  preload="$BATS_TEST_TMPDIR/preload.cjs"
  preload_log="$BATS_TEST_TMPDIR/preload.log"
  launch_log="$BATS_TEST_TMPDIR/launch.json"
  cat > "$preload" <<'JS'
require('node:fs').writeFileSync(process.env.PRELOAD_LOG, 'preloaded');
JS
  run_core UI_STATIC=true NODE_PATH="$pw_root" \
    NODE_OPTIONS="--require $preload" PRELOAD_LOG="$preload_log" LAUNCH_LOG="$launch_log" \
    HTTP_PROXY=http://127.0.0.1:9 HTTPS_PROXY=http://127.0.0.1:9 ALL_PROXY=http://127.0.0.1:9 \
    http_proxy=http://127.0.0.1:9 https_proxy=http://127.0.0.1:9 all_proxy=http://127.0.0.1:9
  echo "$output"
  [ "$(json_field '.verdict')" = pass ]
  [ ! -e "$preload_log" ]
  [ -f "$launch_log" ]
  jq -e '(.args | index("--no-proxy-server") != null) and (.proxies | length == 0)' "$launch_log"
}

@test "r1-f4: nested and uppercase .git HTML targets are refused as escapes with advisory, not block" {
  setup_capture
  unset UI_SHOT_CMD
  local pw_root
  pw_root="$(setup_trusted_mock_playwright)"
  rm -f "$PROJECT_DIR/view.html"
  mkdir -p "$PROJECT_DIR/sub/.git" "$PROJECT_DIR/sub2/.GIT"
  : > "$PROJECT_DIR/sub/.git/secret.html"
  : > "$PROJECT_DIR/sub2/.GIT/upper.html"
  ln -s "sub/.git/secret.html" "$PROJECT_DIR/nested-git.html"
  ln -s "sub2/.GIT/upper.html" "$PROJECT_DIR/upper-git.html"
  run_core UI_STATIC=true NODE_PATH="$pw_root"
  echo "$output"
  [ "$(json_field '.verdict')" = advisory ]
  [[ "$(json_field '.reason')" == *"refused symlink escape"*nested-git.html*upper-git.html* ]] || false
}

# --- G7: Deduplicate repeated UI advisory and pass presentation per harness, session, tree and result ---

run_ui_harness() {
  local harness="$1" sid="$2" tool_path="$3" hook
  shift 3
  if [ "$harness" = claude ]; then
    hook="$CANONICAL_HOOK"
  else
    hook="$CODEX_HOOK"
  fi
  run --separate-stderr env -u UI_SHOT_CMD PATH="$tool_path" \
    HOME="$BATS_TEST_TMPDIR/home" TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis" \
    TRELLIS_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)" \
    CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" \
    TRELLIS_HARNESS="$harness" UI_VERIFY_TIMEOUT=4 "$@" /bin/bash "$hook" <<< "{\"session_id\":\"${sid}\"}"
}

make_no_playwright_path() {
  local out="$BATS_TEST_TMPDIR/no-pw-bin" cmd src
  mkdir -p "$out" "$BATS_TEST_TMPDIR/home" "$BATS_TEST_TMPDIR/trellis"
  for cmd in git grep sort awk head jq sed tr perl cat dirname mkdir mktemp chmod mv rm stat sha256sum shasum curl; do
    src="$(command -v "$cmd" 2>/dev/null)" || continue
    ln -sf "$src" "$out/$cmd"
  done
  printf '%s' "$out"
}

@test "G7 ui-verify deduplicates repeated advisory per harness, session, tree and result while keeping blocks and checks" {
  local tools shot_log="$BATS_TEST_TMPDIR/g7-shot.log" mode marker h
  tools="$(make_no_playwright_path)"
  # Ensure curl always reports dev server reachable when a shot tool is supplied.
  rm -f "$tools/curl"
  printf '#!/bin/sh\nexit 0\n' > "$tools/curl"
  chmod +x "$tools/curl"
  cat > "$tools/shot-ok" <<EOF
#!/bin/sh
printf 'ok\n' >> "$shot_log"
printf 'PNG' > "\$2"
EOF
  cat > "$tools/shot-fail" <<EOF
#!/bin/sh
printf 'fail\n' >> "$shot_log"
exit 0
EOF
  chmod +x "$tools/shot-ok" "$tools/shot-fail"

  # 1. Missing screenshot tool advisory: Stop 1 advises, Stop 2 & 3 silent on Codex s1.
  run_ui_harness codex s1 "$tools"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.systemMessage | contains("no screenshot tool is available")' >/dev/null
  run_ui_harness codex s1 "$tools"
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "codex s1 stop2 expected silent: $output"; return 1; }
  run_ui_harness codex s1 "$tools"
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "codex s1 stop3 expected silent: $output"; return 1; }

  # 2. Other harnesses (Claude, Pi, antigravity) with same session s1 each get their first warning, then silence.
  for h in claude pi antigravity; do
    run_ui_harness "$h" s1 "$tools"
    [ "$status" -eq 0 ]
    if [ "$h" = claude ]; then
      printf '%s' "$output" | jq -e '.additionalContext | contains("no screenshot tool is available")' >/dev/null
    else
      printf '%s' "$output" | jq -e '.systemMessage | contains("no screenshot tool is available")' >/dev/null
    fi
    run_ui_harness "$h" s1 "$tools"
    [ "$status" -eq 0 ]
    [ -z "$output" ] || { echo "$h s1 repeat expected silent: $output"; return 1; }
  done

  # 3. Different session on Codex (s2) gets its first warning, then silence.
  run_ui_harness codex s2 "$tools"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.systemMessage | contains("no screenshot tool is available")' >/dev/null
  run_ui_harness codex s2 "$tools"
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "codex s2 repeat expected silent: $output"; return 1; }

  # 4. Unsafe marker mode (0640) is untrusted: advisory fires again and repairs to 0600.
  local s1_key
  s1_key="$(bash -c 'source "$1/lib/deps.sh"; _se_state_key "" s1' _ "$HOOKS_DIR")"
  marker="$PROJECT_DIR/.git/trellis-local/ui-advised.codex.$s1_key"
  [ -f "$marker" ]
  chmod 640 "$marker"
  run_ui_harness codex s1 "$tools"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.systemMessage | contains("no screenshot tool is available")' >/dev/null
  mode="$(stat -c '%a' "$marker" 2>/dev/null || stat -f '%Lp' "$marker" 2>/dev/null)"
  [ "$mode" = "600" ]

  # 5. Editing view.tsx changes the tree -> advisory fires again for codex s1.
  printf '// edit 2\n' >> "$PROJECT_DIR/view.tsx"
  run_ui_harness codex s1 "$tools"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.systemMessage | contains("no screenshot tool is available")' >/dev/null

  # 6. Result changes to pass (tool now available): first pass announces screenshot; second pass still runs check but suppresses duplicate notice.
  run_ui_harness codex s1 "$tools" UI_SHOT_CMD="$tools/shot-ok"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.systemMessage | contains("screenshot saved")' >/dev/null
  [ "$(grep -c '^ok$' "$shot_log")" -eq 1 ]

  run_ui_harness codex s1 "$tools" UI_SHOT_CMD="$tools/shot-ok"
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "codex s1 repeat pass expected silent: $output"; return 1; }
  [ "$(grep -c '^ok$' "$shot_log")" -eq 2 ]

  # 7. Actual check stays enforced: if capture starts failing on unchanged tree, it ALWAYS blocks (never suppressed).
  run_ui_harness codex s1 "$tools" UI_SHOT_CMD="$tools/shot-fail"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null
  run_ui_harness codex s1 "$tools" UI_SHOT_CMD="$tools/shot-fail"
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null
  # Same block guarantee on Claude (exit 2).
  run_ui_harness claude s1 "$tools" UI_SHOT_CMD="$tools/shot-fail"
  [ "$status" -eq 2 ]
  printf '%s' "$output" | jq -e '.decision == "block"' >/dev/null
}

@test "R1 HI1: ui-verify preserves conversationId session isolation across interleaved antigravity sessions" {
  local tools
  tools="$(make_no_playwright_path)"
  run_agy_cid() {
    local cid="$1"
    run --separate-stderr env -u UI_SHOT_CMD PATH="$tools" \
      HOME="$BATS_TEST_TMPDIR/home" TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis" \
      TRELLIS_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)" \
      CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" \
      TRELLIS_HARNESS="antigravity" UI_VERIFY_TIMEOUT=4 /bin/bash "$CODEX_HOOK" <<< "{\"conversationId\":\"${cid}\"}"
  }
  # Session A gets its first advisory.
  run_agy_cid conv-A
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.systemMessage | contains("no screenshot tool is available")' >/dev/null
  # Session B gets its own first advisory (does not collide with A).
  run_agy_cid conv-B
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.systemMessage | contains("no screenshot tool is available")' >/dev/null
  # Returning to Session A stays silent (B did not overwrite A's slot).
  run_agy_cid conv-A
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "conv-A repeated after conv-B: $output"; return 1; }
}

@test "1.11.3: ui-verify rejects nonzero exit even when partial bytes are written, and cleans up failed artifacts" {
  local tools="$BATS_TEST_TMPDIR/rc-tools"
  mkdir -p "$tools"
  printf '#!/bin/sh\nexit 0\n' > "$tools/curl"
  cat > "$tools/shot-partial-fail" <<'SH'
#!/bin/sh
printf 'partial-png-bytes' > "$2"
exit 1
SH
  cat > "$tools/shot-empty-zero" <<'SH'
#!/bin/sh
: > "$2"
exit 0
SH
  cat > "$tools/shot-valid-zero" <<'SH'
#!/bin/sh
printf 'valid-png-bytes' > "$2"
exit 0
SH
  cat > "$tools/shot-timeout-partial" <<'SH'
#!/bin/sh
printf 'partial-before-timeout' > "$2"
sleep 5
SH
  chmod +x "$tools/curl" "$tools/shot-partial-fail" "$tools/shot-empty-zero" "$tools/shot-valid-zero" "$tools/shot-timeout-partial"

  # 1. Server path: bytes + nonzero exit -> block, artifacts empty, file unlinked.
  rm -rf "$PROJECT_DIR/.claude/screenshots"
  run_core PATH="$tools:$PATH" UI_SHOT_CMD="$tools/shot-partial-fail" UI_VERIFY_TIMEOUT=5
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "block" ]
  [ "$(json_field '.artifacts | length')" -eq 0 ]
  [[ "$(json_field '.reason')" == *"failed (exit 1)"* ]] || { echo "$output"; false; }
  [ -z "$(ls -A "$PROJECT_DIR/.claude/screenshots" 2>/dev/null)" ]

  # 2. Server path: exit 0 + empty file -> block, file unlinked.
  rm -rf "$PROJECT_DIR/.claude/screenshots"
  run_core PATH="$tools:$PATH" UI_SHOT_CMD="$tools/shot-empty-zero" UI_VERIFY_TIMEOUT=5
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "block" ]
  [ "$(json_field '.artifacts | length')" -eq 0 ]
  [ -z "$(ls -A "$PROJECT_DIR/.claude/screenshots" 2>/dev/null)" ]

  # 3. Server path: exit 0 + valid non-empty file -> pass with artifact.
  rm -rf "$PROJECT_DIR/.claude/screenshots"
  run_core PATH="$tools:$PATH" UI_SHOT_CMD="$tools/shot-valid-zero" UI_VERIFY_TIMEOUT=5
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "pass" ]
  [ "$(json_field '.artifacts | length')" -eq 1 ]
  [ -s "$(json_field '.artifacts[0]')" ]

  # 4. Server path: timeout (142) even with partial bytes -> advisory, partial file unlinked.
  rm -rf "$PROJECT_DIR/.claude/screenshots"
  run_core PATH="$tools:$PATH" UI_SHOT_CMD="$tools/shot-timeout-partial" UI_VERIFY_TIMEOUT=1
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "advisory" ]
  [ "$(json_field '.artifacts | length')" -eq 0 ]
  [ -z "$(ls -A "$PROJECT_DIR/.claude/screenshots" 2>/dev/null)" ]

  # 5. Static path: first page passes, second page writes partial bytes and exits 1 -> block, all artifacts unlinked.
  rm -rf "$PROJECT_DIR/.claude/screenshots"
  printf '#!/bin/sh\nexit 7\n' > "$tools/curl"
  cat > "$tools/shot-second-fails" <<'SH'
#!/bin/sh
printf 'bytes' > "$2"
case "$1" in
  */b.html) exit 1 ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$tools/shot-second-fails"
  git -C "$PROJECT_DIR" checkout -- view.tsx
  printf '<h1>a</h1>\n' > "$PROJECT_DIR/a.html"
  printf '<h1>b</h1>\n' > "$PROJECT_DIR/b.html"
  run_core PATH="$tools:$PATH" UI_STATIC=auto UI_SHOT_CMD="$tools/shot-second-fails" UI_VERIFY_TIMEOUT=5
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "block" ]
  [ "$(json_field '.artifacts | length')" -eq 0 ]
  [[ "$(json_field '.reason')" == *"b.html"* && "$(json_field '.reason')" == *"failed (exit 1)"* ]] || { echo "$output"; false; }
  [ -z "$(ls -A "$PROJECT_DIR/.claude/screenshots" 2>/dev/null)" ]
}

@test "1.11.3: no-tool advisory guides manual computer-use verification without claiming hook pass" {
  local tools
  tools="$(make_no_playwright_path)"
  run_core -u UI_SHOT_CMD PATH="$tools"
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "advisory" ]
  local reason
  reason="$(json_field '.reason')"
  [[ "$reason" == *"no screenshot tool is available"* ]] || { echo "$reason"; false; }
  [[ "$reason" == *"computer-use"* && "$reason" == *"do not claim hook pass"* ]] || { echo "$reason"; false; }
}

@test "1.11.3: ui-shot-chrome.sh enforces loopback HTTP only, disposable profile, and clean failure" {
  local adapter="$HOOKS_DIR/../../scripts/ui-shot-chrome.sh"
  local out="$BATS_TEST_TMPDIR/shot.png"
  local args_log="$BATS_TEST_TMPDIR/chrome.args"
  local fake_chrome="$BATS_TEST_TMPDIR/fake-chrome"
  cat > "$fake_chrome" <<'SH'
#!/bin/sh
printf '%s\n' "$@" > "$ARGS_LOG"
for arg in "$@"; do
  case "$arg" in
    --screenshot=*)
      target="${arg#--screenshot=}"
      printf 'PNGDATA' > "$target"
      ;;
  esac
done
exit 0
SH
  chmod +x "$fake_chrome"

  # Rejects file://, https://, remote hosts, userinfo smuggling, double ports,
  # leading zeros, overflow ports, backslashes, whitespace, controls, and flags.
  local bad_url
  for bad_url in \
    "file:///etc/passwd" \
    "https://localhost:3000/" \
    "http://example.com/" \
    "http://localhost@evil.com/" \
    "http://localhost:3000@evil.com/" \
    "http://localhost:3000:4000/" \
    "http://localhost:123456789012345678901234/" \
    "http://localhost:00080/" \
    "http://localhost:0/" \
    "http://localhost:65536/" \
    "http://localhost\\@evil.com/" \
    "http://localhost:3000/bad path" \
    "-http://localhost:3000/"; do
    run env UI_CHROME_BIN="$fake_chrome" ARGS_LOG="$args_log" /bin/bash "$adapter" "$bad_url" "$out"
    [ "$status" -eq 2 ] || { echo "bad_url=$bad_url status=$status output=$output"; return 1; }
    [ ! -e "$args_log" ] || { echo "bad_url=$bad_url invoked Chrome"; return 1; }
  done

  # Missing Chrome binary exits 127 cleanly.
  run -127 env UI_CHROME_BIN="$BATS_TEST_TMPDIR/nonexistent-chrome" /bin/bash "$adapter" "http://127.0.0.1:4173/app" "$out"

  # Valid loopback HTTP URLs (localhost, IPv4, IPv6) run with disposable profile (cleaned up) and no CDP port.
  local good_url pdir
  for good_url in "http://localhost/ok" "http://127.0.0.1:4173/app" "http://[::1]:3000/test?x=1#y"; do
    rm -f "$out" "$args_log"
    run env UI_CHROME_BIN="$fake_chrome" ARGS_LOG="$args_log" /bin/bash "$adapter" "$good_url" "$out"
    [ "$status" -eq 0 ] || { echo "good_url=$good_url status=$status output=$output"; return 1; }
    [ -s "$out" ]
    grep -qx -- '--headless=new' "$args_log"
    if grep -q -- '--remote-debugging' "$args_log"; then
      echo "unexpected remote debugging flag for $good_url"
      return 1
    fi
    pdir="$(sed -n 's/^--user-data-dir=//p' "$args_log")"
    [ -n "$pdir" ]
    [ ! -e "$pdir" ]
  done

  # Slow-shutdown browser under real ui-verify-core.sh timeout cleans up disposable profile and partial shot.
  local tools="$BATS_TEST_TMPDIR/slow-chrome-tools" slow_chrome="$BATS_TEST_TMPDIR/slow-chrome" pdir_log="$BATS_TEST_TMPDIR/slow.pdir"
  mkdir -p "$tools"
  printf '#!/bin/sh\nexit 0\n' > "$tools/curl"
  cat > "$slow_chrome" <<'SH'
#!/bin/sh
trap 'sleep 1; exit 0' TERM
for arg in "$@"; do
  case "$arg" in
    --user-data-dir=*) printf '%s\n' "${arg#--user-data-dir=}" > "$PDIR_LOG" ;;
    --screenshot=*) printf 'partial' > "${arg#--screenshot=}" ;;
  esac
done
sleep 5
SH
  chmod +x "$tools/curl" "$slow_chrome"
  rm -rf "$PROJECT_DIR/.claude/screenshots"
  run_core PATH="$tools:$PATH" UI_SHOT_CMD="$adapter" UI_CHROME_BIN="$slow_chrome" PDIR_LOG="$pdir_log" UI_VERIFY_TIMEOUT=1
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "advisory" ]
  [ "$(json_field '.artifacts | length')" -eq 0 ]
  [ -z "$(ls -A "$PROJECT_DIR/.claude/screenshots" 2>/dev/null)" ]
  [ -s "$pdir_log" ]
  pdir="$(cat "$pdir_log")"
  [ ! -e "$pdir" ] || { echo "disposable profile survived timeout: $pdir"; return 1; }
}

@test "1.11.3: failed artifact cleanup reports diagnostic on server (0500/0000) and static paths, and distinguishes ENOENT" {
  # Direct _uvc_discard_shot checks: absent file -> 0; mode 0000 inaccessible dir -> 1.
  local proj_real
  proj_real="$(CDPATH='' cd -P "$PROJECT_DIR" && pwd -P)"
  run /bin/bash -c 'source "$1"; _uvc_discard_shot "$2" "$2/.claude/screenshots/does-not-exist.png"' _ "$CORE" "$proj_real"
  [ "$status" -eq 0 ]

  mkdir -p "$PROJECT_DIR/.claude/screenshots"
  printf 'x' > "$PROJECT_DIR/.claude/screenshots/locked.png"
  chmod 000 "$PROJECT_DIR/.claude/screenshots"
  run /bin/bash -c 'source "$1"; _uvc_discard_shot "$2" "$2/.claude/screenshots/locked.png"' _ "$CORE" "$proj_real"
  chmod 700 "$PROJECT_DIR/.claude/screenshots"
  [ "$status" -ne 0 ] || { echo "expected nonzero on EACCES lstat"; return 1; }
  rm -rf "$PROJECT_DIR/.claude/screenshots"

  # Server path: mode 0500 blocks unlink -> verdict still block, artifacts empty, diagnostic emitted.
  local tools="$BATS_TEST_TMPDIR/cleanup-tools"
  mkdir -p "$tools"
  printf '#!/bin/sh\nexit 0\n' > "$tools/curl"
  cat > "$tools/shot-lock-server" <<'SH'
#!/bin/sh
printf 'partial' > "$2"
chmod 500 "$(dirname "$2")"
exit 9
SH
  cat > "$tools/shot-lock-static" <<'SH'
#!/bin/sh
printf 'partial' > "$2"
case "$1" in
  */b.html)
    chmod 500 "$(dirname "$2")"
    exit 9
    ;;
  *) exit 0 ;;
esac
SH
  chmod +x "$tools/curl" "$tools/shot-lock-server" "$tools/shot-lock-static"

  run_core PATH="$tools:$PATH" UI_SHOT_CMD="$tools/shot-lock-server" UI_VERIFY_TIMEOUT=5
  chmod 700 "$PROJECT_DIR/.claude/screenshots" 2>/dev/null || true
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "block" ]
  [ "$(json_field '.artifacts | length')" -eq 0 ]
  [[ "$(json_field '.reason')" == *"cleanup of unverified artifact failed"* ]] || { echo "$output"; false; }
  rm -rf "$PROJECT_DIR/.claude/screenshots"

  # Static path: page 1 succeeds, page 2 locks directory and exits 9 -> block + empty artifacts + cleanup diagnostic.
  printf '#!/bin/sh\nexit 7\n' > "$tools/curl"
  git -C "$PROJECT_DIR" checkout -- view.tsx
  printf '<h1>a</h1>\n' > "$PROJECT_DIR/a.html"
  printf '<h1>b</h1>\n' > "$PROJECT_DIR/b.html"
  run_core PATH="$tools:$PATH" UI_STATIC=auto UI_SHOT_CMD="$tools/shot-lock-static" UI_VERIFY_TIMEOUT=5
  chmod 700 "$PROJECT_DIR/.claude/screenshots" 2>/dev/null || true
  [ "$status" -eq 0 ]
  [ "$(json_field '.verdict')" = "block" ]
  [ "$(json_field '.artifacts | length')" -eq 0 ]
  [[ "$(json_field '.reason')" == *"cleanup of unverified artifacts failed"* ]] || { echo "$output"; false; }
  rm -rf "$PROJECT_DIR/.claude/screenshots"
}
