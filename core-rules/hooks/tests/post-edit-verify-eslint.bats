#!/usr/bin/env bats
# post-edit-verify (Claude and Codex) is an optional non-blocking formatter:
#   - Default OFF: without post_edit.format_on_save: true in .trellis.json (or
#     legacy/runtime config), it exits 0 silently without starting any linter or
#     formatter, even when lint configs and failing linters are installed.
#   - With post_edit.format_on_save: true, it formats the touched file in place
#     (biome format --write, prettier --write, ruff format, rustfmt, gofmt -w).
#   - It never runs eslint, oxlint, ruff check, golangci-lint, go vet, or
#     workspace-wide cargo clippy, and never exits 2 or emits a block decision.

load helpers

REPO_ROOT="$(cd "$HOOKS_DIR/../.." && pwd -P)"

setup() {
  export HOME="$BATS_TEST_TMPDIR/home"
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  mkdir -p "$HOME" "$TRELLIS_HOME"
  PROJECT="$BATS_TEST_TMPDIR/project"
  mkdir -p "$PROJECT/src"
  PROJECT="$(cd -P "$PROJECT" && pwd -P)"
  git -C "$PROJECT" -c core.hooksPath=/dev/null -c init.templateDir= init -q
  printf 'export const   a =   1 ;\n' >"$PROJECT/src/a.ts"
  export CLAUDE_PROJECT_DIR="$PROJECT" CODEX_PROJECT_DIR="$PROJECT"
  export TRELLIS_ROOT="$REPO_ROOT"

  BIN="$BATS_TEST_TMPDIR/bin"
  CALLS="$BATS_TEST_TMPDIR/calls"
  mkdir -p "$BIN"
  : >"$CALLS"
  cat >"$BIN/npx" <<EOF
#!/bin/sh
printf 'npx %s\n' "\$*" >>"$CALLS"
case "\$*" in
  *--version*) exit "\${NPX_FMT:-1}" ;;
  *"prettier --write "*)
    shift 3
    printf 'formatted-by-npx-prettier\n' >"\$1"
    exit "\${NPX_FMT_RC:-0}"
    ;;
  *"biome format --write "*)
    shift 4
    printf 'formatted-by-npx-biome\n' >"\$1"
    exit "\${NPX_FMT_RC:-0}"
    ;;
esac
exit 1
EOF
  chmod +x "$BIN/npx"
}

opt_in() {
  printf '{"schema_version":1,"project_id":"pev-fixture","post_edit":{"format_on_save":%s}}\n' "${1:-true}" >"$PROJECT/.trellis.json"
}

local_prettier() {  # <exit-code> [<version-exit>]
  mkdir -p "$PROJECT/node_modules/.bin"
  cat >"$PROJECT/node_modules/.bin/prettier" <<EOF
#!/bin/sh
printf 'prettier %s\n' "\$*" >>"$CALLS"
[ "\$1" = --version ] && exit ${2:-0}
if [ "${1:-0}" -eq 0 ] && [ "\$1" = --write ] && [ -f "\$2" ]; then
  printf 'formatted-by-local-prettier\n' >"\$2"
fi
[ "${1:-0}" -eq 0 ] || echo local-prettier-error >&2
exit ${1:-0}
EOF
  chmod +x "$PROJECT/node_modules/.bin/prettier"
}

local_biome() {  # <exit-code>
  mkdir -p "$PROJECT/node_modules/.bin"
  cat >"$PROJECT/node_modules/.bin/biome" <<EOF
#!/bin/sh
printf 'biome %s\n' "\$*" >>"$CALLS"
[ "\$1" = --version ] && exit 0
if [ "${1:-0}" -eq 0 ] && [ "\$1" = format ] && [ "\$2" = --write ] && [ -f "\$3" ]; then
  printf 'formatted-by-local-biome\n' >"\$3"
fi
[ "${1:-0}" -eq 0 ] || echo local-biome-error >&2
exit ${1:-0}
EOF
  chmod +x "$PROJECT/node_modules/.bin/biome"
}

run_claude() {
  local event
  event="$(jq -nc --arg target "${EDIT_TARGET:-src/a.ts}" '{tool_name:"Edit",tool_input:{file_path:$target}}')"
  run --separate-stderr env PATH="$BIN:$PATH" bash -c 'cd "$1" && exec bash "$2"' _ "$PROJECT" "$HOOKS_DIR/post-edit-verify.sh" <<<"$event"
}

run_codex() {
  run --separate-stderr env PATH="$BIN:$PATH" bash "$CODEX_HOOKS_DIR/post-edit-verify.sh" \
    <<<"$(jq -nc --arg cwd "$PROJECT" --arg target "${EDIT_TARGET:-src/a.ts}" '{cwd:$cwd,tool_name:"Edit",tool_input:{file_path:$target},tool_response:{success:true}}')"
}

@test "without post_edit.format_on_save true, an edit with lint errors is unblocked and runs no tools" {
  local runner start elapsed
  bats_require_minimum_version 1.5.0
  printf 'export default [];\n' >"$PROJECT/eslint.config.js"
  printf '{}\n' >"$PROJECT/.prettierrc"
  local_prettier 0
  for tool in eslint oxlint cargo; do
    cat >"$BIN/$tool" <<EOF
#!/bin/sh
printf '%s %s\n' "$tool" "\$*" >>"$CALLS"
sleep 5
exit 1
EOF
    chmod +x "$BIN/$tool"
  done
  for state in absent false; do
    [ "$state" = absent ] || opt_in false
    for runner in run_claude run_codex; do
      : >"$CALLS"
      start=$SECONDS
      "$runner"
      elapsed=$((SECONDS - start))
      [ "$status" -eq 0 ] || { echo "$state $runner: status=$status stdout=$output stderr=$stderr"; return 1; }
      [ -z "$output" ]
      [ -z "$stderr" ]
      [ ! -s "$CALLS" ] || { cat "$CALLS"; return 1; }
      [ "$elapsed" -le 1 ] || { echo "latency ${elapsed}s exceeded 1s"; return 1; }
    done
  done
}

@test "with format_on_save true, local prettier formats in place without npx or linters" {
  local runner
  bats_require_minimum_version 1.5.0
  opt_in true
  printf '{}\n' >"$PROJECT/.prettierrc.json"
  printf 'export default [];\n' >"$PROJECT/eslint.config.js"
  local_prettier 0
  cat >"$BIN/eslint" <<EOF
#!/bin/sh
printf 'eslint %s\n' "\$*" >>"$CALLS"
exit 1
EOF
  chmod +x "$BIN/eslint"
  for runner in run_claude run_codex; do
    printf 'export const unformatted = 1;\n' >"$PROJECT/src/a.ts"
    : >"$CALLS"
    "$runner"
    [ "$status" -eq 0 ] || { echo "$runner: $status $output $stderr"; return 1; }
    [ -z "$output" ]
    [ "$(cat "$PROJECT/src/a.ts")" = "formatted-by-local-prettier" ]
    [ "$(grep -c '^prettier --write .*src/a\.ts$' "$CALLS")" -eq 1 ] || { cat "$CALLS"; return 1; }
    [ "$(grep -c '^npx ' "$CALLS")" -eq 0 ]
    [ "$(grep -c '^eslint ' "$CALLS")" -eq 0 ]
  done
}

@test "biome config takes precedence over prettier and formats in place" {
  local runner
  bats_require_minimum_version 1.5.0
  opt_in true
  printf '{}\n' >"$PROJECT/biome.json"
  printf '{}\n' >"$PROJECT/.prettierrc"
  local_prettier 0
  local_biome 0
  for runner in run_claude run_codex; do
    printf 'export const b = 2;\n' >"$PROJECT/src/a.ts"
    : >"$CALLS"
    "$runner"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(cat "$PROJECT/src/a.ts")" = "formatted-by-local-biome" ]
    grep -q '^biome format --write ' "$CALLS"
    ! grep -q '^prettier ' "$CALLS"
  done
}

@test "nested workspace formatter config formats from its owning directory with hoisted binary" {
  local runner
  bats_require_minimum_version 1.5.0
  opt_in true
  mkdir -p "$PROJECT/packages/web/src"
  printf '{}\n' >"$PROJECT/packages/web/prettier.config.mjs"
  printf 'export const nested = 1;\n' >"$PROJECT/packages/web/src/a.ts"
  export EDIT_TARGET='packages/web/src/a.ts'
  mkdir -p "$PROJECT/node_modules/.bin"
  cat >"$PROJECT/node_modules/.bin/prettier" <<EOF
#!/bin/sh
printf 'cwd=%s args=%s\n' "\$PWD" "\$*" >>"$CALLS"
printf 'nested-formatted\n' >"\$2"
exit 0
EOF
  chmod +x "$PROJECT/node_modules/.bin/prettier"
  for runner in run_claude run_codex; do
    printf 'export const nested = 1;\n' >"$PROJECT/packages/web/src/a.ts"
    : >"$CALLS"
    "$runner"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(cat "$PROJECT/packages/web/src/a.ts")" = "nested-formatted" ]
    grep -q "^cwd=$PROJECT/packages/web args=--write " "$CALLS"
  done
}

@test "without a local formatter binary, npx --no-install probes and formats" {
  local runner
  bats_require_minimum_version 1.5.0
  opt_in true
  printf '{}\n' >"$PROJECT/.prettierrc"
  for runner in run_claude run_codex; do
    printf 'export const x = 1;\n' >"$PROJECT/src/a.ts"
    : >"$CALLS"
    NPX_FMT=0 "$runner"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ "$(cat "$PROJECT/src/a.ts")" = "formatted-by-npx-prettier" ]
    [ "$(sed -n 1p "$CALLS")" = "npx --no-install prettier --version" ]
    [[ "$(sed -n 2p "$CALLS")" == "npx --no-install prettier --write "*src/a.ts ]] || false
  done
}

@test "formatter failures and broken installs never exit 2 or emit block JSON" {
  local runner
  bats_require_minimum_version 1.5.0
  opt_in true
  printf '{}\n' >"$PROJECT/.prettierrc"
  local_prettier 1 0
  for runner in run_claude run_codex; do
    : >"$CALLS"
    "$runner"
    [ "$status" -eq 0 ] || { echo "$runner exited $status"; return 1; }
    [ -z "$output" ] || { echo "unexpected stdout: $output"; return 1; }
    [[ "$stderr" == *"post-edit-verify: prettier failed for "* ]] || { echo "missing warning: $stderr"; return 1; }
  done
  # Broken local install (--version fails) is skipped silently.
  local_prettier 1 1
  for runner in run_claude run_codex; do
    : >"$CALLS"
    "$runner"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ -z "$stderr" ]
  done
}

@test "Python, Rust and Go run per-file formatters only and never cargo clippy" {
  local runner
  bats_require_minimum_version 1.5.0
  opt_in true
  printf '[package]\nname = "fx"\nversion = "0.1.0"\n' >"$PROJECT/Cargo.toml"
  printf 'x=1\n' >"$PROJECT/src/a.py"
  printf 'fn main(){}\n' >"$PROJECT/src/a.rs"
  printf 'package main\n' >"$PROJECT/src/a.go"

  cat >"$BIN/ruff" <<EOF
#!/bin/sh
printf 'ruff %s\n' "\$*" >>"$CALLS"
exit 0
EOF
  cat >"$BIN/rustfmt" <<EOF
#!/bin/sh
printf 'rustfmt %s\n' "\$*" >>"$CALLS"
exit 0
EOF
  cat >"$BIN/cargo" <<EOF
#!/bin/sh
printf 'cargo %s\n' "\$*" >>"$CALLS"
exit 1
EOF
  cat >"$BIN/gofmt" <<EOF
#!/bin/sh
printf 'gofmt %s\n' "\$*" >>"$CALLS"
exit 0
EOF
  chmod +x "$BIN/ruff" "$BIN/rustfmt" "$BIN/cargo" "$BIN/gofmt"

  for runner in run_claude run_codex; do
    : >"$CALLS"
    EDIT_TARGET="src/a.py" "$runner"
    [ "$status" -eq 0 ] && [ -z "$output" ]
    grep -q '^ruff format .*src/a\.py$' "$CALLS"

    : >"$CALLS"
    EDIT_TARGET="src/a.rs" "$runner"
    [ "$status" -eq 0 ] && [ -z "$output" ]
    grep -q '^rustfmt .*src/a\.rs$' "$CALLS"
    ! grep -q '^cargo ' "$CALLS"

    : >"$CALLS"
    EDIT_TARGET="src/a.go" "$runner"
    [ "$status" -eq 0 ] && [ -z "$output" ]
    grep -q '^gofmt -w .*src/a\.go$' "$CALLS"
  done
}

@test "Claude async template registration formats in background via rendered direct and shell forms" {
  bats_require_minimum_version 1.5.0
  local target payload source manifest asset digest size version companion context
  local direct_render shell_render async_hook cmd shell_cmd bg_pid
  local -a args=()
  case "$(uname -s):$(uname -m)" in
    Darwin:arm64) target=aarch64-apple-darwin ;;
    Linux:x86_64) target=x86_64-unknown-linux-musl ;;
    Linux:aarch64) target=aarch64-unknown-linux-musl ;;
    *) skip "unsupported native candidate fixture host" ;;
  esac

  mkdir -p "$HOME/.local/bin" "$TRELLIS_HOME"
  chmod 700 "$HOME" "$TRELLIS_HOME"
  cp "$REPO_ROOT/scripts/trellis-launcher.sh" "$HOME/.local/bin/trellis"
  chmod 755 "$HOME/.local/bin/trellis"

  payload="$BATS_TEST_TMPDIR/render-payload"
  mkdir -p "$payload/core-rules/templates"
  cp -R "$REPO_ROOT/core-rules/native" "$payload/core-rules/native"
  cp "$REPO_ROOT/core-rules/templates/claude-settings.local.json" "$payload/core-rules/templates/claude-settings.local.json"
  source="$payload/core-rules/templates/claude-settings.local.json"
  manifest="$payload/core-rules/native/artifacts.json"
  asset="$payload/core-rules/native/$target/trellis-hooks"
  if [ ! -f "$asset" ]; then
    mkdir -p "${asset%/*}"
    printf 'inert candidate fixture\n' >"$asset"
    digest="$(shasum -a 256 "$asset")"; digest="${digest%% *}"
    size="$(wc -c <"$asset" | tr -d ' ')"
    jq --arg t "$target" --arg digest "$digest" --argjson size "$size" \
      '.assets[$t] = {path:($t + "/trellis-hooks"),sha256:$digest,size:$size,format:"fixture",signature:"fixture",minimum_os:null}' \
      "$manifest" >"$manifest.next" && mv "$manifest.next" "$manifest"
  fi
  version="$(jq -r '.version' "$manifest")"
  digest="$(jq -r --arg t "$target" '.assets[$t].sha256' "$manifest")"
  companion="$TRELLIS_HOME/bin/native/$version/$target/$digest/trellis-hooks"
  mkdir -p "${companion%/*}"
  chmod 700 "$TRELLIS_HOME/bin" "$TRELLIS_HOME/bin/native" "$TRELLIS_HOME/bin/native/$version" "$TRELLIS_HOME/bin/native/$version/$target" "${companion%/*}"
  cp "$asset" "$companion"
  chmod 500 "$companion"

  context="$(bash -c 'source "$1"; attachment_contextual_render_context "$2"' _ "$REPO_ROOT/scripts/lib/attachment.sh" "$TRELLIS_HOME")"

  # Unopted project omits the async PostToolUse entry on both direct and shell routes.
  for form in direct shell; do
    bash -c 'source "$1"; f="$6"; attachment_claude_on_failure_supported() { [ "$f" = direct ]; }; attachment_contextual_template_render "$2" "$3" "$4" "$5"' \
      _ "$REPO_ROOT/scripts/lib/attachment.sh" "$source" "core-rules/templates/claude-settings.local.json" "$context" "$PROJECT" "$form" |
      jq -e '(.hooks.PostToolUse | length) == 1 and ([.hooks.PostToolUse[] | select(.matcher == "Write|Edit|MultiEdit")] | length) == 0' >/dev/null
  done

  opt_in true
  mkdir -p "$PROJECT/.trellis"
  ln -s "$REPO_ROOT" "$PROJECT/.trellis/runtime"
  printf '{}\n' >"$PROJECT/.prettierrc"
  mkdir -p "$PROJECT/node_modules/.bin"
  cat >"$PROJECT/node_modules/.bin/prettier" <<'EOF'
#!/bin/sh
sleep 0.05
printf 'async-formatted-%s\n' "${FMT_MODE:-unknown}" >"$2"
EOF
  chmod +x "$PROJECT/node_modules/.bin/prettier"

  # 1. Rendered direct=true exec-form async registration formats in background.
  direct_render="$(bash -c 'source "$1"; attachment_claude_on_failure_supported() { return 0; }; attachment_contextual_template_render "$2" "$3" "$4" "$5"' \
    _ "$REPO_ROOT/scripts/lib/attachment.sh" "$source" "core-rules/templates/claude-settings.local.json" "$context" "$PROJECT")"
  async_hook="$(printf '%s' "$direct_render" | jq -c '.hooks.PostToolUse[] | select(.matcher == "Write|Edit|MultiEdit") | .hooks[0]')"
  printf '%s' "$async_hook" | jq -e '.async == true and .command == "/usr/bin/env" and (.args | type == "array")' >/dev/null
  cmd="$(printf '%s' "$async_hook" | jq -r '.command')"
  args=()
  while IFS= read -r line; do
    args+=("${line//\$\{CLAUDE_PROJECT_DIR\}/$PROJECT}")
  done < <(printf '%s' "$async_hook" | jq -r '.args[]')

  printf 'unformatted\n' >"$PROJECT/src/a.ts"
  (
    printf '%s' '{"tool_name":"Edit","tool_input":{"file_path":"src/a.ts"}}' |
      FMT_MODE=direct CLAUDE_PROJECT_DIR="$PROJECT" "$cmd" "${args[@]}" >/dev/null 2>&1
  ) &
  bg_pid=$!
  wait "$bg_pid"
  [ "$(cat "$PROJECT/src/a.ts")" = "async-formatted-direct" ]

  # 2. Rendered direct=false downgraded shell-form async registration formats in background.
  shell_render="$(bash -c 'source "$1"; attachment_claude_on_failure_supported() { return 1; }; attachment_contextual_template_render "$2" "$3" "$4" "$5"' \
    _ "$REPO_ROOT/scripts/lib/attachment.sh" "$source" "core-rules/templates/claude-settings.local.json" "$context" "$PROJECT")"
  async_hook="$(printf '%s' "$shell_render" | jq -c '.hooks.PostToolUse[] | select(.matcher == "Write|Edit|MultiEdit") | .hooks[0]')"
  printf '%s' "$async_hook" | jq -e '.async == true and (has("args") | not) and (.command | type == "string")' >/dev/null
  shell_cmd="$(printf '%s' "$async_hook" | jq -r '.command')"

  printf 'unformatted\n' >"$PROJECT/src/a.ts"
  (
    printf '%s' '{"tool_name":"Edit","tool_input":{"file_path":"src/a.ts"}}' |
      FMT_MODE=shell CLAUDE_PROJECT_DIR="$PROJECT" /bin/sh -c "$shell_cmd" >/dev/null 2>&1
  ) &
  bg_pid=$!
  wait "$bg_pid"
  [ "$(cat "$PROJECT/src/a.ts")" = "async-formatted-shell" ]
}
