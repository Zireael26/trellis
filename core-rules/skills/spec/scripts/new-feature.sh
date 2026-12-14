#!/usr/bin/env bash
# Scaffold a one-file spec at <repo-root>/specs/<NNN>-<slug>/spec.md.
#
# Behavior:
#   - Must run inside a Git work tree.
#   - Picks the next zero-padded number (NNN) across working-tree specs and
#     every Git ref (HEAD, local branches, remote-tracking refs, tags).
#   - Does NOT create or switch branches, and does NOT require a clean tree
#     or a main/master checkout.
#   - Copies references/spec-template.md to specs/<NNN>-<slug>/spec.md with
#     <NNN>, <slug>, and YYYY-MM-DD filled in.
#   - Refuses to overwrite an existing target directory.
#
# Usage:
#   new-feature.sh <slug>
#   new-feature.sh -h | --help

set -euo pipefail

export GIT_OPTIONAL_LOCKS=0

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
if [ -L "$0" ]; then
  REAL="$(readlink -f "$0" 2>/dev/null || python3 -I -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$0")"
  SCRIPT_DIR="$(cd "$(dirname "$REAL")" && pwd -P)"
fi
SKILL_DIR="$(cd "$SCRIPT_DIR/.." && pwd -P)"
TEMPLATE="$SKILL_DIR/references/spec-template.md"

SLUG=""

while [ $# -gt 0 ]; do
  arg="$1"
  case "$arg" in
    --no-branch)
      # Accepted as a compatibility no-op: new-feature.sh never creates branches.
      ;;
    --help|-h)
      sed -n '2,/^$/p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    -*)
      echo "unknown option: $arg" >&2
      echo "usage: new-feature.sh <slug>" >&2
      exit 2
      ;;
    *)
      if [ -z "$SLUG" ]; then
        SLUG="$arg"
      else
        echo "unexpected argument: $arg (slug already set to '$SLUG')" >&2
        exit 2
      fi
      ;;
  esac
  shift
done

if [ -z "$SLUG" ]; then
  echo "usage: new-feature.sh <slug>" >&2
  exit 2
fi

# Slug validation: kebab-case, alnum + dash, no leading/trailing dash, max 40.
if ! printf '%s\n' "$SLUG" | /usr/bin/env LC_ALL=C grep -qE '^[a-z0-9]([a-z0-9-]{0,38}[a-z0-9])?$'; then
  echo "invalid slug: '$SLUG'" >&2
  echo "  must be kebab-case ([a-z0-9-]), 1-40 chars, no leading/trailing dash" >&2
  exit 2
fi

if ! git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "not inside a git work tree" >&2
  exit 1
fi
REPO_ROOT="$(git rev-parse --show-toplevel)"
SPECS_SUBDIR="specs"
SPECS_DIR="$REPO_ROOT/$SPECS_SUBDIR"

if [ -e "$SPECS_DIR" ] && [ ! -d "$SPECS_DIR" ]; then
  echo "specs path exists and is not a directory: $SPECS_DIR" >&2
  exit 1
fi
if [ ! -f "$TEMPLATE" ]; then
  echo "template missing at $TEMPLATE" >&2
  exit 1
fi

list_spec_entries() {
  local entry tree_oid
  if [ -d "$SPECS_DIR" ]; then
    for entry in "$SPECS_DIR"/[0-9]*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue
      basename "$entry"
    done
  fi
  # shellcheck disable=SC2016
  {
    git -C "$REPO_ROOT" for-each-ref --format="%(objectname):$SPECS_SUBDIR" 2>/dev/null || true
    if git -C "$REPO_ROOT" rev-parse -q --verify HEAD >/dev/null 2>&1; then
      printf 'HEAD:%s\n' "$SPECS_SUBDIR"
    fi
  } | git -C "$REPO_ROOT" cat-file --batch-check='%(objectname) %(objecttype)' 2>/dev/null \
    | /usr/bin/env LC_ALL=C awk '$2 == "tree" { print $1 }' \
    | /usr/bin/env LC_ALL=C sort -u \
    | while IFS= read -r tree_oid; do
        [ -n "$tree_oid" ] || continue
        git -C "$REPO_ROOT" ls-tree --name-only "$tree_oid" 2>/dev/null || true
      done
}

# shellcheck disable=SC2016
HIGHEST="$(
  list_spec_entries | /usr/bin/env LC_ALL=C awk '
    /^[0-9]+-/ {
      sub(/-.*/, "")
      n = $0 + 0
      if (n > max) max = n
    }
    END { print max + 0 }
  '
)"
NEXT=$((HIGHEST + 1))
NNN="$(printf '%03d' "$NEXT")"

TARGET_DIR="$SPECS_DIR/$NNN-$SLUG"
TARGET_SPEC="$TARGET_DIR/spec.md"

if [ -e "$TARGET_DIR" ] || [ -L "$TARGET_DIR" ]; then
  echo "target already exists: $TARGET_DIR" >&2
  exit 1
fi

mkdir -p "$TARGET_DIR"
TODAY="$(date +%Y-%m-%d)"
sed \
  -e "s/<NNN>/$NNN/g" \
  -e "s/<slug>/$SLUG/g" \
  -e "s/YYYY-MM-DD/$TODAY/g" \
  "$TEMPLATE" > "$TARGET_SPEC"
echo "created: ${TARGET_SPEC#"$REPO_ROOT/"}"
