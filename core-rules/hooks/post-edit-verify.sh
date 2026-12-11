#!/usr/bin/env bash
export GIT_OPTIONAL_LOCKS=0
# post-edit-verify.sh — PostToolUse on Edit|Write|MultiEdit. Async opt-in formatter.
# Source: Trellis / core-rules / hooks.md
#
# Contract:
#   - Default OFF: runs only when post_edit.format_on_save is true in
#     <repo>/.trellis.json (or .trellis.config.json / trellis.config.json).
#   - Formats the touched file in place using the repo's per-file formatter.
#   - Never runs linters or workspace-wide cargo clippy; never exits 2 or emits
#     a blocking decision.
#
# Dependencies: jq (required). Formatters are opportunistic: absence -> skip.

set -u

INPUT=$(cat)

__se_lib="$(dirname "${BASH_SOURCE[0]}")/lib/deps.sh"
[ -f "$__se_lib" ] || { echo "post-edit-verify: missing sibling lib at $__se_lib — re-run sync-hooks" >&2; exit 1; }
# shellcheck source=lib/deps.sh disable=SC1090
. "$__se_lib"
_se_load_heavy || { echo "post-edit-verify: missing sibling lib deps-heavy.sh beside $__se_lib — re-run sync-hooks" >&2; exit 1; }
_se_require_jq "post-edit-verify"

FILE_PATH=$(printf '%s' "$INPUT" | jq -r '.tool_input.file_path // .tool_input.filePath // empty')
[ -n "$FILE_PATH" ] || exit 0

case "$FILE_PATH" in
  *.ts|*.tsx|*.js|*.jsx|*.py|*.rs|*.go) ;;
  *) exit 0 ;;
esac

PROJECT_DIR=$(_se_project_dir)
REPO_ROOT=$(_se_repo_root "$PROJECT_DIR")

format_opted_in() {
  local cand state
  for cand in \
    "$PROJECT_DIR/.trellis.json" \
    "$REPO_ROOT/.trellis.json" \
    "$PROJECT_DIR/.trellis.config.json" \
    "$REPO_ROOT/.trellis.config.json" \
    "$PROJECT_DIR/trellis.config.json" \
    "$REPO_ROOT/trellis.config.json"; do
    [ -f "$cand" ] && [ ! -L "$cand" ] || continue
    if ! state=$(jq -r 'if type != "object" then "stop"
      elif has("post_edit") then
        if (.post_edit | type == "object") and (.post_edit.format_on_save == true) then "yes" else "no" end
      else "absent" end' "$cand" 2>/dev/null); then
      return 1
    fi
    case "$state" in
      yes) return 0 ;;
      no|stop) return 1 ;;
    esac
  done
  return 1
}

format_opted_in || exit 0

case "$FILE_PATH" in
  /*) TARGET_FILE="$FILE_PATH" ;;
  *) TARGET_FILE="$PROJECT_DIR/$FILE_PATH" ;;
esac
[ -f "$TARGET_FILE" ] || exit 0

_se_prepare_toolchain_shims "$PROJECT_DIR"

find_js_formatter() {
  local file="$1" dir root bin_dir parent kind=""
  SE_FMT_KIND="" SE_FMT_DIR="" SE_FMT_BIN="" SE_FMT_FILE=""
  dir=$(unset CDPATH; cd -P -- "$(dirname -- "$file")" 2>/dev/null && pwd -P) || return 1
  SE_FMT_FILE="$dir/$(basename -- "$file")"
  root=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || root="$PROJECT_DIR"
  root=$(unset CDPATH; cd -P -- "$root" 2>/dev/null && pwd -P) || return 1
  if [ "$root" != / ]; then
    case "$dir" in "$root"|"$root/"*) ;; *) return 1 ;; esac
  fi
  while :; do
    if [ -f "$dir/biome.json" ] || [ -f "$dir/biome.jsonc" ]; then
      kind="biome"; SE_FMT_DIR="$dir"; break
    fi
    if [ -f "$dir/.prettierrc" ] || [ -f "$dir/.prettierrc.json" ] || [ -f "$dir/.prettierrc.json5" ] \
       || [ -f "$dir/.prettierrc.yml" ] || [ -f "$dir/.prettierrc.yaml" ] || [ -f "$dir/.prettierrc.toml" ] \
       || [ -f "$dir/.prettierrc.js" ] || [ -f "$dir/.prettierrc.cjs" ] || [ -f "$dir/.prettierrc.mjs" ] \
       || [ -f "$dir/.prettierrc.ts" ] || [ -f "$dir/.prettierrc.cts" ] || [ -f "$dir/.prettierrc.mts" ] \
       || [ -f "$dir/prettier.config.js" ] || [ -f "$dir/prettier.config.cjs" ] || [ -f "$dir/prettier.config.mjs" ] \
       || [ -f "$dir/prettier.config.ts" ] || [ -f "$dir/prettier.config.cts" ] || [ -f "$dir/prettier.config.mts" ]; then
      kind="prettier"; SE_FMT_DIR="$dir"; break
    fi
    if [ -f "$dir/package.json" ] && jq -e 'type == "object" and has("prettier")' "$dir/package.json" >/dev/null 2>&1; then
      kind="prettier"; SE_FMT_DIR="$dir"; break
    fi
    [ "$dir" != "$root" ] && [ "$dir" != / ] || return 1
    parent=${dir%/*}; dir=${parent:-/}
  done
  SE_FMT_KIND="$kind"
  bin_dir="$SE_FMT_DIR"
  while :; do
    if [ -f "$bin_dir/node_modules/.bin/$kind" ] && [ -x "$bin_dir/node_modules/.bin/$kind" ]; then
      SE_FMT_BIN="$bin_dir/node_modules/.bin/$kind"
      break
    fi
    [ "$bin_dir" != "$root" ] && [ "$bin_dir" != / ] || break
    parent=${bin_dir%/*}; bin_dir=${parent:-/}
  done
  if [ -z "$SE_FMT_BIN" ] && command -v "$kind" >/dev/null 2>&1; then
    SE_FMT_BIN=$(command -v "$kind")
  fi
  return 0
}

report_failure() {
  local label="$1" out="$2"
  echo "post-edit-verify: ${label} failed for ${FILE_PATH}${out:+: $(printf '%s' "$out" | head -5)}" >&2
}

case "$TARGET_FILE" in
  *.ts|*.tsx|*.js|*.jsx)
    if find_js_formatter "$TARGET_FILE"; then
      case "$SE_FMT_KIND" in
        biome)
          if [ -n "$SE_FMT_BIN" ]; then
            OUT=$(cd "$SE_FMT_DIR" && "$SE_FMT_BIN" format --write "$SE_FMT_FILE" 2>&1)
            RC=$?
            if [ "$RC" -ne 0 ] && (cd "$SE_FMT_DIR" && "$SE_FMT_BIN" --version >/dev/null 2>&1); then
              report_failure "biome format" "$OUT"
            fi
          elif command -v npx >/dev/null 2>&1 && (cd "$SE_FMT_DIR" && npx --no-install biome --version >/dev/null 2>&1); then
            OUT=$(cd "$SE_FMT_DIR" && npx --no-install biome format --write "$SE_FMT_FILE" 2>&1) || report_failure "biome format" "$OUT"
          else
            echo "post-edit-verify: biome not found on PATH; JS/TS format skipped for ${FILE_PATH}" >&2
          fi
          ;;
        prettier)
          if [ -n "$SE_FMT_BIN" ]; then
            OUT=$(cd "$SE_FMT_DIR" && "$SE_FMT_BIN" --write "$SE_FMT_FILE" 2>&1)
            RC=$?
            if [ "$RC" -ne 0 ] && (cd "$SE_FMT_DIR" && "$SE_FMT_BIN" --version >/dev/null 2>&1); then
              report_failure "prettier" "$OUT"
            fi
          elif command -v npx >/dev/null 2>&1 && (cd "$SE_FMT_DIR" && npx --no-install prettier --version >/dev/null 2>&1); then
            OUT=$(cd "$SE_FMT_DIR" && npx --no-install prettier --write "$SE_FMT_FILE" 2>&1) || report_failure "prettier" "$OUT"
          else
            echo "post-edit-verify: prettier not found (no local install and no npx prettier on PATH); JS/TS format skipped for ${FILE_PATH}" >&2
          fi
          ;;
      esac
    fi
    ;;
  *.py)
    if command -v ruff >/dev/null 2>&1; then
      OUT=$(ruff format "$TARGET_FILE" 2>&1) || report_failure "ruff format" "$OUT"
    else
      echo "post-edit-verify: ruff not found on PATH; Python format skipped for ${FILE_PATH}" >&2
    fi
    ;;
  *.rs)
    if command -v rustfmt >/dev/null 2>&1; then
      OUT=$(rustfmt "$TARGET_FILE" 2>&1) || report_failure "rustfmt" "$OUT"
    else
      echo "post-edit-verify: rustfmt not found on PATH; Rust format skipped for ${FILE_PATH}" >&2
    fi
    ;;
  *.go)
    if command -v gofmt >/dev/null 2>&1; then
      OUT=$(gofmt -w "$TARGET_FILE" 2>&1) || report_failure "gofmt" "$OUT"
    else
      echo "post-edit-verify: gofmt not found on PATH; Go format skipped for ${FILE_PATH}" >&2
    fi
    ;;
esac

exit 0
