#!/usr/bin/env bash
# fleet-marker-grep.sh — zero-hit sweep for the retired receipt markers
# (spec 087 W18/T61, SC-21). The marker grammar is the 1.6.2 RZ pattern:
# agents no longer emit a receipt or follow-ups marker, and no hook,
# skill, rule file or binary may ask for or describe one.
#
# Usage:
#   scripts/fleet-marker-grep.sh
#       Fleet sweep: every active checkout in the machine registry
#       ($TRELLIS_HOME/registry.json, default ~/.trellis), this repo
#       (the checkout holding this script, plus that repo's main
#       working tree when this script runs from a linked worktree),
#       and the native binaries of the releases those checkouts have
#       adopted (older installed releases are not swept, so they
#       cannot block a zero-hit verdict). Project roots are scanned
#       on the SC-21 paths only, plus each project's active Git hooks
#       directory resolved with
#       `git rev-parse --path-format=absolute --git-path hooks`
#       (core.hooksPath may point outside the project). Symlinked
#       skill and runtime trees below a root are followed (find -L;
#       BSD grep -R does not follow symlinks below the given path).
#   scripts/fleet-marker-grep.sh DIR [DIR ...]
#       Payload sweep: scan each given tree in full, excluding only
#       the anchored historical-record paths below the given root:
#       audits, specs, research, notes, core-rules/evals, docs/plans,
#       docs/specs, docs/adr, the root record file, and the root
#       CHANGELOG.md and docs/UPGRADING.md (dated history). Record
#       and history names nested deeper are live surfaces and hit.
#   scripts/fleet-marker-grep.sh [--binaries PATH]... [--releases V[,V...] ...] [DIR ...]
#       --binaries takes one binary file, or one directory holding
#       trellis-hooks binaries, per occurrence; repeat it to sweep
#       several. --releases takes version names (or release
#       directories); binaries come from
#       $TRELLIS_HOME/releases/<version>/payload/core-rules/native.
#       Hits are searched in `strings -a` output. When a binary sweep
#       runs but finds no binary, the sweep reports
#       "no binaries checked" and exits 2 instead of passing clean;
#       a named release or binary directory yielding no binary is
#       likewise an error, even when another binary was checked.
#
# Exit: 0 = no hits, 1 = at least one hit, 2 = usage or scan error.

set -uo pipefail
export LC_ALL=C

# Built from split literals so this file itself carries no marker text
# and never hits an external payload sweep of any checkout.
PATTERN='dod''-receipt|dod'' receipt|follow''-ups:|<!-- follow''-ups|follow''-ups -->|follow''-ups.{0,3} (prose )?block|references/follow''-ups'

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"
TRELLIS_HOME="${TRELLIS_HOME:-$HOME/.trellis}"

hits=0
errors=0
binaries_checked=0
binary_sweep=0

canon() {
  # Canonical absolute path for an existing path, else the path as given.
  local p="$1" d b
  if [ -d "$p" ]; then
    (cd "$p" 2>/dev/null && pwd -P)
  elif [ -e "$p" ] || [ -L "$p" ]; then
    d="$(dirname "$p")"; b="$(basename "$p")"
    printf '%s/%s\n' "$(cd "$d" 2>/dev/null && pwd -P)" "$b"
  else
    printf '%s\n' "$p"
  fi
}

usage() {
  sed -n '2,41p' "$0" >&2
}

# grep_text PATH [payload-root]
# Prints hits (path:line:text). Directory traversal uses find -L so
# symlinked trees below PATH (release skills, the runtime farm) are
# followed on BSD and GNU alike. With a payload root, only the
# anchored historical-record paths below that root are pruned: a
# name at any greater depth is a live surface and still hits. In
# fleet (SC-21) mode only the root's own .git is pruned.
grep_text() {
  local path="$1" root="${2:-}"
  local out=""
  if [ -f "$path" ]; then
    out="$(grep -H -I -n -i -E "$PATTERN" -- "$path" 2>/dev/null || true)"
  elif [ -n "$root" ]; then
    out="$(find -L "$path" \
        \( -path "$root/.git" \
           -o -path "$root/audits" -o -path "$root/specs" \
           -o -path "$root/research" -o -path "$root/notes" \
           -o -path "$root/core-rules/evals" \
           -o -path "$root/docs/plans" -o -path "$root/docs/specs" \
           -o -path "$root/docs/adr" -o -path "$root/follow-ups.md" \
           -o -path "$root/CHANGELOG.md" \
           -o -path "$root/docs/UPGRADING.md" \) -prune -o \
        -type f -exec grep -H -I -n -i -E "$PATTERN" {} + 2>/dev/null || true)"
  else
    out="$(find -L "$path" \
        \( -path "$path/.git" \) -prune -o \
        -type f -exec grep -H -I -n -i -E "$PATTERN" {} + 2>/dev/null || true)"
  fi
  [ -n "$out" ] || return 0
  if [ -n "$root" ]; then
    out="$(printf '%s\n' "$out" \
      | grep -v -F -e "$root/CHANGELOG.md:" -e "$root/docs/UPGRADING.md:" || true)"
  fi
  [ -n "$out" ] || return 0
  printf '%s\n' "$out"
  hits=1
}

scan_text() {
  local path="$1" root="${2:-}"
  if [ -f "$path" ]; then
    grep_text "$path" "$root"
  elif [ -d "$path" ] || [ -L "$path" ]; then
    grep_text "$path" "$root"
  else
    printf 'fleet-marker-grep: missing path: %s\n' "$path" >&2
    errors=1
  fi
}

# SC-21 project paths inside one attached checkout.
scan_project() {
  local root="$1" rel target hooks_dir
  for rel in CLAUDE.md AGENTS.md \
      .codex/hooks.json .agents/hooks.json .gemini/hooks \
      .claude/hooks .codex/hooks .claude/skills .agents/skills \
      .trellis/runtime/core-rules; do
    target="$root/$rel"
    [ -e "$target" ] || [ -L "$target" ] || continue
    scan_text "$target"
  done
  for target in "$root"/.claude/settings*.json; do
    [ -e "$target" ] || [ -L "$target" ] || continue
    scan_text "$target"
  done
  hooks_dir="$(git -C "$root" rev-parse --path-format=absolute --git-path hooks 2>/dev/null \
    || git -C "$root" rev-parse --git-path hooks 2>/dev/null || true)"
  if [ -n "$hooks_dir" ]; then
    case "$hooks_dir" in
      /*) ;;
      *) hooks_dir="$root/$hooks_dir" ;;
    esac
    [ -d "$hooks_dir" ] && scan_text "$hooks_dir"
  fi
}

scan_binary() {
  local bin="$1" out
  [ -f "$bin" ] || { printf 'fleet-marker-grep: missing binary: %s\n' "$bin" >&2; errors=1; return; }
  binaries_checked=$((binaries_checked + 1))
  if command -v strings >/dev/null 2>&1; then
    out="$(strings -a "$bin" 2>/dev/null | grep -n -i -E "$PATTERN" || true)"
  else
    out="$(grep -a -n -i -E "$PATTERN" -- "$bin" 2>/dev/null || true)"
  fi
  [ -n "$out" ] || return 0
  printf '%s\n' "$out" | sed "s|^|$bin:|"
  hits=1
}

scan_binary_path() {
  local p="$1" f found=0
  if [ -f "$p" ]; then
    scan_binary "$p"
  elif [ -d "$p" ]; then
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      found=1
      scan_binary "$f"
    done < <(find -L "$p" -name 'trellis-hooks' -type f 2>/dev/null)
    if [ "$found" -eq 0 ]; then
      printf 'fleet-marker-grep: no trellis-hooks binary under %s\n' "$p" >&2
      errors=1
    fi
  else
    printf 'fleet-marker-grep: missing binary path: %s\n' "$p" >&2
    errors=1
  fi
}

# scan_release ITEM: a version name (binaries under
# $TRELLIS_HOME/releases/<version>/payload/core-rules/native) or a
# release directory holding native/*/trellis-hooks binaries.
scan_release() {
  local item="$1" base f found=0
  binary_sweep=1
  if [ -d "$item" ]; then
    base="$item"
  else
    base="$TRELLIS_HOME/releases/$item/payload/core-rules/native"
  fi
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    found=1
    scan_binary "$f"
  done < <(find -L "$base" -name 'trellis-hooks' -type f 2>/dev/null)
  if [ "$found" -eq 0 ]; then
    printf 'fleet-marker-grep: no trellis-hooks binary under release %s (%s)\n' "$item" "$base" >&2
    errors=1
  fi
}

add_release_list() {
  local a="$1"
  while [ -n "$a" ]; do
    case "$a" in
      *,*) release_items+=("${a%%,*}"); a="${a#*,}" ;;
      *) release_items+=("$a"); a="" ;;
    esac
  done
}

payload_roots=()
binary_paths=()
release_items=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --binaries)
      binary_sweep=1
      shift
      if [ "$#" -eq 0 ]; then
        printf 'fleet-marker-grep: --binaries needs a value\n' >&2
        exit 2
      fi
      case "$1" in
        --*)
          printf 'fleet-marker-grep: --binaries needs a value\n' >&2
          exit 2
          ;;
      esac
      binary_paths+=("$1")
      shift
      ;;
    --releases)
      binary_sweep=1
      shift
      [ "$#" -gt 0 ] || { printf 'fleet-marker-grep: --releases needs a value\n' >&2; exit 2; }
      add_release_list "$1"
      shift
      ;;
    -h|--help)
      usage
      exit 2
      ;;
    --*)
      printf 'fleet-marker-grep: unknown option: %s\n' "$1" >&2
      usage
      exit 2
      ;;
    *)
      payload_roots+=("$1")
      shift
      ;;
  esac
done

for bin_p in "${binary_paths[@]:-}"; do
  [ -n "$bin_p" ] && scan_binary_path "$bin_p"
done
for rel_item in "${release_items[@]:-}"; do
  [ -n "$rel_item" ] && scan_release "$rel_item"
done

if [ "${#payload_roots[@]}" -gt 0 ]; then
  for root in "${payload_roots[@]}"; do
    scan_text "$(canon "$root")" "$(canon "$root")"
  done
elif [ "$binary_sweep" -eq 0 ]; then
  # Fleet mode: registry active checkouts, this repo (plus its main
  # working tree when run from a linked worktree), and the native
  # binaries of the releases those checkouts have adopted.
  binary_sweep=1
  roots_tmp="$(mktemp -d "${TMPDIR:-/tmp}/fleet-marker-grep.XXXXXX")"
  trap 'rm -rf "$roots_tmp"' EXIT
  if [ -f "$TRELLIS_HOME/registry.json" ]; then
    if command -v jq >/dev/null 2>&1; then
      jq -r '.projects // {} | to_entries[]
             | select(.value.status == "active")
             | (.value.checkouts // {})[]?.root' \
           "$TRELLIS_HOME/registry.json" 2>/dev/null >> "$roots_tmp/roots" || true
      jq -r '.projects // {} | to_entries[]
             | select(.value.status == "active")
             | (.value.checkouts // {})[]? | .release // empty' \
           "$TRELLIS_HOME/registry.json" 2>/dev/null >> "$roots_tmp/releases" || true
    else
      printf 'fleet-marker-grep: jq not found; cannot read %s/registry.json; scanning this repo only (install jq, or inspect adopted checkouts with trellis registry list)\n' \
        "$TRELLIS_HOME" >&2
      errors=1
    fi
  else
    printf 'fleet-marker-grep: no registry file at %s/registry.json; scanning this repo only\n' \
      "$TRELLIS_HOME" >&2
  fi
  printf '%s\n' "$REPO_ROOT" >> "$roots_tmp/roots"
  # Main working tree of this repository: when the script runs from
  # a linked worktree, REPO_ROOT is that worktree and the primary
  # checkout (an SC-21 surface of its own) would otherwise be missed.
  main_root="$(git -C "$REPO_ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
  if [ -n "$main_root" ] \
    && [ "$(git -C "$REPO_ROOT" rev-parse --is-bare-repository 2>/dev/null || printf 'false')" != "true" ]; then
    printf '%s\n' "$(dirname "$main_root")" >> "$roots_tmp/roots"
  fi
  while IFS= read -r root; do
    [ -n "$root" ] || continue
    if [ ! -d "$root" ]; then
      printf 'fleet-marker-grep: registered root missing: %s\n' "$root" >&2
      errors=1
      continue
    fi
    scan_project "$(canon "$root")"
  done < <(sort -u "$roots_tmp/roots")
  if [ -f "$roots_tmp/releases" ]; then
    while IFS= read -r ver; do
      [ -n "$ver" ] && scan_release "$ver"
    done < <(sort -u "$roots_tmp/releases")
  fi
else
  # --binaries/--releases with no payload roots: binary sweep only.
  :
fi

if [ "$binary_sweep" -ne 0 ]; then
  if [ "$binaries_checked" -eq 0 ]; then
    printf 'fleet-marker-grep: no binaries checked\n' >&2
    errors=1
  else
    printf 'fleet-marker-grep: checked %s native binaries\n' "$binaries_checked" >&2
  fi
fi

if [ "$hits" -ne 0 ]; then
  exit 1
fi
if [ "$errors" -ne 0 ]; then
  exit 2
fi
exit 0
