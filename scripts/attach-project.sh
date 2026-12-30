#!/usr/bin/env bash
# Attach an inert portable project to one immutable local Trellis release.
# Bash 3.2 compatible.

# Refuse non-Bash interpreters and Bash invoked as sh before Bash-only syntax.
if [ -z "${BASH_VERSION:-}" ] || shopt -oq posix; then
  printf '%s\n' 'trellis attach: requires Bash, not sh' >&2
  exit 2
fi

set -u

# Preloaded functions exist only in the shell that sourced them. A direct
# invocation must load its own dependencies and execute main, even when its
# parent exported the marker; verified in-memory bundles are not direct files.
if [ "${BASH_SOURCE[0]-}" = "$0" ]; then
  unset TRELLIS_LIBS_PRELOADED
fi

# Seal verdicts belong to this invocation, never the caller's environment.
_TRELLIS_RELEASE_STORE_VERIFY_MEMO=""

if [ "${TRELLIS_LIBS_PRELOADED:-}" != 1 ]; then
  SCRIPT_DIR="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
  # shellcheck source=lib/trellis-home.sh
  . "$SCRIPT_DIR/lib/trellis-home.sh"
  # shellcheck source=lib/release-store.sh
  . "$SCRIPT_DIR/lib/release-store.sh"
  # shellcheck source=lib/local-registry.sh
  . "$SCRIPT_DIR/lib/local-registry.sh"
  # shellcheck source=lib/surface-plan.sh
  . "$SCRIPT_DIR/lib/surface-plan.sh"
  # shellcheck source=lib/attachment.sh
  . "$SCRIPT_DIR/lib/attachment.sh"
  # shellcheck source=lib/attach-postjob.sh
  . "$SCRIPT_DIR/lib/attach-postjob.sh"
fi

ATTACH_EXCLUDE_BEGIN='# --- Trellis local attachment exclude block ---'
ATTACH_EXCLUDE_END='# --- end Trellis local attachment exclude block ---'

attach_err() {
  printf 'trellis attach: %s\n' "$*" >&2
}
attach_warn_multi_suite_test_cmd() {
  local root="$1" msg="" rc=0
  if ! declare -F hc_multi_suite_test_cmd >/dev/null 2>&1; then
    [ -f "$SCRIPT_DIR/lib/health-checks.sh" ] || return 0
    # shellcheck source=lib/health-checks.sh disable=SC1090,SC1091
    . "$SCRIPT_DIR/lib/health-checks.sh" || return 0
  fi
  msg="$(hc_multi_suite_test_cmd "$root" 2>/dev/null)" || rc=$?
  if [ "$rc" -ne 0 ] && [ -n "$msg" ]; then
    printf 'trellis attach: warning: %s\n' "$msg"
  fi
  return 0
}
attach_diagnostic_escape() (
  export LC_ALL=C && printf '%q' "${1-}"
)


attach_usage() {
  cat <<'EOF'
Usage:
  attach-project.sh attach --user [--adopt-identical] [--home PATH] [--release VERSION]
  attach-project.sh detach --user [--home PATH]
  attach-project.sh relink --user [--home PATH] [--release VERSION]
  attach-project.sh attach [--home PATH] [--fleet NAME] [--release VERSION] [--harness antigravity|claude|codex|opencode|pi]... PATH
  attach-project.sh attach --refresh-toolchain [--home PATH] PATH
  attach-project.sh attach --refresh-artifacts [--home PATH] PATH
  attach-project.sh detach [--home PATH] [--harness antigravity|claude|codex|opencode|pi]... [--all-worktrees] PATH
  attach-project.sh relink [--home PATH] [--fleet NAME] [--restore-absent] PATH
  attach-project.sh recover [--home PATH] PATH
  attach-project.sh recover [--home PATH] --discard-orphan-journal UUID SURVIVING_CHECKOUT_PATH
  attach-project.sh recover [--home PATH] --discard-superseded-journal UUID PATH
  attach-project.sh recover [--home PATH] --discard-orphan-owner WORKTREE_ID SURVIVING_CHECKOUT_PATH
Attach resolves an immutable installed release, creates only local native harness
leaves, and owns one exact block in the Git common directory's info/exclude.
Detach removes only exact owned leaves and restores common local state after
the final committed worktree owner leaves. relink --restore-absent first
recreates owned leaves that are absent, exactly as the owner record holds them,
and refuses when any owned path is present but different.
EOF
}

attach_usage_error() {
  attach_err "$*"
  attach_usage >&2
  return "$TRELLIS_EX_USAGE"
}

attach_sha_text() {
  _attachment_hash_text "$1"
}

attach_sha_file() {
  local path="$1"
  [ -f "$path" ] && [ ! -L "$path" ] || return "$TRELLIS_EX_STATE"
  _attachment_hash "$path"
}

attach_verify_owner_artifacts() {
  local status
  _attachment_verify_owner_artifacts_impl "$@"
  status=$?
  _attachment_map_public_status "$status"
}

# Run release_store_locate in the current shell so _TRELLIS_RELEASE_STORE_VERIFY_MEMO
# survives in this shell and its subshells instead of vanishing with $(...).
_ATTACH_LOCATED_RELEASE=""
attach_locate_release() {
  local home="$1" version="$2"
  _ATTACH_LOCATED_RELEASE=""
  TRELLIS_HOME="$home" release_store_locate "$version" >/dev/null || return "$?"
  _ATTACH_LOCATED_RELEASE="$(TRELLIS_HOME="$home" release_store_release_path "$version")" || return "$?"
}

attach_base64_file() {
  local path="$1"
  if [ -s "$path" ]; then
    base64 < "$path" | tr -d '\n'
  fi
}

attach_base64_text() {
  printf '%s' "$1" | base64 | tr -d '\n'
}

attach_decode_base64() {
  local value="$1"
  if [ -n "$value" ]; then
    printf '%s' "$value" | base64 -D 2>/dev/null || printf '%s' "$value" | base64 -d 2>/dev/null
  fi
}

attach_uuid() {
  local raw
  if command -v uuidgen >/dev/null 2>&1; then
    raw="$(uuidgen | tr '[:upper:]' '[:lower:]')" || return "$TRELLIS_EX_UNAVAILABLE"
  else
    raw="$(/usr/bin/env LC_ALL=C od -An -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n' | sed 's/^\(.\{8\}\)\(.\{4\}\)\(.\{4\}\)\(.\{4\}\)\(.\{12\}\)$/\1-\2-\3-\4-\5/')" || return "$TRELLIS_EX_UNAVAILABLE"
  fi
  printf '%s\n' "$raw"
}

attach_canonical_root() {
  local root="${1:-}" top
  root="$(local_registry_real_directory 'project root' "$root")" || return "$?"
  top="$(git -C "$root" rev-parse --show-toplevel 2>/dev/null)" || {
    attach_err "project root is not a Git worktree: $root"
    return "$TRELLIS_EX_STATE"
  }
  top="$(local_registry_real_directory 'Git worktree top level' "$top")" || return "$?"
  [ "$root" = "$top" ] || {
    attach_err "project root must equal the Git worktree top level: $root"
    return "$TRELLIS_EX_STATE"
  }
  printf '%s\n' "$root"
}

attach_relink_runtime_anchor_plan() {
  local root="$1" expected="$2" runtime root_identity trellis_identity expected_old=""
  runtime="$root/.trellis/runtime"
  root_identity="$(release_store_directory_identity "$root")" || {
    attach_err 'project root changed before runtime anchor repair'
    return "$TRELLIS_EX_CONFLICT"
  }
  trellis_identity="$(release_store_directory_identity "$root/.trellis")" || {
    attach_err 'attachment runtime parent changed before runtime anchor repair'
    return "$TRELLIS_EX_CONFLICT"
  }
  if [ -L "$runtime" ]; then
    expected_old="$(readlink "$runtime")" || return "$TRELLIS_EX_STATE"
    if [ "$expected_old" != "$expected" ]; then
      attach_err "runtime anchor points to a different immutable release"
      return "$TRELLIS_EX_STATE"
    fi
  elif [ -e "$runtime" ]; then
    attach_err "owned attachment artifacts are modified"
    return "$TRELLIS_EX_CONFLICT"
  fi
  jq -cn --arg root_identity "$root_identity" --arg trellis_identity "$trellis_identity" \
    --arg expected_old "$expected_old" \
    '{root_identity:$root_identity,trellis_identity:$trellis_identity,expected_old:$expected_old}'
}

# Exact owner artifacts, or exact but for an absent runtime anchor: a refused
# attach withdraws the anchor, and relink or a retried attach publishes it.
attach_verify_owner_artifacts_except_absent_anchor() {
  local home="$1" owner="$2" root="$3" status record artifact render
  attach_verify_owner_artifacts "$home" "$owner"
  status=$?
  [ "$status" -ne 0 ] || return 0
  [ "$status" -eq "$TRELLIS_EX_CONFLICT" ] || return "$status"
  [ ! -e "$root/.trellis/runtime" ] && [ ! -L "$root/.trellis/runtime" ] || return "$TRELLIS_EX_CONFLICT"
  record="$(jq -c . "$owner")" || return "$TRELLIS_EX_STATE"
  _attachment_render_pairings_valid "$record" || return "$TRELLIS_EX_CONFLICT"
  while IFS= read -r artifact; do
    [ -n "$artifact" ] || continue
    _attachment_parent_safe "$root" "$(printf '%s\n' "$artifact" | jq -r '.path')" || return "$TRELLIS_EX_CONFLICT"
    _attachment_artifact_exact "$root" "$artifact" || return "$TRELLIS_EX_CONFLICT"
  done < <(printf '%s\n' "$record" | jq -c '
    . as $owner
    | (($owner.renders // []) | map(.path)) as $render_paths
    | $owner.artifacts[] as $artifact
    | select($artifact.path != ".trellis/runtime")
    | select(($render_paths | index($artifact.path)) == null)
    | $artifact
  ')
  while IFS= read -r render; do
    _attachment_render_owned_keys_exact "$root" "$render" || return "$TRELLIS_EX_CONFLICT"
  done < <(printf '%s\n' "$record" | jq -c '(.renders // [])[]')
}

# relink --restore-absent (1.5.1): owned surfaces deleted from a worktree
# (detach then refuses owned-symlink drift, relink a missing runtime parent)
# are recreated exactly from the owner record, under the held checkout lock,
# before the ordinary relink verifies everything and repairs the runtime
# anchor. Fail closed: every owned path must be exact or absent, every existing
# ancestor a real directory, and an absent render is restored only from its
# recorded after-image when attach created that file (never over a project
# file that existed before attach). Only absent paths are created, so a rerun
# after an interruption continues where it stopped.
_attach_restore_ancestors_ok() {
  local root="$1" relative="$2" parent current part
  local -a parts=()
  parent="$(dirname "$relative")"
  [ "$parent" != . ] || return 0
  current="$root"
  IFS=/ read -r -a parts <<< "$parent"
  for part in "${parts[@]}"; do
    current="$current/$part"
    [ -e "$current" ] || [ -L "$current" ] || return 0
    [ -d "$current" ] && [ ! -L "$current" ] || return 1
  done
}

_attach_restore_ancestors_create() {
  local root="$1" relative="$2" parent current part
  local -a parts=()
  parent="$(dirname "$relative")"
  [ "$parent" != . ] || return 0
  current="$root"
  IFS=/ read -r -a parts <<< "$parent"
  for part in "${parts[@]}"; do
    current="$current/$part"
    if [ -e "$current" ] || [ -L "$current" ]; then
      [ -d "$current" ] && [ ! -L "$current" ] || return "$TRELLIS_EX_CONFLICT"
    else
      mkdir -- "$current" || return "$TRELLIS_EX_CONFLICT"
    fi
  done
}

attach_relink_restore_absent() {
  local root="$1" owner="$2" record artifact path kind render b64 sha mode tmp restored=0
  record="$(jq -c . "$owner")" || return "$TRELLIS_EX_STATE"
  _attachment_render_pairings_valid "$record" || return "$TRELLIS_EX_CONFLICT"
  # Preflight every owned path before creating anything.
  while IFS= read -r artifact; do
    path="$(printf '%s\n' "$artifact" | jq -r '.path')" || return "$TRELLIS_EX_STATE"
    kind="$(printf '%s\n' "$artifact" | jq -r '.kind')" || return "$TRELLIS_EX_STATE"
    _attach_restore_ancestors_ok "$root" "$path" || {
      attach_err "restore-absent refused: an ancestor of $path is not a real directory"
      return "$TRELLIS_EX_CONFLICT"
    }
    if [ -e "$root/$path" ] || [ -L "$root/$path" ]; then
      [ "$path" = .trellis/runtime ] || _attachment_artifact_exact "$root" "$artifact" || {
        attach_err "restore-absent refused: $path is present and differs from the owner record"
        return "$TRELLIS_EX_CONFLICT"
      }
      continue
    fi
    case "$kind" in
      symlink|parent|directory) ;;
      file)
        render="$(printf '%s\n' "$record" | jq -c --arg path "$path" '[(.renders // [])[] | select(.path == $path)][0] // null')" ||
          return "$TRELLIS_EX_STATE"
        printf '%s\n' "$render" | jq -e --argjson artifact "$artifact" '
          . != null and .before_exists == false and .after_sha256 == $artifact.sha256
          and (.after_base64 | type == "string")' >/dev/null 2>&1 || {
          attach_err "restore-absent refused: $path has no attach-created after-image to restore"
          return "$TRELLIS_EX_CONFLICT"
        }
        ;;
      *)
        attach_err "restore-absent refused: unknown owned artifact kind for $path"
        return "$TRELLIS_EX_STATE"
        ;;
    esac
  done < <(printf '%s\n' "$record" | jq -c '.artifacts[]')
  while IFS= read -r artifact; do
    path="$(printf '%s\n' "$artifact" | jq -r '.path')" || return "$TRELLIS_EX_STATE"
    kind="$(printf '%s\n' "$artifact" | jq -r '.kind')" || return "$TRELLIS_EX_STATE"
    _attach_restore_ancestors_create "$root" "$path" || return "$?"
    # The runtime anchor is relink's own repair, pinned to the release.
    [ "$path" != .trellis/runtime ] || continue
    [ ! -e "$root/$path" ] && [ ! -L "$root/$path" ] || continue
    case "$kind" in
      parent|directory) mkdir -- "$root/$path" || return "$TRELLIS_EX_CONFLICT" ;;
      symlink)
        ln -s -- "$(printf '%s\n' "$artifact" | jq -r '.target')" "$root/$path" || return "$TRELLIS_EX_CONFLICT"
        ;;
      file)
        b64="$(printf '%s\n' "$record" | jq -r --arg path "$path" '[.renders[] | select(.path == $path)][0].after_base64')" ||
          return "$TRELLIS_EX_STATE"
        sha="$(printf '%s\n' "$artifact" | jq -r '.sha256')" || return "$TRELLIS_EX_STATE"
        mode="$(printf '%s\n' "$artifact" | jq -r '.mode // "0600"')" || return "$TRELLIS_EX_STATE"
        tmp="$(mktemp "$(dirname "$root/$path")/.trellis-restore.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
        if ! attach_decode_base64 "$b64" > "$tmp" || [ "$(_attachment_hash "$tmp")" != "$sha" ] ||
           ! chmod "${mode#0}" "$tmp" || [ -e "$root/$path" ] || [ -L "$root/$path" ] ||
           ! mv -n -- "$tmp" "$root/$path"; then
          rm -f -- "$tmp"
          attach_err "restore-absent refused: could not restore $path from its recorded bytes"
          return "$TRELLIS_EX_CONFLICT"
        fi
        ;;
    esac
    _attachment_artifact_exact "$root" "$artifact" || {
      attach_err "restore-absent refused: restored $path does not match the owner record"
      return "$TRELLIS_EX_CONFLICT"
    }
    restored=$((restored + 1))
  done < <(printf '%s\n' "$record" | jq -c '.artifacts[]')
  printf 'restored %s absent owned leaves: %s\n' "$restored" "$root"
}

attach_relink_identity_matches_locked() {
  local root="$1" locked_identity="$2" current
  current="$(local_registry_identity_for_root "$root")" || return "$TRELLIS_EX_CONFLICT"
  [ "$current" = "$locked_identity" ] || {
    attach_err 'Git worktree identity changed while holding the checkout lock'
    return "$TRELLIS_EX_CONFLICT"
  }
}

attach_relink_directory_identity() {
  release_store_directory_identity "$1" || return "$TRELLIS_EX_CONFLICT"
}
attach_locked_checkout_namespace_matches() {
  local root="$1" locked_identity="$2" locked_root_dev_ino="$3" locked_common_dev_ino="$4"
  local current common="" current_root_dev_ino current_common_dev_ino line
  [ "$#" -eq 4 ] || return "$TRELLIS_EX_STATE"
  current="$(local_registry_identity_for_root "$root")" || {
    attach_err 'Git worktree identity changed while holding the checkout lock'
    return "$TRELLIS_EX_CONFLICT"
  }
  [ "$current" = "$locked_identity" ] || {
    attach_err 'Git worktree identity changed while holding the checkout lock'
    return "$TRELLIS_EX_CONFLICT"
  }
  while IFS= read -r line; do
    case "$line" in
      '  "git_common_dir": "'*'",')
        common="${line#'  "git_common_dir": "'}"
        common="${common%'",'}"
        case "$common" in *'"'*|*\\*) common="" ;; esac
        break
        ;;
    esac
  done <<EOF
$current
EOF
  if [ -z "$common" ]; then
    common="$(printf '%s\n' "$current" | jq -r '.git_common_dir')" || return "$TRELLIS_EX_STATE"
  fi
  current_root_dev_ino="$(attach_relink_directory_identity "$root")" || {
    attach_err 'Git worktree filesystem identity changed while holding the checkout lock'
    return "$TRELLIS_EX_CONFLICT"
  }
  current_common_dev_ino="$(attach_relink_directory_identity "$common")" || {
    attach_err 'Git common directory filesystem identity changed while holding the checkout lock'
    return "$TRELLIS_EX_CONFLICT"
  }
  [ "$current_root_dev_ino" = "$locked_root_dev_ino" ] &&
    [ "$current_common_dev_ino" = "$locked_common_dev_ino" ] || {
      attach_err 'Git worktree filesystem identity changed while holding the checkout lock'
      return "$TRELLIS_EX_CONFLICT"
    }
  printf '%s\n' "$current"
}
attach_expected_sha256_valid() {
  local value="${1:-}"
  [ "$#" -eq 1 ] || return 1
  [ "${#value}" -eq 64 ] || return 1
  case "$value" in
    ''|*[!0123456789abcdef]*) return 1 ;;
  esac
  return 0
}

attach_expected_directory_identity_valid() {
  local value="${1:-}" device inode
  [ "$#" -eq 1 ] || return 1
  case "$value" in
    *:*) ;;
    *) return 1 ;;
  esac
  device="${value%%:*}"
  inode="${value#*:}"
  [ -n "$device" ] && [ -n "$inode" ] || return 1
  case "$device:$inode" in
    *:*:*) return 1 ;;
  esac
  case "$device" in *[!0-9]*) return 1 ;; esac
  case "$inode" in *[!0-9]*) return 1 ;; esac
  return 0
}

# Read a state file through a no-follow descriptor rooted at its canonical
# parent.  An expected parent identity is optional for journals; owner repair
# tokens pin it so a same-name parent replacement cannot redirect a repair.
attach_repair_state_file_matches() {
  local path="$1" expected_sha256="$2" expected_parent_dev_ino="${3:-}"
  [ "$#" -eq 2 ] || [ "$#" -eq 3 ] || return "$TRELLIS_EX_STATE"
  attach_expected_sha256_valid "$expected_sha256" || return "$TRELLIS_EX_STATE"
  if [ -n "$expected_parent_dev_ino" ]; then
    attach_expected_directory_identity_valid "$expected_parent_dev_ino" || return "$TRELLIS_EX_STATE"
  fi
  [ -x /usr/bin/python3 ] || return "$TRELLIS_EX_UNAVAILABLE"
  /usr/bin/python3 -I - "$path" "$expected_sha256" "$expected_parent_dev_ino" <<'PY'
import hashlib
import os
import stat
import sys

path, expected_sha256, expected_parent_identity = sys.argv[1:4]


def fail(code):
    raise SystemExit(code)


def parse_identity(value):
    if not value:
        return None
    parts = value.split(":", 1)
    if len(parts) != 2 or not all(part.isdigit() for part in parts):
        fail(17)
    return (int(parts[0]), int(parts[1]))


def open_absolute_directory(path):
    if not path.startswith("/") or path == "/":
        fail(17)
    components = path.split("/")[1:]
    if not components or any(not item or item in (".", "..") for item in components):
        fail(17)
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    try:
        descriptor = os.open("/", flags)
    except OSError:
        fail(17)
    try:
        for component in components:
            child = os.open(component, flags, dir_fd=descriptor)
            os.close(descriptor)
            descriptor = child
        return descriptor
    except OSError:
        os.close(descriptor)
        fail(17)


def same_identity(left, right):
    return left.st_dev == right.st_dev and left.st_ino == right.st_ino


if len(expected_sha256) != 64 or any(character not in "0123456789abcdef" for character in expected_sha256):
    fail(17)
if not getattr(os, "O_DIRECTORY", 0) or not getattr(os, "O_NOFOLLOW", 0):
    fail(18)
parent = os.path.dirname(path)
base = os.path.basename(path)
if not parent or not base or base in (".", ".."):
    fail(17)
expected_parent = parse_identity(expected_parent_identity)
parent_fd = open_absolute_directory(parent)
try:
    parent_before = os.fstat(parent_fd)
    if not stat.S_ISDIR(parent_before.st_mode):
        fail(17)
    if expected_parent is not None and (parent_before.st_dev, parent_before.st_ino) != expected_parent:
        fail(17)
    try:
        path_before = os.stat(base, dir_fd=parent_fd, follow_symlinks=False)
        if not stat.S_ISREG(path_before.st_mode):
            fail(17)
        file_fd = os.open(base, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=parent_fd)
    except OSError:
        fail(17)
    try:
        file_state = os.fstat(file_fd)
        if not stat.S_ISREG(file_state.st_mode) or not same_identity(path_before, file_state):
            fail(17)
        digest = hashlib.sha256()
        while True:
            chunk = os.read(file_fd, 131072)
            if not chunk:
                break
            digest.update(chunk)
        if digest.hexdigest() != expected_sha256:
            fail(17)
        path_after = os.stat(base, dir_fd=parent_fd, follow_symlinks=False)
        if not same_identity(path_after, file_state):
            fail(17)
        if not same_identity(os.fstat(parent_fd), parent_before):
            fail(17)
    finally:
        os.close(file_fd)
finally:
    os.close(parent_fd)
PY
  case "$?" in
    0) return 0 ;;
    17) return "$TRELLIS_EX_CONFLICT" ;;
    *) return "$TRELLIS_EX_UNAVAILABLE" ;;
  esac
}

# The state --expected-journal-sha256 binds. A v1 journal is rewritten at every
# artifact transition, so its bytes are its state. Journal v2 appends
# transitions to its progress log and leaves the journal alone, so its digest
# is sha256 of "trellis-attachment-journal-v2\n<journal sha256>\n<log sha256,
# or none>\n".
attach_journal_v2_digest() {
  local journal="$1" journal_sha="$2" log log_sha=none digest
  log="$(_attachment_progress_path "${journal%/state/attachment-journals/*}" "$(jq -r '.attachment_id' "$journal")")" ||
    return "$TRELLIS_EX_STATE"
  if [ -e "$log" ] || [ -L "$log" ]; then
    log_sha="$(attach_sha_file "$log")" || return "$?"
  fi
  digest="$(printf 'trellis-attachment-journal-v2\n%s\n%s\n' "$journal_sha" "$log_sha" | shasum -a 256)" ||
    return "$TRELLIS_EX_STATE"
  printf '%s\n' "${digest%% *}"
}

attach_expected_journal_state_matches() {
  local journal="$1" expected_sha256="${2:-}" supplied=false rc journal_sha
  if [ -n "$expected_sha256" ] && [ "$(jq -r '.journal_version // 1' "$journal" 2>/dev/null)" = 2 ]; then
    journal_sha="$(attach_sha_file "$journal")" || {
      attach_err 'attachment journal is unavailable or unsafe'
      return "$TRELLIS_EX_CONFLICT"
    }
    [ "$(attach_journal_v2_digest "$journal" "$journal_sha")" = "$expected_sha256" ] || {
      attach_err 'expected attachment journal changed while waiting for delegated recovery'
      return "$TRELLIS_EX_CONFLICT"
    }
    # The pinned read below then holds the journal to the bytes just digested.
    expected_sha256="$journal_sha"
  fi
  if [ -z "$expected_sha256" ]; then
    expected_sha256="$(attach_sha_file "$journal")" || {
      attach_err 'attachment journal is unavailable or unsafe'
      return "$TRELLIS_EX_CONFLICT"
    }
  else
    supplied=true
  fi
  attach_repair_state_file_matches "$journal" "$expected_sha256"
  rc=$?
  if [ "$rc" -eq "$TRELLIS_EX_CONFLICT" ]; then
    if [ "$supplied" = true ]; then
      attach_err 'expected attachment journal changed while waiting for delegated recovery'
    else
      attach_err 'attachment journal is unavailable or unsafe'
    fi
  fi
  return "$rc"
}

attach_expected_owner_state_matches() {
  local owner="$1" expected_sha256="${2:-}" expected_parent_dev_ino="${3:-}"
  local supplied=false parent rc
  if [ -z "$expected_sha256" ] && [ -z "$expected_parent_dev_ino" ]; then
    parent="$(dirname "$owner")" || return "$TRELLIS_EX_STATE"
    expected_sha256="$(attach_sha_file "$owner")" || {
      attach_err 'attachment owner is unavailable or unsafe'
      return "$TRELLIS_EX_CONFLICT"
    }
    expected_parent_dev_ino="$(attach_relink_directory_identity "$parent")" || {
      attach_err 'attachment ownership parent is unavailable or unsafe'
      return "$TRELLIS_EX_CONFLICT"
    }
  else
    supplied=true
    [ -n "$expected_sha256" ] && [ -n "$expected_parent_dev_ino" ] || return "$TRELLIS_EX_STATE"
  fi
  attach_repair_state_file_matches "$owner" "$expected_sha256" "$expected_parent_dev_ino"
  rc=$?
  if [ "$rc" -eq "$TRELLIS_EX_CONFLICT" ]; then
    if [ "$supplied" = true ]; then
      attach_err 'expected attachment owner changed while waiting for delegated repair'
    else
      attach_err 'attachment owner is unavailable or unsafe'
    fi
  fi
  return "$rc"
}



attach_relink_set_hooks_path_pinned() {
  local root="$1" locked_identity="$2" root_dev_ino="$3" common_dev_ino="$4" managed="$5"
  attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$root_dev_ino" "$common_dev_ino" >/dev/null || return "$?"
  [ -x /usr/bin/python3 ] || return "$TRELLIS_EX_UNAVAILABLE"
  /usr/bin/python3 -I - "$root" "$locked_identity" "$root_dev_ino" "$common_dev_ino" "$managed" <<'PY'
import hashlib
import json
import os
import stat
import subprocess
import sys

root, identity, root_identity, common_identity, managed = sys.argv[1:6]


def fail(code):
    raise SystemExit(code)


def parse_identity(value):
    if not isinstance(value, str):
        fail(17)
    parts = value.split(":", 1)
    if len(parts) != 2 or not all(part.isdigit() for part in parts):
        fail(17)
    return (int(parts[0]), int(parts[1]))


def identity_of(value):
    return (value.st_dev, value.st_ino)


def checked_fd(descriptor, expected):
    value = os.fstat(descriptor)
    if not stat.S_ISDIR(value.st_mode) or identity_of(value) != expected:
        fail(17)


def checked_open_directory(path, expected):
    try:
        descriptor = os.open(path, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    except OSError:
        fail(17)
    try:
        checked_fd(descriptor, expected)
        return descriptor
    except BaseException:
        os.close(descriptor)
        raise


try:
    expected = json.loads(identity)
    common = expected["git_common_dir"]
    checkout = expected["checkout_id"]
    expected_root = expected["root"]
except (KeyError, TypeError, ValueError):
    fail(17)

if not isinstance(common, str) or not isinstance(checkout, str) or not isinstance(expected_root, str):
    fail(17)
if expected_root != root or hashlib.sha256(common.encode("utf-8")).hexdigest() != checkout:
    fail(17)
if not isinstance(managed, str) or not managed.startswith("/") or any(ord(char) < 32 or ord(char) == 127 for char in managed):
    fail(17)

expected_root_identity = parse_identity(root_identity)
expected_common_identity = parse_identity(common_identity)
if not getattr(os, "O_DIRECTORY", 0) or not getattr(os, "O_NOFOLLOW", 0):
    fail(18)

root_fd = None
common_fd = None
try:
    root_fd = checked_open_directory(root, expected_root_identity)
    common_fd = checked_open_directory(common, expected_common_identity)

    if os.path.realpath(root) != expected_root or os.path.realpath(common) != common:
        fail(17)
    config = os.stat("config", dir_fd=common_fd, follow_symlinks=False)
    if not stat.S_ISREG(config.st_mode):
        fail(17)

    def revalidate_namespace():
        # Verify the retained descriptors and current names immediately before
        # Git creates its config lock and publishes core.hooksPath.
        checked_fd(root_fd, expected_root_identity)
        checked_fd(common_fd, expected_common_identity)
        fresh_root = checked_open_directory(root, expected_root_identity)
        fresh_common = checked_open_directory(common, expected_common_identity)
        try:
            if os.path.realpath(root) != expected_root or os.path.realpath(common) != common:
                fail(17)
        finally:
            os.close(fresh_common)
            os.close(fresh_root)

    revalidate_namespace()
    os.fchdir(common_fd)
    clean_env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "HOME": "/dev/null",
        "TMPDIR": "/tmp",
        "TMP": "/tmp",
        "TEMP": "/tmp",
        "LC_ALL": "C",
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_TERMINAL_PROMPT": "0",
    }
    write = subprocess.run(
        ["/usr/bin/git", "config", "--file", "config", "core.hooksPath", managed],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        env=clean_env,
        close_fds=True,
    )
    if write.returncode != 0:
        fail(18)
    verify = subprocess.run(
        ["/usr/bin/git", "config", "--file", "config", "--get-all", "core.hooksPath"],
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        env=clean_env,
        close_fds=True,
    )
    if verify.returncode != 0 or verify.stdout != (managed + "\n").encode("utf-8"):
        fail(17)
    revalidate_namespace()
except SystemExit:
    raise
except OSError:
    fail(18)
finally:
    if common_fd is not None:
        os.close(common_fd)
    if root_fd is not None:
        os.close(root_fd)
PY
  case "$?" in
    0) ;;
    17)
      attach_err 'Git worktree identity changed before managed hook publication'
      return "$TRELLIS_EX_CONFLICT"
      ;;
    *) return "$TRELLIS_EX_UNAVAILABLE" ;;
  esac
}


attach_exclude_block() {
  local surfaces="$1"
  printf '%s\n' "$ATTACH_EXCLUDE_BEGIN"
  printf '%s\n' "$surfaces" | jq -r '
    ["/.trellis/runtime"]
    + [.artifacts[].destination | "/" + .]
    + .state_excludes
    | unique
    | sort
    | .[]
  ' || return "$TRELLIS_EX_STATE"
  printf '%s\n' "$ATTACH_EXCLUDE_END"
}

attach_exclude_parse() {
  local file="$1" block_file="$2" rc
  [ "$#" -eq 2 ] || return "$TRELLIS_EX_STATE"
  [ -f "$block_file" ] && [ ! -L "$block_file" ] || return "$TRELLIS_EX_STATE"
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    printf 'none\n'
    return 0
  fi
  [ -f "$file" ] && [ ! -L "$file" ] || return "$TRELLIS_EX_CONFLICT"
  command -v python3 >/dev/null 2>&1 || return "$TRELLIS_EX_UNAVAILABLE"
  python3 -I - "$file" "$block_file" <<'PY'
import sys

source_path, block_path = sys.argv[1:3]
begin = b"# --- Trellis local attachment exclude block ---"
end = b"# --- end Trellis local attachment exclude block ---"


def fail(code):
    raise SystemExit(code)


def lines_with_offsets(data):
    start = 0
    while start < len(data):
        newline = data.find(b"\n", start)
        if newline < 0:
            yield data[start:], start, len(data), False
            return
        yield data[start:newline + 1], start, newline + 1, True
        start = newline + 1


try:
    with open(source_path, "rb") as source_file:
        source = source_file.read()
    with open(block_path, "rb") as block_file:
        expected = block_file.read()
except OSError:
    fail(18)

if not expected.startswith(begin + b"\n") or not expected.endswith(end + b"\n"):
    fail(17)
def exact_marker_counts(data):
    counts = [0, 0]
    for line, _offset, _next_offset, terminated in lines_with_offsets(data):
        body = line[:-1] if terminated else line
        if body == begin:
            counts[0] += 1
        elif body == end:
            counts[1] += 1
    return counts

if exact_marker_counts(expected) != [1, 1]:
    fail(17)
marker_counts = [0, 0]

inside = False
matches = 0
block_lines = []
for line, _offset, _next_offset, terminated in lines_with_offsets(source):
    body = line[:-1] if terminated else line
    if not inside:
        if body == begin:
            marker_counts[0] += 1
            if not terminated or matches:
                fail(17)
            inside = True
            block_lines = [line]
        elif body == end:
            marker_counts[1] += 1
            fail(17)
    else:
        if body == begin:
            marker_counts[0] += 1
            fail(17)
        block_lines.append(line)
        if body == end:
            marker_counts[1] += 1
            if not terminated or b"".join(block_lines) != expected:
                fail(17)
            matches += 1
            inside = False
            block_lines = []

if marker_counts == [0, 0]:
    print("none")
    raise SystemExit(0)
if marker_counts != [1, 1] or inside or matches != 1:
    fail(17)
print("one")
PY
  rc=$?
  case "$rc" in
    0) return 0 ;;
    17) return "$TRELLIS_EX_CONFLICT" ;;
    18) return "$TRELLIS_EX_UNAVAILABLE" ;;
    *) return "$TRELLIS_EX_STATE" ;;
  esac
}

attach_exclude_verify_state() (
  local exclude_json="$1" expected_path block_file block_hash block64 block_state rc path_display actual_hash
  { IFS= read -r -d '' expected_path && IFS= read -r -d '' block_hash && IFS= read -r -d '' block64; } < <(
    printf '%s\n' "$exclude_json" | jq -j '.path, "\u0000", .managed_block_sha256, "\u0000", .managed_block_base64, "\u0000"'
  ) || return "$TRELLIS_EX_STATE"
  block_file="$(mktemp "${TMPDIR:-/tmp}/trellis.exclude.block.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  trap 'rm -f "$block_file"' EXIT
  attach_decode_base64 "$block64" > "$block_file" || return "$TRELLIS_EX_STATE"
  [ "$(attach_sha_file "$block_file")" = "$block_hash" ] || return "$TRELLIS_EX_STATE"
  block_state="$(attach_exclude_parse "$expected_path" "$block_file")"
  rc=$?
  path_display="$(attach_diagnostic_escape "$expected_path")" || path_display="$expected_path"
  if [ "$rc" -ne 0 ]; then
    if [ "$rc" -eq "$TRELLIS_EX_CONFLICT" ]; then
      attach_err "managed exclude block is tampered or duplicated for $path_display; expected block sha256 $block_hash"
    fi
    return "$rc"
  fi
  if [ "$block_state" != one ]; then
    actual_hash="$(attach_sha_file "$expected_path" 2>/dev/null)" || actual_hash="unavailable"
    attach_err "managed exclude block state mismatch for $path_display: state ${block_state:-unknown} (expected one); expected block sha256 $block_hash; current file sha256 $actual_hash"
    return "$TRELLIS_EX_CONFLICT"
  fi
)


attach_exclude_remove_block() {
  local source="$1" output="$2" block_file="$3" before="$4" before_exists="$5" rc
  [ "$#" -eq 5 ] || return "$TRELLIS_EX_STATE"
  [ -f "$source" ] && [ ! -L "$source" ] || return "$TRELLIS_EX_CONFLICT"
  [ -f "$block_file" ] && [ ! -L "$block_file" ] || return "$TRELLIS_EX_STATE"
  [ -f "$before" ] && [ ! -L "$before" ] || return "$TRELLIS_EX_STATE"
  case "$before_exists" in true|false) ;; *) return "$TRELLIS_EX_STATE" ;; esac
  command -v python3 >/dev/null 2>&1 || return "$TRELLIS_EX_UNAVAILABLE"
  python3 -I - "$source" "$output" "$block_file" "$before" "$before_exists" <<'PY'
import sys

source_path, output_path, block_path, before_path, before_exists = sys.argv[1:6]
begin = b"# --- Trellis local attachment exclude block ---"
end = b"# --- end Trellis local attachment exclude block ---"


def fail(code):
    raise SystemExit(code)


def lines_with_offsets(data):
    start = 0
    while start < len(data):
        newline = data.find(b"\n", start)
        if newline < 0:
            yield data[start:], start, len(data), False
            return
        yield data[start:newline + 1], start, newline + 1, True
        start = newline + 1


try:
    with open(source_path, "rb") as source_file:
        source = source_file.read()
    with open(block_path, "rb") as block_file:
        expected = block_file.read()
    with open(before_path, "rb") as before_file:
        before = before_file.read()
except OSError:
    fail(18)

if not expected.startswith(begin + b"\n") or not expected.endswith(end + b"\n"):
    fail(17)
def exact_marker_counts(data):
    counts = [0, 0]
    for line, _offset, _next_offset, terminated in lines_with_offsets(data):
        body = line[:-1] if terminated else line
        if body == begin:
            counts[0] += 1
        elif body == end:
            counts[1] += 1
    return counts

if exact_marker_counts(expected) != [1, 1]:
    fail(17)
marker_counts = [0, 0]


inside = False
block_start = None
block_lines = []
matches = []
for line, offset, next_offset, terminated in lines_with_offsets(source):
    body = line[:-1] if terminated else line
    if not inside:
        if body == begin:
            marker_counts[0] += 1
            if not terminated or matches:
                fail(17)
            inside = True
            block_start = offset
            block_lines = [line]
        elif body == end:
            marker_counts[1] += 1
            fail(17)
    else:
        if body == begin:
            marker_counts[0] += 1
            fail(17)
        block_lines.append(line)
        if body == end:
            marker_counts[1] += 1
            if not terminated or b"".join(block_lines) != expected:
                fail(17)
            matches.append((block_start, next_offset))
            inside = False
            block_lines = []

if marker_counts != [1, 1] or inside or len(matches) != 1:
    fail(17)

block_start, block_end = matches[0]
prefix = source[:block_start]
suffix = source[block_end:]
if before_exists == "true" and before and not before.endswith(b"\n") and prefix == before + b"\n" and not suffix:
    prefix = before

try:
    with open(output_path, "wb") as output_file:
        output_file.write(prefix + suffix)
except OSError:
    fail(18)
PY
  rc=$?
  case "$rc" in
    0) ;;
    17) return "$TRELLIS_EX_CONFLICT" ;;
    18) return "$TRELLIS_EX_UNAVAILABLE" ;;
    *) return "$TRELLIS_EX_STATE" ;;
  esac
}


# An owner record whose worktree Git no longer lists blocks every later attach
# of the checkout. Name each one, sorted by record path, with the manual remedy;
# the record is never deleted or skipped here. Undetermined records fall
# through to the full verification below, unchanged.
attach_orphan_owner_records() {
  local home="$1" common="$2" checkout="$3" owner_dir owner owners verdict records=0 orphans=0 day
  owner_dir="$home/state/attachments/$checkout"
  [ -d "$owner_dir" ] && [ ! -L "$owner_dir" ] || return 0
  day="$(date +%Y%m%d)" || return "$TRELLIS_EX_UNAVAILABLE"
  # A directory that cannot be listed must not read as one with no records.
  owners="$(find "$owner_dir" -maxdepth 1 -type f -name '*.json' -print 2>/dev/null)" || {
    _attachment_refuse attach owner-record-invalid "$owner_dir"
    return "$TRELLIS_EX_STATE"
  }
  while IFS= read -r owner; do
    [ -n "$owner" ] || continue
    records=$((records + 1))
    verdict="$(attachment_owner_orphan_reason "$owner")" || return "$TRELLIS_EX_STATE"
    case "$verdict" in
      missing|not-a-worktree)
        orphans=$((orphans + 1))
        _attachment_refuse attach orphan-owner-record "$owner (worktree_root $(jq -r '.worktree_root' "$owner") $verdict); move it to $home/backups/stale-owner-records-$day/"
        ;;
    esac
  done < <(printf '%s\n' "$owners" | LC_ALL=C sort)
  [ "$orphans" -gt 0 ] || return 0
  # Sole only while the managed block is still there: without it, moving the
  # record aside is the whole remedy.
  if [ "$records" -eq 1 ] && [ -f "$common/info/exclude" ] &&
    grep -Fxq -- "$ATTACH_EXCLUDE_BEGIN" "$common/info/exclude"; then
    _attachment_refuse attach orphan-owner-sole "managed exclude block in $common/info/exclude has no other owner; see docs/UPGRADING.md \"Ownerless exclude block\""
  fi
  return "$TRELLIS_EX_CONFLICT"
}

attach_shared_exclude_state() {
  local home="$1" checkout="$2" common="$3" block_file="$4" before="$5" after="$6"
  # $8, from a caller in this process only (an argument, never the
  # environment): OWNER<TAB>SHA256 of one owner whose schema the caller's
  # complete verification just judged. Only those exact bytes skip the repeat.
  local schema_proven="${8:-}"
  local owner_dir="$home/state/attachments/$checkout" owner exclude block_hash recorded_hash found=false rc root owner_record
  [ -d "$owner_dir" ] && [ ! -L "$owner_dir" ] || {
    attach_err "shared exclude ownership is unavailable or unsafe: $(attach_diagnostic_escape "$owner_dir") (checkout $checkout)"
    return "$TRELLIS_EX_CONFLICT"
  }
  block_hash="$(attach_sha_file "$block_file")" || return "$?"
  while IFS= read -r owner; do
    [ -n "$owner" ] || continue
    [ -f "$owner" ] && [ ! -L "$owner" ] || {
      attach_err "shared exclude owner record is unavailable or unsafe: $(attach_diagnostic_escape "$owner")"
      return "$TRELLIS_EX_CONFLICT"
    }
    # Shared bytes need committed exclude ownership, not unrelated native
    # leaves. Donors and the target are verified separately before reuse.
    # A proof naming these exact bytes skips only the repeated schema
    # evaluation; the record's current file type and 0600 mode are always
    # checked, as _attachment_owner_json_valid checks them.
    rc=0
    if [ -n "$schema_proven" ] &&
       [ "$owner"$'\t'"$(_attachment_hash "$owner" 2>/dev/null)" = "$schema_proven" ]; then
      if ! _attachment_json_file "$owner"; then
        rc=2
      elif [ "$(_attachment_mode "$owner")" != 600 ]; then
        rc=3
      fi
    else
      _attachment_owner_json_valid "$owner" || rc=$?
    fi
    if [ "$rc" -ne 0 ]; then
      attach_err "shared exclude owner record is invalid: $(attach_diagnostic_escape "$owner"); remedy: restore committed group ownership before adoption/attach"
      _attachment_map_public_status "$rc"
      return "$?"
    fi
    [ "$owner" = "$owner_dir/$(jq -r '.worktree_id' "$owner").json" ] &&
      [ "$(jq -r '.checkout_id' "$owner")" = "$checkout" ] || {
        attach_err "shared exclude owner binding mismatch for owner $(attach_diagnostic_escape "$owner"): expected checkout $checkout and canonical worktree record path"
        return "$TRELLIS_EX_CONFLICT"
      }
    # Native drift is unrelated, but shared hook authority must verify before
    # publication. Adoption validates hooks separately before repairing them.
    if [ "${7:-}" != adoption ]; then
      # Skipping native leaves must not let a record whose worktree is gone
      # vouch for the shared block.
      root="$(jq -r '.worktree_root' "$owner")" || return "$TRELLIS_EX_STATE"
      [ -d "$root" ] && [ ! -L "$root" ] && { [ -e "$root/.git" ] || [ -L "$root/.git" ]; } || {
        attach_err "shared exclude owner has no live worktree: $(attach_diagnostic_escape "$owner") (worktree_root $(attach_diagnostic_escape "$root"))"
        return "$TRELLIS_EX_CONFLICT"
      }
      owner_record="$(jq -cS . "$owner")" || return "$TRELLIS_EX_STATE"
      _attachment_validate_roots "$owner_record" && _attachment_validate_ids "$owner_record" || {
        attach_err "shared exclude owner no longer names its canonical worktree in this checkout: $(attach_diagnostic_escape "$owner")"
        return "$TRELLIS_EX_CONFLICT"
      }
      _attachment_verify_managed_hooks "$home" "$owner" || {
        attach_hooks_diagnose_verify_failure "$home" "$owner" || true
        attach_err "shared exclude managed hooks verification failed for owner $(attach_diagnostic_escape "$owner")"
        return "$TRELLIS_EX_CONFLICT"
      }
    fi
    exclude="$(jq -c '.exclude' "$owner")" || return "$TRELLIS_EX_STATE"
    [ "$(printf '%s\n' "$exclude" | jq -r '.git_common_dir')" = "$common" ] || {
      attach_err "shared exclude common-dir mismatch for owner $(attach_diagnostic_escape "$owner"): expected $(attach_diagnostic_escape "$common")"
      return "$TRELLIS_EX_STATE"
    }
    recorded_hash="$(printf '%s\n' "$exclude" | jq -r '.managed_block_sha256')" || return "$TRELLIS_EX_STATE"
    [ "$recorded_hash" = "$block_hash" ] || {
      attach_err "shared exclude block hash mismatch for owner $(attach_diagnostic_escape "$owner") (git_common_dir $(attach_diagnostic_escape "$common")): expected $recorded_hash actual $block_hash"
      return "$TRELLIS_EX_CONFLICT"
    }
    attach_exclude_verify_state "$exclude" || {
      rc=$?
      attach_err "shared exclude state refused for owner $(attach_diagnostic_escape "$owner"); remedy: restore exact recorded block bytes and metadata before adoption/attach"
      return "$rc"
    }
    found=true
  done < <(find "$owner_dir" -maxdepth 1 -type f -name '*.json' -print | /usr/bin/env LC_ALL=C sort)
  [ "$found" = true ] || {
    attach_err "managed exclude block has no matching committed checkout ownership in $(attach_diagnostic_escape "$owner_dir") (checkout $checkout, git_common_dir $(attach_diagnostic_escape "$common"))"
    return "$TRELLIS_EX_CONFLICT"
  }
  cat "$common/info/exclude" > "$after" || return "$TRELLIS_EX_UNAVAILABLE"
  attach_exclude_state "$common" "$before" "$after" true true false "$block_file"
}

attach_exclude_compose() {
  local source="$1" output="$2" block_file="$3" size last
  : > "$output" || return "$TRELLIS_EX_UNAVAILABLE"
  if [ -e "$source" ] || [ -L "$source" ]; then
    [ -f "$source" ] && [ ! -L "$source" ] || return "$TRELLIS_EX_CONFLICT"
    cat "$source" > "$output" || return "$TRELLIS_EX_UNAVAILABLE"
    size="$(wc -c < "$source" | tr -d ' ')" || return "$TRELLIS_EX_UNAVAILABLE"
    if [ "$size" -gt 0 ]; then
      last="$(dd if="$source" bs=1 skip=$((size - 1)) count=1 2>/dev/null | od -An -tx1 | tr -d ' \n')" || return "$TRELLIS_EX_UNAVAILABLE"
      [ "$last" = 0a ] || printf '\n' >> "$output" || return "$TRELLIS_EX_UNAVAILABLE"
    fi
  fi
  cat "$block_file" >> "$output" || return "$TRELLIS_EX_UNAVAILABLE"
}

attach_exclude_state() {
  local common="$1" before="$2" after="$3" before_exists="$4" after_exists="$5" managed_by_attachment="$6" block_file="$7"
  local path="$common/info/exclude" before_hash after_hash block_hash before64 after64 block64
  before_hash="$(attach_sha_file "$before")" || return "$?"
  after_hash="$(attach_sha_file "$after")" || return "$?"
  block_hash="$(attach_sha_file "$block_file")" || return "$?"
  before64="$(attach_base64_file "$before")" || return "$?"
  after64="$(attach_base64_file "$after")" || return "$?"
  block64="$(attach_base64_file "$block_file")" || return "$?"
  trellis_jq -cn \
    --arg path "$path" --arg common "$common" \
    --arg before_hash "$before_hash" --arg before64 "$before64" \
    --arg block_hash "$block_hash" --arg block64 "$block64" \
    --arg after_hash "$after_hash" --arg after64 "$after64" \
    --argjson before_exists "$before_exists" --argjson after_exists "$after_exists" \
    --argjson managed_by_attachment "$managed_by_attachment" \
    '{path:$path,git_common_dir:$common,before_exists:$before_exists,before_sha256:$before_hash,before_base64:$before64,managed_block_sha256:$block_hash,managed_block_base64:$block64,after_exists:$after_exists,after_sha256:$after_hash,after_base64:$after64,managed_by_attachment:$managed_by_attachment}'
}

attach_exclude_extract_block() {
  local source="$1" output="$2" rc
  [ "$#" -eq 2 ] || return "$TRELLIS_EX_STATE"
  [ -f "$source" ] && [ ! -L "$source" ] || return "$TRELLIS_EX_CONFLICT"
  [ -f "$output" ] && [ ! -L "$output" ] || return "$TRELLIS_EX_STATE"
  command -v python3 >/dev/null 2>&1 || return "$TRELLIS_EX_UNAVAILABLE"
  python3 -I - "$source" "$output" <<'PY'
import sys

source_path, output_path = sys.argv[1:3]
begin = b"# --- Trellis local attachment exclude block ---\n"
end = b"# --- end Trellis local attachment exclude block ---\n"


def fail(code):
    raise SystemExit(code)


try:
    with open(source_path, "rb") as source_file:
        lines = source_file.read().splitlines(keepends=True)
    if lines.count(begin) != 1 or lines.count(end) != 1:
        fail(17)
    start = lines.index(begin)
    stop = lines.index(end)
    if start >= stop:
        fail(17)
    block = b"".join(lines[start:stop + 1])
    with open(output_path, "wb") as output_file:
        output_file.write(block)
except OSError:
    fail(18)
PY
  rc=$?
  case "$rc" in
    0) return 0 ;;
    17) return "$TRELLIS_EX_CONFLICT" ;;
    18) return "$TRELLIS_EX_UNAVAILABLE" ;;
    *) return "$TRELLIS_EX_STATE" ;;
  esac
}

attach_exclude_reuse_compatible() (
  local expected_block="$1" existing_block="$2" worktree_root="$3"
  [ "$#" -eq 3 ] || return "$TRELLIS_EX_STATE"
  [ -d "$worktree_root" ] && [ ! -L "$worktree_root" ] || return "$TRELLIS_EX_CONFLICT"
  python3 -I - "$expected_block" "$existing_block" "$worktree_root" "${SURFACE_PLAN_STATE_EXCLUDES[@]}" <<'PY'
import pathlib, subprocess, sys

expected_path, existing_path, worktree_root = sys.argv[1:4]
# The planner's fixed session-state patterns are not artifact paths: some end
# in "/", so they are matched exactly here instead of as literal paths.
state_patterns = {pattern.encode("utf-8") for pattern in sys.argv[4:]}
begin = b"# --- Trellis local attachment exclude block ---\n"
end = b"# --- end Trellis local attachment exclude block ---\n"


def entries(path):
    data = pathlib.Path(path).read_bytes()
    lines = data.splitlines(keepends=True)
    if (len(lines) < 2 or lines[0] != begin or lines[-1] != end
            or lines.count(begin) != 1 or lines.count(end) != 1):
        raise ValueError("invalid managed exclude block")
    result = set()
    for line in lines[1:-1]:
        if (not line.endswith(b"\n") or not line.startswith(b"/")
                or any(byte < 32 or byte == 127 for byte in line[1:-1])):
            raise ValueError("invalid managed exclude entry")
        if line[:-1] in state_patterns:
            result.add(line[1:-1].decode("utf-8"))
            continue
        relative = line[1:-1].decode("utf-8")
        components = relative.split("/")
        if not relative or any(part in ("", ".", "..") for part in components):
            raise ValueError("invalid managed exclude path")
        result.add(relative)
    return result


try:
    expected = entries(expected_path)
    existing = entries(existing_path)
    if not expected.issubset(existing):
        raise ValueError("new expected entries are not a subset")
    for omitted in sorted(existing - expected):
        tracked = subprocess.run(
            ["git", "-C", worktree_root, "--literal-pathspecs", "ls-files", "-z", "--error-unmatch", "--", omitted],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            check=False,
        )
        if tracked.returncode != 0 or tracked.stdout != omitted.encode("utf-8") + b"\0":
            raise ValueError("omitted exclude entry is not an exact tracked path")
except (OSError, UnicodeError, ValueError):
    raise SystemExit(1)
PY
)

attach_exclude_preflight() (
  local home="$1" checkout="$2" common="$3" before="$4" after="$5" surfaces="$6" root="${7:-}"
  local schema_proven="${8:-}"
  local state block_state before_exists=false block_file existing_block_file rc
  local path="$common/info/exclude"
  [ "$#" -eq 7 ] || [ "$#" -eq 8 ] || return "$TRELLIS_EX_STATE"
  block_file="$(mktemp "${TMPDIR:-/tmp}/trellis.exclude.block.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  trap 'rm -f "$block_file" "${existing_block_file:-}"' EXIT
  attach_exclude_block "$surfaces" > "$block_file" || return "$?"
  [ -d "$common/info" ] && [ ! -L "$common/info" ] || return "$TRELLIS_EX_STATE"
  if [ -e "$path" ] || [ -L "$path" ]; then
    [ -f "$path" ] && [ ! -L "$path" ] || return "$TRELLIS_EX_CONFLICT"
    before_exists=true
  fi
  : > "$before" || return "$TRELLIS_EX_UNAVAILABLE"
  if [ "$before_exists" = true ]; then
    cat "$path" > "$before" || return "$TRELLIS_EX_UNAVAILABLE"
  fi
  attach_orphan_owner_records "$home" "$common" "$checkout" || return "$?"
  block_state="$(attach_exclude_parse "$path" "$block_file")"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    if [ "$rc" -eq "$TRELLIS_EX_CONFLICT" ]; then
      existing_block_file="$(mktemp "${TMPDIR:-/tmp}/trellis.exclude.existing.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
      if attach_exclude_extract_block "$path" "$existing_block_file" &&
         attach_exclude_reuse_compatible "$block_file" "$existing_block_file" "$root"; then
        state="$(attach_shared_exclude_state "$home" "$checkout" "$common" "$existing_block_file" "$before" "$after" "" "$schema_proven")"
        rc=$?
        if [ "$rc" -eq 0 ]; then
          printf '%s\n' "$state"
          return 0
        fi
        attach_err "managed exclude ownership verification failed; see the owner/state diagnostic above"
      fi
    fi
    attach_exclude_diagnostic "$home" "$checkout" "$common" "$block_file" "${release:-unknown}" "$root"
    return "$rc"
  fi
  if [ "$block_state" = one ]; then
    state="$(attach_shared_exclude_state "$home" "$checkout" "$common" "$block_file" "$before" "$after" "" "$schema_proven")" || {
      rc=$?
      attach_err "managed exclude ownership verification failed; see the owner/state diagnostic above"
      return "$rc"
    }
    printf '%s\n' "$state"
    return 0
  fi
  attach_exclude_compose "$path" "$after" "$block_file" || return "$?"
  state="$(attach_exclude_state "$common" "$before" "$after" "$before_exists" true true "$block_file")" || return "$?"
  printf '%s\n' "$state"
)





attach_exclude_publish() {
  local exclude_json="$1" path common before_hash before_exists expected_hash expected64 current_hash current_exists=false tmp dir base
  path="$(printf '%s\n' "$exclude_json" | jq -r '.path')" || return "$TRELLIS_EX_STATE"
  common="$(printf '%s\n' "$exclude_json" | jq -r '.git_common_dir')" || return "$TRELLIS_EX_STATE"
  before_hash="$(printf '%s\n' "$exclude_json" | jq -r '.before_sha256')" || return "$TRELLIS_EX_STATE"
  before_exists="$(printf '%s\n' "$exclude_json" | jq -r '.before_exists')" || return "$TRELLIS_EX_STATE"
  expected_hash="$(printf '%s\n' "$exclude_json" | jq -r '.after_sha256')" || return "$TRELLIS_EX_STATE"
  expected64="$(printf '%s\n' "$exclude_json" | jq -r '.after_base64')" || return "$TRELLIS_EX_STATE"
  dir="$(dirname "$path")"; base="$(basename "$path")"
  [ "$dir" = "$common/info" ] && [ -d "$dir" ] && [ ! -L "$dir" ] || return "$TRELLIS_EX_STATE"
  if [ -e "$path" ] || [ -L "$path" ]; then
    [ -f "$path" ] && [ ! -L "$path" ] || return "$TRELLIS_EX_CONFLICT"
    current_exists=true
    current_hash="$(attach_sha_file "$path")" || return "$?"
  else
    current_hash="$(attach_sha_text '')" || return "$TRELLIS_EX_UNAVAILABLE"
  fi
  [ "$current_exists" = "$before_exists" ] && [ "$current_hash" = "$before_hash" ] || return "$TRELLIS_EX_CONFLICT"
  tmp="$(mktemp "$dir/.${base}.trellis-attach.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  attach_decode_base64 "$expected64" > "$tmp" || { rm -f "$tmp"; return "$TRELLIS_EX_STATE"; }
  [ "$(attach_sha_file "$tmp")" = "$expected_hash" ] || { rm -f "$tmp"; return "$TRELLIS_EX_STATE"; }
  chmod 600 "$tmp" 2>/dev/null || { rm -f "$tmp"; return "$TRELLIS_EX_UNAVAILABLE"; }
  mv -f "$tmp" "$path" || { rm -f "$tmp"; return "$TRELLIS_EX_UNAVAILABLE"; }
  chmod 600 "$path" 2>/dev/null || return "$TRELLIS_EX_UNAVAILABLE"
  attach_exclude_verify_state "$exclude_json"
}

attach_exclude_recover() (
  local exclude_json="$1" path current_hash before_hash before64 before_exists current_exists=false tmp="" dir base before_file block_file block_hash block64 block_state rc
  path="$(printf '%s\n' "$exclude_json" | jq -r '.path')" || return "$TRELLIS_EX_STATE"
  before_hash="$(printf '%s\n' "$exclude_json" | jq -r '.before_sha256')" || return "$TRELLIS_EX_STATE"
  before64="$(printf '%s\n' "$exclude_json" | jq -r '.before_base64')" || return "$TRELLIS_EX_STATE"
  before_exists="$(printf '%s\n' "$exclude_json" | jq -r '.before_exists')" || return "$TRELLIS_EX_STATE"
  case "$before_exists" in true|false) ;; *) return "$TRELLIS_EX_STATE" ;; esac
  if [ -e "$path" ] || [ -L "$path" ]; then
    [ -f "$path" ] && [ ! -L "$path" ] || {
      attach_err "exclude file is unavailable or unsafe during recover: $(attach_diagnostic_escape "$path")"
      return "$TRELLIS_EX_CONFLICT"
    }
    current_exists=true
    current_hash="$(attach_sha_file "$path")" || return "$?"
  else
    current_hash="$(attach_sha_text '')" || return "$TRELLIS_EX_UNAVAILABLE"
  fi
  before_file="$(mktemp "${TMPDIR:-/tmp}/trellis.exclude.before.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  block_file="$(mktemp "${TMPDIR:-/tmp}/trellis.exclude.block.XXXXXX")" || { rm -f "$before_file"; return "$TRELLIS_EX_UNAVAILABLE"; }
  trap 'rm -f "$before_file" "$block_file" "$tmp"' EXIT
  if [ "$before_exists" = true ]; then
    attach_decode_base64 "$before64" > "$before_file" || return "$TRELLIS_EX_STATE"
    [ "$(attach_sha_file "$before_file")" = "$before_hash" ] || return "$TRELLIS_EX_STATE"
  else
    [ -z "$before64" ] || return "$TRELLIS_EX_STATE"
    [ "$(attach_sha_file "$before_file")" = "$before_hash" ] || return "$TRELLIS_EX_STATE"
  fi
  block_hash="$(printf '%s\n' "$exclude_json" | jq -r '.managed_block_sha256')" || return "$TRELLIS_EX_STATE"
  block64="$(printf '%s\n' "$exclude_json" | jq -r '.managed_block_base64')" || return "$TRELLIS_EX_STATE"
  attach_decode_base64 "$block64" > "$block_file" || return "$TRELLIS_EX_STATE"
  [ "$(attach_sha_file "$block_file")" = "$block_hash" ] || return "$TRELLIS_EX_STATE"
  if [ "$current_exists" = "$before_exists" ] && [ "$current_hash" = "$before_hash" ]; then
    return 0
  fi
  block_state="$(attach_exclude_parse "$path" "$block_file")"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    [ "$rc" -ne "$TRELLIS_EX_CONFLICT" ] ||
      attach_err "managed exclude block is tampered or duplicated during recover for $(attach_diagnostic_escape "$path"); restore the single block Trellis wrote (sha256 $block_hash), then rerun trellis recover"
    return "$rc"
  fi
  [ "$block_state" = one ] || {
    attach_err "managed exclude block state mismatch during recover for $(attach_diagnostic_escape "$path"): state ${block_state:-unknown} (expected one); expected block sha256 $block_hash"
    return "$TRELLIS_EX_CONFLICT"
  }
  dir="$(dirname "$path")"; base="$(basename "$path")"
  tmp="$(mktemp "$dir/.${base}.trellis-recover.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  attach_exclude_remove_block "$path" "$tmp" "$block_file" "$before_file" "$before_exists" || {
    rc=$?
    [ "$rc" -ne "$TRELLIS_EX_CONFLICT" ] ||
      attach_err "managed exclude block in $(attach_diagnostic_escape "$path") changed during recover; restore the single block Trellis wrote (sha256 $block_hash), then rerun trellis recover"
    return "$rc"
  }
  if [ "$before_exists" = false ] && [ ! -s "$tmp" ]; then
    rm "$path" || return "$TRELLIS_EX_UNAVAILABLE"
    return 0
  fi
  chmod 600 "$tmp" 2>/dev/null || return "$TRELLIS_EX_UNAVAILABLE"
  mv -f "$tmp" "$path" || return "$TRELLIS_EX_UNAVAILABLE"
  chmod 600 "$path" 2>/dev/null || return "$TRELLIS_EX_UNAVAILABLE"
)


attach_project_claude_present() {
  local root="$1"
  [ -f "$root/CLAUDE.md" ] && [ ! -L "$root/CLAUDE.md" ]
}

# Leaves the project already owns, which attach defers to instead of refusing
# or overwriting. Exactly three shapes qualify:
#
#   * a `render_if_absent` seed render whose destination already exists. The
#     payload template is a seed, and doctrine (`core-rules/primers.md`) makes
#     the live file project-authored — rendering over it would replace authored
#     content with an empty template.
#   * a destination that is ALREADY the exact symlink the plan would create,
#     link text byte-for-byte equal to the planned target. This mirrors
#     `mirror_destination_is_staged_link` (scripts/sync-to-template.sh): a
#     destination symlink is normally refused, but one whose text equals the
#     artifact we were about to write is our own goal state, not foreign
#     content. `readlink` and `-L` are lstat-only, so the link is never followed
#     and a hostile target buys nothing; mismatched text still falls through to
#     the refusal.
#   * a symlink destination holding a project-authored REGULAR FILE. A project
#     that writes its own `AGENTS.md` is exercising the same doctrine as the
#     seed render above — the project's own file wins — and refusing there made
#     the whole harness unattachable for such a project rather than merely
#     unmanaging one leaf. `_attachment_symlink_destination_authored` decides
#     it, and is deliberately narrow: an empty file or a byte-for-byte copy of
#     a canonical source is a dropping, not authored content, and stays a
#     refusal so the operator resolves it rather than freezing it.
#
# Anything else — a directory, a symlink with different text, an empty or
# template-identical file — is left in the plan so the destination preflight
# refuses it BY NAME.
attach_deferred_leaves() {
  local root="$1" payload="$2" surfaces="$3" kind path scope source fallback target reason
  local -a deferred=()
  local has_project_claude=false
  attach_project_claude_present "$root" && has_project_claude=true
  while IFS= read -r -d '' kind && IFS= read -r -d '' path &&
        IFS= read -r -d '' scope && IFS= read -r -d '' source &&
        IFS= read -r -d '' fallback && IFS= read -r -d '' target; do
    case "$kind" in
      render)
        [ -e "$root/$path" ] || [ -L "$root/$path" ] || continue
        deferred+=("$path" file "" project-authored-render)
        ;;
      symlink)
        [ -e "$root/$path" ] || [ -L "$root/$path" ] || continue
        if [ -L "$root/$path" ]; then
          reason="pre-existing-symlink"
        else
          if [ "$scope" = project ]; then
            _attachment_project_authored_file "$root/$path" "$root/$source" "$payload/$fallback" || continue
          else
            _attachment_project_authored_file "$root/$path" "$payload/$source" || continue
          fi
          reason="project-authored-file"
        fi
        # Recorded even for the authored-file shape: it pins WHICH link the
        # project displaced, so diagnosis can hold the entry against the same
        # manifest leaf instead of matching on path alone.
        if [ "$reason" = "pre-existing-symlink" ]; then
          _attachment_symlink_matches "$root/$path" "$target" || continue
        fi
        deferred+=("$path" symlink "$target" "$reason")
        ;;
    esac
  done < <(printf '%s\n' "$surfaces" | jq -j --argjson has_project_claude "$has_project_claude" '
    .artifacts[]
    | select((.kind == "render" and (.render_if_absent // false)) or (.kind == "symlink" and (if has("deferrable") then .deferrable else true end)))
    | .kind, "\u0000", .destination, "\u0000", .source_scope, "\u0000", .source, "\u0000",
      .fallback_source, "\u0000",
      (if .source_scope == "project"
       then (if $has_project_claude then .target else .fallback_target end)
       else .target end), "\u0000"')
  if [ "${#deferred[@]}" -eq 0 ]; then
    printf '[]\n'
    return 0
  fi
  printf '%s\0' "${deferred[@]}" | jq -RscS '
    split("\u0000")[:-1]
    | [range(0; length; 4) as $i | .[$i:$i+4]
       | {path: .[0], kind: .[1], target: (if .[1] == "file" then null else .[2] end), reason: .[3]}]
    | sort_by(.path)'
}

# Owned leaves are not deferrals, including during same-version adoption.
attach_owner_surface_plan() {
  local owner="$1" payload="$2" selection="$3" surfaces unowned deferred root harness
  local -a selected_harnesses=()
  while IFS= read -r harness; do selected_harnesses+=("$harness"); done < <(printf '%s\n' "$selection" | jq -r '.[]')
  surfaces="$(surface_plan_emit "$payload" "${selected_harnesses[@]}")" || return "$?"
  root="$(jq -r '.worktree_root' "$owner")" || return "$TRELLIS_EX_STATE"
  unowned="$(printf '%s\n' "$surfaces" | jq -c --slurpfile owner "$owner" '
    ($owner[0].artifacts | map(.path)) as $owned
    | .artifacts |= map(.destination as $d | select(($owned | index($d)) == null))')" || return "$TRELLIS_EX_STATE"
  deferred="$(attach_deferred_leaves "$root" "$payload" "$unowned")" || return "$?"
  attach_surfaces_without_deferred "$surfaces" "$deferred"
}

# This runs on sync as well as pre-add; quiet never redirects failure stderr.
attach_exclude_diagnostic() {
  python3 -I - "$1" "$2" "$3" "$4" "$5" "$6" <<'PY'
import base64, glob, hashlib, json, pathlib, sys
home, checkout, common, desired_path, release, root = sys.argv[1:]
path = pathlib.Path(common) / 'info/exclude'
begin = b'# --- Trellis local attachment exclude block ---\n'
end = b'# --- end Trellis local attachment exclude block ---\n'
sha = lambda b: hashlib.sha256(b).hexdigest()
try:
    desired = pathlib.Path(desired_path).read_bytes()
    live = path.read_bytes() if not path.is_symlink() else b''
    blocks = [base64.b64decode(json.loads(pathlib.Path(p).read_text())['exclude']['managed_block_base64'])
              for p in glob.glob(home + '/state/attachments/' + checkout + '/*.json')]
    recorded = blocks[0] if blocks and all(b == blocks[0] for b in blocks) else b''
    lines = live.splitlines(keepends=True)
    valid = lines.count(begin) == lines.count(end) == 1 and lines.index(begin) < lines.index(end)
    actual = b''.join(lines[lines.index(begin):lines.index(end)+1]) if valid else b''
    stale = valid and recorded and actual == recorded
    cause = 'stale owned exclude plan' if stale else 'tampered/duplicate or disagreeing exclude ownership'
    missing = sorted(set(desired.splitlines()) - set(actual.splitlines()))
    extra = sorted(set(actual.splitlines()) - set(desired.splitlines()))
    print('trellis attach: %s: %s; common-dir %s; checkout %s; root %s; release %s; '
          'recorded %s live %s desired %s; missing %r extra %r; '
          'remedy: adopt the whole group with 1.3.10, or whole-group detach/fresh attach; '
          'restore exact recorded bytes first if tampered' %
          (cause, path, common, checkout, root, release, sha(recorded), sha(actual), sha(desired),
           missing, extra), file=sys.stderr)
except (OSError, ValueError, KeyError):
    print('trellis attach: exclude plan unavailable: %s; checkout %s; root %s; release %s; '
          'remedy: verify committed group ownership before retrying' % (path, checkout, root, release), file=sys.stderr)
PY
}

attach_surfaces_without_deferred() {
  local surfaces="$1" deferred="$2"
  printf '%s\n' "$surfaces" | trellis_jq -cS --argjson deferred "$deferred" '
    ($deferred | map(.path)) as $skip
    | .artifacts |= map(.destination as $d | select(($skip | index($d)) == null))'
}

# Every leaf collision must name its path. The transaction layer's own
# destinations-absent guard returns EX_CONFLICT with no output, which reaches an
# operator as a bare exit 3; this runs first so the refusal is always explained.
# `explicit-json` renders are exempt by design — that merge is defined over an
# existing project file and has its own key-overlap refusal.
attach_destination_preflight() {
  local root="$1" surfaces="$2" payload="${3:-}" path agent_src base legacy_path link_target
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    if [ -e "$root/$path" ] || [ -L "$root/$path" ]; then
      attach_err "attachment destination is project-owned: $path"
      return "$TRELLIS_EX_CONFLICT"
    fi
  done < <(printf '%s\n' "$surfaces" | jq -r '
    [".trellis/runtime"]
    + [.artifacts[] | select(.kind == "symlink" or (.kind == "render" and .merge == "replace")) | .destination]
    | unique | sort | .[]')
  if printf '%s\n' "$surfaces" | jq -e 'any(.artifacts[]; .kind == "render" and .destination == ".opencode/opencode.json")' >/dev/null 2>&1; then
    if [ -e "$root/.opencode/opencode.jsonc" ] || [ -L "$root/.opencode/opencode.jsonc" ]; then
      attach_err 'OpenCode sibling .opencode/opencode.jsonc conflicts with .opencode/opencode.json; merge or remove .opencode/opencode.jsonc before attaching'
      return "$TRELLIS_EX_CONFLICT"
    fi
  fi
  if [ -n "$payload" ] && [ -d "$payload/core-rules/pi/agents" ] &&
     printf '%s\n' "$surfaces" | jq -e '(.harnesses // []) | (index("pi") != null or index("antigravity") != null)' >/dev/null 2>&1; then
    for agent_src in "$payload/core-rules/pi/agents/"*.md; do
      [ -f "$agent_src" ] || continue
      base="${agent_src##*/}"
      legacy_path=".agents/agents/$base"
      if [ -L "$root/$legacy_path" ]; then
        link_target="$(readlink "$root/$legacy_path" 2>/dev/null || true)"
        case "$link_target" in
          */core-rules/pi/agents/"$base"|*/core-rules/agents/"$base")
            attach_err "unowned legacy Pi agent symlink in .agents/agents conflicts with .pi/agents relocation: $legacy_path"
            return "$TRELLIS_EX_CONFLICT"
            ;;
        esac
      elif [ -f "$root/$legacy_path" ] && cmp -s "$root/$legacy_path" "$agent_src"; then
        attach_err "unowned release-identical Pi agent in .agents/agents conflicts with .pi/agents relocation: $legacy_path"
        return "$TRELLIS_EX_CONFLICT"
      fi
    done
  fi
}

# A tracked `.gitignore` outranks `.git/info/exclude` (gitignore(5) precedence),
# so a negation such as `!.claude/primers/*` re-includes an artifact the managed
# block excludes and the attached checkout goes dirty — the managed exclude is
# written, correct, and simply powerless. `git check-ignore -v` reports the
# WINNING pattern per path, and the winner is the whole answer: if it is a
# negation, no managed exclude can beat it, and if nothing matches, the block we
# are about to stage decides. So this needs no simulation of the staged block.
# `--no-index` keeps the verdict a function of the ignore files alone — without
# it git stays silent about an already-tracked path and the check would pass by
# accident.
#
# Ordering: `attach_deferred_leaves` runs BEFORE this, so a deferred leaf is
# never examined here. That is correct, not a gap. `attach_exclude_block`
# derives the managed block from the SAME post-deferral `$surfaces`, so a
# deferred path gets no managed exclude line at all — and this check exists
# only to prove the block we are about to write will actually win. At a path we
# neither create nor exclude there is no exclude for a negation to defeat, and
# the path's Git status after attach is byte-for-byte the status it had before:
# whatever the leaf was — committed, or already untracked under the project's
# own negation — attach did not put it there and does not change it. Widening
# the check to the pre-deferral set would invert the outcome, refusing
# attachment over a project's own file. Pinned by "attach defers a
# project-owned INDEX.md that a tracked negation re-includes" in
# scripts/tests/attach-project.bats.
attach_exclude_effective_preflight() (
  local root="$1" surfaces="$2" input output rc source line pattern path destinations
  input="$(mktemp "${TMPDIR:-/tmp}/trellis.attach.ignore.in.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  output="$(mktemp "${TMPDIR:-/tmp}/trellis.attach.ignore.out.XXXXXX")" || { rm -f "$input"; return "$TRELLIS_EX_UNAVAILABLE"; }
  trap 'rm -f "$input" "$output"' EXIT
  # Capture jq on its own: piped straight into `tr` the exit status would be
  # `tr`'s, so a jq failure would land an EMPTY path list on check-ignore and
  # the whole check would pass vacuously.
  destinations="$(printf '%s\n' "$surfaces" | jq -r '
    [".trellis/runtime"] + [.artifacts[].destination] | unique | sort | .[]')" || return "$TRELLIS_EX_STATE"
  # Planner-validated destinations carry no newline, so `tr` is an exact NUL join.
  printf '%s\n' "$destinations" | tr '\n' '\0' > "$input" || return "$TRELLIS_EX_UNAVAILABLE"
  git -C "$root" check-ignore -v -z --no-index --stdin < "$input" > "$output"
  rc=$?
  case "$rc" in
    0|1) ;;
    *) attach_err 'could not evaluate Git ignore rules for the managed native surface'; return "$TRELLIS_EX_STATE" ;;
  esac
  while IFS= read -r -d '' source && IFS= read -r -d '' line &&
        IFS= read -r -d '' pattern && IFS= read -r -d '' path; do
    case "$pattern" in
      '!'*)
        attach_err "managed exclude cannot cover $path: $source:$line:$pattern re-includes it and outranks info/exclude"
        return "$TRELLIS_EX_CONFLICT"
        ;;
    esac
  done < "$output"
  return 0
)

attach_parent_artifacts() {
  local root="$1" leaves="$2" paths path destination parents=""
  paths="$(printf '%s\n' "$leaves" | jq -r '
    [ .[] | .path | split("/") | .[0:-1]
      | range(1; length + 1) as $depth
      | {depth:$depth,path:.[0:$depth] | join("/")} ]
    | unique_by(.path)
    | sort_by(.depth, .path)
    | .[].path
  ')" || return "$TRELLIS_EX_STATE"
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    destination="$root/$path"
    if [ -e "$destination" ] || [ -L "$destination" ]; then
      [ -d "$destination" ] && [ ! -L "$destination" ] || {
        attach_err "attachment parent directory is project-owned: $path"
        return "$TRELLIS_EX_CONFLICT"
      }
      continue
    fi
    parents+="$path"$'\n'
  done <<< "$paths"
  jq -Rcs 'split("\n") | map(select(length > 0) | {path:., kind:"parent"})' <<< "$parents"
}

attach_mode_json() {
  local path="$1" raw
  raw="$(_attachment_mode "$path")" || return "$TRELLIS_EX_STATE"
  case "$raw" in [0-7][0-7][0-7]) printf '0%s\n' "$raw" ;; *) return "$TRELLIS_EX_STATE" ;; esac
}

attach_contextual_render_context() {
  local status
  attachment_contextual_render_context "$@"
  status=$?
  if [ "$status" -ne 0 ]; then
    attach_err 'could not derive the trusted local SessionStart render context'
  fi
  return "$status"
}

attach_contextual_render_required() {
  attachment_contextual_render_required "$@"
}

attach_contextual_template_render() {
  local status
  attachment_contextual_template_render "$@"
  status=$?
  if [ "$status" -ne 0 ]; then
    attach_err "contextual template is malformed or unsafe: ${2:-<unknown>}"
  fi
  return "$status"
}

attach_json_render_plan() (
  local root="$1" payload="$2" record="$3" context="${4:-}" template destination mode source template_file before_file after_file detail
  local before_exists=false before_hash before64 before_mode=null after_hash after64
  trellis_read_nul_fields template destination mode < <(jq -j '
    [.template, .destination, .mode][] | ., "\u0000"' <<< "$record") || return "$TRELLIS_EX_STATE"
  source="$payload/$template"
  _attachment_canonical_file "$source" || return "$TRELLIS_EX_STATE"
  jq -e 'type == "object"' "$source" >/dev/null 2>&1 || {
    attach_err "explicit-json template must be a JSON object: $template"
    return "$TRELLIS_EX_STATE"
  }
  template_file="$(mktemp "${TMPDIR:-/tmp}/trellis.render.template.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  before_file="$(mktemp "${TMPDIR:-/tmp}/trellis.render.before.XXXXXX")" || { rm -f "$template_file"; return "$TRELLIS_EX_UNAVAILABLE"; }
  after_file="$(mktemp "${TMPDIR:-/tmp}/trellis.render.after.XXXXXX")" || { rm -f "$template_file" "$before_file"; return "$TRELLIS_EX_UNAVAILABLE"; }
  trap 'rm -f "$template_file" "$before_file" "$after_file"' EXIT
  attach_contextual_template_render "$source" "$template" "$context" "$root" > "$template_file" || return "$?"
  jq -e 'type == "object"' "$template_file" >/dev/null 2>&1 || return "$TRELLIS_EX_STATE"
  if [ "$destination" = .opencode/opencode.json ] && { [ -e "$root/.opencode/opencode.jsonc" ] || [ -L "$root/.opencode/opencode.jsonc" ]; }; then
    attach_err 'OpenCode sibling .opencode/opencode.jsonc conflicts with .opencode/opencode.json; merge or remove .opencode/opencode.jsonc before attaching'
    return "$TRELLIS_EX_CONFLICT"
  fi
  if [ -e "$root/$destination" ] || [ -L "$root/$destination" ]; then
    [ -f "$root/$destination" ] && [ ! -L "$root/$destination" ] || return "$TRELLIS_EX_CONFLICT"
    jq -e 'type == "object"' "$root/$destination" >/dev/null 2>&1 || {
      attach_err "explicit-json destination must be a JSON object: $destination"
      return "$TRELLIS_EX_CONFLICT"
    }
    cat "$root/$destination" > "$before_file" || return "$TRELLIS_EX_UNAVAILABLE"
    before_exists=true
    before_mode="$(attach_mode_json "$root/$destination")" || return "$?"
  else
    printf '{}\n' > "$before_file" || return "$TRELLIS_EX_UNAVAILABLE"
  fi
  before_hash="$(if [ "$before_exists" = true ]; then attach_sha_file "$before_file"; else attach_sha_text ''; fi)" || return "$?"
  before64="$(if [ "$before_exists" = true ]; then attach_base64_file "$before_file"; fi)" || return "$?"
  detail="$(settings_owned_json merge "$before_file" '[]' "$template_file")" || {
    attach_err "explicit-json template overlaps project-owned keys: $destination"
    return "$TRELLIS_EX_CONFLICT"
  }
  printf '%s\n' "$detail" | jq -S '.after' > "$after_file" || return "$TRELLIS_EX_STATE"
  after_hash="$(attach_sha_file "$after_file")" || return "$?"
  after64="$(attach_base64_file "$after_file")" || return "$?"
  # Keep large render data off argv and build both records from one
  # planner result. The artifact and its owner must describe identical bytes.
  trellis_jq -c --arg path "$destination" --arg mode "$mode" --arg before_hash "$before_hash" --arg before64 "$before64" \
    --arg after_hash "$after_hash" --arg after64 "$after64" --argjson before_exists "$before_exists" --arg before_mode "$before_mode" '
      {artifact:({path:$path,kind:"file",content_base64:$after64,sha256:$after_hash,mode:$mode}
         + (if $before_exists then {replace:{before_base64:$before64,before_mode:$before_mode,before_sha256:$before_hash}} else {} end)),
       render:{path:$path,merge:"explicit-json",mode:$mode,before_exists:$before_exists,before_sha256:$before_hash,
         before_base64:$before64,before_mode:(if $before_exists then $before_mode else null end),
         after_sha256:$after_hash,after_base64:$after64,after_mode:$mode,owned_keys:.owned_keys,created_paths:.created_paths}}
    ' <<< "$detail"
)

# Positive-only batch planner for explicit-json renders: renders each template
# via attach_contextual_template_render, then runs all settings_owned_json
# merges, sha256/base64 encodings, and artifact/render JSON assembly in one
# Python process. Any miss, conflict, or non-explicit-json record returns 10 so
# attach_render_artifacts falls back to the exact per-record loop (preserving
# every error message and exit code).
_attach_render_artifacts_batch() {
  local root="$1" payload="$2" surfaces="$3" context="${4:-}"
  local tmp_root="" rows_file="" settings merge template destination mode source idx=0 rendered out
  local -a batch_args=() render_triples=()
  declare -F _settings_owned_json_program >/dev/null 2>&1 || return 10
  command -v python3 >/dev/null 2>&1 || return 10
  tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/trellis.render-batch.XXXXXX")" || return 10
  rows_file="$tmp_root/render-rows.nul"
  if ! jq -j '.artifacts[] | select(.kind == "render") | .merge, "\u0000", .template, "\u0000", .destination, "\u0000", .mode, "\u0000"' <<< "$surfaces" > "$rows_file" 2>/dev/null; then
    rm -rf "$tmp_root"; return 10
  fi
  merge=""
  while IFS= read -r -d '' merge; do
    if ! IFS= read -r -d '' template || ! IFS= read -r -d '' destination || ! IFS= read -r -d '' mode; then
      rm -rf "$tmp_root"; return 10
    fi
    source="$payload/$template"
    if ! _attachment_canonical_file "$source"; then
      rm -rf "$tmp_root"; return 10
    fi
    case "$merge" in
      replace)
        if [ -e "$root/$destination" ] || [ -L "$root/$destination" ]; then
          rm -rf "$tmp_root"; return 10
        fi
        batch_args+=(replace "$destination" "$mode" "$source" "")
        idx=$((idx + 1))
        ;;
      explicit-json)
        if [ "$destination" = .opencode/opencode.json ] &&
           { [ -e "$root/.opencode/opencode.jsonc" ] || [ -L "$root/.opencode/opencode.jsonc" ]; }; then
          rm -rf "$tmp_root"; return 10
        fi
        rendered="$tmp_root/t-$idx.json"
        render_triples+=("$source" "$template" "$rendered")
        batch_args+=(explicit-json "$destination" "$mode" "$source" "$rendered")
        idx=$((idx + 1))
        ;;
      *)
        rm -rf "$tmp_root"; return 10
        ;;
    esac
    merge=""
  done < "$rows_file"
  if [ -n "$merge" ]; then
    rm -rf "$tmp_root"; return 10
  fi
  if [ "$idx" -eq 0 ]; then
    rm -rf "$tmp_root"
    printf '{"artifacts":[],"renders":[]}\n'
    return 0
  fi
  if [ "${#render_triples[@]}" -gt 0 ]; then
    if ! { [ -n "$context" ] && [ "$context" != null ] &&
           declare -F attachment_contextual_template_render_batch >/dev/null 2>&1 &&
           attachment_contextual_template_render_batch "$context" "$root" "${render_triples[@]}"; }; then
      local r_i=0
      while [ "$r_i" -lt "${#render_triples[@]}" ]; do
        if ! attach_contextual_template_render "${render_triples[$r_i]}" "${render_triples[$((r_i + 1))]}" "$context" "$root" > "${render_triples[$((r_i + 2))]}" 2>/dev/null; then
          rm -rf "$tmp_root"; return 10
        fi
        r_i=$((r_i + 3))
      done
    fi
  fi
  settings="$(_settings_owned_json_program)" || { rm -rf "$tmp_root"; return 10; }
  if out="$(/usr/bin/env TRELLIS_SETTINGS_OWNED_JSON_PROGRAM="$settings" LC_ALL=C python3 -B -I - "$root" "${batch_args[@]}" <<'PY'
import base64, hashlib, json, os, stat, sys

root = sys.argv[1]
items = sys.argv[2:]
if len(items) % 5 != 0:
    sys.exit(10)

ns = {"__name__": "trellis_settings_owned_json"}
exec(compile(os.environ["TRELLIS_SETTINGS_OWNED_JSON_PROGRAM"], "<settings-owned-json>", "exec"), ns)

def sha256_bytes(data):
    return hashlib.sha256(data).hexdigest()

def jq_safe_json(v):
    if v is None or type(v) is bool or type(v) is int:
        return True
    if type(v) is float:
        return False
    if type(v) is str:
        return not any(ord(c) == 0x7f or 0xd800 <= ord(c) <= 0xdfff for c in v)
    if type(v) is list:
        return all(jq_safe_json(x) for x in v)
    if type(v) is dict:
        return all(jq_safe_json(k) and jq_safe_json(val) for k, val in v.items())
    return False

def read_obj(path):
    with open(path, "rb") as f:
        raw = f.read()
    obj = ns["parse"](raw.decode("utf-8"))
    if type(obj) is not dict or not jq_safe_json(obj):
        raise ValueError("not jq-safe object")
    return obj, raw

try:
    empty_sha = sha256_bytes(b"")
    artifacts = []
    renders = []
    for i in range(0, len(items), 5):
        merge_kind, dest, mode, source_path, rendered_path = items[i:i + 5]
        if merge_kind == "replace":
            with open(source_path, "rb") as f:
                src_sha = sha256_bytes(f.read())
            artifacts.append({"path": dest, "kind": "file", "source": source_path, "sha256": src_sha, "mode": mode})
            continue
        read_obj(source_path)
        template_obj, _ = read_obj(rendered_path)
        live = os.path.join(root, dest)
        try:
            st = os.lstat(live)
            exists = True
        except FileNotFoundError:
            st = None
            exists = False
        if exists:
            if not stat.S_ISREG(st.st_mode):
                sys.exit(10)
            base_obj, before_bytes = read_obj(live)
            before_exists = True
            before_hash = sha256_bytes(before_bytes)
            before64 = base64.b64encode(before_bytes).decode("ascii")
            before_mode = "0" + format(stat.S_IMODE(st.st_mode), "o")
        else:
            base_obj = {}
            before_exists = False
            before_hash = empty_sha
            before64 = ""
            before_mode = None
        ns["event_ownership"] = set()
        saved_argv = sys.argv
        sys.argv = ["merge"]
        try:
            after_obj = ns["merge"](base_obj, template_obj)
        finally:
            sys.argv = saved_argv
        if not jq_safe_json(after_obj):
            sys.exit(10)
        owned_keys = ns["leaves"](template_obj)
        created_paths = [list(p) for p in sorted({tuple(p) for p in ns["objects"](template_obj) if ns["lookup"](base_obj, p) is ns["missing"]})]
        after_bytes = (json.dumps(after_obj, sort_keys=True, indent=2, ensure_ascii=False) + "\n").encode("utf-8")
        after_hash = sha256_bytes(after_bytes)
        after64 = base64.b64encode(after_bytes).decode("ascii")
        art = {"path": dest, "kind": "file", "content_base64": after64, "sha256": after_hash, "mode": mode}
        if before_exists:
            art["replace"] = {"before_base64": before64, "before_mode": before_mode, "before_sha256": before_hash}
        ren = {
            "path": dest, "merge": "explicit-json", "mode": mode,
            "before_exists": before_exists, "before_sha256": before_hash,
            "before_base64": before64, "before_mode": before_mode,
            "after_sha256": after_hash, "after_base64": after64, "after_mode": mode,
            "owned_keys": owned_keys, "created_paths": created_paths,
        }
        artifacts.append(art)
        renders.append(ren)
    print(json.dumps({"artifacts": artifacts, "renders": renders}, separators=(",", ":"), ensure_ascii=False))
except Exception:
    sys.exit(10)
PY
  )"; then
    rm -rf "$tmp_root"
    printf '%s\n' "$out"
    return 0
  fi
  rm -rf "$tmp_root"
  return 10
}

attach_render_artifacts() {
  local root="$1" payload="$2" surfaces="$3" context="${4:-}" record merge template destination mode source hash result
  local results="" records
  if result="$(_attach_render_artifacts_batch "$root" "$payload" "$surfaces" "$context")"; then
    printf '%s\n' "$result"
    return 0
  fi
  records="$(jq -c '.artifacts[] | select(.kind == "render")' <<< "$surfaces")" || return "$TRELLIS_EX_STATE"
  while IFS= read -r record; do
    [ -n "$record" ] || continue
    trellis_read_nul_fields merge template destination mode < <(jq -j '
      [.merge, .template, .destination, .mode][] | ., "\u0000"' <<< "$record") || return "$TRELLIS_EX_STATE"
    case "$merge" in
      replace)
        source="$payload/$template"
        _attachment_canonical_file "$source" || return "$TRELLIS_EX_STATE"
        [ ! -e "$root/$destination" ] && [ ! -L "$root/$destination" ] || {
          attach_err "render destination is project-owned: $destination"
          return "$TRELLIS_EX_CONFLICT"
        }
        hash="$(attach_sha_file "$source")" || return "$?"
        result="$(jq -cn --arg path "$destination" --arg source "$source" --arg hash "$hash" --arg mode "$mode" \
          '{artifact:{path:$path,kind:"file",source:$source,sha256:$hash,mode:$mode}}')" || return "$TRELLIS_EX_STATE"
        ;;
      explicit-json)
        result="$(attach_json_render_plan "$root" "$payload" "$record" "$context")" || return "$?"
        ;;
      *) return "$TRELLIS_EX_STATE" ;;
    esac
    [ -n "$result" ] || return "$TRELLIS_EX_STATE"
    results+="$result"$'\n'
  done <<< "$records"
  jq -cs '{artifacts:map(.artifact),renders:map(select(has("render")) | .render)}' <<< "$results"
}

attach_plan_from_surfaces() {
  local home="$1" root="$2" fleet="$3" project_id="$4" identity="$5" release="$6" attachment_id="$7" payload="$8" surfaces="$9" exclude="${10}" context="${11:-null}" pre_existing="${12:-[]}" toolchain_path="${13}"
  local leaves parents artifacts has_project_claude render_data render_artifacts renders render_context
  if attach_project_claude_present "$root"; then
    has_project_claude=true
  else
    has_project_claude=false
  fi
  if attachment_contextual_render_required "$surfaces"; then
    [ "$context" != null ] || return "$TRELLIS_EX_STATE"
    attachment_contextual_render_context_validate "$context" "$home" || return "$TRELLIS_EX_STATE"
    render_context="$(printf '%s\n' "$context" | jq -cS .)" || return "$TRELLIS_EX_STATE"
  else
    [ "$context" = null ] || return "$TRELLIS_EX_STATE"
    render_context=null
  fi
  leaves="$(printf '%s\n' "$surfaces" | jq -c --arg payload "$payload" --argjson has_project_claude "$has_project_claude" '
    [{path:".trellis/runtime",kind:"symlink",target:$payload}]
    + [.artifacts[]
      | select(.kind == "symlink")
      | if .source_scope == "project" then
          {path:.destination,kind:"symlink",target:(if $has_project_claude then .target else .fallback_target end)}
        else {path:.destination,kind:"symlink",target:.target} end]
  ')" || return "$TRELLIS_EX_STATE"
  render_data="$(attach_render_artifacts "$root" "$payload" "$surfaces" "$context")" || return "$?"
  local id_checkout id_worktree
  { IFS= read -r -d '' render_artifacts && IFS= read -r -d '' renders; } < <(
    printf '%s\n' "$render_data" | jq -j '(.artifacts | tojson), "\u0000", (.renders | tojson), "\u0000"'
  ) || return "$TRELLIS_EX_STATE"
  { IFS= read -r -d '' id_checkout && IFS= read -r -d '' id_worktree; } < <(
    printf '%s\n' "$identity" | jq -j '.checkout_id, "\u0000", .worktree_id, "\u0000"'
  ) || return "$TRELLIS_EX_STATE"
  leaves="$(trellis_jq -cn --argjson leaves "$leaves" --argjson renders "$render_artifacts" '$leaves + $renders')" || return "$TRELLIS_EX_STATE"
  parents="$(attach_parent_artifacts "$root" "$leaves")" || return "$?"
  artifacts="$(trellis_jq -cn --argjson parents "$parents" --argjson leaves "$leaves" '$parents + $leaves')" || return "$TRELLIS_EX_STATE"
  trellis_jq -n -S \
    --arg fleet "$fleet" --arg project_id "$project_id" \
    --arg checkout_id "$id_checkout" \
    --arg worktree_id "$id_worktree" \
    --arg attachment_id "$attachment_id" --arg root "$root" --arg release "$release" \
    --argjson harnesses "$(printf '%s\n' "$surfaces" | jq -c '.harnesses | sort')" \
    --argjson artifacts "$artifacts" --argjson renders "$renders" --argjson render_context "$render_context" --argjson exclude "$exclude" \
    --argjson pre_existing "$pre_existing" --argjson toolchain_path "$toolchain_path" \
    --argjson hooks "$(attach_hooks_plan "$home" "$identity" "$exclude")" \
    '(if any($harnesses[]; . == "antigravity" or . == "opencode") then {schema_version:2,harnesses:$harnesses} else {schema_version:1} end) + {status:"prepared",fleet:$fleet,project_id:$project_id,checkout_id:$checkout_id,worktree_id:$worktree_id,attachment_id:$attachment_id,project_root:$root,worktree_root:$root,release:$release,toolchain_path:$toolchain_path,artifacts:$artifacts,pre_existing:$pre_existing,renders:$renders,render_context:$render_context,exclude_block_hash:$exclude.managed_block_sha256,exclude:$exclude,git_hooks:$hooks}'
}

attach_user_parent_artifacts() {
  local user_home="$1" leaves="$2" owned_parents="${3:-[]}" paths path destination parents='[]'
  paths="$(printf '%s\n' "$leaves" | jq -r --arg home "$user_home" '
    [ .[] | .destination
      | select(startswith($home + "/"))
      | ltrimstr($home + "/")
      | split("/")[0:-1]
      | range(1; length + 1) as $depth
      | {depth:$depth,path:.[0:$depth] | join("/")} ]
    | unique_by(.path)
    | sort_by(.depth, .path)
    | .[].path
  ')" || return "$TRELLIS_EX_STATE"
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    destination="$user_home/$path"
    if [ -L "$destination" ]; then
      attach_err "HOME destination parent symlink escapes the canonical HOME safety boundary: $destination"
      return "$TRELLIS_EX_STATE"
    fi
    if [ -e "$destination" ]; then
      [ -d "$destination" ] || {
        attach_err "user attachment parent is not a directory: $destination"
        return "$TRELLIS_EX_CONFLICT"
      }
      if ! printf '%s\n' "$owned_parents" | jq -e --arg destination "$destination" \
        'index($destination) != null' >/dev/null 2>&1; then
        continue
      fi
    fi
    parents="$(trellis_jq -cn --argjson parents "$parents" --arg destination "$destination" \
      '$parents + [{destination:$destination,kind:"parent"}]')" || return "$TRELLIS_EX_STATE"
  done <<< "$paths"
  printf '%s\n' "$parents"
}

attach_user_json_render_plan() (
  local payload="$1" record="$2" base_entry="${3:-null}" adopt="${4:-false}" allow_owned="${5:-false}" template destination mode source
  local template_file before_file after_file detail before_exists=false before_hash before64 before_mode=null
  local after_hash after64 after_mode owned created artifact render encoded prior_owned context='' merge_operation=merge
  local render_before_hash render_before64
  template="$(printf '%s\n' "$record" | jq -r '.template')" || return "$TRELLIS_EX_STATE"
  destination="$(printf '%s\n' "$record" | jq -r '.destination')" || return "$TRELLIS_EX_STATE"
  mode="$(printf '%s\n' "$record" | jq -r '.mode')" || return "$TRELLIS_EX_STATE"
  source="$payload/$template"
  _attachment_canonical_file "$source" || return "$TRELLIS_EX_STATE"
  jq -e 'type == "object"' "$source" >/dev/null 2>&1 || {
    attach_err "explicit-json template must be a JSON object: $template"
    return "$TRELLIS_EX_STATE"
  }
  template_file="$(mktemp "${TMPDIR:-/tmp}/trellis.user-render.template.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  before_file="$(mktemp "${TMPDIR:-/tmp}/trellis.user-render.before.XXXXXX")" || {
    rm -f "$template_file"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  after_file="$(mktemp "${TMPDIR:-/tmp}/trellis.user-render.after.XXXXXX")" || {
    rm -f "$template_file" "$before_file"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  trap 'rm -f "$template_file" "$before_file" "$after_file"' EXIT
  if jq -e 'any(.. | strings; contains("__TRELLIS_"))' "$source" >/dev/null; then
    context="$(attachment_contextual_render_context "$TRELLIS_HOME")" || return "$?"
  fi
  attach_contextual_template_render "$source" "$template" "$context" "$HOME" > "$template_file" || return "$?"
  if [ "$base_entry" != null ]; then
    before_exists="$(printf '%s\n' "$base_entry" | jq -r '.result_exists')" || return "$TRELLIS_EX_STATE"
    if [ "$before_exists" = true ]; then
      encoded="$(printf '%s\n' "$base_entry" | jq -r '.result_base64')" || return "$TRELLIS_EX_STATE"
      attach_decode_base64 "$encoded" > "$before_file" || return "$TRELLIS_EX_STATE"
      before_mode="$(printf '%s\n' "$base_entry" | jq -r '.result_mode')" || return "$TRELLIS_EX_STATE"
    else
      printf '{}\n' > "$before_file" || return "$TRELLIS_EX_UNAVAILABLE"
    fi
  elif [ -e "$destination" ] || [ -L "$destination" ]; then
    [ -f "$destination" ] && [ ! -L "$destination" ] || {
      attach_err "explicit-json destination is not a regular file: $destination"
      return "$TRELLIS_EX_CONFLICT"
    }
    jq -e 'type == "object"' "$destination" >/dev/null 2>&1 || {
      attach_err "explicit-json destination must be a JSON object: $destination"
      return "$TRELLIS_EX_CONFLICT"
    }
    cp "$destination" "$before_file" || return "$TRELLIS_EX_UNAVAILABLE"
    before_exists=true
    before_mode="$(attach_mode_json "$destination")" || return "$?"
  else
    printf '{}\n' > "$before_file" || return "$TRELLIS_EX_UNAVAILABLE"
  fi
  after_mode="$mode"
  before_hash="$(if [ "$before_exists" = true ]; then attach_sha_file "$before_file"; else attach_sha_text ''; fi)" || return "$?"
  before64="$(if [ "$before_exists" = true ]; then attach_base64_file "$before_file"; else printf ''; fi)" || return "$?"
  prior_owned="$(printf '%s\n' "$base_entry" | jq -c '.owned_keys // []')" || return "$TRELLIS_EX_STATE"
  if [ "$allow_owned" = true ]; then
    merge_operation='merge-base'
    # Relink receives an already inverse-merged simulated base. Only old owned
    # positions that existed before the original attach can remain in it.
    prior_owned="$(jq -c --argjson keys "$prior_owned" '
      def exists_at($v; $p): reduce $p[] as $k ({v:$v,ok:true};
        if .ok and (.v | type) == "object" and (.v | has($k))
        then .v = .v[$k] else .ok = false end) | .ok;
      . as $base | [$keys[] | select(exists_at($base; .path))]
    ' "$before_file")" || return "$TRELLIS_EX_STATE"
  else
    prior_owned='[]'
  fi
  if [ "$allow_owned" = true ] && [ "$(printf '%s\n' "$base_entry" | jq -r '.original_before_exists // false')" = true ]; then
    attach_decode_base64 "$(printf '%s\n' "$base_entry" | jq -r '.original_before_base64')" > "$after_file" || return "$TRELLIS_EX_STATE"
  else
    printf '{}\n' > "$after_file" || return "$TRELLIS_EX_UNAVAILABLE"
  fi
  detail="$(settings_owned_json "$merge_operation" "$before_file" "$prior_owned" "$template_file" "$after_file" '[]' "$adopt")" || {
    attach_err "explicit-json template overlaps operator-owned keys: $destination"
    return "$TRELLIS_EX_CONFLICT"
  }
  render_before_hash="$before_hash"
  render_before64="$before64"
  if [ "$merge_operation" = merge-base ]; then
    # Publication still CASes against the unsanitized simulated base above.
    # Only the future render restoration snapshot drops changed owned values;
    # otherwise a later relink could resurrect an adopted canonical prefix.
    printf '%s\n' "$detail" | jq -S '.before' > "$before_file" || return "$TRELLIS_EX_STATE"
    render_before_hash="$(if [ "$before_exists" = true ]; then attach_sha_file "$before_file"; else attach_sha_text ''; fi)" || return "$?"
    render_before64="$(if [ "$before_exists" = true ]; then attach_base64_file "$before_file"; else printf ''; fi)" || return "$?"
  fi
  printf '%s\n' "$detail" | jq -S '.after' > "$after_file" || return "$TRELLIS_EX_STATE"
  after_hash="$(attach_sha_file "$after_file")" || return "$?"
  after64="$(attach_base64_file "$after_file")" || return "$?"
  owned="$(printf '%s\n' "$detail" | jq -cS '.owned_keys')" || return "$TRELLIS_EX_STATE"
  created="$(printf '%s\n' "$detail" | jq -cS '.created_paths')" || return "$TRELLIS_EX_STATE"
  artifact="$(trellis_jq -cn --arg destination "$destination" --arg sha "$after_hash" --arg content "$after64" \
    --arg mode "$after_mode" --arg before_hash "$before_hash" --arg before64 "$before64" \
    --argjson before_exists "$before_exists" --arg before_mode "$before_mode" '
      {destination:$destination,kind:"file",content_base64:$content,sha256:$sha,mode:$mode}
      + (if $before_exists
         then {replace:{before_base64:$before64,before_mode:$before_mode,before_sha256:$before_hash}}
         else {} end)
    ')" || return "$TRELLIS_EX_STATE"
  render="$(trellis_jq -cn --arg destination "$destination" --arg mode "$after_mode" \
    --arg before_hash "$render_before_hash" --arg before64 "$render_before64" --arg after_hash "$after_hash" \
    --arg after64 "$after64" --argjson before_exists "$before_exists" --arg before_mode "$before_mode" \
    --argjson owned "$owned" --argjson created "$created" '
      {
        destination:$destination,merge:"explicit-json",mode:$mode,
        before_exists:$before_exists,before_sha256:$before_hash,before_base64:$before64,
        before_mode:(if $before_exists then $before_mode else null end),
        after_sha256:$after_hash,after_base64:$after64,after_mode:$mode,
        owned_keys:$owned,created_paths:$created
      }
    ')" || return "$TRELLIS_EX_STATE"
  trellis_jq -cn --argjson artifact "$artifact" --argjson render "$render" \
    '{artifact:$artifact,render:$render}'
)

attach_user_render_artifacts() {
  local payload="$1" surfaces="$2" base_map="${3:-[]}" adopt="${4:-false}" allow_owned="${5:-false}"
  local record merge template destination mode source hash result base_entry
  local artifacts='[]' renders='[]'
  while IFS= read -r record; do
    merge="$(printf '%s\n' "$record" | jq -r '.merge')" || return "$TRELLIS_EX_STATE"
    template="$(printf '%s\n' "$record" | jq -r '.template')" || return "$TRELLIS_EX_STATE"
    destination="$(printf '%s\n' "$record" | jq -r '.destination')" || return "$TRELLIS_EX_STATE"
    mode="$(printf '%s\n' "$record" | jq -r '.mode')" || return "$TRELLIS_EX_STATE"
    base_entry="$(printf '%s\n' "$base_map" | jq -c --arg destination "$destination" \
      '[.[] | select(.destination == $destination)][0] // null')" || return "$TRELLIS_EX_STATE"
    case "$merge" in
      replace)
        source="$payload/$template"
        _attachment_canonical_file "$source" || return "$TRELLIS_EX_STATE"
        [ "$base_entry" = null ] || return "$TRELLIS_EX_STATE"
        if { [ -e "$destination" ] || [ -L "$destination" ]; } &&
           [ "$adopt" != true ] && [ "$allow_owned" != true ]; then
          attach_err "unowned user render destination conflicts: $destination"
          return "$TRELLIS_EX_CONFLICT"
        fi
        hash="$(attach_sha_file "$source")" || return "$?"
        artifacts="$(trellis_jq -cn --argjson current "$artifacts" --arg destination "$destination" \
          --arg source "$source" --arg hash "$hash" --arg mode "$mode" \
          '$current + [{destination:$destination,kind:"file",source:$source,sha256:$hash,mode:$mode}]')" ||
          return "$TRELLIS_EX_STATE"
        ;;
      explicit-json)
        result="$(attach_user_json_render_plan "$payload" "$record" "$base_entry" "$adopt" "$allow_owned")" || return "$?"
        artifacts="$(printf '%s\n' "$result" | trellis_jq -c --argjson current "$artifacts" \
          '$current + [.artifact]')" || return "$TRELLIS_EX_STATE"
        renders="$(printf '%s\n' "$result" | trellis_jq -c --argjson current "$renders" \
          '$current + [.render]')" || return "$TRELLIS_EX_STATE"
        ;;
      *) return "$TRELLIS_EX_STATE" ;;
    esac
  done < <(printf '%s\n' "$surfaces" | jq -c '.artifacts[] | select(.kind == "render")')
  trellis_jq -cn --argjson artifacts "$artifacts" --argjson renders "$renders" \
    '{artifacts:$artifacts,renders:$renders}'
}

attach_user_mark_identical_plan() {
  local plan="$1" index=0 total artifact destination kind target actual expected mode target_mode content record state_key
  total="$(printf '%s\n' "$plan" | jq '.artifacts | length')" || return "$TRELLIS_EX_STATE"
  while [ "$index" -lt "$total" ]; do
    artifact="$(printf '%s\n' "$plan" | jq -c --argjson index "$index" '.artifacts[$index]')" ||
      return "$TRELLIS_EX_STATE"
    destination="$(printf '%s\n' "$artifact" | jq -r '.destination')" || return "$TRELLIS_EX_STATE"
    kind="$(printf '%s\n' "$artifact" | jq -r '.kind')" || return "$TRELLIS_EX_STATE"
    if [ "$kind" = parent ] || { [ ! -e "$destination" ] && [ ! -L "$destination" ]; } ||
       printf '%s\n' "$artifact" | jq -e 'has("replace")' >/dev/null 2>&1; then
      index=$((index + 1))
      continue
    fi
    case "$kind" in
      symlink)
        target="$(printf '%s\n' "$artifact" | jq -r '.target')" || return "$TRELLIS_EX_STATE"
        if [ -L "$destination" ]; then
          _attachment_symlink_matches "$destination" "$target" || {
            attach_err "user destination is not target-identical for adoption: $destination"
            return "$TRELLIS_EX_CONFLICT"
          }
          record="$(jq -cn --arg target "$target" '{before_target:$target}')" ||
            return "$TRELLIS_EX_STATE"
          state_key=restore
        elif [ -f "$destination" ] && [ ! -L "$destination" ] &&
             [ -f "$target" ] && [ ! -L "$target" ]; then
          expected="$(attach_sha_file "$target")" || return "$?"
          actual="$(attach_sha_file "$destination")" || return "$?"
          mode="$(attach_mode_json "$destination")" || return "$?"
          target_mode="$(attach_mode_json "$target")" || return "$?"
          [ "$actual" = "$expected" ] && [ "$mode" = "$target_mode" ] || {
            attach_err "user destination is not byte/mode-identical for adoption: $destination"
            return "$TRELLIS_EX_CONFLICT"
          }
          content="$(attach_base64_file "$destination")" || return "$?"
          record="$(trellis_jq -cn --arg content "$content" --arg mode "$mode" --arg sha "$actual" \
            '{before_base64:$content,before_mode:$mode,before_sha256:$sha}')" ||
            return "$TRELLIS_EX_STATE"
          state_key=replace
        elif [ -d "$destination" ] && [ ! -L "$destination" ] &&
             [ -d "$target" ] && [ ! -L "$target" ]; then
          attach_err "cannot safely adopt a directory without a restorable directory snapshot: $destination"
          return "$TRELLIS_EX_CONFLICT"
        else
          attach_err "user destination is not target-identical for adoption: $destination"
          return "$TRELLIS_EX_CONFLICT"
        fi
        ;;
      file)
        [ -f "$destination" ] && [ ! -L "$destination" ] || {
          attach_err "user destination is not a regular file for adoption: $destination"
          return "$TRELLIS_EX_CONFLICT"
        }
        expected="$(printf '%s\n' "$artifact" | jq -r '.sha256')" || return "$TRELLIS_EX_STATE"
        actual="$(attach_sha_file "$destination")" || return "$?"
        mode="$(printf '%s\n' "$artifact" | jq -r '.mode')" || return "$TRELLIS_EX_STATE"
        [ "$actual" = "$expected" ] && _attachment_mode_matches "$destination" "$mode" || {
          attach_err "user destination is not byte/mode-identical for adoption: $destination"
          return "$TRELLIS_EX_CONFLICT"
        }
        content="$(attach_base64_file "$destination")" || return "$?"
        record="$(trellis_jq -cn --arg content "$content" --arg mode "$mode" --arg sha "$actual" \
          '{before_base64:$content,before_mode:$mode,before_sha256:$sha}')" ||
          return "$TRELLIS_EX_STATE"
        state_key=restore
        ;;
      *) return "$TRELLIS_EX_STATE" ;;
    esac
    plan="$(printf '%s\n' "$plan" | trellis_jq -cS --argjson index "$index" --arg state "$state_key" \
      --argjson record "$record" '.artifacts[$index][$state] = $record')" || return "$TRELLIS_EX_STATE"
    index=$((index + 1))
  done
  printf '%s\n' "$plan"
}

attach_user_carry_restore() {
  local plan="$1" owner="$2" incompatible
  incompatible="$(trellis_jq -rn --argjson plan "$plan" --argjson owner "$owner" '
    [$plan.artifacts[] as $artifact
      | $owner.artifacts[]
      | select(.destination == $artifact.destination and has("restore"))
      | select(
          ($artifact.kind == "file" and (.restore | has("before_target")))
          or ($artifact.kind == "symlink" and (.restore | has("before_base64")))
        )
      | $artifact.destination][0] // empty
  ')" || return "$TRELLIS_EX_STATE"
  if [ -n "$incompatible" ]; then
    attach_err "cannot preserve adopted restore state across managed kind change: $incompatible"
    return "$TRELLIS_EX_CONFLICT"
  fi
  trellis_jq -cnS --argjson plan "$plan" --argjson owner "$owner" '
    $plan
    | .artifacts |= map(
        . as $artifact
        | ([$owner.artifacts[]
            | select(
                .destination == $artifact.destination
                and has("restore")
                and (
                  ($artifact.kind == "file" and (.restore | has("before_base64")))
                  or ($artifact.kind == "symlink" and (.restore | has("before_target")))
                )
              )][0].restore // null) as $restore
        | if $restore == null then . else .restore = $restore end
      )
  '
}

attach_user_plan_from_surfaces() {
  local user_home="$1" release="$2" attachment_id="$3" payload="$4" surfaces="$5" base_map="${6:-[]}" owned_parents="${7:-[]}"
  local adopt="${8:-false}" allow_owned="${9:-false}" leaves render_data render_artifacts renders parents artifacts plan
  leaves="$(printf '%s\n' "$surfaces" | jq -c '
    [.artifacts[]
      | select(.kind == "symlink")
      | {destination:.destination,kind:"symlink",source:.source,target:.target}]
  ')" || return "$TRELLIS_EX_STATE"
  render_data="$(attach_user_render_artifacts "$payload" "$surfaces" "$base_map" "$adopt" "$allow_owned")" || return "$?"
  render_artifacts="$(printf '%s\n' "$render_data" | jq -c '.artifacts')" || return "$TRELLIS_EX_STATE"
  renders="$(printf '%s\n' "$render_data" | jq -c '.renders')" || return "$TRELLIS_EX_STATE"
  leaves="$(trellis_jq -cn --argjson links "$leaves" --argjson rendered "$render_artifacts" \
    '$links + $rendered')" || return "$TRELLIS_EX_STATE"
  parents="$(attach_user_parent_artifacts "$user_home" "$leaves" "$owned_parents")" || return "$?"
  artifacts="$(trellis_jq -cn --argjson parents "$parents" --argjson leaves "$leaves" \
    '$parents + $leaves')" || return "$TRELLIS_EX_STATE"
  plan="$(trellis_jq -n -S --arg attachment "$attachment_id" --arg release "$release" --arg home "$user_home" \
    --argjson artifacts "$artifacts" --argjson renders "$renders" '
      {
        schema_version:1,surface:"user",status:"prepared",
        attachment_id:$attachment,release:$release,home_paths:[$home],
        artifacts:$artifacts,renders:$renders
      }
    ')" || return "$TRELLIS_EX_STATE"
  if [ "$adopt" = true ]; then
    attach_user_mark_identical_plan "$plan"
  else
    printf '%s\n' "$plan"
  fi
}

attach_existing_owner() {
  local home="$1" identity="$2" owner
  owner="$(_attachment_ownership_path "$home" "$(printf '%s\n' "$identity" | jq -r '.checkout_id')" "$(printf '%s\n' "$identity" | jq -r '.worktree_id')")"
  [ -f "$owner" ] && [ ! -L "$owner" ] || return "$TRELLIS_EX_UNAVAILABLE"
  printf '%s\n' "$owner"
}

attach_harnesses_from_owner() {
  jq -c '
    if .schema_version == 2 then
      (.harnesses | unique | sort)
    else
      (.artifacts + (.pre_existing // [])) as $owned
      | (any($owned[]; .path | startswith(".pi/"))) as $has_pi
      | [$owned[]
        | if (.path | startswith(".codex/")) then "codex"
          elif (.path | startswith(".pi/")) then "pi"
          elif .path | startswith(".claude/") then "claude"
          elif (($has_pi | not) and (.path == "AGENTS.md" or (.path | startswith(".agents/")))) then "codex"
          else empty end] | unique | sort
    end
  ' "$1"
}

attach_normalize_harnesses() (
  local harness
  for harness in "$@"; do
    [ "$harness" != user ] || {
      attach_err 'project --harness user is invalid; use the separate --user mode'
      return "$TRELLIS_EX_USAGE"
    }
  done
  _SURFACE_PLAN_HARNESSES=()
  surface_plan_normalize_harnesses "$@" || return "$?"
  jq -cn --args '$ARGS.positional' "${_SURFACE_PLAN_HARNESSES[@]+"${_SURFACE_PLAN_HARNESSES[@]}"}" || return "$TRELLIS_EX_STATE"
)
# These flags are intentionally undocumented: doctor and the attachment seeder
# use them to bind a repair to the exact registry rows they just diagnosed. A
# partial binding is unsafe because it could turn a later registry change into
# a mutation of a different checkout.
attach_expected_binding_build() {
  local fleet="$1" project_id="$2" root="$3" checkout_id="$4" worktree_id="$5"
  local attachment_id="$6" release="$7" harnesses="$8" normalized
  trellis_home_require_fleet_name "$fleet" || return "$?"
  local_registry_require_project_id "$project_id" || return "$?"
  local_registry_require_absolute_safe_path 'expected worktree root' "$root" || return "$?"
  local_registry_require_attachment_id "$attachment_id" || return "$?"
  release="$(local_registry_normalize_release "$release")" || return "$?"
  if [ -z "$release" ]; then
    attach_usage_error '--expected-release requires VERSION'
    return "$TRELLIS_EX_USAGE"
  fi
  if ! jq -en --arg checkout "$checkout_id" --arg worktree "$worktree_id" '
    ($checkout | test("^[a-f0-9]{64}$"))
    and ($worktree | test("^[a-f0-9]{64}$"))
  ' >/dev/null 2>&1; then
    attach_usage_error 'expected checkout and worktree IDs must be lowercase SHA-256 values'
    return "$TRELLIS_EX_USAGE"
  fi
  normalized="$(local_registry_normalize_harnesses "$harnesses")" || return "$?"
  if [ "$normalized" = '[]' ]; then
    attach_usage_error '--expected-harnesses-json must name at least one native harness'
    return "$TRELLIS_EX_USAGE"
  fi
  jq -cnS \
    --arg fleet "$fleet" --arg project_id "$project_id" --arg root "$root" \
    --arg checkout_id "$checkout_id" --arg worktree_id "$worktree_id" \
    --arg attachment_id "$attachment_id" --arg release "$release" \
    --argjson harnesses "$normalized" \
    '{fleet:$fleet,project_id:$project_id,root:$root,checkout_id:$checkout_id,
      worktree_id:$worktree_id,attachment_id:$attachment_id,release:$release,
      harnesses:$harnesses}'
}

attach_expected_donor_binding_build() {
  local fleet="$1" project_id="$2" root="$3" checkout_id="$4" worktree_id="$5"
  local attachment_id="$6" release="$7" harnesses="$8" donor
  [ -n "$attachment_id" ] || {
    attach_usage_error '--expected-donor-attachment-id requires a UUID'
    return "$TRELLIS_EX_USAGE"
  }
  donor="$(attach_expected_binding_build "$fleet" "$project_id" "$root" "$checkout_id" \
    "$worktree_id" "$attachment_id" "$release" "$harnesses")" || return "$?"
  printf '%s\n' "$donor"
}

attach_expected_binding_verify() {
  local home="$1" root="$2" identity="$3" expected="$4" donor="${5:-}"
  local donor_json=null state actual expected_actual rc candidate_worktree
  [ -n "$expected" ] || {
    [ -z "$donor" ] || {
      attach_err 'expected donor binding requires an expected target binding'
      return "$TRELLIS_EX_STATE"
    }
    return 0
  }
  [ -z "$donor" ] || donor_json="$donor"
  if ! printf '%s\n' "$identity" | jq -e --argjson expected "$expected" '
    .root == $expected.root
    and .checkout_id == $expected.checkout_id
    and .worktree_id == $expected.worktree_id
  ' >/dev/null 2>&1; then
    attach_err 'expected repair binding no longer matches the current Git worktree identity'
    return "$TRELLIS_EX_CONFLICT"
  fi
  # Per-row continuation reaches the apply path here. The whole-file strict
  # reader would abort on the first broken row anywhere in the registry, so one
  # unrelated identity_error row used to fail every healthy sibling's relink.
  # Read diagnostically instead, then apply the SAME strict validation to the
  # rows this call is about to bind: the target checkout and worktree (and the
  # donor pair when repairing from one). Those rows keep failing class 4/5
  # exactly as `local_registry_validate_available_identities` would have made
  # them; no other row's state is consulted. Both call sites in relink run under
  # the held checkout lock, so the lock-time re-check is as strict as before.
  if [ "$#" -eq 6 ]; then
    # Only the lock-holding donor transaction passes its freshly captured,
    # change-checked diagnostic state. Other callers always perform a new read.
    state="$6"
  else
    state="$(local_registry_read_diagnostic_state "$home")"
    rc=$?
    if [ "$rc" -ne 0 ]; then
      attach_err 'could not re-read local registry state for the expected repair binding'
      return "$rc"
    fi
  fi
  local_registry_validate_bound_row_identity "$state" \
    "$(printf '%s\n' "$identity" | jq -r '.checkout_id')" \
    "$(printf '%s\n' "$identity" | jq -r '.worktree_id')"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    attach_err 'expected repair binding target row failed strict local registry identity validation'
    return "$rc"
  fi
  # {"candidates":[...]}: a seed's registry-ordered donor candidates. The
  # donor transaction admits one of them; until then each candidate row gets
  # the donor row's strict identity validation and the target may be new.
  if [ "$donor_json" != null ] && printf '%s\n' "$donor_json" | jq -e 'has("candidates")' >/dev/null 2>&1; then
    # Stage B item 3: the whole candidate set in one validation (batch
    # classifier first, scalar for its misses), same refusal and status.
    local -a candidate_worktrees=()
    while IFS= read -r candidate_worktree; do
      candidate_worktrees+=("$candidate_worktree")
    done < <(printf '%s\n' "$donor_json" | jq -r '.candidates[].worktree_id')
    local_registry_validate_bound_rows "$state" "$(printf '%s\n' "$identity" | jq -r '.checkout_id')" \
      "${candidate_worktrees[@]+"${candidate_worktrees[@]}"}"
    rc=$?
    if [ "$rc" -ne 0 ]; then
      attach_err 'expected donor repair binding row failed strict local registry identity validation'
      return "$rc"
    fi
  elif [ "$donor_json" != null ]; then
    local_registry_validate_bound_row_identity "$state" \
      "$(printf '%s\n' "$donor_json" | jq -r '.checkout_id')" \
      "$(printf '%s\n' "$donor_json" | jq -r '.worktree_id')"
    rc=$?
    if [ "$rc" -ne 0 ]; then
      attach_err 'expected donor repair binding row failed strict local registry identity validation'
      return "$rc"
    fi
  fi
  if [ "$donor_json" = null ]; then
    expected_actual="$expected"
  elif printf '%s\n' "$donor_json" | jq -e 'has("candidates")' >/dev/null 2>&1; then
    expected_actual="$(jq -cnS --argjson target "$expected" '{target:$target}')" || return "$TRELLIS_EX_STATE"
  else
    expected_actual="$(jq -cnS --argjson target "$expected" --argjson donor "$donor_json" \
      '{target:$target,donor:$donor}')" || return "$TRELLIS_EX_STATE"
  fi
  actual="$(printf '%s\n' "$state" | jq -cS \
    --arg checkout "$(printf '%s\n' "$identity" | jq -r '.checkout_id')" \
    --arg worktree "$(printf '%s\n' "$identity" | jq -r '.worktree_id')" \
    --arg root "$root" --argjson donor "$donor_json" '
      [.projects | to_entries[] as $project
       | $project.value as $record
       | select($record.status == "active")
       | select(($record.metadata.legacy.blacklisted // false) == false)
       | select((($record.unavailable_roots // []) | index($root)) == null)
       | ($record.checkouts[$checkout] // null) as $checkout_record
       | select($checkout_record != null)
       | ($checkout_record.worktrees[$worktree] // null) as $worktree_record
       | (if $donor == null then
            select($worktree_record != null and $worktree_record.root == $root)
            | {fleet:$record.fleet,project_id:$record.project_id,root:$worktree_record.root,
               checkout_id:$checkout,worktree_id:$worktree,
               attachment_id:($worktree_record.attachment_id // ""),
               release:$checkout_record.release,
               harnesses:($checkout_record.harnesses | unique | sort)}
          else
            select($worktree_record == null
                   or ($worktree_record.root == $root
                       and ($worktree_record.attachment_id // "") == ""))
            | {fleet:$record.fleet,project_id:$record.project_id,root:$root,
               checkout_id:$checkout,worktree_id:$worktree,attachment_id:"",
               release:$checkout_record.release,
               harnesses:($checkout_record.harnesses | unique | sort)}
          end) as $target
       | if $donor == null then
           $target
         elif ($donor | has("candidates")) then
           {target:$target}
         else
           ($donor.root) as $donor_root
           | ($donor.checkout_id) as $donor_checkout
           | ($donor.worktree_id) as $donor_worktree
           | ($record.checkouts[$donor_checkout] // null) as $donor_checkout_record
           | select($donor_checkout_record != null)
           | ($donor_checkout_record.worktrees[$donor_worktree] // null) as $donor_worktree_record
           | select($donor_worktree_record != null and $donor_worktree_record.root == $donor_root)
           | select((($record.unavailable_roots // []) | index($donor_root)) == null)
           | {target:$target,
              donor:{fleet:$record.fleet,project_id:$record.project_id,root:$donor_worktree_record.root,
                     checkout_id:$donor_checkout,worktree_id:$donor_worktree,
                     attachment_id:($donor_worktree_record.attachment_id // ""),
                     release:$donor_checkout_record.release,
                     harnesses:($donor_checkout_record.harnesses | unique | sort)}}
         end]
      | if length == 1 then .[0] else null end
    ' 2>/dev/null)" || {
      attach_err 'could not normalize the current registry row for the expected repair binding'
      return "$TRELLIS_EX_STATE"
    }
  if [ "$actual" != "$expected_actual" ]; then
    if [ "$donor_json" = null ]; then
      attach_err 'expected repair binding no longer exactly matches the active local registry row'
    else
      attach_err 'expected repair target or donor binding no longer exactly matches active local registry rows'
    fi
    return "$TRELLIS_EX_CONFLICT"
  fi
}
attach_expected_donor_verify_artifacts() {
  local home="$1" donor="$2" donor_root donor_identity owner release payload rc
  local owner_sha256 owner_sha256_after render_context toolchain_path
  [ -n "$donor" ] || return 0
  donor_root="$(printf '%s\n' "$donor" | jq -r '.root')" || return "$TRELLIS_EX_STATE"
  donor_identity="$(local_registry_identity_for_root "$donor_root")" || {
    attach_err 'expected donor worktree identity is no longer available'
    return "$TRELLIS_EX_CONFLICT"
  }
  if ! printf '%s\n' "$donor_identity" | jq -e --argjson donor "$donor" '
    .root == $donor.root
    and .checkout_id == $donor.checkout_id
    and .worktree_id == $donor.worktree_id
  ' >/dev/null 2>&1; then
    attach_err 'expected donor worktree identity no longer matches its repair binding'
    return "$TRELLIS_EX_CONFLICT"
  fi
  owner="$(_attachment_ownership_path "$home" \
    "$(printf '%s\n' "$donor" | jq -r '.checkout_id')" \
    "$(printf '%s\n' "$donor" | jq -r '.worktree_id')")"
  [ -f "$owner" ] && [ ! -L "$owner" ] || {
    attach_err 'expected donor attachment owner is no longer available'
    return "$TRELLIS_EX_CONFLICT"
  }
  owner_sha256="$(_attachment_hash "$owner")" || return "$TRELLIS_EX_CONFLICT"
  attachment_verify "$home" "$owner" >/dev/null
  rc=$?
  if [ "$rc" -ne 0 ]; then
    attach_err 'expected donor attachment artifacts are no longer exact'
    return "$TRELLIS_EX_CONFLICT"
  fi
  attach_expected_binding_owner_matches "$owner" "$donor" || return "$?"
  release="$(printf '%s\n' "$donor" | jq -r '.release')" || return "$TRELLIS_EX_STATE"
  attach_locate_release "$home" "$release" || return "$?"
  payload="$_ATTACH_LOCATED_RELEASE/payload"
  if ! jq -e --argjson donor "$donor" --arg payload "$payload" '
    .status == "committed"
    and .fleet == $donor.fleet
    and .project_id == $donor.project_id
    and .checkout_id == $donor.checkout_id
    and .worktree_id == $donor.worktree_id
    and .attachment_id == $donor.attachment_id
    and .project_root == $donor.root
    and .worktree_root == $donor.root
    and .release == $donor.release
    and ([.artifacts[]
          | select(.path == ".trellis/runtime"
                   and .kind == "symlink"
                   and .target == $payload)] | length) == 1
  ' "$owner" >/dev/null 2>&1; then
    attach_err 'expected donor owner no longer matches its runtime release binding'
    return "$TRELLIS_EX_CONFLICT"
  fi
  render_context="$(jq -cS '.render_context // null' "$owner")" || return "$TRELLIS_EX_CONFLICT"
  toolchain_path="$(jq -cS '.toolchain_path // null' "$owner")" || return "$TRELLIS_EX_CONFLICT"
  owner_sha256_after="$(_attachment_hash "$owner")" || return "$TRELLIS_EX_CONFLICT"
  if [ "$owner_sha256" != "$owner_sha256_after" ]; then
    attach_err 'expected donor owner changed during artifact verification'
    return "$TRELLIS_EX_CONFLICT"
  fi
  trellis_jq -cnS --arg owner_sha256 "$owner_sha256" --argjson render_context "$render_context" \
    --argjson toolchain_path "$toolchain_path" \
    '{owner_sha256:$owner_sha256,render_context:$render_context,toolchain_path:$toolchain_path}'
}

# Spec 055 R2.4: the forwarded caller PATH -- or the ambient PATH, only when no
# caller PATH was forwarded -- resolved through the shared resolver. Relative,
# unsafe and non-canonical entries are refused as before. A control-only PATH,
# before or after resolution, is refused: it cannot run a project's gates.
attach_caller_toolchain_resolve() {
  local remedy="$1" root="${2:-}" source="" log="" resolved="" offender="" pinned_node=""
  if [ "${TRELLIS_ATTACH_CALLER_PATH+set}" = set ]; then
    source="$TRELLIS_ATTACH_CALLER_PATH"
  else
    source="${PATH-}"
  fi
  if trellis_toolchain_control_only "$source"; then
    attach_err "caller toolchain PATH is the sanitized control PATH; run $remedy from your shell"
    return "$TRELLIS_EX_UNAVAILABLE"
  fi
  if [ -n "$root" ] && [ -d "$root" ]; then
    local pkg_spec="" nvm_root="${NVM_DIR:-${HOME:-}/.nvm}/versions/node" perl_bin="/usr/bin/perl"
    [ -x "$perl_bin" ] || perl_bin="$(command -v perl 2>/dev/null)" || perl_bin=""
    if [ -f "$root/package.json" ] && [ ! -L "$root/package.json" ]; then
      pkg_spec="$(jq -r '.engines.node // empty' "$root/package.json" 2>/dev/null)" || pkg_spec=""
    fi
    if [ -n "$perl_bin" ]; then
      pinned_node="$("$perl_bin" -e '
        use strict; use warnings;
        my ($root, $cur_path, $pkg_spec, $nvm_root) = @ARGV;
        my $spec = "";
        for my $fn ("$root/.nvmrc", "$root/.node-version") {
          next if -l $fn || !-f $fn;
          if (open my $fh, "<", $fn) {
            while (my $ln = <$fh>) {
              $ln =~ s/#.*$//; $ln =~ s/^\s+|\s+$//g;
              if (length $ln) { $spec = $ln; last; }
            }
            close $fh;
          }
          last if length $spec;
        }
        $spec = $pkg_spec if !length($spec) && defined($pkg_spec);
        $spec =~ s/^\s+|\s+$//g;
        exit 1 unless length $spec;
        sub parse_ver {
          my ($s) = @_;
          return undef unless defined $s && $s =~ /^\s*v?(\d+)(?:\.(\d+))?(?:\.(\d+))?(?:[-+].*)?\s*$/;
          return [int($1), defined($2) ? int($2) : 0, defined($3) ? int($3) : 0];
        }
        sub cmp_ver {
          my ($a, $b) = @_;
          return ($a->[0] <=> $b->[0]) || ($a->[1] <=> $b->[1]) || ($a->[2] <=> $b->[2]);
        }
        sub clause_ok {
          my ($v, $c) = @_;
          $c =~ s/^\s+|\s+$//g;
          return 1 if $c eq "" || $c eq "*" || lc($c) eq "x" || lc($c) eq "node" || lc($c) eq "stable" || lc($c) eq "current";
          if (lc($c) =~ /^lts\/(\*|[a-z0-9_-]+)$/) {
            my %lts = ("*" => 26, "lithium" => 26, "jod" => 24, "iron" => 20, "hydrogen" => 18);
            return exists($lts{lc($1)}) ? ($v->[0] == $lts{lc($1)}) : 0;
          }
          if ($c =~ /^(>=|<=|>|<|=)\s*v?(\d+)(?:\.(\d+|x|\*))?(?:\.(\d+|x|\*))?(?:[-+].*)?$/i) {
            my ($op, $rM, $rm, $rp) = ($1, int($2), $3, $4);
            my $hm = defined($rm) && $rm =~ /^\d+$/;
            my $hp = defined($rp) && $rp =~ /^\d+$/;
            my $m = $hm ? int($rm) : 0;
            my $p = $hp ? int($rp) : 0;
            return ($v->[0] == $rM && (!$hm || $v->[1] == $m) && (!$hp || $v->[2] == $p)) if $op eq "=";
            return ($op eq "<=" ? ($v->[0] <= $rM) : ($v->[0] > $rM)) if !$hm && ($op eq "<=" || $op eq ">");
            return ($op eq "<=" ? (cmp_ver($v, [$rM, $m + 1, 0]) < 0) : (cmp_ver($v, [$rM, $m + 1, 0]) >= 0)) if $hm && !$hp && ($op eq "<=" || $op eq ">");
            my $c2 = cmp_ver($v, [$rM, $m, $p]);
            return $c2 >= 0 if $op eq ">=";
            return $c2 <= 0 if $op eq "<=";
            return $c2 > 0  if $op eq ">";
            return $c2 < 0  if $op eq "<";
          }
          if ($c =~ /^\^\s*v?(\d+)(?:\.(\d+|x|\*))?(?:\.(\d+|x|\*))?(?:[-+].*)?$/i) {
            my ($M, $rm, $rp) = (int($1), $2, $3);
            my $hm = defined($rm) && $rm =~ /^\d+$/;
            my $hp = defined($rp) && $rp =~ /^\d+$/;
            my $m = $hm ? int($rm) : 0;
            my $p = $hp ? int($rp) : 0;
            my $lo = [$M, $m, $p];
            my $hi = $M > 0 ? [$M + 1, 0, 0] : ($hm && $m > 0 ? [0, $m + 1, 0] : ($hp ? [0, 0, $p + 1] : [1, 0, 0]));
            return cmp_ver($v, $lo) >= 0 && cmp_ver($v, $hi) < 0;
          }
          if ($c =~ /^~\s*v?(\d+)(?:\.(\d+|x|\*))?(?:\.(\d+|x|\*))?(?:[-+].*)?$/i) {
            my ($M, $rm, $rp) = (int($1), $2, $3);
            my $hm = defined($rm) && $rm =~ /^\d+$/;
            my $p = (defined($rp) && $rp =~ /^\d+$/) ? int($rp) : 0;
            my $lo = [$M, $hm ? int($rm) : 0, $p];
            my $hi = $hm ? [$M, int($rm) + 1, 0] : [$M + 1, 0, 0];
            return cmp_ver($v, $lo) >= 0 && cmp_ver($v, $hi) < 0;
          }
          if ($c =~ /^v?(\d+)(?:\.(\d+|x|\*))?(?:\.(\d+|x|\*))?(?:[-+].*)?$/i) {
            my ($M, $rm, $rp) = (int($1), $2, $3);
            my $hm = defined($rm) && $rm =~ /^\d+$/;
            my $hp = defined($rp) && $rp =~ /^\d+$/;
            return $v->[0] == $M && (!$hm || $v->[1] == int($rm)) && (!$hp || $v->[2] == int($rp));
          }
          return 0;
        }
        sub constraint_ok {
          my ($v, $s) = @_;
          for my $alt (split /\|\|/, $s) {
            $alt =~ s/^\s+|\s+$//g;
            return 1 if $alt eq "";
            $alt =~ s/v?(\d+(?:\.\d+){0,2})\s+-\s+v?(\d+(?:\.\d+){0,2})/>=$1 <=$2/ig;
            $alt =~ s/([><=~^])\s+/$1/g;
            my @parts = grep { length } split /\s+/, $alt;
            my $ok = 1;
            for my $p (@parts) { if (!clause_ok($v, $p)) { $ok = 0; last; } }
            return 1 if $ok;
          }
          return 0;
        }
        for my $d (split /:/, ($cur_path // "")) {
          next unless length($d) && -x "$d/node" && !-d "$d/node";
          my $out = `"\Q$d/node\E" -v 2>/dev/null`;
          my $v = parse_ver($out);
          exit 1 if $v && constraint_ok($v, $spec);
          last;
        }
        exit 1 unless defined($nvm_root) && -d $nvm_root;
        opendir(my $dh, $nvm_root) or exit 1;
        my @cands;
        while (my $e = readdir($dh)) {
          next if $e =~ /^\./;
          my $bin = "$nvm_root/$e/bin";
          next unless -d $bin && -x "$bin/node" && !-d "$bin/node";
          my $v = parse_ver($e);
          push @cands, [$v, $bin] if $v && constraint_ok($v, $spec);
        }
        closedir($dh);
        @cands = sort { cmp_ver($b->[0], $a->[0]) } @cands;
        exit 1 unless @cands;
        print $cands[0][1];
      ' "$root" "$source" "$pkg_spec" "$nvm_root" 2>/dev/null)" || pinned_node=""
    fi
    if [ -n "$pinned_node" ]; then
      source="$pinned_node:$source"
    fi
  fi
  log="$(mktemp "${TMPDIR:-/tmp}/trellis.toolchain.resolve.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  resolved="$(_attachment_toolchain_path_resolve "$source" 2>"$log")" || {
    offender="$(sed -n '1p' "$log" 2>/dev/null)"
    rm -f "$log"
    if [ -n "$offender" ]; then
      attach_err "caller toolchain PATH contains an unavailable or unsafe entry: $offender; fix PATH and re-run attach"
    else
      attach_err 'caller toolchain PATH contains an unavailable or unsafe entry; fix PATH and re-run attach'
    fi
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  if [ -s "$log" ]; then
    cat "$log" >&2
  fi
  rm -f "$log"
  if trellis_toolchain_control_only "$(printf '%s\n' "$resolved" | jq -r 'join(":")')"; then
    attach_err "caller toolchain PATH resolves to the sanitized control PATH; run $remedy from your shell"
    return "$TRELLIS_EX_UNAVAILABLE"
  fi
  printf '%s\n' "$resolved"
}

# Spec 055 R2.3: a worktree seeded from a verified donor records the donor's
# toolchain, re-validated through the same resolver, and never reads the
# ambient PATH. A control-only donor toolchain is still copied, with one
# warning, so the worktree is attached; the gate then refuses its pushes until
# the record is refreshed, which covers the unattended case.
attach_donor_toolchain_resolve() {
  local root="$1" snapshot="$2" joined="" log="" resolved="" offender=""
  joined="$(printf '%s\n' "$snapshot" | jq -er '
    if (.toolchain_path | type) == "array" and (.toolchain_path | length) > 0
    then .toolchain_path | join(":")
    else error("no recorded toolchain")
    end' 2>/dev/null)" || {
    attach_err "expected donor has no recorded toolchain PATH; run trellis attach $root from your shell"
    return "$TRELLIS_EX_CONFLICT"
  }
  log="$(mktemp "${TMPDIR:-/tmp}/trellis.toolchain.resolve.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  resolved="$(_attachment_toolchain_path_resolve "$joined" 2>"$log")" || {
    offender="$(sed -n '1p' "$log" 2>/dev/null)"
    rm -f "$log"
    attach_err "expected donor toolchain PATH contains an unavailable or unsafe entry: ${offender:-unknown}; run trellis attach $root from your shell"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  if [ -s "$log" ]; then
    cat "$log" >&2
  fi
  rm -f "$log"
  if trellis_toolchain_control_only "$(printf '%s\n' "$resolved" | jq -r 'join(":")')"; then
    attach_err "warning: the donor toolchain is the sanitized control PATH; pushes from $root are refused until you run trellis attach --refresh-toolchain $root"
  fi
  printf '%s\n' "$resolved"
}

attach_expected_binding_test_barrier() {
  local barrier="${ATTACHMENT_TEST_EXPECTED_BINDING_BARRIER_DIR:-}"
  [ -n "$barrier" ] || return 0
  [ -d "$barrier" ] && [ ! -L "$barrier" ] || {
    attach_err 'expected binding test barrier directory is unavailable or unsafe'
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  : > "$barrier/entered" || return "$TRELLIS_EX_UNAVAILABLE"
  while [ ! -e "$barrier/release" ]; do
    sleep 0.01
  done
}

attach_expected_binding_matches_selection() {
  local expected="$1" fleet="$2" project_id="$3" root="$4" identity="$5"
  local attachment_id="$6" release="$7" harnesses="$8" allow_new_attachment="${9:-false}" normalized actual expected_comparison
  [ -n "$expected" ] || return 0
  normalized="$(local_registry_normalize_harnesses "$harnesses")" || {
    attach_err 'repair selected an invalid native harness set'
    return "$TRELLIS_EX_STATE"
  }
  actual="$(jq -cnS \
    --arg fleet "$fleet" --arg project_id "$project_id" --arg root "$root" \
    --arg checkout_id "$(printf '%s\n' "$identity" | jq -r '.checkout_id')" \
    --arg worktree_id "$(printf '%s\n' "$identity" | jq -r '.worktree_id')" \
    --arg attachment_id "$attachment_id" --arg release "$release" \
    --argjson harnesses "$normalized" \
    '{fleet:$fleet,project_id:$project_id,root:$root,checkout_id:$checkout_id,
      worktree_id:$worktree_id,attachment_id:$attachment_id,release:$release,
      harnesses:$harnesses}')" || return "$TRELLIS_EX_STATE"
  expected_comparison="$expected"
  if [ "$allow_new_attachment" = true ]; then
    local_registry_require_attachment_id "$attachment_id" || return "$?"
    [ -n "$attachment_id" ] || {
      attach_err 'repair did not allocate an attachment ID for a previously inert registry row'
      return "$TRELLIS_EX_STATE"
    }
    actual="$(printf '%s\n' "$actual" | jq -cS '.attachment_id = ""')" || return "$TRELLIS_EX_STATE"
  fi
  if [ "$actual" != "$expected_comparison" ]; then
    attach_err 'repair parameters do not exactly match the expected local registry binding'
    return "$TRELLIS_EX_CONFLICT"
  fi
}

attach_expected_binding_owner_matches() {
  local owner="$1" expected="$2" harnesses="${3:-null}" actual
  [ -n "$expected" ] || return 0
  actual="$(jq -ceS --argjson harnesses "$harnesses" '
    (.artifacts + (.pre_existing // [])) as $owned
    | (any($owned[]; .path | startswith(".pi/"))) as $has_pi
    |
    def harness($path):
      if ($path | startswith(".codex/")) then "codex"
      elif ($path | startswith(".pi/")) then "pi"
      elif ($path | startswith(".claude/")) then "claude"
      elif (($has_pi | not) and ($path == "AGENTS.md" or ($path | startswith(".agents/")))) then "codex"
      else empty end;
    (if .schema_version == 2 then (.harnesses | unique | sort)
     else [$owned[] | harness(.path)] | unique | sort end) as $recorded_harnesses
    | if .schema_version == 2 and $harnesses != null and $recorded_harnesses != ($harnesses | unique | sort)
      then false
      else
        {fleet,project_id,root:.worktree_root,checkout_id,worktree_id,attachment_id,release,
         harnesses:(if .schema_version == 2 then $recorded_harnesses else ($harnesses // $recorded_harnesses) end)}
      end
  ' "$owner" 2>/dev/null)" || {
    if [ -f "$owner" ] && jq -e --argjson harnesses "$harnesses" '.schema_version == 2 and $harnesses != null and ((.harnesses | unique | sort) != ($harnesses | unique | sort))' "$owner" >/dev/null 2>&1; then
      attach_err 'committed owner no longer exactly matches the expected local registry binding'
      return "$TRELLIS_EX_CONFLICT"
    fi
    attach_err 'could not normalize the committed owner for the expected repair binding'
    return "$TRELLIS_EX_STATE"
  }
  if [ "$actual" != "$expected" ]; then
    attach_err 'committed owner no longer exactly matches the expected local registry binding'
    return "$TRELLIS_EX_CONFLICT"
  fi
}

attach_expected_binding_journal_matches() {
  local journal="$1" expected="$2" harnesses="${3:-null}" actual
  [ -n "$expected" ] || return 0
  actual="$(jq -ceS --argjson harnesses "$harnesses" '
    (if .status == "prepared" then .
     elif .status == "detaching" then .original_owner
     else error("unsupported journal status") end) as $selected_owner
    | ($selected_owner.artifacts + ($selected_owner.pre_existing // [])) as $owned
    | (any($owned[]; .path | startswith(".pi/"))) as $has_pi
    | $selected_owner
    |
    def harness($path):
      if ($path | startswith(".codex/")) then "codex"
      elif ($path | startswith(".pi/")) then "pi"
      elif ($path | startswith(".claude/")) then "claude"
      elif (($has_pi | not) and ($path == "AGENTS.md" or ($path | startswith(".agents/")))) then "codex"
      else empty end;
    (if .schema_version == 2 then (.harnesses | unique | sort)
     else [$owned[] | harness(.path)] | unique | sort end) as $recorded_harnesses
    | if .schema_version == 2 and $harnesses != null and $recorded_harnesses != ($harnesses | unique | sort)
      then false
      else
        {fleet,project_id,root:.worktree_root,checkout_id,worktree_id,attachment_id,release,
         harnesses:(if .schema_version == 2 then $recorded_harnesses else ($harnesses // $recorded_harnesses) end)}
      end
  ' "$journal" 2>/dev/null)" || {
    attach_err 'could not normalize the attachment journal for the expected repair binding'
    return "$TRELLIS_EX_STATE"
  }
  if [ "$actual" != "$expected" ]; then
    attach_err 'attachment journal no longer exactly matches the expected local registry binding'
    return "$TRELLIS_EX_CONFLICT"
  fi
}

# The checkout binding, not artifact prefixes, records the native selection.
# Read it without normalization or publication, under the same lock ordering as
# reconcile. Full UUID/owner agreement remains the group preflight's job.
attach_reconcile_bound_harnesses() (
  local home="$1" owner="$2" identity="$3" base='' record snapshot
  [ -n "${_ATTACHMENT_CHECKOUT_LOCK_HOLDER:-}" ] || return "$TRELLIS_EX_CONFLICT"
  record="$(jq -cS . "$owner")" || return "$TRELLIS_EX_STATE"
  trellis_home_registry_lock_acquire "$home" || return "$?"
  attach_reconcile_bound_cleanup() {
    trap '' HUP INT TERM; trap - EXIT
    [ -z "$base" ] || rm -f "$base"
    trellis_home_lock_release >/dev/null 2>&1 || true
  }
  trap 'attach_reconcile_bound_cleanup' EXIT
  # Clean while the function's locals still exist on Bash 3.2.
  trap 'attach_reconcile_bound_cleanup; _attachment_signal_exit' HUP INT TERM
  base="$(mktemp "${TMPDIR:-/tmp}/trellis.reconcile.binding.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  attach_reconcile_load_registry "$home" "$base" || return "$?"
  local_registry_validate_bound_row_identity "$(jq -c . "$base")" \
    "$(printf '%s\n' "$identity" | jq -r '.checkout_id')" "$(printf '%s\n' "$identity" | jq -r '.worktree_id')" || return "$?"
  snapshot="$(trellis_jq -cS --argjson record "$record" '.projects[$record.fleet + "/" + $record.project_id].checkouts[$record.checkout_id]' "$base")" || return "$TRELLIS_EX_STATE"
  if ! printf '%s\n' "$snapshot" | trellis_jq -e --argjson record "$record" --argjson identity "$identity" '
    .root == $identity.checkout_root and .git_common_dir == $identity.git_common_dir
    and $record.project_root == $identity.root and $record.worktree_root == $identity.root
    and $record.checkout_id == $identity.checkout_id and $record.worktree_id == $identity.worktree_id
    and .worktrees[$record.worktree_id].root == $record.worktree_root
    and (.harnesses | length) > 0
  ' >/dev/null; then
    attach_err "exact-owner reconcile refused: foreign registry binding for $owner"
    return "$TRELLIS_EX_CONFLICT"
  fi
  printf '%s\n' "$snapshot" | jq -c '.harnesses | sort'
)

# Compare a recorded inventory with an immutable selected plan. The anchor is
# always the CURRENT recorded release, even when the native footprint is older.
# Given the CURRENT plan, an older witness also matches when the owner lacks
# exactly the witness links that plan dropped: adoption retires those.
attach_reconcile_owner_plan_matches() {
  local owner="$1" plan="$2" payload="$3" complete="${4:-true}" current="${5:-null}"
  trellis_jq -e --argjson plan "$plan" --arg payload "$payload" --argjson complete "$complete" --argjson current "$current" '
    ([.artifacts[] | select(.kind != "parent") | {path,kind,target:(.target // null)}]
     + [(.pre_existing // [])[] | {path,kind,target:(.target // null)}]) as $actual
    | ([{path:".trellis/runtime",kind:"symlink",targets:[$payload]}]
       + [$plan.artifacts[]
          | {path:.destination,kind:(if .kind == "render" then "file" else .kind end),
             targets:(if .kind == "render" then [null]
                      elif .source_scope == "project" then [.target,.fallback_target]
                      else [.target] end)}]) as $expected
    | ([".trellis/runtime"] + [(.pre_existing // [])[].path]
       + (if $current == null then [] else [$current.artifacts[].destination] end)) as $kept
    | ([$actual[] | {path,kind}] | sort_by(.path)) as $recorded
    | ([$expected[] | {path,kind}] | sort_by(.path)) as $planned
    | any($actual[]; .path == ".trellis/runtime" and .kind == "symlink" and .target == $payload)
      and (if .schema_version == 2 then (.harnesses | sort) == ($plan.harnesses | sort) else true end)
      and all((.pre_existing // [])[]; .path as $p
        | all($plan.artifacts[];
            if .destination == $p then (if has("deferrable") then .deferrable else true end) else true end))
      and (($complete | not) or $recorded == $planned
        or ($current != null and $recorded == [$planned[]
          | select(.kind != "symlink" or (.path as $path | $kept | index($path)) != null)]))
      and all($actual[]; . as $leaf | any($expected[];
        .path == $leaf.path and .kind == $leaf.kind and (.targets | index($leaf.target)) != null))
  ' "$owner" >/dev/null
}

# Predicate for a strictly older historical release, not an equal/newer one.
attach_reconcile_release_is_older() {
  local comparison
  comparison="$(semver_compare "$1" "$2")" || return "$?"
  [ "$comparison" = -1 ]
}

# Adoption retargets the runtime without materializing new native leaves. An
# existing exact owner may therefore have a complete HISTORICAL selected plan.
# Do not accept an arbitrary subset: a verified installed older manifest must
# witness its entire recorded footprint for the SAME bound harness selection.
# This proves inventory completeness, never ownership (the group verifies that
# separately). A freshly published tree must instead match the full current plan.
attach_reconcile_owner_surfaces() {
  local home="$1" owner="$2" harnesses="$3" inventory="${4:-recorded}" payload plan harness version historical directory witness
  local -a reconcile_harnesses=()
  [ "$(printf '%s\n' "$harnesses" | jq 'length')" -gt 0 ] || {
    attach_err 'exact-owner reconcile refused: bound registry selection is empty'
    return "$TRELLIS_EX_CONFLICT"
  }
  while IFS= read -r harness; do reconcile_harnesses+=("$harness"); done < <(printf '%s\n' "$harnesses" | jq -r '.[]')
  version="$(jq -r '.release' "$owner")" || return "$TRELLIS_EX_STATE"
  attach_locate_release "$home" "$version" || return "$?"
  payload="$_ATTACH_LOCATED_RELEASE"
  plan="$(surface_plan_emit "$payload/payload" "${reconcile_harnesses[@]}")" || return "$?"
  attach_reconcile_owner_plan_matches "$owner" "$plan" "$payload/payload" && return 0
  if [ "$inventory" = full ]; then
    attach_err "exact-owner reconcile refused: new tree inventory disagrees with full current plan at $owner"
    return "$TRELLIS_EX_CONFLICT"
  fi
  # A historical footprint may omit current leaves or keep leaves the current
  # release retired, never add foreign leaves, misclassify a leaf or change its
  # permitted target/recorded runtime anchor: the witnessing older plan, not
  # the current one, must hold every recorded leaf.
  for directory in "$home/releases/"*; do
    [ -d "$directory" ] && [ ! -L "$directory" ] || continue
    historical="${directory##*/}"
    historical="$(release_store_normalize_version "$historical" 2>/dev/null)" || continue
    # Only an older installed release can witness an adopted native inventory.
    attach_reconcile_release_is_older "$historical" "$version" || continue
    attach_locate_release "$home" "$historical" 2>/dev/null || continue
    directory="$_ATTACH_LOCATED_RELEASE"
    witness="$(surface_plan_emit "$directory/payload" "${reconcile_harnesses[@]}" 2>/dev/null)" || continue
    attach_reconcile_owner_plan_matches "$owner" "$witness" "$payload/payload" true "$plan" && return 0
  done
  if ! attach_reconcile_owner_plan_matches "$owner" "$plan" "$payload/payload" false; then
    attach_err "exact-owner reconcile refused: recorded leaf/kind/target disagrees with bound registry selection at $owner"
    return "$TRELLIS_EX_CONFLICT"
  fi
  attach_err "exact-owner reconcile refused: bound registry selection has no complete current/historical inventory match at $owner; restore the attach-time immutable release or detach/attach the whole checkout group"
  return "$TRELLIS_EX_CONFLICT"
}

# Read-only group verifier for A4's deferred job: returns the owner snapshots
# used by the reconcile journal. The caller holds the existing checkout lock;
# async group work also takes the existing ops lock, never a foreground wait.
# Unavailable retained inventory is not ownership evidence; every live
# attachment must instead vouch for its row and immutable release inventory.
attach_reconcile_verify_group() {
  _attach_reconcile_verify_owners "$@"
}

# attach_exclude_verify_state for EXCLUDE, unless _attach_reconcile_verify_owners
# already proved this exact record in the same call (verified_excludes).
attach_reconcile_exclude_verified() {
  local exclude="$1" line
  while IFS= read -r line; do
    [ "$line" != "$exclude" ] || return 0
  done < <(printf '%s' "$verified_excludes")
  attach_exclude_verify_state "$exclude" || return "$?"
  verified_excludes="${verified_excludes}${exclude}"$'\n'
}

# Scope current: every sibling check of the loop in _attach_reconcile_verify_owners
# below, for all owners of the checkout at once, OWNER itself excepted (the loop
# still verifies it in full). One jq pass reads every owner file and makes the
# schema, release, exclude and registry-binding comparisons; one Python pass
# (scripts/lib/owner_verify.py sibling-identity) makes the owner-file, root and
# id checks on the same bytes; the manifest project ID, each distinct exclude
# record and the managed hooks of a hooks-enabled sibling then take the same
# shell checks as the loop. On success sets batch_owners (the caller's) to the
# owners JSON the loop would build; 10 on any miss, and the caller runs the loop,
# which reports the first refusal exactly as before. Nothing is remembered.
_attach_reconcile_siblings_batch() {
  local home="$1" owner="$2" checkout_id="$3" snapshot="$4" record="$5" record_keys="$6"
  local candidate entries kept rows line project_id roots excludes hooks expected
  local -a candidates=()
  for candidate in "$home/state/attachments/$checkout_id/"*.json; do
    [ -e "$candidate" ] || [ -L "$candidate" ] || continue
    candidates+=("$candidate")
  done
  # Single-owner checkouts have zero siblings; skip the batch Python/jq pass
  # because the loop verifies OWNER itself in full either way.
  [ "${#candidates[@]}" -gt 1 ] || return 10
  # Exactly one document per candidate file (exact_inputs): an empty owner file
  # must reach the loop's own owner check, never vanish from the batch.
  expected="$(_attachment_paths_json "${candidates[@]}")" || return 10
  # shellcheck disable=SC2154 # defined in scripts/lib/attachment.sh
  entries="$(trellis_jq -cS -n --argjson keys "$record_keys" --argjson snapshot "$snapshot" --argjson expected "$expected" "$_attachment_exact_inputs_def
    [exact_inputs | .path as \$path | .record | {path: \$path, record: ., data: null, canonical: true,
      valid: (try ($_attachment_owner_schema_filter) catch false),
      fields: (try (.release == \$keys.release
        and .exclude.git_common_dir == \$keys.exclude.git_common_dir
        and .exclude.managed_block_sha256 == \$keys.exclude.managed_block_sha256
        and .fleet == \$keys.fleet and .project_id == \$keys.project_id
        and .project_root == .worktree_root and .checkout_id == \$keys.checkout_id
        and \$snapshot.worktrees[.worktree_id] == {root: .worktree_root, attachment_id: .attachment_id}) catch false)}]
  " "${candidates[@]}" 2>/dev/null)" || return 10
  kept="$(printf '%s\n' "$entries" | _attachment_owner_verify_exec sibling-identity "$home" "$owner")" || return 10
  # The kept owners, in order; the field checks must hold for every kept
  # sibling, and no path or root may hold a newline (the lines below).
  rows="$(printf '%s\n' "$entries" | trellis_jq -c --argjson kept "$kept" '
    [.[] | select(.path as $path | any($kept[]; . == $path))]
    | if all(.[]; .fields and (.path | test("\n") | not) and (.record.worktree_root | test("\n") | not))
      then . else error("sibling batch miss") end')" || return 10
  project_id="$(printf '%s\n' "$record" | jq -r '.project_id')" || return 10
  roots="$(printf '%s\n' "$rows" | jq -r --arg owner "$owner" '.[] | select(.path != $owner) | .record.worktree_root')" || return 10
  excludes="$(printf '%s\n' "$rows" | jq -c --arg owner "$owner" '[.[] | select(.path != $owner) | .record.exclude] | unique[]')" || return 10
  hooks="$(printf '%s\n' "$rows" | jq -r --arg owner "$owner" '.[] | select(.path != $owner and .record.git_hooks.enabled == true) | .path')" || return 10
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    [ "$(local_registry_manifest_project_id "$line/.trellis.json" 2>/dev/null)" = "$project_id" ] || return 10
  done <<EOF
$roots
EOF
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    attach_reconcile_exclude_verified "$line" >/dev/null 2>&1 || return 10
  done <<EOF
$excludes
EOF
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    _attachment_verify_managed_hooks "$home" "$line" >/dev/null 2>&1 || return 10
  done <<EOF
$hooks
EOF
  batch_owners="$(printf '%s\n' "$rows" | jq -c '[.[] | {path, record}]')" || return 10
}

_attach_reconcile_verify_owners() {
  local home="$1" owner="$2" identity="$3" snapshot="$4" full_owner="${5:-}" scope="${6:-full}"
  local record candidate sibling root worktree harnesses inventory owners='[]' exclude
  # Owners collected as "path<TAB>record" lines and built into JSON once after
  # the loop; exclude records already proven in this call, one per line. The
  # loop holds the checkout lock and writes nothing, so a shared exclude record
  # that verified once verifies again unchanged; only passes are remembered.
  local owner_lines='' verified_excludes='' checkout_id record_keys sibling_keys owner_paths unowned batch_owners='' batched=false
  [ -n "${_ATTACHMENT_CHECKOUT_LOCK_HOLDER:-}" ] || return "$TRELLIS_EX_CONFLICT"
  harnesses="$(printf '%s\n' "$snapshot" | jq -c '.harnesses | sort')" || return "$TRELLIS_EX_STATE"
  record="$(jq -cS . "$owner")" || return "$TRELLIS_EX_STATE"
  if [ "$(local_registry_manifest_project_id "$(printf '%s\n' "$identity" | jq -r '.root')/.trellis.json")" != "$(printf '%s\n' "$record" | jq -r '.project_id')" ]; then
    attach_err "exact-owner reconcile refused: owner project ID disagrees with the manifest at $owner"
    return "$TRELLIS_EX_CONFLICT"
  fi
  if ! printf '%s\n' "$snapshot" | trellis_jq -e --argjson record "$record" --argjson identity "$identity" '
    .root == $identity.checkout_root and .git_common_dir == $identity.git_common_dir
    and $record.project_root == $identity.root and $record.worktree_root == $identity.root
    and $record.checkout_id == $identity.checkout_id and $record.worktree_id == $identity.worktree_id
    and .worktrees[$record.worktree_id] == {root:$record.worktree_root,attachment_id:$record.attachment_id}
  ' >/dev/null; then
    attach_err "exact-owner reconcile refused: foreign registry binding for $owner"
    return "$TRELLIS_EX_CONFLICT"
  fi
  # The sibling checks below compare only these fields. Whole owner records
  # carry render images and can pass 64 KiB, which sends every trellis_jq call
  # through its temporary-file transport.
  record_keys="$(printf '%s\n' "$record" | jq -cS '{release, fleet, project_id, checkout_id,
    exclude: {git_common_dir: .exclude.git_common_dir, managed_block_sha256: .exclude.managed_block_sha256}}')" ||
    return "$TRELLIS_EX_STATE"
  checkout_id="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  if [ "$scope" = current ]; then
    if _attach_reconcile_siblings_batch "$home" "$owner" "$checkout_id" "$snapshot" "$record" "$record_keys"; then
      batched=true
    else
      batch_owners=''
    fi
  fi
  for candidate in "$home/state/attachments/$checkout_id/"*.json; do
    [ -e "$candidate" ] || [ -L "$candidate" ] || continue
    # Siblings the batch above verified; the owner itself always runs here.
    [ "$batched" = false ] || [ "$candidate" = "$owner" ] || continue
    _attachment_owner_json_valid "$candidate" || {
      attach_err "exact-owner reconcile refused: invalid owner $candidate"
      return "$TRELLIS_EX_CONFLICT"
    }
    sibling="$(jq -cS . "$candidate")" || return "$TRELLIS_EX_STATE"
    root="$(printf '%s\n' "$sibling" | jq -r '.worktree_root')" || return "$TRELLIS_EX_STATE"
    [ -e "$root" ] || [ -L "$root" ] || continue
    if [ "$(local_registry_manifest_project_id "$root/.trellis.json")" != "$(printf '%s\n' "$record" | jq -r '.project_id')" ]; then
      attach_err "exact-owner reconcile refused: sibling project ID disagrees with the manifest at $root"
      return "$TRELLIS_EX_CONFLICT"
    fi
    sibling_keys="$(printf '%s\n' "$sibling" | jq -cS '{release, fleet, project_id, project_root, worktree_root,
      checkout_id, worktree_id, attachment_id}')" || return "$TRELLIS_EX_STATE"
    if ! printf '%s\n' "$sibling_keys" | trellis_jq -e --argjson record "$record_keys" '.release == $record.release' >/dev/null; then
      attach_err "exact-owner reconcile refused: mixed live releases at $root; detach/attach the whole checkout group"
      return "$TRELLIS_EX_CONFLICT"
    fi
    exclude="$(jq -c '.exclude' "$candidate")" || return "$TRELLIS_EX_STATE"
    if ! printf '%s\n' "$exclude" | trellis_jq -e --argjson record "$record_keys" '
      .git_common_dir == $record.exclude.git_common_dir
      and .managed_block_sha256 == $record.exclude.managed_block_sha256
    ' >/dev/null || ! attach_reconcile_exclude_verified "$exclude"; then
      attach_err "exact-owner reconcile refused: shared exclude ownership differs at $(attach_diagnostic_escape "$candidate")"
      return "$TRELLIS_EX_CONFLICT"
    fi
    if [ "$scope" = full ] || [ "$candidate" = "$owner" ]; then
      attachment_verify "$home" "$candidate" || {
        attach_err "exact-owner reconcile refused: non-exact owner $candidate: live artifacts/hooks disagree with recorded inventory"
        return "$TRELLIS_EX_CONFLICT"
      }
    else
      # Native leaves may drift, but the sibling must still be this checkout's
      # canonical worktree, and the shared hook manager stays authoritative.
      _attachment_validate_roots "$sibling" && _attachment_validate_ids "$sibling" || {
        attach_err "exact-owner reconcile refused: owner no longer names its canonical worktree in this checkout: $(attach_diagnostic_escape "$candidate")"
        return "$TRELLIS_EX_CONFLICT"
      }
      _attachment_verify_managed_hooks "$home" "$candidate" || {
        attach_hooks_diagnose_verify_failure "$home" "$candidate" || true
        attach_err "exact-owner reconcile refused: managed hooks verification failed for owner $(attach_diagnostic_escape "$candidate")"
        return "$TRELLIS_EX_CONFLICT"
      }
    fi
    if ! printf '%s\n' "$snapshot" | trellis_jq -e --argjson sibling "$sibling_keys" --argjson record "$record_keys" '
      $sibling.fleet == $record.fleet and $sibling.project_id == $record.project_id
      and $sibling.project_root == $sibling.worktree_root and $sibling.checkout_id == $record.checkout_id
      and .worktrees[$sibling.worktree_id] == {root:$sibling.worktree_root,attachment_id:$sibling.attachment_id}
    ' >/dev/null; then
      attach_err "exact-owner reconcile refused: foreign sibling registry binding for $candidate"
      return "$TRELLIS_EX_CONFLICT"
    fi
    inventory=recorded
    [ "$candidate" != "$full_owner" ] || inventory=full
    if [ "$scope" = full ] || [ "$candidate" = "$owner" ]; then
      attach_reconcile_owner_surfaces "$home" "$candidate" "$harnesses" "$inventory" || return "$?"
    fi
    owner_lines="${owner_lines}${candidate}"$'\t'"${sibling}"$'\n'
  done
  if [ "$batched" = true ]; then
    owners="$batch_owners"
  else
    owners="$(printf '%s' "$owner_lines" | jq -cRn '[inputs | capture("^(?<path>[^\t]*)\t(?<record>.*)$") | {path, record: (.record | fromjson)}]')" ||
      return "$TRELLIS_EX_STATE"
  fi
  # The roots of attached registry rows, in registry order, whose exact
  # ownership path no owner above holds, one JSON string per line; the
  # live-root test stays per row. Only owner paths go to jq (whole records
  # pass the argv limit at about ten siblings), and the result is captured
  # before use, so a failed jq refuses rather than yielding no rows.
  owner_paths="$(printf '%s\n' "$owners" | jq -c 'map(.path)')" || return "$TRELLIS_EX_STATE"
  unowned="$(printf '%s\n' "$snapshot" | trellis_jq -r --argjson paths "$owner_paths" --arg prefix "$home/state/attachments/$checkout_id/" '
    .worktrees | to_entries[] | select(.value.attachment_id != null)
    | select(($prefix + .key + ".json") as $candidate | any($paths[]; . == $candidate) | not)
    | .value.root | @json')" || return "$TRELLIS_EX_STATE"
  while IFS= read -r root; do
    [ -n "$root" ] || continue
    # The sentinel keeps a trailing newline; it is printed only after jq
    # succeeded, so a failed decode refuses instead of yielding an empty root.
    root="$(printf '%s\n' "$root" | jq -j . && printf x)" || return "$TRELLIS_EX_STATE"
    root="${root%x}"
    [ -e "$root" ] || [ -L "$root" ] || continue
    attach_err "exact-owner reconcile refused: live registry row lacks exact ownership at $root"
    return "$TRELLIS_EX_CONFLICT"
  done <<EOF
$unowned
EOF
  if ! printf '%s\n' "$owners" | jq -e '
    ([.[] | select(.record.exclude.managed_by_attachment == true)] | length) == 1
    and ([.[] | select(.record.git_hooks.enabled == true)] | length) == 1
    and all(.[]; .record.exclude.managed_by_attachment == .record.git_hooks.enabled)
  ' >/dev/null; then
    attach_err 'exact-owner reconcile refused: live owners lack a unique exclude/hooks manager'
    return "$TRELLIS_EX_CONFLICT"
  fi
  printf '%s\n' "$owners"
}

# Unlike general registry load, this must not migrate retired harness tokens
# in unrelated rows. Unsupported raw state refuses instead of widening writes.
attach_reconcile_load_registry() {
  local home="$1" output="$2" registry
  registry="$(local_registry_path "$home")" || return "$?"
  [ -f "$registry" ] && [ ! -L "$registry" ] || { attach_err "exact-owner reconcile refused: registry is unavailable or unsafe: $registry"; return "$TRELLIS_EX_CONFLICT"; }
  local_registry_require_private_state "$registry" || return "$?"
  cp "$registry" "$output" || return "$TRELLIS_EX_UNAVAILABLE"
  local_registry_validate_file "$output"
}

attach_reconcile_postconditions() {
  local home="$1" base="$2" key="$3" checkout="$4" after="$5" owners="$6" snapshot candidate paths
  local -a files=()
  attach_reconcile_load_registry "$home" "$base" || return "$?"
  snapshot="$(jq -cS --arg key "$key" --arg checkout "$checkout" '.projects[$key].checkouts[$checkout]' "$base")" || return "$TRELLIS_EX_STATE"
  [ "$snapshot" = "$after" ] || { attach_err 'exact-owner reconcile refused: registry postcondition failed'; return "$TRELLIS_EX_CONFLICT"; }
  # Every owner file, read once, must hold exactly its recorded owner record,
  # in one jq pass: the owners array crosses the trellis_jq file transport
  # once, not once per owner (that was quadratic in the sibling count). The
  # paths are captured before use, so a failed jq refuses.
  paths="$(printf '%s\n' "$owners" | jq -r 'if any(.[]; .path | test("\n")) then error("newline in owner path") else .[].path end')" ||
    return "$TRELLIS_EX_STATE"
  while IFS= read -r candidate; do
    [ -n "$candidate" ] || continue
    files+=("$candidate")
  done <<EOF
$paths
EOF
  if [ "${#files[@]}" -gt 0 ] && ! trellis_jq -e -n --argjson owners "$owners" '
    [inputs | {path: input_filename, record: .}] as $files
    | ($files | length) == ($owners | length)
    and all(range(0; $owners | length); $files[.].path == $owners[.].path and $files[.].record == $owners[.].record)
  ' "${files[@]}" >/dev/null; then
    attach_err 'exact-owner reconcile refused: owner postcondition failed'
    return "$TRELLIS_EX_CONFLICT"
  fi
}

# No owner/anchor publication and no general register call: only release may
# change. Isolation in a subshell prevents helper dynamic scope from clobbering
# the caller's owner/release or an unrelated registry writer's snapshot.
attach_reconcile_owner_registry() (
  local home="$1" owner="$2" identity="$3" bound_selection="${4:-}" base='' proposal='' key checkout snapshot after owners record journal pending expected full_owner=''
  [ -n "${_ATTACHMENT_CHECKOUT_LOCK_HOLDER:-}" ] || return "$TRELLIS_EX_CONFLICT"
  record="$(jq -cS . "$owner")" || return "$TRELLIS_EX_STATE"
  key="$(printf '%s\n' "$record" | jq -r '.fleet + "/" + .project_id')" || return "$TRELLIS_EX_STATE"
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  journal="$home/state/attachment-journals/reconcile-$(printf '%s\n' "$record" | jq -r '.attachment_id').json"
  trellis_home_registry_lock_acquire "$home" || return "$?"
  attach_reconcile_owner_cleanup() {
    trap '' HUP INT TERM; trap - EXIT
    [ -z "$base" ] || rm -f "$base"
    [ -z "$proposal" ] || rm -f "$proposal"
    trellis_home_lock_release >/dev/null 2>&1 || true
  }
  trap 'attach_reconcile_owner_cleanup' EXIT
  trap 'attach_reconcile_owner_cleanup; _attachment_signal_exit' HUP INT TERM
  base="$(mktemp "${TMPDIR:-/tmp}/trellis.reconcile.base.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  proposal="$(mktemp "${TMPDIR:-/tmp}/trellis.reconcile.proposal.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  attach_reconcile_load_registry "$home" "$base" || return "$?"
  local_registry_validate_bound_row_identity "$(jq -c . "$base")" "$checkout" "$(printf '%s\n' "$identity" | jq -r '.worktree_id')" || return "$?"
  snapshot="$(jq -cS --arg key "$key" --arg checkout "$checkout" '.projects[$key].checkouts[$checkout]' "$base")" || return "$TRELLIS_EX_STATE"
  if [ -n "$bound_selection" ] && ! printf '%s\n' "$snapshot" | trellis_jq -e --argjson selected "$bound_selection" '(.harnesses | sort) == ($selected | sort)' >/dev/null; then
    attach_err 'exact-owner reconcile refused: bound registry selection disagrees with the registered selection'
    return "$TRELLIS_EX_CONFLICT"
  fi
  [ -z "$bound_selection" ] || full_owner="$owner"
  after="$(printf '%s\n' "$snapshot" | trellis_jq -cS --argjson record "$record" '.release = $record.release')" || return "$TRELLIS_EX_STATE"
  if [ "$snapshot" = "$after" ] && [ ! -e "$journal" ] && [ ! -L "$journal" ]; then
    # No release CAS or recovery is due. Keep shared ownership/identity guards,
    # but only the target needs artifact and immutable inventory verification.
    owners="$(_attach_reconcile_verify_owners "$home" "$owner" "$identity" "$snapshot" "$full_owner" current)" || return "$?"
    [ "$(jq -cS . "$owner")" = "$record" ] || {
      attach_err "exact-owner reconcile refused: owner snapshot conflict at $(attach_diagnostic_escape "$owner")"
      return "$TRELLIS_EX_CONFLICT"
    }
    attach_reconcile_postconditions "$home" "$base" "$key" "$checkout" "$after" "$owners"
    return "$?"
  fi
  owners="$(attach_reconcile_verify_group "$home" "$owner" "$identity" "$snapshot" "$full_owner")" || return "$?"
  [ "$(jq -cS . "$owner")" = "$record" ] || { attach_err "exact-owner reconcile refused: owner snapshot conflict at $(attach_diagnostic_escape "$owner")"; return "$TRELLIS_EX_CONFLICT"; }
  # attach_reconcile_verify_group -> attach_reconcile_owner_surfaces already
  # called release_store_locate for every live owner's immutable release.
  if [ -e "$journal" ] || [ -L "$journal" ]; then
    if ! _attachment_json_file "$journal" || ! _attachment_mode_matches "$journal" 0600 ||
       ! trellis_jq -e --argjson record "$record" --argjson owners "$owners" --argjson after "$after" '
         (keys | sort) == ["after","expected","owner","owners","schema_version","status"]
         and .schema_version == 1 and .status == "reconciling" and .owner == $record and .owners == $owners
         and .after == $after and (.expected | type == "object")
         and (.expected | del(.release)) == (.after | del(.release))
       ' "$journal" >/dev/null; then
      attach_err "exact-owner reconcile refused: stale or invalid reconcile journal $journal"
      return "$TRELLIS_EX_CONFLICT"
    fi
    expected="$(jq -cS '.expected' "$journal")" || return "$TRELLIS_EX_STATE"
    if [ "$snapshot" != "$expected" ] && [ "$snapshot" != "$after" ]; then
      attach_err "exact-owner reconcile refused: checkout snapshot conflict in $journal"
      return "$TRELLIS_EX_CONFLICT"
    fi
    trellis_jq --arg key "$key" --arg checkout "$checkout" --argjson expected "$expected" '.projects[$key].checkouts[$checkout] = $expected' "$base" > "$proposal" || return "$TRELLIS_EX_STATE"
    local_registry_validate_file "$proposal" || return "$?"
  elif [ "$snapshot" != "$after" ]; then
    pending="$(trellis_jq -cn --argjson record "$record" --argjson owners "$owners" --argjson expected "$snapshot" --argjson after "$after" '{schema_version:1,status:"reconciling",owner:$record,owners:$owners,expected:$expected,after:$after}')" || return "$TRELLIS_EX_STATE"
    _attachment_write_json "$journal" "$pending" || return "$TRELLIS_EX_UNAVAILABLE"
  fi
  if [ "${ATTACHMENT_FAULT_PHASE:-}" = reconcile-prepared ]; then return "$TRELLIS_EX_UNAVAILABLE"; fi
  if [ "$snapshot" != "$after" ]; then
    # CAS the selected checkout, using a fresh whole registry so even a
    # non-cooperating unrelated write is not lost to the planning snapshot.
    expected="$snapshot"
    attach_reconcile_load_registry "$home" "$base" || return "$?"
    snapshot="$(jq -cS --arg key "$key" --arg checkout "$checkout" '.projects[$key].checkouts[$checkout]' "$base")" || return "$TRELLIS_EX_STATE"
    [ "$snapshot" = "$expected" ] || { attach_err 'exact-owner reconcile refused: checkout snapshot conflict before publication'; return "$TRELLIS_EX_CONFLICT"; }
    trellis_jq --arg key "$key" --arg checkout "$checkout" --argjson after "$after" '.projects[$key].checkouts[$checkout].release = $after.release' "$base" > "$proposal" || return "$TRELLIS_EX_STATE"
    local_registry_write_locked_bound_rows "$home" "$proposal" "$(jq -cn --arg checkout "$checkout" '[{checkout_id:$checkout}]')" || return "$?"
  fi
  if [ "${ATTACHMENT_FAULT_PHASE:-}" = reconcile-registry ]; then return "$TRELLIS_EX_UNAVAILABLE"; fi
  # Read the published state under BOTH locks. The single group pass above
  # already verified live artifacts/hooks, excludes and release inventories;
  # retain cheap registry/owner snapshot postconditions, not a second fan-out.
  # Recovery accepts only before/after, never restores before.
  attach_reconcile_postconditions "$home" "$base" "$key" "$checkout" "$after" "$owners" || return "$?"
  [ ! -e "$journal" ] || rm "$journal" || return "$TRELLIS_EX_UNAVAILABLE"
)

attach_register() {
  local home="$1" fleet="$2" project_id="$3" root="$4" release="$5" harnesses="$6" attachment_id="$7"
  local_registry_register_worktree "$home" "$fleet" "$project_id" "$root" "$release" "$harnesses" "$attachment_id" '{}'
}

attach_detach_owner_plan() {
  local owner="$1" selected="$2"
  printf '%s\n' "$owner" | jq -cS --argjson selected "$selected" '
    def consumers($path):
      if ($path | startswith(".claude/")) then ["claude"]
      elif ($path | startswith(".codex/")) then ["codex"]
      elif ($path | startswith(".pi/")) then ["pi"]
      elif ($path | startswith(".opencode/")) then ["opencode"]
      elif $path == ".agents/hooks.json" then ["antigravity"]
      elif $path == ".agents/AGENTS.md" then ["antigravity","opencode"]
      elif ($path | startswith(".agents/workflows/")) then ["antigravity","codex","pi"]
      elif ($path | startswith(".agents/rules/")) or ($path | startswith(".agents/commands/")) then ["codex","pi"]
      elif ($path | startswith(".agents/skills/")) or ($path | startswith(".agents/primers/")) then ["antigravity","codex","opencode","pi"]
      elif $path == "AGENTS.md" or ($path | startswith(".agents/agents/")) or ($path | startswith(".agents/")) then ["codex","pi"]
      else [] end;
    def keep($path; $remaining):
      any(consumers($path)[]; . as $c | ($remaining | index($c)) != null);
    . as $owner
    | (if .schema_version == 2 then (.harnesses | sort)
       else
         (.artifacts + (.pre_existing // [])) as $owned
         | (any($owned[]; .path | startswith(".pi/"))) as $has_pi
         | [$owned[] | .path as $p
            | if ($p | startswith(".codex/")) then "codex"
              elif ($p | startswith(".pi/")) then "pi"
              elif ($p | startswith(".claude/")) then "claude"
              elif $p == "AGENTS.md" or ($p | startswith(".agents/")) then (if $has_pi then empty else "codex" end)
              else empty end] | unique | sort
       end) as $current
    | ($current - $selected) as $remaining
    | ([.renders[]? | select(keep(.path; $remaining))]) as $keep_renders
    | ([.renders[]? | select(keep(.path; $remaining) | not)]) as $removed_renders
    | (any($keep_renders[]; .path == ".claude/settings.local.json" or .path == ".codex/hooks.json" or .path == ".agents/hooks.json")) as $keep_contextual
    | ($removed_renders | map(.path)) as $render_paths
    | ([.artifacts[]
        | select(.kind != "parent")
        | select(
            (.path == ".trellis/runtime" and ($remaining | length) > 0)
            or keep(.path; $remaining)
          )]) as $keep_leaves
    | ([.artifacts[] as $artifact
        | select(
            if $artifact.kind == "parent"
            then any($keep_leaves[]; .path == $artifact.path or (.path | startswith($artifact.path + "/")))
            else any($keep_leaves[]; .path == $artifact.path)
            end)
        | $artifact]) as $keep_artifacts
    | ([.artifacts[] as $artifact
        | select(any($keep_artifacts[]; .path == $artifact.path) | not)
        | select($artifact.kind != "parent" and $artifact.kind != "directory")
        | select(($render_paths | index($artifact.path)) == null)
        | $artifact] | reverse) as $remove
    | {remaining_harnesses:$remaining,remove:$remove,removed_renders:$removed_renders,
       next_owner:(if ($remaining | length) == 0 then null
                   else $owner | .artifacts = $keep_artifacts | .renders = $keep_renders
                        | if .schema_version == 2 then .harnesses = $remaining else . end
                        | if has("pre_existing")
                          then .pre_existing = [.pre_existing[] | select(keep(.path; $remaining))]
                          else . end
                        | if $keep_contextual then . else .render_context = null end
                   end)}
  '
}

attach_detach_owner_path() {
  local home="$1" checkout="$2" worktree="$3"
  _attachment_ownership_path "$home" "$checkout" "$worktree"
}

attach_detach_owner_files() {
  local home="$1" checkout="$2" owner_dir owners owner
  owner_dir="$home/state/attachments/$checkout"
  # A symlinked owner directory is tampered state, not "already detached".
  if [ -L "$owner_dir" ]; then
    _attachment_refuse "${ATTACHMENT_ACTION:-}" owner-dir-symlink "$owner_dir"
    return "$TRELLIS_EX_STATE"
  fi
  [ -d "$owner_dir" ] || return "$TRELLIS_EX_UNAVAILABLE"
  owners="$(find "$owner_dir" -mindepth 1 -maxdepth 1 -name '*.json' -print)" || {
    _attachment_refuse "${ATTACHMENT_ACTION:-}" owner-record-invalid "$owner_dir"
    return "$TRELLIS_EX_STATE"
  }
  while IFS= read -r owner; do
    [ -n "$owner" ] || continue
    if [ -L "$owner" ] || [ ! -f "$owner" ]; then
      _attachment_refuse "${ATTACHMENT_ACTION:-}" owner-record-invalid "$owner"
      return "$TRELLIS_EX_STATE"
    fi
  done <<< "$owners"
  [ -z "$owners" ] || printf '%s\n' "$owners" | /usr/bin/env LC_ALL=C sort
}

# A pending render that no longer matches its journal fails validation with 3;
# name the render rather than call the whole journal invalid.
attach_detach_journal_render_conflict() {
  [ "$1" -eq "$TRELLIS_EX_CONFLICT" ] || return 1
  jq -e '.external.render_pending != null' "$2" >/dev/null 2>&1 || return 1
  _attachment_detach_step_refuse "$TRELLIS_EX_CONFLICT" render-conflict "$2"
  return 0
}

attach_detach_pending_journals() {
  local home="$1" identity="$2" root="$3" all="$4" dir checkout worktree candidate candidates rc journal_phase journal_total
  dir="$home/state/attachment-journals"
  [ -d "$dir" ] && [ ! -L "$dir" ] || return 0
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  worktree="$(printf '%s\n' "$identity" | jq -r '.worktree_id')" || return "$TRELLIS_EX_STATE"
  candidates="$(find "$dir" -maxdepth 1 -type f -name 'detach-*.json' -print)" || {
    _attachment_refuse "${ATTACHMENT_ACTION:-}" journal-invalid "$dir"
    return "$TRELLIS_EX_STATE"
  }
  candidates="$(printf '%s\n' "$candidates" | /usr/bin/env LC_ALL=C sort)" || return "$TRELLIS_EX_STATE"
  while IFS= read -r candidate; do
    [ -n "$candidate" ] || continue
    if ! jq -e -s 'length == 1 and (.[0] | type == "object")' "$candidate" >/dev/null 2>&1; then
      _attachment_refuse "${ATTACHMENT_ACTION:-}" journal-invalid "$candidate"
      return "$TRELLIS_EX_STATE"
    fi
    if jq -e --arg checkout "$checkout" --arg worktree "$worktree" --arg root "$root" --argjson all "$all" '
      .status == "detaching"
      and .original_owner.checkout_id == $checkout
      and ($all or (.original_owner.worktree_id == $worktree and .original_owner.worktree_root == $root))
    ' "$candidate" >/dev/null 2>&1; then
      :
    else
      rc=$?
      [ "$rc" -eq 1 ] && continue
      _attachment_refuse "${ATTACHMENT_ACTION:-}" journal-invalid "$candidate"
      return "$TRELLIS_EX_STATE"
    fi
    _attachment_detach_journal_valid "$candidate"
    rc=$?
    [ "$rc" -eq 0 ] || {
      if attach_detach_journal_render_conflict "$rc" "$candidate"; then
        return "$TRELLIS_EX_CONFLICT"
      fi
      if [ "$rc" -eq 3 ]; then
        journal_phase="$(jq -r '.external.phase // "unknown"' "$candidate" 2>/dev/null)" || journal_phase="unknown"
        journal_total="$(jq -r '(.external.renders | length) // "unknown"' "$candidate" 2>/dev/null)" || journal_total="unknown"
        attach_err "pending detach journal failed validation: $(attach_diagnostic_escape "$candidate") (phase $journal_phase of $journal_total)"
        return "$TRELLIS_EX_CONFLICT"
      fi
      _attachment_refuse "${ATTACHMENT_ACTION:-}" journal-invalid "$candidate"
      return "$TRELLIS_EX_STATE"
    }
    printf '%s\n' "$candidate"
  done <<< "$candidates"
}

attach_detach_registry_preflight() {
  local home="$1" owner="$2" registry key fleet project checkout worktree attachment tmp rc=0
  registry="$(local_registry_path "$home")" || return "$?"
  [ -e "$registry" ] || [ -L "$registry" ] || return 0
  # Load through the migrated copy so legacy rows carrying the retired token
  # do not fail the preflight; the persisted file is never rewritten here.
  tmp="$(mktemp "${TMPDIR:-/tmp}/trellis.registry.preflight.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  local_registry_load "$home" "$tmp" || rc="$?"
  if [ "$rc" -ne 0 ]; then rm -f "$tmp"; return "$rc"; fi
  trellis_read_nul_fields fleet project checkout worktree attachment < <(jq -j '
    [.fleet, .project_id, .checkout_id, .worktree_id, .attachment_id][] | ., "\u0000"' <<< "$owner") ||
    { rm -f "$tmp"; return "$TRELLIS_EX_STATE"; }
  key="$(local_registry_project_key "$fleet" "$project")" || { rc="$?"; rm -f "$tmp"; return "$rc"; }
  jq -e --arg key "$key" --arg checkout "$checkout" --arg worktree "$worktree" --arg attachment "$attachment" '
    (.projects[$key].checkouts[$checkout].worktrees[$worktree].attachment_id // null) as $actual
    | ($actual == null or $actual == $attachment)
  ' "$tmp" >/dev/null 2>&1 || {
    rc="$TRELLIS_EX_CONFLICT"
    _attachment_refuse "${ATTACHMENT_ACTION:-}" registry-id-mismatch "$registry"
  }
  rm -f "$tmp"
  return "$rc"
}

# A checkout-wide harness set can represent a partial detach only while exactly
# one committed owner and one registry attachment binding agree. Inventory-only
# worktrees are retained. Recovery may observe the exact after snapshot, but
# only at the registry-write phase, never as permission to skip an earlier CAS.
attach_detach_partial_registry() {
  local home="$1" original="$2" next="$3" update="${4:-null}" journal="${5:-}"
  local state checkout worktree key snapshot identity owner expected_owner candidate count=0 binding remaining
  checkout="$(printf '%s\n' "$original" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  worktree="$(printf '%s\n' "$original" | jq -r '.worktree_id')" || return "$TRELLIS_EX_STATE"
  key="$(printf '%s\n' "$original" | jq -r '.fleet + "/" + .project_id')" || return "$TRELLIS_EX_STATE"
  state="$(local_registry_read_diagnostic_state "$home")" || return "$?"
  local_registry_validate_bound_row_identity "$state" "$checkout" "$worktree" || return "$?"
  snapshot="$(printf '%s\n' "$state" | jq -cS --arg key "$key" --arg checkout "$checkout" '.projects[$key].checkouts[$checkout]')" || return "$TRELLIS_EX_STATE"
  while IFS= read -r binding; do
    [ -n "$binding" ] || continue
    local_registry_validate_bound_row_identity "$state" "$checkout" "$binding" || return "$?"
  done < <(printf '%s\n' "$snapshot" | jq -r '(.worktrees // {}) | keys[]')
  identity="$(local_registry_identity_for_root "$(printf '%s\n' "$original" | jq -r '.worktree_root')")" || return "$?"
  if ! printf '%s\n' "$snapshot" | trellis_jq -e --argjson original "$original" --argjson identity "$identity" '
    .root == $identity.checkout_root and .git_common_dir == $identity.git_common_dir
    and $original.checkout_id == $identity.checkout_id and $original.worktree_id == $identity.worktree_id
    and .release == $original.release
    and ([.worktrees | to_entries[] | select(.value | has("attachment_id"))]
      == [{key:$original.worktree_id,value:{root:$original.worktree_root,attachment_id:$original.attachment_id}}])
  ' >/dev/null 2>&1; then
    attach_err 'partial harness detach requires exactly one matching registry attachment binding'
    return "$TRELLIS_EX_CONFLICT"
  fi
  expected_owner="$(_attachment_ownership_path "$home" "$checkout" "$worktree")"
  for owner in "$home/state/attachments/$checkout/"*.json; do
    [ -e "$owner" ] || [ -L "$owner" ] || continue
    count=$((count + 1))
    if [ "$owner" != "$expected_owner" ] || ! _attachment_owner_json_valid "$owner"; then
      attach_err 'partial harness detach requires exactly one committed owner; orphan or multiple owners found'
      return "$TRELLIS_EX_CONFLICT"
    fi
    if ! _attachment_detach_file_matches_data "$owner" "$original" &&
       { [ -z "$journal" ] || ! _attachment_detach_file_matches_data "$owner" "$next"; }; then
      attach_err 'partial harness detach owner snapshot conflict'
      return "$TRELLIS_EX_CONFLICT"
    fi
  done
  [ "$count" -eq 1 ] || { attach_err 'partial harness detach requires exactly one committed owner'; return "$TRELLIS_EX_CONFLICT"; }
  for candidate in "$home/state/attachment-journals/"*.json; do
    [ -e "$candidate" ] || [ -L "$candidate" ] || continue
    [ "$candidate" != "$journal" ] || continue
    if [ -L "$candidate" ] || ! jq -e 'type == "object"' "$candidate" >/dev/null 2>&1; then
      attach_err 'partial harness detach cannot validate a pending journal'
      return "$TRELLIS_EX_CONFLICT"
    fi
    if jq -e --arg checkout "$checkout" '.checkout_id == $checkout or .original_owner.checkout_id == $checkout' "$candidate" >/dev/null; then
      attach_err 'partial harness detach conflicts with a pending checkout journal'
      return "$TRELLIS_EX_CONFLICT"
    fi
  done
  if [ "$update" = null ]; then
    binding="$(printf '%s\n' "$original" | jq -cS --argjson harnesses "$(printf '%s\n' "$snapshot" | jq -c '.harnesses | sort')" '{fleet,project_id,root:.worktree_root,checkout_id,worktree_id,attachment_id,release,harnesses:$harnesses}')" || return "$TRELLIS_EX_STATE"
    attach_expected_binding_owner_matches "$expected_owner" "$binding" || return "$?"
    # The planner has already selected complete harness surfaces, and the
    # journal validator independently couples both snapshots to those owners.
    remaining="$(attach_harnesses_from_owner <(printf '%s\n' "$next"))" || return "$?"
    trellis_jq -cn --argjson expected "$snapshot" --argjson remaining "$remaining" '{expected:$expected,after:($expected | .harnesses = $remaining)}'
  else
    # Phase 5 skips the registry CAS, so only its committed after snapshot is safe.
    if [ -n "$journal" ] && jq -e '.external.phase == 5' "$journal" >/dev/null; then
      if ! printf '%s\n' "$snapshot" | trellis_jq -e --argjson update "$update" '. == $update.after' >/dev/null; then
        attach_err 'partial harness detach registry snapshot conflict'
        return "$TRELLIS_EX_CONFLICT"
      fi
    elif ! printf '%s\n' "$snapshot" | trellis_jq -e --argjson update "$update" '. == $update.expected' >/dev/null; then
      if [ -z "$journal" ] || ! trellis_jq -e --argjson snapshot "$snapshot" '
        .owner_committed and .external.phase >= 4 and $snapshot == .external.registry_update.after
      ' "$journal" >/dev/null; then
        attach_err 'partial harness detach registry snapshot conflict'
        return "$TRELLIS_EX_CONFLICT"
      fi
    fi
    printf '%s\n' "$update"
  fi
}

attach_detach_partial_journal_preflight() {
  local home="$1" journal="$2"
  _attachment_detach_journal_valid "$journal" || {
    _attachment_refuse "${ATTACHMENT_ACTION:-}" journal-invalid "$journal"
    return "$TRELLIS_EX_STATE"
  }
  [ "$(jq -r '.next_owner == null' "$journal")" = false ] || return 0
  attach_detach_partial_registry "$home" "$(jq -c '.original_owner' "$journal")" "$(jq -c '.next_owner' "$journal")" \
    "$(jq -c '.external.registry_update' "$journal")" "$journal" >/dev/null
}

attach_detach_restore_registry() {
  local home="$1" owner="$2" fleet project_id checkout_id worktree_id attachment_id
  { IFS= read -r -d '' fleet && IFS= read -r -d '' project_id && IFS= read -r -d '' checkout_id &&
    IFS= read -r -d '' worktree_id && IFS= read -r -d '' attachment_id; } < <(
    printf '%s\n' "$owner" | jq -j '.fleet, "\u0000", .project_id, "\u0000", .checkout_id, "\u0000", .worktree_id, "\u0000", .attachment_id, "\u0000"'
  ) || return "$TRELLIS_EX_STATE"
  local_registry_clear_attachment "$home" "$fleet" "$project_id" "$checkout_id" "$worktree_id" "$attachment_id"
}

attach_detach_clear_registry_if_needed() {
  attach_detach_registry_already_clear "$1" "$2" && return 0
  attach_detach_restore_registry "$1" "$2"
}


attach_detach_render_snapshot() {
  local path="$1" identity hash mode
  [ -f "$path" ] && [ ! -L "$path" ] || return "$TRELLIS_EX_CONFLICT"
  identity="$(_attachment_fs_identity "$path")" || return "$TRELLIS_EX_UNAVAILABLE"
  hash="$(attach_sha_file "$path")" || return "$?"
  mode="$(_attachment_mode "$path")" || return "$TRELLIS_EX_UNAVAILABLE"
  jq -cn --arg identity "$identity" --arg sha "$hash" --arg mode "0$mode" \
    '{identity:$identity,sha256:$sha,mode:$mode}'
}

attach_detach_render_source_matches() {
  local path="$1" identity="$2" expected="$3" mode="$4"
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  _attachment_identity_matches "$path" "$identity" file || return 1
  [ "$(attach_sha_file "$path")" = "$expected" ] && _attachment_mode_matches "$path" "$mode"
}

attach_detach_render_pending_result_matches() {
  local path="$1" pending="$2" exists identity expected mode
  exists="$(printf '%s\n' "$pending" | jq -r '.result_exists')" || return 1
  if [ "$exists" = false ]; then
    [ ! -e "$path" ] && [ ! -L "$path" ]
    return $?
  fi
  identity="$(printf '%s\n' "$pending" | jq -r '.staging_identity // empty')" || return 1
  expected="$(printf '%s\n' "$pending" | jq -r '.result_sha256')" || return 1
  mode="$(printf '%s\n' "$pending" | jq -r '.result_mode')" || return 1
  _attachment_identity_matches "$path" "$identity" file || return 1
  [ "$(attach_sha_file "$path")" = "$expected" ] && _attachment_mode_matches "$path" "$mode"
}

attach_detach_render_before_result() {
  local render="$1" before_exists before_base64 before_sha before_mode
  before_exists="$(printf '%s\n' "$render" | jq -r '.before_exists')" || return "$TRELLIS_EX_STATE"
  if [ "$before_exists" = false ]; then
    jq -cn --arg sha "$(attach_sha_text '')" \
      '{result_exists:false,result_base64:"",result_sha256:$sha,result_mode:null}'
    return $?
  fi
  before_base64="$(printf '%s\n' "$render" | jq -r '.before_base64')" || return "$TRELLIS_EX_STATE"
  before_sha="$(printf '%s\n' "$render" | jq -r '.before_sha256')" || return "$TRELLIS_EX_STATE"
  before_mode="$(printf '%s\n' "$render" | jq -r '.before_mode')" || return "$TRELLIS_EX_STATE"
  trellis_jq -cn --arg bytes "$before_base64" --arg sha "$before_sha" --arg mode "$before_mode" \
    '{result_exists:true,result_base64:$bytes,result_sha256:$sha,result_mode:$mode}'
}

attach_detach_inverse_render_json() (
  local root="$1" render="$2" path keys created before_exists before_mode after_mode parent base tmp current_hash
  local result_mode result_hash result_base64
  path="$(printf '%s\n' "$render" | jq -r '.path')" || return "$TRELLIS_EX_STATE"
  keys="$(printf '%s\n' "$render" | jq -c '.owned_keys')" || return "$TRELLIS_EX_STATE"
  created="$(printf '%s\n' "$render" | jq -c '.created_paths')" || return "$TRELLIS_EX_STATE"
  before_exists="$(printf '%s\n' "$render" | jq -r '.before_exists')" || return "$TRELLIS_EX_STATE"
  before_mode="$(printf '%s\n' "$render" | jq -r '.before_mode // empty')" || return "$TRELLIS_EX_STATE"
  after_mode="$(printf '%s\n' "$render" | jq -r '.after_mode')" || return "$TRELLIS_EX_STATE"
  attach_detach_json_keys_match "$root/$path" "$keys" || return "$TRELLIS_EX_CONFLICT"
  _attachment_parent_safe "$root" "$path" || return "$TRELLIS_EX_CONFLICT"
  parent="$(dirname "$root/$path")"; base="$(basename "$path")"
  _attachment_canonical_dir "$parent" || return "$TRELLIS_EX_CONFLICT"
  current_hash="$(attach_sha_file "$root/$path")" || return "$?"
  tmp="$(mktemp "$parent/.${base}.trellis-detach-result.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  trap 'rm -f "$tmp"' EXIT
  settings_owned_json inverse "$root/$path" "$keys" '' '' "$created" > "$tmp" || return "$TRELLIS_EX_CONFLICT"
  [ "$(attach_sha_file "$root/$path")" = "$current_hash" ] || return "$TRELLIS_EX_CONFLICT"
  if [ "$before_exists" = false ] && [ "$(jq -r 'type == "object" and length == 0' "$tmp")" = true ]; then
    jq -cn --arg sha "$(attach_sha_text '')" \
      '{result_exists:false,result_base64:"",result_sha256:$sha,result_mode:null}'
    return $?
  fi
  if [ "$before_exists" = true ]; then result_mode="$before_mode"; else result_mode="$after_mode"; fi
  chmod "${result_mode#0}" "$tmp" || return "$TRELLIS_EX_UNAVAILABLE"
  result_hash="$(attach_sha_file "$tmp")" || return "$?"
  result_base64="$(attach_base64_file "$tmp")" || return "$?"
  trellis_jq -cn --arg bytes "$result_base64" --arg sha "$result_hash" --arg mode "$result_mode" \
    '{result_exists:true,result_base64:$bytes,result_sha256:$sha,result_mode:$mode}'
)

attach_detach_render_begin() {
  local owner="$1" journal="$2" root render state path before after result stage
  root="$(printf '%s\n' "$owner" | jq -r '.worktree_root')" || return "$TRELLIS_EX_STATE"
  render="$(jq -c '.external as $external | $external.renders[$external.render_phase]' "$journal")" || return "$TRELLIS_EX_STATE"
  [ "$render" != null ] || { _attachment_detach_step_refuse "$TRELLIS_EX_CONFLICT" journal-phase-conflict "$journal"; return "$?"; }
  path="$(printf '%s\n' "$render" | jq -r '.path')" || return "$TRELLIS_EX_STATE"
  state="$(attach_detach_render_state "$root" "$render")" || return "$?"
  case "$state" in
    after)
      before="$(attach_detach_render_snapshot "$root/$path")" &&
        result="$(attach_detach_render_before_result "$render")" &&
        after="$(attach_detach_render_snapshot "$root/$path")" ||
        { _attachment_detach_step_refuse "$?" render-conflict "$journal"; return "$?"; }
      ;;
    merged)
      before="$(attach_detach_render_snapshot "$root/$path")" &&
        result="$(attach_detach_inverse_render_json "$root" "$render")" &&
        after="$(attach_detach_render_snapshot "$root/$path")" ||
        { _attachment_detach_step_refuse "$?" render-conflict "$journal"; return "$?"; }
      ;;
    *)
      # `before`, as the fresh-detach preflight refuses it: the file is back to
      # its pre-attach bytes, or gone when it did not exist before attach.
      if [ -e "$root/$path" ] || [ -L "$root/$path" ]; then
        _attachment_refuse "${ATTACHMENT_ACTION:-}" render-reverted "$root/$path"
      else
        _attachment_refuse "${ATTACHMENT_ACTION:-}" render-missing "$root/$path"
      fi
      return "$TRELLIS_EX_CONFLICT"
      ;;
  esac
  [ "$before" = "$after" ] || { _attachment_detach_step_refuse "$TRELLIS_EX_CONFLICT" render-conflict "$journal"; return "$?"; }
  if [ "$(printf '%s\n' "$result" | jq -r '.result_exists')" = true ]; then
    stage="$(_attachment_stage_candidate "$root" "$path" "$(jq -r '.attachment_id' "$journal")")" || return "$TRELLIS_EX_UNAVAILABLE"
    stage="$(jq -cn --arg path "$stage" '$path')" || return "$TRELLIS_EX_STATE"
  else
    stage=null
  fi
  attachment_detach_render_begin "$journal" "$render" \
    "$(printf '%s\n' "$before" | jq -r '.identity')" "$(printf '%s\n' "$before" | jq -r '.sha256')" "$(printf '%s\n' "$before" | jq -r '.mode')" \
    "$(printf '%s\n' "$result" | jq -r '.result_exists')" "$(printf '%s\n' "$result" | jq -r '.result_base64')" "$(printf '%s\n' "$result" | jq -r '.result_sha256')" \
    "$(printf '%s\n' "$result" | jq -c '.result_mode')" "$stage"
}

attach_detach_render_pending_state() {
  local owner="$1" journal="$2" pending="$3" root render path artifact removal removal_path
  root="$(printf '%s\n' "$owner" | jq -r '.worktree_root')" || return "$TRELLIS_EX_STATE"
  render="$(printf '%s\n' "$pending" | jq -c '.render')" || return "$TRELLIS_EX_STATE"
  path="$root/$(printf '%s\n' "$render" | jq -r '.path')" || return "$TRELLIS_EX_STATE"
  artifact="$(_attachment_detach_render_artifact "$render" "$(printf '%s\n' "$pending" | jq -r '.source_sha256')" "$(printf '%s\n' "$pending" | jq -r '.source_mode')")" || return "$TRELLIS_EX_STATE"
  _attachment_claim_namespace_valid "$journal" "$path" || return "$TRELLIS_EX_CONFLICT"
  removal="$(jq -c '.removal' "$journal")" || return "$TRELLIS_EX_STATE"
  if [ "$removal" != null ]; then
    removal_path="$(printf '%s\n' "$removal" | jq -r '.path')" || return "$TRELLIS_EX_STATE"
    if [ "$removal_path" = "$path" ]; then
      _attachment_journal_claim_layout "$journal" "$path" || return "$TRELLIS_EX_CONFLICT"
      if [ "$_ATTACHMENT_CLAIM_STATE" = claimed ]; then
        _attachment_identity_matches "$_ATTACHMENT_CLAIM_PATH" "$(printf '%s\n' "$pending" | jq -r '.source_identity')" file || return "$TRELLIS_EX_CONFLICT"
        _attachment_path_exact "$_ATTACHMENT_CLAIM_PATH" "$artifact" || return "$TRELLIS_EX_CONFLICT"
        if [ ! -e "$path" ] && [ ! -L "$path" ]; then
          printf 'claimed\n'
          return 0
        fi
      fi
    fi
  fi
  if attach_detach_render_source_matches "$path" "$(printf '%s\n' "$pending" | jq -r '.source_identity')" \
    "$(printf '%s\n' "$pending" | jq -r '.source_sha256')" "$(printf '%s\n' "$pending" | jq -r '.source_mode')"; then
    printf 'source\n'
    return 0
  fi
  if attach_detach_render_pending_result_matches "$path" "$pending"; then
    printf 'published\n'
    return 0
  fi
  return "$TRELLIS_EX_CONFLICT"
}

attach_detach_render_resume() {
  local owner="$1" journal="$2" pending state destination
  pending="$(jq -c '.external.render_pending' "$journal")" || return "$TRELLIS_EX_STATE"
  [ "$pending" != null ] || { _attachment_detach_step_refuse "$TRELLIS_EX_CONFLICT" journal-phase-conflict "$journal"; return "$?"; }
  destination="$(printf '%s\n' "$owner" | jq -r '.worktree_root')/$(printf '%s\n' "$pending" | jq -r '.render.path')" || return "$TRELLIS_EX_STATE"
  state="$(attach_detach_render_pending_state "$owner" "$journal" "$pending")" ||
    { _attachment_detach_step_refuse "$?" render-conflict "$journal"; return "$?"; }
  case "$state" in
    source)
      attachment_detach_render_stage "$journal" || return "$?"
      attachment_detach_render_claim "$journal" || return "$?"
      if [ "${ATTACHMENT_FAULT_PHASE:-}" = detach-render-claimed ]; then return "$TRELLIS_EX_UNAVAILABLE"; fi
      ;;
    claimed) ;;
    published)
      attach_detach_render_published_matches "$journal" "$destination" || return "$?"
      attachment_detach_render_cleanup "$journal" || return "$?"
      attach_detach_render_published_matches "$journal" "$destination" || return "$?"
      attachment_detach_render_finish "$journal"
      return "$?"
      ;;
    *) _attachment_detach_step_refuse "$TRELLIS_EX_CONFLICT" render-conflict "$journal"; return "$?" ;;
  esac
  attachment_detach_render_stage "$journal" || return "$?"
  attachment_detach_render_publish "$journal" || return "$?"
  if [ "${ATTACHMENT_FAULT_PHASE:-}" = detach-render-published ]; then return "$TRELLIS_EX_UNAVAILABLE"; fi
  # Staging pins the result identity into the journal, so the published bytes
  # have to be checked against the journal record rather than the pre-stage copy.
  attach_detach_render_published_matches "$journal" "$destination" || return "$?"
  attachment_detach_render_cleanup "$journal" || return "$?"
  attach_detach_render_published_matches "$journal" "$destination" || return "$?"
  attachment_detach_render_finish "$journal"
}

# The published render must still be the journal's result, read afresh because
# staging pins the result identity into the journal.
attach_detach_render_published_matches() {
  local journal="$1" destination="$2" pending
  pending="$(jq -c '.external.render_pending' "$journal")" || return "$TRELLIS_EX_STATE"
  attach_detach_render_pending_result_matches "$destination" "$pending" && return 0
  _attachment_detach_step_refuse "$TRELLIS_EX_CONFLICT" render-conflict "$journal"
}

attach_detach_apply_renders() {
  local owner="$1" journal="$2" status
  # Mark 1, each render's restore and mark 2 run in one process
  # (_attachment_detach_renders_batch); it stops for each render's begin.
  while :; do
    _attachment_detach_renders_batch "$journal"
    status=$?
    case "$status" in
      0) return 0 ;;
      77) attach_detach_render_begin "$owner" "$journal" || return "$?" ;;
      *) _attachment_map_public_status "$status"; return "$?" ;;
    esac
  done
}


# Clone-local dispatcher state is not a project artifact. It survives linked
attach_hooks_managed_path() {
  printf '%s/state/git-hooks/%s\n' "$1" "$2"
}

_attach_hooks_is_husky_path() {
  local value="${1:-}"
  while [ "${#value}" -gt 1 ]; do
    case "$value" in
      */) value="${value%/}" ;;
      *) break ;;
    esac
  done
  case "$value" in
    .husky/_|*/.husky/_|.husky|*/.husky) return 0 ;;
    *) return 1 ;;
  esac
}

attach_hooks_refuse_husky_reset() {
  local root="$1" managed="$2" current="${3:-.husky/_}"
  attach_err "refusing attach: core.hooksPath is $(attach_diagnostic_escape "$current") in $(attach_diagnostic_escape "$root"). The Trellis managed dispatcher is $(attach_diagnostic_escape "$managed"). Husky prepare can reset core.hooksPath after a package install. To request a guarded repair, run trellis doctor --fix."
  return "$TRELLIS_EX_CONFLICT"
}

# Report measured core.hooksPath, expected managed dispatcher, likely Husky
# prepare cause (when husky-shaped), and the doctor --fix remedy when local
# core.hooksPath differs from $managed. Returns 1 when core.hooksPath already
# matches $managed (e.g. tampered dispatcher bytes).
attach_hooks_diagnose_path_mismatch() {
  local root="$1" managed="$2"
  local current="" current_rc=0 current_display root_display managed_display cause=""
  local raw_multi="" item="" escaped_item="" list="" has_husky=false
  [ -n "$root" ] && [ -n "$managed" ] || return 1
  if current="$(_attachment_hooks_current_path "$root" 2>/dev/null)"; then
    current_rc=0
  else
    current_rc=$?
  fi
  if [ "$current_rc" -eq 0 ] && [ "$current" = "$managed" ]; then
    return 1
  fi
  root_display="$(attach_diagnostic_escape "$root")" || return 1
  managed_display="$(attach_diagnostic_escape "$managed")" || return 1
  case "$current_rc" in
    0)
      if [ -z "$current" ]; then
        if git -C "$root" config --local --get-all core.hooksPath >/dev/null 2>&1; then
          current_display="''"
        else
          current_display='<unset>'
        fi
      else
        current_display="$(attach_diagnostic_escape "$current")" || return 1
        if _attach_hooks_is_husky_path "$current"; then
          cause=' (likely cause: Husky prepare after a package install)'
        fi
      fi
      attach_err "core.hooksPath is $current_display in $root_display; expected the Trellis managed dispatcher $managed_display$cause; run trellis doctor --fix"
      return 0
      ;;
    3)
      raw_multi="$(git -C "$root" config --local --get-all core.hooksPath 2>/dev/null && printf .)" || raw_multi=""
      raw_multi="${raw_multi%.}"
      local remaining="$raw_multi"
      while [ -n "$remaining" ]; do
        case "$remaining" in
          *$'\n'*)
            item="${remaining%%$'\n'*}"
            remaining="${remaining#*$'\n'}"
            ;;
          *)
            item="$remaining"
            remaining=""
            ;;
        esac
        if [ -z "$item" ]; then
          escaped_item="''"
        else
          escaped_item="$(attach_diagnostic_escape "$item")" || escaped_item="$item"
          if _attach_hooks_is_husky_path "$item"; then
            has_husky=true
          fi
        fi
        if [ -z "$list" ]; then
          list="$escaped_item"
        else
          list="$list, $escaped_item"
        fi
      done
      if [ "$has_husky" = true ]; then
        cause=' (likely cause: Husky prepare after a package install)'
      fi
      attach_err "multiple local core.hooksPath values (${list:-<unknown>}) in $root_display; expected the Trellis managed dispatcher $managed_display$cause; run trellis doctor --fix"
      return 0
      ;;
    *)
      attach_err "could not read local core.hooksPath in $root_display; expected the Trellis managed dispatcher $managed_display; run trellis doctor --fix"
      return 0
      ;;
  esac
}

attach_hooks_diagnose_verify_failure() {
  local home="$1" owner="$2" target_root="${3:-}" enabled owner_root managed check_root
  [ -n "$home" ] && [ -f "$owner" ] && [ ! -L "$owner" ] || return 1
  enabled="$(jq -r '.git_hooks.enabled // false' "$owner" 2>/dev/null)" || return 1
  [ "$enabled" = true ] || return 1
  owner_root="$(jq -r '.worktree_root // empty' "$owner" 2>/dev/null)" || return 1
  managed="$(jq -r '.git_hooks.managed_hooks_path // empty' "$owner" 2>/dev/null)" || return 1
  [ -n "$managed" ] || return 1
  check_root="${target_root:-$owner_root}"
  [ -n "$check_root" ] || return 1
  attach_hooks_diagnose_path_mismatch "$check_root" "$managed"
}

attach_hooks_check_husky_reset() {
  local home="$1" checkout="$2" root="$3" managed owner
  managed="$(attach_hooks_managed_path "$home" "$checkout")" || return "$?"
  [ -d "$managed" ] && [ "$(_attachment_hooks_current_path "$root")" = .husky/_ ] || return 0
  # An initial attach may start with Husky. Only an existing hooks-enabled
  # owner makes this a shared dispatcher reset.
  for owner in "$home/state/attachments/$checkout/"*.json; do
    [ -f "$owner" ] && [ ! -L "$owner" ] || continue
    jq -e --arg checkout "$checkout" --arg managed "$managed" '
      .checkout_id == $checkout and .git_hooks.enabled == true and .git_hooks.managed_hooks_path == $managed
    ' "$owner" >/dev/null 2>&1 || continue
    attach_hooks_refuse_husky_reset "$root" "$managed"
    return "$?"
  done
  return 0
}

attach_hooks_write_file() {
  local path="$1" contents="$2" mode="$3" parent base temporary rc
  parent="$(dirname "$path")" || return "$TRELLIS_EX_STATE"
  base="$(basename "$path")" || return "$TRELLIS_EX_STATE"
  temporary="$(mktemp "$parent/.${base}.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  chmod "$mode" "$temporary" || { rm -f "$temporary"; return "$TRELLIS_EX_UNAVAILABLE"; }
  printf '%s\n' "$contents" > "$temporary" || { rm -f "$temporary"; return "$TRELLIS_EX_UNAVAILABLE"; }
  release_store_rename_no_clobber "$temporary" "$path"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    rm -f "$temporary"
    return "$rc"
  fi
}

# Creates every staged hook file in one exclusive fd pass (O_CREAT|O_EXCL|O_NOFOLLOW
# + fchmod on the open fd before writing), matching attach_hooks_write_file's
# atomic mode-on-create and conflict/unavailable exit codes.
attach_hooks_write_staged_files_batch() {
  local stage_dir="$1" rc=0 py_code
  shift
  [ "$#" -gt 0 ] && [ $(( $# % 3 )) -eq 0 ] || return "$TRELLIS_EX_STATE"
  py_code='import errno, os, sys
stage_dir = sys.argv[1]
ex_conflict, ex_unavailable, ex_state = (int(x) for x in sys.argv[2:5])
raw = sys.stdin.buffer.read()
if not raw.endswith(b"\0"):
    sys.exit(ex_state)
parts = raw[:-1].split(b"\0")
if len(parts) % 3 != 0:
    sys.exit(ex_state)
flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
for i in range(0, len(parts), 3):
    name = parts[i].decode("utf-8")
    mode_str = parts[i + 1].decode("ascii")
    body = parts[i + 2] + b"\n"
    if not name or "/" in name or name in (".", ".."):
        sys.exit(ex_state)
    mode = int(mode_str, 8)
    path = os.path.join(stage_dir, name)
    fd = -1
    try:
        fd = os.open(path, flags, 0o600)
        os.fchmod(fd, mode)
        view = memoryview(body)
        while view:
            written = os.write(fd, view)
            if written <= 0:
                raise OSError(errno.EIO, "short write")
            view = view[written:]
    except FileExistsError:
        sys.exit(ex_conflict)
    except OSError:
        if fd >= 0:
            try:
                os.unlink(path)
            except OSError:
                pass
        sys.exit(ex_unavailable)
    finally:
        if fd >= 0:
            os.close(fd)
'
  {
    while [ "$#" -gt 0 ]; do
      printf '%s\0%s\0%s\0' "$1" "$2" "$3"
      shift 3
    done
  } | /usr/bin/env LC_ALL=C python3 -B -I -c "$py_code" "$stage_dir" "$TRELLIS_EX_CONFLICT" "$TRELLIS_EX_UNAVAILABLE" "$TRELLIS_EX_STATE" || rc=$?
  return "$rc"
}

attach_hooks_create() {
  local hooks_root="$1" managed="$2" previous="$3" payload="$4" source="$5" manifest="$6" root="$7" temporary rc expected_shims name shim_body post_checkout pre_push
  local -a staged_files=()
  [ -n "${root:-}" ] || return "$TRELLIS_EX_STATE"
  _attachment_hooks_pre_push_source_valid "$source" || return "$TRELLIS_EX_STATE"
  # Capture the generator status before any hook files are published.
  # A failed command substitution used as an argument otherwise becomes a
  # successful write of an empty executable file.
  if ! post_checkout="$(_attachment_hooks_post_checkout_dispatcher_body "$payload" "$manifest")" ||
     ! pre_push="$(_attachment_hooks_pre_push_dispatcher_body "$payload" "$source" "$manifest")" ||
     [ -z "$post_checkout" ] || [ -z "$pre_push" ]; then
    attach_err "managed hook generation failed; no dispatcher was installed"
    return "$TRELLIS_EX_STATE"
  fi
  temporary="$(mktemp -d "$hooks_root/.git-hooks.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  chmod 700 "$temporary" || { rm -rf "$temporary"; return "$TRELLIS_EX_UNAVAILABLE"; }
  staged_files=(
    post-checkout 700 "$post_checkout"
    pre-push 700 "$pre_push"
    previous-hooks-path 600 "$previous"
    release-payload 600 "$payload"
    pre-push-source 600 "$source"
  )
  expected_shims=$(_attachment_hooks_expected_passthrough_names "$root" "$previous" "$payload") || {
    rm -rf "$temporary"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    shim_body=$(_attachment_hooks_shim_body_for "$name" "$previous" "$payload") || {
      rc=$?
      rm -rf "$temporary"
      return "$TRELLIS_EX_STATE"
    }
    staged_files+=("$name" 700 "$shim_body")
  done <<<"$expected_shims"
  attach_hooks_write_staged_files_batch "$temporary" "${staged_files[@]}" || {
    rc=$?
    rm -rf "$temporary"
    return "$rc"
  }
  if [ "${ATTACHMENT_FAULT_PHASE:-}" = hooks-staged ]; then
    rm -rf "$temporary"
    return "$TRELLIS_EX_UNAVAILABLE"
  fi
  release_store_rename_no_clobber "$temporary" "$managed"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    rm -rf "$temporary"
    return "$rc"
  fi
}
# Replace only a digest-pinned released shim. Swap leaves the old inode in the
# stage until it has been rechecked, so an unexpected file is never discarded.
attach_hooks_upgrade_released_shim() {
  local body
  body=$(_attachment_hooks_shim_body_for "$2" recorded "${4:-}") || return "$TRELLIS_EX_STATE"
  attach_hooks_swap_shim "$1" "$2" "$3" "$body" _attachment_hooks_released_shim_matches "$2"
}

# attach_hooks_swap_shim MANAGED NAME PARENT_ID BODY GUARD GUARD_ARG: replace
# MANAGED/NAME, which GUARD PATH GUARD_ARG must accept before and (as the
# swapped-out inode) after the exchange, with BODY in one rename swap, so the
# hook is never absent.
attach_hooks_swap_shim() (
  local managed=$1 name=$2 parent_id=$3 body=$4 guard=$5 guard_arg=${6:-} entry="$1/$2" stage="" old_id new_id
  "$guard" "$entry" "$guard_arg" || return "$TRELLIS_EX_CONFLICT"
  old_id=$(_attachment_fs_identity "$entry") || return "$TRELLIS_EX_CONFLICT"
  stage=$(mktemp "$managed/.trellis-shim-upgrade.XXXXXX") || return "$TRELLIS_EX_UNAVAILABLE"
  new_id=$(_attachment_fs_identity "$stage") || return "$TRELLIS_EX_CONFLICT"
  trap 'if [ -n "$stage" ] && _attachment_identity_matches "$stage" "$new_id" file; then rm -f "${stage:?}"; fi' EXIT
  chmod 700 "$stage" && printf '%s\n' "$body" > "$stage" || return "$TRELLIS_EX_UNAVAILABLE"
  [ "$(release_store_directory_identity "$managed")" = "$parent_id" ] || return "$TRELLIS_EX_CONFLICT"
  _attachment_identity_matches "$entry" "$old_id" file &&
    "$guard" "$entry" "$guard_arg" &&
    _attachment_identity_matches "$stage" "$new_id" file &&
    _attachment_hooks_file_matches "$stage" "$body" 700 || return "$TRELLIS_EX_CONFLICT"
  release_store_rename_swap "$stage" "$entry" || return "$?"
  if ! { [ "$(release_store_directory_identity "$managed")" = "$parent_id" ] &&
    _attachment_identity_matches "$stage" "$old_id" file &&
    "$guard" "$stage" "$guard_arg" &&
    _attachment_identity_matches "$entry" "$new_id" file &&
    _attachment_hooks_file_matches "$entry" "$body" 700; }; then
    # Put an unexpected swapped inode back when our replacement is still there.
    if _attachment_identity_matches "$entry" "$new_id" file; then
      release_store_rename_swap "$stage" "$entry" ||
        attach_err "could not restore swapped hook; preserve and inspect $(attach_diagnostic_escape "$stage")"
    fi
    return "$TRELLIS_EX_CONFLICT"
  fi
  rm -f "${stage:?}" || return "$TRELLIS_EX_UNAVAILABLE"
  stage=""
)

attach_hooks_upgrade_released_shims() {
  local managed=$1 previous=${2:-} payload=${3:-} parent_id entry name body
  # Default hooks dir shims (no recorded predecessor) were never released.
  [ -n "$previous" ] || return 0
  parent_id=$(release_store_directory_identity "$managed") || return "$TRELLIS_EX_CONFLICT"
  for entry in "$managed"/?* "$managed"/.[!.]* "$managed"/..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    name=${entry##*/}
    _attachment_hooks_is_passthrough_name "$name" || continue
    body=$(_attachment_hooks_shim_body_for "$name" recorded "$payload") || return "$TRELLIS_EX_STATE"
    _attachment_hooks_file_matches "$entry" "$body" 700 && continue
    attach_hooks_upgrade_released_shim "$managed" "$name" "$parent_id" "$payload" || return "$?"
  done
}

attach_hooks_recreate_missing_dispatchers() {
  local managed="$1" previous="$2" payload="$3" source="$4" manifest="$5" root="$6"
  local entry base missing=false dispatcher_missing=false shim_stale=false shim_legacy=false commit_msg_legacy=false post_checkout pre_push managed_dev_ino current_dev_ino expected_shims name shim_body
  [ -n "${root:-}" ] || return "$TRELLIS_EX_CONFLICT"
  [ -d "$managed" ] && [ ! -L "$managed" ] || return "$TRELLIS_EX_CONFLICT"
  _attachment_canonical_dir "$managed" || return "$TRELLIS_EX_CONFLICT"
  _attachment_mode_matches "$managed" 700 || return "$TRELLIS_EX_CONFLICT"
  for entry in "$managed"/?* "$managed"/.[!.]* "$managed"/..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    base="${entry##*/}"
    case "$base" in
      post-checkout|pre-push|previous-hooks-path|release-payload|pre-push-source) ;;
      *)
        _attachment_hooks_is_passthrough_name "$base" || return "$TRELLIS_EX_CONFLICT"
        ;;
    esac
  done
  _attachment_hooks_file_matches "$managed/previous-hooks-path" "$previous" 600 || return "$TRELLIS_EX_CONFLICT"
  _attachment_hooks_file_matches "$managed/release-payload" "$payload" 600 || return "$TRELLIS_EX_CONFLICT"
  _attachment_hooks_file_matches "$managed/pre-push-source" "$source" 600 || return "$TRELLIS_EX_CONFLICT"
  post_checkout="$(_attachment_hooks_post_checkout_dispatcher_body "$payload" "$manifest")" || return "$TRELLIS_EX_STATE"
  pre_push="$(_attachment_hooks_pre_push_dispatcher_body "$payload" "$source" "$manifest")" || return "$TRELLIS_EX_STATE"
  [ -n "$post_checkout" ] && [ -n "$pre_push" ] || return "$TRELLIS_EX_STATE"
  if [ ! -e "$managed/post-checkout" ] && [ ! -L "$managed/post-checkout" ]; then
    dispatcher_missing=true
    missing=true
  else
    _attachment_hooks_file_matches "$managed/post-checkout" "$post_checkout" 700 || return "$TRELLIS_EX_CONFLICT"
  fi
  if [ ! -e "$managed/pre-push" ] && [ ! -L "$managed/pre-push" ]; then
    dispatcher_missing=true
    missing=true
  else
    _attachment_hooks_file_matches "$managed/pre-push" "$pre_push" 700 || return "$TRELLIS_EX_CONFLICT"
  fi
  expected_shims=$(_attachment_hooks_expected_passthrough_names "$root" "$previous" "$payload") || return "$TRELLIS_EX_CONFLICT"
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if [ ! -e "$managed/$name" ] && [ ! -L "$managed/$name" ]; then
      missing=true
    else
      shim_body=$(_attachment_hooks_shim_body_for "$name" "$previous" "$payload") || return "$TRELLIS_EX_STATE"
      if ! _attachment_hooks_file_matches "$managed/$name" "$shim_body" 700; then
        # A commit-msg shim from before the check is replaced below.
        if [ "$name" = commit-msg ] && _attachment_hooks_legacy_commit_msg_shim_matches "$managed/$name" "$previous"; then
          commit_msg_legacy=true
          continue
        fi
        # Only a recorded predecessor's shim was ever released.
        [ -n "$previous" ] && _attachment_hooks_released_shim_matches "$managed/$name" "$name" ||
          return "$TRELLIS_EX_CONFLICT"
        shim_legacy=true
      fi
    fi
  done <<<"$expected_shims"
  for entry in "$managed"/?* "$managed"/.[!.]* "$managed"/..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    base="${entry##*/}"
    case "$base" in
      post-checkout|pre-push|previous-hooks-path|release-payload|pre-push-source) continue ;;
    esac
    _attachment_hooks_is_passthrough_name "$base" || return "$TRELLIS_EX_CONFLICT"
    if printf '%s\n' "$expected_shims" | grep -Fxq -- "$base"; then
      continue
    fi
    _attachment_hooks_shim_matches_for "$managed/$base" "$base" "$previous" "$payload" || return "$TRELLIS_EX_CONFLICT"
    shim_stale=true
  done
  [ "$missing" = true ] || [ "$shim_stale" = true ] || [ "$shim_legacy" = true ] || [ "$commit_msg_legacy" = true ] ||
    return "$TRELLIS_EX_CONFLICT"
  managed_dev_ino="$(release_store_directory_identity "$managed")" || return "$TRELLIS_EX_CONFLICT"
  if [ "$dispatcher_missing" = true ]; then
    [ -x /usr/bin/python3 ] || return "$TRELLIS_EX_UNAVAILABLE"
  /usr/bin/python3 -I - "$managed" "$managed_dev_ino" "$post_checkout" "$pre_push" <<'PY'
import errno
import os
import secrets
import stat
import sys

managed, expected_identity, post_checkout, pre_push = sys.argv[1:5]


def fail(code):
    raise SystemExit(code)


def parse_identity(value):
    parts = value.split(":", 1)
    if len(parts) != 2 or not all(part.isdigit() for part in parts):
        fail(17)
    return (int(parts[0]), int(parts[1]))


def identity_of(value):
    return (value.st_dev, value.st_ino)


def same_identity(value, expected):
    return identity_of(value) == expected


def checked_directory(descriptor, expected):
    value = os.fstat(descriptor)
    if not stat.S_ISDIR(value.st_mode) or not same_identity(value, expected):
        fail(17)


def remove_stage(parent_fd, name, expected):
    try:
        value = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
        if stat.S_ISREG(value.st_mode) and same_identity(value, expected):
            os.unlink(name, dir_fd=parent_fd)
    except OSError:
        pass


def write_missing(parent_fd, expected_directory, name, contents):
    try:
        existing = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    except FileNotFoundError:
        existing = None
    except OSError:
        fail(17)
    if existing is not None:
        return

    stage = None
    descriptor = None
    stage_identity = None
    data = (contents + "\n").encode("utf-8")
    for _ in range(32):
        candidate = ".trellis-hook-stage-" + secrets.token_hex(16)
        try:
            descriptor = os.open(
                candidate,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW,
                0o700,
                dir_fd=parent_fd,
            )
        except FileExistsError:
            continue
        except OSError:
            fail(18)
        stage = candidate
        break
    if stage is None:
        fail(18)

    try:
        offset = 0
        while offset < len(data):
            written = os.write(descriptor, data[offset:])
            if written <= 0:
                fail(18)
            offset += written
        os.fsync(descriptor)
        value = os.fstat(descriptor)
        if not stat.S_ISREG(value.st_mode):
            fail(17)
        stage_identity = identity_of(value)
    finally:
        if descriptor is not None:
            os.close(descriptor)

    try:
        checked_directory(parent_fd, expected_directory)
        value = os.stat(stage, dir_fd=parent_fd, follow_symlinks=False)
        if not stat.S_ISREG(value.st_mode) or not same_identity(value, stage_identity):
            fail(17)
        os.link(
            stage,
            name,
            src_dir_fd=parent_fd,
            dst_dir_fd=parent_fd,
            follow_symlinks=False,
        )
    except FileExistsError:
        fail(17)
    except OSError as error:
        if error.errno in (errno.EEXIST, errno.ENOENT, errno.ELOOP):
            fail(17)
        fail(18)
    finally:
        if stage_identity is not None:
            remove_stage(parent_fd, stage, stage_identity)


expected = parse_identity(expected_identity)
if not getattr(os, "O_DIRECTORY", 0) or not getattr(os, "O_NOFOLLOW", 0):
    fail(18)
try:
    managed_fd = os.open(managed, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
except OSError:
    fail(17)
try:
    checked_directory(managed_fd, expected)
    write_missing(managed_fd, expected, "post-checkout", post_checkout)
    write_missing(managed_fd, expected, "pre-push", pre_push)
    checked_directory(managed_fd, expected)
except SystemExit:
    raise
except OSError:
    fail(18)
finally:
    os.close(managed_fd)
PY
  case "$?" in
    0) ;;
    17) return "$TRELLIS_EX_CONFLICT" ;;
    *) return "$TRELLIS_EX_UNAVAILABLE" ;;
  esac
  fi
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if [ "$name" = commit-msg ] && [ "$commit_msg_legacy" = true ]; then
      shim_body=$(_attachment_hooks_shim_body_for "$name" "$previous" "$payload") || return "$TRELLIS_EX_STATE"
      attach_hooks_swap_shim "$managed" "$name" "$managed_dev_ino" "$shim_body" \
        _attachment_hooks_legacy_commit_msg_shim_matches "$previous" || return "$?"
      continue
    fi
    if [ ! -e "$managed/$name" ] && [ ! -L "$managed/$name" ]; then
      shim_body=$(_attachment_hooks_shim_body_for "$name" "$previous" "$payload") || return "$TRELLIS_EX_STATE"
      current_dev_ino="$(release_store_directory_identity "$managed")" || return "$TRELLIS_EX_CONFLICT"
      [ "$current_dev_ino" = "$managed_dev_ino" ] || return "$TRELLIS_EX_CONFLICT"
      attach_hooks_write_file "$managed/$name" "$shim_body" 700 || return "$?"
    fi
  done <<<"$expected_shims"
  for entry in "$managed"/?* "$managed"/.[!.]* "$managed"/..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    base="${entry##*/}"
    case "$base" in
      post-checkout|pre-push|previous-hooks-path|release-payload|pre-push-source) continue ;;
    esac
    _attachment_hooks_is_passthrough_name "$base" || return "$TRELLIS_EX_CONFLICT"
    if printf '%s\n' "$expected_shims" | grep -Fxq -- "$base"; then
      continue
    fi
    _attachment_hooks_shim_matches_for "$managed/$base" "$base" "$previous" "$payload" || return "$TRELLIS_EX_CONFLICT"
    current_dev_ino="$(release_store_directory_identity "$managed")" || return "$TRELLIS_EX_CONFLICT"
    [ "$current_dev_ino" = "$managed_dev_ino" ] || return "$TRELLIS_EX_CONFLICT"
    rm -f "$managed/$base" || return "$TRELLIS_EX_UNAVAILABLE"
  done
  attach_hooks_upgrade_released_shims "$managed" "$previous" "$payload" || return "$?"
}


attach_hooks_plan() {
  local home="$1" identity="$2" exclude="$3" root checkout managed current previous source
  root="$(printf '%s\n' "$identity" | jq -r '.root')" || return "$TRELLIS_EX_STATE"
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  managed="$(attach_hooks_managed_path "$home" "$checkout")" || return "$TRELLIS_EX_STATE"
  current="$(attach_detach_hooks_current "$root")" || return "$?"
  if [ "$current" = "$managed" ]; then
    previous="$(_attachment_hooks_read_sidecar "$managed/previous-hooks-path" true)" || return "$TRELLIS_EX_CONFLICT"
    source="$(_attachment_hooks_read_sidecar "$managed/pre-push-source")" || return "$TRELLIS_EX_CONFLICT"
    [ "$previous" != "$managed" ] || return "$TRELLIS_EX_CONFLICT"
  else
    previous="$current"
    source="$(_attachment_hooks_pre_push_source_for_root "$root")" || return "$TRELLIS_EX_STATE"
  fi
  if [ "$(printf '%s\n' "$exclude" | jq -r '.managed_by_attachment')" != true ]; then
    printf '%s\n' '{"enabled":false}'
    return 0
  fi
  _attachment_hooks_pre_push_source_valid "$source" || return "$TRELLIS_EX_STATE"
  trellis_jq -cn --arg managed "$managed" --arg previous "$previous" --arg source "$source" '
    {
      enabled: true,
      managed_hooks_path: $managed,
      previous_hooks_path: (if $previous == "" then null else $previous end),
      pre_push_source: $source
    }'
}

attach_hooks_install() {
  local operation="$1" home="$2" owner="$3" locked_identity="$4" locked_root_dev_ino="$5" locked_common_dev_ino="$6"
  local expected_owner_sha256="${7:-}" expected_owner_parent_dev_ino="${8:-}"
  local enabled managed checkout root previous release payload source manifest carrier reconcile current hooks_root state_status
  [ "$#" -eq 6 ] || [ "$#" -eq 8 ] || return "$TRELLIS_EX_STATE"
  [ -n "$locked_identity" ] && [ -n "$locked_root_dev_ino" ] && [ -n "$locked_common_dev_ino" ] || return "$TRELLIS_EX_STATE"
  [ -f "$owner" ] && [ ! -L "$owner" ] || return "$TRELLIS_EX_STATE"
  attach_expected_owner_state_matches "$owner" "$expected_owner_sha256" "$expected_owner_parent_dev_ino" || return "$?"
  { IFS= read -r -d '' enabled && IFS= read -r -d '' managed && IFS= read -r -d '' checkout &&
    IFS= read -r -d '' root && IFS= read -r -d '' previous && IFS= read -r -d '' release &&
    IFS= read -r -d '' source; } < <(jq -j '
    [(if .git_hooks.enabled == true then "true" else "false" end),
     (.git_hooks.managed_hooks_path // ""), (.checkout_id // ""), (.worktree_root // ""),
     (.git_hooks.previous_hooks_path // ""), (.release // ""), (.git_hooks.pre_push_source // "")][]
    | ., "\u0000"' "$owner") || return "$TRELLIS_EX_STATE"
  [ "$enabled" = true ] || return 0
  _attachment_hooks_post_checkout_filters_prime || true
  attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino" >/dev/null || return "$?"
  [ "$managed" = "$(attach_hooks_managed_path "$home" "$checkout")" ] || {
    attach_err "managed hooks path mismatch for checkout $checkout: $(attach_diagnostic_escape "$managed")"
    return "$TRELLIS_EX_CONFLICT"
  }
  _attachment_hooks_pre_push_source_valid "$source" || return "$TRELLIS_EX_STATE"
  attach_locate_release "$home" "$release" || return "$?"
  payload="$_ATTACH_LOCATED_RELEASE/payload"
  manifest="$(_attachment_hooks_release_manifest_sha256 "$payload")" || return "$TRELLIS_EX_STATE"
  reconcile="$payload/scripts/seed-inheritance-symlinks.sh"
  carrier="$payload/$source"
  _attachment_canonical_file "$reconcile" && [ -x "$reconcile" ] || return "$TRELLIS_EX_STATE"
  _attachment_canonical_file "$carrier" && [ -x "$carrier" ] || return "$TRELLIS_EX_STATE"
  current="$(attach_detach_hooks_current "$root")" || return "$?"
  if [ "$operation" = reattach ] && [ "$current" = .husky/_ ] && [ -d "$managed" ]; then
    # Husky does not take the Trellis checkout lock and can write after the
    # earlier check. Use the hooksPath read that decides whether to relink.
    attach_hooks_refuse_husky_reset "$root" "$managed"
    return "$?"
  fi
  [ "$current" = "$previous" ] || [ "$current" = "$managed" ] || {
    if _attach_hooks_is_husky_path "$current"; then
      attach_hooks_refuse_husky_reset "$root" "$managed" "$current"
      return "$?"
    fi
    local current_display
    if [ -z "$current" ] && ! git -C "$root" config --local --get-all core.hooksPath >/dev/null 2>&1; then
      current_display='<unset>'
    else
      current_display="$(attach_diagnostic_escape "$current")"
    fi
    attach_err "refusing attach: core.hooksPath for $(attach_diagnostic_escape "$root") is $current_display; expected $(attach_diagnostic_escape "$previous") or managed $(attach_diagnostic_escape "$managed"); run trellis doctor --fix"
    return "$TRELLIS_EX_CONFLICT"
  }
  attach_expected_owner_state_matches "$owner" "$expected_owner_sha256" "$expected_owner_parent_dev_ino" || return "$?"
  hooks_root="$home/state/git-hooks"
  _attachment_ensure_private_dir "$hooks_root" || return "$TRELLIS_EX_UNAVAILABLE"
  if [ ! -e "$managed" ] && [ ! -L "$managed" ]; then
    attach_hooks_create "$hooks_root" "$managed" "$previous" "$payload" "$source" "$manifest" "$root" || return "$?"
  else
    state_status=0
    _attachment_hooks_state_matches "$home" "$owner" || state_status=$?
    if [ "$state_status" -ne 0 ]; then
      attach_hooks_recreate_missing_dispatchers "$managed" "$previous" "$payload" "$source" "$manifest" "$root" || return "$?"
    else
      attach_hooks_upgrade_released_shims "$managed" "$previous" "$payload" || return "$?"
    fi
  fi
  if [ "$current" != "$managed" ]; then
    attach_expected_owner_state_matches "$owner" "$expected_owner_sha256" "$expected_owner_parent_dev_ino" || return "$?"
    attach_relink_set_hooks_path_pinned "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino" "$managed" || return "$?"
  fi
  _attachment_verify_managed_hooks "$home" "$owner" || {
    local verify_rc=$?
    attach_hooks_diagnose_verify_failure "$home" "$owner" "$root" || true
    return "$verify_rc"
  }
  _attachment_hooks_digest_memo_write "$home" "$payload" "$manifest" "$source" ||
    _attachment_diag "could not record the managed hook digests; the post-checkout fast path will take the full reconcile"
  attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino" >/dev/null
}

attach_hooks_remove() {
  local home="$1" owner="$2" enabled managed entry base rc
  enabled="$(printf '%s\n' "$owner" | jq -r '.git_hooks.enabled // false')" || return "$TRELLIS_EX_STATE"
  [ "$enabled" = true ] || return 0
  managed="$(printf '%s\n' "$owner" | jq -r '.git_hooks.managed_hooks_path // empty')" || return "$TRELLIS_EX_STATE"
  if [ ! -e "$managed" ] && [ ! -L "$managed" ]; then
    return 0
  fi
  _attachment_hooks_state_owned_matches_data "$home" "$owner" false || {
    rc=$?
    [ "$rc" -ne "$TRELLIS_EX_CONFLICT" ] ||
      attach_err "refusing to remove managed hooks: $(attach_diagnostic_escape "$managed") no longer matches the recorded dispatcher; run trellis doctor --fix, then rerun"
    return "$rc"
  }
  rm -f "$managed/post-checkout" "$managed/pre-push" "$managed/previous-hooks-path" \
    "$managed/release-payload" "$managed/pre-push-source" || return "$TRELLIS_EX_UNAVAILABLE"
  for entry in "$managed"/?* "$managed"/.[!.]* "$managed"/..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    base=${entry##*/}
    case "$base" in
      post-checkout|pre-push|previous-hooks-path|release-payload|pre-push-source) continue ;;
    esac
    _attachment_hooks_is_passthrough_name "$base" || {
      attach_err "refusing to remove managed hooks: $(attach_diagnostic_escape "$entry") is not a Trellis hook; move it out of $(attach_diagnostic_escape "$managed"), then rerun"
      return "$TRELLIS_EX_CONFLICT"
    }
    rm -f "$entry" || return "$TRELLIS_EX_UNAVAILABLE"
  done
  rmdir "$managed" 2>/dev/null || return "$TRELLIS_EX_UNAVAILABLE"
}

attach_detach_hooks_current() {
  local root="$1" values rc
  values="$(git -C "$root" config --local --get-all core.hooksPath 2>/dev/null)"
  rc=$?
  case "$rc" in
    0)
      [ "$(printf '%s\n' "$values" | wc -l | tr -d ' ')" -eq 1 ] || {
        attach_err "refusing detach: core.hooksPath has more than one value in $(attach_diagnostic_escape "$root"); keep one with git config --local core.hooksPath, then rerun"
        return "$TRELLIS_EX_CONFLICT"
      }
      printf '%s\n' "$values"
      ;;
    1) printf '\n' ;;
    *) return "$TRELLIS_EX_STATE" ;;
  esac
}

attach_detach_hooks_preflight() {
  local owner="$1" root enabled managed current current_display root_display managed_display
  enabled="$(printf '%s\n' "$owner" | jq -r '.git_hooks.enabled // false')" || return "$TRELLIS_EX_STATE"
  [ "$enabled" = true ] || return 0
  root="$(printf '%s\n' "$owner" | jq -r '.worktree_root')" || return "$TRELLIS_EX_STATE"
  managed="$(printf '%s\n' "$owner" | jq -r '.git_hooks.managed_hooks_path // empty')" || return "$TRELLIS_EX_STATE"
  [ -n "$managed" ] || return "$TRELLIS_EX_STATE"
  current="$(attach_detach_hooks_current "$root")" || return "$?"
  [ -n "$current" ] || current='<unset>'
  [ "$current" = "$managed" ] || {
    current_display="$(attach_diagnostic_escape "$current")" || return "$TRELLIS_EX_STATE"
    root_display="$(attach_diagnostic_escape "$root")" || return "$TRELLIS_EX_STATE"
    managed_display="$(attach_diagnostic_escape "$managed")" || return "$TRELLIS_EX_STATE"
    attach_err "refusing detach: core.hooksPath is $current_display in $root_display; the Trellis managed dispatcher is $managed_display; run trellis doctor --fix, which repairs it only when it is safe"
    return "$TRELLIS_EX_CONFLICT"
  }
}

attach_detach_restore_hooks() {
  local owner="$1" root enabled managed previous current home
  enabled="$(printf '%s\n' "$owner" | jq -r '.git_hooks.enabled // false')" || return "$TRELLIS_EX_STATE"
  [ "$enabled" = true ] || return 0
  root="$(printf '%s\n' "$owner" | jq -r '.worktree_root')" || return "$TRELLIS_EX_STATE"
  managed="$(printf '%s\n' "$owner" | jq -r '.git_hooks.managed_hooks_path // empty')" || return "$TRELLIS_EX_STATE"
  previous="$(printf '%s\n' "$owner" | jq -r '.git_hooks.previous_hooks_path // empty')" || return "$TRELLIS_EX_STATE"
  current="$(attach_detach_hooks_current "$root")" || return "$?"
  if [ "$current" = "$managed" ]; then
    if [ -n "$previous" ]; then
      git -C "$root" config --local core.hooksPath "$previous" || return "$TRELLIS_EX_UNAVAILABLE"
    else
      git -C "$root" config --local --unset-all core.hooksPath 2>/dev/null || return "$TRELLIS_EX_UNAVAILABLE"
    fi
  elif [ "$current" != "$previous" ]; then
    attach_err "refusing detach: core.hooksPath for $(attach_diagnostic_escape "$root") is $(attach_diagnostic_escape "$current"); expected managed $(attach_diagnostic_escape "$managed") or previous $(attach_diagnostic_escape "$previous")"
    return "$TRELLIS_EX_CONFLICT"
  fi
  current="$(attach_detach_hooks_current "$root")" || return "$?"
  [ "$current" = "$previous" ] || {
    attach_err "detach failed to restore core.hooksPath for $(attach_diagnostic_escape "$root"): expected $(attach_diagnostic_escape "$previous"), found $(attach_diagnostic_escape "$current")"
    return "$TRELLIS_EX_CONFLICT"
  }
  if [ -z "$previous" ]; then
    attach_err "pushes from $(attach_diagnostic_escape "$root") are now UNGATED until re-attach (restored hooks path is unset)"
  elif [ ! -d "$previous" ] || [ -L "$previous" ]; then
    attach_err "pushes from $(attach_diagnostic_escape "$root") are now UNGATED until re-attach (restored hooks path is missing: $(attach_diagnostic_escape "$previous"))"
  elif [ ! -f "$previous/pre-push" ] || [ ! -x "$previous/pre-push" ]; then
    attach_err "pushes from $(attach_diagnostic_escape "$root") are now UNGATED until re-attach (restored hooks path has no effective pre-push: $(attach_diagnostic_escape "$previous"))"
  fi
  home="$(trellis_home_resolve "")" || return "$?"
  attach_hooks_remove "$home" "$owner"
}

attach_detach_transfer_exclude() {
  local external="$1" home="${2:-}" transfer path expected after expected_sha actual_canonical actual_sha actual_mode
  transfer="$(printf '%s\n' "$external" | jq -c '.transfer // null')" || return "$TRELLIS_EX_STATE"
  [ "$transfer" = null ] && return 0
  path="$(printf '%s\n' "$transfer" | jq -r '.owner_path')" || return "$TRELLIS_EX_STATE"
  expected="$(printf '%s\n' "$transfer" | jq -c '.expected')" || return "$TRELLIS_EX_STATE"
  after="$(printf '%s\n' "$transfer" | jq -c '.after')" || return "$TRELLIS_EX_STATE"
  if _attachment_detach_file_matches_data "$path" "$after"; then return 0; fi
  _attachment_detach_file_matches_data "$path" "$expected" || {
    expected_sha="$(printf '%s\n' "$expected" | jq -cS . 2>/dev/null | attach_sha_text 2>/dev/null)" || expected_sha="unknown"
    [ -n "$expected_sha" ] || expected_sha="unknown"
    actual_canonical="$(jq -cS . "$path" 2>/dev/null)" || actual_canonical=""
    if [ -n "$actual_canonical" ]; then
      actual_sha="$(printf '%s\n' "$actual_canonical" | attach_sha_text)" || actual_sha="unknown"
    else
      actual_sha="unparseable"
    fi
    actual_mode="$(_attachment_mode "$path" 2>/dev/null)" || actual_mode="unknown"
    attach_err "detach owner transfer mismatch: $(attach_diagnostic_escape "$path") (expected content sha256 $expected_sha; actual content sha256 $actual_sha mode $actual_mode)"
    return "$TRELLIS_EX_CONFLICT"
  }
  _attachment_verify_detach_owner_artifacts "$path" "$home" || {
    attach_err "detach owner artifacts no longer match the committed record: $(attach_diagnostic_escape "$path")"
    return "$TRELLIS_EX_CONFLICT"
  }
  _attachment_write_json "$path" "$after"
}
attach_detach_rebase_shared_restore() {
  local home="$1" journal="$2" original external phase action checkout owner_path owner record
  local owners='[]' candidate expected after transfer
  original="$(jq -c '.original_owner' "$journal")" || return "$TRELLIS_EX_STATE"
  external="$(jq -c '.external' "$journal")" || return "$TRELLIS_EX_STATE"
  [ "$(jq -r '.owner_committed' "$journal")" = true ] ||
    { _attachment_detach_step_refuse "$TRELLIS_EX_CONFLICT" journal-phase-conflict "$journal"; return "$?"; }
  phase="$(printf '%s\n' "$external" | jq -r '.phase')" || return "$TRELLIS_EX_STATE"
  action="$(printf '%s\n' "$external" | jq -r '.exclude_action')" || return "$TRELLIS_EX_STATE"
  [ "$action" = restore ] || return 0
  case "$phase" in
    0|1|2) ;;
    3|4|5) return 0 ;;
    *) _attachment_detach_step_refuse "$TRELLIS_EX_CONFLICT" journal-phase-conflict "$journal"; return "$?" ;;
  esac
  checkout="$(printf '%s\n' "$original" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  owner_path="$(attach_detach_owner_files "$home" "$checkout")" || return "$?"
  while IFS= read -r owner; do
    [ -n "$owner" ] || continue
    attachment_verify_detach "$home" "$owner" || return "$?"
    record="$(jq -cS . "$owner")" || return "$TRELLIS_EX_STATE"
    owners="$(trellis_jq -cn --argjson current "$owners" --arg path "$owner" --argjson record "$record" \
      '$current + [{path:$path,record:$record}]')" || return "$TRELLIS_EX_STATE"
  done <<< "$owner_path"
  [ "$(printf '%s\n' "$owners" | jq 'length')" -gt 0 ] || return 0
  attach_exclude_verify_state "$(printf '%s\n' "$original" | jq -c '.exclude')" || return "$?"
  if [ "$(printf '%s\n' "$original" | jq -r '.git_hooks.enabled // false')" = true ]; then
    attach_detach_hooks_preflight "$original" || return "$?"
  fi
  candidate="$(printf '%s\n' "$owners" | jq -c '.[0]')" || return "$TRELLIS_EX_STATE"
  expected="$(printf '%s\n' "$candidate" | jq -c '.record')" || return "$TRELLIS_EX_STATE"
  after="$(printf '%s\n' "$expected" | trellis_jq -c \
    --argjson exclude "$(printf '%s\n' "$original" | jq -c '.exclude')" \
    --arg hash "$(printf '%s\n' "$original" | jq -r '.exclude_block_hash')" \
    --argjson hooks "$(printf '%s\n' "$original" | jq -c '.git_hooks // null')" \
    '.exclude = $exclude | .exclude_block_hash = $hash
     | if $hooks == null then del(.git_hooks) else .git_hooks = $hooks end')" || return "$TRELLIS_EX_STATE"
  transfer="$(trellis_jq -cn --arg path "$(printf '%s\n' "$candidate" | jq -r '.path')" \
    --argjson expected "$expected" --argjson after "$after" '{owner_path:$path,expected:$expected,after:$after}')" || return "$TRELLIS_EX_STATE"
  _attachment_detach_journal_update "$journal" --argjson transfer "$transfer" '
    if .owner_committed == true and .external.phase >= 0 and .external.phase < 3
      and .external.exclude_action == "restore" and .external.transfer == null
    then .external.exclude_action = "transfer" | .external.transfer = $transfer | .external.restore_hooks = false
    else error("invalid shared detach rebase") end
  ' || return "$?"
  _attachment_detach_journal_valid "$journal" || return "$?"
  if [ "${ATTACHMENT_FAULT_PHASE:-}" = detach-rebase-transfer-pending ]; then
    return "$TRELLIS_EX_UNAVAILABLE"
  fi
}


# A completed exact clear needs no second registry write. The checkout lock
# excludes another attachment binding while this read-only receipt is checked;
# registry writers publish whole snapshots atomically. Legacy journals whose
# binding remains still take the ordinary locked CAS path below.
attach_detach_registry_already_clear() {
  local home="$1" original="$2" checkout worktree state holder link
  checkout="$(printf '%s\n' "$original" | jq -r '.checkout_id')" || return 1
  worktree="$(printf '%s\n' "$original" | jq -r '.worktree_id')" || return 1
  link="$(_attachment_checkout_lock_path "$home" "$checkout")"
  holder="${_ATTACHMENT_CHECKOUT_LOCK_HOLDER:-}"
  [ -n "$holder" ] && [ "${_ATTACHMENT_CHECKOUT_LOCK_LINK:-}" = "$link" ] && [ -L "$link" ] || return 1
  [ "$(dirname "$holder")/$(readlink "$link")" = "$holder" ] || return 1
  state="$(local_registry_read_diagnostic_state "$home")" || return 1
  local_registry_validate_bound_row_identity "$state" "$checkout" "$worktree" || return 1
  printf '%s\n' "$state" | jq -e --argjson original "$original" '
    (.projects[$original.fleet + "/" + $original.project_id]
      .checkouts[$original.checkout_id].worktrees[$original.worktree_id].attachment_id // null) == null
  ' >/dev/null
}

# A finish that cannot complete its renders, named (shared with the native
# detach program, which calls it as a leaf).
attach_detach_finish_refusal() {
  case "$1" in
    renders) attach_err "detach journal cannot finish renders: $(attach_diagnostic_escape "$2") (phase $3; render_phase $4 of $5; render_pending $6)" ;;
    removal) attach_err "detach journal cannot finish: $(attach_diagnostic_escape "$2") (phase $3) still carries a removal claim" ;;
    *) return "$TRELLIS_EX_STATE" ;;
  esac
  return "$TRELLIS_EX_CONFLICT"
}

# The finish runs in the native detach program under this shell's worktree
# lock (spec 075 T4b); the shell finish below stays as its reference.
_attach_detach_finish_journal_native() {
  local home="$1" journal="$2" holder="${_ATTACHMENT_LOCK_HOLDER:-}" owner_pid
  [ -n "$holder" ] || return 1
  owner_pid="$(jq -r '.pid' "$holder/owner.json")" || return 1
  _ATTACHMENT_CHECKOUT_LOCK_HOLDER="${_ATTACHMENT_CHECKOUT_LOCK_HOLDER:-}" \
    _ATTACHMENT_CHECKOUT_LOCK_LINK="${_ATTACHMENT_CHECKOUT_LOCK_LINK:-}" \
    TRELLIS_DETACH_BASH="$BASH" \
    _attachment_detach_python_filters finish "${ATTACHMENT_ACTION:-}" "$journal" "$holder" "$owner_pid" "$home"
}

attach_exclude_plan_rewrite() (
  local record="$1" next_owner="$2"
  local exclude_json path common managed_by before_mode before_hash before64
  local old_block_file new_block_file live_after_file orig_before_file owner_after_file
  local new_block_hash new_block64 live_after_hash live_after64 owner_after_hash owner_after64
  local orig_before_exists orig_before_hash orig_before64 rc
  exclude_json="$(printf '%s\n' "$record" | jq -c '.exclude')" || return "$TRELLIS_EX_STATE"
  managed_by="$(printf '%s\n' "$exclude_json" | jq -r '.managed_by_attachment')" || return "$TRELLIS_EX_STATE"
  [ "$managed_by" = true ] || {
    attach_err 'partial harness detach requires exclude.managed_by_attachment == true'
    return "$TRELLIS_EX_CONFLICT"
  }
  path="$(printf '%s\n' "$exclude_json" | jq -r '.path')" || return "$TRELLIS_EX_STATE"
  common="$(printf '%s\n' "$exclude_json" | jq -r '.git_common_dir')" || return "$TRELLIS_EX_STATE"
  [ "$path" = "$common/info/exclude" ] && [ -f "$path" ] && [ ! -L "$path" ] || {
    attach_err "managed exclude file is unavailable or unsafe: $(attach_diagnostic_escape "$path")"
    return "$TRELLIS_EX_CONFLICT"
  }
  before_mode="$(attach_mode_json "$path")" || return "$?"
  before_hash="$(attach_sha_file "$path")" || return "$?"
  before64="$(attach_base64_file "$path")" || return "$?"
  old_block_file="$(mktemp "${TMPDIR:-/tmp}/trellis.exclude.old.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  new_block_file="$(mktemp "${TMPDIR:-/tmp}/trellis.exclude.new.XXXXXX")" || { rm -f "$old_block_file"; return "$TRELLIS_EX_UNAVAILABLE"; }
  live_after_file="$(mktemp "${TMPDIR:-/tmp}/trellis.exclude.live.XXXXXX")" || { rm -f "$old_block_file" "$new_block_file"; return "$TRELLIS_EX_UNAVAILABLE"; }
  orig_before_file="$(mktemp "${TMPDIR:-/tmp}/trellis.exclude.origbefore.XXXXXX")" || { rm -f "$old_block_file" "$new_block_file" "$live_after_file"; return "$TRELLIS_EX_UNAVAILABLE"; }
  owner_after_file="$(mktemp "${TMPDIR:-/tmp}/trellis.exclude.ownerafter.XXXXXX")" || { rm -f "$old_block_file" "$new_block_file" "$live_after_file" "$orig_before_file"; return "$TRELLIS_EX_UNAVAILABLE"; }
  trap 'rm -f "$old_block_file" "$new_block_file" "$live_after_file" "$orig_before_file" "$owner_after_file"' EXIT
  attach_decode_base64 "$(printf '%s\n' "$exclude_json" | jq -r '.managed_block_base64')" > "$old_block_file" || return "$TRELLIS_EX_STATE"
  [ "$(attach_sha_file "$old_block_file")" = "$(printf '%s\n' "$exclude_json" | jq -r '.managed_block_sha256')" ] || return "$TRELLIS_EX_STATE"
  {
    printf '%s\n' "$ATTACH_EXCLUDE_BEGIN"
    # Keep exactly the state excludes the original block carried: a block
    # written before they existed stays byte-identical apart from the harness.
    printf '%s\n' "$next_owner" | jq -r --rawfile old "$old_block_file" '
      ($old | split("\n")) as $old_lines
      | ["/.trellis/runtime"]
      + [.artifacts[] | select(.kind != "parent") | "/" + .path]
      + [$ARGS.positional[] | select(IN($old_lines[]))]
      | unique | sort | .[]
    ' --args "${SURFACE_PLAN_STATE_EXCLUDES[@]}"
    printf '%s\n' "$ATTACH_EXCLUDE_END"
  } > "$new_block_file" || return "$TRELLIS_EX_STATE"
  python3 -I - "$path" "$old_block_file" "$new_block_file" "$live_after_file" <<'PY'
import sys
source_path, old_path, new_path, out_path = sys.argv[1:5]
begin = b"# --- Trellis local attachment exclude block ---"
end = b"# --- end Trellis local attachment exclude block ---"
def fail(code):
    raise SystemExit(code)
def lines_with_offsets(data):
    start = 0
    while start < len(data):
        nl = data.find(b"\n", start)
        if nl < 0:
            yield data[start:], start, len(data), False
            return
        yield data[start:nl + 1], start, nl + 1, True
        start = nl + 1
try:
    source = open(source_path, "rb").read()
    expected = open(old_path, "rb").read()
    replacement = open(new_path, "rb").read()
except OSError:
    fail(18)
if not expected.startswith(begin + b"\n") or not expected.endswith(end + b"\n"):
    fail(17)
if not replacement.startswith(begin + b"\n") or not replacement.endswith(end + b"\n"):
    fail(19)
counts = [0, 0]
inside = False
b_start = None
b_lines = []
matches = []
for line, off, next_off, term in lines_with_offsets(source):
    body = line[:-1] if term else line
    if not inside:
        if body == begin:
            counts[0] += 1
            if not term or matches:
                fail(17)
            inside = True
            b_start = off
            b_lines = [line]
        elif body == end:
            fail(17)
    else:
        if body == begin:
            fail(17)
        b_lines.append(line)
        if body == end:
            counts[1] += 1
            if not term or b"".join(b_lines) != expected:
                fail(17)
            matches.append((b_start, next_off))
            inside = False
            b_lines = []
if counts != [1, 1] or inside or len(matches) != 1:
    fail(17)
s_off, e_off = matches[0]
try:
    open(out_path, "wb").write(source[:s_off] + replacement + source[e_off:])
except OSError:
    fail(18)
PY
  rc=$?
  case "$rc" in
    0) ;;
    17)
      attach_err "managed exclude block is tampered or duplicated for $(attach_diagnostic_escape "$path")"
      return "$TRELLIS_EX_CONFLICT"
      ;;
    18) return "$TRELLIS_EX_UNAVAILABLE" ;;
    *) return "$TRELLIS_EX_STATE" ;;
  esac
  orig_before_exists="$(printf '%s\n' "$exclude_json" | jq -r '.before_exists')" || return "$TRELLIS_EX_STATE"
  orig_before_hash="$(printf '%s\n' "$exclude_json" | jq -r '.before_sha256')" || return "$TRELLIS_EX_STATE"
  orig_before64="$(printf '%s\n' "$exclude_json" | jq -r '.before_base64')" || return "$TRELLIS_EX_STATE"
  if [ "$orig_before_exists" = true ]; then
    attach_decode_base64 "$orig_before64" > "$orig_before_file" || return "$TRELLIS_EX_STATE"
  else
    : > "$orig_before_file" || return "$TRELLIS_EX_UNAVAILABLE"
  fi
  [ "$(attach_sha_file "$orig_before_file")" = "$orig_before_hash" ] || return "$TRELLIS_EX_STATE"
  attach_exclude_compose "$orig_before_file" "$owner_after_file" "$new_block_file" || return "$?"
  new_block_hash="$(attach_sha_file "$new_block_file")" || return "$?"
  new_block64="$(attach_base64_file "$new_block_file")" || return "$?"
  live_after_hash="$(attach_sha_file "$live_after_file")" || return "$?"
  live_after64="$(attach_base64_file "$live_after_file")" || return "$?"
  owner_after_hash="$(attach_sha_file "$owner_after_file")" || return "$?"
  owner_after64="$(attach_base64_file "$owner_after_file")" || return "$?"
  trellis_jq -cnS \
    --argjson next "$next_owner" \
    --arg path "$path" \
    --arg before_hash "$before_hash" --arg before64 "$before64" --arg before_mode "$before_mode" \
    --arg live_after_hash "$live_after_hash" --arg live_after64 "$live_after64" \
    --arg block_hash "$new_block_hash" --arg block64 "$new_block64" \
    --arg owner_after_hash "$owner_after_hash" --arg owner_after64 "$owner_after64" '
      {
        next_owner: (
          $next
          | .exclude_block_hash = $block_hash
          | .exclude.managed_block_sha256 = $block_hash
          | .exclude.managed_block_base64 = $block64
          | .exclude.after_exists = true
          | .exclude.after_sha256 = $owner_after_hash
          | .exclude.after_base64 = $owner_after64
        ),
        exclude_rewrite: {
          path: $path,
          before_sha256: $before_hash,
          before_base64: $before64,
          before_mode: $before_mode,
          after_sha256: $live_after_hash,
          after_base64: $live_after64,
          after_mode: "0600",
          managed_block_sha256: $block_hash,
          managed_block_base64: $block64
        }
      }'
)

attach_detach_rewrite_exclude() (
  local rewrite_json="$1" path before_hash before_mode after_hash after64 after_mode block_hash block64
  local current_hash current_mode dir base tmp="" block_file="" block_state
  if [ "${ATTACHMENT_FAULT_PHASE:-}" = detach-exclude-before ]; then
    return "$TRELLIS_EX_UNAVAILABLE"
  fi
  path="$(printf '%s\n' "$rewrite_json" | jq -r '.path')" || return "$TRELLIS_EX_STATE"
  before_hash="$(printf '%s\n' "$rewrite_json" | jq -r '.before_sha256')" || return "$TRELLIS_EX_STATE"
  before_mode="$(printf '%s\n' "$rewrite_json" | jq -r '.before_mode')" || return "$TRELLIS_EX_STATE"
  after_hash="$(printf '%s\n' "$rewrite_json" | jq -r '.after_sha256')" || return "$TRELLIS_EX_STATE"
  after64="$(printf '%s\n' "$rewrite_json" | jq -r '.after_base64')" || return "$TRELLIS_EX_STATE"
  after_mode="$(printf '%s\n' "$rewrite_json" | jq -r '.after_mode')" || return "$TRELLIS_EX_STATE"
  block_hash="$(printf '%s\n' "$rewrite_json" | jq -r '.managed_block_sha256')" || return "$TRELLIS_EX_STATE"
  block64="$(printf '%s\n' "$rewrite_json" | jq -r '.managed_block_base64')" || return "$TRELLIS_EX_STATE"
  [ -f "$path" ] && [ ! -L "$path" ] || {
    attach_err "exclude file is unavailable or unsafe during partial detach rewrite: $(attach_diagnostic_escape "$path")"
    return "$TRELLIS_EX_CONFLICT"
  }
  block_file="$(mktemp "${TMPDIR:-/tmp}/trellis.exclude.rwblock.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  trap 'rm -f "$block_file" "$tmp"' EXIT
  attach_decode_base64 "$block64" > "$block_file" || return "$TRELLIS_EX_STATE"
  [ "$(attach_sha_file "$block_file")" = "$block_hash" ] || return "$TRELLIS_EX_STATE"
  current_hash="$(attach_sha_file "$path")" || return "$?"
  current_mode="$(attach_mode_json "$path")" || return "$?"
  if [ "$current_hash" = "$after_hash" ] && [ "$current_mode" = "$after_mode" ]; then
    block_state="$(attach_exclude_parse "$path" "$block_file")" || return "$?"
    [ "$block_state" = one ] || return "$TRELLIS_EX_CONFLICT"
    return 0
  fi
  if [ "$current_hash" != "$before_hash" ] || [ "$current_mode" != "$before_mode" ]; then
    attach_err "exclude file changed before partial detach rewrite: $(attach_diagnostic_escape "$path") (expected sha256 $before_hash mode $before_mode; found sha256 $current_hash mode $current_mode)"
    return "$TRELLIS_EX_CONFLICT"
  fi
  dir="$(dirname "$path")"; base="$(basename "$path")"
  [ -d "$dir" ] && [ ! -L "$dir" ] || return "$TRELLIS_EX_CONFLICT"
  tmp="$(mktemp "$dir/.${base}.trellis-rewrite.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  attach_decode_base64 "$after64" > "$tmp" || return "$TRELLIS_EX_STATE"
  [ "$(attach_sha_file "$tmp")" = "$after_hash" ] || return "$TRELLIS_EX_STATE"
  chmod 600 "$tmp" 2>/dev/null || return "$TRELLIS_EX_UNAVAILABLE"
  mv -f "$tmp" "$path" || return "$TRELLIS_EX_UNAVAILABLE"
  tmp=""
  chmod 600 "$path" 2>/dev/null || return "$TRELLIS_EX_UNAVAILABLE"
  block_state="$(attach_exclude_parse "$path" "$block_file")" || return "$?"
  [ "$block_state" = one ] || return "$TRELLIS_EX_CONFLICT"
  if [ "${ATTACHMENT_FAULT_PHASE:-}" = detach-exclude-after ]; then
    return "$TRELLIS_EX_UNAVAILABLE"
  fi
)

_attach_detach_finish_journal_locked() {
  local home="$1" journal="$2" original external phase action render_phase render_total render_pending_json render_pending_state
  attach_detach_partial_journal_preflight "$home" "$journal" || return "$?"
  original="$(jq -c '.original_owner' "$journal")" || return "$TRELLIS_EX_STATE"
  attach_detach_rebase_shared_restore "$home" "$journal" || return "$?"
  external="$(jq -c '.external' "$journal")" || return "$TRELLIS_EX_STATE"
  phase="$(printf '%s\n' "$external" | jq -r '.phase')" || return "$TRELLIS_EX_STATE"
  action="$(printf '%s\n' "$external" | jq -r '.exclude_action // "none"')" || return "$TRELLIS_EX_STATE"
  if [ "$action" = transfer ]; then
    attach_detach_transfer_exclude "$external" "$home" || return "$?"
  fi
  if [ "$phase" -lt 2 ]; then
    # Marks 1 and 2 are journaled by the render run when its checks pass.
    attach_detach_apply_renders "$original" "$journal" || return "$?"
    external="$(jq -c '.external' "$journal")" || return "$TRELLIS_EX_STATE"
    jq -e '
      .render_phase == (.renders | length)
      and .render_pending == null
    ' <<< "$external" >/dev/null 2>&1 || {
      render_phase="$(printf '%s\n' "$external" | jq -r '.render_phase' 2>/dev/null)" || render_phase="unknown"
      render_total="$(printf '%s\n' "$external" | jq -r '.renders | length' 2>/dev/null)" || render_total="unknown"
      render_pending_json="$(printf '%s\n' "$external" | jq -c '.render_pending' 2>/dev/null)" || render_pending_json="unknown"
      case "$render_pending_json" in null) render_pending_state=null ;; unknown) render_pending_state=unknown ;; *) render_pending_state=present ;; esac
      attach_detach_finish_refusal renders "$journal" "$phase" "$render_phase" "$render_total" "$render_pending_state"
      return "$?"
    }
    [ "$(jq -r '.removal == null' "$journal")" = true ] || {
      attach_detach_finish_refusal removal "$journal" "$phase"
      return "$?"
    }
    phase="$(jq -r '.external.phase' "$journal")" || return "$TRELLIS_EX_STATE"
    [ "$phase" -ge 2 ] || attachment_detach_mark_external_phase "$home" "$journal" 2 || return "$?"
    phase=2
  fi
  if [ "$phase" -lt 3 ]; then
    action="$(printf '%s\n' "$external" | jq -r '.exclude_action // "none"')" || return "$TRELLIS_EX_STATE"
    case "$action" in
      none|transfer) ;;
      restore) attach_exclude_recover "$(printf '%s\n' "$original" | jq -c '.exclude')" || return "$?" ;;
      rewrite) attach_detach_rewrite_exclude "$(printf '%s\n' "$external" | jq -c '.exclude_rewrite')" || return "$?" ;;
      *) return "$TRELLIS_EX_STATE" ;;
    esac
    attachment_detach_mark_external_phase "$home" "$journal" 3 || return "$?"
    phase=3
  fi
  if [ "$phase" -lt 4 ]; then
    if [ "$(printf '%s\n' "$external" | jq -r '.restore_hooks // false')" = true ]; then
      attach_detach_restore_hooks "$original" || return "$?"
    fi
    attachment_detach_mark_external_phase "$home" "$journal" 4 || return "$?"
    phase=4
  fi
  if [ "$phase" -lt 5 ]; then
    if [ "$(printf '%s\n' "$external" | jq -r '.clear_registry // false')" = true ]; then
      if ! attach_detach_registry_already_clear "$home" "$original"; then
        attach_detach_restore_registry "$home" "$original" || return "$?"
      fi
    elif [ "$(printf '%s\n' "$external" | jq -r '.registry_update != null')" = true ]; then
      if [ "${ATTACHMENT_FAULT_PHASE:-}" = detach-registry-before ]; then return "$TRELLIS_EX_UNAVAILABLE"; fi
      local_registry_update_harnesses "$home" "$(printf '%s\n' "$original" | jq -r '.fleet')" \
        "$(printf '%s\n' "$original" | jq -r '.project_id')" "$(printf '%s\n' "$original" | jq -r '.checkout_id')" \
        "$(printf '%s\n' "$external" | jq -c '.registry_update')" || return "$?"
      if [ "${ATTACHMENT_FAULT_PHASE:-}" = detach-registry-after ]; then return "$TRELLIS_EX_UNAVAILABLE"; fi
    fi
    attachment_detach_mark_external_phase "$home" "$journal" 5 || return "$?"
  fi
  attachment_detach_finalize "$home" "$journal"
}

_attach_detach_finish_journal_impl() (
  local home="$1" journal="$2" checkout worktree attachment
  _attachment_prepare_state "$home" || return "$?"
  _attachment_detach_journal_valid "$journal" || return "$?"
  checkout="$(jq -r '.checkout_id' "$journal")" || return "$TRELLIS_EX_STATE"
  worktree="$(jq -r '.worktree_id' "$journal")" || return "$TRELLIS_EX_STATE"
  attachment="$(jq -r '.attachment_id' "$journal")" || return "$TRELLIS_EX_STATE"
  _attachment_lock_acquire "$home" "$checkout" "$worktree" "$attachment" ||
    _attachment_lock_refuse "$?" "$home" "$checkout" "$worktree" || return "$?"
  _attachment_install_lock_traps
  _attachment_detach_journal_revalid "$journal" || return "$?"
  _attach_detach_finish_journal_native "$home" "$journal"
)

attach_detach_finish_journal() {
  local status
  _attach_detach_finish_journal_impl "$@"
  status=$?
  _attachment_map_public_status "$status"
}

# The verified owners of a checkout as [{path,record}], in owner-file order.
# One pass checks them all (attachment_detach_owners_batch); when it cannot
# pass, each owner is verified alone, as before, so the refusal names the same
# first owner and check.
attach_detach_verified_owners() {
  local home="$1" list="$2" all_worktrees="${3:-true}" target_worktree="${4:-}" owner record owners='[]' batch
  local -a files=() live_files=()
  while IFS= read -r owner; do
    [ -n "$owner" ] || continue
    files+=("$owner")
  done <<< "$list"
  if [ "${#files[@]}" -gt 0 ] && batch="$(attachment_detach_owners_batch "$home" "${files[@]}")"; then
    printf '%s\n' "$batch"
    return 0
  fi
  if [ "$all_worktrees" = false ] && [ -n "$target_worktree" ] && [ "${#files[@]}" -gt 1 ]; then
    local root_dir="" owner_wt="" is_mgr="" target_is_mgr=false skip_msg=""
    local -a skipped_notices=()
    for owner in "${files[@]}"; do
      record="$(jq -cS . "$owner" 2>/dev/null)" || { live_files+=("$owner"); continue; }
      root_dir="$(printf '%s\n' "$record" | jq -r '.worktree_root | strings' 2>/dev/null || true)"
      owner_wt="$(printf '%s\n' "$record" | jq -r '.worktree_id | strings' 2>/dev/null || true)"
      is_mgr="$(printf '%s\n' "$record" | jq -r '.exclude.managed_by_attachment // false' 2>/dev/null || true)"
      if [ "$owner_wt" = "$target_worktree" ] && [ "$is_mgr" = true ]; then
        target_is_mgr=true
      fi
      if [ -n "$root_dir" ] && [ ! -e "$root_dir" ] && [ ! -L "$root_dir" ] &&
         [ "$owner_wt" != "$target_worktree" ] && [ "$is_mgr" != true ] &&
         _attachment_owner_json_valid "$owner" >/dev/null 2>&1 &&
         _attachment_owner_missing_root_consistent "$owner" "$home" >/dev/null 2>&1; then
        skipped_notices+=("trellis detach: skipping unrelated orphan sibling owner $owner (worktree_root $root_dir missing)")
        continue
      fi
      live_files+=("$owner")
    done
    # Only drop unrelated orphans when we still have a live surviving sibling if
    # the detached worktree is the exclude manager.
    if [ "${#live_files[@]}" -lt "${#files[@]}" ] && [ "${#live_files[@]}" -gt 0 ] &&
       { [ "$target_is_mgr" = false ] || [ "${#live_files[@]}" -ge 2 ]; }; then
      for skip_msg in "${skipped_notices[@]+"${skipped_notices[@]}"}"; do
        printf '%s\n' "$skip_msg" >&2
      done
      if batch="$(attachment_detach_owners_batch "$home" "${live_files[@]}")"; then
        printf '%s\n' "$batch"
        return 0
      fi
      files=("${live_files[@]}")
    fi
  fi
  for owner in "${files[@]+"${files[@]}"}"; do
    attachment_verify_detach "$home" "$owner" || return "$?"
    record="$(jq -cS . "$owner")" || return "$TRELLIS_EX_STATE"
    owners="$(trellis_jq -cn --argjson current "$owners" --arg path "$owner" --argjson record "$record" '$current + [{path:$path,record:$record}]')" || return "$TRELLIS_EX_STATE"
  done
  printf '%s\n' "$owners"
}

attach_cmd_detach() (
  local home_opt="" root_opt="" home root identity checkout common requested_harnesses owner_path owner record selected plan
  local owners='[]' plans='[]' after='[]' manager manager_worktree manager_plan candidate transfer_expected transfer_after external
  local journal pending rc project_id hooks_owner registry_update
  local all_worktrees=false
  local -a harnesses=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --home) [ "$#" -ge 2 ] || { attach_usage_error '--home requires PATH'; return $?; }; home_opt="$2"; shift 2 ;;
      --harness) [ "$#" -ge 2 ] || { attach_usage_error '--harness requires NAME'; return $?; }; harnesses+=("$2"); shift 2 ;;
      --all-worktrees) all_worktrees=true; shift ;;
      --)
        shift
        [ "$#" -eq 1 ] || { attach_usage_error 'detach requires exactly one PATH after --'; return $?; }
        [ -z "$root_opt" ] || { attach_usage_error 'detach accepts one PATH'; return $?; }
        root_opt="$1"
        shift
        ;;
      -h|--help) attach_usage; return 0 ;;
      -*) attach_usage_error "unknown detach option: $1"; return $? ;;
      *) [ -z "$root_opt" ] || { attach_usage_error 'detach accepts one PATH'; return $?; }; root_opt="$1"; shift ;;
    esac
  done
  [ "$#" -eq 0 ] || { attach_usage_error "unexpected argument: $1"; return $?; }
  [ -n "$root_opt" ] || { attach_usage_error 'detach requires PATH'; return $?; }
  ATTACHMENT_ACTION=detach
  requested_harnesses="$(attach_normalize_harnesses "${harnesses[@]+"${harnesses[@]}"}")" || return "$?"
  home="$(trellis_home_resolve "$home_opt")" || return "$?"
  trellis_home_prepare_home "$home" || return "$?"
  root="$(attach_canonical_root "$root_opt")" || return "$?"
  identity="$(local_registry_identity_for_root "$root")" || return "$?"
  local worktree="" owner_file="" record_worktree="" remove_count="" removed_renders=""
  local plan_path="" plan_next="" plan_remove="" plan_external="" plan_record="" plan_att=""
  local -a plan_attachments=() plan_is_partial=()
  local plan_idx=0
  { IFS= read -r -d '' checkout && IFS= read -r -d '' common && IFS= read -r -d '' worktree; } < <(
    printf '%s\n' "$identity" | jq -j '.checkout_id, "\u0000", .git_common_dir, "\u0000", .worktree_id, "\u0000"'
  ) || return "$TRELLIS_EX_STATE"
  attach_checkout_lock_wait "$home" "$checkout" "$common" || return "$?"
  _attachment_install_checkout_lock_traps
  if [ -n "${ATTACHMENT_TEST_HOLD_CHECKOUT_LOCK:-}" ]; then sleep "$ATTACHMENT_TEST_HOLD_CHECKOUT_LOCK"; fi
  pending="$(attach_detach_pending_journals "$home" "$identity" "$root" "$all_worktrees")" || return "$?"
  if [ -n "$pending" ]; then
    if [ "$all_worktrees" = false ] && [ "$(printf '%s\n' "$pending" | wc -l | tr -d ' ')" -ne 1 ]; then
      attach_err "multiple matching detach journals for $root"
      return "$TRELLIS_EX_STATE"
    fi
    while IFS= read -r journal; do
      [ -n "$journal" ] || continue
      attach_detach_partial_journal_preflight "$home" "$journal" || return "$?"
      attachment_detach_recover "$home" "$journal" || return "$?"
      attach_detach_finish_journal "$home" "$journal" || return "$?"
    done <<< "$pending"
  fi
  owner_path="$(attach_detach_owner_files "$home" "$checkout")" || {
    rc=$?
    [ "$rc" -eq "$TRELLIS_EX_UNAVAILABLE" ] || return "$rc"
    printf 'already detached: %s\n' "$root"
    return 0
  }
  owners="$(attach_detach_verified_owners "$home" "$owner_path" "$all_worktrees" "$worktree")" || return "$?"
  [ "$owners" != '[]' ] || { printf 'already detached: %s\n' "$root"; return 0; }
  manager="$(printf '%s\n' "$owners" | jq -c '[.[] | select(.record.exclude.managed_by_attachment == true)] | if length == 1 then .[0] else error("missing manager") end' 2>/dev/null)" || {
    attach_err 'committed checkout ownership has no single exclude manager'
    return "$TRELLIS_EX_CONFLICT"
  }
  attach_exclude_verify_state "$(printf '%s\n' "$manager" | jq -c '.record.exclude')" || return "$?"
  # Only the selected owners are planned; the others are read once, below.
  local detach_rows_file=""
  detach_rows_file="$(mktemp "${TMPDIR:-/tmp}/trellis.detach-rows.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  if ! printf '%s\n' "$owners" | jq -j --argjson all "$all_worktrees" --arg worktree "$worktree" \
      '.[] | select($all or .record.worktree_id == $worktree) | .path, "\u0000", .record.worktree_id, "\u0000", (.record | tojson), "\u0000"' > "$detach_rows_file"; then
    rm -f "$detach_rows_file"; return "$TRELLIS_EX_STATE"
  fi
  owner_file=""
  while IFS= read -r -d '' owner_file; do
    if ! IFS= read -r -d '' record_worktree || ! IFS= read -r -d '' record; then
      rm -f "$detach_rows_file"; return "$TRELLIS_EX_STATE"
    fi
    [ -n "$record" ] || { owner_file=""; continue; }
    if [ "$all_worktrees" = true ] || [ "$record_worktree" = "$worktree" ]; then
      if [ "${#harnesses[@]}" -eq 0 ]; then
        selected="$(printf '%s\n' "$record" | jq -c '
          if .schema_version == 2 then
            (.harnesses | unique | sort)
          else
            (any((.artifacts + (.pre_existing // []))[]; .path | startswith(".pi/"))) as $has_pi
            | [(.artifacts + (.pre_existing // []))[].path
               | if startswith(".pi/") then "pi"
                 elif startswith(".codex/") then "codex"
                 elif startswith(".claude/") then "claude"
                 elif (. == "AGENTS.md" or startswith(".agents/")) and ($has_pi | not) then "codex"
                 else empty end] | unique | sort
          end')" || { rm -f "$detach_rows_file"; return "$TRELLIS_EX_STATE"; }
      else
        selected="$requested_harnesses"
      fi
      plan="$(attach_detach_owner_plan "$record" "$selected")" || {
        rm -f "$detach_rows_file"
        _attachment_refuse "$ATTACHMENT_ACTION" plan-failed "$owner_file"
        return "$TRELLIS_EX_STATE"
      }
      registry_update=null
      local next_owner exclude_action=none exclude_rewrite=null rewrite_plan
      { IFS= read -r -d '' next_owner && IFS= read -r -d '' remove_count && IFS= read -r -d '' removed_renders; } < <(
        printf '%s\n' "$plan" | jq -j '(.next_owner | tojson), "\u0000", ((.remove + .removed_renders) | length | tostring), "\u0000", (.removed_renders | tojson), "\u0000"'
      ) || { rm -f "$detach_rows_file"; return "$TRELLIS_EX_STATE"; }
      if [ "$next_owner" != null ]; then
        registry_update="$(attach_detach_partial_registry "$home" "$record" "$next_owner")" || { rc=$?; rm -f "$detach_rows_file"; return "$rc"; }
      fi
      if [ "$remove_count" -gt 0 ]; then
        attach_detach_render_preflight "$record" "$removed_renders" || { rc=$?; rm -f "$detach_rows_file"; return "$rc"; }
        if [ "$next_owner" != null ]; then
          rewrite_plan="$(attach_exclude_plan_rewrite "$record" "$next_owner")" || { rc=$?; rm -f "$detach_rows_file"; return "$rc"; }
          { IFS= read -r -d '' next_owner && IFS= read -r -d '' exclude_rewrite; } < <(
            printf '%s\n' "$rewrite_plan" | jq -j '(.next_owner | tojson), "\u0000", (.exclude_rewrite | tojson), "\u0000"'
          ) || { rm -f "$detach_rows_file"; return "$TRELLIS_EX_STATE"; }
          exclude_action=rewrite
        fi
        plans="$(trellis_jq -cn --argjson current "$plans" --arg path "$owner_file" --argjson record "$record" --argjson plan "$plan" --argjson next_owner "$next_owner" --arg exclude_action "$exclude_action" --argjson exclude_rewrite "$exclude_rewrite" --argjson registry_update "$registry_update" \
          '$current + [{path:$path,record:$record,worktree_id:$record.worktree_id,next:$next_owner,remove:$plan.remove,external:({exclude_action:$exclude_action,restore_hooks:false,clear_registry:($next_owner == null),registry_update:$registry_update,transfer:null,renders:$plan.removed_renders} + (if $exclude_rewrite == null then {} else {exclude_rewrite:$exclude_rewrite} end))}]')" || { rm -f "$detach_rows_file"; return "$TRELLIS_EX_STATE"; }
      fi
    fi
    owner_file=""
  done < "$detach_rows_file"
  rm -f "$detach_rows_file"
  [ -z "$owner_file" ] || return "$TRELLIS_EX_STATE"
  if [ "$plans" = '[]' ]; then
    # Stdout and the exit code stay the machine contract; the notice is for the
    # operator who expected something to be removed.
    printf 'already detached: %s\n' "$root"
    printf 'trellis detach: notice (no-matching-harness): %s\n' "$root" >&2
    return 0
  fi

  # The owners left after this detach, in owner order: an unplanned owner as
  # it is, a partially detached one as its next record. One jq for all.
  after="$(printf '%s\n' "$owners" | trellis_jq -c --argjson plans "$plans" '
    [.[] as $owner
     | ([$plans[] | select(.worktree_id == $owner.record.worktree_id)] | if length == 1 then .[0] else null end) as $plan
     | if $plan == null then {path:$owner.path,record:$owner.record}
       elif $plan.next != null then {path:$plan.path,record:$plan.next}
       else empty end]')" || return "$TRELLIS_EX_STATE"

  manager_worktree="$(printf '%s\n' "$manager" | jq -r '.record.worktree_id')" || return "$TRELLIS_EX_STATE"
  manager_plan="$(printf '%s\n' "$plans" | jq -c --arg worktree "$manager_worktree" '[.[] | select(.worktree_id == $worktree)] | if length == 1 then .[0] else null end')" || return "$TRELLIS_EX_STATE"
  if [ "$manager_plan" != null ] && [ "$(printf '%s\n' "$manager_plan" | jq -r '.next == null')" = true ]; then
    if [ "$after" = '[]' ]; then
      external="$(printf '%s\n' "$manager_plan" | jq -c '.external + {exclude_action:"restore"}')" || return "$TRELLIS_EX_STATE"
      plans="$(printf '%s\n' "$plans" | trellis_jq -c --arg worktree "$manager_worktree" --argjson external "$external" 'map(if .worktree_id == $worktree then .external = $external else . end)')" || return "$TRELLIS_EX_STATE"
      hooks_owner="$(printf '%s\n' "$plans" | jq -c '[.[] | select(.record.git_hooks.enabled // false)] | if length == 0 then null else .[0].worktree_id end')" || return "$TRELLIS_EX_STATE"
      if [ "$hooks_owner" != null ]; then
        hooks_owner="${hooks_owner#\"}"; hooks_owner="${hooks_owner%\"}"
        attach_detach_hooks_preflight "$(printf '%s\n' "$plans" | jq -c --arg worktree "$hooks_owner" '.[] | select(.worktree_id == $worktree) | .record')" || return "$?"
        plans="$(printf '%s\n' "$plans" | jq -c --arg worktree "$hooks_owner" 'map(if .worktree_id == $worktree then .external.restore_hooks = true else . end)')" || return "$TRELLIS_EX_STATE"
      fi
    else
      candidate="$(printf '%s\n' "$after" | jq -c '.[0]')" || return "$TRELLIS_EX_STATE"
      transfer_expected="$(printf '%s\n' "$candidate" | jq -c '.record')" || return "$TRELLIS_EX_STATE"
      transfer_after="$(printf '%s\n' "$transfer_expected" | trellis_jq -c \
        --argjson exclude "$(printf '%s\n' "$manager" | jq -c '.record.exclude')" \
        --arg hash "$(printf '%s\n' "$manager" | jq -r '.record.exclude_block_hash')" \
        --argjson hooks "$(printf '%s\n' "$manager" | jq -c '.record.git_hooks // null')" \
        '.exclude = $exclude | .exclude_block_hash = $hash
         | if $hooks == null then del(.git_hooks) else .git_hooks = $hooks end')" || return "$TRELLIS_EX_STATE"
      external="$(printf '%s\n' "$manager_plan" | trellis_jq -c --argjson transfer "$(trellis_jq -cn --arg path "$(printf '%s\n' "$candidate" | jq -r '.path')" --argjson expected "$transfer_expected" --argjson after "$transfer_after" '{owner_path:$path,expected:$expected,after:$after}')" '.external + {exclude_action:"transfer",transfer:$transfer}')" || return "$TRELLIS_EX_STATE"
      plans="$(printf '%s\n' "$plans" | trellis_jq -c --arg worktree "$manager_worktree" --argjson external "$external" 'map(if .worktree_id == $worktree then .external = $external else . end)')" || return "$TRELLIS_EX_STATE"
    fi
  fi

  detach_rows_file="$(mktemp "${TMPDIR:-/tmp}/trellis.detach-plans.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  if ! printf '%s\n' "$plans" | jq -j '.[] | .path, "\u0000", .record.attachment_id, "\u0000", (.next | tojson), "\u0000", (.remove | tojson), "\u0000", (.external | tojson), "\u0000", (.record | tojson), "\u0000"' > "$detach_rows_file"; then
    rm -f "$detach_rows_file"; return "$TRELLIS_EX_STATE"
  fi
  local -a plan_paths=() plan_nexts=() plan_removes=() plan_externals=() plan_records=()
  plan_path=""
  while IFS= read -r -d '' plan_path; do
    if ! IFS= read -r -d '' plan_att || ! IFS= read -r -d '' plan_next ||
       ! IFS= read -r -d '' plan_remove || ! IFS= read -r -d '' plan_external ||
       ! IFS= read -r -d '' plan_record; then
      rm -f "$detach_rows_file"; return "$TRELLIS_EX_STATE"
    fi
    [ -n "$plan_path" ] || { plan_path=""; continue; }
    plan_paths+=("$plan_path")
    plan_attachments+=("$plan_att")
    plan_nexts+=("$plan_next")
    plan_removes+=("$plan_remove")
    plan_externals+=("$plan_external")
    plan_records+=("$plan_record")
    plan_path=""
  done < "$detach_rows_file"
  rm -f "$detach_rows_file"
  [ -z "$plan_path" ] || return "$TRELLIS_EX_STATE"
  plan_idx=0
  while [ "$plan_idx" -lt "${#plan_paths[@]}" ]; do
    plan_path="${plan_paths[$plan_idx]}"
    plan_next="${plan_nexts[$plan_idx]}"
    plan_remove="${plan_removes[$plan_idx]}"
    plan_external="${plan_externals[$plan_idx]}"
    plan_record="${plan_records[$plan_idx]}"
    if [ "$plan_next" = null ]; then
      plan_is_partial+=(0)
      attach_detach_registry_preflight "$home" "$plan_record" || return "$?"
    else
      plan_is_partial+=(1)
    fi
    attachment_detach_prepare "$home" "$plan_path" "$plan_next" "$plan_remove" "$plan_external" || return "$?"
    plan_idx=$((plan_idx + 1))
  done
  if [ "${ATTACHMENT_FAULT_PHASE:-}" = detach-prepared ]; then return "$TRELLIS_EX_UNAVAILABLE"; fi
  plan_idx=0
  for plan_att in "${plan_attachments[@]}"; do
    journal="$(_attachment_detach_journal_path "$home" "$plan_att")"
    if [ "${plan_is_partial[$plan_idx]}" = 1 ]; then
      attach_detach_partial_journal_preflight "$home" "$journal" || return "$?"
    fi
    attachment_detach_commit "$home" "$journal" || return "$?"
    plan_idx=$((plan_idx + 1))
  done
  if [ "${ATTACHMENT_FAULT_PHASE:-}" = detach-committed ]; then return "$TRELLIS_EX_UNAVAILABLE"; fi
  for plan_att in "${plan_attachments[@]}"; do
    journal="$(_attachment_detach_journal_path "$home" "$plan_att")"
    attach_detach_finish_journal "$home" "$journal" || return "$?"
  done
  printf 'detached: %s\n' "$root"
)

# Spec 055 R2.6 post-check: run the gate's own toolchain resolution, taken
# verbatim from this generator's dispatcher text, against the written record.
attach_refresh_gate_resolves() (
  local home="$1" root="$2" body="" name="" text="" functions=""
  body="$(mktemp "${TMPDIR:-/tmp}/trellis.refresh.gate.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  _attachment_hooks_dispatcher_common_body "" "" "" > "$body" || { rm -f "$body"; return "$TRELLIS_EX_STATE"; }
  for name in trellis_hash_text trellis_mode trellis_canonical_dir trellis_toolchain_control_only trellis_gate_toolchain_path; do
    text="$(_attachment_extract_shell_function "$body" "$name")" || { rm -f "$body"; return "$TRELLIS_EX_STATE"; }
    functions="$functions$text"$'\n'
  done
  rm -f "$body"
  eval "$functions"
  # shellcheck disable=SC2034 # read by the evaluated gate function
  project_root="$root"
  # shellcheck disable=SC2034 # read by the evaluated gate function
  managed_home="$home"
  trellis_gate_toolchain_path >/dev/null
)

# Spec 055 R2.6 post-checks: everything but toolchain_path is equal to
# the original, the record validates, and gate resolution succeeds.
attach_refresh_post_check() {
  local home="$1" root="$2" owner="$3" original="$4" rebuilt=""
  if [ -n "${ATTACHMENT_TEST_REFRESH_POST_CHECK_FAIL:-}" ]; then
    attach_err 'refresh post-check failure injected by test seam'
    return "$TRELLIS_EX_STATE"
  fi
  [ -f "$owner" ] && [ ! -L "$owner" ] && _attachment_mode_matches "$owner" 600 || {
    attach_err 'refreshed record is not a mode-600 regular file'
    return "$TRELLIS_EX_STATE"
  }
  rebuilt="$(mktemp "${TMPDIR:-/tmp}/trellis.refresh.rebuilt.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  # Put the original toolchain (or its absence) back; the result must be the
  # original record. Compare canonical forms: release adopt writes the same
  # record with other spacing.
  if ! jq -cS --slurpfile original "$original" '
         if ($original[0] | has("toolchain_path"))
         then .toolchain_path = $original[0].toolchain_path
         else del(.toolchain_path)
         end' "$owner" > "$rebuilt" 2>/dev/null ||
     ! jq -cS . "$original" 2>/dev/null | cmp -s - "$rebuilt"; then
    rm -f "$rebuilt"
    attach_err 'refreshed record changed outside toolchain_path'
    return "$TRELLIS_EX_STATE"
  fi
  rm -f "$rebuilt"
  _attachment_owner_json_valid "$owner" || {
    attach_err 'refreshed record does not validate'
    return "$TRELLIS_EX_STATE"
  }
  attach_refresh_gate_resolves "$home" "$root" || {
    attach_err 'gate toolchain resolution fails for the refreshed record'
    return "$TRELLIS_EX_STATE"
  }
}

# Atomically put the kept-aside original bytes back and re-verify them.
attach_refresh_restore() {
  local owner="$1" original="$2" tmp=""
  tmp="$(mktemp "$owner.tmp.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  if ! chmod 600 "$tmp" || ! cat "$original" > "$tmp" || ! mv -f "$tmp" "$owner"; then
    rm -f "$tmp"
    return "$TRELLIS_EX_UNAVAILABLE"
  fi
  [ -f "$owner" ] && [ ! -L "$owner" ] && _attachment_mode_matches "$owner" 600 &&
    cmp -s "$owner" "$original" || return "$TRELLIS_EX_STATE"
}

# Spec 055 R2.6: `trellis attach --refresh-toolchain PATH` replaces only the
# recorded toolchain of an attached worktree, under the checkout lock.
attach_refresh_toolchain() {
  local home_opt="$1" root_opt="$2" home root identity checkout common locked_identity
  local locked_root_dev_ino locked_common_dev_ino owner managed hooks_paths toolchain_path
  local original="" next="" rc=0
  home="$(trellis_home_resolve "$home_opt")" || return "$?"
  root="$(attach_canonical_root "$root_opt")" || return "$?"
  trellis_home_prepare_home "$home" || return "$?"
  identity="$(local_registry_identity_for_root "$root")" || return "$?"
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  common="$(printf '%s\n' "$identity" | jq -r '.git_common_dir')" || return "$TRELLIS_EX_STATE"
  locked_identity="$identity"
  locked_root_dev_ino="$(attach_relink_directory_identity "$root")" || return "$?"
  locked_common_dev_ino="$(attach_relink_directory_identity "$common")" || return "$?"
  attachment_checkout_lock_reclaim "$home" "$checkout" "$common" || return "$?"
  attachment_checkout_lock_acquire "$home" "$checkout" "$common" || return "$?"
  _attachment_install_checkout_lock_traps
  identity="$(attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino")" || return "$?"

  # Preflight. Nothing is written until every check passes.
  owner="$(attach_existing_owner "$home" "$identity")" || {
    attach_err "refresh-toolchain: not attached: $root; run trellis worktree sync $root (linked worktree) or trellis attach $root"
    return "$TRELLIS_EX_STATE"
  }
  managed="$(jq -r 'if .git_hooks.enabled == true then .git_hooks.managed_hooks_path // empty else empty end' "$owner" 2>/dev/null)" || managed=""
  if [ -z "$managed" ] && [ "$(jq -r 'if .git_hooks.enabled == false then "false" else "true" end' "$owner" 2>/dev/null)" = false ]; then
    local hooks_candidate hooks_owner="" hooks_count=0
    for hooks_candidate in "$home/state/attachments/$checkout/"*.json; do
      [ -f "$hooks_candidate" ] && [ ! -L "$hooks_candidate" ] || continue
      if [ "$(jq -r '.git_hooks.enabled // false' "$hooks_candidate" 2>/dev/null)" = true ]; then
        hooks_count=$((hooks_count + 1))
        hooks_owner="$hooks_candidate"
      fi
    done
    if [ "$hooks_count" -eq 1 ] && _attachment_owner_json_valid "$hooks_owner" && _attachment_verify_managed_hooks "$home" "$hooks_owner"; then
      managed="$(jq -r '.git_hooks.managed_hooks_path // empty' "$hooks_owner" 2>/dev/null)" || managed=""
    fi
  fi
  hooks_paths="$(git -C "$root" config --local --get-all core.hooksPath 2>/dev/null)" || hooks_paths=""
  if [ -z "$managed" ] || [ "$hooks_paths" != "$managed" ]; then
    if [ -z "$managed" ] && [ "${hooks_count:-0}" -eq 1 ] && [ -n "${hooks_owner:-}" ] && _attachment_owner_json_valid "$hooks_owner"; then
      attach_hooks_diagnose_verify_failure "$home" "$hooks_owner" "$root" || true
    elif [ -n "$managed" ]; then
      attach_hooks_diagnose_path_mismatch "$root" "$managed" || true
    fi
    attach_err "refresh-toolchain: local core.hooksPath must be exactly the managed hooks path ${managed:-<none recorded>}; found: ${hooks_paths:-<unset>}; run trellis doctor --fix"
    return "$TRELLIS_EX_CONFLICT"
  fi
  attachment_verify "$home" "$owner" >/dev/null || {
    rc=$?
    attach_err "refresh-toolchain: the owner record or its artifacts do not verify: $owner; run trellis doctor"
    return "$rc"
  }
  attach_exclude_verify_state "$(jq -c '.exclude' "$owner")" || return "$?"
  toolchain_path="$(attach_caller_toolchain_resolve "trellis attach --refresh-toolchain $root" "$root")" || return "$?"

  # Write: keep the original bytes aside, then replace only toolchain_path.
  original="$(mktemp "${TMPDIR:-/tmp}/trellis.refresh.original.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  cat "$owner" > "$original" || { rm -f "$original"; return "$TRELLIS_EX_UNAVAILABLE"; }
  next="$(trellis_jq -cS --argjson toolchain_path "$toolchain_path" '.toolchain_path = $toolchain_path' "$original")" || {
    rm -f "$original"
    return "$TRELLIS_EX_STATE"
  }
  if ! _attachment_write_json "$owner" "$next"; then
    rc="$TRELLIS_EX_UNAVAILABLE"
  elif ! attach_refresh_post_check "$home" "$root" "$owner" "$original"; then
    rc="$TRELLIS_EX_STATE"
  fi
  if [ "$rc" -ne 0 ]; then
    # Rollback: any failure after the write restores the original bytes.
    if attach_refresh_restore "$owner" "$original"; then
      attach_err "refresh-toolchain: failed; the original record was restored: $owner"
    else
      attach_err "refresh-toolchain: failed and the original record could not be restored: $owner; original bytes kept at $original"
      return "$TRELLIS_EX_STATE"
    fi
    rm -f "$original"
    return "$rc"
  fi
  rm -f "$original"
  printf 'refreshed toolchain: %s\n' "$root"
}

# A tracked regular project file may supersede a native symlink after a merge.
# Retire that ownership only; never bless arbitrary drift or rewrite the tree.
attach_refresh_artifacts() (
  local home root identity checkout common owner record candidate='' artifact relative tracked retired='[]' harnesses
  local root_pin common_pin owner_hash parent_pin release expected journal project_id payload surfaces planned
  home="$(trellis_home_resolve "$1")" || return "$?"
  root="$(attach_canonical_root "$2")" || return "$?"
  identity="$(local_registry_identity_for_root "$root")" || return "$?"
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  common="$(printf '%s\n' "$identity" | jq -r '.git_common_dir')" || return "$TRELLIS_EX_STATE"
  root_pin="$(attach_relink_directory_identity "$root")" || return "$?"
  common_pin="$(attach_relink_directory_identity "$common")" || return "$?"
  attach_checkout_lock_wait "$home" "$checkout" "$common" || return "$?"
  _attachment_install_checkout_lock_traps
  [ ! -e "$home/state/release-adoptions/$checkout" ] && [ ! -L "$home/state/release-adoptions/$checkout" ] || return "$TRELLIS_EX_CONFLICT"
  attach_locked_checkout_namespace_matches "$root" "$identity" "$root_pin" "$common_pin" >/dev/null || return "$?"
  owner="$(attach_existing_owner "$home" "$identity")" || {
    attach_err "refresh-artifacts: not attached: $root"
    return "$TRELLIS_EX_CONFLICT"
  }
  _attachment_owner_json_valid "$owner" || return "$TRELLIS_EX_CONFLICT"
  project_id="$(local_registry_manifest_project_id "$root/.trellis.json")" || return "$?"
  [ "$project_id" = "$(jq -r '.project_id' "$owner")" ] || return "$TRELLIS_EX_CONFLICT"
  owner_hash="$(attach_sha_file "$owner")" || return "$?"
  parent_pin="$(attach_relink_directory_identity "${owner%/*}")" || return "$?"
  record="$(jq -cS . "$owner")" || return "$TRELLIS_EX_STATE"
  for journal in "$(_attachment_journal_path "$home" "$(jq -r '.attachment_id' "$owner")")" \
    "$home/state/attachment-journals/reconcile-$(jq -r '.attachment_id' "$owner").json"; do
    [ ! -e "$journal" ] && [ ! -L "$journal" ] || {
      attach_err "refresh-artifacts: pending journal: $(attach_diagnostic_escape "$journal"); run trellis recover first"
      return "$TRELLIS_EX_CONFLICT"
    }
  done
  harnesses="$(attach_reconcile_bound_harnesses "$home" "$owner" "$identity")" || return "$?"
  expected="$(jq -cS --argjson harnesses "$harnesses" '{fleet,project_id,root:.worktree_root,checkout_id,worktree_id,attachment_id,release,harnesses:$harnesses}' "$owner")" || return "$TRELLIS_EX_STATE"
  attach_expected_binding_verify "$home" "$root" "$identity" "$expected" || return "$?"
  release="$(jq -r '.release' "$owner")" || return "$TRELLIS_EX_STATE"
  attach_locate_release "$home" "$release" || return "$?"
  payload="$_ATTACH_LOCATED_RELEASE/payload"
  attach_reconcile_owner_surfaces "$home" "$owner" "$harnesses" || return "$?"
  surfaces="$(attach_owner_surface_plan "$owner" "$payload" "$harnesses")" || return "$?"
  attach_exclude_verify_state "$(jq -c '.exclude' "$owner")" || return "$?"
  _attachment_verify_managed_hooks "$home" "$owner" || {
    attach_hooks_diagnose_verify_failure "$home" "$owner" "$root" || true
    attach_err "refresh-artifacts: managed hooks verification failed for owner $(attach_diagnostic_escape "$owner")"
    return "$TRELLIS_EX_CONFLICT"
  }
  while IFS= read -r artifact; do
    relative="$(printf '%s\n' "$artifact" | jq -r '.path')" || return "$TRELLIS_EX_STATE"
    _attachment_parent_safe "$root" "$relative" || return "$TRELLIS_EX_CONFLICT"
    _attachment_artifact_exact "$root" "$artifact" && continue
    if [ "$(printf '%s\n' "$artifact" | jq -r '.kind')" != symlink ] ||
       [ "$relative" = .trellis/runtime ] || [ ! -f "$root/$relative" ] || [ -L "$root/$relative" ]; then
      attach_err "refresh-artifacts: refusing non-tracked-file takeover: $(attach_diagnostic_escape "$root/$relative")"
      return "$TRELLIS_EX_CONFLICT"
    fi
    tracked="$(git -C "$root" --literal-pathspecs ls-files --stage -- "$relative")" || return "$TRELLIS_EX_STATE"
    if [ "${tracked#*$'\t'}" != "$relative" ] ||
       ! printf '%s\n' "$tracked" | LC_ALL=C grep -Eq '^100(644|755) [0-9a-f]+ 0'; then
      attach_err "refresh-artifacts: replacement is not an exact tracked regular file: $(attach_diagnostic_escape "$root/$relative")"
      return "$TRELLIS_EX_CONFLICT"
    fi
    planned="$(printf '%s\n' "$surfaces" | jq -c --arg path "$relative" '.artifacts[] | select(.kind == "symlink" and .destination == $path)')" || return "$TRELLIS_EX_STATE"
    if [ -z "$planned" ] || ! _attachment_symlink_destination_authored "$planned" "$root" "$payload" "$relative"; then
      attach_err "refresh-artifacts: replacement is not a current project-authored native leaf: $(attach_diagnostic_escape "$root/$relative")"
      return "$TRELLIS_EX_CONFLICT"
    fi
    retired="$(trellis_jq -cn --argjson retired "$retired" --argjson artifact "$artifact" '$retired + [$artifact + {reason:"project-authored-file"}]')" || return "$TRELLIS_EX_STATE"
  done < <(jq -c '.artifacts[] | select(.kind == "symlink")' "$owner")
  candidate="$(mktemp "${TMPDIR:-/tmp}/trellis.refresh-artifacts.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  # Compose with the checkout lock trap, rather than replacing its cleanup.
  trap 'rm -f "$candidate"; _attachment_checkout_lock_release >/dev/null 2>&1 || true' EXIT
  chmod 600 "$candidate" || return "$TRELLIS_EX_UNAVAILABLE"
  trellis_jq --argjson retired "$retired" '
    .artifacts |= map(select(.path as $path | any($retired[]; .path == $path) | not))
    | .pre_existing = ((.pre_existing // []) + $retired)
  ' "$owner" > "$candidate" || return "$TRELLIS_EX_STATE"
  if ! _attachment_owner_json_valid "$candidate" || ! _attachment_verify_owner_artifacts "$candidate" "$home"; then
    attach_err "refresh-artifacts: another owned artifact changed; restore it before retrying"
    return "$TRELLIS_EX_CONFLICT"
  fi
  attach_reconcile_owner_surfaces "$home" "$candidate" "$harnesses" || return "$?"
  attach_locked_checkout_namespace_matches "$root" "$identity" "$root_pin" "$common_pin" >/dev/null || return "$?"
  attach_expected_owner_state_matches "$owner" "$owner_hash" "$parent_pin" || return "$?"
  attach_expected_binding_verify "$home" "$root" "$identity" "$expected" || return "$?"
  [ "$(jq -cS . "$owner")" = "$record" ] || return "$TRELLIS_EX_CONFLICT"
  [ "$(local_registry_manifest_project_id "$root/.trellis.json")" = "$project_id" ] || return "$TRELLIS_EX_CONFLICT"
  if [ "$retired" != '[]' ]; then
    _attachment_write_json "$owner" "$(jq -cS . "$candidate")" || return "$TRELLIS_EX_UNAVAILABLE"
  fi
  printf 'refreshed artifacts: %s\n' "$root"
)

# T13: a fixed descriptor holds each acquired lock directory across the donor
# preflight. Check its named holder and public alias before cleanup: a lost or
# replaced lock is evidence, never something this invocation may remove.
attach_t13_pin_matches() {
  local fd="$1" holder="$2" link="${3:-}" opened named
  [ -d "$holder" ] && [ ! -L "$holder" ] || return 1
  _attachment_os_name_cache
  opened="$(_attachment_fd_fs_identity "/dev/fd/$fd")" || return 1
  named="$(_attachment_fs_identity "$holder")" || return 1
  [ "$opened" = "$named" ] || return 1
  if [ -n "$link" ]; then
    [ -L "$link" ] && [ "$(readlink "$link")" = "${holder##*/}" ] || return 1
  fi
}

attach_t13_close_checkout_pin() {
  local changed=0
  if [ "${_T13_OWN_31:-0}" = 1 ]; then
    if ! attach_t13_pin_matches 31 "${_ATTACHMENT_CHECKOUT_LOCK_HOLDER:-}" "${_ATTACHMENT_CHECKOUT_LOCK_LINK:-}"; then
      printf 'trellis attach: checkout lock changed; retaining its current holder for inspection\n' >&2
      _ATTACHMENT_CHECKOUT_LOCK_LINK=""; _ATTACHMENT_CHECKOUT_LOCK_HOLDER=""; changed=1
    fi
    exec 31<&-
    _T13_OWN_31=0
  fi
  [ "$changed" -eq 0 ]
}

# Spec 074 T14, amended 2026-11-10 (owner): attach returns once the worktree
# is attached and its checks job has started. The job's verdict gates the next
# Stop and the next push (attach_postjob_gate), so attach no longer waits for
# it. A job that could not start already refused in the spawn. Release the
# checkout lock (the job's commit takes it non-blocking).
attach_await_ready() {
  attach_t13_close_checkout_pin || return "$TRELLIS_EX_CONFLICT"
  _attachment_checkout_lock_release >/dev/null 2>&1 || {
    attach_err "could not release the checkout lock for $(attach_diagnostic_escape "$2"); run trellis doctor"
    return "$TRELLIS_EX_STATE"
  }
  [ "${TRELLIS_ATTACH_POSTJOB:-}" != off ] || return 0
  [ -n "${_ATTACH_POSTJOB_SPAWNED:-}" ] && [ "$_ATTACH_POSTJOB_SPAWNED" = "$2" ] || {
    attach_err "no attachment checks were started for $(attach_diagnostic_escape "$2"); remedy: trellis doctor --fix"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
}

attach_t13_close_fast_pins() {
  local changed=0
  if [ "${_T13_OWN_32:-0}" = 1 ]; then
    if ! attach_t13_pin_matches 32 "${_ATTACHMENT_LOCK_HOLDER:-}" "${_ATTACHMENT_LOCK_LINK:-}"; then
      printf 'trellis attach: attachment lock changed; retaining its current holder for inspection\n' >&2
      _ATTACHMENT_LOCK_LINK=""; _ATTACHMENT_LOCK_HOLDER=""; changed=1
    fi
    exec 32<&-
    _T13_OWN_32=0
  fi
  if [ "${_T13_OWN_33:-0}" = 1 ]; then
    if ! attach_t13_pin_matches 33 "${_TRELLIS_HOME_LOCK_DIR:-}"; then
      printf 'trellis attach: registry lock changed; retaining its current holder for inspection\n' >&2
      _TRELLIS_HOME_LOCK_DIR=""; changed=1
    fi
    exec 33<&-
    _T13_OWN_33=0
  fi
  if [ "${_T13_OWN_31:-0}" = 1 ]; then
    if ! attach_t13_pin_matches 31 "${_ATTACHMENT_CHECKOUT_LOCK_HOLDER:-}" "${_ATTACHMENT_CHECKOUT_LOCK_LINK:-}"; then
      printf 'trellis attach: checkout lock changed; retaining its current holder for inspection\n' >&2
      _ATTACHMENT_CHECKOUT_LOCK_LINK=""; _ATTACHMENT_CHECKOUT_LOCK_HOLDER=""; changed=1
    fi
    exec 31<&-
    _T13_OWN_31=0
  fi
  [ "$changed" -eq 0 ]
}

# attach_donor_select_canonical HOME CHECKOUT COMMON FLEET PROJECT RELEASE
#   PAYLOAD HARNESSES_JSON TARGET CANDIDATES: the seed's donor selection, run
# by attach only when the donor fast path's registry admission missed. The
# first candidate (registry order, as the seed listed them) that verifies
# completely and binds this fleet, project, checkout and release is the donor;
# prints its expected-donor binding. None: the seed's refusal and status.
# A complete verify is slow on a loaded machine, and a post-checkout hook has
# nobody to stop it, so no new candidate is started after 15 minutes, the
# longest wait for the checkout lock.
# Its presence is the capability a seed tests before handing over selection.
attach_donor_select_canonical() {
  local home="$1" checkout="$2" common="$3" fleet="$4" project_id="$5" release="$6" payload="$7"
  local harnesses_json="$8" target="$9" candidates="${10}"
  local donor_worktree donor_root donor_attachment donor_owner donor_identity
  local donor_checkout donor_worktree_actual donor_root_actual donor_common deadline=$((SECONDS + 900))
  while IFS=$'\t' read -r donor_worktree donor_root donor_attachment; do
    [ -n "$donor_worktree" ] && [ -n "$donor_root" ] && [ -n "$donor_attachment" ] || continue
    if [ "$SECONDS" -ge "$deadline" ]; then
      printf 'trellis worktree: no usable sibling to copy the attachment from after 15 minutes, stopped looking; %s is not attached; remedy: run trellis doctor and repair a sibling it names, then trellis worktree sync %q\n' "$target" "$target" >&2
      return "$TRELLIS_EX_UNAVAILABLE"
    fi
    donor_owner="$home/state/attachments/$checkout/$donor_worktree.json"
    [ -f "$donor_owner" ] && [ ! -L "$donor_owner" ] || continue
    [ "$(_attachment_mode "$donor_owner")" = 600 ] || continue
    donor_identity="$(local_registry_identity_for_root "$donor_root" 2>/dev/null)" || continue
    donor_checkout="$(printf '%s\n' "$donor_identity" | jq -r '.checkout_id')" || continue
    donor_worktree_actual="$(printf '%s\n' "$donor_identity" | jq -r '.worktree_id')" || continue
    donor_root_actual="$(printf '%s\n' "$donor_identity" | jq -r '.root')" || continue
    donor_common="$(printf '%s\n' "$donor_identity" | jq -r '.git_common_dir')" || continue
    [ "$donor_checkout" = "$checkout" ] &&
      [ "$donor_common" = "$common" ] &&
      [ "$donor_worktree_actual" = "$donor_worktree" ] &&
      [ "$donor_root_actual" = "$donor_root" ] || continue
    attachment_verify_donor "$home" "$donor_owner" >/dev/null 2>&1 || continue
    jq -e --arg fleet "$fleet" --arg project_id "$project_id" --arg checkout "$checkout" \
      --arg worktree "$donor_worktree" --arg attachment "$donor_attachment" \
      --arg root "$donor_root" --arg release "$release" --arg payload "$payload" '
        .status == "committed"
        and .fleet == $fleet and .project_id == $project_id
        and .checkout_id == $checkout and .worktree_id == $worktree
        and .attachment_id == $attachment
        and .project_root == $root and .worktree_root == $root
        and .release == $release
        and ([.artifacts[]
              | select(.path == ".trellis/runtime"
                       and .kind == "symlink"
                       and .target == $payload)] | length) == 1
      ' "$donor_owner" >/dev/null 2>&1 || continue
    attach_expected_donor_binding_build "$fleet" "$project_id" "$donor_root" "$checkout" \
      "$donor_worktree" "$donor_attachment" "$release" "$harnesses_json"
    return "$?"
  done < <(printf '%s\n' "$candidates" | jq -r '.[] | [.worktree_id, .root, .attachment_id] | @tsv')
  printf 'trellis worktree: invalid donor ownership in %s/state/attachments/%s for %s; remedy: restore a verified committed sibling before sync/add\n' "$home" "$checkout" "$target" >&2
  return "$TRELLIS_EX_STATE"
}

# A new worktree is often attached without the user's PATH (the post-checkout
# hook has only the system one), where no Claude Code is found. It inherits its
# donor's toolchain, so look for Claude Code there too: otherwise it gets the
# older hook form, without onFailure, and the donor's own render never matches.
# DONOR is an expected donor or the seed's {candidates}, whose first recorded
# owner decides. Sets _ATTACHMENT_CLAUDE_DECISION and _ATTACH_CLAUDE_DONOR.
_ATTACH_CLAUDE_DONOR=""
attach_claude_decide_from_donor() {
  local home="$1" checkout="$2" donor="$3" worktree owner
  [ -n "$donor" ] || return 0
  [ "$_ATTACHMENT_CLAUDE_DECISION" = absent ] || [ -n "$_ATTACH_CLAUDE_DONOR" ] || return 0
  while IFS= read -r worktree; do
    owner="$(_attachment_ownership_path "$home" "$checkout" "$worktree")"
    [ -f "$owner" ] && [ ! -L "$owner" ] || continue
    [ "$worktree" != "$_ATTACH_CLAUDE_DONOR" ] || return 0
    _ATTACH_CLAUDE_DONOR="$worktree"
    _ATTACHMENT_CLAUDE_DECISION="$(attachment_claude_recorded_decision "$owner")" || _ATTACHMENT_CLAUDE_DECISION=unreadable
    return 0
  done < <(printf '%s\n' "$donor" | jq -r '(.candidates // [.])[].worktree_id' 2>/dev/null)
}

# Internal miss = 10. All misses occur before artifact/state publication and
# continue through the existing full attach path. A partial batch is an error,
# never a reason to start another transaction. Reuse both existing lock kinds.
attach_try_donor_fastpath() (
  local home="$1" root="$2" fleet="$3" project_id="$4" identity="$5" release="$6"
  local harnesses_json="$7" donor="$8" root_pin="$9" common_pin="${10}" expected_binding="${11}"
  local helper verifier checkout worktree attachment_id fast_tmp bindings registry_state registry_token registry_after proposal_digest plan_digest begin_digests
  local donor_proof="" proof_pid="" proof_owner="" proof_digest="" proof_release="" proof_donor_owner=""
  # A4 is required in production. Unit fixtures define only its frozen seam.
  declare -F trellis_attach_postjob_spawn >/dev/null 2>&1 || return 10
  if [ "${TRELLIS_LIBS_PRELOADED:-}" = 1 ]; then
    helper="${TRELLIS_VERIFIED_PAYLOAD:-}/scripts/lib/attach-fastpath.py"
  else
    helper="${SCRIPT_DIR:-}/lib/attach-fastpath.py"
  fi
  verifier="${helper%/*}/release-executed.py"
  [ -f "$helper" ] && [ ! -L "$helper" ] && [ -r "$helper" ] &&
    [ -f "$verifier" ] && [ ! -L "$verifier" ] && [ -r "$verifier" ] &&
    [ -x /usr/bin/python3 ] || return 10
  case "${ATTACHMENT_FAULT_PHASE:-}" in ''|fast-published) ;; *) return 10 ;; esac
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return 10
  [ -d "$home/state/attachments/$checkout" ] && [ ! -L "$home/state/attachments/$checkout" ] || return 10
  worktree="$(printf '%s\n' "$identity" | jq -r '.worktree_id')" || return 10
  attachment_id="$(attach_uuid)" || return 10
  _ATTACHMENT_LOCK_LINK=""
  _ATTACHMENT_LOCK_HOLDER=""
  _TRELLIS_HOME_LOCK_DIR=""
  _T13_OWN_32=0; _T13_OWN_33=0; _T13_FAST_TMP=""
  [ "${_T13_OWN_31:-0}" = 1 ] || return 10
  attach_fastpath_cleanup() {
    trap '' HUP INT TERM; trap - EXIT
    attach_t13_close_fast_pins || :
    _attachment_lock_release >/dev/null 2>&1
    trellis_home_lock_release >/dev/null 2>&1
    if [ -n "${_T13_FAST_TMP:-}" ]; then
      (cd "$_T13_FAST_TMP" && rm -f plan.json plan.json.harnesses registry.json && cd .. && rmdir "$(basename "$_T13_FAST_TMP")")
    fi
  }
  trap 'attach_fastpath_cleanup' EXIT
  trap 'attach_fastpath_cleanup; exit 129' HUP
  trap 'attach_fastpath_cleanup; exit 130' INT
  trap 'attach_fastpath_cleanup; exit 143' TERM
  _attachment_lock_acquire "$home" "$checkout" "$worktree" "$attachment_id" || return 10
  _T13_ATTACHMENT_PID="$_ATTACHMENT_PROCESS_PID"
  if { : <&32; } 2>/dev/null; then return 10; fi
  { exec 32<"$_ATTACHMENT_LOCK_HOLDER"; } 2>/dev/null || return 10
  _T13_OWN_32=1
  trellis_home_lock_acquire "$home" registry 0 >/dev/null 2>&1 || return 10
  if { : <&33; } 2>/dev/null; then return 10; fi
  { exec 33<"$_TRELLIS_HOME_LOCK_DIR"; } 2>/dev/null || return 10
  _T13_OWN_33=1
  # T12's diagnostic snapshot is captured once under all transaction locks.
  # A coarse/unavailable token or any change is a read-only fast miss; the
  # canonical path remains responsible for handling those filesystems.
  registry_token="$(_local_registry_diagnostic_token "$home")" || return 10
  registry_state="$(local_registry_read_diagnostic_state "$home")" || return 10
  registry_after="$(_local_registry_diagnostic_token "$home")" || return 10
  [ "$registry_token" = "$registry_after" ] || return 10
  if [ -n "$expected_binding" ]; then
    attach_expected_binding_matches_selection "$expected_binding" "$fleet" "$project_id" "$root" \
      "$identity" "$attachment_id" "$release" "$harnesses_json" true || return "$?"
    attach_expected_binding_verify "$home" "$root" "$identity" "$expected_binding" "$donor" "$registry_state" || return "$?"
  fi
  # Spec 074 T2a: hand on the seed's canonical donor verify only for the bound
  # expected donor, from this process, at this release. attach-fastpath.py
  # honours it only for identical owner bytes and re-proves every leaf.
  if [ -n "$donor" ] && [ -n "${_ATTACHMENT_DONOR_PROOF:-}" ] &&
     ! printf '%s\n' "$donor" | jq -e 'has("candidates")' >/dev/null 2>&1; then
    IFS=$'\t' read -r proof_pid proof_owner proof_digest proof_release <<< "$_ATTACHMENT_DONOR_PROOF"
    proof_donor_owner="$home/state/attachments/$checkout/$(printf '%s\n' "$donor" | jq -r '.worktree_id').json" || proof_donor_owner=""
    if [ "$proof_pid" = "$$" ] && [ "$proof_release" = "$release" ] &&
       [ -n "$proof_donor_owner" ] && [ "$proof_owner" = "$proof_donor_owner" ] &&
       trellis_is_sha256_hex "$proof_digest"; then
      donor_proof="$proof_owner"$'\t'"$proof_digest"$'\t'"$proof_release"
    fi
  fi
  fast_tmp="$(mktemp -d "${TMPDIR:-/tmp}/trellis.fast-plan.XXXXXX")" || return 10
  fast_tmp="$(CDPATH='' cd "$fast_tmp" && pwd -P)" || return 10
  _T13_FAST_TMP="$fast_tmp"
  # --begin prints only the digests of the proposal it validated through its
  # held workspace and of the exact plan it validated; --finish binds the
  # registry write to the first and publication to the second. Both stay in
  # this process's memory, never in mutable scratch.
  begin_digests="$(printf '%s\n' "$registry_state" | TRELLIS_FASTPATH_DONOR_PROOF="$donor_proof" \
    TRELLIS_FASTPATH_CLAUDE_DECISION="${_ATTACHMENT_CLAUDE_DECISION:-}" /usr/bin/python3 -I -B "$helper" --begin "$fast_tmp" "$home" "$root" "$fleet" "$project_id" "$identity" \
    "$release" "$harnesses_json" "$donor" "$attachment_id" "$root_pin" "$common_pin" \
    "$_T13_CHECKOUT_PID" "$_T13_ATTACHMENT_PID" "$$")" || return "$?"
  proposal_digest="${begin_digests%% *}"
  plan_digest="${begin_digests#* }"
  # Python has rechecked all three pins after journaling. This shell keeps
  # them through the registry write and --finish, which rechecks them around
  # every publication step and the owner commit; cleanup checks them once
  # more, so a holder replaced after --begin is retained, never released.
  # Children get none: the registry write runs with them closed (Bash keeps
  # its saved copies close-on-exec) and Python closes them in its children.
  # The journal exists now: a failure is recoverable and must not fall back.
  bindings="$(jq -cn --arg checkout "$checkout" --arg worktree "$worktree" '[{checkout_id:$checkout,worktree_id:$worktree}]')" || return "$TRELLIS_EX_STATE"
  local_registry_write_locked_bound_rows "$home" "$fast_tmp/registry.json" "$bindings" 31<&- 32<&- 33<&- || return "$TRELLIS_EX_STATE"
  /usr/bin/python3 -I -B "$helper" --finish "$fast_tmp" "$home" "$root_pin" "$common_pin" "$proposal_digest" "$plan_digest" \
    "$_T13_CHECKOUT_PID" "$_T13_ATTACHMENT_PID" "$$"
)

# A new worktree's attach (post-checkout) lands in the post-attach job's
# checkout-lock window; it refuses, with a message, only after the bounded wait.
attach_checkout_lock_wait() {
  local common="$3" rc
  attachment_checkout_lock_wait "$@" && return 0
  rc=$?
  case "$rc" in
    "$TRELLIS_EX_CONFLICT") attach_err "another Trellis operation still holds the checkout lock for $common; retry when it finishes" ;;
    "$TRELLIS_EX_STATE") attach_err "the checkout lock $(attach_diagnostic_escape "$(_attachment_checkout_lock_path "$1" "$2")") is not a well-formed Trellis lock; inspect it, and remove it only when no Trellis process is running" ;;
  esac
  return "$rc"
}

attach_cmd_attach() (
  local home_opt="" fleet_opt="" release_opt="" expected_project_id="" root_opt="" home config fleet release root identity checkout common locked_identity locked_root_dev_ino locked_common_dev_ino project_id payload surfaces attachment_id plan journal exclude_before exclude_after exclude owner owner_release owner_fleet owner_harnesses requested_harnesses requested_release requested_fleet harnesses_json toolchain_path rc rollback_rc registry_rc selector expected_binding="" expected_donor_binding="" render_context=null
  local expected_owner_sha256="" expected_owner_parent_dev_ino="" pre_existing="[]"
  local retired="" donor_snapshot="" final_donor_snapshot="" fast_owner="" fast_status=10 donor_candidates="" fast_donor="" binding_donor=""
  local expected_owner_sha_seen=0 expected_owner_parent_seen=0
  local refresh_toolchain=0 refresh_artifacts=0 anchor_plan=""
  local expected_donor_root="" expected_donor_checkout_id="" expected_donor_worktree_id="" expected_donor_attachment_id="" expected_donor_release="" expected_donor_harnesses_json=""
  local expected_binding_requested=0 expected_fleet_seen=0 expected_project_seen=0 expected_root_seen=0 expected_checkout_seen=0 expected_worktree_seen=0 expected_attachment_seen=0 expected_release_seen=0 expected_harnesses_seen=0
  local expected_donor_binding_requested=0 expected_donor_root_seen=0 expected_donor_checkout_seen=0 expected_donor_worktree_seen=0 expected_donor_attachment_seen=0 expected_donor_release_seen=0 expected_donor_harnesses_seen=0
  local -a harnesses=() selectors=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --home) [ "$#" -ge 2 ] || { attach_usage_error '--home requires PATH'; return $?; }; home_opt="$2"; shift 2 ;;
      --fleet) [ "$#" -ge 2 ] || { attach_usage_error '--fleet requires NAME'; return $?; }; fleet_opt="$2"; shift 2 ;;
      --release) [ "$#" -ge 2 ] || { attach_usage_error '--release requires VERSION'; return $?; }; release_opt="$2"; shift 2 ;;
      --expected-fleet) [ "$#" -ge 2 ] || { attach_usage_error '--expected-fleet requires NAME'; return $?; }; expected_fleet="$2"; expected_fleet_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-project-id) [ "$#" -ge 2 ] || { attach_usage_error '--expected-project-id requires ID'; return $?; }; expected_project_id="$2"; expected_project_seen=1; shift 2 ;;
      --expected-root) [ "$#" -ge 2 ] || { attach_usage_error '--expected-root requires PATH'; return $?; }; expected_root="$2"; expected_root_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-checkout-id) [ "$#" -ge 2 ] || { attach_usage_error '--expected-checkout-id requires ID'; return $?; }; expected_checkout_id="$2"; expected_checkout_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-worktree-id) [ "$#" -ge 2 ] || { attach_usage_error '--expected-worktree-id requires ID'; return $?; }; expected_worktree_id="$2"; expected_worktree_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-attachment-id) [ "$#" -ge 2 ] || { attach_usage_error '--expected-attachment-id requires ID'; return $?; }; expected_attachment_id="$2"; expected_attachment_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-release) [ "$#" -ge 2 ] || { attach_usage_error '--expected-release requires VERSION'; return $?; }; expected_release="$2"; expected_release_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-harnesses-json) [ "$#" -ge 2 ] || { attach_usage_error '--expected-harnesses-json requires JSON'; return $?; }; expected_harnesses_json="$2"; expected_harnesses_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-donor-root) [ "$#" -ge 2 ] || { attach_usage_error '--expected-donor-root requires PATH'; return $?; }; expected_donor_root="$2"; expected_donor_root_seen=1; expected_donor_binding_requested=1; expected_binding_requested=1; shift 2 ;;
      --expected-donor-checkout-id) [ "$#" -ge 2 ] || { attach_usage_error '--expected-donor-checkout-id requires ID'; return $?; }; expected_donor_checkout_id="$2"; expected_donor_checkout_seen=1; expected_donor_binding_requested=1; expected_binding_requested=1; shift 2 ;;
      --expected-donor-worktree-id) [ "$#" -ge 2 ] || { attach_usage_error '--expected-donor-worktree-id requires ID'; return $?; }; expected_donor_worktree_id="$2"; expected_donor_worktree_seen=1; expected_donor_binding_requested=1; expected_binding_requested=1; shift 2 ;;
      --expected-donor-attachment-id) [ "$#" -ge 2 ] || { attach_usage_error '--expected-donor-attachment-id requires ID'; return $?; }; expected_donor_attachment_id="$2"; expected_donor_attachment_seen=1; expected_donor_binding_requested=1; expected_binding_requested=1; shift 2 ;;
      --expected-donor-release) [ "$#" -ge 2 ] || { attach_usage_error '--expected-donor-release requires VERSION'; return $?; }; expected_donor_release="$2"; expected_donor_release_seen=1; expected_donor_binding_requested=1; expected_binding_requested=1; shift 2 ;;
      --donor-candidates) [ "$#" -ge 2 ] || { attach_usage_error '--donor-candidates requires JSON'; return $?; }; donor_candidates="$2"; shift 2 ;;
      --expected-donor-harnesses-json) [ "$#" -ge 2 ] || { attach_usage_error '--expected-donor-harnesses-json requires JSON'; return $?; }; expected_donor_harnesses_json="$2"; expected_donor_harnesses_seen=1; expected_donor_binding_requested=1; expected_binding_requested=1; shift 2 ;;
      --expected-owner-sha256) [ "$#" -ge 2 ] || { attach_usage_error '--expected-owner-sha256 requires SHA256'; return $?; }; expected_owner_sha256="$2"; expected_owner_sha_seen=1; shift 2 ;;
      --expected-owner-parent-dev-ino) [ "$#" -ge 2 ] || { attach_usage_error '--expected-owner-parent-dev-ino requires DEV:INO'; return $?; }; expected_owner_parent_dev_ino="$2"; expected_owner_parent_seen=1; shift 2 ;;
      --harness) [ "$#" -ge 2 ] || { attach_usage_error '--harness requires NAME'; return $?; }; harnesses+=("$2"); shift 2 ;;
      --refresh-toolchain) refresh_toolchain=1; shift ;;
      --refresh-artifacts) refresh_artifacts=1; shift ;;
      --)
        shift
        [ "$#" -eq 1 ] || { attach_usage_error 'attach requires exactly one PATH after --'; return $?; }
        [ -z "$root_opt" ] || { attach_usage_error 'attach accepts one PATH'; return $?; }
        root_opt="$1"
        shift
        ;;
      -h|--help) attach_usage; return 0 ;;
      -*) attach_usage_error "unknown attach option: $1"; return $? ;;
      *) [ -z "$root_opt" ] || { attach_usage_error 'attach accepts one PATH'; return $?; }; root_opt="$1"; shift ;;
    esac
  done
  [ "$#" -eq 0 ] || { attach_usage_error "unexpected argument: $1"; return $?; }
  [ -n "$root_opt" ] || { attach_usage_error 'attach requires PATH'; return $?; }
  if [ "$refresh_artifacts" -eq 1 ]; then
    if [ "$refresh_toolchain" -eq 1 ] || [ -n "$fleet_opt" ] || [ -n "$release_opt" ] ||
       [ "${#harnesses[@]}" -ne 0 ] || [ "$expected_binding_requested" -eq 1 ] ||
       [ "$expected_project_seen" -eq 1 ] || [ "$expected_owner_sha_seen" -eq 1 ] || [ "$expected_owner_parent_seen" -eq 1 ]; then
      attach_usage_error '--refresh-artifacts accepts only --home and PATH'
      return "$TRELLIS_EX_USAGE"
    fi
    attach_refresh_artifacts "$home_opt" "$root_opt"
    return "$?"
  fi
  if [ "$refresh_toolchain" -eq 1 ]; then
    if [ -n "$fleet_opt" ] || [ -n "$release_opt" ] || [ "${#harnesses[@]}" -ne 0 ] ||
       [ "$expected_binding_requested" -eq 1 ] || [ "$expected_project_seen" -eq 1 ] ||
       [ "$expected_owner_sha_seen" -eq 1 ] || [ "$expected_owner_parent_seen" -eq 1 ]; then
      attach_usage_error '--refresh-toolchain accepts only --home and PATH'
      return "$TRELLIS_EX_USAGE"
    fi
    attach_refresh_toolchain "$home_opt" "$root_opt"
    return "$?"
  fi
  requested_harnesses="$(attach_normalize_harnesses "${harnesses[@]+"${harnesses[@]}"}")" || return "$?"
  home="$(trellis_home_resolve "$home_opt")" || return "$?"
  config="$(trellis_home_config_path "$home")"
  root="$(attach_canonical_root "$root_opt")" || return "$?"
  [ -z "$expected_project_id" ] || local_registry_require_project_id "$expected_project_id" || return "$?"
  project_id="$(local_registry_manifest_project_id "$root/.trellis.json")" || return "$?"
  [ -z "$expected_project_id" ] || [ "$project_id" = "$expected_project_id" ] || {
    attach_err "project manifest ID $project_id does not match expected registry project ID $expected_project_id"
    return "$TRELLIS_EX_CONFLICT"
  }
  if [ "$expected_binding_requested" -eq 1 ]; then
    if [ "$expected_fleet_seen" -ne 1 ] || [ "$expected_project_seen" -ne 1 ] ||
       [ "$expected_root_seen" -ne 1 ] || [ "$expected_checkout_seen" -ne 1 ] ||
       [ "$expected_worktree_seen" -ne 1 ] || [ "$expected_attachment_seen" -ne 1 ] ||
       [ "$expected_release_seen" -ne 1 ] || [ "$expected_harnesses_seen" -ne 1 ]; then
      attach_usage_error 'expected repair binding requires fleet, project, root, checkout, worktree, attachment, release, and harnesses'
      return "$TRELLIS_EX_USAGE"
    fi
    expected_binding="$(attach_expected_binding_build "$expected_fleet" "$expected_project_id" "$expected_root" \
      "$expected_checkout_id" "$expected_worktree_id" "$expected_attachment_id" \
      "$expected_release" "$expected_harnesses_json")" || return "$?"
  fi
  if [ "$expected_donor_binding_requested" -eq 1 ]; then
    if [ "$expected_donor_root_seen" -ne 1 ] || [ "$expected_donor_checkout_seen" -ne 1 ] ||
       [ "$expected_donor_worktree_seen" -ne 1 ] || [ "$expected_donor_attachment_seen" -ne 1 ] ||
       [ "$expected_donor_release_seen" -ne 1 ] || [ "$expected_donor_harnesses_seen" -ne 1 ]; then
      attach_usage_error 'expected donor binding requires root, checkout, worktree, attachment, release, and harnesses'
      return "$TRELLIS_EX_USAGE"
    fi
    [ -z "$expected_attachment_id" ] || {
      attach_usage_error 'expected donor binding requires an unattached target state'
      return "$TRELLIS_EX_USAGE"
    }
    [ "$expected_donor_checkout_id" = "$expected_checkout_id" ] || {
      attach_usage_error 'expected donor checkout ID must match the target checkout ID'
      return "$TRELLIS_EX_USAGE"
    }
    [ "$expected_donor_worktree_id" != "$expected_worktree_id" ] &&
      [ "$expected_donor_root" != "$expected_root" ] || {
      attach_usage_error 'expected donor must name a different worktree from the target'
      return "$TRELLIS_EX_USAGE"
    }
    expected_donor_binding="$(attach_expected_donor_binding_build "$expected_fleet" "$expected_project_id" \
      "$expected_donor_root" "$expected_donor_checkout_id" "$expected_donor_worktree_id" \
      "$expected_donor_attachment_id" "$expected_donor_release" "$expected_donor_harnesses_json")" || return "$?"
  fi
  if [ -n "$donor_candidates" ]; then
    # A seed's registry-ordered donor candidates, none verified yet: the
    # donor fast path admits one under its locks; a miss selects canonically.
    if [ "$expected_binding_requested" -ne 1 ] || [ "$expected_donor_binding_requested" -eq 1 ] ||
       ! printf '%s\n' "$donor_candidates" | jq -e '
         type == "array" and length > 0
         and all(.[]; type == "object" and (keys | sort) == ["attachment_id","root","worktree_id"]
                      and (.worktree_id | type == "string" and test("^[0-9a-f]{64}$"))
                      and (.root | type == "string" and startswith("/"))
                      and (.attachment_id | type == "string" and length > 0))' >/dev/null 2>&1; then
      attach_usage_error '--donor-candidates requires the expected binding, no expected donor, and a list of worktree_id, root and attachment_id'
      return "$TRELLIS_EX_USAGE"
    fi
    binding_donor="$(jq -cn --argjson candidates "$donor_candidates" '{candidates:$candidates}')" || return "$TRELLIS_EX_STATE"
  else
    binding_donor="$expected_donor_binding"
  fi
  if [ "$expected_owner_sha_seen" -ne "$expected_owner_parent_seen" ]; then
    attach_usage_error 'expected owner repair state requires both owner SHA-256 and ownership parent DEV:INO'
    return "$TRELLIS_EX_USAGE"
  fi
  if [ "$expected_owner_sha_seen" -eq 1 ]; then
    attach_expected_sha256_valid "$expected_owner_sha256" || {
      attach_usage_error 'expected owner SHA-256 must be 64 lowercase hexadecimal characters'
      return "$TRELLIS_EX_USAGE"
    }
    attach_expected_directory_identity_valid "$expected_owner_parent_dev_ino" || {
      attach_usage_error 'expected ownership parent DEV:INO is invalid'
      return "$TRELLIS_EX_USAGE"
    }
  fi
  trellis_home_prepare_home "$home" || return "$?"
  identity="$(local_registry_identity_for_root "$root")" || return "$?"
  { IFS= read -r -d '' checkout && IFS= read -r -d '' common; } < <(
    printf '%s\n' "$identity" | jq -j '.checkout_id, "\u0000", .git_common_dir, "\u0000"'
  ) || return "$TRELLIS_EX_STATE"
  locked_identity="$identity"
  locked_root_dev_ino="$(attach_relink_directory_identity "$root")" || return "$?"
  locked_common_dev_ino="$(attach_relink_directory_identity "$common")" || return "$?"
  attach_checkout_lock_wait "$home" "$checkout" "$common" || return "$?"
  _attachment_install_checkout_lock_traps
  # Globals and literal fd numbers survive Bash 3.2 EXIT/TERM trap unwinding.
  # An occupied fd is never clobbered: it merely disables this fast path.
  unset _T13_OWN_31 _T13_CHECKOUT_PID
  _T13_OWN_31=0; _T13_CHECKOUT_PID="$_ATTACHMENT_PROCESS_PID"
  trap 'attach_t13_close_checkout_pin || :; _attachment_checkout_lock_release >/dev/null 2>&1' EXIT
  if ! { : <&31; } 2>/dev/null; then
    # Prime the kernel name here so the donor subshell's pin checks inherit it.
    if { exec 31<"$_ATTACHMENT_CHECKOUT_LOCK_HOLDER"; } 2>/dev/null; then _T13_OWN_31=1; _attachment_os_name_cache; fi
  fi
  if [ -e "$home/state/release-adoptions/$checkout" ] || [ -L "$home/state/release-adoptions/$checkout" ]; then
    attach_err "pending group adoption for $root ($checkout); remedy: retry release adopt with the same selector to recover"
    return "$TRELLIS_EX_CONFLICT"
  fi
  if [ -n "${ATTACHMENT_TEST_HOLD_CHECKOUT_LOCK:-}" ]; then sleep "$ATTACHMENT_TEST_HOLD_CHECKOUT_LOCK"; fi
  if [ -n "$expected_donor_binding" ] || [ -n "$donor_candidates" ]; then
    attach_expected_binding_test_barrier || return "$?"
  fi
  identity="$(attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino")" || return "$?"
  # identity == locked_identity was just proved, so $checkout and $common are unchanged.
  retired="$(attach_retire_missing_owners "$home" "$identity")"
  if [ -n "$retired" ] && [ -n "$donor_candidates" ]; then
    # The seed listed its candidates before the retirement; a retired one is no donor.
    donor_candidates="$(printf '%s\n' "$donor_candidates" | jq -c --arg retired "$retired" '
      ($retired | split("\n")) as $gone | map(select(.worktree_id as $id | $gone | index($id) | not))')" || return "$TRELLIS_EX_STATE"
    binding_donor="$(jq -cn --argjson candidates "$donor_candidates" '{candidates:$candidates}')" || return "$TRELLIS_EX_STATE"
  fi
  project_id="$(local_registry_manifest_project_id "$root/.trellis.json")" || return "$?"
  [ -z "$expected_project_id" ] || [ "$project_id" = "$expected_project_id" ] || {
    attach_err 'project manifest changed while waiting for the expected repair binding'
    return "$TRELLIS_EX_CONFLICT"
  }
  if [ -n "$expected_binding" ]; then
    attach_expected_binding_verify "$home" "$root" "$identity" "$expected_binding" "$binding_donor" || return "$?"
  fi

  # This has to precede the exact-owner and new linked-worktree attach paths.
  attach_hooks_check_husky_reset "$home" "$checkout" "$root" || return "$?"

  if owner="$(attach_existing_owner "$home" "$identity")"; then
    attach_t13_close_checkout_pin || return "$TRELLIS_EX_CONFLICT"
    attach_expected_owner_state_matches "$owner" "$expected_owner_sha256" "$expected_owner_parent_dev_ino" || return "$?"
    owner_harnesses="$(attach_reconcile_bound_harnesses "$home" "$owner" "$identity")" || return "$?"
    attach_expected_binding_owner_matches "$owner" "$expected_binding" "$owner_harnesses" || return "$?"
    attach_verify_owner_artifacts_except_absent_anchor "$home" "$owner" "$root" || {
      rc=$?
      attach_err "exact-owner reconcile refused: non-exact owner $owner: live artifacts disagree with recorded inventory"
      return "$rc"
    }
    if printf '%s\n' "$owner_harnesses" | jq -e 'index("opencode") != null' >/dev/null 2>&1 &&
       { [ -e "$root/.opencode/opencode.jsonc" ] || [ -L "$root/.opencode/opencode.jsonc" ]; }; then
      attach_err 'OpenCode sibling .opencode/opencode.jsonc conflicts with .opencode/opencode.json; merge or remove .opencode/opencode.jsonc before attaching'
      return "$TRELLIS_EX_CONFLICT"
    fi
    owner_release="$(jq -r '.release' "$owner")" || return "$TRELLIS_EX_STATE"
    owner_fleet="$(jq -r '.fleet' "$owner")" || return "$TRELLIS_EX_STATE"
    [ "$requested_harnesses" = "$owner_harnesses" ] || { attach_err "requested harnesses differ from the recorded attachment"; return "$TRELLIS_EX_CONFLICT"; }
    if [ -n "$release_opt" ] || [ -n "${TRELLIS_RELEASE:-}" ]; then
      requested_release="$(trellis_home_resolve_release "$release_opt" "" "")" || return "$?"
      [ "$requested_release" = "$owner_release" ] || { attach_err "recorded release $owner_release conflicts with requested release $requested_release; use release adopt"; return "$TRELLIS_EX_CONFLICT"; }
    fi
    if [ -n "$fleet_opt" ] || [ -n "${TRELLIS_FLEET:-}" ]; then
      requested_fleet="$(trellis_home_resolve_fleet "$fleet_opt" "")" || return "$?"
      [ "$requested_fleet" = "$owner_fleet" ] || { attach_err "recorded fleet conflicts with requested fleet $requested_fleet; use registry move"; return "$TRELLIS_EX_CONFLICT"; }
    fi
    attach_exclude_verify_state "$(jq -c '.exclude' "$owner")" || return "$?"
    attach_expected_binding_matches_selection "$expected_binding" "$owner_fleet" "$project_id" "$root" \
      "$identity" "$(jq -r '.attachment_id' "$owner")" "$owner_release" "$owner_harnesses" || return "$?"
    attach_expected_binding_verify "$home" "$root" "$identity" "$expected_binding" "$binding_donor" || return "$?"
    attach_expected_binding_owner_matches "$owner" "$expected_binding" "$owner_harnesses" || return "$?"
    attach_expected_owner_state_matches "$owner" "$expected_owner_sha256" "$expected_owner_parent_dev_ino" || return "$?"
    # Owner publication precedes hook installation; finish an interrupted install
    # before exact-owner reconciliation verifies the committed managed hooks.
    attach_hooks_install reattach "$home" "$owner" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino" \
      "$expected_owner_sha256" "$expected_owner_parent_dev_ino" || return "$?"
    [ -n "$owner_release" ] || return "$TRELLIS_EX_STATE"
    TRELLIS_HOME="$home" release_store_verify "$owner_release" || return "$?"
    # A refused attach withdrew its anchor; publish it only now that hooks hold.
    if [ ! -e "$root/.trellis/runtime" ] && [ ! -L "$root/.trellis/runtime" ]; then
      attach_locate_release "$home" "$owner_release" || return "$?"
      anchor_plan="$(attach_relink_runtime_anchor_plan "$root" "$_ATTACH_LOCATED_RELEASE/payload")" || return "$?"
      TRELLIS_HOME="$home" release_store_adopt_runtime_anchor_pinned "$owner_release" "$root" \
        "$(printf '%s\n' "$anchor_plan" | jq -r '.root_identity')" \
        "$(printf '%s\n' "$anchor_plan" | jq -r '.trellis_identity')" "" >/dev/null || return "$?"
    fi
    attach_reconcile_owner_registry "$home" "$owner" "$identity" || return "$?"
    attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino" >/dev/null || return "$?"
    trellis_attach_postjob_spawn "$home" "$root" || return "$?"
    attach_await_ready "$home" "$root" || return "$?"
    printf 'already attached: %s\n' "$root"
    attach_warn_multi_suite_test_cmd "$root" || true
    return 0
  fi
  if [ "$expected_owner_sha_seen" -eq 1 ]; then
    attach_err 'expected attachment owner is no longer available'
    return "$TRELLIS_EX_CONFLICT"
  fi

  fleet="$(trellis_home_resolve_fleet "$fleet_opt" "$config")" || return "$?"
  release="$(trellis_home_resolve_release "$release_opt" "$config" '')" || return "$?"
  # T13 D2: one Claude render decision (supported, unsupported, absent or
  # unreadable) for this whole attach; the fast path and any full attach
  # after a miss render with it, so Claude Code is probed once here.
  attachment_claude_decide_boundary
  attach_claude_decide_from_donor "$home" "$checkout" "$binding_donor"
  fast_donor="$binding_donor"
  if fast_owner="$(attach_try_donor_fastpath "$home" "$root" "$fleet" "$project_id" "$identity" "$release" \
    "$requested_harnesses" "$fast_donor" "$locked_root_dev_ino" "$locked_common_dev_ino" "$expected_binding")"; then
    fast_status=0
  else
    fast_status=$?
  fi
  attach_t13_close_checkout_pin || return "$TRELLIS_EX_CONFLICT"
  case "$fast_status" in
    0)
      [ -f "$fast_owner" ] && [ ! -L "$fast_owner" ] || return "$TRELLIS_EX_STATE"
      # The published owner is bound to $root; A4's frozen API accepts ROOT.
      trellis_attach_postjob_spawn "$home" "$root" || return "$?"
      attach_await_ready "$home" "$root" || return "$?"
      printf 'attached (donor fast path): %s\n' "$root"
      attach_warn_multi_suite_test_cmd "$root" || true
      return 0
      ;;
    10) ;; # No writes: run the same full preflight/transaction as before.
    *) return "$fast_status" ;;
  esac
  attach_locate_release "$home" "$release" || return "$?"
  payload="$_ATTACH_LOCATED_RELEASE/payload"
  [ -d "$payload" ] && [ ! -L "$payload" ] || return "$TRELLIS_EX_STATE"
  if [ -n "$donor_candidates" ]; then
    # Fast miss: the seed's own selection, unchanged, now under the checkout
    # lock. Its complete verify repeats the admission's only on this route.
    expected_donor_binding="$(attach_donor_select_canonical "$home" "$checkout" "$common" "$expected_fleet" \
      "$expected_project_id" "$expected_release" "$payload" "$expected_harnesses_json" "$root" "$donor_candidates")" || return "$?"
    # Only another donor than the one asked above changes the decision.
    attach_claude_decide_from_donor "$home" "$checkout" "$expected_donor_binding"
  fi
  if [ "${#harnesses[@]}" -eq 0 ]; then
    surfaces="$(surface_plan_emit "$payload")" || return "$?"
  else
    selectors=()
    for selector in "${harnesses[@]}"; do
      selectors+=("--harness" "$selector")
    done
    surfaces="$(surface_plan_main --payload "$payload" "${selectors[@]}")" || return "$?"
  fi
  pre_existing="$(attach_deferred_leaves "$root" "$payload" "$surfaces")" || return "$?"
  surfaces="$(attach_surfaces_without_deferred "$surfaces" "$pre_existing")" || return "$TRELLIS_EX_STATE"
  attach_destination_preflight "$root" "$surfaces" "$payload" || return "$?"
  attach_exclude_effective_preflight "$root" "$surfaces" || return "$?"
  if attach_contextual_render_required "$surfaces"; then
    if [ -n "$expected_donor_binding" ]; then
      donor_snapshot="$(attach_expected_donor_verify_artifacts "$home" "$expected_donor_binding")" || return "$?"
      render_context="$(printf '%s\n' "$donor_snapshot" | jq -cS '.render_context')" || return "$TRELLIS_EX_STATE"
      if [ "$render_context" = null ] ||
         ! attachment_contextual_render_context_validate "$render_context" "$home"; then
        attach_err 'expected donor has no valid trusted local SessionStart render context'
        return "$TRELLIS_EX_CONFLICT"
      fi
    else
      render_context="$(attach_contextual_render_context "$home")" || return "$?"
    fi
  fi
  harnesses_json="$(printf '%s\n' "$surfaces" | jq -c '.harnesses')" || return "$TRELLIS_EX_STATE"
  attachment_id="$(attach_uuid)" || return "$?"
  if [ -n "$expected_binding" ]; then
    attach_expected_binding_matches_selection "$expected_binding" "$fleet" "$project_id" "$root" \
      "$identity" "$attachment_id" "$release" "$harnesses_json" true || return "$?"
    attach_expected_binding_verify "$home" "$root" "$identity" "$expected_binding" "$expected_donor_binding" || return "$?"
  fi
  exclude_before="$(mktemp "${TMPDIR:-/tmp}/trellis.exclude.before.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  exclude_after="$(mktemp "${TMPDIR:-/tmp}/trellis.exclude.after.XXXXXX")" || { rm -f "$exclude_before"; return "$TRELLIS_EX_UNAVAILABLE"; }
  exclude="$(attach_exclude_preflight "$home" "$checkout" "$common" "$exclude_before" "$exclude_after" "$surfaces" "$root")" || { rc=$?; rm -f "$exclude_before" "$exclude_after"; return "$rc"; }
  if [ -n "$expected_donor_binding" ]; then
    if [ -z "$donor_snapshot" ]; then
      donor_snapshot="$(attach_expected_donor_verify_artifacts "$home" "$expected_donor_binding")" || { rc=$?; rm -f "$exclude_before" "$exclude_after"; return "$rc"; }
    fi
    toolchain_path="$(attach_donor_toolchain_resolve "$root" "$donor_snapshot")" || { rc=$?; rm -f "$exclude_before" "$exclude_after"; return "$rc"; }
  else
    toolchain_path="$(attach_caller_toolchain_resolve "trellis attach $root" "$root")" || { rc=$?; rm -f "$exclude_before" "$exclude_after"; return "$rc"; }
  fi
  plan="$(mktemp "${TMPDIR:-/tmp}/trellis.attach.plan.XXXXXX")" || { rm -f "$exclude_before" "$exclude_after"; return "$TRELLIS_EX_UNAVAILABLE"; }
  attach_plan_from_surfaces "$home" "$root" "$fleet" "$project_id" "$identity" "$release" "$attachment_id" "$payload" "$surfaces" "$exclude" "$render_context" "$pre_existing" "$toolchain_path" > "$plan" || { rc=$?; rm -f "$plan" "$exclude_before" "$exclude_after"; return "$rc"; }
  chmod 600 "$plan" || { rm -f "$plan" "$exclude_before" "$exclude_after"; return "$TRELLIS_EX_UNAVAILABLE"; }
  journal="$(_attachment_journal_path "$home" "$attachment_id")"
  identity="$(attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino")" || { rc=$?; rm -f "$plan" "$exclude_before" "$exclude_after"; return "$rc"; }
  if [ -n "$expected_donor_binding" ]; then
    final_donor_snapshot="$(attach_expected_donor_verify_artifacts "$home" "$expected_donor_binding")" || { rc=$?; rm -f "$plan" "$exclude_before" "$exclude_after"; return "$rc"; }
    if [ -n "$donor_snapshot" ] && [ "$final_donor_snapshot" != "$donor_snapshot" ]; then
      attach_err 'expected donor snapshot changed before attachment preparation'
      rm -f "$plan" "$exclude_before" "$exclude_after"
      return "$TRELLIS_EX_CONFLICT"
    fi
  fi
  attachment_prepare "$home" "$plan" "$journal" || { rc=$?; rm -f "$plan" "$exclude_before" "$exclude_after"; return "$rc"; }
  attach_register "$home" "$fleet" "$project_id" "$root" "$release" "$harnesses_json" "$attachment_id" >/dev/null
  rc=$?
  if [ "$rc" -ne 0 ]; then
    attachment_rollback "$home" "$journal"
    rollback_rc=$?
    registry_rc=0
    attach_detach_restore_registry "$home" "$(cat "$plan")" || registry_rc=$?
    rm -f "$plan" "$exclude_before" "$exclude_after"
    [ "$rollback_rc" -eq 0 ] || return "$rollback_rc"
    [ "$registry_rc" -eq 0 ] || return "$registry_rc"
    return "$rc"
  fi
  if [ "$(printf '%s\n' "$exclude" | jq -r '.managed_by_attachment')" = true ]; then
    attach_exclude_publish "$exclude"
  else
    attach_exclude_verify_state "$exclude"
  fi
  rc=$?
  if [ "$rc" -ne 0 ]; then
    attachment_rollback "$home" "$journal"
    rollback_rc=$?
    if [ "$(printf '%s\n' "$exclude" | jq -r '.managed_by_attachment')" = true ]; then
      attach_exclude_recover "$exclude" >/dev/null 2>&1 || true
    fi
    registry_rc=0
    attach_detach_restore_registry "$home" "$(cat "$plan")" || registry_rc=$?
    rm -f "$plan" "$exclude_before" "$exclude_after"
    [ "$rollback_rc" -eq 0 ] || return "$rollback_rc"
    [ "$registry_rc" -eq 0 ] || return "$registry_rc"
    return "$rc"
  fi
  if [ "${ATTACHMENT_FAULT_PHASE:-}" = prepared ]; then
    rm -f "$plan" "$exclude_before" "$exclude_after"
    return "$TRELLIS_EX_UNAVAILABLE"
  fi
  attachment_commit "$home" "$journal"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    # Owner publication commits the attachment even if final journal cleanup was interrupted.
    # Only an owner-absent rollback may restore the pre-attachment exclude bytes.
    if ! owner="$(attach_existing_owner "$home" "$identity")"; then
      if [ "$(printf '%s\n' "$exclude" | jq -r '.managed_by_attachment')" = true ]; then
        attach_exclude_recover "$exclude" >/dev/null 2>&1 || true
      fi
      registry_rc=0
      attach_detach_restore_registry "$home" "$(cat "$plan")" || registry_rc=$?
    fi
    rm -f "$plan" "$exclude_before" "$exclude_after"
    [ "${registry_rc:-0}" -eq 0 ] || return "$registry_rc"
    return "$rc"
  fi
  # R5.2: the managed dispatcher is created and pinned only after commit, on
  # purpose. The install reads the committed owner record, and the attach
  # journal/rollback structures carry no hooks state, so an earlier relink
  # could not be rolled back after a kill. Ordering stays
  # create-then-pinned-relink with the loud core.hooksPath preflight in
  # attach_hooks_install; detach covers the residual window with the UNGATED
  # warning in attach_detach_restore_hooks.
  owner="$(attach_existing_owner "$home" "$identity")" || { rm -f "$plan" "$exclude_before" "$exclude_after"; return "$TRELLIS_EX_STATE"; }
  attach_hooks_install attach "$home" "$owner" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    # A refused install keeps the committed owner for relink or detach, but
    # withdraws the runtime anchor: destination preflight refused any earlier
    # link, so this one is ours, and the project stays inert until relink.
    if _attachment_parent_safe "$root" .trellis/runtime && [ -L "$root/.trellis/runtime" ] &&
       [ "$(readlink "$root/.trellis/runtime")" = "$payload" ]; then
      rm -f "${root:?}/.trellis/runtime" ||
        attach_err "could not withdraw the runtime anchor of $(attach_diagnostic_escape "$root"); run trellis relink or detach"
    fi
    rm -f "$plan" "$exclude_before" "$exclude_after"
    return "$rc"
  fi
  rm -f "$plan" "$exclude_before" "$exclude_after"
  attach_reconcile_owner_registry "$home" "$owner" "$identity" "$harnesses_json" || return "$?"
  trellis_attach_postjob_spawn "$home" "$root" "$identity" || return "$?"
  attach_await_ready "$home" "$root" || return "$?"
  printf 'attached: %s\n' "$root"
  attach_warn_multi_suite_test_cmd "$root" || true
)

attach_orphan_journal_refuse() {
  attach_err "orphan journal discard refused: $2; restore the recorded root $(attach_diagnostic_escape "$1") and use normal trellis recover"
  return "$TRELLIS_EX_CONFLICT"
}

# Only a live, committed owner of this checkout can witness shared state.
attach_orphan_shared_state_exact() {
  local home="$1" record="$2" identity="$3" checkout common candidate root bound harnesses payload
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  common="$(printf '%s\n' "$identity" | jq -r '.git_common_dir')" || return "$TRELLIS_EX_STATE"
  # shellcheck source=lib/health-checks.sh disable=SC1090,SC1091
  . "$SCRIPT_DIR/lib/health-checks.sh" || return "$TRELLIS_EX_UNAVAILABLE"
  for candidate in "$home/state/attachments/$checkout/"*.json; do
    [ -f "$candidate" ] && [ ! -L "$candidate" ] || continue
    trellis_jq -e --arg checkout "$checkout" --arg common "$common" --argjson record "$record" '
      .status == "committed" and .checkout_id == $checkout and .worktree_id != $record.worktree_id
      and .fleet == $record.fleet and .project_id == $record.project_id
      and .exclude.git_common_dir == $common and .exclude.managed_by_attachment == true
      and .git_hooks.enabled == true
    ' "$candidate" >/dev/null 2>&1 || continue
    attachment_verify "$home" "$candidate" >/dev/null 2>&1 || continue
    root="$(jq -r '.worktree_root' "$candidate")" || continue
    bound="$(local_registry_identity_for_root "$root" 2>/dev/null)" || continue
    harnesses="$(attach_reconcile_bound_harnesses "$home" "$candidate" "$bound" 2>/dev/null)" || continue
    attach_locate_release "$home" "$(jq -r '.release' "$candidate")" 2>/dev/null || continue
    payload="$_ATTACH_LOCATED_RELEASE"
    hc_portable_excludes "$home" "$candidate" "$payload/payload" "$harnesses" >/dev/null 2>&1 || continue
    hc_portable_hooks_path "$home" "$root" "$checkout" "$candidate" >/dev/null 2>&1 || continue
    return 0
  done
  return "$TRELLIS_EX_CONFLICT"
}

# Inspect every write path without replaying or folding the evidence. Ordinary
# recovery keeps its live-root requirement; this mode binds a vanished root to
# a surviving checkout instead.
attach_orphan_journal_record() {
  local home="$1" journal="$2" identity="$3" attachment="$4" record root checkout common worktree owner log filter shared existing_parent
  _attachment_canonical_file "$journal" || { attach_orphan_journal_refuse "$journal" 'unsafe journal path'; return $?; }
  case "$(jq -r '.status // empty' "$journal" 2>/dev/null)" in
    prepared)
      _attachment_journal_json_valid "$journal" || { attach_orphan_journal_refuse "$journal" 'invalid prepared journal'; return $?; }
      [ "$journal" = "$(_attachment_journal_path "$home" "$attachment")" ] || return "$TRELLIS_EX_CONFLICT"
      record="$(jq -c . "$journal")" || return "$TRELLIS_EX_STATE"
      ;;
    detaching)
      _attachment_detach_journal_data_valid "$journal" || { attach_orphan_journal_refuse "$journal" 'invalid detach journal'; return $?; }
      [ "$journal" = "$(_attachment_detach_journal_path "$home" "$attachment")" ] || return "$TRELLIS_EX_CONFLICT"
      record="$(jq -c '.original_owner' "$journal")" || return "$TRELLIS_EX_STATE"
      ;;
    *) attach_orphan_journal_refuse "$journal" 'not a project attach or detach journal'; return $? ;;
  esac
  root="$(printf '%s\n' "$record" | jq -r '.worktree_root')" || return "$TRELLIS_EX_STATE"
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  common="$(printf '%s\n' "$identity" | jq -r '.git_common_dir')" || return "$TRELLIS_EX_STATE"
  worktree="$(attach_sha_text "$root")" || return "$TRELLIS_EX_STATE"
  if ! printf '%s\n' "$record" | jq -e --arg checkout "$checkout" --arg common "$common" --arg worktree "$worktree" \
      --arg attachment "$attachment" --arg project "$(local_registry_manifest_project_id "$(printf '%s\n' "$identity" | jq -r '.root')/.trellis.json")" \
      --arg managed "$home/state/git-hooks/$checkout" '
      .attachment_id == $attachment and .checkout_id == $checkout and .worktree_id == $worktree
      and .project_root == .worktree_root and .project_id == $project
      and .exclude.git_common_dir == $common and .exclude.path == ($common + "/info/exclude")
      and (if .git_hooks.enabled == true then .git_hooks.managed_hooks_path == $managed else true end)
    ' >/dev/null; then
    attach_orphan_journal_refuse "$root" 'journal does not bind to this checkout'; return $?
  fi
  if [ -e "$root" ] || [ -L "$root" ]; then
    attach_orphan_journal_refuse "$root" 'recorded root is present or unsafe'; return $?
  fi
  existing_parent="$(dirname "$root")"
  while [ ! -e "$existing_parent" ] && [ ! -L "$existing_parent" ]; do
    existing_parent="$(dirname "$existing_parent")"
  done
  if ! _attachment_canonical_dir "$existing_parent"; then
    attach_orphan_journal_refuse "$root" 'recorded root has an unsafe ancestor'; return $?
  fi
  owner="$(_attachment_ownership_path "$home" "$checkout" "$worktree")"
  if [ -e "$owner" ] || [ -L "$owner" ]; then
    attach_orphan_journal_refuse "$root" 'an owner record still exists'; return $?
  fi
  if ! jq -e --arg root "$root" '
    def inside: type == "string" and startswith($root + "/")
      and (contains("//") | not) and (test("(^|/)\\.\\.?(/|$)") | not) and (test("[[:cntrl:]]") | not);
    [.pending.staging_path?, .removal.path?, .external.render_pending.staging_path?]
      | all(. == null or inside)
  ' "$journal" >/dev/null; then
    attach_orphan_journal_refuse "$root" 'a recorded write lies outside the vanished root'; return $?
  fi
  if ! jq -e '(.next_owner // null) == null and (.external.registry_update // null) == null' "$journal" >/dev/null; then
    attach_orphan_journal_refuse "$root" 'partial-harness registry writes require normal recovery'; return $?
  fi
  log="$(_attachment_progress_path "$home" "$attachment")"
  if [ -e "$log" ] || [ -L "$log" ]; then
    if ! _attachment_canonical_file "$log" || [ "$(_attachment_mode "$log")" != 600 ]; then
      attach_orphan_journal_refuse "$root" 'unsafe progress log'; return $?
    fi
    if [ -s "$log" ]; then
      # Replay only in memory to validate event shapes/order, checking every
      # historical staging/removal path rather than only the final state.
      filter='
        def inside: type == "string" and startswith($root + "/")
          and (contains("//") | not) and (test("(^|/)\\.\\.?(/|$)") | not) and (test("[[:cntrl:]]") | not);
        select($log | endswith("\n"))
        | ($log | split("\n") | .[0:-1] | map(fromjson)) as $events
        | (if .status == "detaching" then .original_owner else . end)
        | select(($events | length) > 0 and ($events[0].phase | type == "number" and floor == . and . >= 0)
                 and $events[0].phase <= (.artifacts | length))
        | select(all($events[]; if .e == "pending" then (.staging_path | inside)
                                elif .e == "removal" then (.path | inside) else true end))
        | .phase = $events[0].phase | .applied = .artifacts[0:.phase] | .pending = null | .removal = null
        | '
      # shellcheck disable=SC2154 # defined in scripts/lib/attachment.sh
      if ! jq -e --arg root "$root" --rawfile log "$log" "$filter $_attachment_progress_fold_filter" "$journal" >/dev/null 2>&1; then
        attach_orphan_journal_refuse "$root" 'invalid, torn or out-of-root progress log'; return $?
      fi
    fi
  fi
  shared="$(jq -r '
    if .status == "prepared" then (.exclude.managed_by_attachment == true or .git_hooks.enabled == true)
    else (.original_owner.exclude.managed_by_attachment == true or .original_owner.git_hooks.enabled == true
          or .external.exclude_action != "none" or .external.restore_hooks == true or .external.transfer != null) end
  ' "$journal")" || return "$TRELLIS_EX_STATE"
  if [ "$shared" = true ] && ! attach_orphan_shared_state_exact "$home" "$record" "$identity"; then
    attach_orphan_journal_refuse "$root" 'no other committed owner verifies the shared exclude block and dispatcher'; return $?
  fi
  printf '%s\n' "$record"
}

attach_discard_orphan_journal() (
  local home="$1" identity="$2" attachment="$3" journal='' candidate record root checkout worktree log
  local journal_sha log_sha=none archive archived_journal archived_log day rc moved_log=false
  for candidate in "$(_attachment_journal_path "$home" "$attachment")" "$(_attachment_detach_journal_path "$home" "$attachment")"; do
    [ -e "$candidate" ] || [ -L "$candidate" ] || continue
    [ -z "$journal" ] || { attach_orphan_journal_refuse "$candidate" 'multiple journals use this attachment ID'; return $?; }
    journal="$candidate"
  done
  [ -n "$journal" ] || { attach_orphan_journal_refuse "$attachment" 'no selected journal exists'; return $?; }
  record="$(attach_orphan_journal_record "$home" "$journal" "$identity" "$attachment")" || return $?
  root="$(printf '%s\n' "$record" | jq -r '.worktree_root')"
  checkout="$(printf '%s\n' "$record" | jq -r '.checkout_id')"
  worktree="$(printf '%s\n' "$record" | jq -r '.worktree_id')"
  log="$(_attachment_progress_path "$home" "$attachment")"
  journal_sha="$(attach_sha_file "$journal")" || return $?
  [ ! -f "$log" ] || log_sha="$(attach_sha_file "$log")" || return $?
  if _attachment_lock_reclaim "$home" "$checkout" "$worktree" "$attachment" &&
     _attachment_lock_acquire "$home" "$checkout" "$worktree" "$attachment"; then :; else
    attach_orphan_journal_refuse "$root" 'transaction or publisher lock is live or unsafe'; return $?
  fi
  _attachment_install_lock_traps
  record="$(attach_orphan_journal_record "$home" "$journal" "$identity" "$attachment")" || return $?
  [ "$(attach_sha_file "$journal")" = "$journal_sha" ] || { attach_orphan_journal_refuse "$root" 'journal changed'; return $?; }
  if [ "$log_sha" != none ]; then
    [ "$(attach_sha_file "$log")" = "$log_sha" ] || { attach_orphan_journal_refuse "$root" 'progress log changed'; return $?; }
  elif [ -e "$log" ] || [ -L "$log" ]; then
    attach_orphan_journal_refuse "$root" 'progress log appeared'; return $?
  fi
  day="$(date -u +%Y-%m-%d)" || return "$TRELLIS_EX_UNAVAILABLE"
  archive="$home/backups/discarded-journals-$day"
  if ! _attachment_ensure_private_dir "$home/backups" || ! _attachment_ensure_private_dir "$archive"; then
    attach_orphan_journal_refuse "$root" 'unsafe archive directory'; return $?
  fi
  archived_journal="$archive/${journal##*/}"; archived_log="$archive/${log##*/}"
  if [ -e "$archived_journal" ] || [ -L "$archived_journal" ] || [ -e "$archived_log" ] || [ -L "$archived_log" ]; then
    attach_orphan_journal_refuse "$root" "archive destination already exists at $(attach_diagnostic_escape "$archive")"; return $?
  fi
  # Clear only this exact ID. Failed archival stays retryable when it is
  # already absent; all inventory and other owners remain unchanged.
  attach_detach_restore_registry "$home" "$record" || return $?
  record="$(attach_orphan_journal_record "$home" "$journal" "$identity" "$attachment")" || return $?
  [ "$(attach_sha_file "$journal")" = "$journal_sha" ] || { attach_orphan_journal_refuse "$root" 'journal changed before archival'; return $?; }
  if [ "$log_sha" != none ]; then
    [ "$(attach_sha_file "$log")" = "$log_sha" ] || return "$TRELLIS_EX_CONFLICT"
    release_store_rename_no_clobber "$log" "$archived_log" || return $?
    moved_log=true
  fi
  if release_store_rename_no_clobber "$journal" "$archived_journal"; then :; else
    rc=$?
    if [ "$moved_log" = true ]; then
      release_store_rename_no_clobber "$archived_log" "$log" ||
        attach_err "progress log retained at $(attach_diagnostic_escape "$archived_log"); journal remains at $(attach_diagnostic_escape "$journal")"
    fi
    return "$rc"
  fi
  [ "$(attach_sha_file "$archived_journal")" = "$journal_sha" ] && [ "$(_attachment_mode "$archived_journal")" = 600 ] || return "$TRELLIS_EX_CONFLICT"
  if [ "$moved_log" = true ]; then
    [ "$(attach_sha_file "$archived_log")" = "$log_sha" ] && [ "$(_attachment_mode "$archived_log")" = 600 ] || return "$TRELLIS_EX_CONFLICT"
  fi
  printf 'archived orphan journal: %s\n' "$archived_journal"
  [ "$moved_log" != true ] || printf 'archived progress log: %s\n' "$archived_log"
)

attach_orphan_owner_refuse() {
  attach_err "orphan owner retire refused: $2; record kept at $(attach_diagnostic_escape "$1")"
  return "$TRELLIS_EX_CONFLICT"
}

# An owner record whose worktree is gone and that Git no longer lists (doctor's
# `orphan-owner-record ... missing`) blocks detach --all-worktrees and attach of
# the checkout. It can be retired only when it binds to the surviving checkout
# exactly, no journal or progress log is in flight for it, and any shared state
# it managed has another verified committed owner. Prints the record on success.
attach_orphan_owner_record() {
  local home="$1" owner="$2" identity="$3" worktree="$4" record root checkout common attachment verdict shared candidate state fleet project_id key
  if [ ! -e "$owner" ] && [ ! -L "$owner" ]; then
    attach_orphan_owner_refuse "$owner" 'no owner record uses this worktree ID'; return $?
  fi
  if ! _attachment_canonical_file "$owner" || ! _attachment_owner_json_valid "$owner"; then
    attach_orphan_owner_refuse "$owner" 'invalid owner record'; return $?
  fi
  record="$(jq -c . "$owner")" || return "$TRELLIS_EX_STATE"
  root="$(printf '%s\n' "$record" | jq -r '.worktree_root')" || return "$TRELLIS_EX_STATE"
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  common="$(printf '%s\n' "$identity" | jq -r '.git_common_dir')" || return "$TRELLIS_EX_STATE"
  if ! printf '%s\n' "$record" | jq -e --arg checkout "$checkout" --arg common "$common" --arg worktree "$worktree" \
      --arg root_id "$(attach_sha_text "$root")" \
      --arg project "$(local_registry_manifest_project_id "$(printf '%s\n' "$identity" | jq -r '.root')/.trellis.json")" \
      --arg managed "$home/state/git-hooks/$checkout" '
      .status == "committed" and .checkout_id == $checkout and .worktree_id == $worktree and .worktree_id == $root_id
      and .project_root == .worktree_root and .project_id == $project
      and .exclude.git_common_dir == $common and .exclude.path == ($common + "/info/exclude")
      and (if .git_hooks.enabled == true then .git_hooks.managed_hooks_path == $managed else true end)
    ' >/dev/null; then
    attach_orphan_owner_refuse "$owner" 'owner record does not bind to this checkout'; return $?
  fi
  if [ -e "$root" ] || [ -L "$root" ]; then
    attach_orphan_owner_refuse "$owner" "recorded root $(attach_diagnostic_escape "$root") is present; detach it from there"; return $?
  fi
  if ! _attachment_missing_root_ancestor_canonical "$root"; then
    attach_orphan_owner_refuse "$owner" 'recorded root has an unsafe ancestor'; return $?
  fi
  verdict="$(attachment_owner_orphan_reason "$owner")" || return "$TRELLIS_EX_STATE"
  if [ "$verdict" = live ]; then
    attach_orphan_owner_refuse "$owner" "git does not report the worktree as removed (live); remount it if on an unmounted volume (or git worktree lock it), or run git worktree prune only if the worktree is truly gone"; return $?
  elif [ "$verdict" != missing ]; then
    attach_orphan_owner_refuse "$owner" "git does not report the worktree as removed ($verdict)"; return $?
  fi
  attachment="$(printf '%s\n' "$record" | jq -r '.attachment_id')" || return "$TRELLIS_EX_STATE"
  state="$(local_registry_read_diagnostic_state "$home")" || return "$?"
  fleet="$(printf '%s\n' "$record" | jq -r '.fleet')" || return "$TRELLIS_EX_STATE"
  project_id="$(printf '%s\n' "$record" | jq -r '.project_id')" || return "$TRELLIS_EX_STATE"
  key="$(local_registry_project_key "$fleet" "$project_id")" || return "$?"
  if ! printf '%s\n' "$state" | jq -e --arg key "$key" --arg a "$attachment" '
    [ .projects | to_entries[] | select(.key != $key) | .value
      | .. | objects | .attachment_id? // empty | select(. == $a) ] | length == 0
  ' >/dev/null; then
    attach_orphan_owner_refuse "$owner" "registry binds attachment $attachment under a different fleet or project"; return $?
  fi
  for candidate in "$(_attachment_journal_path "$home" "$attachment")" "$(_attachment_detach_journal_path "$home" "$attachment")" \
      "$home/state/attachment-journals/reconcile-$attachment.json" "$(_attachment_progress_path "$home" "$attachment")"; do
    if [ -e "$candidate" ] || [ -L "$candidate" ]; then
      attach_orphan_owner_refuse "$owner" "$(attach_diagnostic_escape "$candidate") is in flight for this attachment; resolve it with trellis recover first"; return $?
    fi
  done
  shared="$(printf '%s\n' "$record" | jq -r '.exclude.managed_by_attachment == true or .git_hooks.enabled == true')" || return "$TRELLIS_EX_STATE"
  if [ "$shared" = true ] && ! attach_orphan_shared_state_exact "$home" "$record" "$identity"; then
    attach_orphan_owner_refuse "$owner" 'it manages the shared exclude block or dispatcher and no other committed owner verifies them; see docs/UPGRADING.md "Ownerless exclude block"'; return $?
  fi
  printf '%s\n' "$record"
}

# Worktree IDs of the owner records whose worktree folder is gone while its
# parent folder is still there: a disk that is not mounted keeps its records.
# Only a cheap first look; attach_retire_orphan_owner makes every check.
attach_missing_owners() {
  local home="$1" checkout="$2" worktree root
  while IFS= read -r -d '' worktree && IFS= read -r -d '' root; do
    [ ! -e "$root" ] && [ ! -L "$root" ] && [ -d "${root%/*}" ] || continue
    ! attach_expected_sha256_valid "$worktree" || printf '%s\n' "$worktree"
  done < <(jq -j 'select((.worktree_id | type) == "string" and (.worktree_root | type) == "string")
    | .worktree_id, "\u0000", .worktree_root, "\u0000"' "$home/state/attachments/$checkout/"*.json 2>/dev/null)
}

# `git worktree remove` on an attached worktree leaves its owner record behind,
# which refuses every later attach of the checkout. Retires each such record as
# `trellis recover --discard-orphan-owner` does: same checks, same archive. A
# record that fails a check stays, and attach_orphan_owner_records refuses it
# as before. The caller holds the checkout lock. Prints the retired IDs.
attach_retire_missing_owners() {
  local home="$1" identity="$2" worktree archived root
  while IFS= read -r worktree; do
    [ -n "$worktree" ] || continue
    archived="$(attach_retire_orphan_owner "$home" "$identity" "$worktree" </dev/null 2>/dev/null)" || continue
    root="$(jq -r '.worktree_root' "${archived#*: }" 2>/dev/null)" || root=""
    attach_err "worktree $(attach_diagnostic_escape "$root") was removed; $archived"
    printf '%s\n' "$worktree"
  done <<< "$(attach_missing_owners "$home" "$(printf '%s\n' "$identity" | jq -r '.checkout_id')")"
}

# The same for `trellis worktree add`, whose check before the add holds no lock.
# The lock is given back before Git runs the hook that takes it again.
attach_retire_missing_owners_unlocked() (
  local home="$1" identity="$2" checkout common
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  common="$(printf '%s\n' "$identity" | jq -r '.git_common_dir')" || return "$TRELLIS_EX_STATE"
  [ -n "$(attach_missing_owners "$home" "$checkout")" ] || return 0
  attach_checkout_lock_wait "$home" "$checkout" "$common" || return "$?"
  _attachment_install_checkout_lock_traps
  attach_retire_missing_owners "$home" "$identity" >/dev/null
)

# Archives the record (mode kept) to backups/stale-owner-records-<YYYYMMDD>/,
# the path attach's orphan-owner-record line names, after clearing only this
# attachment ID from its registry row. The row itself is kept. Both steps are
# rerunnable: clearing an absent ID is a no-op, so no journal is needed.
attach_retire_orphan_owner() (
  local home="$1" identity="$2" worktree="$3" checkout owner record attachment owner_sha day archive archived
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  owner="$(_attachment_ownership_path "$home" "$checkout" "$worktree")"
  record="$(attach_orphan_owner_record "$home" "$owner" "$identity" "$worktree")" || return $?
  attachment="$(printf '%s\n' "$record" | jq -r '.attachment_id')" || return "$TRELLIS_EX_STATE"
  owner_sha="$(attach_sha_file "$owner")" || return $?
  if _attachment_lock_reclaim "$home" "$checkout" "$worktree" "$attachment" &&
     _attachment_lock_acquire "$home" "$checkout" "$worktree" "$attachment"; then :; else
    attach_orphan_owner_refuse "$owner" 'a worktree attachment lock is live or unsafe'; return $?
  fi
  _attachment_install_lock_traps
  record="$(attach_orphan_owner_record "$home" "$owner" "$identity" "$worktree")" || return $?
  [ "$(attach_sha_file "$owner")" = "$owner_sha" ] || { attach_orphan_owner_refuse "$owner" 'owner record changed'; return $?; }
  day="$(date +%Y%m%d)" || return "$TRELLIS_EX_UNAVAILABLE"
  archive="$home/backups/stale-owner-records-$day"
  if ! _attachment_ensure_private_dir "$home/backups" || ! _attachment_ensure_private_dir "$archive"; then
    attach_orphan_owner_refuse "$owner" 'unsafe archive directory'; return $?
  fi
  archived="$archive/${owner##*/}"
  # The same path can be attached and removed twice in one day.
  if [ -e "$archived" ] || [ -L "$archived" ]; then archived="${archived%.json}.$attachment.json"; fi
  if [ -e "$archived" ] || [ -L "$archived" ]; then
    attach_orphan_owner_refuse "$owner" "archive destination already exists at $(attach_diagnostic_escape "$archived")"; return $?
  fi
  attach_detach_restore_registry "$home" "$record" || return $?
  record="$(attach_orphan_owner_record "$home" "$owner" "$identity" "$worktree")" || return $?
  [ "$(attach_sha_file "$owner")" = "$owner_sha" ] || { attach_orphan_owner_refuse "$owner" 'owner record changed before archival'; return $?; }
  release_store_rename_no_clobber "$owner" "$archived" || return $?
  [ ! -L "$archived" ] && [ "$(attach_sha_file "$archived")" = "$owner_sha" ] && [ "$(_attachment_mode "$archived")" = 600 ] || return "$TRELLIS_EX_CONFLICT"
  printf 'archived orphan owner record: %s\n' "$archived"
)

attach_superseded_journal_refuse() {
  attach_err "superseded journal discard refused: $2; journal kept at $(attach_diagnostic_escape "$1")"
  return "$TRELLIS_EX_CONFLICT"
}

# A committed full detach journal is superseded when its worktree was attached
# again before the journal finished: a different attachment owns the worktree
# and its registry row, and the journal's own ID is bound nowhere. Its remaining
# steps would undo the new attachment, so it is archived, never finished.
attach_superseded_journal_check() {
  local home="$1" identity="$2" root="$3" journal="$4" attachment checkout worktree owner current state
  [ -f "$journal" ] && [ ! -L "$journal" ] || { attach_superseded_journal_refuse "$journal" 'no detach journal uses this attachment ID'; return $?; }
  _attachment_detach_journal_valid "$journal" || { attach_superseded_journal_refuse "$journal" 'invalid detach journal'; return $?; }
  attachment="$(jq -r '.attachment_id' "$journal")" || return "$TRELLIS_EX_STATE"
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  worktree="$(printf '%s\n' "$identity" | jq -r '.worktree_id')" || return "$TRELLIS_EX_STATE"
  jq -e --arg c "$checkout" --arg w "$worktree" --arg root "$root" '
    .original_owner.checkout_id == $c and .original_owner.worktree_id == $w and .original_owner.worktree_root == $root
  ' "$journal" >/dev/null || { attach_superseded_journal_refuse "$journal" "journal does not bind to $(attach_diagnostic_escape "$root")"; return $?; }
  [ "$(jq -r '.owner_committed' "$journal")" = true ] ||
    { attach_superseded_journal_refuse "$journal" 'its owner commit has not happened; use normal trellis recover'; return $?; }
  [ "$(jq -r '.next_owner == null' "$journal")" = true ] ||
    { attach_superseded_journal_refuse "$journal" 'a partial-harness journal requires normal recovery'; return $?; }
  owner="$(_attachment_ownership_path "$home" "$checkout" "$worktree")"
  _attachment_owner_json_valid "$owner" || { attach_superseded_journal_refuse "$journal" 'the worktree has no valid owner record'; return $?; }
  jq -e --arg c "$checkout" --arg w "$worktree" --arg root "$root" '
    .checkout_id == $c and .worktree_id == $w and .worktree_root == $root
  ' "$owner" >/dev/null || { attach_superseded_journal_refuse "$journal" "the owner record does not bind to $(attach_diagnostic_escape "$root")"; return $?; }
  current="$(jq -r '.attachment_id' "$owner")" || return "$TRELLIS_EX_STATE"
  [ "$current" != "$attachment" ] || { attach_superseded_journal_refuse "$journal" 'the owner record is still this attachment; use normal trellis recover'; return $?; }
  state="$(local_registry_read_diagnostic_state "$home")" || return "$?"
  printf '%s\n' "$state" | jq -e --arg c "$checkout" --arg w "$worktree" --arg current "$current" '
    [.projects[].checkouts[$c].worktrees[$w].attachment_id? // empty] == [$current]
  ' >/dev/null || { attach_superseded_journal_refuse "$journal" "the registry does not bind this worktree to its owner $current"; return $?; }
  printf '%s\n' "$state" | jq -e --arg a "$attachment" '[.. | objects | .attachment_id? // empty | select(. == $a)] | length == 0' >/dev/null ||
    { attach_superseded_journal_refuse "$journal" "the registry still binds attachment $attachment"; return $?; }
  if [ -e "$(_attachment_progress_path "$home" "$attachment")" ] || [ -L "$(_attachment_progress_path "$home" "$attachment")" ]; then
    attach_superseded_journal_refuse "$journal" 'a progress log exists; use normal trellis recover'; return $?
  fi
}

attach_discard_superseded_journal() (
  local home="$1" identity="$2" root="$3" attachment="$4" journal journal_sha checkout worktree day archive archived
  journal="$(_attachment_detach_journal_path "$home" "$attachment")"
  attach_superseded_journal_check "$home" "$identity" "$root" "$journal" || return $?
  journal_sha="$(attach_sha_file "$journal")" || return $?
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  worktree="$(printf '%s\n' "$identity" | jq -r '.worktree_id')" || return "$TRELLIS_EX_STATE"
  if _attachment_lock_reclaim "$home" "$checkout" "$worktree" "$attachment" &&
     _attachment_lock_acquire "$home" "$checkout" "$worktree" "$attachment"; then :; else
    attach_superseded_journal_refuse "$journal" 'a worktree attachment lock is live or unsafe'; return $?
  fi
  _attachment_install_lock_traps
  attach_superseded_journal_check "$home" "$identity" "$root" "$journal" || return $?
  [ "$(attach_sha_file "$journal")" = "$journal_sha" ] || { attach_superseded_journal_refuse "$journal" 'journal changed'; return $?; }
  day="$(date -u +%Y-%m-%d)" || return "$TRELLIS_EX_UNAVAILABLE"
  archive="$home/backups/discarded-journals-$day"
  if ! _attachment_ensure_private_dir "$home/backups" || ! _attachment_ensure_private_dir "$archive"; then
    attach_superseded_journal_refuse "$journal" 'unsafe archive directory'; return $?
  fi
  archived="$archive/${journal##*/}"
  [ ! -e "$archived" ] && [ ! -L "$archived" ] ||
    { attach_superseded_journal_refuse "$journal" "archive destination already exists at $(attach_diagnostic_escape "$archived")"; return $?; }
  release_store_rename_no_clobber "$journal" "$archived" || return $?
  [ "$(attach_sha_file "$archived")" = "$journal_sha" ] && [ "$(_attachment_mode "$archived")" = 600 ] || return "$TRELLIS_EX_CONFLICT"
  printf 'archived superseded journal: %s\n' "$archived"
)

attach_cmd_recover() (
  local discard_orphan="" discard_superseded="" discard_orphan_owner=""
  local home_opt="" root_opt="" home root identity locked_identity locked_root_dev_ino locked_common_dev_ino checkout common journal journal_record status exclude rc registry_rc owner project_id owner_harnesses=null
  local expected_binding="" expected_fleet="" expected_project_id="" expected_root="" expected_checkout_id="" expected_worktree_id="" expected_attachment_id="" expected_release="" expected_harnesses_json=""
  local expected_journal_sha256="" expected_journal_sha_seen=0
  local expected_binding_requested=0 expected_fleet_seen=0 expected_project_seen=0 expected_root_seen=0 expected_checkout_seen=0 expected_worktree_seen=0 expected_attachment_seen=0 expected_release_seen=0 expected_harnesses_seen=0
  local journal_dir="" candidate canonical attachment matches=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --discard-orphan-journal)
        [ "$#" -ge 2 ] && [ -z "$discard_orphan" ] || { attach_usage_error '--discard-orphan-journal requires one UUID'; return $?; }
        local_registry_require_attachment_id "$2" || return $?
        [ -n "$2" ] || { attach_usage_error '--discard-orphan-journal requires UUID'; return $?; }
        discard_orphan="$2"; shift 2 ;;
      --discard-superseded-journal)
        [ "$#" -ge 2 ] && [ -z "$discard_superseded" ] || { attach_usage_error '--discard-superseded-journal requires one UUID'; return $?; }
        local_registry_require_attachment_id "$2" || return $?
        [ -n "$2" ] || { attach_usage_error '--discard-superseded-journal requires UUID'; return $?; }
        discard_superseded="$2"; shift 2 ;;
      --discard-orphan-owner)
        [ "$#" -ge 2 ] && [ -z "$discard_orphan_owner" ] || { attach_usage_error '--discard-orphan-owner requires one WORKTREE_ID'; return $?; }
        attach_expected_sha256_valid "$2" || { attach_usage_error '--discard-orphan-owner requires a 64-character lowercase hex WORKTREE_ID'; return $?; }
        discard_orphan_owner="$2"; shift 2 ;;
      --home) [ "$#" -ge 2 ] || { attach_usage_error '--home requires PATH'; return $?; }; home_opt="$2"; shift 2 ;;
      --expected-fleet) [ "$#" -ge 2 ] || { attach_usage_error '--expected-fleet requires NAME'; return $?; }; expected_fleet="$2"; expected_fleet_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-project-id) [ "$#" -ge 2 ] || { attach_usage_error '--expected-project-id requires ID'; return $?; }; expected_project_id="$2"; expected_project_seen=1; shift 2 ;;
      --expected-root) [ "$#" -ge 2 ] || { attach_usage_error '--expected-root requires PATH'; return $?; }; expected_root="$2"; expected_root_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-checkout-id) [ "$#" -ge 2 ] || { attach_usage_error '--expected-checkout-id requires ID'; return $?; }; expected_checkout_id="$2"; expected_checkout_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-worktree-id) [ "$#" -ge 2 ] || { attach_usage_error '--expected-worktree-id requires ID'; return $?; }; expected_worktree_id="$2"; expected_worktree_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-attachment-id) [ "$#" -ge 2 ] || { attach_usage_error '--expected-attachment-id requires ID'; return $?; }; expected_attachment_id="$2"; expected_attachment_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-release) [ "$#" -ge 2 ] || { attach_usage_error '--expected-release requires VERSION'; return $?; }; expected_release="$2"; expected_release_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-harnesses-json) [ "$#" -ge 2 ] || { attach_usage_error '--expected-harnesses-json requires JSON'; return $?; }; expected_harnesses_json="$2"; expected_harnesses_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-journal-sha256) [ "$#" -ge 2 ] || { attach_usage_error '--expected-journal-sha256 requires SHA256'; return $?; }; expected_journal_sha256="$2"; expected_journal_sha_seen=1; shift 2 ;;
      --)
        shift
        [ "$#" -eq 1 ] || { attach_usage_error 'recover requires exactly one PATH after --'; return $?; }
        [ -z "$root_opt" ] || { attach_usage_error 'recover accepts one PATH'; return $?; }
        root_opt="$1"
        shift
        ;;
      -h|--help) attach_usage; return 0 ;;
      -*) attach_usage_error "unknown recover option: $1"; return $? ;;
      *) [ -z "$root_opt" ] || { attach_usage_error 'recover accepts one PATH'; return $?; }; root_opt="$1"; shift ;;
    esac
  done
  [ "$#" -eq 0 ] || { attach_usage_error "unexpected argument: $1"; return $?; }
  [ -n "$root_opt" ] || { attach_usage_error 'recover requires PATH'; return $?; }
  ATTACHMENT_ACTION=recover
  if [ -n "$discard_orphan" ] && [ -n "$discard_superseded" ]; then
    attach_usage_error '--discard-orphan-journal and --discard-superseded-journal are exclusive'
    return "$TRELLIS_EX_USAGE"
  fi
  if [ -n "$discard_orphan_owner" ] && { [ -n "$discard_orphan" ] || [ -n "$discard_superseded" ] ||
      [ "$expected_binding_requested" -eq 1 ] || [ "$expected_project_seen" -eq 1 ] || [ "$expected_journal_sha_seen" -eq 1 ]; }; then
    attach_usage_error '--discard-orphan-owner cannot be mixed with other discard modes or delegated --expected-* bindings'
    return "$TRELLIS_EX_USAGE"
  fi
  if [ -n "$discard_superseded" ] && { [ "$expected_binding_requested" -eq 1 ] || [ "$expected_project_seen" -eq 1 ] || [ "$expected_journal_sha_seen" -eq 1 ]; }; then
    attach_usage_error '--discard-superseded-journal cannot be mixed with delegated --expected-* bindings'
    return "$TRELLIS_EX_USAGE"
  fi
  if [ -n "$discard_orphan" ] && { [ "$expected_binding_requested" -eq 1 ] || [ "$expected_project_seen" -eq 1 ] || [ "$expected_journal_sha_seen" -eq 1 ]; }; then
    attach_usage_error '--discard-orphan-journal cannot be mixed with delegated --expected-* bindings'
    return "$TRELLIS_EX_USAGE"
  fi
  if [ "$expected_journal_sha_seen" -eq 1 ]; then
    attach_expected_sha256_valid "$expected_journal_sha256" || {
      attach_usage_error 'expected journal SHA-256 must be 64 lowercase hexadecimal characters'
      return "$TRELLIS_EX_USAGE"
    }
  fi
  if [ "$expected_binding_requested" -eq 1 ]; then
    if [ "$expected_fleet_seen" -ne 1 ] || [ "$expected_project_seen" -ne 1 ] ||
       [ "$expected_root_seen" -ne 1 ] || [ "$expected_checkout_seen" -ne 1 ] ||
       [ "$expected_worktree_seen" -ne 1 ] || [ "$expected_attachment_seen" -ne 1 ] ||
       [ "$expected_release_seen" -ne 1 ] || [ "$expected_harnesses_seen" -ne 1 ]; then
      attach_usage_error 'expected repair binding requires fleet, project, root, checkout, worktree, attachment, release, and harnesses'
      return "$TRELLIS_EX_USAGE"
    fi
    expected_binding="$(attach_expected_binding_build "$expected_fleet" "$expected_project_id" "$expected_root" \
      "$expected_checkout_id" "$expected_worktree_id" "$expected_attachment_id" \
      "$expected_release" "$expected_harnesses_json")" || return "$?"
  fi
  home="$(trellis_home_resolve "$home_opt")" || return "$?"
  trellis_home_prepare_home "$home" || return "$?"
  root="$(attach_canonical_root "$root_opt")" || return "$?"
  identity="$(local_registry_identity_for_root "$root")" || return "$?"
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  common="$(printf '%s\n' "$identity" | jq -r '.git_common_dir')" || return "$TRELLIS_EX_STATE"
  locked_identity="$identity"
  locked_root_dev_ino="$(attach_relink_directory_identity "$root")" || return "$?"
  locked_common_dev_ino="$(attach_relink_directory_identity "$common")" || return "$?"
  attach_checkout_lock_wait "$home" "$checkout" "$common" || return "$?"
  _attachment_install_checkout_lock_traps
  if [ -n "${ATTACHMENT_TEST_HOLD_CHECKOUT_LOCK:-}" ]; then sleep "$ATTACHMENT_TEST_HOLD_CHECKOUT_LOCK"; fi
  identity="$(attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino")" || return "$?"
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  common="$(printf '%s\n' "$identity" | jq -r '.git_common_dir')" || return "$TRELLIS_EX_STATE"
  attach_expected_binding_verify "$home" "$root" "$identity" "$expected_binding" || return "$?"
  if [ -n "$discard_superseded" ]; then
    attach_discard_superseded_journal "$home" "$identity" "$root" "$discard_superseded" || return $?
    attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino" >/dev/null
    return $?
  fi
  if [ -n "$discard_orphan_owner" ]; then
    attach_retire_orphan_owner "$home" "$identity" "$discard_orphan_owner" || return $?
    attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino" >/dev/null
    return $?
  fi
  if [ -n "$discard_orphan" ]; then
    attach_discard_orphan_journal "$home" "$identity" "$discard_orphan" || return $?
    attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino" >/dev/null
    return $?
  fi
  journal_dir="$home/state/attachment-journals"
  if owner="$(attach_existing_owner "$home" "$identity")"; then
    journal="$journal_dir/reconcile-$(jq -r '.attachment_id' "$owner").json"
    if [ -e "$journal" ] || [ -L "$journal" ]; then
      attach_expected_journal_state_matches "$journal" "$expected_journal_sha256" || return "$?"
      owner_harnesses="$(attach_reconcile_bound_harnesses "$home" "$owner" "$identity")" || return "$?"
      attach_expected_binding_owner_matches "$owner" "$expected_binding" "$owner_harnesses" || return "$?"
      attach_reconcile_owner_registry "$home" "$owner" "$identity" || return "$?"
      attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino" >/dev/null
      return "$?"
    fi
  fi
  [ -d "$journal_dir" ] && [ ! -L "$journal_dir" ] || {
    attach_err "attachment journal directory is unavailable or unsafe: $journal_dir"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  for candidate in "$journal_dir"/*.json; do
    [ -e "$candidate" ] || [ -L "$candidate" ] || continue
    [ -f "$candidate" ] && [ ! -L "$candidate" ] || {
      attach_err "attachment journal entry is unsafe: $candidate"
      return "$TRELLIS_EX_STATE"
    }
    status="$(jq -r '.status // empty' "$candidate" 2>/dev/null)" || {
      attach_err "attachment journal is invalid: $candidate"
      return "$TRELLIS_EX_STATE"
    }
    # Foreign journals are data for another checkout, not inputs to this
    # recovery. Do not require their vanished roots or unrelated schema to be
    # valid. Conflicting detach bindings and unsafe entries still fail closed.
    if jq -e --arg checkout "$checkout" '
      (.checkout_id | type == "string" and test("^[a-f0-9]{64}$") and . != $checkout)
      and (if .status == "detaching" then .original_owner.checkout_id == .checkout_id else true end)
    ' "$candidate" >/dev/null 2>&1; then
      continue
    fi
    attachment="$(jq -r '.attachment_id // empty' "$candidate" 2>/dev/null)" || {
      attach_err "attachment journal has no valid attachment ID: $candidate"
      return "$TRELLIS_EX_STATE"
    }
    case "$status" in
      prepared)
        _attachment_journal_json_valid "$candidate" || {
          attach_err "attachment journal is invalid: $candidate"
          return "$TRELLIS_EX_STATE"
        }
        canonical="$(_attachment_journal_path "$home" "$attachment")"
        if ! jq -e --arg checkout "$checkout" --arg worktree "$(printf '%s\n' "$identity" | jq -r '.worktree_id')" --arg root "$root" '
          .checkout_id == $checkout and .worktree_id == $worktree and .worktree_root == $root
        ' "$candidate" >/dev/null 2>&1; then
          continue
        fi
        ;;
      detaching)
        _attachment_detach_journal_valid "$candidate" || {
          rc=$?
          attach_detach_journal_render_conflict "$rc" "$candidate" && return "$TRELLIS_EX_CONFLICT"
          attach_err "attachment journal is invalid: $candidate"
          return "$TRELLIS_EX_STATE"
        }
        canonical="$(_attachment_detach_journal_path "$home" "$attachment")"
        if ! jq -e --arg checkout "$checkout" --arg worktree "$(printf '%s\n' "$identity" | jq -r '.worktree_id')" --arg root "$root" '
          .original_owner.checkout_id == $checkout and .original_owner.worktree_id == $worktree
          and .original_owner.worktree_root == $root
        ' "$candidate" >/dev/null 2>&1; then
          continue
        fi
        ;;
      *) continue ;;
    esac
    if [ "$candidate" != "$canonical" ]; then
      attach_err "attachment journal is not at its canonical path: $candidate"
      return "$TRELLIS_EX_CONFLICT"
    fi
    if [ -n "$matches" ]; then
      matches="$matches
$candidate"
    else
      matches="$candidate"
    fi
  done
  journal="$matches"
  [ -n "$journal" ] || { attach_err "no matching attachment journal for $root"; return "$TRELLIS_EX_UNAVAILABLE"; }
  [ "$(printf '%s\n' "$journal" | wc -l | tr -d ' ')" -eq 1 ] || { attach_err "multiple matching attachment journals for $root"; return "$TRELLIS_EX_STATE"; }
  status="$(jq -r '.status' "$journal")" || return "$TRELLIS_EX_STATE"
  if [ "$status" = prepared ] && owner="$(attach_existing_owner "$home" "$identity")"; then
    owner_harnesses="$(attach_reconcile_bound_harnesses "$home" "$owner" "$identity")" || return "$?"
  fi
  attach_expected_binding_journal_matches "$journal" "$expected_binding" "$owner_harnesses" || return "$?"
  attach_expected_binding_verify "$home" "$root" "$identity" "$expected_binding" || return "$?"
  if [ "$status" = detaching ]; then
    identity="$(attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino")" || return "$?"
    attach_expected_journal_state_matches "$journal" "$expected_journal_sha256" || return "$?"
    attach_detach_partial_journal_preflight "$home" "$journal" || return "$?"
    attachment_detach_recover "$home" "$journal" || return "$?"
    attach_detach_finish_journal "$home" "$journal"
    return "$?"
  fi
  [ "$status" = prepared ] || return "$TRELLIS_EX_STATE"
  exclude="$(jq -c '.exclude' "$journal")" || return "$TRELLIS_EX_STATE"
  journal_record="$(jq -c . "$journal")" || return "$TRELLIS_EX_STATE"
  owner="$(_attachment_ownership_path "$home" "$(printf '%s\n' "$identity" | jq -r '.checkout_id')" "$(printf '%s\n' "$identity" | jq -r '.worktree_id')")"
  if [ -f "$owner" ] && [ ! -L "$owner" ]; then
    attach_expected_binding_owner_matches "$owner" "$expected_binding" "$owner_harnesses" || return "$?"
    attach_verify_owner_artifacts "$home" "$owner" || return "$?"
    attach_exclude_verify_state "$exclude" || return "$?"
    project_id="$(local_registry_manifest_project_id "$root/.trellis.json")" || return "$?"
    attach_expected_binding_matches_selection "$expected_binding" "$(jq -r '.fleet' "$owner")" "$project_id" "$root" \
      "$identity" "$(jq -r '.attachment_id' "$owner")" "$(jq -r '.release' "$owner")" "$owner_harnesses" || return "$?"
    attach_expected_binding_verify "$home" "$root" "$identity" "$expected_binding" || return "$?"
    attach_expected_binding_journal_matches "$journal" "$expected_binding" "$owner_harnesses" || return "$?"
    attach_expected_binding_owner_matches "$owner" "$expected_binding" "$owner_harnesses" || return "$?"
    attach_expected_journal_state_matches "$journal" "$expected_journal_sha256" || return "$?"
    attach_hooks_install recover "$home" "$owner" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino" || return "$?"
    attach_reconcile_owner_registry "$home" "$owner" "$identity" || return "$?"
    attach_expected_journal_state_matches "$journal" "$expected_journal_sha256" || return "$?"
    attachment_recover "$home" "$journal" || return "$?"
    attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino" >/dev/null
    return "$?"
  fi
  identity="$(attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino")" || return "$?"
  attach_expected_journal_state_matches "$journal" "$expected_journal_sha256" || return "$?"
  attachment_recover "$home" "$journal"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    if [ "$(printf '%s\n' "$exclude" | jq -r '.managed_by_attachment')" = true ]; then
      attach_exclude_recover "$exclude" || rc=$?
    fi
    registry_rc=0
    attach_detach_restore_registry "$home" "$journal_record" || registry_rc=$?
  fi
  [ "$rc" -eq 0 ] || return "$rc"
  attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino" >/dev/null || return "$?"
  return "$registry_rc"
)
attach_cmd_relink() (
  local home_opt="" fleet_opt="" root_opt="" home root identity locked_identity locked_root_dev_ino locked_common_dev_ino checkout common owner release payload expected anchor_plan root_identity trellis_identity expected_old exclude verify_rc project_id owner_harnesses
  local expected_binding="" expected_fleet="" expected_project_id="" expected_root="" expected_checkout_id="" expected_worktree_id="" expected_attachment_id="" expected_release="" expected_harnesses_json=""
  local expected_owner_sha256="" expected_owner_parent_dev_ino=""
  local expected_owner_sha_seen=0 expected_owner_parent_seen=0 restore_absent=0
  local expected_binding_requested=0 expected_fleet_seen=0 expected_project_seen=0 expected_root_seen=0 expected_checkout_seen=0 expected_worktree_seen=0 expected_attachment_seen=0 expected_release_seen=0 expected_harnesses_seen=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --home) [ "$#" -ge 2 ] || { attach_usage_error '--home requires PATH'; return $?; }; home_opt="$2"; shift 2 ;;
      --fleet) [ "$#" -ge 2 ] || { attach_usage_error '--fleet requires NAME'; return $?; }; fleet_opt="$2"; shift 2 ;;
      --restore-absent) restore_absent=1; shift ;;
      --expected-fleet) [ "$#" -ge 2 ] || { attach_usage_error '--expected-fleet requires NAME'; return $?; }; expected_fleet="$2"; expected_fleet_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-project-id) [ "$#" -ge 2 ] || { attach_usage_error '--expected-project-id requires ID'; return $?; }; expected_project_id="$2"; expected_project_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-root) [ "$#" -ge 2 ] || { attach_usage_error '--expected-root requires PATH'; return $?; }; expected_root="$2"; expected_root_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-checkout-id) [ "$#" -ge 2 ] || { attach_usage_error '--expected-checkout-id requires ID'; return $?; }; expected_checkout_id="$2"; expected_checkout_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-worktree-id) [ "$#" -ge 2 ] || { attach_usage_error '--expected-worktree-id requires ID'; return $?; }; expected_worktree_id="$2"; expected_worktree_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-attachment-id) [ "$#" -ge 2 ] || { attach_usage_error '--expected-attachment-id requires ID'; return $?; }; expected_attachment_id="$2"; expected_attachment_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-release) [ "$#" -ge 2 ] || { attach_usage_error '--expected-release requires VERSION'; return $?; }; expected_release="$2"; expected_release_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-harnesses-json) [ "$#" -ge 2 ] || { attach_usage_error '--expected-harnesses-json requires JSON'; return $?; }; expected_harnesses_json="$2"; expected_harnesses_seen=1; expected_binding_requested=1; shift 2 ;;
      --expected-owner-sha256) [ "$#" -ge 2 ] || { attach_usage_error '--expected-owner-sha256 requires SHA256'; return $?; }; expected_owner_sha256="$2"; expected_owner_sha_seen=1; shift 2 ;;
      --expected-owner-parent-dev-ino) [ "$#" -ge 2 ] || { attach_usage_error '--expected-owner-parent-dev-ino requires DEV:INO'; return $?; }; expected_owner_parent_dev_ino="$2"; expected_owner_parent_seen=1; shift 2 ;;
      --)
        shift
        [ "$#" -eq 1 ] || { attach_usage_error 'relink requires exactly one PATH after --'; return $?; }
        [ -z "$root_opt" ] || { attach_usage_error 'relink accepts one PATH'; return $?; }
        root_opt="$1"
        shift
        ;;
      -h|--help) attach_usage; return 0 ;;
      -*) attach_usage_error "unknown relink option: $1"; return $? ;;
      *) [ -z "$root_opt" ] || { attach_usage_error 'relink accepts one PATH'; return $?; }; root_opt="$1"; shift ;;
    esac
  done
  [ -n "$root_opt" ] || { attach_usage_error 'relink requires PATH'; return $?; }
  if [ "$expected_owner_sha_seen" -ne "$expected_owner_parent_seen" ]; then
    attach_usage_error 'expected owner repair state requires both owner SHA-256 and ownership parent DEV:INO'
    return "$TRELLIS_EX_USAGE"
  fi
  if [ "$expected_owner_sha_seen" -eq 1 ]; then
    attach_expected_sha256_valid "$expected_owner_sha256" || {
      attach_usage_error 'expected owner SHA-256 must be 64 lowercase hexadecimal characters'
      return "$TRELLIS_EX_USAGE"
    }
    attach_expected_directory_identity_valid "$expected_owner_parent_dev_ino" || {
      attach_usage_error 'expected ownership parent DEV:INO is invalid'
      return "$TRELLIS_EX_USAGE"
    }
  fi
  home="$(trellis_home_resolve "$home_opt")" || return "$?"
  root="$(attach_canonical_root "$root_opt")" || return "$?"
  if [ "$expected_binding_requested" -eq 1 ]; then
    if [ "$expected_fleet_seen" -ne 1 ] || [ "$expected_project_seen" -ne 1 ] ||
       [ "$expected_root_seen" -ne 1 ] || [ "$expected_checkout_seen" -ne 1 ] ||
       [ "$expected_worktree_seen" -ne 1 ] || [ "$expected_attachment_seen" -ne 1 ] ||
       [ "$expected_release_seen" -ne 1 ] || [ "$expected_harnesses_seen" -ne 1 ]; then
      attach_usage_error 'expected repair binding requires fleet, project, root, checkout, worktree, attachment, release, and harnesses'
      return "$TRELLIS_EX_USAGE"
    fi
    expected_binding="$(attach_expected_binding_build "$expected_fleet" "$expected_project_id" "$expected_root" \
      "$expected_checkout_id" "$expected_worktree_id" "$expected_attachment_id" \
      "$expected_release" "$expected_harnesses_json")" || return "$?"
  fi
  identity="$(local_registry_identity_for_root "$root")" || return "$?"
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  common="$(printf '%s\n' "$identity" | jq -r '.git_common_dir')" || return "$TRELLIS_EX_STATE"
  locked_identity="$identity"
  locked_root_dev_ino="$(attach_relink_directory_identity "$root")" || return "$?"
  locked_common_dev_ino="$(attach_relink_directory_identity "$common")" || return "$?"
  attachment_checkout_lock_reclaim "$home" "$checkout" "$common" || return "$?"
  attachment_checkout_lock_acquire "$home" "$checkout" "$common" || return "$?"
  _attachment_install_checkout_lock_traps
  if [ -n "${ATTACHMENT_TEST_HOLD_CHECKOUT_LOCK:-}" ]; then sleep "$ATTACHMENT_TEST_HOLD_CHECKOUT_LOCK"; fi
  identity="$(attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino")" || return "$?"
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return "$TRELLIS_EX_STATE"
  common="$(printf '%s\n' "$identity" | jq -r '.git_common_dir')" || return "$TRELLIS_EX_STATE"
  attach_expected_binding_verify "$home" "$root" "$identity" "$expected_binding" || return "$?"
  owner="$(attach_existing_owner "$home" "$identity")" || return "$?"
  attach_expected_owner_state_matches "$owner" "$expected_owner_sha256" "$expected_owner_parent_dev_ino" || return "$?"
  attach_expected_binding_owner_matches "$owner" "$expected_binding" || return "$?"
  release="$(jq -r '.release' "$owner")" || return "$TRELLIS_EX_STATE"
  project_id="$(local_registry_manifest_project_id "$root/.trellis.json")" || return "$?"
  owner_harnesses="$(attach_harnesses_from_owner "$owner")" || return "$TRELLIS_EX_STATE"
  attach_expected_binding_matches_selection "$expected_binding" "$(jq -r '.fleet' "$owner")" "$project_id" "$root" \
    "$identity" "$(jq -r '.attachment_id' "$owner")" "$release" "$owner_harnesses" || return "$?"
  attach_locate_release "$home" "$release" || return "$?"
  payload="$_ATTACH_LOCATED_RELEASE"
  expected="$(CDPATH='' cd "$payload/payload" && pwd -P)" || return "$TRELLIS_EX_STATE"
  if [ "$restore_absent" -eq 1 ]; then
    attach_relink_restore_absent "$root" "$owner" || return "$?"
  fi
  anchor_plan="$(attach_relink_runtime_anchor_plan "$root" "$expected")" || return "$?"
  root_identity="$(printf '%s\n' "$anchor_plan" | jq -r '.root_identity')" || return "$TRELLIS_EX_STATE"
  trellis_identity="$(printf '%s\n' "$anchor_plan" | jq -r '.trellis_identity')" || return "$TRELLIS_EX_STATE"
  expected_old="$(printf '%s\n' "$anchor_plan" | jq -r '.expected_old')" || return "$TRELLIS_EX_STATE"
  attach_verify_owner_artifacts_except_absent_anchor "$home" "$owner" "$root" || {
    verify_rc=$?
    [ "$verify_rc" -ne "$TRELLIS_EX_CONFLICT" ] || attach_err "owned attachment artifacts are modified"
    return "$verify_rc"
  }
  [ -z "$fleet_opt" ] || [ "$fleet_opt" = "$(jq -r '.fleet' "$owner")" ] || { attach_err 'requested fleet differs from recorded attachment'; return "$TRELLIS_EX_STATE"; }
  exclude="$(jq -c '.exclude' "$owner")" || return "$TRELLIS_EX_STATE"
  attach_exclude_verify_state "$exclude" || return "$?"
  project_id="$(local_registry_manifest_project_id "$root/.trellis.json")" || return "$?"
  attach_expected_binding_verify "$home" "$root" "$identity" "$expected_binding" || return "$?"
  attach_expected_binding_owner_matches "$owner" "$expected_binding" || return "$?"
  attach_expected_binding_matches_selection "$expected_binding" "$(jq -r '.fleet' "$owner")" "$project_id" "$root" \
    "$identity" "$(jq -r '.attachment_id' "$owner")" "$release" "$owner_harnesses" || return "$?"
  attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino" >/dev/null || return "$?"
  attach_expected_owner_state_matches "$owner" "$expected_owner_sha256" "$expected_owner_parent_dev_ino" || return "$?"
  TRELLIS_HOME="$home" release_store_adopt_runtime_anchor_pinned \
    "$release" "$root" "$root_identity" "$trellis_identity" "$expected_old" >/dev/null || return "$?"
  attach_expected_owner_state_matches "$owner" "$expected_owner_sha256" "$expected_owner_parent_dev_ino" || return "$?"
  attach_hooks_install relink "$home" "$owner" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino" \
    "$expected_owner_sha256" "$expected_owner_parent_dev_ino" || return "$?"
  attachment_verify "$home" "$owner" || return "$?"
  attach_locked_checkout_namespace_matches "$root" "$locked_identity" "$locked_root_dev_ino" "$locked_common_dev_ino" >/dev/null || return "$?"
  printf 'relinked: %s\n' "$root"
)
attach_user_internal() {
  local status
  "$@"
  status=$?
  _attachment_map_public_status "$status"
}

attach_user_destination_preflight() {
  local plan="$1" old_owner="${2:-null}" allow_restore_absent="${3:-false}"
  local artifact destination kind before_hash before_mode actual old_artifact
  while IFS= read -r artifact; do
    destination="$(printf '%s\n' "$artifact" | jq -r '.destination')" || return "$TRELLIS_EX_STATE"
    kind="$(printf '%s\n' "$artifact" | jq -r '.kind')" || return "$TRELLIS_EX_STATE"
    if [ "$kind" = parent ]; then
      if [ -L "$destination" ]; then
        attach_err "HOME destination parent symlink escapes the canonical HOME safety boundary: $destination"
        return "$TRELLIS_EX_STATE"
      fi
      if [ -e "$destination" ]; then
        [ -d "$destination" ] || {
          attach_err "user attachment parent conflicts: $destination"
          return "$TRELLIS_EX_CONFLICT"
        }
        if [ "$old_owner" != null ]; then
          old_artifact="$(printf '%s\n' "$old_owner" | jq -c --arg destination "$destination" \
            '[.artifacts[] | select(.kind == "parent" and .destination == $destination)][0] // null')" ||
            return "$TRELLIS_EX_STATE"
          [ "$old_artifact" != null ] || {
            attach_err "unowned user parent conflicts: $destination"
            return "$TRELLIS_EX_CONFLICT"
          }
        fi
      fi
      continue
    fi
    if [ "$old_owner" != null ]; then
      old_artifact="$(printf '%s\n' "$old_owner" | jq -c --arg destination "$destination" '
        . as $owner
        | [.artifacts[]
            | select(.destination == $destination)
            | . as $artifact
            | select(([$owner.renders[].destination] | index($artifact.destination)) == null)][0] // null
      ')" || return "$TRELLIS_EX_STATE"
      if [ "$old_artifact" != null ]; then
        _attachment_user_artifact_exact "$(_attachment_user_runtime_home)" "$old_artifact" ||
          return "$TRELLIS_EX_CONFLICT"
        continue
      fi
      if printf '%s\n' "$old_owner" | jq -e --arg destination "$destination" \
        'any(.renders[]; .destination == $destination)' >/dev/null 2>&1; then
        continue
      fi
    fi
    if printf '%s\n' "$artifact" | jq -e 'has("restore")' >/dev/null 2>&1; then
      if [ -e "$destination" ] || [ -L "$destination" ]; then
        { _attachment_user_artifact_exact "$(_attachment_user_runtime_home)" "$artifact" ||
          _attachment_user_restore_exact "$destination" "$artifact"; } || {
            attach_err "adopted user destination changed during planning: $destination"
            return "$TRELLIS_EX_CONFLICT"
          }
      elif [ "$allow_restore_absent" != true ]; then
        attach_err "adopted user destination disappeared during planning: $destination"
        return "$TRELLIS_EX_CONFLICT"
      fi
    elif printf '%s\n' "$artifact" | jq -e 'has("replace")' >/dev/null 2>&1; then
      [ -f "$destination" ] && [ ! -L "$destination" ] || {
        attach_err "explicit-json destination changed during planning: $destination"
        return "$TRELLIS_EX_CONFLICT"
      }
      before_hash="$(printf '%s\n' "$artifact" | jq -r '.replace.before_sha256')" ||
        return "$TRELLIS_EX_STATE"
      before_mode="$(printf '%s\n' "$artifact" | jq -r '.replace.before_mode')" ||
        return "$TRELLIS_EX_STATE"
      actual="$(attach_sha_file "$destination")" || return "$?"
      [ "$actual" = "$before_hash" ] && _attachment_mode_matches "$destination" "$before_mode" || {
        attach_err "explicit-json destination changed during planning: $destination"
        return "$TRELLIS_EX_CONFLICT"
      }
    elif [ -e "$destination" ] || [ -L "$destination" ]; then
      attach_err "unowned user destination conflicts: $destination"
      return "$TRELLIS_EX_CONFLICT"
    fi
  done < <(printf '%s\n' "$plan" | jq -c '.artifacts[]')
}

attach_user_repair_remedy() {
  local home="$1" exit_status="$2" configure_lock_validated="${3:-0}" journal runtime_release
  [ "$exit_status" -eq 5 ] || return 0
  [ -n "${_ATTACHMENT_USER_LOCK_HOLDER:-}" ] || [ "$configure_lock_validated" -eq 1 ] || return 0
  journal="$(_attachment_user_journal_path "$home")"
  [ -f "$journal" ] && [ ! -L "$journal" ] || return 0
  jq -e '.operation == "repair"' "$journal" >/dev/null 2>&1 || return 0
  # The journal's release is the OLD owner's release. Recovery needs the NEW
  # executing runtime, including when old configure delegated into this payload.
  IFS= read -r runtime_release < "$SCRIPT_DIR/../core-rules/VERSION" || return 1
  trellis_home_is_valid_semver "$runtime_release" || return 1
  printf 'trellis: user link repair interrupted; recover with: %q relink --user --home %q --release %q\n' \
    "$home/releases/$runtime_release/payload/scripts/attach-project.sh" "$home" "$runtime_release" >&2
}

attach_user_repair_missing_symlinks() {
  local home="$1" owner="$2" original="$3" plan_file="$4" artifact destination missing='[]' plan journal
  attach_user_internal _attachment_user_verify_owner_artifacts_impl "$home" "$owner" true || return "$?"
  while IFS= read -r artifact; do
    destination="$(printf '%s\n' "$artifact" | jq -r '.destination')" || return "$TRELLIS_EX_STATE"
    if [ ! -e "$destination" ] && [ ! -L "$destination" ]; then
      missing="$(trellis_jq -cn --argjson missing "$missing" --argjson artifact "$artifact" \
        '$missing + [($artifact | del(.restore))]')" || return "$TRELLIS_EX_STATE"
    fi
  done < <(printf '%s\n' "$original" | jq -c '.artifacts[] | select(.kind == "symlink")')
  [ "$missing" != '[]' ] || return 0
  plan="$(printf '%s\n' "$original" | trellis_jq -cS --argjson missing "$missing" \
    '.status = "prepared" | .artifacts = $missing | .renders = []')" || return "$TRELLIS_EX_STATE"
  printf '%s\n' "$plan" > "$plan_file" || return "$TRELLIS_EX_UNAVAILABLE"
  journal="$(_attachment_user_journal_path "$home")"
  attach_user_internal _attachment_user_prepare_relink_impl "$home" "$plan_file" "$original" "$journal" repair ||
    return "$?"
  attachment_user_commit "$home" "$journal"
}

attach_user_detach_records() {
  local owner="$1"
  printf '%s\n' "$owner" | jq -c '
    . as $owner
    | {
        remove:[
          .artifacts[]
          | select(.kind != "parent")
          | . as $artifact
          | select(([$owner.renders[].destination] | index($artifact.destination)) == null)
        ] | reverse,
        external:{
          phase:0,
          renders:.renders,
          render_phase:0,
          render_pending:null
        }
      }
  '
}

attach_user_relink_simulated_base() {
  local owner="$1" render result bases='[]'
  while IFS= read -r render; do
    result="$(attach_user_internal _attachment_user_inverse_render_result "$render")" || return "$?"
    bases="$(trellis_jq -cn --argjson bases "$bases" \
      --arg destination "$(printf '%s\n' "$render" | jq -r '.destination')" \
      --argjson owned_keys "$(printf '%s\n' "$render" | jq -c '.owned_keys')" \
      --arg original_before_base64 "$(printf '%s\n' "$render" | jq -r '.before_base64')" \
      --argjson original_before_exists "$(printf '%s\n' "$render" | jq -r '.before_exists')" \
      --argjson result "$result" \
      '$bases + [({destination:$destination,owned_keys:$owned_keys,original_before_base64:$original_before_base64,original_before_exists:$original_before_exists} + $result)]')" ||
      return "$TRELLIS_EX_STATE"
  done < <(printf '%s\n' "$owner" | jq -c '.renders[]')
  printf '%s\n' "$bases"
}

attach_user_restore_original_owner() (
  local home="$1" detach_journal="$2" original user_home attachment leaves='[]' render_artifacts='[]'
  local render destination before_exists before64 before_mode before_hash tmp after_tmp result after64 after_hash
  local artifact parents artifacts plan plan_file journal owner_override owned_parents rc
  original="$(jq -cS '.original_owner' "$detach_journal")" || return "$TRELLIS_EX_STATE"
  user_home="$(_attachment_user_runtime_home)" || return "$?"
  attachment="$(attach_uuid)" || return "$?"
  leaves="$(printf '%s\n' "$original" | jq -c '
    . as $owner
    | [.artifacts[]
      | select(.kind != "parent")
      | . as $artifact
      | select(([$owner.renders[].destination] | index($artifact.destination)) == null)]
  ')" || return "$TRELLIS_EX_STATE"
  while IFS= read -r render; do
    destination="$(printf '%s\n' "$render" | jq -r '.destination')" || return "$TRELLIS_EX_STATE"
    tmp="$(mktemp "${TMPDIR:-/tmp}/trellis.user-restore.before.XXXXXX")" ||
      return "$TRELLIS_EX_UNAVAILABLE"
    after_tmp="$(mktemp "${TMPDIR:-/tmp}/trellis.user-restore.after.XXXXXX")" || {
      rm -f "$tmp"
      return "$TRELLIS_EX_UNAVAILABLE"
    }
    if [ -e "$destination" ] || [ -L "$destination" ]; then
      [ -f "$destination" ] && [ ! -L "$destination" ] || {
        rm -f "$tmp" "$after_tmp"
        return "$TRELLIS_EX_CONFLICT"
      }
      cp "$destination" "$tmp" || { rm -f "$tmp" "$after_tmp"; return "$TRELLIS_EX_UNAVAILABLE"; }
      before_exists=true
      before64="$(attach_base64_file "$tmp")" || { rc=$?; rm -f "$tmp" "$after_tmp"; return "$rc"; }
      before_hash="$(attach_sha_file "$tmp")" || { rc=$?; rm -f "$tmp" "$after_tmp"; return "$rc"; }
      before_mode="$(attach_mode_json "$destination")" || { rc=$?; rm -f "$tmp" "$after_tmp"; return "$rc"; }
    else
      printf '{}\n' > "$tmp" || { rm -f "$tmp" "$after_tmp"; return "$TRELLIS_EX_UNAVAILABLE"; }
      before_exists=false
      before64=""
      before_hash="$(attach_sha_text '')" || { rc=$?; rm -f "$tmp" "$after_tmp"; return "$rc"; }
      before_mode=null
    fi
    if ! trellis_jq -S --argjson keys "$(printf '%s\n' "$render" | jq -c '.owned_keys')" '
      def exists_at($value; $path):
        reduce $path[] as $key ({value:$value,exists:true};
          if .exists and (.value | type) == "object" and (.value | has($key))
          then .value = .value[$key] else .exists = false end) | .exists;
      . as $base
      | if any($keys[]; . as $owned
            | exists_at($base; $owned.path)
            and (($base | getpath($owned.path)) != $owned.value))
        then error("owned key collision")
        else reduce $keys[] as $owned (. ;
          if exists_at(.; $owned.path) then . else setpath($owned.path;$owned.value) end)
        end
    ' "$tmp" > "$after_tmp" 2>/dev/null; then
      rm -f "$tmp" "$after_tmp"
      attach_err "could not restore original managed JSON keys: $destination"
      return "$TRELLIS_EX_CONFLICT"
    fi
    chmod "$(printf '%s\n' "$render" | jq -r '.after_mode' | sed 's/^0//')" "$after_tmp" || {
      rm -f "$tmp" "$after_tmp"
      return "$TRELLIS_EX_UNAVAILABLE"
    }
    after64="$(attach_base64_file "$after_tmp")" || { rc=$?; rm -f "$tmp" "$after_tmp"; return "$rc"; }
    after_hash="$(attach_sha_file "$after_tmp")" || { rc=$?; rm -f "$tmp" "$after_tmp"; return "$rc"; }
    artifact="$(trellis_jq -cn --arg destination "$destination" --arg content "$after64" --arg sha "$after_hash" \
      --arg mode "$(printf '%s\n' "$render" | jq -r '.after_mode')" --arg before64 "$before64" \
      --arg before_hash "$before_hash" --arg before_mode "$before_mode" --argjson exists "$before_exists" '
        {destination:$destination,kind:"file",content_base64:$content,sha256:$sha,mode:$mode}
        + (if $exists then
             {replace:{before_base64:$before64,before_sha256:$before_hash,before_mode:$before_mode}}
           else {} end)
      ')" || { rm -f "$tmp" "$after_tmp"; return "$TRELLIS_EX_STATE"; }
    render_artifacts="$(trellis_jq -cn --argjson current "$render_artifacts" --argjson artifact "$artifact" \
      '$current + [$artifact]')" || { rm -f "$tmp" "$after_tmp"; return "$TRELLIS_EX_STATE"; }
    rm -f "$tmp" "$after_tmp"
  done < <(printf '%s\n' "$original" | jq -c '.renders[]')
  leaves="$(trellis_jq -cn --argjson leaves "$leaves" --argjson renders "$render_artifacts" \
    '$leaves + $renders')" || return "$TRELLIS_EX_STATE"
  owned_parents="$(printf '%s\n' "$original" | jq -c '[.artifacts[] | select(.kind == "parent") | .destination]')" ||
    return "$TRELLIS_EX_STATE"
  parents="$(attach_user_parent_artifacts "$user_home" "$leaves" "$owned_parents")" || return "$?"
  artifacts="$(trellis_jq -cn --argjson parents "$parents" --argjson leaves "$leaves" '$parents + $leaves')" ||
    return "$TRELLIS_EX_STATE"
  plan="$(trellis_jq -n -S --arg attachment "$attachment" --arg release "$(printf '%s\n' "$original" | jq -r '.release')" \
    --arg home "$user_home" --argjson artifacts "$artifacts" \
    --argjson renders "$(printf '%s\n' "$original" | jq -c '.renders')" '
      {
        schema_version:1,surface:"user",status:"prepared",attachment_id:$attachment,
        release:$release,home_paths:[$home],artifacts:$artifacts,renders:$renders
      }
    ')" || return "$TRELLIS_EX_STATE"
  plan_file="$(mktemp "${TMPDIR:-/tmp}/trellis.user-restore.plan.XXXXXX")" ||
    return "$TRELLIS_EX_UNAVAILABLE"
  printf '%s\n' "$plan" > "$plan_file" || { rm -f "$plan_file"; return "$TRELLIS_EX_UNAVAILABLE"; }
  attach_user_destination_preflight "$plan" null true || {
    rc=$?
    rm -f "$plan_file"
    return "$rc"
  }
  journal="$(_attachment_user_journal_path "$home")"
  attach_user_internal _attachment_user_prepare_impl "$home" "$plan_file" "$journal" || {
    rc=$?
    rm -f "$plan_file"
    return "$rc"
  }
  rm -f "$plan_file"
  owner_override="$(printf '%s\n' "$original" | jq -cS .)" || return "$TRELLIS_EX_STATE"
  attach_user_internal _attachment_user_set_reconcile_state "$journal" restore "$original" "$plan" "$owner_override" || return "$?"
  attachment_user_commit "$home" "$journal"
)

attach_user_recover_pending() {
  local home="$1" attach_journal detach_journal owner original target expected current rc plan_file
  attach_journal="$(_attachment_user_journal_path "$home")"
  detach_journal="$(_attachment_user_detach_journal_path "$home")"
  owner="$(_attachment_user_owner_path "$home")"
  if [ -e "$detach_journal" ] || [ -L "$detach_journal" ]; then
    attach_user_internal _attachment_user_detach_journal_valid "$detach_journal" || return "$?"
    if [ "$(jq -r '.operation' "$detach_journal")" = detach ]; then
      attachment_user_detach_recover "$home" "$detach_journal"
      return $?
    fi
    original="$(jq -cS '.original_owner' "$detach_journal")" || return "$TRELLIS_EX_STATE"
    target="$(jq -cS '.next_owner' "$detach_journal")" || return "$TRELLIS_EX_STATE"
    expected="$(_attachment_user_owner_from_plan "$target")" || return "$TRELLIS_EX_STATE"
    if [ -e "$owner" ] || [ -L "$owner" ]; then
      attach_user_internal _attachment_user_owner_json_valid "$owner" || return "$?"
      current="$(jq -cS . "$owner")" || return "$TRELLIS_EX_STATE"
      if [ "$current" = "$expected" ]; then
        if [ -e "$attach_journal" ] || [ -L "$attach_journal" ]; then
          attachment_user_recover "$home" "$attach_journal" || return "$?"
        fi
        attachment_user_detach_finalize "$home" "$detach_journal"
        return $?
      fi
      [ "$current" = "$original" ] || return "$TRELLIS_EX_CONFLICT"
    fi
    attachment_user_detach_recover "$home" "$detach_journal" || return "$?"
    if [ ! -e "$attach_journal" ] && [ ! -L "$attach_journal" ]; then
      plan_file="$(mktemp "${TMPDIR:-/tmp}/trellis.user-recovery.plan.XXXXXX")" ||
        return "$TRELLIS_EX_UNAVAILABLE"
      printf '%s\n' "$target" > "$plan_file" || {
        rm -f "$plan_file"
        return "$TRELLIS_EX_UNAVAILABLE"
      }
      attach_user_internal _attachment_user_prepare_impl "$home" "$plan_file" "$attach_journal" || {
        rc=$?
        rm -f "$plan_file"
        return "$rc"
      }
      rm -f "$plan_file"
      attach_user_internal _attachment_user_set_reconcile_state "$attach_journal" relink "$original" "$target" null || return "$?"
    fi
    attachment_user_commit "$home" "$attach_journal"
    rc=$?
    if [ "$rc" -eq 0 ]; then
      attachment_user_detach_finalize "$home" "$detach_journal"
      return $?
    fi
    if [ -e "$attach_journal" ] || [ -L "$attach_journal" ]; then
      attachment_user_rollback "$home" "$attach_journal" || return "$?"
    fi
    attach_user_restore_original_owner "$home" "$detach_journal" || return "$?"
    attachment_user_detach_finalize "$home" "$detach_journal" || return "$?"
    return "$rc"
  fi
  if [ -e "$attach_journal" ] || [ -L "$attach_journal" ]; then
    attachment_user_recover "$home" "$attach_journal"
  fi
}

attach_user_configure_lock_valid() {
  local home="$1" link target holder metadata pid recorded_birth current_birth prefix
  [ "${TRELLIS_CONFIGURE_USER_LOCK:-}" = 1 ] || return "$TRELLIS_EX_USAGE"
  link="$(_attachment_user_lock_path "$home")"
  [ -L "$link" ] || return "$TRELLIS_EX_STATE"
  target="$(readlink "$link")" || return "$TRELLIS_EX_STATE"
  case "$target" in */*|.|..) return "$TRELLIS_EX_STATE" ;; esac
  prefix="$(_attachment_user_lock_holder_prefix)"
  case "$target" in "$prefix"*) ;; *) return "$TRELLIS_EX_STATE" ;; esac
  holder="$home/state/locks/$target"
  [ -d "$holder" ] && [ ! -L "$holder" ] || return "$TRELLIS_EX_STATE"
  [ "$(_attachment_mode "$holder")" = 700 ] || return "$TRELLIS_EX_STATE"
  metadata="$holder/owner.json"
  _attachment_json_file "$metadata" || return "$TRELLIS_EX_STATE"
  [ "$(_attachment_mode "$metadata")" = 600 ] || return "$TRELLIS_EX_STATE"
  jq -e '
    type == "object"
    and (keys | sort) == ["attachment_id","pid","process_birth","surface"]
    and .surface == "user"
    and (.attachment_id | type == "string" and length > 0)
    and (.pid | type == "number" and floor == . and . > 0)
    and (.process_birth | type == "string" and length > 0)
  ' "$metadata" >/dev/null 2>&1 || return "$TRELLIS_EX_STATE"
  pid="$(jq -r '.pid' "$metadata")" || return "$TRELLIS_EX_STATE"
  [ "$pid" -eq "$PPID" ] || return "$TRELLIS_EX_STATE"
  kill -0 "$pid" 2>/dev/null || return "$TRELLIS_EX_STATE"
  recorded_birth="$(jq -r '.process_birth' "$metadata")" || return "$TRELLIS_EX_STATE"
  current_birth="$(_attachment_process_birth "$pid")" || return "$TRELLIS_EX_STATE"
  # Only status 1 (these births may name one process) accepts the parent: a birth
  # that could not be compared (2) keeps a lock held, but says nothing for it.
  trellis_birth_differs "$recorded_birth" "$current_birth" && return "$TRELLIS_EX_STATE"
  [ "$?" -eq 1 ] || return "$TRELLIS_EX_STATE"
}

attach_user_parse_common() {
  local verb="$1"
  shift
  ATTACH_USER_HOME_OPT=""
  ATTACH_USER_RELEASE_OPT=""
  ATTACH_USER_FLAG_SEEN=0
  ATTACH_USER_ADOPT_IDENTICAL=0
  ATTACH_USER_CONFIGURE_LOCK_HELD=0
  ATTACH_USER_RECOVER_ONLY=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --user)
        [ "$ATTACH_USER_FLAG_SEEN" -eq 0 ] || {
          attach_usage_error "$verb accepts --user once"
          return $?
        }
        ATTACH_USER_FLAG_SEEN=1
        shift
        ;;
      --adopt-identical)
        [ "$verb" = attach ] || {
          attach_usage_error "$verb --user does not accept --adopt-identical"
          return $?
        }
        [ "$ATTACH_USER_ADOPT_IDENTICAL" -eq 0 ] || {
          attach_usage_error 'attach --user accepts --adopt-identical once'
          return $?
        }
        ATTACH_USER_ADOPT_IDENTICAL=1
        shift
        ;;
      --home)
        [ "$#" -ge 2 ] || { attach_usage_error '--home requires PATH'; return $?; }
        [ -z "$ATTACH_USER_HOME_OPT" ] || {
          attach_usage_error "$verb accepts --home once"
          return $?
        }
        ATTACH_USER_HOME_OPT="$2"
        shift 2
        ;;
      --release)
        [ "$verb" != detach ] || {
          attach_usage_error 'detach --user does not accept --release'
          return $?
        }
        [ "$#" -ge 2 ] || { attach_usage_error '--release requires VERSION'; return $?; }
        [ -z "$ATTACH_USER_RELEASE_OPT" ] || {
          attach_usage_error "$verb accepts --release once"
          return $?
        }
        ATTACH_USER_RELEASE_OPT="$2"
        shift 2
        ;;
      --configure-lock-held)
        [ "$verb" = relink ] && [ "$ATTACH_USER_CONFIGURE_LOCK_HELD" -eq 0 ] ||
          { attach_usage_error "$verb --user does not accept --configure-lock-held"; return $?; }
        ATTACH_USER_CONFIGURE_LOCK_HELD=1
        shift
        ;;
      --recover-only)
        [ "$verb" = relink ] && [ "$ATTACH_USER_RECOVER_ONLY" -eq 0 ] ||
          { attach_usage_error "$verb --user does not accept --recover-only"; return $?; }
        ATTACH_USER_RECOVER_ONLY=1
        shift
        ;;
      -h|--help)
        attach_usage
        return 10
        ;;
      --fleet|--harness|--all-worktrees|--expected-*|--repair|--force-repair)
        attach_usage_error "--user is exclusive with project, fleet, harness, and repair selectors"
        return $?
        ;;
      --)
        shift
        [ "$#" -eq 0 ] || { attach_usage_error "$verb --user does not accept a project PATH"; return $?; }
        ;;
      -*)
        attach_usage_error "unknown $verb --user option: $1"
        return $?
        ;;
      *)
        attach_usage_error "$verb --user does not accept a project PATH: $1"
        return $?
        ;;
    esac
  done
  [ "$ATTACH_USER_FLAG_SEEN" -eq 1 ] || {
    attach_usage_error "$verb user mode requires --user"
    return $?
  }
  if [ "$ATTACH_USER_RECOVER_ONLY" -eq 1 ] && [ "$ATTACH_USER_CONFIGURE_LOCK_HELD" -ne 1 ]; then
    attach_usage_error '--recover-only requires --configure-lock-held'
    return $?
  fi
  if [ "$ATTACH_USER_CONFIGURE_LOCK_HELD" -eq 1 ] &&
     [ "${TRELLIS_CONFIGURE_USER_LOCK:-}" != 1 ]; then
    attach_usage_error '--configure-lock-held is reserved for configure'
    return $?
  fi
}

attach_cmd_user_attach() (
  local home config release release_dir payload user_home surfaces attachment plan plan_file journal owner owner_release rc
  attach_user_parse_common attach "$@"
  rc=$?
  [ "$rc" -eq 0 ] || { [ "$rc" -eq 10 ] && return 0; return "$rc"; }
  home="$(trellis_home_resolve "$ATTACH_USER_HOME_OPT")" || return "$?"
  home="$(trellis_home_canonical_home "$home")" || return "$?"
  config="$(trellis_home_config_path "$home")"
  release="$(trellis_home_resolve_release "$ATTACH_USER_RELEASE_OPT" "$config" "")" || return "$?"
  attach_locate_release "$home" "$release" || return "$?"
  release_dir="$_ATTACH_LOCATED_RELEASE"
  payload="$release_dir/payload"
  user_home="$(_attachment_user_runtime_home)" || return "$?"
  attachment="$(attach_uuid)" || return "$?"
  plan_file="$(mktemp "${TMPDIR:-/tmp}/trellis.user.plan.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  # Trap state lives in this subshell, under names no interrupted helper uses.
  __aua_home="$home" __aua_plan_file="$plan_file"
  attach_user_attach_cleanup() {
    local status="$1"
    trap '' HUP INT TERM; trap - EXIT
    attach_user_repair_remedy "$__aua_home" "$status" || true
    rm -f "${__aua_plan_file:?}"
    _attachment_user_lock_release >/dev/null 2>&1 || true
  }
  trap 'attach_user_attach_cleanup "$?"' EXIT
  trap 'attach_user_attach_cleanup "${TRELLIS_EX_UNAVAILABLE:-5}"; _attachment_signal_exit' HUP INT TERM
  attachment_user_lock_reclaim "$home" || return "$?"
  attachment_user_lock_acquire "$home" "$attachment" || return "$?"
  attach_user_recover_pending "$home" || return "$?"
  owner="$(_attachment_user_owner_path "$home")"
  if [ -e "$owner" ] || [ -L "$owner" ]; then
    attach_user_internal _attachment_user_owner_json_valid "$owner" || return "$?"
    _attachment_user_home_paths_match "$owner" || {
      attach_err "user surface is owned by a different canonical HOME"
      return "$TRELLIS_EX_CONFLICT"
    }
    owner_release="$(jq -r '.release' "$owner")" || return "$TRELLIS_EX_STATE"
    [ "$owner_release" = "$release" ] || {
      attach_err "user surface is attached to release $owner_release; use relink --user"
      return "$TRELLIS_EX_CONFLICT"
    }
    attach_user_internal _attachment_user_validate_sources "$(jq -c . "$owner")" "$payload" || return "$?"
    attachment_user_verify "$home" "$owner"
    rc=$?
    if [ "$rc" -ne 0 ]; then
      attach_err "owned user attachment artifacts are not exact; use relink --user to repair missing symlinks"
      return "$rc"
    fi
    printf 'already attached user surface: %s\n' "$user_home"
    return 0
  fi
  surfaces="$(HOME="$user_home" surface_plan_emit "$payload" user)" || return "$?"
  [ "$(printf '%s\n' "$surfaces" | jq -c '.harnesses')" = '["user"]' ] || return "$TRELLIS_EX_STATE"
  plan="$(attach_user_plan_from_surfaces "$user_home" "$release" "$attachment" "$payload" "$surfaces" \
    '[]' '[]' "$([ "$ATTACH_USER_ADOPT_IDENTICAL" -eq 1 ] && printf true || printf identical-values)")" || return "$?"
  printf '%s\n' "$plan" > "$plan_file" || return "$TRELLIS_EX_UNAVAILABLE"
  attach_user_internal _attachment_user_validate_sources "$plan" "$payload" || return "$?"
  attach_user_destination_preflight "$plan" null || return "$?"
  journal="$(_attachment_user_journal_path "$home")"
  attachment_user_prepare "$home" "$plan_file" "$journal" || return "$?"
  attachment_user_commit "$home" "$journal" || return "$?"
  printf 'attached user surface: %s\n' "$user_home"
)

attach_cmd_user_detach() (
  local home user_home attachment owner owner_release release_dir records remove external journal rc
  attach_user_parse_common detach "$@"
  rc=$?
  [ "$rc" -eq 0 ] || { [ "$rc" -eq 10 ] && return 0; return "$rc"; }
  home="$(trellis_home_resolve "$ATTACH_USER_HOME_OPT")" || return "$?"
  home="$(trellis_home_canonical_home "$home")" || return "$?"
  user_home="$(_attachment_user_runtime_home)" || return "$?"
  attachment="$(attach_uuid)" || return "$?"
  __aud_home="$home"
  attach_user_detach_cleanup() {
    local status="$1"
    trap '' HUP INT TERM; trap - EXIT
    attach_user_repair_remedy "$__aud_home" "$status" || true
    _attachment_user_lock_release >/dev/null 2>&1 || true
  }
  trap 'attach_user_detach_cleanup "$?"' EXIT
  trap 'attach_user_detach_cleanup "${TRELLIS_EX_UNAVAILABLE:-5}"; _attachment_signal_exit' HUP INT TERM
  attachment_user_lock_reclaim "$home" || return "$?"
  attachment_user_lock_acquire "$home" "$attachment" || return "$?"
  attach_user_recover_pending "$home" || return "$?"
  owner="$(_attachment_user_owner_path "$home")"
  if [ ! -e "$owner" ] && [ ! -L "$owner" ]; then
    printf 'already detached user surface: %s\n' "$user_home"
    return 0
  fi
  attach_user_internal _attachment_user_owner_json_valid "$owner" || return "$?"
  _attachment_user_home_paths_match "$owner" || {
    attach_err "user surface is owned by a different canonical HOME"
    return "$TRELLIS_EX_CONFLICT"
  }
  owner_release="$(jq -r '.release' "$owner")" || return "$TRELLIS_EX_STATE"
  attach_locate_release "$home" "$owner_release" || return "$?"
  release_dir="$_ATTACH_LOCATED_RELEASE"
  records="$(attach_user_detach_records "$(jq -c . "$owner")")" || return "$TRELLIS_EX_STATE"
  attach_user_internal _attachment_user_validate_sources "$(jq -c . "$owner")" "$release_dir/payload" || return "$?"
  remove="$(printf '%s\n' "$records" | jq -c '.remove')" || return "$TRELLIS_EX_STATE"
  external="$(printf '%s\n' "$records" | jq -c '.external')" || return "$TRELLIS_EX_STATE"
  journal="$(attachment_user_detach_prepare "$home" "$owner" null "$remove" "$external")" || return "$?"
  attachment_user_detach_commit "$home" "$journal" false || return "$?"
  printf 'detached user surface: %s\n' "$user_home"
)

attach_cmd_user_relink() (
  local home config release release_dir payload user_home attachment surfaces owner original old_release old_dir
  local bases owned_parents plan attach_journal records remove external detach_journal rc restore_rc detach_rc
  local expected_target current_owner
  __aur_plan_file='' __aur_lock_validated=0
  attach_user_parse_common relink "$@"
  rc=$?
  [ "$rc" -eq 0 ] || { [ "$rc" -eq 10 ] && return 0; return "$rc"; }
  home="$(trellis_home_resolve "$ATTACH_USER_HOME_OPT")" || return "$?"
  home="$(trellis_home_canonical_home "$home")" || return "$?"
  user_home="$(_attachment_user_runtime_home)" || return "$?"
  attachment="$(attach_uuid)" || return "$?"
  __aur_home="$home"
  attach_user_relink_cleanup() {
    local status="$1"
    trap '' HUP INT TERM; trap - EXIT
    attach_user_repair_remedy "$__aur_home" "$status" "$__aur_lock_validated" || true
    [ -z "$__aur_plan_file" ] || rm -f "${__aur_plan_file:?}"
    _attachment_user_lock_release >/dev/null 2>&1 || true
  }
  trap 'attach_user_relink_cleanup "$?"' EXIT
  trap 'attach_user_relink_cleanup "${TRELLIS_EX_UNAVAILABLE:-5}"; _attachment_signal_exit' HUP INT TERM
  if [ "$ATTACH_USER_CONFIGURE_LOCK_HELD" -eq 1 ]; then
    attach_user_configure_lock_valid "$home" || return "$?"
    __aur_lock_validated=1
  else
    attachment_user_lock_reclaim "$home" || return "$?"
    attachment_user_lock_acquire "$home" "$attachment" || return "$?"
  fi
  attach_user_recover_pending "$home" || return "$?"
  if [ "$ATTACH_USER_RECOVER_ONLY" -eq 1 ]; then
    return 0
  fi
  config="$(trellis_home_config_path "$home")"
  release="$(trellis_home_resolve_release "$ATTACH_USER_RELEASE_OPT" "$config" "")" || return "$?"
  attach_locate_release "$home" "$release" || return "$?"
  release_dir="$_ATTACH_LOCATED_RELEASE"
  payload="$release_dir/payload"
  __aur_plan_file="$(mktemp "${TMPDIR:-/tmp}/trellis.user-relink.plan.XXXXXX")" ||
    return "$TRELLIS_EX_UNAVAILABLE"
  owner="$(_attachment_user_owner_path "$home")"
  attach_user_internal _attachment_user_owner_json_valid "$owner"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    attach_err 'relink --user requires a committed user attachment'
    return "$rc"
  fi
  _attachment_user_home_paths_match "$owner" || {
    attach_err "user surface is owned by a different canonical HOME"
    return "$TRELLIS_EX_CONFLICT"
  }
  old_release="$(jq -r '.release' "$owner")" || return "$TRELLIS_EX_STATE"
  attach_locate_release "$home" "$old_release" || return "$?"
  old_dir="$_ATTACH_LOCATED_RELEASE"
  original="$(jq -cS . "$owner")" || return "$TRELLIS_EX_STATE"
  attach_user_internal _attachment_user_validate_sources "$original" "$old_dir/payload" || return "$?"
  attach_user_repair_missing_symlinks "$home" "$owner" "$original" "$__aur_plan_file" || return "$?"
  if [ "$old_release" = "$release" ] && [ ! -f "$payload/core-rules/native/artifacts.json" ]; then
    attachment_user_verify "$home" "$owner" || return "$?"
    printf 'relinked user surface: %s\n' "$user_home"
    return 0
  fi
  bases="$(attach_user_relink_simulated_base "$original")" || return "$?"
  owned_parents="$(printf '%s\n' "$original" | jq -c \
    '[.artifacts[] | select(.kind == "parent") | .destination]')" || return "$TRELLIS_EX_STATE"
  surfaces="$(HOME="$user_home" surface_plan_emit "$payload" user)" || return "$?"
  [ "$(printf '%s\n' "$surfaces" | jq -c '.harnesses')" = '["user"]' ] || return "$TRELLIS_EX_STATE"
  plan="$(attach_user_plan_from_surfaces "$user_home" "$release" "$attachment" "$payload" \
    "$surfaces" "$bases" "$owned_parents" false true)" || return "$?"
  if [ "$old_release" = "$release" ] &&
    trellis_jq -en --argjson plan "$plan" --argjson original "$original" '
      ([$plan.renders[] | {destination,owned_keys,after_mode}] | sort_by(.destination)) ==
      ([$original.renders[] | {destination,owned_keys,after_mode}] | sort_by(.destination))
    ' >/dev/null; then
    attachment_user_verify "$home" "$owner" || return "$?"
    printf 'relinked user surface: %s\n' "$user_home"
    return 0
  fi
  plan="$(attach_user_carry_restore "$plan" "$original")" || return "$?"
  printf '%s\n' "$plan" > "$__aur_plan_file" || return "$TRELLIS_EX_UNAVAILABLE"
  attach_user_internal _attachment_user_validate_sources "$plan" "$payload" || return "$?"
  attach_user_destination_preflight "$plan" "$original" || return "$?"
  attach_journal="$(_attachment_user_journal_path "$home")"
  attach_user_internal _attachment_user_prepare_relink_impl "$home" "$__aur_plan_file" "$original" "$attach_journal" || return "$?"
  records="$(attach_user_detach_records "$original")" || return "$TRELLIS_EX_STATE"
  remove="$(printf '%s\n' "$records" | jq -c '.remove')" || return "$TRELLIS_EX_STATE"
  external="$(printf '%s\n' "$records" | jq -c '.external')" || return "$TRELLIS_EX_STATE"
  detach_journal="$(attachment_user_detach_prepare "$home" "$owner" "$plan" "$remove" "$external")" ||
    return "$?"
  attachment_user_detach_commit "$home" "$detach_journal" true
  detach_rc=$?
  if [ "$detach_rc" -ne 0 ]; then
    attachment_user_detach_recover "$home" "$detach_journal" || return "$?"
    if [ -e "$attach_journal" ] || [ -L "$attach_journal" ]; then
      attachment_user_rollback "$home" "$attach_journal" || return "$?"
    fi
    attach_user_restore_original_owner "$home" "$detach_journal" || return "$?"
    attachment_user_detach_finalize "$home" "$detach_journal" || return "$?"
    return "$detach_rc"
  fi
  attachment_user_commit "$home" "$attach_journal"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    expected_target="$(_attachment_user_owner_from_plan "$plan")" || return "$TRELLIS_EX_STATE"
    if [ -e "$owner" ] && [ ! -L "$owner" ]; then
      current_owner="$(jq -cS . "$owner" 2>/dev/null)" || return "$TRELLIS_EX_STATE"
      if [ "$current_owner" = "$expected_target" ]; then
        attachment_user_recover "$home" "$attach_journal" || return "$?"
        if attachment_user_detach_finalize "$home" "$detach_journal"; then
          :
        else
          restore_rc=$?
          attach_user_recover_pending "$home" || return "$restore_rc"
        fi
        printf 'relinked user surface: %s\n' "$user_home"
        return 0
      fi
    fi
    if [ -e "$attach_journal" ] || [ -L "$attach_journal" ]; then
      attachment_user_rollback "$home" "$attach_journal" || return "$?"
    fi
    attach_user_restore_original_owner "$home" "$detach_journal"
    restore_rc=$?
    [ "$restore_rc" -eq 0 ] || return "$restore_rc"
    attachment_user_detach_finalize "$home" "$detach_journal" || return "$?"
    return "$rc"
  fi
  if attachment_user_detach_finalize "$home" "$detach_journal"; then
    :
  else
    rc=$?
    attach_user_recover_pending "$home" || return "$rc"
  fi
  printf 'relinked user surface: %s\n' "$user_home"
)
# Project detach has many bare status returns. A failure that wrote nothing to
# stderr gets one line that names it and what to do; any other output passes
# through as it comes, and the exit status never changes. `grep` copies the
# lines and answers whether there were any.
attach_detach_with_reason() {
  local cause arg target=""
  local -a pipe_rc=()
  { attach_cmd_detach "$@" 2>&1 >&3 3>&- | LC_ALL=C grep -a --line-buffered '' >&2 3>&-; } 3>&1
  pipe_rc=("${PIPESTATUS[@]}")
  if [ "${pipe_rc[0]}" -ne 0 ] && [ "${pipe_rc[1]}" -eq 1 ]; then
    case "${pipe_rc[0]}" in
      "$TRELLIS_EX_CONFLICT") cause='a conflict with another operation or a local change' ;;
      "$TRELLIS_EX_STATE") cause='Trellis state that is missing or not valid' ;;
      "$TRELLIS_EX_UNAVAILABLE") cause='interrupted, or a tool or file was not available' ;;
      *) cause='an unexpected error' ;;
    esac
    for arg in "$@"; do case "$arg" in -*) ;; *) target="$arg" ;; esac; done
    printf 'trellis detach: stopped (exit %s) without a named reason: %s; %s; remedy: run trellis doctor for this project and repair what it names, then run trellis detach again; do not delete Trellis state by hand\n' \
      "${pipe_rc[0]}" "$(attach_diagnostic_escape "$target")" "$cause" >&2
  fi
  return "${pipe_rc[0]}"
}

attach_command_has_user_selector() {
  local argument
  for argument in "$@"; do
    [ "$argument" = -- ] && return 1
    [ "$argument" = --user ] && return 0
  done
  return 1
}

main() {
  local command="${1:-}"
  # A donor proof is a variable of the seed process that verified the donor;
  # a directly executed attach never inherits one from its environment.
  unset _ATTACHMENT_DONOR_PROOF
  case "$command" in
    attach)
      shift
      if attach_command_has_user_selector "$@"; then attach_cmd_user_attach "$@"; else attach_cmd_attach "$@"; fi
      ;;
    detach)
      shift
      if attach_command_has_user_selector "$@"; then attach_cmd_user_detach "$@"; else attach_detach_with_reason "$@"; fi
      ;;
    relink)
      shift
      if attach_command_has_user_selector "$@"; then attach_cmd_user_relink "$@"; else attach_cmd_relink "$@"; fi
      ;;
    recover) shift; attach_cmd_recover "$@" ;;
    -h|--help|help|'') attach_usage ;;
    *) attach_usage_error "unknown command: $command" ;;
  esac
}

if [ "${TRELLIS_LIBS_PRELOADED:-}" != 1 ] && [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
