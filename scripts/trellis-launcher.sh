#!/bin/sh
# The direct-entry shell performs one operation only: start a known Bash through
# env -i (the heavy route first records the caller's environment as data, for
# its wrapped command). The clean Bash extracts and runs the launcher body, so BASH_ENV, ENV,
# exported functions, Git overrides, loader variables, and ambient PATH never
# reach an evaluated launcher command.
# shellcheck shell=bash
# The `#!/bin/sh` line above is a POSIX bootstrap: it does nothing but `exec` a
# clean `/bin/bash --noprofile --norc` through `env -i`, so every line of this
# file after the bootstrap is Bash and must be linted as Bash. Without this
# directive ShellCheck believed the shebang and buried ~30 real findings under
# ~250 SC30xx dialect complaints about a dialect that never runs.
#
# ShellCheck only honours `shell=` at the top of a file, so the directive covers
# the POSIX prologue too. `scripts/tests/posix-bootstrap-prologue.bats` re-checks
# each prologue as `sh` to keep that guarantee, since this line removes it here.
launcher_ssh_auth_sock=${SSH_AUTH_SOCK-}
launcher_attach_caller_path=
# Worktree renderers, doctor and show-config use the caller's toolchain, not
# the sanitized control PATH. `bench` times hooks under that same toolchain,
# and `merge` needs the caller's gh, jq and project toolchains.
# Hook and session-start routes do not forward it or run a version probe.
case "${1-}" in
  attach|onboard|worktree|doctor|show-config|bench|merge) launcher_attach_caller_path=${PATH-} ;;
esac
# `trellis heavy` wraps an arbitrary workload that must see the caller's whole
# environment. Carry it as data, never as shell text: the launcher only relays
# the blob, and the heavy supervisor decodes it for the wrapped command alone.
launcher_hc_caller_env=
if [ "${1-}" = hill-climb ] && [ "${2-}" = measure ]; then
  launcher_hc_caller_env="v1:$(/usr/bin/env -0 | /usr/bin/base64)"
fi
launcher_heavy_caller_env=
if [ "${1-}" = heavy ]; then
  launcher_heavy_caller_env="v1:$(/usr/bin/env -0 | /usr/bin/base64)"
fi
# shellcheck disable=SC2093  # nothing after this exec runs in the outer shell:
# the trusted body below the marker is read as DATA by the re-exec'd bootstrap.
exec /usr/bin/env -i \
  "HOME=${HOME-}" "TRELLIS_HOME=${TRELLIS_HOME-}" \
  "SSH_AUTH_SOCK=$launcher_ssh_auth_sock" \
  "TRELLIS_ATTACH_CALLER_PATH=$launcher_attach_caller_path" \
  "TRELLIS_HILL_CLIMB_CALLER_ENV=$launcher_hc_caller_env" \
  "TRELLIS_HEAVY_CALLER_ENV=$launcher_heavy_caller_env" \
  "PATH=/usr/bin:/bin:/usr/sbin:/sbin" \
  /bin/bash --noprofile --norc -c '
set -u
umask 077
launcher_source="$1"
shift
# Capture must finish successfully before any body command runs. This shell is
# already clean; builtin eval avoids a global tempfile and preserves caller stdin.
if ! launcher_body="$(/usr/bin/awk "body { print } /^# -- trellis launcher body --\$/ { body = 1 }" "$launcher_source")" ||
  [ -z "$launcher_body" ]; then
  /usr/bin/printf "%s\n" "trellis: could not prepare trusted launcher bootstrap" >&2
  exit 5
fi
# Keep eval last: the body owns exit status and traps, with set -u and umask 077.
eval "$launcher_body"
' trellis-launcher-bootstrap "$0" "$@"

# -- trellis launcher body --
# Stable Trellis launcher.
#
# This file is copied verbatim to a user-owned executable (normally
# ~/.local/bin/trellis). It intentionally contains its release verification
# logic so installed launchers never depend on a mutable source checkout.

# BEGIN B1 companion pin (T55). Configure renders only these literal values.
# An unpinned launcher is deliberately a complete legacy launcher; it never
# searches PATH, a project, or .trellis/runtime for a native bootstrap.
launcher_native_entry=''
launcher_native_sha256=''
launcher_native_version=''
launcher_native_companion_path() {
  local home="$1"
  [ -n "$launcher_native_entry" ] && [ -n "$launcher_native_version" ] || return 10
  case "$launcher_native_sha256" in ''|*[!0-9a-f]*) return 4 ;; esac
  [ "${#launcher_native_sha256}" -eq 64 ] || return 4
  # Selection is not authorization, but even a selected pin must have one
  # version component and exactly one known target, never traversal segments.
  case "$launcher_native_version" in ''|*[!0-9A-Za-z.+-]*|.*) return 4 ;; esac
  case "$launcher_native_entry" in
    "$home/bin/native/$launcher_native_version/aarch64-apple-darwin/$launcher_native_sha256/trellis-hooks"|\
    "$home/bin/native/$launcher_native_version/x86_64-unknown-linux-musl/$launcher_native_sha256/trellis-hooks"|\
    "$home/bin/native/$launcher_native_version/aarch64-unknown-linux-musl/$launcher_native_sha256/trellis-hooks") ;;
    *) return 4 ;;
  esac
  printf '%s\n' "$launcher_native_entry"
}
# END B1 companion pin (T55).

# Capture the caller's REAL PATH here: this line runs before the hardening
# below replaces PATH with the system set, so this is the only point at which
# the user's toolchain (homebrew, nvm, pyenv shims) is still visible. Using
# `-` rather than `:-` recorded an empty value whenever the override was unset,
# which made the attach-time toolchain capture record the system set it was
# built to replace, leaving every gate stage at exit 127.
launcher_attach_caller_path=${TRELLIS_ATTACH_CALLER_PATH:-${PATH-}}
# Relayed only to the heavy route, and only as an opaque value.
launcher_heavy_caller_env=${TRELLIS_HEAVY_CALLER_ENV-}
launcher_hc_caller_env=${TRELLIS_HILL_CLIMB_CALLER_ENV-}
unset TRELLIS_HILL_CLIMB_CALLER_ENV
unset BASH_ENV ENV CDPATH TRELLIS_ATTACH_CALLER_PATH TRELLIS_HEAVY_CALLER_ENV
PATH='/usr/bin:/bin:/usr/sbin:/sbin'
export PATH
set -u

TRELLIS_EX_USAGE=2
TRELLIS_EX_CONFLICT=3
TRELLIS_EX_STATE=4
TRELLIS_EX_UNAVAILABLE=5

launcher_error() {
  printf 'trellis: %s\n' "$*" >&2
}

launcher_die() {
  local code="$1"
  shift
  launcher_error "$*"
  exit "$code"
}

launcher_absolute_path_is_clean() {
  local path="${1:-}"
  [ -n "$path" ] && [ "$path" != "/" ] || return 1
  case "$path" in
    /*) ;;
    *) return 1 ;;
  esac
  case "$path" in
    *$'\t'*|*$'\n'*|*$'\r'*|*/../*|*/..|*/./*|*/.|*'//'*) return 1 ;;
  esac
  return 0
}

# Resolve SSH_AUTH_SOCK to the physical path of the agent socket, or to the
# empty string when there is no socket we are willing to forward.
#
# Only the *spelling* of the path may differ from what the caller handed us: a
# symlinked directory anywhere above the socket is fine (stock macOS spells the
# launchd agent socket /var/run/..., and /var is a symlink to /private/var), but
# the socket itself must still be a real socket, must not be a symlink, and the
# resolved path must name the same file. What leaves here is the canonical
# spelling, so nothing downstream re-traverses a symlink that could be swapped.
launcher_verified_ssh_auth_sock() {
  local socket="${SSH_AUTH_SOCK:-}" parent base canonical_parent canonical
  [ -n "$socket" ] || {
    printf '\n'
    return 0
  }
  launcher_absolute_path_is_clean "$socket" &&
    [ -S "$socket" ] &&
    [ ! -L "$socket" ] || {
    printf '\n'
    return 0
  }
  parent="${socket%/*}"
  base="${socket##*/}"
  [ -n "$parent" ] && [ -n "$base" ] &&
    [ -d "$parent" ] || {
    printf '\n'
    return 0
  }
  canonical_parent="$(CDPATH='' cd -P -- "$parent" && pwd -P)" || {
    printf '\n'
    return 0
  }
  canonical="$canonical_parent/$base"
  launcher_absolute_path_is_clean "$canonical" &&
    [ -S "$canonical" ] &&
    [ ! -L "$canonical" ] &&
    [ "$canonical" -ef "$socket" ] || {
    printf '\n'
    return 0
  }
  printf '%s\n' "$canonical"
}

launcher_safe_relative_path() {
  local path="${1:-}"
  [ -n "$path" ] || return 1
  case "$path" in
    /*|.|..|./*|../*|*/../*|*/..|*/./*|*/.|*/|*'//'*) return 1 ;;
    *$'\t'*|*$'\n'*|*$'\r'*) return 1 ;;
  esac
  return 0
}

launcher_safe_symlink_target() {
  local link_path="$1" target="$2" root="${3:-}" parent="" rest component resolved=""
  local candidate followed=0

  launcher_safe_relative_path "$link_path" || return 1
  [ -n "$root" ] && [ -d "$root" ] && [ -n "$target" ] || return 1
  case "$target" in
    /*|*'//'*) return 1 ;;
    *$'\t'*|*$'\n'*|*$'\r'*) return 1 ;;
  esac
  case "$link_path" in
    */*) parent="${link_path%/*}" ;;
  esac
  if [ -n "$parent" ]; then
    rest="$parent/$target"
  else
    rest="$target"
  fi
  while [ -n "$rest" ]; do
    case "$rest" in
      */*) component="${rest%%/*}"; rest="${rest#*/}" ;;
      *) component="$rest"; rest="" ;;
    esac
    case "$component" in
      ''|.) ;;
      ..)
        [ -n "$resolved" ] || return 1
        case "$resolved" in
          */*) resolved="${resolved%/*}" ;;
          *) resolved="" ;;
        esac
        ;;
      *)
        candidate="${resolved:+$resolved/}$component"
        if [ -L "$root/$candidate" ]; then
          followed=$((followed + 1))
          [ "$followed" -le 40 ] || return 1
          target="$(readlink "$root/$candidate")" || return 1
          [ -n "$target" ] || return 1
          case "$target" in
            /*|*'//'*|*$'\t'*|*$'\n'*|*$'\r'*) return 1 ;;
          esac
          # Expand the link at its parent before the remaining components.
          rest="$target${rest:+/$rest}"
        else
          resolved="$candidate"
        fi
        ;;
    esac
  done
  return 0
}

launcher_real_directory() {
  local path="$1"
  [ ! -L "$path" ] && [ -d "$path" ] || return 1
  (CDPATH='' cd "$path" && pwd -P)
}

# Darwin's xattr marker hides the ACL marker in ls -l. Inspect ACL entries
# explicitly, and fail closed if the release tree cannot be enumerated.
launcher_release_has_no_acl() {
  local release_dir="$1" listing
  case "$(uname -s)" in
    Darwin) listing="$(/usr/bin/env LC_ALL=C find "$release_dir" -exec /bin/ls -lde {} + 2>/dev/null)" || return 1 ;;
    *) listing="$(/usr/bin/env LC_ALL=C find "$release_dir" -exec /bin/ls -ld {} + 2>/dev/null)" || return 1 ;;
  esac
  printf '%s\n' "$listing" |
    /usr/bin/awk '/^ *[0-9]+: / { acl = 1 } $1 ~ /\+/ { acl = 1 } END { exit acl }'
}

launcher_not_writable() {
  local path="$1" permissions write_bits
  permissions="$(/usr/bin/env LC_ALL=C /bin/ls -ld "$path" 2>/dev/null | /usr/bin/awk '{print $1}')" || return 1
  case "$permissions" in *+*) return 1 ;; esac
  write_bits="$(/usr/bin/printf '%s' "$permissions" | /usr/bin/awk '{p=substr($0, 1, 10); print substr(p, 3, 1) substr(p, 6, 1) substr(p, 9, 1)}')"
  [ "$write_bits" = "---" ]
}

# Print the ls permission field of $1, or fail when it carries an ACL. Darwin's
# ls prints an xattr's "@" in place of an ACL's "+", so list the ACL entries
# with -e: any line after the first is one. Where ls has no -e (GNU) the "+" is
# reliable. A Darwin -e failure refuses rather than retrying ACL-blind.
launcher_acl_free_permissions() {
  local path="$1" listing
  # OSTYPE is initialized by the clean Bash, never an inherited selector.
  case "$OSTYPE" in
    darwin*) listing="$(/usr/bin/env LC_ALL=C /bin/ls -lde "$path" 2>/dev/null)" || return 1 ;;
    linux*) listing="$(/usr/bin/env LC_ALL=C /bin/ls -ld "$path" 2>/dev/null)" || return 1 ;;
    *)
      listing="$(/usr/bin/env LC_ALL=C /bin/ls -lde "$path" 2>/dev/null)" || {
        [ "$(/usr/bin/uname -s 2>/dev/null)" != Darwin ] || return 1
        listing="$(/usr/bin/env LC_ALL=C /bin/ls -ld "$path" 2>/dev/null)" || return 1
      }
      ;;
  esac
  case "$listing" in *"
"*) return 1 ;; esac
  listing="${listing%% *}"
  case "$listing" in ''|*+*) return 1 ;; esac
  printf '%s\n' "$listing"
}

launcher_private_config() {
  local path="$1" permissions private_bits
  [ ! -L "$path" ] && [ -f "$path" ] || return 1
  permissions="$(launcher_acl_free_permissions "$path")" || return 1
  # Setuid shows as s/S in the owner execute slot. Setgid and sticky land in
  # the group and other slots, which the private check below requires empty.
  case "$permissions" in ???[sS]*) return 1 ;; esac
  private_bits="${permissions:4:6}"
  [ "$private_bits" = "------" ]
}

launcher_private_directory() {
  local path="$1" permissions private_bits
  [ ! -L "$path" ] && [ -d "$path" ] || return 1
  permissions="$(launcher_acl_free_permissions "$path")" || return 1
  private_bits="${permissions:4:6}"
  [ "$private_bits" = "------" ]
}

launcher_permissions_not_writable() {
  local permissions="$1" write_bits
  [ "${#permissions}" -eq 10 ] || return 1
  write_bits="${permissions:2:1}${permissions:5:1}${permissions:8:1}"
  [ "$write_bits" = "---" ]
}

launcher_mode_for_permissions() {
  local permissions="$1" exec_bits
  [ "${#permissions}" -eq 10 ] || return 1
  exec_bits="${permissions:3:1}${permissions:6:1}${permissions:9:1}"
  case "$exec_bits" in
    ---) printf '100644\n' ;;
    *) printf '100755\n' ;;
  esac
}

launcher_collect_permissions() {
  local paths_nul="$1" paths="$2" rows="$3" ls_rows="$4" permissions="$5"
  local path permission extra

  : > "$rows" || return 1
  [ -s "$paths_nul" ] || return 0
  /usr/bin/env LC_ALL=C /usr/bin/xargs -0 /bin/ls -fdl < "$paths_nul" > "$ls_rows" || return 1
  /usr/bin/awk '{
    if ($1 ~ /\+/) exit 42
    print substr($1, 1, 10)
  }' "$ls_rows" > "$permissions" || return 1

  exec 3< "$permissions" || return 1
  while IFS= read -r path; do
    if ! IFS= read -r permission <&3; then
      exec 3<&-
      return 1
    fi
    case "$permission" in
      [bcdlps-]?????????) ;;
      *)
        exec 3<&-
        return 1
        ;;
    esac
    printf '%s\t%s\n' "$path" "$permission" >> "$rows" || {
      exec 3<&-
      return 1
    }
  done < "$paths"
  # shellcheck disable=SC2034  # Presence of a further line is the signal; its content is not read.
  if IFS= read -r extra <&3; then
    exec 3<&-
    return 1
  fi
  exec 3<&-
}

launcher_validate_machine_config() {
  local config="$1"
  jq -e '
    def no_controls:
      type == "string" and all(explode[]; . != 0 and . != 9 and . != 10 and . != 13);
    def absolute_safe_path:
      no_controls
      and startswith("/")
      and length >= 2
      and (startswith("//") | not)
      and (test("(^|/)(\\.|\\.\\.)(/|$)") | not);
    def closed_object($required; $optional):
      type == "object"
      and ((keys_unsorted - ($required + $optional)) | length == 0)
      and (($required - keys_unsorted) | length == 0);
    def fleet_name:
      no_controls and test("^[a-z0-9][a-z0-9._-]{0,63}$");
    def version:
      no_controls and test("^[0-9]+\\.[0-9]+\\.[0-9]+(-[0-9A-Za-z.-]+)?(\\+[0-9A-Za-z.-]+)?$");
    def fleet_config:
      closed_object(["discovery_roots"]; ["shared_infra_root"])
      and (.discovery_roots | type == "array" and length >= 1)
      and ([.discovery_roots[] | absolute_safe_path] | all)
      and ((.discovery_roots | unique | length) == (.discovery_roots | length))
      and ((has("shared_infra_root") | not) or (.shared_infra_root | absolute_safe_path));

    # The heavy supervisor owns slot typing (spec 054). A bad
    # process_gate_slots value must reach it for diagnosis and a cap of 1;
    # so must the process-gate overflow tuning keys.
    # The Stop hook alone types projects (spec 072).
    closed_object(["schema_version", "source_root", "release_remote", "active_cli_release", "default_fleet", "fleets"]; ["$schema", "heavy_slots", "heavy_light_slots", "process_gate_slots", "process_gate_max_hold_seconds", "process_gate_overflow_load_per_cpu", "process_gate_overflow_disk_floor_gib", "process_gate_overflow_disk_floor_pct", "projects"])
    and ((has("$schema") | not) or (."$schema" | no_controls and length > 0))
    and .schema_version == 1
    and (.source_root | absolute_safe_path)
    and (.release_remote | no_controls and length > 0)
    and (.active_cli_release | version)
    and (.default_fleet | fleet_name)
    and (.fleets | type == "object" and length >= 1)
    and ([.fleets | keys[] | fleet_name] | all)
    and (.fleets[.default_fleet] != null)
    and ([.fleets[] | fleet_config] | all)
  ' "$config" >/dev/null 2>&1
}

launcher_validate_release_record() {
  local record="$1"
  jq -e '
    def semver:
      "^(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)(-((0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*)(\\.(0|[1-9][0-9]*|[0-9A-Za-z-]*[A-Za-z-][0-9A-Za-z-]*))*))?(\\+([0-9A-Za-z-]+(\\.[0-9A-Za-z-]+)*))?$";
    def keyset($keys): (keys_unsorted | sort) == ($keys | sort);
    def safe_relative_path:
      type == "string"
      and length > 0
      and (startswith("/") | not)
      and (endswith("/") | not)
      and (contains("//") | not)
      and (contains("\u0000") | not)
      and (contains("\t") | not)
      and (contains("\n") | not)
      and (contains("\r") | not)
      and (test("(^|/)\\.(/|$)") | not)
      and (test("(^|/)\\.\\.(/|$)") | not);
    type == "object"
    and (
      keyset(["schema_version", "version", "tag", "commit", "remote", "tree"])
      or keyset(["$schema", "schema_version", "version", "tag", "commit", "remote", "tree"])
    )
    and ((has("$schema") | not) or (."$schema" | type == "string" and length > 0))
    and .schema_version == 1
    and (.version | type == "string" and test(semver))
    and (.tag == ("v" + .version))
    and (.commit | type == "string" and test("^[a-f0-9]{40}$"))
    and (.remote | type == "string" and length > 0)
    and (.tree | type == "array" and length > 0)
    and ([.tree[].path] | length == (unique | length))
    and all(.tree[];
      type == "object"
      and keyset(["path", "mode", "oid"])
      and (.path | safe_relative_path)
      and (.mode == "100644" or .mode == "100755" or .mode == "120000")
      and (.oid | type == "string" and test("^[a-f0-9]{40}$"))
    )
  ' "$record" >/dev/null 2>&1
}

launcher_validate_payload_parent() {
  local payload="$1" relative="$2" remaining component current
  case "$relative" in
    */*) remaining="${relative%/*}" ;;
    *) return 0 ;;
  esac
  current="$payload"
  while [ -n "$remaining" ]; do
    component="${remaining%%/*}"
    current="$current/$component"
    [ ! -L "$current" ] && [ -d "$current" ] || return 1
    if [ "$component" = "$remaining" ]; then
      break
    fi
    remaining="${remaining#*/}"
  done
}

# BEGIN T11 STAMP-STAT CORE — pinned verbatim in scripts/trellis-launcher.sh
# Normalise seconds and exactly nine fractional digits to integer nanoseconds.
# The caller owns the dynamically scoped _release_ns variable. Refuse extreme
# or unsupported representations instead of overflowing Bash's signed int.
_release_stamp_ns() {
  local seconds="$1" fraction="$2" digits="${1#-}"
  case "$digits" in ''|*[!0-9]*) return 1 ;; esac
  case "$fraction" in *[!0-9]*|'') return 1 ;; esac
  [ "${#fraction}" -eq 9 ] && [ "${#digits}" -le 10 ] || return 1
  [ "$seconds" -ge -9223372035 ] && [ "$seconds" -le 9223372035 ] || return 1
  _release_ns=$((seconds * 1000000000 + 10#$fraction))
}

# Check the captured list, never discover new names. Directory ctime detects
# membership changes. Ancestors outside the release are identity anchors only.
#
# The first proof is one os.lstat per row in one isolated Python process:
# device and metadata come from one observation per row, and the program
# prints each row in the record's own format, so the comparison is a single
# string test. It takes ~40 ms for a 2,364-entry release where Darwin's stat
# spends ~0.4 ms per printed %d on a device-name lookup (~1.1 s a recheck).
# The interpreter is an absolute, executable TRELLIS_PYTHON, else the
# python3 the launcher's control PATH resolves, by absolute path; never a
# PATH lookup. It runs with -I -S in a clean environment. If no interpreter
# runs the program, the stat sweep below decides, as it always did.
#
# That sweep's stat process is absolute, its environment is clean, and
# argument chunks are bounded below ARG_MAX. An unavailable or malformed stat
# is always a miss. Every row's device comes from the same stat line as its
# other fields: a parent directory's device seen by a later stat proves
# nothing about a file seen earlier, since a mount can come and go in between.
# Every call stats every entry afresh. A sweep whose stat output and captured
# lists both equal those of a sweep that passed the row comparison earlier in
# this shell has the same result; anything else is compared row by row.
_release_stamp_matches() {
  local os stat_bin argmax budget index=0 used next rows line_no count expected
  local dev ino size mt ct mode msec csec mhuman chuman _release_ns mns cns actual
  local key sweep pos slot=0 batch_no=0
  local -a batch outputs sizes
  count="${#_TRELLIS_RELEASE_STAMP_PATHS[@]}"
  [ "$count" -gt 0 ] || return 1
  if [ "${#_TRELLIS_RELEASE_STAMP_KINDS[@]}" -eq "$count" ] &&
     [ "${#_TRELLIS_RELEASE_STAMP_ROWS[@]}" -eq "$count" ] &&
     rows="$(_release_stamp_lstat_rows)"; then
    case "$rows" in
      "ok $count"$'\n'*)
        printf -v expected '%s\n' "${_TRELLIS_RELEASE_STAMP_ROWS[@]}"
        if [ "${rows#*$'\n'}"$'\n' = "$expected" ]; then return 0; fi
        return 1
        ;;
    esac
  fi
  os="$(/usr/bin/uname -s 2>/dev/null)" || return 1
  case "$os" in Darwin|Linux) ;; *) return 1 ;; esac
  if [ -x /usr/bin/stat ]; then stat_bin=/usr/bin/stat
  elif [ -x /bin/stat ]; then stat_bin=/bin/stat
  else return 1
  fi
  argmax="$(/usr/bin/getconf ARG_MAX 2>/dev/null)" || return 1
  case "$argmax" in ''|*[!0-9]*) return 1 ;; esac
  budget=$((argmax / 4))
  [ "$budget" -le 262144 ] || budget=262144
  [ "$budget" -ge 1024 ] || return 1
  while [ "$index" -lt "$count" ]; do
    batch=() used=0 pos="$index"
    while [ "$pos" -lt "$count" ]; do
      next="${_TRELLIS_RELEASE_STAMP_PATHS[$pos]}"
      # Account for bytes and argv pointers, and leave fixed-format overhead.
      used=$((used + ${#next} * 4 + 16))
      if [ "$used" -gt "$budget" ]; then
        [ "${#batch[@]}" -gt 0 ] || return 1
        break
      fi
      batch+=("$next")
      pos=$((pos + 1))
    done
    rows="$(_release_stamp_stat "$os" "$stat_bin" "${batch[@]}")" || return 1
    outputs+=("$rows")
    sizes+=("${#batch[@]}")
    index="$pos"
  done
  # %q keeps the key injective whatever the lists contain.
  printf -v key '%q\n' "$count" "${#_TRELLIS_RELEASE_STAMP_KINDS[@]}" "${#_TRELLIS_RELEASE_STAMP_ROWS[@]}" \
    "${_TRELLIS_RELEASE_STAMP_PATHS[@]}" \
    "${_TRELLIS_RELEASE_STAMP_KINDS[@]+"${_TRELLIS_RELEASE_STAMP_KINDS[@]}"}" \
    "${_TRELLIS_RELEASE_STAMP_ROWS[@]+"${_TRELLIS_RELEASE_STAMP_ROWS[@]}"}"
  printf -v sweep '%s\n' "${outputs[@]}"
  while [ "$slot" -lt "${#_TRELLIS_RELEASE_STAMP_SWEEP_KEYS[@]}" ]; do
    if [ "$key" = "${_TRELLIS_RELEASE_STAMP_SWEEP_KEYS[$slot]}" ] &&
       [ "$sweep" = "${_TRELLIS_RELEASE_STAMP_SWEEPS[$slot]-}" ]; then
      return 0
    fi
    slot=$((slot + 1))
  done
  index=0
  while [ "$batch_no" -lt "${#sizes[@]}" ]; do
    rows="${outputs[$batch_no]}"
    line_no=0
    while IFS=$'\t' read -r dev ino size mt ct mode mhuman chuman; do
      [ "$line_no" -lt "${sizes[$batch_no]}" ] || return 1
      if [ "$os" = Darwin ]; then
        msec="${mt%%.*}"; mhuman="${mt#*.}"
        csec="${ct%%.*}"; chuman="${ct#*.}"
        case "$mode" in ''|*[!0-7]*) return 1 ;; esac
        mode=$((8#$mode))
      else
        # GNU fields: seconds, human fractional mtime, seconds, human ctime.
        msec="$mt"; csec="$mode"; mode="$chuman"; chuman="$mhuman"; mhuman="$ct"
        mhuman="${mhuman#*.}"; mhuman="${mhuman%% *}"
        chuman="${chuman#*.}"; chuman="${chuman%% *}"
        case "$mode" in ''|*[!0-9a-fA-F]*) return 1 ;; esac
        mode=$((16#$mode))
      fi
      _release_stamp_ns "$msec" "$mhuman" || return 1; mns="$_release_ns"
      _release_stamp_ns "$csec" "$chuman" || return 1; cns="$_release_ns"
      if [ "${_TRELLIS_RELEASE_STAMP_KINDS[$index]}" = A ]; then
        actual="$dev $ino $mode"
      else
        [ "$((cns % 1000000))" -ne 0 ] || return 1
        actual="$dev $ino $size $mns $cns $mode"
      fi
      [ "$actual" = "${_TRELLIS_RELEASE_STAMP_ROWS[$index]}" ] || return 1
      index=$((index + 1)); line_no=$((line_no + 1))
    done <<EOF
$rows
EOF
    [ "$line_no" -eq "${sizes[$batch_no]}" ] || return 1
    batch_no=$((batch_no + 1))
  done
  if [ "${#_TRELLIS_RELEASE_STAMP_SWEEP_KEYS[@]}" -gt 0 ]; then
    _TRELLIS_RELEASE_STAMP_SWEEP_KEYS=("$key" "${_TRELLIS_RELEASE_STAMP_SWEEP_KEYS[0]}")
    _TRELLIS_RELEASE_STAMP_SWEEPS=("$sweep" "${_TRELLIS_RELEASE_STAMP_SWEEPS[0]-}")
  else
    _TRELLIS_RELEASE_STAMP_SWEEP_KEYS=("$key")
    _TRELLIS_RELEASE_STAMP_SWEEPS=("$sweep")
  fi
  export -n _TRELLIS_RELEASE_STAMP_SWEEP_KEYS _TRELLIS_RELEASE_STAMP_SWEEPS
}

# One absolute stat process in a clean environment over one batch.
_release_stamp_stat() {
  local os="$1" stat_bin="$2"
  shift 2
  if [ "$os" = Darwin ]; then
    /usr/bin/env -i LC_ALL=C TZ=UTC0 "$stat_bin" -f $'%d\t%i\t%z\t%Fm\t%Fc\t%p' -- "$@" 2>/dev/null
  else
    /usr/bin/env -i LC_ALL=C TZ=UTC0 "$stat_bin" --printf='%d\t%i\t%s\t%Y\t%y\t%Z\t%z\t%f\n' -- "$@" 2>/dev/null
  fi
}

# The rows of the record, from one os.lstat per path: "dev ino mode" for an
# anchor (A), else "dev ino size mtime_ns ctime_ns mode", or "coarse" for a
# ctime without sub-millisecond digits. Kinds then paths arrive NUL-separated
# on stdin; a header names the count. Quote-free so it can sit in quotes.
# The double quotes are Python source, passed only as one quoted -c argument.
# shellcheck disable=SC2089
_RELEASE_STAMP_LSTAT_PROGRAM='import os, sys
n = int(sys.argv[1])
fields = sys.stdin.buffer.read().split(b"\0")
if n <= 0 or len(fields) != 2 * n + 1 or fields[-1]:
    sys.exit(2)
out = ["ok %d" % n]
for kind, path in zip(fields[:n], fields[n:2 * n]):
    s = os.lstat(path)
    if kind == b"A":
        out.append("%d %d %d" % (s.st_dev, s.st_ino, s.st_mode))
    elif s.st_ctime_ns % 1000000:
        out.append("%d %d %d %d %d %d" % (s.st_dev, s.st_ino, s.st_size, s.st_mtime_ns, s.st_ctime_ns, s.st_mode))
    else:
        out.append("coarse")
sys.stdout.write("\n".join(out) + "\n")
'
# shellcheck disable=SC2090
export -n _RELEASE_STAMP_LSTAT_PROGRAM

_release_stamp_lstat_rows() {
  local python_bin="${TRELLIS_PYTHON:-}"
  case "$python_bin" in /*) [ -x "$python_bin" ] || python_bin="" ;; *) python_bin="" ;; esac
  if [ -z "$python_bin" ]; then
    if [ -x /usr/bin/python3 ]; then python_bin=/usr/bin/python3
    elif [ -x /bin/python3 ]; then python_bin=/bin/python3
    else return 1
    fi
  fi
  printf '%s\0' "${_TRELLIS_RELEASE_STAMP_KINDS[@]}" "${_TRELLIS_RELEASE_STAMP_PATHS[@]}" |
    /usr/bin/env -i LC_ALL=C "$python_bin" -I -S -c "$_RELEASE_STAMP_LSTAT_PROGRAM" \
      "${#_TRELLIS_RELEASE_STAMP_PATHS[@]}" 2>/dev/null
}

# Populate only from the result of a successful, fine-ctime-qualified check.
# This only records the lists; nothing may rely on them until
# _release_stamp_matches has compared them with a fresh stat sweep.
_release_stamp_capture() {
  local output="$1" header body count kind path dev ino size mt ct mode n=0
  local -a paths kinds recorded
  paths=(); kinds=(); recorded=()
  header="${output%%$'\n'*}"
  case "$header" in $'hit\t'*) count="${header#*$'\t'}" ;; *) return 1 ;; esac
  case "$count" in ''|*[!0-9]*) return 1 ;; esac
  [ "$count" -gt 0 ] && [ "$count" -le 1000000 ] || return 1
  # Bash 3.2 does not interpret $'\n' inside this here-doc expansion.
  body="${output#*$'\n'}"
  while IFS=$'\t' read -r kind path dev ino size mt ct mode; do
    case "$kind" in E|A) ;; *) return 1 ;; esac
    case "$path" in /*) ;; *) return 1 ;; esac
    case "$dev:$ino:$size:$mt:$ct:$mode" in *[!0-9:-]*) return 1 ;; esac
    paths+=("$path")
    kinds+=("$kind")
    if [ "$kind" = A ]; then
      recorded+=("$dev $ino $mode")
    else
      recorded+=("$dev $ino $size $mt $ct $mode")
    fi
    n=$((n + 1))
  done <<EOF
$body
EOF
  [ "$n" -eq "$count" ] || return 1
  _TRELLIS_RELEASE_STAMP_PATHS=("${paths[@]}")
  _TRELLIS_RELEASE_STAMP_KINDS=("${kinds[@]}")
  _TRELLIS_RELEASE_STAMP_ROWS=("${recorded[@]}")
  export -n _TRELLIS_RELEASE_STAMP_PATHS _TRELLIS_RELEASE_STAMP_KINDS _TRELLIS_RELEASE_STAMP_ROWS
}
# END T11 STAMP-STAT CORE

# The clean launcher retains one successful full proof in this shell only.
# Its pre-verify snapshot and post-verify stat comparison bind every entry;
# a later call must re-stat that exact snapshot before reusing it. A coarse or
# unavailable token leaves full verification callable but disables reuse.
# No verdict or token is exported across an exec boundary.
unset _TRELLIS_LAUNCHER_VERIFY_MEMO _TRELLIS_RELEASE_STAMP_PATHS \
  _TRELLIS_RELEASE_STAMP_KINDS _TRELLIS_RELEASE_STAMP_ROWS \
  _TRELLIS_RELEASE_STAMP_SWEEP_KEYS _TRELLIS_RELEASE_STAMP_SWEEPS
_TRELLIS_LAUNCHER_VERIFY_MEMO=""
_LAUNCHER_VERIFIED_CLI=""
_TRELLIS_RELEASE_STAMP_PATHS=()
_TRELLIS_RELEASE_STAMP_KINDS=()
_TRELLIS_RELEASE_STAMP_ROWS=()
_TRELLIS_RELEASE_STAMP_SWEEP_KEYS=()
_TRELLIS_RELEASE_STAMP_SWEEPS=()

launcher_verify_release() {
  local release_dir="${1-}" version="${2-}" key="" rc=0 cli="" token=""
  _LAUNCHER_VERIFIED_CLI=""
  export -n _LAUNCHER_VERIFIED_CLI
  case "$release_dir$version" in
    *$'\t'*|*$'\n'*|*$'\r'*) ;;
    *) key="$release_dir"$'\t'"$version" ;;
  esac
  if [ -n "$key" ] && [ "$key" = "$_TRELLIS_LAUNCHER_VERIFY_MEMO" ] && _release_stamp_matches; then
    _LAUNCHER_VERIFIED_CLI="$release_dir/payload/scripts/trellis"
    export -n _LAUNCHER_VERIFIED_CLI
    printf '%s\n' "$_LAUNCHER_VERIFIED_CLI"
    return 0
  fi
  _TRELLIS_LAUNCHER_VERIFY_MEMO=""
  export -n _TRELLIS_LAUNCHER_VERIFY_MEMO
  # A token is optional: if unavailable or coarse, the full verifier remains
  # authoritative but its result cannot be reused by a later call.
  if [ -n "$key" ]; then
    token="$(launcher_exec_stamp audit-token "$release_dir" "$version")" || token=""
  fi
  # The body's ls -ld mode check cannot see an ACL a Darwin xattr marker hides.
  # A memo hit needs no rescan: it is bound to this pass's pre-verify stat
  # token, and adding an ACL moves ctime.
  launcher_release_has_no_acl "$release_dir" || {
    launcher_error "configured release carries an ACL or cannot be inspected: $release_dir"
    return "$TRELLIS_EX_STATE"
  }
  cli="$(launcher_verify_release_body "$release_dir" "$version")" || rc=$?
  [ "$rc" -eq 0 ] || return "$rc"
  [ -n "$cli" ] || return "$TRELLIS_EX_STATE"
  if [ -n "$token" ]; then
    if _release_stamp_capture "$token" && _release_stamp_matches; then
      _TRELLIS_LAUNCHER_VERIFY_MEMO="$key"
      export -n _TRELLIS_LAUNCHER_VERIFY_MEMO
    else
      # A changed or uninspectable token cannot authorize reuse. Re-run the
      # full verifier instead; a missing stat implementation is not a finding.
      cli="$(launcher_verify_release_body "$release_dir" "$version")" || return $?
      [ -n "$cli" ] || return "$TRELLIS_EX_STATE"
    fi
  fi
  _LAUNCHER_VERIFIED_CLI="$cli"
  export -n _LAUNCHER_VERIFIED_CLI
  printf '%s\n' "$cli"
}

launcher_verify_release_body() (
  local release_dir="$1" version="$2" record payload record_version record_tag cli
  local tmp manifest_paths manifest_rows manifest_dirs actual_raw actual_paths actual_dirs actual_link_paths
  local actual_link_paths_nul actual_link_targets actual_link_rows actual_link_target_dir
  local actual_metadata_paths actual_metadata_paths_nul actual_metadata_types actual_metadata_rows
  local actual_metadata_ls actual_metadata_permissions actual_metadata_typed_rows manifest_metadata_rows
  local hash_paths hash_expected hash_actual
  local mode oid path full actual_type permissions actual_mode actual_oid target entry base tab
  local target_index link_target_index link_path_count link_target_count

  [ ! -L "$release_dir" ] && [ -d "$release_dir" ] || {
    launcher_error "configured release is not a real directory: $release_dir"
    return "$TRELLIS_EX_STATE"
  }
  launcher_not_writable "$release_dir" || {
    launcher_error "configured release directory is writable: $release_dir"
    return "$TRELLIS_EX_STATE"
  }

  record="$release_dir/release.json"
  [ ! -L "$record" ] && [ -f "$record" ] && launcher_not_writable "$record" && launcher_validate_release_record "$record" || {
    launcher_error "configured release record is missing, writable, or invalid: $record"
    return "$TRELLIS_EX_STATE"
  }
  record_version="$(jq -r '.version' "$record")" || return "$TRELLIS_EX_STATE"
  record_tag="$(jq -r '.tag' "$record")" || return "$TRELLIS_EX_STATE"
  [ "$record_version" = "$version" ] && [ "$record_tag" = "v$version" ] || {
    launcher_error "configured release record does not match active_cli_release: $version"
    return "$TRELLIS_EX_STATE"
  }

  payload="$release_dir/payload"
  [ ! -L "$payload" ] && [ -d "$payload" ] || {
    launcher_error "configured release payload is missing or invalid: $payload"
    return "$TRELLIS_EX_STATE"
  }
  [ "$(launcher_real_directory "$payload")" = "$release_dir/payload" ] || {
    launcher_error "configured release payload escapes its release directory: $payload"
    return "$TRELLIS_EX_STATE"
  }
  launcher_not_writable "$payload" || {
    launcher_error "configured release payload is writable: $payload"
    return "$TRELLIS_EX_STATE"
  }

  # Callers use the verified private release store for source, stage and snapshot
  # releases. Keep verification scratch beside them, never in ambient temp space.
  tmp="$(mktemp -d "${release_dir%/*}/.tmp.$version.verify.XXXXXX")" || {
    launcher_error "could not allocate release verification state"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  trap 'rm -rf "${tmp:-}"' EXIT
  manifest_paths="$tmp/manifest.paths"
  manifest_rows="$tmp/manifest.rows"
  manifest_dirs="$tmp/manifest.dirs"
  actual_raw="$tmp/actual.raw"
  actual_paths="$tmp/actual.paths"
  actual_dirs="$tmp/actual.dirs"
  actual_link_paths="$tmp/actual.links"
  actual_link_paths_nul="$tmp/actual.links.nul"
  actual_link_targets="$tmp/actual.link.targets"
  actual_link_rows="$tmp/actual.link.rows"
  actual_link_target_dir="$tmp/actual.link-targets"
  actual_metadata_paths="$tmp/actual.metadata.paths"
  actual_metadata_paths_nul="$tmp/actual.metadata.paths.nul"
  actual_metadata_types="$tmp/actual.metadata.types"
  actual_metadata_rows="$tmp/actual.metadata.rows"
  actual_metadata_ls="$tmp/actual.metadata.ls"
  actual_metadata_permissions="$tmp/actual.metadata.permissions"
  actual_metadata_typed_rows="$tmp/actual.metadata.typed.rows"
  manifest_metadata_rows="$tmp/manifest.metadata.rows"
  hash_paths="$tmp/hash.paths"
  hash_expected="$tmp/hash.expected"
  hash_actual="$tmp/hash.actual"

  if ! find "$release_dir" -mindepth 1 -maxdepth 1 -print0 > "$tmp/top-level.raw"; then
    launcher_error "could not enumerate configured release directory"
    return "$TRELLIS_EX_STATE"
  fi
  while IFS= read -r -d '' entry; do
    base="${entry##*/}"
    case "$base" in
      release.json|payload) ;;
      *)
        launcher_error "configured release has unexpected top-level content: $base"
        return "$TRELLIS_EX_STATE"
        ;;
    esac
  done < "$tmp/top-level.raw"

  jq -r '.tree[].path' "$record" > "$manifest_paths" || return "$TRELLIS_EX_STATE"
  jq -r '.tree[] | [.mode, .oid, .path] | @tsv' "$record" > "$manifest_rows" || return "$TRELLIS_EX_STATE"
  : > "$manifest_dirs"
  while IFS= read -r path; do
    while [ "${path%/*}" != "$path" ]; do
      path="${path%/*}"
      printf '%s\n' "$path" >> "$manifest_dirs"
    done
  done < "$manifest_paths"
  /usr/bin/env LC_ALL=C sort "$manifest_paths" > "$tmp/manifest.paths.sorted" || return "$TRELLIS_EX_UNAVAILABLE"
  /usr/bin/env LC_ALL=C sort -u "$manifest_dirs" > "$tmp/manifest.dirs.sorted" || return "$TRELLIS_EX_UNAVAILABLE"

  if ! (
    CDPATH='' cd "$payload" || exit 1
    find . -mindepth 1 -print0 > "$actual_raw"
  ); then
    launcher_error "could not enumerate configured release payload"
    return "$TRELLIS_EX_STATE"
  fi
  : > "$actual_paths"
  : > "$actual_dirs"
  : > "$actual_link_paths"
  : > "$actual_link_paths_nul"
  : > "$actual_link_targets"
  : > "$actual_link_rows"
  : > "$actual_metadata_paths"
  : > "$actual_metadata_paths_nul"
  : > "$actual_metadata_types"
  while IFS= read -r -d '' entry; do
    path="${entry#./}"
    launcher_safe_relative_path "$path" || {
      launcher_error "configured release contains an unsafe payload path: $path"
      return "$TRELLIS_EX_STATE"
    }
    full="$payload/$path"
    if [ -L "$full" ]; then
      printf '%s\n' "$path" >> "$actual_paths"
      printf '%s\n' "$path" >> "$actual_link_paths"
      printf '%s\0' "$full" >> "$actual_link_paths_nul"
    elif [ -f "$full" ]; then
      printf '%s\n' "$path" >> "$actual_paths"
      printf '%s\n' "$path" >> "$actual_metadata_paths"
      printf '%s\0' "$full" >> "$actual_metadata_paths_nul"
      printf 'regular\t%s\n' "$path" >> "$actual_metadata_types"
    elif [ -d "$full" ]; then
      printf '%s\n' "$path" >> "$actual_dirs"
      printf '%s\n' "$path" >> "$actual_metadata_paths"
      printf '%s\0' "$full" >> "$actual_metadata_paths_nul"
      printf 'directory\t%s\n' "$path" >> "$actual_metadata_types"
    else
      launcher_error "configured release contains an unsupported payload type: $path"
      return "$TRELLIS_EX_STATE"
    fi
  done < "$actual_raw"
  /usr/bin/env LC_ALL=C sort "$actual_paths" > "$tmp/actual.paths.sorted" || return "$TRELLIS_EX_UNAVAILABLE"
  /usr/bin/env LC_ALL=C sort "$actual_dirs" > "$tmp/actual.dirs.sorted" || return "$TRELLIS_EX_UNAVAILABLE"
  if ! diff -u "$tmp/manifest.paths.sorted" "$tmp/actual.paths.sorted" >/dev/null 2>&1; then
    launcher_error "configured release payload has missing or added paths"
    return "$TRELLIS_EX_STATE"
  fi
  if ! diff -u "$tmp/manifest.dirs.sorted" "$tmp/actual.dirs.sorted" >/dev/null 2>&1; then
    launcher_error "configured release payload has missing or added directories"
    return "$TRELLIS_EX_STATE"
  fi

  if [ -s "$actual_link_paths_nul" ]; then
    /usr/bin/env LC_ALL=C xargs -0 readlink < "$actual_link_paths_nul" > "$actual_link_targets" || {
      launcher_error "could not read configured release symlink"
      return "$TRELLIS_EX_STATE"
    }
    link_path_count=0
    while IFS= read -r path; do
      link_path_count=$((link_path_count + 1))
    done < "$actual_link_paths"
    link_target_count=0
    while IFS= read -r target; do
      link_target_count=$((link_target_count + 1))
    done < "$actual_link_targets"
    [ "$link_path_count" -eq "$link_target_count" ] || {
      launcher_error "could not read configured release symlink"
      return "$TRELLIS_EX_STATE"
    }
    mkdir "$actual_link_target_dir" || {
      launcher_error "could not allocate release verification state"
      return "$TRELLIS_EX_UNAVAILABLE"
    }
    exec 3< "$actual_link_targets" || {
      launcher_error "could not read configured release symlink"
      return "$TRELLIS_EX_STATE"
    }
    link_target_index=0
    while IFS= read -r path; do
      if ! IFS= read -r target <&3; then
        exec 3<&-
        launcher_error "could not read configured release symlink: $path"
        return "$TRELLIS_EX_STATE"
      fi
      launcher_safe_relative_path "$path" && launcher_safe_symlink_target "$path" "$target" "$payload" || {
        exec 3<&-
        launcher_error "configured release contains an unsafe symlink: $path"
        return "$TRELLIS_EX_STATE"
      }
      link_target_index=$((link_target_index + 1))
      printf '%s' "$target" > "$actual_link_target_dir/$link_target_index" || {
        exec 3<&-
        launcher_error "could not allocate release verification state"
        return "$TRELLIS_EX_UNAVAILABLE"
      }
      printf '%s\t%s\n' "$path" "$link_target_index" >> "$actual_link_rows" || {
        exec 3<&-
        launcher_error "could not allocate release verification state"
        return "$TRELLIS_EX_UNAVAILABLE"
      }
    done < "$actual_link_paths"
    if IFS= read -r entry <&3; then
      exec 3<&-
      launcher_error "could not read configured release symlink"
      return "$TRELLIS_EX_STATE"
    fi
    exec 3<&-
  fi

  launcher_collect_permissions \
    "$actual_metadata_paths_nul" \
    "$actual_metadata_paths" \
    "$actual_metadata_rows" \
    "$actual_metadata_ls" \
    "$actual_metadata_permissions" || {
      launcher_error "could not collect configured release metadata"
      return "$TRELLIS_EX_STATE"
    }
  tab="$(printf '\t')"
  if ! awk -F "$tab" '
    FILENAME == ARGV[1] {
      type[$2] = $1
      count++
      next
    }
    {
      if (!($1 in type) || seen[$1]++) exit 42
      seen_count++
      print type[$1] "\t" $1 "\t" $2
    }
    END {
      if (seen_count != count) exit 42
    }
  ' "$actual_metadata_types" "$actual_metadata_rows" > "$actual_metadata_typed_rows"; then
    launcher_error "could not collect configured release metadata"
    return "$TRELLIS_EX_STATE"
  fi
  if ! awk -F "$tab" '
    FILENAME == ARGV[1] {
      type[$1] = "symlink"
      target_index[$1] = $2
      next
    }
    FILENAME == ARGV[2] {
      type[$2] = $1
      permissions[$2] = $3
      next
    }
    {
      path = $3
      actual_type = (path in type) ? type[path] : "missing"
      actual_permissions = (path in permissions) ? permissions[path] : "-"
      target = (path in target_index) ? target_index[path] : "-"
      print $1 "\t" $2 "\t" path "\t" actual_type "\t" actual_permissions "\t" target
    }
  ' "$actual_link_rows" "$actual_metadata_typed_rows" "$manifest_rows" > "$manifest_metadata_rows"; then
    launcher_error "could not map configured release metadata"
    return "$TRELLIS_EX_STATE"
  fi

  : > "$hash_paths"
  : > "$hash_expected"
  while IFS="$tab" read -r mode oid path actual_type permissions target_index; do
    launcher_safe_relative_path "$path" && launcher_validate_payload_parent "$payload" "$path" || {
      launcher_error "configured release contains an unsafe payload path: $path"
      return "$TRELLIS_EX_STATE"
    }
    full="$payload/$path"
    [ -e "$full" ] || [ -L "$full" ] || {
      launcher_error "configured release content is missing: $path"
      return "$TRELLIS_EX_STATE"
    }
    case "$mode" in
      120000)
        [ "$actual_type" = "symlink" ] || {
          launcher_error "configured release content has the wrong mode: $path"
          return "$TRELLIS_EX_STATE"
        }
        case "$target_index" in
          ''|*[!0-9]*)
            launcher_error "could not read configured release symlink: $path"
            return "$TRELLIS_EX_STATE"
            ;;
        esac
        [ -f "$actual_link_target_dir/$target_index" ] || {
          launcher_error "could not read configured release symlink: $path"
          return "$TRELLIS_EX_STATE"
        }
        printf '%s\n' "$actual_link_target_dir/$target_index" >> "$hash_paths"
        printf '%s\t%s\n' "$path" "$oid" >> "$hash_expected"
        ;;
      100644|100755)
        [ "$actual_type" = "regular" ] || {
          launcher_error "configured release content has the wrong mode: $path"
          return "$TRELLIS_EX_STATE"
        }
        actual_mode="$(launcher_mode_for_permissions "$permissions")" || {
          launcher_error "configured release content has an invalid type: $path"
          return "$TRELLIS_EX_STATE"
        }
        [ "$actual_mode" = "$mode" ] || {
          launcher_error "configured release content has the wrong mode: $path"
          return "$TRELLIS_EX_STATE"
        }
        launcher_permissions_not_writable "$permissions" || {
          launcher_error "configured release content is writable: $path"
          return "$TRELLIS_EX_STATE"
        }
        printf '%s\n' "$full" >> "$hash_paths"
        printf '%s\t%s\n' "$path" "$oid" >> "$hash_expected"
        ;;
      *)
        launcher_error "configured release record has an unsupported mode: $mode"
        return "$TRELLIS_EX_STATE"
        ;;
    esac
  done < "$manifest_metadata_rows"

  if [ -s "$hash_paths" ]; then
    git hash-object --no-filters --stdin-paths < "$hash_paths" > "$hash_actual" || {
      launcher_error "could not hash configured release content"
      return "$TRELLIS_EX_STATE"
    }
    exec 3< "$hash_actual" || {
      launcher_error "could not read configured release hashes"
      return "$TRELLIS_EX_STATE"
    }
    while IFS="$tab" read -r path oid; do
      if ! IFS= read -r actual_oid <&3; then
        exec 3<&-
        launcher_error "could not hash configured release content: $path"
        return "$TRELLIS_EX_STATE"
      fi
      [ "$actual_oid" = "$oid" ] || {
        exec 3<&-
        launcher_error "configured release content has changed: $path"
        return "$TRELLIS_EX_STATE"
      }
    done < "$hash_expected"
    if IFS= read -r entry <&3; then
      exec 3<&-
      launcher_error "could not hash configured release content"
      return "$TRELLIS_EX_STATE"
    fi
    exec 3<&-
  fi

  while IFS="$tab" read -r actual_type path permissions; do
    [ "$actual_type" = "directory" ] || continue
    launcher_permissions_not_writable "$permissions" || {
      launcher_error "configured release directory is writable: $path"
      return "$TRELLIS_EX_STATE"
    }
  done < "$actual_metadata_typed_rows"

  cli="$payload/scripts/trellis"
  [ ! -L "$cli" ] && [ -f "$cli" ] && [ -x "$cli" ] || {
    launcher_error "configured release CLI is missing or not executable: $cli"
    return "$TRELLIS_EX_STATE"
  }
  printf '%s\n' "$cli"
)

# The one pre-active command is intentionally implemented here rather than in
# a mutable checkout.  It creates the first immutable payload that the normal
# launcher path will subsequently snapshot and execute.
launcher_bootstrap_remote_is_safe() {
  local remote="${1:-}"
  [ -n "$remote" ] || return 1
  case "$remote" in
    *$'\t'*|*$'\n'*|*$'\r'*) return 1 ;;
  esac
  return 0
}

# Transport allowlist for the one place a release remote is actually dialled.
# Control-character screening says nothing about authenticity: `http://` and
# `git://` are unauthenticated and on git's default protocol.allow list, so an
# on-path attacker could serve an annotated tag whose payload this installer
# would then seal read-only and execute. Refuse them by construction.
#
# Deliberately NOT paired with GIT_PROTOCOL_FROM_USER=0: git classifies a plain
# local path as the `file` transport, whose default protocol.file.allow is
# `user`, so setting it would break local-path release remotes — the form the
# install flow and every release fixture use.
launcher_bootstrap_remote_transport_is_allowed() {
  local remote="${1:-}"
  case "$remote" in
    https://*|ssh://*|git+ssh://*|file://*) return 0 ;;
    # Any other scheme, including http://, git://, ftp:// and rsync://.
    *://*) return 1 ;;
    # `ext::` and friends hand git an arbitrary command as a transport.
    *::*) return 1 ;;
    /*) return 0 ;;
    # scp-like `user@host:path`, which git resolves over ssh.
    *@*:*) return 0 ;;
    *) return 1 ;;
  esac
}

launcher_atomic_publish_no_replace() {
  local source="${1:-}" destination="${2:-}" python_bin rc
  launcher_absolute_path_is_clean "$source" &&
    launcher_absolute_path_is_clean "$destination" || return "$TRELLIS_EX_USAGE"
  command -v python3 >/dev/null 2>&1 || {
    launcher_error "python3 is required for kernel-enforced immutable release publication"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  python_bin="$(command -v python3)" || return "$TRELLIS_EX_UNAVAILABLE"

  "$python_bin" -I - "$source" "$destination" <<'PY'
import ctypes
import errno
import os
import platform
import sys

source, destination = sys.argv[1:3]
libc = ctypes.CDLL(None, use_errno=True)
source = source.encode("utf-8")
destination = destination.encode("utf-8")

def call(function, *args):
    ctypes.set_errno(0)
    result = function(*args)
    if result != 0:
        error_number = ctypes.get_errno() or errno.EIO
        raise OSError(error_number, os.strerror(error_number))

def rename_no_replace():
    if sys.platform == "darwin":
        function = getattr(libc, "renameatx_np", None)
        if function is None:
            raise OSError(errno.ENOSYS, "renameatx_np is unavailable")
        function.argtypes = [
            ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint
        ]
        function.restype = ctypes.c_int
        call(function, -2, source, -2, destination, 0x00000004)
        return

    if sys.platform.startswith("linux"):
        function = getattr(libc, "renameat2", None)
        if function is not None:
            function.argtypes = [
                ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint
            ]
            function.restype = ctypes.c_int
            call(function, -100, source, -100, destination, 0x00000001)
            return

        syscall_numbers = {
            "x86_64": 316,
            "amd64": 316,
            "aarch64": 276,
            "arm64": 276,
            "i386": 353,
            "i686": 353,
        }
        syscall_number = syscall_numbers.get(platform.machine().lower())
        if syscall_number is None:
            raise OSError(errno.ENOSYS, "renameat2 syscall is unavailable")
        function = libc.syscall
        function.restype = ctypes.c_long
        call(
            function,
            ctypes.c_long(syscall_number),
            ctypes.c_int(-100),
            ctypes.c_char_p(source),
            ctypes.c_int(-100),
            ctypes.c_char_p(destination),
            ctypes.c_uint(0x00000001),
        )
        return

    raise OSError(errno.ENOSYS, "kernel atomic rename is unavailable")

try:
    rename_no_replace()
except OSError as error:
    if error.errno in (errno.EEXIST, errno.ENOTEMPTY, errno.ENOENT):
        sys.exit(17)
    if error.errno in (
        errno.ENOSYS,
        errno.EINVAL,
        errno.EOPNOTSUPP,
        getattr(errno, "ENOTSUP", errno.EOPNOTSUPP),
    ):
        sys.exit(18)
    sys.exit(19)
PY
  rc=$?
  case "$rc" in
    0) return 0 ;;
    17) return "$TRELLIS_EX_CONFLICT" ;;
    18)
      launcher_error "kernel does not support atomic no-replace release publication"
      return "$TRELLIS_EX_UNAVAILABLE"
      ;;
    *)
      launcher_error "kernel atomic release publication failed"
      return "$TRELLIS_EX_UNAVAILABLE"
      ;;
  esac
}

launcher_bootstrap_release_install() (
  set +e
  local home="${1:-}" config="${2:-}" releases="${3:-}" configured_version="${4:-}"
  local command subcommand version remote="" configured_remote=""
  local target lock="" stage="" payload="" work="" repo="" tree_raw="" manifest_tsv=""
  local tag commit version_blob expected_version_blob entry mode type oid path ssh_auth_sock rc

  shift 4
  command="${1:-}"
  subcommand="${2:-}"
  version="${3:-}"
  if [ "$command" != release ] || [ "$subcommand" != install ] || [ -z "$version" ]; then
    launcher_error "configured active CLI release is not installed; only 'trellis release install $configured_version [--remote URL]' is available"
    return "$TRELLIS_EX_USAGE"
  fi
  shift 3
  case "$#" in
    0) ;;
    2)
      [ "$1" = --remote ] || {
        launcher_error "pre-active release install accepts only --remote URL"
        return "$TRELLIS_EX_USAGE"
      }
      remote="$2"
      ;;
    *)
      launcher_error "pre-active release install accepts only --remote URL"
      return "$TRELLIS_EX_USAGE"
      ;;
  esac

  [ "$version" = "$configured_version" ] || {
    launcher_error "pre-active release install must name configured active_cli_release: $configured_version"
    return "$TRELLIS_EX_USAGE"
  }
  launcher_bootstrap_remote_is_safe "$remote" || [ -z "$remote" ] || {
    launcher_error "pre-active release remote is invalid"
    return "$TRELLIS_EX_USAGE"
  }
  configured_remote="$(jq -r '.release_remote' "$config" 2>/dev/null)" ||
    return "$TRELLIS_EX_STATE"
  if [ -z "$remote" ]; then
    remote="$configured_remote"
  fi
  launcher_bootstrap_remote_is_safe "$remote" || {
    launcher_error "configured release remote is invalid"
    return "$TRELLIS_EX_STATE"
  }
  command -v tar >/dev/null 2>&1 || {
    launcher_error "tar is required to install immutable releases"
    return "$TRELLIS_EX_UNAVAILABLE"
  }

  target="$releases/$version"
  lock="$releases/$version.lock"
  cleanup_bootstrap_install() {
    if [ -n "${stage:-}" ] && [ -d "$stage" ] && [ ! -L "$stage" ]; then
      find "$stage" -depth -type d -exec chmod u+w {} \; >/dev/null 2>&1
      rm -rf "$stage"
    fi
    [ -n "${work:-}" ] && [ -d "$work" ] && [ ! -L "$work" ] && rm -rf "$work"
    [ -n "${lock:-}" ] && [ -d "$lock" ] && [ ! -L "$lock" ] && rmdir "$lock" >/dev/null 2>&1
  }
  trap cleanup_bootstrap_install EXIT HUP INT TERM

  [ ! -e "$target" ] && [ ! -L "$target" ] || {
    launcher_error "configured active CLI release is already installed: $version"
    return "$TRELLIS_EX_CONFLICT"
  }
  if ! mkdir "$lock" 2>/dev/null; then
    if [ -e "$lock" ] || [ -L "$lock" ]; then
      launcher_error "release install is locked or already in progress: $version"
      return "$TRELLIS_EX_CONFLICT"
    fi
    launcher_error "could not create release install lock: $version"
    return "$TRELLIS_EX_UNAVAILABLE"
  fi
  chmod 700 "$lock" || {
    launcher_error "could not secure release install lock"
    return "$TRELLIS_EX_UNAVAILABLE"
  }

  stage="$(mktemp -d "$releases/.tmp.$version.stage.XXXXXX")" || {
    launcher_error "could not create immutable release staging directory"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  [ "${stage%/*}" = "$releases" ] &&
    [ ! -L "$stage" ] &&
    [ "$(launcher_real_directory "$stage")" = "$stage" ] || {
    launcher_error "immutable release staging directory is unsafe"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  chmod 700 "$stage" || {
    launcher_error "could not secure immutable release staging directory"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  payload="$stage/payload"
  mkdir "$payload" && chmod 700 "$payload" || {
    launcher_error "could not secure immutable release staging payload"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  work="$(mktemp -d "$releases/.tmp.$version.fetch.XXXXXX")" || {
    launcher_error "could not create immutable release fetch directory"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  [ "${work%/*}" = "$releases" ] &&
    [ ! -L "$work" ] &&
    [ "$(launcher_real_directory "$work")" = "$work" ] || {
    launcher_error "immutable release fetch directory is unsafe"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  chmod 700 "$work" || {
    launcher_error "could not secure immutable release fetch directory"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  repo="$work/repo"
  ssh_auth_sock="$(launcher_verified_ssh_auth_sock)"
  launcher_bootstrap_git() {
    if [ -n "$ssh_auth_sock" ]; then
      SSH_AUTH_SOCK="$ssh_auth_sock" \
        GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 \
        git "$@"
    else
      GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 \
        git "$@"
    fi
  }

  launcher_bootstrap_git init -q "$repo" || {
    launcher_error "could not initialize immutable release fetch repository"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  tag="v$version"
  launcher_bootstrap_remote_transport_is_allowed "$remote" || {
    launcher_error "release remote uses a transport that cannot authenticate its origin: $remote"
    return "$TRELLIS_EX_USAGE"
  }
  launcher_bootstrap_git -C "$repo" fetch -q -- "$remote" "refs/tags/$tag:refs/tags/$tag"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    launcher_error "could not fetch annotated tag $tag from configured release remote"
    return "$TRELLIS_EX_UNAVAILABLE"
  fi
  [ "$(launcher_bootstrap_git -C "$repo" cat-file -t "refs/tags/$tag" 2>/dev/null)" = tag ] || {
    launcher_error "release ref is not an annotated tag: $tag"
    return "$TRELLIS_EX_STATE"
  }
  commit="$(launcher_bootstrap_git -C "$repo" rev-list -n 1 "$tag^{commit}" 2>/dev/null)"
  case "$commit" in
    ''|*[!0-9a-f]*)
      launcher_error "annotated tag does not resolve to a commit: $tag"
      return "$TRELLIS_EX_STATE"
      ;;
  esac
  [ "${#commit}" -eq 40 ] || {
    launcher_error "annotated tag does not resolve to a commit: $tag"
    return "$TRELLIS_EX_STATE"
  }
  version_blob="$work/VERSION.actual"
  expected_version_blob="$work/VERSION.expected"
  launcher_bootstrap_git -C "$repo" show "$commit:core-rules/VERSION" > "$version_blob" 2>/dev/null || {
    launcher_error "core-rules/VERSION is missing for $tag"
    return "$TRELLIS_EX_STATE"
  }
  printf '%s\n' "$version" > "$expected_version_blob"
  cmp -s "$expected_version_blob" "$version_blob" || {
    launcher_error "core-rules/VERSION mismatch for $tag: expected exact bytes for $version"
    return "$TRELLIS_EX_STATE"
  }

  tree_raw="$work/tree.raw"
  manifest_tsv="$work/tree.tsv"
  launcher_bootstrap_git -C "$repo" ls-tree -rz -r "$commit" > "$tree_raw" || {
    launcher_error "could not enumerate immutable release tree"
    return "$TRELLIS_EX_STATE"
  }
  : > "$manifest_tsv"
  while IFS= read -r -d '' entry; do
    mode="${entry%% *}"
    entry="${entry#* }"
    type="${entry%% *}"
    entry="${entry#* }"
    oid="${entry%%	*}"
    path="${entry#*	}"
    case "$mode" in 100644|100755|120000) ;; *)
      launcher_error "immutable release tree has an unsupported mode: $mode"
      return "$TRELLIS_EX_STATE"
      ;;
    esac
    [ "$type" = blob ] || {
      launcher_error "immutable release tree has an unsupported entry type: $path"
      return "$TRELLIS_EX_STATE"
    }
    launcher_safe_relative_path "$path" && case "$path" in
      *$'\t'*|*$'\n'*|*$'\r'*) false ;;
      *) true ;;
    esac || {
      launcher_error "immutable release tree has an unsafe path"
      return "$TRELLIS_EX_STATE"
    }
    case "$oid" in
      ''|*[!0-9a-f]*)
        launcher_error "immutable release tree has an invalid object ID"
        return "$TRELLIS_EX_STATE"
        ;;
    esac
    [ "${#oid}" -eq 40 ] || {
      launcher_error "immutable release tree has an invalid object ID"
      return "$TRELLIS_EX_STATE"
    }
    printf '%s\t%s\t%s\n' "$mode" "$oid" "$path" >> "$manifest_tsv" || {
      launcher_error "could not record immutable release tree"
      return "$TRELLIS_EX_UNAVAILABLE"
    }
  done < "$tree_raw"
  [ -s "$manifest_tsv" ] || {
    launcher_error "immutable release tree is empty: $tag"
    return "$TRELLIS_EX_STATE"
  }

  set -o pipefail
  launcher_bootstrap_git -C "$repo" archive "$commit" | tar -x -f - -C "$payload"
  rc=$?
  set +o pipefail
  [ "$rc" -eq 0 ] || {
    launcher_error "could not extract immutable release tree: $tag"
    return "$TRELLIS_EX_STATE"
  }
  jq -Rn \
    --arg version "$version" \
    --arg tag "$tag" \
    --arg commit "$commit" \
    --arg remote "$remote" \
    '{
      schema_version: 1,
      version: $version,
      tag: $tag,
      commit: $commit,
      remote: $remote,
      tree: [
        inputs
        | select(length > 0)
        | split("\t")
        | {mode: .[0], oid: .[1], path: .[2]}
      ]
    }' < "$manifest_tsv" > "$stage/release.json" || {
      launcher_error "could not write immutable release record"
      return "$TRELLIS_EX_UNAVAILABLE"
    }

  find "$payload" -type f -exec chmod a-w {} \; &&
    chmod a-w "$stage/release.json" &&
    find "$payload" -type d -exec chmod a-w {} \; &&
    chmod a-w "$stage" || {
      launcher_error "could not seal immutable release staging payload"
      return "$TRELLIS_EX_UNAVAILABLE"
    }
  launcher_verify_release "$stage" "$version" >/dev/null || return "$?"

  [ ! -e "$target" ] && [ ! -L "$target" ] || {
    launcher_error "release appeared during install, refusing overwrite: $version"
    return "$TRELLIS_EX_CONFLICT"
  }
  launcher_atomic_publish_no_replace "$stage" "$target"
  rc=$?
  case "$rc" in
    0) ;;
    "$TRELLIS_EX_CONFLICT")
      launcher_error "release appeared during install, refusing overwrite: $version"
      return "$TRELLIS_EX_CONFLICT"
      ;;
    *) return "$rc" ;;
  esac
  stage=""
  launcher_verify_release "$target" "$version" >/dev/null || return "$?"
  rm -rf "$work"
  work=""
  if ! rmdir "$lock"; then
    launcher_error "could not release immutable release install lock"
    return "$TRELLIS_EX_UNAVAILABLE"
  fi
  lock=""
  trap - EXIT HUP INT TERM
  printf '%s\n' "$target"
)

# The launcher cannot source release-store.sh before it has frozen an installed
# payload, so it carries the same descriptor-relative snapshot boundary here.
launcher_release_json_sha256_no_follow() {
  local releases="${1:-}" entry="${2:-}" python_bin
  launcher_absolute_path_is_clean "$releases" || return "$TRELLIS_EX_USAGE"
  case "$entry" in
    ''|.|..|*/*|*$'\t'*|*$'\n'*|*$'\r'*) return "$TRELLIS_EX_USAGE" ;;
  esac
  command -v python3 >/dev/null 2>&1 || {
    launcher_error "python3 with descriptor-relative snapshot support is required"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  python_bin="$(command -v python3)" || return "$TRELLIS_EX_UNAVAILABLE"

  "$python_bin" -I - "$releases" "$entry" <<'PY'
import hashlib
import os
import stat
import sys

releases, entry = sys.argv[1:3]
O_DIRECTORY = getattr(os, "O_DIRECTORY", 0)
O_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)


def fail(code, message):
    sys.stderr.write("trellis: %s\n" % message)
    raise SystemExit(code)


def unavailable(message):
    fail(5, message)


def state(message):
    fail(4, message)


def identity(value):
    return (value.st_dev, value.st_ino)


def fingerprint(value):
    return (
        value.st_dev,
        value.st_ino,
        value.st_mode,
        value.st_size,
        getattr(value, "st_mtime_ns", int(value.st_mtime * 1000000000)),
        getattr(value, "st_ctime_ns", int(value.st_ctime * 1000000000)),
    )


if not O_DIRECTORY or not O_NOFOLLOW:
    unavailable("descriptor-relative no-follow snapshot support is unavailable")

releases_fd = None
release_fd = None
record_fd = None
try:
    releases_fd = os.open(releases, os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    if not stat.S_ISDIR(os.fstat(releases_fd).st_mode):
        state("release snapshot store is not a directory")
    before_release = os.stat(entry, dir_fd=releases_fd, follow_symlinks=False)
    if not stat.S_ISDIR(before_release.st_mode):
        state("release snapshot source is not a real directory")
    release_fd = os.open(
        entry,
        os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW,
        dir_fd=releases_fd,
    )
    opened_release = os.fstat(release_fd)
    after_release = os.stat(entry, dir_fd=releases_fd, follow_symlinks=False)
    if identity(before_release) != identity(opened_release) or identity(after_release) != identity(opened_release):
        state("release snapshot source changed while opening")
    before_record = os.stat("release.json", dir_fd=release_fd, follow_symlinks=False)
    if not stat.S_ISREG(before_record.st_mode):
        state("release snapshot record is not a regular file")
    record_fd = os.open(
        "release.json",
        os.O_RDONLY | O_NOFOLLOW,
        dir_fd=release_fd,
    )
    opened_record = os.fstat(record_fd)
    if not stat.S_ISREG(opened_record.st_mode) or identity(before_record) != identity(opened_record):
        state("release snapshot record changed while opening")
    digest = hashlib.sha256()
    while True:
        chunk = os.read(record_fd, 1024 * 1024)
        if not chunk:
            break
        digest.update(chunk)
    after_record = os.stat("release.json", dir_fd=release_fd, follow_symlinks=False)
    final_record = os.fstat(record_fd)
    if fingerprint(before_record) != fingerprint(after_record) or fingerprint(before_record) != fingerprint(final_record):
        state("release snapshot record changed while hashing")
    sys.stdout.write(digest.hexdigest() + "\n")
except (AttributeError, NotImplementedError):
    unavailable("descriptor-relative no-follow snapshot support is unavailable")
except OSError as error:
    state("could not hash release snapshot record without following links: %s" % error)
finally:
    if record_fd is not None:
        os.close(record_fd)
    if release_fd is not None:
        os.close(release_fd)
    if releases_fd is not None:
        os.close(releases_fd)
PY
}

# Pinned copy of `trellis_home_snapshot_payload_matches` (scripts/lib/
# trellis-home.sh). Byte-identical by contract — scripts/tests/
# release-snapshot-predicate.bats compares the extracted bodies. The launcher
# cannot source the library here for the same reason it carries its own
# verification logic: this runs while it is still deciding which payload may
# execute at all.
launcher_snapshot_payload_matches() {
  local home="$1" payload="$2" version="$3" snapshot_root snapshot_base rest suffix
  [ "$payload" = "$home/releases/$version/payload" ] && return 0
  snapshot_root="${payload%/payload}"
  [ "$snapshot_root" != "$payload" ] || return 1
  snapshot_base="${snapshot_root##*/}"
  if [ "${snapshot_root%/*}" = "$home/releases/.exec" ]; then
    suffix="${snapshot_base#"$version"-}"
    [ "$suffix" != "$snapshot_base" ] && [ "${#suffix}" -eq 64 ] || return 1
    case "$suffix" in
      *[!0-9a-f]*) return 1 ;;
    esac
    return 0
  fi
  [ "${snapshot_root%/*}" = "$home/releases" ] || return 1
  rest="${snapshot_base#.tmp.}"
  [ "$rest" != "$snapshot_base" ] || return 1
  suffix="${rest#"$version".exec.}"
  [ "$suffix" != "$rest" ] || return 1
  case "$suffix" in
    ""|*[!A-Za-z0-9]*) return 1 ;;
  esac
  return 0
}

# Is $2 a safe per-run execution-snapshot directory name inside release store $1
# for release $3? Delegates the parse to the pinned predicate above so the
# launcher and the library answer the delimiter-exact question the same way. The
# earlier form took the name alone and stripped the LAST `.exec.` greedily,
# which accepts `.tmp.<other-version>.exec.<n>.exec.<suffix>` — a snapshot
# belonging to a different release — under any version whose name is a prefix.
launcher_snapshot_name_is_safe() {
  local releases="${1:-}" name="${2:-}" version="${3:-}"
  case "$name" in
    .tmp.*) ;;
    *) return 1 ;;
  esac
  launcher_snapshot_payload_matches \
    "${releases%/releases}" "$releases/$name/payload" "$version"
}

# Is $2 a safe name for a work directory of release $3's persistent execution
# snapshot, inside $1/.exec ($1 being the release store)? Work directories (a
# snapshot being built, or a rejected one moved aside) are
# `.tmp.<version>-<digest>.<s>` with an alphanumeric suffix: the final snapshot
# name with a `.tmp.` prefix and a suffix. The final name is parsed by the
# pinned predicate above; `.tmp.1.2.3-rc-<digest>.<s>` is not a work directory
# of release 1.2.3.
launcher_exec_work_name_is_safe() {
  local releases="${1:-}" name="${2:-}" version="${3:-}" rest suffix
  case "$name" in
    .tmp.*) ;;
    *) return 1 ;;
  esac
  rest="${name#.tmp.}"
  suffix="${rest##*.}"
  case "$suffix" in
    ""|*[!A-Za-z0-9]*) return 1 ;;
  esac
  launcher_snapshot_payload_matches \
    "${releases%/releases}" "$releases/.exec/${rest%."$suffix"}/payload" "$version"
}

# Pinned copies of `trellis_process_birth_python` and `trellis_process_birth`
# (scripts/lib/trellis-home.sh — the normative definitions and the reason the
# Darwin reader exists at all). Byte-identical by contract once the name prefix
# is applied; scripts/tests/process-birth.bats compares the extracted bodies.
# The launcher is copied verbatim to a user-owned executable and, by
# design, never depends on a source checkout for the logic it runs while it
# is still deciding which payload may execute at all — the same reason
# launcher_snapshot_payload_matches above is a copy.
launcher_process_birth_python() {
  cat <<'TRELLIS_PROCESS_BIRTH_PY'
import ctypes
import sys
import time

# proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sizeof info) fills `struct
# proc_bsdinfo` (<sys/proc_info.h>) and returns the number of bytes written:
#
#   uint32_t pbi_flags, pbi_status, pbi_xstatus, pbi_pid, pbi_ppid,
#            pbi_uid, pbi_gid, pbi_ruid, pbi_rgid, pbi_svuid, pbi_svgid, rfu_1;
#   char     pbi_comm[MAXCOMLEN];      /* 16 */
#   char     pbi_name[2 * MAXCOMLEN];  /* 32 */
#   uint32_t pbi_nfiles, pbi_pgid, pbi_pjobc, e_tdev, e_tpgid;
#   int32_t  pbi_nice;
#   uint64_t pbi_start_tvsec, pbi_start_tvusec;
#
# Only pbi_pid (head[3]) and pbi_start_tvsec are read; the rest is layout.
PROC_PIDTBSDINFO = 3
ESRCH = 3


class ProcBsdInfo(ctypes.Structure):
    _fields_ = [
        ("head", ctypes.c_uint32 * 12),
        ("pbi_comm", ctypes.c_char * 16),
        ("pbi_name", ctypes.c_char * 32),
        ("tail", ctypes.c_uint32 * 5),
        ("pbi_nice", ctypes.c_int32),
        ("pbi_start_tvsec", ctypes.c_uint64),
        ("pbi_start_tvusec", ctypes.c_uint64),
    ]


if len(sys.argv) != 2 or not sys.argv[1].isdigit():
    raise SystemExit(2)
pid = int(sys.argv[1])
# Reject a non-canonical spelling as well as an out-of-range value: the pid
# crosses into C as a signed int, and "007" is not the pid any record stored.
if str(pid) != sys.argv[1] or pid < 1 or pid > 2147483647:
    raise SystemExit(2)

try:
    libproc = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
    proc_pidinfo = libproc.proc_pidinfo
except (OSError, AttributeError):
    raise SystemExit(1)
proc_pidinfo.argtypes = [
    ctypes.c_int,
    ctypes.c_int,
    ctypes.c_uint64,
    ctypes.POINTER(ProcBsdInfo),
    ctypes.c_int,
]
proc_pidinfo.restype = ctypes.c_int

info = ProcBsdInfo()
ctypes.set_errno(0)
written = proc_pidinfo(
    pid, PROC_PIDTBSDINFO, 0, ctypes.byref(info), ctypes.sizeof(info)
)
saved_errno = ctypes.get_errno()
# A short write is a failure, never a partially trusted record. ESRCH is the
# only errno that means "gone"; EPERM and an unsupported flavour are
# indeterminate and must not be reported as death.
if written != ctypes.sizeof(info):
    raise SystemExit(3 if saved_errno == ESRCH else 1)
if info.head[3] != pid:
    raise SystemExit(1)
if info.pbi_start_tvsec < 1:
    raise SystemExit(1)
try:
    token = time.strftime(
        "%a %b %e %H:%M:%S %Y", time.localtime(info.pbi_start_tvsec)
    )
except (OSError, OverflowError, ValueError):
    raise SystemExit(1)
# `ps -o lstart=` emits exactly 28 columns and a newline; anything else is not
# the schema every stored owner record was written in.
if not token or len(token) > 28:
    raise SystemExit(1)
sys.stdout.write(token.ljust(28) + "\n")
TRELLIS_PROCESS_BIRTH_PY
}

# launcher_process_birth <pid>
#
# The process-birth token for PID: `LC_ALL=C ps -p PID -o lstart=` wherever ps
# runs, and the libproc reader above on Darwin. Both emit the same 28-column
# localtime string, so the stored `process_birth` schema is unchanged and a
# record written by either reader compares equal to one read by the other.
#
# Status: 0 with the token on stdout, 2 for a malformed or out-of-range pid, 3
# when the Darwin reader reports ESRCH, 1 for every other failure. Callers must
# keep mapping EVERY nonzero status to "indeterminate": a birth read that fails
# after kill(0) reported the process live has not proved it dead and must never
# authorize cleanup.
launcher_process_birth() {
  local pid program
  pid="${1:-}"
  case "$pid" in
    ""|*[!0-9]*|0*) return 2 ;;
  esac
  [ "$pid" -le 2147483647 ] || return 2
  if [ "$(uname -s 2>/dev/null)" = Darwin ]; then
    command -v python3 >/dev/null 2>&1 || return 1
    program="$(launcher_process_birth_python)" || return 1
    /usr/bin/env LC_ALL=C python3 -I -c "$program" "$pid" 2>/dev/null || return "$?"
    return 0
  fi
  /usr/bin/env LC_ALL=C ps -p "$pid" -o lstart= 2>/dev/null || return 1
  return 0
}

# An execution snapshot is owned by the long-lived launcher shell, rather than
# by the short-lived command-substitution process that creates it. Bash 3.2
# keeps $$ bound to that long-lived shell across both subshell forms.
launcher_write_snapshot_owner() {
  local snapshot="${1:-}" owner owner_pid owner_birth owner_json python_bin
  [ "$#" -eq 1 ] || {
    launcher_error "snapshot owner requires SNAPSHOT_PATH"
    return "$TRELLIS_EX_USAGE"
  }
  launcher_absolute_path_is_clean "$snapshot" || {
    launcher_error "snapshot owner path is unsafe: $snapshot"
    return "$TRELLIS_EX_USAGE"
  }
  owner="${snapshot}.owner.json"
  owner_pid="$$"
  case "$owner_pid" in
    ''|*[!0-9]*)
      launcher_error "snapshot owner process id is invalid"
      return "$TRELLIS_EX_UNAVAILABLE"
      ;;
  esac
  [ "$owner_pid" -gt 0 ] || {
    launcher_error "snapshot owner process id is invalid"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  owner_birth="$(launcher_process_birth "$owner_pid")" || {
    launcher_error "could not determine snapshot owner process birth"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  [ -n "$owner_birth" ] || {
    launcher_error "could not determine snapshot owner process birth"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  command -v jq >/dev/null 2>&1 || {
    launcher_error "jq is required to write snapshot owner metadata"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  owner_json="$(jq -cn --argjson pid "$owner_pid" --arg process_birth "$owner_birth" \
    '{schema_version:1,pid:$pid,process_birth:$process_birth}')" || {
    launcher_error "could not encode snapshot owner metadata"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  [ -n "$owner_json" ] || {
    launcher_error "could not encode snapshot owner metadata"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  command -v python3 >/dev/null 2>&1 || {
    launcher_error "python3 with no-follow create support is required for snapshot owner metadata"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  python_bin="$(command -v python3)" || return "$TRELLIS_EX_UNAVAILABLE"
  if ! "$python_bin" -I - "$owner" "$owner_json" 2>/dev/null <<'PY'
import os
import sys

path, payload = sys.argv[1:3]
no_follow = getattr(os, "O_NOFOLLOW", 0)
if not no_follow:
    raise SystemExit(1)
fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | no_follow, 0o600)
try:
    data = (payload + "\n").encode("utf-8")
    while data:
        written = os.write(fd, data)
        if written <= 0:
            raise OSError("short owner metadata write")
        data = data[written:]
    os.fsync(fd)
finally:
    os.close(fd)
PY
  then
    launcher_error "could not create snapshot owner metadata: $owner"
    return "$TRELLIS_EX_UNAVAILABLE"
  fi
}

# Recover snapshot work directories created by this shell if a command
# substitution returned between creation and its own cleanup. Most runs own
# none, and they return before spending a process-birth read on the question.
launcher_remove_owned_snapshots() {
  local releases="${1:-}" version="${2:-}" owner owner_pid owner_birth snapshot owner_rc rc=0 found=""
  [ "$#" -eq 2 ] || return "$TRELLIS_EX_USAGE"
  launcher_absolute_path_is_clean "$releases" || return "$TRELLIS_EX_USAGE"
  case "$version" in
    ''|*/*|*$'\t'*|*$'\n'*|*$'\r'*) return "$TRELLIS_EX_USAGE" ;;
  esac
  for owner in "$releases/.tmp.$version.exec."*.owner.json "$releases/.exec/.tmp.$version-"*.owner.json; do
    if [ -e "$owner" ] || [ -L "$owner" ]; then
      found=1
      break
    fi
  done
  [ -n "$found" ] || return 0
  owner_pid="$$"
  case "$owner_pid" in
    ''|*[!0-9]*) return "$TRELLIS_EX_UNAVAILABLE" ;;
  esac
  [ "$owner_pid" -gt 0 ] || return "$TRELLIS_EX_UNAVAILABLE"
  owner_birth="$(launcher_process_birth "$owner_pid")" || return "$TRELLIS_EX_UNAVAILABLE"
  [ -n "$owner_birth" ] || return "$TRELLIS_EX_UNAVAILABLE"
  command -v jq >/dev/null 2>&1 || return "$TRELLIS_EX_UNAVAILABLE"
  for owner in "$releases/.tmp.$version.exec."*.owner.json "$releases/.exec/.tmp.$version-"*.owner.json; do
    [ -e "$owner" ] || [ -L "$owner" ] || continue
    if [ -L "$owner" ] || [ ! -f "$owner" ]; then
      launcher_error "snapshot owner path is not a regular file: $owner"
      rc="$TRELLIS_EX_STATE"
      continue
    fi
    if ! jq -e --argjson pid "$owner_pid" --arg process_birth "$owner_birth" '
      type == "object"
      and (keys | sort) == ["pid","process_birth","schema_version"]
      and .schema_version == 1
      and .pid == $pid
      and .process_birth == $process_birth
    ' "$owner" >/dev/null 2>&1; then
      continue
    fi
    snapshot="${owner%.owner.json}"
    if [ "${snapshot%/*}" = "$releases" ]; then
      launcher_snapshot_name_is_safe "$releases" "${snapshot##*/}" "$version" || continue
    else
      launcher_exec_work_name_is_safe "$releases" "${snapshot##*/}" "$version" || continue
    fi
    if launcher_remove_snapshot "$releases" "$snapshot" "$version" >/dev/null 2>&1; then
      :
    else
      owner_rc=$?
      if [ "$owner_rc" -gt "$rc" ]; then
        rc="$owner_rc"
      fi
    fi
  done
  return "$rc"
}

launcher_copy_snapshot_no_follow() {
  local releases="${1:-}" version="${2:-}" snapshot_base="${3:-}" digest="${4:-}" python_bin store
  launcher_absolute_path_is_clean "$releases" || return "$TRELLIS_EX_USAGE"
  case "$digest" in
    ''|*[!0-9a-f]*) return "$TRELLIS_EX_USAGE" ;;
  esac
  [ "${#digest}" -eq 64 ] || return "$TRELLIS_EX_USAGE"
  if launcher_snapshot_name_is_safe "$releases" "$snapshot_base" "$version"; then
    store=""
  elif launcher_exec_work_name_is_safe "$releases" "$snapshot_base" "$version"; then
    case "$snapshot_base" in
      ".tmp.$version-$digest."*) store=.exec ;;
      *) return "$TRELLIS_EX_USAGE" ;;
    esac
  else
    return "$TRELLIS_EX_USAGE"
  fi
  command -v python3 >/dev/null 2>&1 || {
    launcher_error "python3 with descriptor-relative snapshot support is required"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  python_bin="$(command -v python3)" || return "$TRELLIS_EX_UNAVAILABLE"

  "$python_bin" -I - "$releases" "$version" "$snapshot_base" "$digest" "$store" <<'PY'
import hashlib
import os
import stat
import sys

releases, version, snapshot_name, expected_digest, store = sys.argv[1:6]
O_DIRECTORY = getattr(os, "O_DIRECTORY", 0)
O_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)


def fail(code, message):
    sys.stderr.write("trellis: %s\n" % message)
    raise SystemExit(code)


def unavailable(message):
    fail(5, message)


def state(message):
    fail(4, message)


def identity(value):
    return (value.st_dev, value.st_ino)


def fingerprint(value):
    return (
        value.st_dev,
        value.st_ino,
        value.st_mode,
        value.st_size,
        getattr(value, "st_mtime_ns", int(value.st_mtime * 1000000000)),
        getattr(value, "st_ctime_ns", int(value.st_ctime * 1000000000)),
    )


def safe_name(name):
    return (
        name not in ("", ".", "..")
        and "/" not in name
        and "\x00" not in name
        and "\t" not in name
        and "\n" not in name
        and "\r" not in name
    )


def lstat_at(parent_fd, name, label):
    try:
        return os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    except (AttributeError, NotImplementedError):
        unavailable("descriptor-relative no-follow snapshot support is unavailable")
    except OSError as error:
        state("could not inspect %s without following links: %s" % (label, error))


def open_directory(parent_fd, name, label):
    before = lstat_at(parent_fd, name, label)
    if not stat.S_ISDIR(before.st_mode):
        state("%s is not a real directory" % label)
    try:
        descriptor = os.open(
            name,
            os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW,
            dir_fd=parent_fd,
        )
    except (AttributeError, NotImplementedError):
        unavailable("descriptor-relative no-follow snapshot support is unavailable")
    except OSError as error:
        state("could not open %s without following links: %s" % (label, error))
    opened = os.fstat(descriptor)
    after = lstat_at(parent_fd, name, label)
    if not stat.S_ISDIR(opened.st_mode) or identity(before) != identity(opened) or identity(after) != identity(opened):
        os.close(descriptor)
        state("%s changed while opening" % label)
    return descriptor


def open_regular(parent_fd, name, label):
    before = lstat_at(parent_fd, name, label)
    if not stat.S_ISREG(before.st_mode):
        state("%s is not a regular file" % label)
    try:
        descriptor = os.open(name, os.O_RDONLY | O_NOFOLLOW, dir_fd=parent_fd)
    except (AttributeError, NotImplementedError):
        unavailable("descriptor-relative no-follow snapshot support is unavailable")
    except OSError as error:
        state("could not open %s without following links: %s" % (label, error))
    opened = os.fstat(descriptor)
    if not stat.S_ISREG(opened.st_mode) or identity(before) != identity(opened):
        os.close(descriptor)
        state("%s changed while opening" % label)
    return descriptor, before


def write_all(descriptor, payload):
    offset = 0
    while offset < len(payload):
        written = os.write(descriptor, payload[offset:])
        if written <= 0:
            raise OSError("short snapshot write")
        offset += written


def copy_regular(source_parent, destination_parent, name, label):
    source_fd = None
    destination_fd = None
    try:
        source_fd, before = open_regular(source_parent, name, label)
        try:
            destination_fd = os.open(
                name,
                os.O_WRONLY | os.O_CREAT | os.O_EXCL | O_NOFOLLOW,
                0o600,
                dir_fd=destination_parent,
            )
        except FileExistsError:
            state("snapshot destination changed while copying %s" % label)
        except OSError as error:
            state("could not create snapshot content for %s: %s" % (label, error))
        while True:
            chunk = os.read(source_fd, 1024 * 1024)
            if not chunk:
                break
            write_all(destination_fd, chunk)
        os.fsync(destination_fd)
        os.fchmod(destination_fd, 0o700 if before.st_mode & 0o111 else 0o600)
        after = lstat_at(source_parent, name, label)
        final = os.fstat(source_fd)
        if fingerprint(before) != fingerprint(after) or fingerprint(before) != fingerprint(final):
            state("%s changed while snapshotting" % label)
    finally:
        if destination_fd is not None:
            os.close(destination_fd)
        if source_fd is not None:
            os.close(source_fd)


def copy_link(source_parent, destination_parent, name, label):
    before = lstat_at(source_parent, name, label)
    if not stat.S_ISLNK(before.st_mode):
        state("%s is not a symlink" % label)
    try:
        target = os.readlink(name, dir_fd=source_parent)
    except (AttributeError, NotImplementedError):
        unavailable("descriptor-relative no-follow snapshot support is unavailable")
    except OSError as error:
        state("could not read snapshot source link %s: %s" % (label, error))
    after = lstat_at(source_parent, name, label)
    if identity(before) != identity(after) or not stat.S_ISLNK(after.st_mode):
        state("%s changed while snapshotting" % label)
    try:
        os.symlink(target, name, dir_fd=destination_parent)
    except FileExistsError:
        state("snapshot destination changed while copying %s" % label)
    except OSError as error:
        state("could not create snapshot link for %s: %s" % (label, error))


def copy_tree(source_fd, destination_fd, label):
    try:
        names = sorted(os.listdir(source_fd))
    except OSError as error:
        state("could not enumerate snapshot source %s: %s" % (label, error))
    for name in names:
        if not safe_name(name):
            state("snapshot source contains an unsafe name")
        child_label = name if not label else label + "/" + name
        value = lstat_at(source_fd, name, child_label)
        if stat.S_ISDIR(value.st_mode):
            try:
                os.mkdir(name, 0o700, dir_fd=destination_fd)
            except FileExistsError:
                state("snapshot destination changed while creating %s" % child_label)
            except OSError as error:
                state("could not create snapshot directory %s: %s" % (child_label, error))
            child_source = None
            child_destination = None
            try:
                child_source = open_directory(source_fd, name, child_label)
                child_destination = open_directory(destination_fd, name, "snapshot " + child_label)
                copy_tree(child_source, child_destination, child_label)
            finally:
                if child_destination is not None:
                    os.close(child_destination)
                if child_source is not None:
                    os.close(child_source)
        elif stat.S_ISREG(value.st_mode):
            copy_regular(source_fd, destination_fd, name, child_label)
        elif stat.S_ISLNK(value.st_mode):
            copy_link(source_fd, destination_fd, name, child_label)
        else:
            state("snapshot source has unsupported content type: %s" % child_label)


def digest_regular(parent_fd, name, label):
    descriptor = None
    try:
        descriptor, before = open_regular(parent_fd, name, label)
        digest = hashlib.sha256()
        while True:
            chunk = os.read(descriptor, 1024 * 1024)
            if not chunk:
                break
            digest.update(chunk)
        after = lstat_at(parent_fd, name, label)
        final = os.fstat(descriptor)
        if fingerprint(before) != fingerprint(after) or fingerprint(before) != fingerprint(final):
            state("%s changed while hashing" % label)
        return digest.hexdigest()
    finally:
        if descriptor is not None:
            os.close(descriptor)


def fresh_names(directory_fd):
    # listdir(fd) duplicates the descriptor and can inherit its old EOF
    # cursor after the directory gains entries (Linux/Btrfs). Open a fresh
    # description relative to the pinned directory.
    scan_fd = os.open(".", os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW, dir_fd=directory_fd)
    try:
        return sorted(os.listdir(scan_fd))
    finally:
        os.close(scan_fd)


def seal_tree(directory_fd, label):
    try:
        names = fresh_names(directory_fd)
    except OSError as error:
        state("could not enumerate snapshot output %s: %s" % (label, error))
    for name in names:
        if not safe_name(name):
            state("snapshot output contains an unsafe name")
        child_label = name if not label else label + "/" + name
        value = lstat_at(directory_fd, name, "snapshot " + child_label)
        if stat.S_ISDIR(value.st_mode):
            child_fd = None
            try:
                child_fd = open_directory(directory_fd, name, "snapshot " + child_label)
                seal_tree(child_fd, child_label)
                os.fchmod(child_fd, 0o500)
            except OSError as error:
                state("could not seal snapshot directory %s: %s" % (child_label, error))
            finally:
                if child_fd is not None:
                    os.close(child_fd)
        elif stat.S_ISREG(value.st_mode):
            file_fd = None
            try:
                file_fd, opened = open_regular(directory_fd, name, "snapshot " + child_label)
                mode = 0o500 if opened.st_mode & 0o111 else 0o400
                os.fchmod(file_fd, mode)
            except OSError as error:
                state("could not seal snapshot content %s: %s" % (child_label, error))
            finally:
                if file_fd is not None:
                    os.close(file_fd)
        elif not stat.S_ISLNK(value.st_mode):
            state("snapshot output has unsupported content type: %s" % child_label)


if not O_DIRECTORY or not O_NOFOLLOW:
    unavailable("descriptor-relative no-follow snapshot support is unavailable")

releases_fd = None
exec_fd = None
source_fd = None
snapshot_fd = None
payload_source_fd = None
payload_snapshot_fd = None
try:
    try:
        releases_fd = os.open(releases, os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    except OSError as error:
        state("could not open release snapshot store without following links: %s" % error)
    if not stat.S_ISDIR(os.fstat(releases_fd).st_mode):
        state("release snapshot store is not a directory")
    source_fd = open_directory(releases_fd, version, "release snapshot source")
    if store:
        exec_fd = open_directory(releases_fd, store, "release execution snapshot store")
    snapshot_fd = open_directory(releases_fd if exec_fd is None else exec_fd, snapshot_name, "release snapshot destination")
    if os.listdir(snapshot_fd):
        state("release snapshot destination is not empty")
    if sorted(os.listdir(source_fd)) != ["payload", "release.json"]:
        state("release snapshot source has unexpected top-level content")
    copy_regular(source_fd, snapshot_fd, "release.json", "release.json")
    if digest_regular(snapshot_fd, "release.json", "snapshot release.json") != expected_digest:
        state("release snapshot record changed during copy")
    try:
        os.mkdir("payload", 0o700, dir_fd=snapshot_fd)
    except OSError as error:
        state("could not create snapshot payload directory: %s" % error)
    payload_source_fd = open_directory(source_fd, "payload", "release snapshot payload")
    payload_snapshot_fd = open_directory(snapshot_fd, "payload", "snapshot payload")
    copy_tree(payload_source_fd, payload_snapshot_fd, "payload")
    os.close(payload_snapshot_fd)
    payload_snapshot_fd = None
    os.close(payload_source_fd)
    payload_source_fd = None
    if fresh_names(source_fd) != ["payload", "release.json"]:
        state("release snapshot source changed while copying")
    seal_tree(snapshot_fd, "")
    os.fchmod(snapshot_fd, 0o500)
except (AttributeError, NotImplementedError):
    unavailable("descriptor-relative no-follow snapshot support is unavailable")
except OSError as error:
    state("could not copy release snapshot without following links: %s" % error)
finally:
    if payload_snapshot_fd is not None:
        os.close(payload_snapshot_fd)
    if payload_source_fd is not None:
        os.close(payload_source_fd)
    if snapshot_fd is not None:
        os.close(snapshot_fd)
    if exec_fd is not None:
        os.close(exec_fd)
    if source_fd is not None:
        os.close(source_fd)
    if releases_fd is not None:
        os.close(releases_fd)
PY
}


launcher_remove_snapshot() {
  local releases="${1:-}" snapshot="${2:-}" version="${3:-}" parent base owner python_bin rc
  [ "$#" -eq 3 ] || return "$TRELLIS_EX_USAGE"
  launcher_absolute_path_is_clean "$releases" &&
    launcher_absolute_path_is_clean "$snapshot" || return "$TRELLIS_EX_USAGE"
  parent="${snapshot%/*}"
  base="${snapshot##*/}"
  if [ "$parent" = "$releases" ]; then
    launcher_snapshot_name_is_safe "$releases" "$base" "$version" || return "$TRELLIS_EX_USAGE"
  else
    [ "$parent" = "$releases/.exec" ] &&
      launcher_exec_work_name_is_safe "$releases" "$base" "$version" || return "$TRELLIS_EX_USAGE"
  fi
  owner="${snapshot}.owner.json"
  if [ -e "$owner" ] || [ -L "$owner" ]; then
    [ ! -L "$owner" ] && [ -f "$owner" ] || {
      launcher_error "snapshot owner path is not a regular file: $owner"
      return "$TRELLIS_EX_STATE"
    }
  fi
  if [ ! -e "$snapshot" ] && [ ! -L "$snapshot" ] &&
     [ ! -e "$owner" ] && [ ! -L "$owner" ]; then
    return 0
  fi
  if [ -e "$snapshot" ] || [ -L "$snapshot" ]; then
    [ ! -L "$snapshot" ] && [ -d "$snapshot" ] || {
      launcher_error "release execution snapshot is not a real directory: $snapshot"
      return "$TRELLIS_EX_STATE"
    }
  fi
  command -v python3 >/dev/null 2>&1 || {
    launcher_error "python3 with descriptor-relative snapshot cleanup support is required"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  python_bin="$(command -v python3)" || return "$TRELLIS_EX_UNAVAILABLE"

  "$python_bin" -I - "$parent" "$base" "${base}.owner.json" <<'PY'
import errno
import os
import stat
import sys

releases, snapshot_name, owner_name = sys.argv[1:4]
O_DIRECTORY = getattr(os, "O_DIRECTORY", 0)
O_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)


def fail(code, message):
    sys.stderr.write("trellis: %s\n" % message)
    raise SystemExit(code)


def unavailable(message):
    fail(5, message)


def state(message):
    fail(4, message)


def identity(value):
    return (value.st_dev, value.st_ino)


def lstat_at(parent_fd, name, label):
    try:
        return os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    except (AttributeError, NotImplementedError):
        unavailable("descriptor-relative no-follow snapshot cleanup support is unavailable")
    except OSError as error:
        state("could not inspect %s without following links: %s" % (label, error))

def optional_lstat_at(parent_fd, name, label):
    try:
        return os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    except (AttributeError, NotImplementedError):
        unavailable("descriptor-relative no-follow snapshot cleanup support is unavailable")
    except OSError as error:
        if error.errno == errno.ENOENT:
            return None
        state("could not inspect %s without following links: %s" % (label, error))

def open_directory(parent_fd, name, label):
    before = lstat_at(parent_fd, name, label)
    if not stat.S_ISDIR(before.st_mode):
        state("%s is not a real directory" % label)
    try:
        descriptor = os.open(
            name,
            os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW,
            dir_fd=parent_fd,
        )
    except (AttributeError, NotImplementedError):
        unavailable("descriptor-relative no-follow snapshot cleanup support is unavailable")
    except OSError as error:
        state("could not open %s without following links: %s" % (label, error))
    opened = os.fstat(descriptor)
    after = lstat_at(parent_fd, name, label)
    if not stat.S_ISDIR(opened.st_mode) or identity(before) != identity(opened) or identity(after) != identity(opened):
        os.close(descriptor)
        state("%s changed while opening" % label)
    return descriptor, identity(opened)


def remove_contents(directory_fd, label):
    try:
        os.fchmod(directory_fd, 0o700)
        names = sorted(os.listdir(directory_fd))
    except OSError as error:
        state("could not prepare snapshot cleanup for %s: %s" % (label, error))
    for name in names:
        if name in ("", ".", "..") or "/" in name or "\x00" in name:
            state("snapshot cleanup encountered an unsafe name")
        child_label = name if not label else label + "/" + name
        value = lstat_at(directory_fd, name, child_label)
        if stat.S_ISDIR(value.st_mode):
            child_fd = None
            child_identity = None
            try:
                child_fd, child_identity = open_directory(directory_fd, name, child_label)
                remove_contents(child_fd, child_label)
            finally:
                if child_fd is not None:
                    os.close(child_fd)
            current = lstat_at(directory_fd, name, child_label)
            if not stat.S_ISDIR(current.st_mode) or identity(current) != child_identity:
                state("snapshot cleanup target changed: %s" % child_label)
            try:
                os.rmdir(name, dir_fd=directory_fd)
            except OSError as error:
                state("could not remove snapshot directory %s: %s" % (child_label, error))
        elif stat.S_ISREG(value.st_mode) or stat.S_ISLNK(value.st_mode):
            current = lstat_at(directory_fd, name, child_label)
            if identity(current) != identity(value):
                state("snapshot cleanup target changed: %s" % child_label)
            try:
                os.unlink(name, dir_fd=directory_fd)
            except OSError as error:
                state("could not remove snapshot content %s: %s" % (child_label, error))
        else:
            state("snapshot cleanup encountered unsupported content type: %s" % child_label)


if not O_DIRECTORY or not O_NOFOLLOW:
    unavailable("descriptor-relative no-follow snapshot cleanup support is unavailable")

releases_fd = None
snapshot_fd = None
snapshot_identity = None
owner_before = None
try:
    try:
        releases_fd = os.open(releases, os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    except OSError as error:
        state("could not open release snapshot store without following links: %s" % error)
    if not stat.S_ISDIR(os.fstat(releases_fd).st_mode):
        state("release snapshot store is not a directory")

    owner_before = optional_lstat_at(
        releases_fd,
        owner_name,
        "release execution snapshot owner",
    )
    if owner_before is not None and not stat.S_ISREG(owner_before.st_mode):
        state("release execution snapshot owner is not a regular file")

    snapshot_before = optional_lstat_at(
        releases_fd,
        snapshot_name,
        "release execution snapshot",
    )
    if snapshot_before is not None:
        if not stat.S_ISDIR(snapshot_before.st_mode):
            state("release execution snapshot is not a real directory")
        snapshot_fd, snapshot_identity = open_directory(
            releases_fd,
            snapshot_name,
            "release execution snapshot",
        )
        remove_contents(snapshot_fd, "")
        os.close(snapshot_fd)
        snapshot_fd = None
        current = lstat_at(releases_fd, snapshot_name, "release execution snapshot")
        if not stat.S_ISDIR(current.st_mode) or identity(current) != snapshot_identity:
            state("release execution snapshot changed during cleanup")
        try:
            os.rmdir(snapshot_name, dir_fd=releases_fd)
        except OSError as error:
            state("could not remove release execution snapshot: %s" % error)

    if owner_before is not None:
        current_owner = optional_lstat_at(
            releases_fd,
            owner_name,
            "release execution snapshot owner",
        )
        if current_owner is not None:
            if not stat.S_ISREG(current_owner.st_mode) or identity(current_owner) != identity(owner_before):
                state("release execution snapshot owner changed during cleanup")
            try:
                os.unlink(owner_name, dir_fd=releases_fd)
            except OSError as error:
                if error.errno != errno.ENOENT:
                    state("could not remove release execution snapshot owner: %s" % error)
except (AttributeError, NotImplementedError):
    unavailable("descriptor-relative no-follow snapshot cleanup support is unavailable")
except OSError as error:
    state("could not remove release execution snapshot without following links: %s" % error)
finally:
    if snapshot_fd is not None:
        os.close(snapshot_fd)
    if releases_fd is not None:
        os.close(releases_fd)
PY
  rc=$?
  return "$rc"
}

# Pinned copy of scripts/lib/release_stamp.py (spec 072 D-A), byte-identical
# by contract: scripts/tests/launcher-exec-snapshot.bats compares the heredoc
# with the file. The launcher carries it for the same reason it carries its own
# verification: it never runs code from a checkout, nor from the payload it is
# still deciding whether to trust.
launcher_release_stamp_python() {
  cat <<'TRELLIS_RELEASE_STAMP_PY'
"""Release stamp (spec 072 D-A): a stat manifest of a sealed release, written
right after a full verify passed, so an unchanged release is re-proved by one
lstat sweep instead of a re-hash.

    release_stamp.py check HOME RELEASE_DIR
        exit 0: the stamp matches the release as it is now; prints "hit".
        exit 1: anything else; prints the sweep token when the sweep itself
        succeeded, for the write that follows the full verify of the caller.
    release_stamp.py write HOME RELEASE_DIR TOKEN
        exit 0: written. exit 1: refused, nothing written.

The stamp is $HOME/state/release-stamps/<version>-<release.json sha256>.json
(0600 in a 0700 directory, written to a temporary name, then renamed). It
records, for the release directory and every entry under it, the path, type,
mode, size, mtime_ns, ctime_ns, inode and device, the directory set, the
release.json digest and the schema version. A write, rename, link, or change
of mode, owner or ACL moves ctime, and no ordinary tool can set ctime back, so
any such change since the stamp makes check miss, and the caller falls back to
its full verify. A missing, unreadable, truncated or garbage stamp, or one for
another release.json, is a miss: check never passes on absence.

The token is the digest of the stamp this sweep would write. check computes it
before the full verify and write recomputes it after, and write refuses when
they differ, so nothing that changed while the full verify ran is stamped.

The stamp needs fine-grained ctime: where ctime is coarse (HFS+ keeps whole
seconds, exFAT 10 ms, a kernel that stamps from a coarse clock one tick) a
change and restore within one tick could go unseen. So the release must sit on
one device, a mounted subtree being free to be coarser than the rest, and
every ctime in the sweep must have digits below a millisecond; otherwise check
misses without a token and write refuses. write also proves the device: the
stamp directory must be on it, and two metadata changes in a row on the new
stamp file must each move its ctime. A filesystem that fails any of this
always takes the full verify.

Schema 2 is the first written under that proof. A schema 1 stamp may have been
written on a filesystem the proof now refuses, so it is a miss like any other
stale stamp, and the full verify that follows writes schema 2.

Trust: this resists accidents, other Unix users and same-user changes made
with ordinary tools. A same-user attacker can forge a stamp, but that user can
already rewrite ~/.local/bin/trellis. The sweep is not atomic; its window is
the verify-then-use window callers already accept.

The managed git-hook dispatcher carries this file as text (attachment.sh,
_attachment_release_stamp_emitter) and runs it with python3 -I -c, so the file
must never contain a single quote. Python 3.6 or later, stdlib only.
"""
import hashlib
import json
import os
import re
import stat
import sys

SCHEMA_VERSION = 2
STAMP_LIMIT = 64 * 1024 * 1024
DIRECTORY_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
FIELDS = ("type", "mode", "size", "mtime_ns", "ctime_ns", "ino", "dev")


class Refuse(Exception):
    pass


def open_directory(path):
    """Open a canonical absolute directory without following any component."""
    parts = path.split("/")[1:]
    if not path.startswith("/") or path == "/" or any(p in ("", ".", "..") for p in parts):
        raise Refuse()
    fd = os.open("/", DIRECTORY_FLAGS)
    try:
        for part in parts:
            child = os.open(part, DIRECTORY_FLAGS, dir_fd=fd)
            os.close(fd)
            fd = child
    except BaseException:
        os.close(fd)
        raise
    return fd


def describe(info):
    if stat.S_ISREG(info.st_mode):
        kind = "f"
    elif stat.S_ISLNK(info.st_mode):
        kind = "l"
    elif stat.S_ISDIR(info.st_mode):
        kind = "d"
    else:
        raise Refuse()
    return (kind, info.st_mode, info.st_size, info.st_mtime_ns, info.st_ctime_ns, info.st_ino, info.st_dev)


def sweep(root_fd):
    """lstat the release directory and everything under it, following nothing.

    Each directory is opened through the root descriptor and must be the inode
    its parent listing recorded, so a directory swapped during the sweep refuses.
    """
    entries = {".": describe(os.fstat(root_fd))}
    pending = ["."]
    while pending:
        rel = pending.pop()
        fd = root_fd if rel == "." else os.open(rel, DIRECTORY_FLAGS, dir_fd=root_fd)
        try:
            info = os.fstat(fd)
            if (info.st_ino, info.st_dev) != entries[rel][5:7]:
                raise Refuse()
            for name in os.listdir(fd):
                child = name if rel == "." else rel + "/" + name
                entry = describe(os.stat(name, dir_fd=fd, follow_symlinks=False))
                entries[child] = entry
                if entry[0] == "d":
                    pending.append(child)
        finally:
            if fd != root_fd:
                os.close(fd)
    return entries


def read_regular(name, dir_fd, limit):
    # O_NONBLOCK: a FIFO opens at once and is refused below, never waited on.
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=dir_fd)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_size > limit:
            raise Refuse()
        chunks = []
        while True:
            chunk = os.read(fd, 1048576)
            if not chunk:
                break
            chunks.append(chunk)
    finally:
        os.close(fd)
    return info, b"".join(chunks)


def locate(home, release_dir):
    """Return (stamp directory, stamp name, release.json bytes, sweep)."""
    if not home.startswith("/") or not release_dir.startswith("/"):
        raise Refuse()
    home = os.path.realpath(home)
    version = release_dir.rsplit("/", 1)[-1]
    if re.fullmatch("[0-9A-Za-z][0-9A-Za-z.+-]*", version) is None:
        raise Refuse()
    if release_dir != home + "/releases/" + version:
        raise Refuse()
    root_fd = open_directory(release_dir)
    try:
        raw = read_regular("release.json", root_fd, STAMP_LIMIT)[1]
        entries = sweep(root_fd)
    finally:
        os.close(root_fd)
    digest = hashlib.sha256(raw).hexdigest()
    return home + "/state/release-stamps", version + "-" + digest + ".json", raw, entries


def fine_ctime(entries):
    """True when the sweep is on one device and every ctime in it is finer
    than a millisecond."""
    if len({entry[6] for entry in entries.values()}) != 1:
        return False
    return all(entry[4] % 1000000 for entry in entries.values())


def ctime_moves(fd):
    """True when two metadata changes in a row on fd each move its ctime: a
    filesystem that stamps ctime from a coarse clock gives both one value."""
    before = os.fstat(fd).st_ctime_ns
    for mode in (0o400, 0o600):
        os.fchmod(fd, mode)
        after = os.fstat(fd).st_ctime_ns
        if after == before:
            return False
        before = after
    return True


def render(release_dir, raw, entries):
    """The exact stamp bytes for this sweep; check compares bytes, not JSON."""
    rows = {"f": [], "l": [], "d": []}
    for path in sorted(entries):
        entry = entries[path]
        row = {"path": path}
        row.update(zip(FIELDS, entry))
        rows[entry[0]].append(row)
    stamp = {
        "schema_version": SCHEMA_VERSION,
        "version": release_dir.rsplit("/", 1)[-1],
        "root": release_dir,
        "release_json_sha256": hashlib.sha256(raw).hexdigest(),
        "entries": sorted(rows["f"] + rows["l"], key=lambda row: row["path"]),
        "directories": rows["d"],
    }
    return (json.dumps(stamp, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8")


def private_directory(path, create):
    """The stamp directory: a real 0700 directory this user owns."""
    try:
        info = os.lstat(path)
    except FileNotFoundError:
        if not create:
            raise Refuse()
        os.mkdir(path, 0o700)
        info = os.lstat(path)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid():
        raise Refuse()
    if stat.S_IMODE(info.st_mode) != 0o700:
        if not create:
            raise Refuse()
        os.chmod(path, 0o700)


def memo_rows(release_dir, directory, name, entries, directory_info, stamp_info):
    """Known paths and fingerprints from a verified check, for one shell only.

    Ancestor anchors are checked for directory identity, not child membership;
    release-tree and stamp entries retain their full schema-2 fingerprints.
    Unsafe line-protocol names merely disable reuse, never the stamp check.
    """
    rows = []
    seen = set()

    def add(path, info, anchor=False):
        if any(c in path for c in "\t\r\n"):
            raise Refuse()
        if path in seen:
            return
        seen.add(path)
        if anchor:
            if not stat.S_ISDIR(info.st_mode):
                raise Refuse()
            rows.append(("A", path, info.st_dev, info.st_ino, 0, 0, 0, info.st_mode))
        else:
            kind, mode, size, mtime, ctime, ino, dev = describe(info)
            rows.append(("E", path, dev, ino, size, mtime, ctime, mode))

    for rel in sorted(entries):
        kind, mode, size, mtime, ctime, ino, dev = entries[rel]
        path = release_dir if rel == "." else release_dir + "/" + rel
        if any(c in path for c in "\t\r\n"):
            raise Refuse()
        seen.add(path)
        rows.append(("E", path, dev, ino, size, mtime, ctime, mode))
    if directory is not None:
        add(directory, directory_info)
        add(directory + "/" + name, stamp_info)
    for path in (release_dir,) if directory is None else (release_dir, directory):
        parent = os.path.dirname(path)
        while parent not in seen:
            add(parent, os.lstat(parent), anchor=True)
            if parent == "/":
                break
            parent = os.path.dirname(parent)
    return rows


def check(home, release_dir, memo=False):
    directory, name, raw, entries = locate(home, release_dir)
    if not fine_ctime(entries):
        return 1
    expected = render(release_dir, raw, entries)
    try:
        private_directory(directory, False)
        fd = open_directory(directory)
        try:
            directory_info = os.fstat(fd)
            info, recorded = read_regular(name, fd, STAMP_LIMIT)
        finally:
            os.close(fd)
        if info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o600 and recorded == expected:
            rows = None
            if memo:
                try:
                    rows = memo_rows(release_dir, directory, name, entries, directory_info, info)
                except (OSError, Refuse):
                    pass
            if rows is None:
                print("hit")
            else:
                print("hit\t%d" % len(rows))
                for row in rows:
                    print("\t".join(str(part) for part in row))
            return 0
    except (OSError, Refuse):
        pass
    print(hashlib.sha256(expected).hexdigest())
    return 1


def sealed(raw, entries):
    """The layout a full verify has just proved, re-checked from the sweep alone:
    release.json and payload only, payload equal to the manifest tree, link and
    executable bits as recorded, and no write bit on any file or directory."""
    tree = json.loads(raw.decode("utf-8"))["tree"]
    modes = {}
    for item in tree:
        modes["payload/" + item["path"]] = item["mode"]
    if len(modes) != len(tree):
        raise Refuse()
    directories = {".", "payload"}
    for path in modes:
        while path.count("/") > 1:
            path = path.rsplit("/", 1)[0]
            directories.add(path)
    files = set(modes)
    files.add("release.json")
    if {p for p, e in entries.items() if e[0] == "d"} != directories:
        raise Refuse()
    if {p for p, e in entries.items() if e[0] != "d"} != files:
        raise Refuse()
    for path, entry in entries.items():
        if entry[0] != "l" and entry[1] & 0o222:
            raise Refuse()
    if entries["release.json"][0] != "f":
        raise Refuse()
    for path, mode in modes.items():
        kind, bits = entries[path][0], entries[path][1]
        if mode == "120000":
            if kind != "l":
                raise Refuse()
        elif kind != "f" or bool(bits & 0o111) != (mode == "100755"):
            raise Refuse()


def write(home, release_dir, token):
    if re.fullmatch("[0-9a-f]{64}", token) is None:
        raise Refuse()
    directory, name, raw, entries = locate(home, release_dir)
    if not fine_ctime(entries):
        raise Refuse()
    stamp = render(release_dir, raw, entries)
    if hashlib.sha256(stamp).hexdigest() != token or len(stamp) > STAMP_LIMIT:
        raise Refuse()
    sealed(raw, entries)
    state = directory.rsplit("/", 1)[0]
    try:
        info = os.lstat(state)
    except FileNotFoundError:
        os.mkdir(state, 0o700)
        info = os.lstat(state)
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.geteuid():
        raise Refuse()
    private_directory(directory, True)
    fd = open_directory(directory)
    try:
        if os.fstat(fd).st_dev != entries["."][6]:
            raise Refuse()
        temporary = ".%s.%s.tmp" % (name, os.urandom(8).hex())
        out = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=fd)
        try:
            os.fchmod(out, 0o600)
            if not ctime_moves(out):
                raise Refuse()
            view = memoryview(stamp)
            while view:
                view = view[os.write(out, view):]
        except BaseException:
            os.close(out)
            os.unlink(temporary, dir_fd=fd)
            raise
        os.close(out)
        try:
            os.replace(temporary, name, src_dir_fd=fd, dst_dir_fd=fd)
        except BaseException:
            os.unlink(temporary, dir_fd=fd)
            raise
    finally:
        os.close(fd)
    return 0


def main(argv):
    if len(argv) == 3 and argv[0] in ("check", "check-memo"):
        return check(argv[1], argv[2], memo=argv[0] == "check-memo")
    if len(argv) == 4 and argv[0] in ("write", "write-memo"):
        result = write(argv[1], argv[2], argv[3])
        if result == 0 and argv[0] == "write-memo":
            try:
                check(argv[1], argv[2], memo=True)
            except (OSError, ValueError, KeyError, TypeError, AttributeError, Refuse):
                pass
        return result
    return 2


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError, KeyError, TypeError, AttributeError, Refuse):
        sys.exit(1)
TRELLIS_RELEASE_STAMP_PY
}

# The execution snapshot driver. argv[1] is the text above; it runs twice, as is
# for the installed release (state/release-stamps, shared with attachment.sh),
# and with locate() bound to releases/.exec/<version>-<release.json sha256> for
# the execution snapshot (state/exec-stamps), so both get the same check and
# the same write.
#
#   fast HOME VERSION              DIGEST, SOURCE and EXEC, tab separated: the
#                                  sha256 of releases/VERSION/release.json; hit,
#                                  or the token for the write after a full
#                                  verify, or -; and hit, absent, a token, or -.
#   source-write HOME VERSION TOKEN
#   exec-check HOME VERSION DIGEST EXEC as above.
#   exec-write HOME VERSION DIGEST TOKEN
#   exec-token HOME VERSION DIGEST WORK
#                                  the token of the snapshot still under its work
#                                  name .exec/WORK, taken before its full verify,
#                                  with the root times left out.
#   exec-seal HOME VERSION DIGEST TOKEN
#                                  once WORK has its final name: stamp it when its
#                                  sweep still gives TOKEN.
#   exec-identity HOME VERSION DIGEST
#                                  dev:ino of the final name, or absent.
#   exec-work HOME VERSION DIGEST PID BIRTH
#                                  create a work directory and its owner sidecar
#                                  through the store's descriptor; prints its name.
#   exec-retire HOME VERSION DIGEST IDENTITY PID BIRTH
#                                  only if the final name is still IDENTITY (the
#                                  instance that failed verification): move it to
#                                  a fresh work name with a sidecar (unlink it if
#                                  it is no directory) and print that name; exit 3
#                                  if it is another instance or gone.
#
# Every command that touches releases/.exec opens it without following any
# component and refuses it unless it is a 0700 directory this user owns.
#
# Exit 0 on success; anything else is a miss or a refusal, never a pass.
launcher_exec_snapshot_python() {
  cat <<'TRELLIS_EXEC_SNAPSHOT_PY'
import contextlib
import hashlib
import io
import json
import os
import re
import stat
import sys

HEX64 = re.compile("[0-9a-f]{64}")
VERSION = re.compile("[0-9A-Za-z][0-9A-Za-z.+-]*")
SUFFIX = re.compile("[0-9A-Za-z]+")
CODE = compile(sys.argv[1], "release_stamp.py", "exec")
SOURCE = {"__name__": "release_stamp"}
exec(CODE, SOURCE)
EXEC = {"__name__": "release_stamp"}
exec(CODE, EXEC)
MISS = (OSError, ValueError, KeyError, TypeError, AttributeError, SOURCE["Refuse"], EXEC["Refuse"])


def refuse():
    raise EXEC["Refuse"]()


def snapshot_path(home, version, digest):
    if not home.startswith("/") or VERSION.fullmatch(version) is None or HEX64.fullmatch(digest) is None:
        refuse()
    return os.path.realpath(home) + "/releases/.exec/" + version + "-" + digest


def read_tree(path):
    fd = EXEC["open_directory"](path)
    try:
        raw = EXEC["read_regular"]("release.json", fd, EXEC["STAMP_LIMIT"])[1]
        entries = EXEC["sweep"](fd)
    finally:
        os.close(fd)
    return raw, entries


def exec_locate(home, snapshot):
    """locate() for a snapshot, whose name binds its version and release.json."""
    version, _, digest = snapshot.rsplit("/", 1)[-1].rpartition("-")
    if snapshot != snapshot_path(home, version, digest):
        refuse()
    raw, entries = read_tree(snapshot)
    if hashlib.sha256(raw).hexdigest() != digest:
        refuse()
    return os.path.realpath(home) + "/state/exec-stamps", version + "-" + digest + ".json", raw, entries


EXEC["locate"] = exec_locate


def verdict(namespace, home, release_dir):
    """check() as a word: hit, the token it prints on a miss, or - ."""
    printed = io.StringIO()
    try:
        with contextlib.redirect_stdout(printed):
            if namespace["check"](home, release_dir) == 0:
                return "hit"
    except MISS:
        return "-"
    return printed.getvalue().strip() or "-"


def exec_verdict(home, version, digest):
    snapshot = snapshot_path(home, version, digest)
    try:
        os.lstat(snapshot)
    except FileNotFoundError:
        return "absent"
    return verdict(EXEC, home, snapshot)


def portable_token(snapshot, raw, entries):
    """The token of a sweep without the root times, which the publishing rename
    may move; every entry below the root, and the root mode and inode, stay."""
    entries = dict(entries)
    entries["."] = entries["."][:3] + (0, 0) + entries["."][5:]
    return hashlib.sha256(EXEC["render"](snapshot, raw, entries)).hexdigest()


def work_name(version, digest, name):
    prefix = ".tmp." + version + "-" + digest + "."
    if not name.startswith(prefix) or SUFFIX.fullmatch(name[len(prefix):]) is None:
        refuse()
    return name


def store_fd(home):
    """releases/.exec, opened without following any component: a 0700
    directory this user owns, or a refusal."""
    store = os.path.realpath(home) + "/releases/.exec"
    EXEC["private_directory"](store, False)
    return EXEC["open_directory"](store)


def write_owner(fd, name, pid, birth):
    """NAME.owner.json beside a work directory, in the launcher's owner schema."""
    if re.fullmatch("[1-9][0-9]*", pid) is None or not birth or "\n" in birth:
        refuse()
    record = {"schema_version": 1, "pid": int(pid), "process_birth": birth}
    data = (json.dumps(record, separators=(",", ":")) + "\n").encode("utf-8")
    out = os.open(name + ".owner.json", os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=fd)
    try:
        view = memoryview(data)
        while view:
            view = view[os.write(out, view):]
        os.fsync(out)
    finally:
        os.close(out)


def identity_of(fd, name):
    try:
        info = os.stat(name, dir_fd=fd, follow_symlinks=False)
    except FileNotFoundError:
        return None, "absent"
    return info, "%d:%d" % (info.st_dev, info.st_ino)


def main(argv):
    if len(argv) < 3:
        return 2
    command, home, version = argv[:3]
    if command == "audit-token" and len(argv) == 3:
        raw, entries = read_tree(home)
        if not EXEC["fine_ctime"](entries):
            refuse()
        rows = EXEC["memo_rows"](home, None, None, entries, None, None)
        print("hit\t%d" % len(rows))
        for row in rows:
            print("\t".join(str(part) for part in row))
        return 0
    if command == "fast" and len(argv) == 3:
        release_dir = home + "/releases/" + version
        fd = SOURCE["open_directory"](release_dir)
        try:
            raw = SOURCE["read_regular"]("release.json", fd, SOURCE["STAMP_LIMIT"])[1]
        finally:
            os.close(fd)
        digest = hashlib.sha256(raw).hexdigest()
        print("%s\t%s\t%s" % (digest, verdict(SOURCE, home, release_dir), exec_verdict(home, version, digest)))
        return 0
    if command == "source-write" and len(argv) == 4:
        return SOURCE["write"](home, home + "/releases/" + version, argv[3])
    if len(argv) < 4:
        return 2
    digest = argv[3]
    snapshot = snapshot_path(home, version, digest)
    if command == "exec-check" and len(argv) == 4:
        print(exec_verdict(home, version, digest))
        return 0
    if command == "exec-write" and len(argv) == 5:
        return EXEC["write"](home, snapshot, argv[4])
    if command == "exec-token" and len(argv) == 5:
        raw, entries = read_tree(snapshot.rsplit("/", 1)[0] + "/" + work_name(version, digest, argv[4]))
        if hashlib.sha256(raw).hexdigest() != digest:
            refuse()
        print(portable_token(snapshot, raw, entries))
        return 0
    if command == "exec-seal" and len(argv) == 5:
        raw, entries = read_tree(snapshot)
        if hashlib.sha256(raw).hexdigest() != digest or portable_token(snapshot, raw, entries) != argv[4]:
            refuse()
        return EXEC["write"](home, snapshot, hashlib.sha256(EXEC["render"](snapshot, raw, entries)).hexdigest())
    if command == "exec-identity" and len(argv) == 4:
        fd = store_fd(home)
        try:
            print(identity_of(fd, snapshot.rsplit("/", 1)[-1])[1])
        finally:
            os.close(fd)
        return 0
    if command == "exec-work" and len(argv) == 6:
        fd = store_fd(home)
        try:
            name = work_name(version, digest, ".tmp.%s-%s.%s" % (version, digest, os.urandom(6).hex()))
            write_owner(fd, name, argv[4], argv[5])
            os.mkdir(name, 0o700, dir_fd=fd)
        finally:
            os.close(fd)
        print(name)
        return 0
    if command == "exec-retire" and len(argv) == 7:
        name = snapshot.rsplit("/", 1)[-1]
        fd = store_fd(home)
        try:
            aside = work_name(version, digest, ".tmp.%s-%s.%s" % (version, digest, os.urandom(6).hex()))
            write_owner(fd, aside, argv[5], argv[6])
            info, identity = identity_of(fd, name)
            if info is None or identity != argv[4]:
                os.unlink(aside + ".owner.json", dir_fd=fd)
                return 3
            if stat.S_ISDIR(info.st_mode):
                os.rename(name, aside, src_dir_fd=fd, dst_dir_fd=fd)
            else:
                os.unlink(name, dir_fd=fd)
        finally:
            os.close(fd)
        print(aside)
        return 0
    return 2


try:
    sys.exit(main(sys.argv[2:]))
except MISS:
    sys.exit(1)
TRELLIS_EXEC_SNAPSHOT_PY
}

launcher_exec_stamp() {
  local python_bin program stamp
  command -v python3 >/dev/null 2>&1 || return "$TRELLIS_EX_UNAVAILABLE"
  python_bin="$(command -v python3)" || return "$TRELLIS_EX_UNAVAILABLE"
  program="$(launcher_exec_snapshot_python)" || return "$TRELLIS_EX_UNAVAILABLE"
  stamp="$(launcher_release_stamp_python)" || return "$TRELLIS_EX_UNAVAILABLE"
  /usr/bin/env LC_ALL=C "$python_bin" -I -c "$program" "$stamp" "$@" 2>/dev/null
}

launcher_is_sha256() {
  case "${1:-}" in
    *[!0-9a-f]*) return 1 ;;
  esac
  [ "${#1}" -eq 64 ]
}

# Full verify of releases/.exec/NAME as release VERSION whose release.json is
# DIGEST, exactly as the installed release is verified.
launcher_verify_snapshot() {
  local exec_store="${1:-}" name="${2:-}" version="${3:-}" digest="${4:-}" cli
  launcher_verify_release "$exec_store/$name" "$version" >/dev/null || return $?
  cli="$_LAUNCHER_VERIFIED_CLI"
  [ "$cli" = "$exec_store/$name/payload/scripts/trellis" ] || {
    launcher_error "verified release snapshot has an invalid payload path"
    return "$TRELLIS_EX_STATE"
  }
  [ "$(launcher_release_json_sha256_no_follow "$exec_store" "$name")" = "$digest" ] || {
    launcher_error "release snapshot record changed during verification: $version"
    return "$TRELLIS_EX_STATE"
  }
}

# Does the verified payload at $1 run from the persistent execution snapshot?
# Releases before 1.4.0 attest only their installed path and the per-run
# `.tmp.<version>.exec.<s>` snapshot, so their gates refuse `.exec/`; a payload
# whose predicate accepts it declares so by this line in its normative copy
# (scripts/lib/trellis-home.sh). The answer selects a layout only: both are
# fully verified before anything runs, so a wrong answer can break a route but
# never runs unverified bytes.
launcher_payload_runs_from_exec_store() {
  /usr/bin/grep -qxF '# trellis-payload-capability: exec-snapshot' "${1:-}/scripts/lib/trellis-home.sh" 2>/dev/null
}

# releases/.exec must be a real, canonical, private directory this user owns
# before any stamp in it is believed or anything is allocated in it.
launcher_exec_store_is_private() {
  local exec_store="${1:-}"
  [ ! -L "$exec_store" ] && [ -d "$exec_store" ] && [ -O "$exec_store" ] &&
    launcher_private_directory "$exec_store" &&
    [ "$(launcher_real_directory "$exec_store")" = "$exec_store" ]
}

# Releases 1.4.0 and later run from a persistent execution snapshot shared by
# every run: releases/.exec/<version>-<sha256 of release.json>, sealed
# read-only. Each run proves it with stamps (spec 072 D-A): the installed
# release's own stamp, and the snapshot's, both checked in one process. A hit
# runs the snapshot with no copy and no re-hash. Any miss falls back to the full
# verify of whatever missed, and only that verify's verdict lets the run go on:
#
#   - installed release: full verify, as before stamps existed; refused means
#     refused, whatever state the snapshot is in. The snapshot verdict is then
#     taken afresh, never carried across that verify.
#   - snapshot present: under the per-snapshot repair lock, checked again, then
#     fully verified; refused means that very instance (by device and inode) is
#     moved aside, removed, and rebuilt. It never runs.
#   - snapshot absent: under the same lock, copied into a work directory
#     .exec/.tmp.<version>-<digest>.<s> (owner sidecar beside it), fully
#     verified there, then renamed to the final name without replacing
#     anything. Only a complete, verified copy ever has the final name.
#
# Older payloads (launcher_payload_runs_from_exec_store) keep the per-run
# snapshot releases/.tmp.<version>.exec.<s>: copied after the installed release
# is proved, fully verified, and removed by launcher_cleanup.
#
# Stamps are written only after a full verify passed and only when a fresh sweep
# equals the one taken before that verify. Prints "<snapshot>\t<digest>".
launcher_snapshot_verified_release() (
  set +e
  local releases="${1:-}" version="${2:-}" home source exec_store snapshot="" name verdict rest
  local digest="" source_state="-" exec_state="-" current work="" retired="" legacy="" work_token="" rc attempts=0
  local owner_birth identity cli

  launcher_absolute_path_is_clean "$releases" || return "$TRELLIS_EX_USAGE"
  case "$version" in
    ''|*/*|*$'\t'*|*$'\n'*|*$'\r'*) return "$TRELLIS_EX_USAGE" ;;
  esac
  home="${releases%/releases}"
  source="$releases/$version"
  exec_store="$releases/.exec"
  cleanup_snapshot() {
    local leftover
    for leftover in "${work:-}" "${retired:-}" "${legacy:-}"; do
      [ -n "$leftover" ] || continue
      launcher_remove_snapshot "$releases" "$leftover" "$version" >/dev/null 2>&1 ||
        launcher_error "could not clean release execution snapshot work directory: $leftover"
    done
  }
  trap cleanup_snapshot EXIT
  trap 'cleanup_snapshot; exit 129' HUP
  trap 'cleanup_snapshot; exit 130' INT
  trap 'cleanup_snapshot; exit 143' TERM

  if [ -e "$exec_store" ] || [ -L "$exec_store" ]; then
    launcher_exec_store_is_private "$exec_store" || {
      launcher_error "release execution snapshot store is not a private real directory: $exec_store"
      return "$TRELLIS_EX_STATE"
    }
  fi

  if verdict="$(launcher_exec_stamp fast "$home" "$version")"; then
    rest="${verdict#*$'\t'}"
    digest="${verdict%%$'\t'*}"
    source_state="${rest%%$'\t'*}"
    exec_state="${rest#*$'\t'}"
    launcher_is_sha256 "$digest" || { digest=""; source_state="-"; exec_state="-"; }
  fi

  if [ "$source_state" != hit ]; then
    if [ -z "$digest" ]; then
      digest="$(launcher_release_json_sha256_no_follow "$releases" "$version")" || return $?
    fi
    launcher_verify_release "$source" "$version" >/dev/null || return $?
    current="$(launcher_release_json_sha256_no_follow "$releases" "$version")" || return $?
    if [ "$current" != "$digest" ]; then
      launcher_error "configured release changed while preparing execution snapshot: $version"
      return "$TRELLIS_EX_STATE"
    fi
    if launcher_is_sha256 "$source_state"; then
      launcher_exec_stamp source-write "$home" "$version" "$source_state" >/dev/null
    fi
    # The snapshot may have changed during that verify: decide on it afresh.
    exec_state="$(launcher_exec_stamp exec-check "$home" "$version" "$digest")" || exec_state="-"
  fi

  if ! launcher_payload_runs_from_exec_store "$source/payload"; then
    legacy="$(mktemp -d "$releases/.tmp.$version.exec.XXXXXX")" || {
      launcher_error "could not create private release execution snapshot"
      return "$TRELLIS_EX_UNAVAILABLE"
    }
    launcher_write_snapshot_owner "$legacy" || return $?
    chmod 700 "$legacy" || {
      launcher_error "could not secure release execution snapshot"
      return "$TRELLIS_EX_UNAVAILABLE"
    }
    [ "${legacy%/*}" = "$releases" ] &&
      launcher_snapshot_name_is_safe "$releases" "${legacy##*/}" "$version" &&
      [ ! -L "$legacy" ] && [ -d "$legacy" ] &&
      [ "$(launcher_real_directory "$legacy")" = "$legacy" ] || {
      launcher_error "generated release execution snapshot is unsafe"
      return "$TRELLIS_EX_UNAVAILABLE"
    }
    launcher_copy_snapshot_no_follow "$releases" "$version" "${legacy##*/}" "$digest" || return $?
    launcher_verify_release "$legacy" "$version" >/dev/null || return $?
    cli="$_LAUNCHER_VERIFIED_CLI"
    [ "$cli" = "$legacy/payload/scripts/trellis" ] || {
      launcher_error "verified release snapshot has an invalid payload path"
      return "$TRELLIS_EX_STATE"
    }
    [ "$(launcher_release_json_sha256_no_follow "$releases" "${legacy##*/}")" = "$digest" ] || {
      launcher_error "release snapshot record changed during verification: $version"
      return "$TRELLIS_EX_STATE"
    }
    trap - EXIT HUP INT TERM
    printf '%s\t%s\n' "$legacy" "$digest"
    return 0
  fi

  name="$version-$digest"
  snapshot="$exec_store/$name"
  launcher_snapshot_payload_matches "$home" "$snapshot/payload" "$version" || {
    launcher_error "release execution snapshot name is unsafe: $name"
    return "$TRELLIS_EX_USAGE"
  }
  if [ "$exec_state" != hit ]; then
    if [ ! -e "$exec_store" ] && [ ! -L "$exec_store" ]; then
      mkdir -m 700 "$exec_store" 2>/dev/null
    fi
    launcher_exec_store_is_private "$exec_store" || {
      launcher_error "release execution snapshot store is not a private real directory: $exec_store"
      return "$TRELLIS_EX_STATE"
    }
    # One repair per snapshot at a time: flock on a lock file in the store,
    # held by this subshell's descriptor 9 until it exits. Whoever held it
    # before may have repaired the snapshot, so check again under it.
    exec 9>>"$exec_store/.lock.$name" &&
      /usr/bin/perl -MFcntl=:flock -e 'open(my $fh, ">>&=", 9) or exit 1; flock($fh, LOCK_EX) or exit 1' || {
      launcher_error "could not lock release execution snapshot: $snapshot"
      return "$TRELLIS_EX_UNAVAILABLE"
    }
    exec_state="$(launcher_exec_stamp exec-check "$home" "$version" "$digest")" || exec_state="-"
    owner_birth="$(launcher_process_birth "$$")" && [ -n "$owner_birth" ] || {
      launcher_error "could not determine snapshot owner process birth"
      return "$TRELLIS_EX_UNAVAILABLE"
    }
  fi
  while [ "$exec_state" != hit ]; do
    attempts=$((attempts + 1))
    [ "$attempts" -le 3 ] || {
      launcher_error "could not prepare a verified release execution snapshot: $version"
      return "$TRELLIS_EX_STATE"
    }
    if [ "$exec_state" != absent ]; then
      identity="$(launcher_exec_stamp exec-identity "$home" "$version" "$digest")" || identity=""
      if launcher_verify_snapshot "$exec_store" "$name" "$version" "$digest" 2>/dev/null; then
        if launcher_is_sha256 "$exec_state"; then
          launcher_exec_stamp exec-write "$home" "$version" "$digest" "$exec_state" >/dev/null
        fi
        break
      fi
      launcher_error "release execution snapshot failed verification and is rebuilt: $snapshot"
      retired="$(launcher_exec_stamp exec-retire "$home" "$version" "$digest" "$identity" "$$" "$owner_birth")"
      rc=$?
      case "$rc" in
        0)
          retired="$exec_store/$retired"
          launcher_remove_snapshot "$releases" "$retired" "$version" || return $?
          retired=""
          ;;
        3)
          # Not the instance that failed: decide on whatever is there now.
          retired=""
          exec_state="$(launcher_exec_stamp exec-check "$home" "$version" "$digest")" || exec_state="-"
          continue
          ;;
        *)
          retired=""
          launcher_error "could not move aside rejected release execution snapshot: $snapshot"
          return "$TRELLIS_EX_STATE"
          ;;
      esac
    fi

    work="$(launcher_exec_stamp exec-work "$home" "$version" "$digest" "$$" "$owner_birth")" || {
      work=""
      launcher_error "could not create private release execution snapshot"
      return "$TRELLIS_EX_UNAVAILABLE"
    }
    work="$exec_store/$work"
    launcher_exec_work_name_is_safe "$releases" "${work##*/}" "$version" &&
      [ ! -L "$work" ] && [ -d "$work" ] &&
      [ "$(launcher_real_directory "$work")" = "$work" ] || {
      launcher_error "generated release execution snapshot is unsafe"
      return "$TRELLIS_EX_UNAVAILABLE"
    }
    launcher_copy_snapshot_no_follow "$releases" "$version" "${work##*/}" "$digest" || return $?
    work_token="$(launcher_exec_stamp exec-token "$home" "$version" "$digest" "${work##*/}")" || work_token=""
    launcher_verify_snapshot "$exec_store" "${work##*/}" "$version" "$digest" || return $?
    launcher_atomic_publish_no_replace "$work" "$snapshot"
    rc=$?
    case "$rc" in
      0)
        rm -f "$work.owner.json"
        work=""
        exec_state="-"
        if launcher_is_sha256 "$work_token" &&
          launcher_exec_stamp exec-seal "$home" "$version" "$digest" "$work_token" >/dev/null; then
          exec_state=hit
        fi
        ;;
      "$TRELLIS_EX_CONFLICT")
        launcher_remove_snapshot "$releases" "$work" "$version" || return $?
        work=""
        exec_state="$(launcher_exec_stamp exec-check "$home" "$version" "$digest")" || exec_state="-"
        ;;
      *) return "$rc" ;;
    esac
  done

  trap - EXIT HUP INT TERM
  printf '%s\t%s\n' "$snapshot" "$digest"
)

# Pre-seal the persistent execution snapshot and exec-stamp for a newly
# installed or upgraded release so live native hooks can bind it immediately
# when active_cli_release switches, without waiting for a follow-up launcher
# command. Only persistent-snapshot payloads (1.4.0+) are pre-sealed; legacy
# per-run snapshot payloads are left untouched.
launcher_preseal_installed_release() {
  local releases="${1:-}" active_version="${2:-}" target=""
  shift 2
  case "${1:-}" in
    upgrade)
      target="${2:-}"
      ;;
    release)
      case "${2:-}" in
        install|verify|adopt) target="${3:-}" ;;
        *) return 0 ;;
      esac
      ;;
    *) return 0 ;;
  esac
  target="${target#v}"
  case "$target" in
    ''|-*|*/*|.*|*[[:cntrl:]]*|*[[:space:]]*) return 0 ;;
  esac
  [ "$target" != "$active_version" ] || return 0
  [ ! -L "$releases/$target" ] && [ -d "$releases/$target" ] || return 0
  [ "$(launcher_real_directory "$releases/$target")" = "$releases/$target" ] || return 0
  [ ! -L "$releases/$target/payload/scripts/trellis" ] &&
    [ -f "$releases/$target/payload/scripts/trellis" ] &&
    [ -x "$releases/$target/payload/scripts/trellis" ] || return 0
  launcher_payload_runs_from_exec_store "$releases/$target/payload" || return 0
  launcher_snapshot_verified_release "$releases" "$target" >/dev/null || return "$?"
}

# Buffer the command carrier, every sourced helper, and the command bodies from
# a sealed snapshot before emitting any script bytes. The resulting stdin program
# is the only thing the child Bash executes; no snapshot pathname is executed.
# The 'release' route carries the release body alone; the 'upgrade' route carries
# the same release body as a preloaded command surface plus the upgrade body, so
# upgrade never reopens a release-script pathname.
launcher_emit_verified_command_bundle() {
  local snapshot="${1:-}" expected_digest="${2:-}" command="${3:-}" version="${4:-}" releases base python_bin
  [ "$#" -eq 4 ] || {
    launcher_error "verified command bundle requires SNAPSHOT_PATH RELEASE_JSON_SHA256 COMMAND VERSION"
    return "$TRELLIS_EX_USAGE"
  }
  # DEFENSIVE, unreachable from the only caller — kept, not deleted, in the same
  # style as the record-digest re-validation in launcher_main below, which also
  # re-checks a value its producer already guaranteed. Both branches are here so
  # a future second caller cannot reintroduce the hole silently, and neither is
  # reachable from a test through the real caller:
  #
  #   version: launcher_validate_config pins .active_cli_release to strict
  #     semver before any release path is built, so by the time this runs the
  #     version cannot be empty or carry a tab, newline, or carriage return.
  #   command: launcher_main calls this only inside
  #     `if [ "${1:-}" = release ] || [ "${1:-}" = upgrade ]`, so no other route
  #     word can arrive here.
  case "$version" in
    ''|*$'\t'*|*$'\n'*|*$'\r'*)
      launcher_error "verified command bundle requires a clean release version"
      return "$TRELLIS_EX_USAGE"
      ;;
  esac
  case "$command" in
    release|upgrade) ;;
    *)
      launcher_error "verified command bundle route is unsupported"
      return "$TRELLIS_EX_USAGE"
      ;;
  esac
  launcher_absolute_path_is_clean "$snapshot" || return "$TRELLIS_EX_USAGE"
  case "$expected_digest" in ''|*[!0-9a-f]*) return "$TRELLIS_EX_USAGE" ;; esac
  [ "${#expected_digest}" -eq 64 ] || return "$TRELLIS_EX_USAGE"
  releases="${snapshot%/*}"
  base="${snapshot##*/}"
  launcher_absolute_path_is_clean "$releases" &&
    [ "$releases/$base" = "$snapshot" ] && {
      launcher_snapshot_name_is_safe "$releases" "$base" "$version" || {
        [ "$base" = "$version-$expected_digest" ] &&
          launcher_snapshot_payload_matches "${releases%/releases/.exec}" "$snapshot/payload" "$version"
      }
    } || {
      launcher_error "release command snapshot is unsafe"
      return "$TRELLIS_EX_USAGE"
    }
  command -v python3 >/dev/null 2>&1 || {
    launcher_error "python3 with descriptor-relative bundle support is required"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  python_bin="$(command -v python3)" || return "$TRELLIS_EX_UNAVAILABLE"

  "$python_bin" -I - "$releases" "$base" "$expected_digest" "$command" "$version" <<'PY'
import hashlib
import json
import os
import stat
import sys

releases, snapshot_name, expected_digest, command, version = sys.argv[1:6]
O_DIRECTORY = getattr(os, "O_DIRECTORY", 0)
O_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)
CARRIER = "scripts/trellis"
# Every library a `TRELLIS_LIBS_PRELOADED`-guarded file skips sourcing must be
# here, or the flag promises a definition nobody loaded. `surface-plan.sh` skips
# `skill-roots.sh` on that flag, so Spec 049's table has to be preloaded too.
LIBRARIES = (
    "scripts/lib/semver.sh",
    "scripts/lib/trellis-home.sh",
    "scripts/lib/skill-roots.sh",
    "scripts/lib/release-store.sh",
    "scripts/lib/local-registry.sh",
    "scripts/lib/settings-hooks-merge.sh",
    "scripts/lib/attachment.sh",
)
# The current CLI's optional attach surface supplies the group-exclude planner.
# Old/minimal payloads without it still support ordinary release commands; a
# real group adoption keeps release.sh's explicit unavailable-planner refusal.
EXCLUDE_PLANNER = (
    "scripts/lib/surface-plan.sh",
    "scripts/attach-project.sh",
)
RELEASE_TARGET = "scripts/release.sh"
UPGRADE_TARGET = "scripts/upgrade.sh"
# The release store's one-process verifier. A bundle has no payload pathname to
# run it from, so its manifest-checked bytes travel in the bundle as data and
# release-store.sh runs them with `python3 -I -c` inside this verified bundle
# only. A payload without it keeps the shell verify pass.
VERIFY_PROGRAM = "scripts/lib/release_verify.py"
# Optional pair: older payloads keep the scalar registry classifier. Both
# programs, when present, travel as manifest-checked data, never as paths.
REGISTRY_PROGRAMS = (
    "scripts/lib/registry_identity_batch.py",
    "scripts/lib/attachment_fs.py",
)
UPGRADE_BODY_MARKER = b"# -- trellis upgrade body --\n"
# The one token a bundle-capable upgrade body must consult before it accepts
# in-memory release execution. Its absence is the new-launcher/old-payload skew.
UPGRADE_BUNDLE_CAPABILITY = b"trellis_command_bundle_is_verified"
if command == "release":
    TARGETS = (RELEASE_TARGET,)
elif command == "upgrade":
    TARGETS = (RELEASE_TARGET, UPGRADE_TARGET)
else:
    sys.stderr.write("trellis: verified command bundle route is unsupported\n")
    raise SystemExit(2)

def fail(code, message):
    sys.stderr.write("trellis: %s\n" % message)
    raise SystemExit(code)

def state(message):
    fail(4, message)

def unavailable(message):
    fail(5, message)

def upgrade_skew(detail):
    # A new fixed launcher routes upgrade through this bundle, but the
    # installed payload can predate that route. That is installed-release
    # state — not a caller mistake and not a missing host capability — so it
    # keeps the state class every other snapshot-content refusal here uses.
    # Name the payload version and the one command that repairs it.
    state(
        "installed release %s cannot run 'trellis upgrade' as a verified "
        "in-memory bundle (%s); it predates bundle upgrade execution. Install "
        "a newer release first: trellis release install VERSION [--remote URL]"
        % (version, detail)
    )

def safe_relative(path):
    if not isinstance(path, str) or not path:
        return False
    if path.startswith("/") or path.endswith("/") or "//" in path:
        return False
    if "\x00" in path or "\t" in path or "\n" in path or "\r" in path:
        return False
    return all(part not in ("", ".", "..") for part in path.split("/"))

def identity(value):
    return (value.st_dev, value.st_ino)

def fingerprint(value):
    return (
        value.st_dev,
        value.st_ino,
        value.st_mode,
        value.st_size,
        getattr(value, "st_mtime_ns", int(value.st_mtime * 1000000000)),
        getattr(value, "st_ctime_ns", int(value.st_ctime * 1000000000)),
    )

def lstat_at(parent_fd, name, label):
    try:
        return os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    except (AttributeError, NotImplementedError):
        unavailable("descriptor-relative no-follow bundle support is unavailable")
    except OSError as error:
        state("could not inspect %s without following links: %s" % (label, error))

def open_directory(parent_fd, name, label):
    before = lstat_at(parent_fd, name, label)
    if not stat.S_ISDIR(before.st_mode):
        state("%s is not a real directory" % label)
    try:
        descriptor = os.open(
            name,
            os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW,
            dir_fd=parent_fd,
        )
    except (AttributeError, NotImplementedError):
        unavailable("descriptor-relative no-follow bundle support is unavailable")
    except OSError as error:
        state("could not open %s without following links: %s" % (label, error))
    opened = os.fstat(descriptor)
    after = lstat_at(parent_fd, name, label)
    if (
        not stat.S_ISDIR(opened.st_mode)
        or identity(before) != identity(opened)
        or identity(after) != identity(opened)
        or stat.S_IMODE(opened.st_mode) != 0o500
    ):
        os.close(descriptor)
        state("%s changed or has an invalid sealed mode" % label)
    return descriptor

def read_regular(root_fd, relative):
    if not safe_relative(relative):
        state("release bundle source path is unsafe")
    parts = relative.split("/")
    parent_fd = os.dup(root_fd)
    file_fd = None
    try:
        for component in parts[:-1]:
            child_fd = open_directory(parent_fd, component, "release bundle source directory")
            os.close(parent_fd)
            parent_fd = child_fd
        name = parts[-1]
        before = lstat_at(parent_fd, name, "release bundle source " + relative)
        if not stat.S_ISREG(before.st_mode):
            state("release bundle source is not a regular file: %s" % relative)
        try:
            file_fd = os.open(name, os.O_RDONLY | O_NOFOLLOW, dir_fd=parent_fd)
        except (AttributeError, NotImplementedError):
            unavailable("descriptor-relative no-follow bundle support is unavailable")
        except OSError as error:
            state("could not open release bundle source without following links: %s" % error)
        opened = os.fstat(file_fd)
        if not stat.S_ISREG(opened.st_mode) or identity(before) != identity(opened):
            state("release bundle source changed while opening: %s" % relative)
        chunks = []
        while True:
            chunk = os.read(file_fd, 1024 * 1024)
            if not chunk:
                break
            chunks.append(chunk)
        payload = b"".join(chunks)
        after = lstat_at(parent_fd, name, "release bundle source " + relative)
        final = os.fstat(file_fd)
        if fingerprint(before) != fingerprint(after) or fingerprint(before) != fingerprint(final):
            state("release bundle source changed while reading: %s" % relative)
        return payload, opened
    finally:
        if file_fd is not None:
            os.close(file_fd)
        os.close(parent_fd)

def blob_oid(payload):
    return hashlib.sha1(("blob %d\0" % len(payload)).encode("ascii") + payload).hexdigest()

def upgrade_body(payload):
    # The upgrade source wrapper is a pathname bootstrap; only the body below
    # its marker is a command surface. Slice it from bytes that already matched
    # the pinned manifest, so nothing unverified can reach the child shell.
    found = payload.count(UPGRADE_BODY_MARKER)
    if found == 0:
        upgrade_skew("its scripts/upgrade.sh carries no command-body marker")
    if found != 1:
        state("snapshot upgrade source does not carry exactly one command body")
    index = payload.find(UPGRADE_BODY_MARKER)
    if index != 0 and payload[index - 1:index] != b"\n":
        state("snapshot upgrade source body marker is not a whole line")
    body = payload[index + len(UPGRADE_BODY_MARKER):]
    if not body.strip():
        state("snapshot upgrade source has an empty command body")
    if UPGRADE_BUNDLE_CAPABILITY not in body:
        # A body that never consults the bundle attestation is a pre-bundle
        # upgrade command. Executing it here dead-ends inside the child shell
        # on an unset pathname bootstrap variable, so refuse it by name.
        upgrade_skew(
            "its scripts/upgrade.sh command body predates the verified "
            "command-bundle attestation"
        )
    return body

def manifest_tree(record):
    if not isinstance(record, dict) or not isinstance(record.get("tree"), list):
        state("snapshot release record is malformed")
    tree = {}
    for entry in record["tree"]:
        if not isinstance(entry, dict):
            state("snapshot release record is malformed")
        path = entry.get("path")
        mode = entry.get("mode")
        oid = entry.get("oid")
        if not safe_relative(path) or mode not in ("100644", "100755", "120000"):
            state("snapshot release record is malformed")
        if not isinstance(oid, str) or len(oid) != 40 or any(ch not in "0123456789abcdef" for ch in oid):
            state("snapshot release record is malformed")
        if path in tree:
            state("snapshot release record has duplicate paths")
        tree[path] = (mode, oid)
    return tree

if not O_DIRECTORY or not O_NOFOLLOW:
    unavailable("descriptor-relative no-follow bundle support is unavailable")

releases_fd = None
snapshot_fd = None
try:
    try:
        releases_fd = os.open(releases, os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    except OSError as error:
        state("could not open release snapshot store without following links: %s" % error)
    if not stat.S_ISDIR(os.fstat(releases_fd).st_mode):
        state("release snapshot store is not a directory")
    snapshot_fd = open_directory(releases_fd, snapshot_name, "release execution snapshot")

    record_bytes, record_stat = read_regular(snapshot_fd, "release.json")
    if stat.S_IMODE(record_stat.st_mode) != 0o400:
        state("snapshot release record does not have its sealed mode")
    if hashlib.sha256(record_bytes).hexdigest() != expected_digest:
        state("snapshot release record digest does not match its pinned value")
    try:
        tree = manifest_tree(json.loads(record_bytes.decode("utf-8")))
    except (UnicodeDecodeError, json.JSONDecodeError):
        state("snapshot release record is malformed")

    planner_sources = EXCLUDE_PLANNER if EXCLUDE_PLANNER[-1] in tree else ()
    verify_sources = (VERIFY_PROGRAM,) if VERIFY_PROGRAM in tree else ()
    registry_sources = REGISTRY_PROGRAMS if all(path in tree for path in REGISTRY_PROGRAMS) else ()
    sources = {}
    for relative in (CARRIER,) + LIBRARIES + planner_sources + verify_sources + registry_sources + TARGETS:
        expected = tree.get(relative)
        if expected is None:
            if command == "upgrade" and relative == UPGRADE_TARGET:
                upgrade_skew("it ships no scripts/upgrade.sh")
            state("snapshot release record is missing required release source: %s" % relative)
        payload, source_stat = read_regular(snapshot_fd, "payload/" + relative)
        actual_mode = "100755" if source_stat.st_mode & 0o111 else "100644"
        expected_mode = 0o500 if expected[0] == "100755" else 0o400
        if stat.S_IMODE(source_stat.st_mode) != expected_mode:
            state("snapshot release source does not have its sealed mode: %s" % relative)
        if (actual_mode, blob_oid(payload)) != expected:
            state("snapshot release source does not match release record: %s" % relative)
        sources[relative] = payload

    final_record, final_record_stat = read_regular(snapshot_fd, "release.json")
    if (
        stat.S_IMODE(final_record_stat.st_mode) != 0o400
        or hashlib.sha256(final_record).hexdigest() != expected_digest
    ):
        state("snapshot release record changed while preparing command bundle")

    # Nothing reaches stdout before every input has passed its pinned manifest
    # check and is already retained in memory.
    token = os.urandom(32).hex().encode("ascii")
    route = command.encode("ascii")
    # Loaded functions belong to this shell; never export the marker to execs.
    output = [
        b"TRELLIS_LIBS_PRELOADED=1\n",
        b"export -n TRELLIS_LIBS_PRELOADED\n",
        b"TRELLIS_VERIFIED_COMMAND_BUNDLE=" + route + b"\n",
        b"TRELLIS_VERIFIED_COMMAND_BUNDLE_TOKEN=" + token + b"\n",
        b"trellis_command_bundle_is_verified() {\n",
        b"  [ \"$#\" -eq 2 ] || return 1\n",
        b"  [ \"$1\" = \"$TRELLIS_VERIFIED_COMMAND_BUNDLE\" ] && [ \"$2\" = \"$TRELLIS_VERIFIED_COMMAND_BUNDLE_TOKEN\" ]\n",
        b"}\n",
        b"case \"${1:-}\" in\n",
        b"  " + route + b") shift ;;\n",
        b"  *) printf '%s\\n' 'trellis: verified release bundle route mismatch' >&2; exit 2 ;;\n",
        b"esac\n",
    ]

    def emit(payload):
        output.extend((b"\n", payload, b"" if payload.endswith(b"\n") else b"\n"))

    for relative in verify_sources:
        output.append(b"_TRELLIS_BUNDLED_RELEASE_VERIFY_PROGRAM='"
                      + sources[relative].replace(b"'", b"'\\''") + b"'\n")
    for relative, variable in zip(registry_sources, (
            b"_TRELLIS_BUNDLED_REGISTRY_BATCH_PROGRAM", b"_TRELLIS_BUNDLED_ATTACHMENT_FS_PROGRAM")):
        output.append(variable + b"='" + sources[relative].replace(b"'", b"'\\''") + b"'\n")
    for relative in LIBRARIES + planner_sources:
        emit(sources[relative])
    if command == "upgrade":
        # The release body is a preloaded command surface here: it defines
        # release_command_main without running it, so the upgrade body invokes
        # install, verify, and adopt in-process instead of by pathname.
        output.append(b"\nTRELLIS_RELEASE_BUNDLE_PRELOAD=1\n")
        emit(sources[RELEASE_TARGET])
        output.append(b"unset TRELLIS_RELEASE_BUNDLE_PRELOAD\n")
        emit(upgrade_body(sources[UPGRADE_TARGET]))
    else:
        emit(sources[RELEASE_TARGET])
    sys.stdout.buffer.write(b"".join(output))
except (AttributeError, NotImplementedError):
    unavailable("descriptor-relative no-follow bundle support is unavailable")
except OSError as error:
    state("could not read verified release bundle without following links: %s" % error)
finally:
    if snapshot_fd is not None:
        os.close(snapshot_fd)
    if releases_fd is not None:
        os.close(releases_fd)
PY
}

# The command-scoped scratch directory: one private mode-0700 directory per
# launcher invocation, under the already validated private home. Children
# receive it as TMPDIR, so every `${TMPDIR:-/tmp}` allocation a command makes
# lands inside this machine's own private Trellis namespace instead of the
# global temp directory.
#
# Both programs below reach python3 through `-c`, never a heredoc. Derivation
# runs BEFORE a TMPDIR exists and cleanup runs while that directory is being
# removed; Bash 3.2 spools every heredoc through $TMPDIR and falls back to the
# current directory when that fails, so a heredoc here would reintroduce exactly
# the ambient-temp dependence this directory exists to remove. The program text
# carries no single quote for the same reason: it is a single-quoted shell
# literal, not a here-document.
#
# EXTRACTION CONTRACT. scripts/lib/attachment.sh extracts the two definitions
# below — launcher_command_scratch_create_program and
# launcher_command_scratch_remove_program — verbatim by line range, from
# `<name>() {` through the matching column-zero `}`, and emits them into every
# generated managed post-checkout/pre-push dispatcher so a managed hook uses
# this allocator rather than a second, independently maintained copy. It never
# sources or executes this file: launcher_main runs unconditionally at load.
# Therefore, for both functions: keep the names fixed, keep exactly one
# definition of each, keep the opening line spelled `<name>() {` and the closing
# `}` in column zero, and keep the body free of a column-zero `}` and of any
# single quote outside the printf wrapper. Any byte change here changes managed
# dispatcher bytes and requires re-attach, the same as any generator change.
launcher_command_scratch_create_program() {
  printf '%s' 'import errno
import os
import stat
import sys

home = sys.argv[1]
O_DIRECTORY = getattr(os, "O_DIRECTORY", 0)
O_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)


def fail(code, message):
    sys.stderr.write("trellis: %s\n" % message)
    raise SystemExit(code)


def identity(value):
    return (value.st_dev, value.st_ino)


if not O_DIRECTORY or not O_NOFOLLOW:
    fail(5, "descriptor-relative no-follow command scratch support is unavailable")

euid = os.geteuid()

if sys.platform == "darwin":
    try:
        import ctypes
        acl_lib = ctypes.CDLL("/usr/lib/libSystem.B.dylib", use_errno=True)
        acl_lib.acl_get_fd_np.argtypes = [ctypes.c_int, ctypes.c_int]
        acl_lib.acl_get_fd_np.restype = ctypes.c_void_p
        acl_lib.acl_get_entry.argtypes = [ctypes.c_void_p, ctypes.c_int, ctypes.POINTER(ctypes.c_void_p)]
        acl_lib.acl_get_entry.restype = ctypes.c_int
        acl_lib.acl_free.argtypes = [ctypes.c_void_p]
        acl_lib.acl_free.restype = ctypes.c_int
    except (ImportError, AttributeError, OSError) as error:
        fail(5, "descriptor ACL inspection is unavailable: %s" % error)


def reject_acl(descriptor, label):
    if sys.platform == "darwin":
        # Darwin sys/acl.h: ACL_TYPE_EXTENDED=0x100, ACL_FIRST_ENTRY=0.
        # Native retained-fd probes establish NULL/ENOENT as absent ACL;
        # other NULL results are errors, not evidence of privacy.
        ctypes.set_errno(0)
        acl = acl_lib.acl_get_fd_np(descriptor, 0x100)
        if not acl:
            error = ctypes.get_errno()
            if error == errno.ENOENT:
                return
            fail(5, "could not inspect ACL on %s: %s" % (label, os.strerror(error)))
        try:
            entry = ctypes.c_void_p()
            ctypes.set_errno(0)
            result = acl_lib.acl_get_entry(acl, 0, ctypes.byref(entry))
            if result != 0:
                fail(5, "could not inspect ACL entry on %s: %s" % (label, os.strerror(ctypes.get_errno())))
        finally:
            if acl_lib.acl_free(acl) != 0:
                fail(5, "could not free ACL inspection on %s" % label)
        fail(4, "%s has an ACL" % label)
    elif sys.platform.startswith("linux"):
        for attribute in ("system.posix_acl_access", "system.posix_acl_default"):
            try:
                os.getxattr(descriptor, attribute)
            except OSError as error:
                if error.errno == errno.ENODATA:
                    continue
                fail(5, "could not inspect ACL on %s: %s" % (label, error))
            except (AttributeError, NotImplementedError) as error:
                fail(5, "descriptor ACL inspection is unavailable: %s" % error)
            fail(4, "%s has an ACL" % label)
    else:
        fail(5, "descriptor ACL inspection is unavailable on this platform")


def open_canonical(path):
    components = path.split("/")[1:]
    if not path.startswith("/") or any(part in ("", ".", "..") for part in components):
        fail(2, "command scratch home must have a canonical absolute spelling")
    descriptor = os.open("/", os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    try:
        for component in components:
            child_fd = os.open(component, os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW, dir_fd=descriptor)
            os.close(descriptor)
            descriptor = child_fd
        return descriptor
    except BaseException:
        os.close(descriptor)
        raise


def check(descriptor, label):
    value = os.fstat(descriptor)
    if not stat.S_ISDIR(value.st_mode):
        fail(4, "%s is not a real directory" % label)
    if value.st_uid != euid:
        fail(4, "%s is not owned by the effective user" % label)
    if stat.S_IMODE(value.st_mode) & 0o077:
        fail(4, "%s is not a private directory" % label)
    reject_acl(descriptor, label)
    return value


def open_directory(parent_fd, name, label):
    # An absent parent is created private; an existing one is validated and
    # never chmodded. O_NOFOLLOW is what refuses a symlinked parent, so no
    # pathname is ever re-traversed after it was checked.
    created = False
    while True:
        try:
            descriptor = os.open(name, os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW, dir_fd=parent_fd)
        except (AttributeError, NotImplementedError):
            fail(5, "descriptor-relative no-follow command scratch support is unavailable")
        except OSError as error:
            if not created and error.errno == errno.ENOENT:
                created = True
                try:
                    os.mkdir(name, 0o700, dir_fd=parent_fd)
                except OSError as inner:
                    if inner.errno != errno.EEXIST:
                        fail(4, "could not create %s: %s" % (label, inner))
                continue
            fail(4, "could not open %s without following links: %s" % (label, error))
        check(descriptor, label)
        return descriptor


home_fd = None
state_fd = None
root_fd = None
scratch_fd = None
try:
    try:
        home_fd = open_canonical(home)
    except OSError as error:
        fail(4, "could not open the Trellis home without following links: %s" % error)
    check(home_fd, "the Trellis home")
    state_fd = open_directory(home_fd, "state", "the Trellis state directory")
    root_fd = open_directory(state_fd, "scratch", "the command scratch root")
    root = os.fstat(root_fd)
    name = None
    for _ in range(8):
        candidate = ".cmd." + os.urandom(8).hex()
        try:
            os.mkdir(candidate, 0o700, dir_fd=root_fd)
        except OSError as error:
            if error.errno == errno.EEXIST:
                continue
            fail(4, "could not create the command scratch directory: %s" % error)
        name = candidate
        break
    if name is None:
        fail(4, "could not allocate a unique command scratch directory")
    before = os.stat(name, dir_fd=root_fd, follow_symlinks=False)
    scratch_fd = os.open(name, os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW, dir_fd=root_fd)
    opened = check(scratch_fd, "the command scratch directory")
    after = os.stat(name, dir_fd=root_fd, follow_symlinks=False)
    if identity(before) != identity(opened) or identity(after) != identity(opened):
        fail(4, "the command scratch directory changed while opening")
    sys.stdout.write("%s\t%d:%d\t%d:%d\n" % (
        name, opened.st_dev, opened.st_ino, root.st_dev, root.st_ino))
except (AttributeError, NotImplementedError):
    fail(5, "descriptor-relative no-follow command scratch support is unavailable")
finally:
    for descriptor in (scratch_fd, root_fd, state_fd, home_fd):
        if descriptor is not None:
            os.close(descriptor)
'
}

# Exits 75 when only a process that is still writing kept it from finishing:
# after the bounded retries the directory stays, and callers warn. A changed
# identity, a link in place of a directory or any other error is 4 or 5.
launcher_command_scratch_remove_program() {
  printf '%s' 'import errno
import os
import re
import stat
import sys
import time
O_DIRECTORY = getattr(os, "O_DIRECTORY", 0)
O_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)


def fail(code, message):
    sys.stderr.write("trellis: %s\n" % message)
    raise SystemExit(code)


def identity(value):
    return "%d:%d" % (value.st_dev, value.st_ino)


class StillInUse(Exception):
    pass


ATTEMPTS = 20
PAUSE_SECONDS = 0.25


if len(sys.argv) != 5:
    fail(2, "command scratch cleanup requires root, name and two identities")
root, name, scratch_identity, root_identity = sys.argv[1:5]
if any(re.fullmatch(r"[0-9]+:[0-9]+", value) is None for value in (scratch_identity, root_identity)):
    fail(2, "command scratch identities must be decimal device:inode pairs")
if re.fullmatch(r"\.cmd\.[0-9a-f]+", name) is None:
    fail(2, "command scratch cleanup requires a safe child name")

if not O_DIRECTORY or not O_NOFOLLOW:
    fail(5, "descriptor-relative no-follow command scratch cleanup support is unavailable")


def open_canonical(path):
    components = path.split("/")[1:]
    if not path.startswith("/") or any(part in ("", ".", "..") for part in components):
        fail(2, "command scratch root must have a canonical absolute spelling")
    descriptor = os.open("/", os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    try:
        for component in components:
            child_fd = os.open(component, os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW, dir_fd=descriptor)
            os.close(descriptor)
            descriptor = child_fd
        return descriptor
    except BaseException:
        os.close(descriptor)
        raise


def lstat_at(parent_fd, child, label):
    try:
        return os.stat(child, dir_fd=parent_fd, follow_symlinks=False)
    except (AttributeError, NotImplementedError):
        fail(5, "descriptor-relative no-follow command scratch cleanup support is unavailable")
    except OSError as error:
        if error.errno == errno.ENOENT:
            return None
        fail(4, "could not inspect %s without following links: %s" % (label, error))


def open_directory(parent_fd, child, label, expected):
    before = lstat_at(parent_fd, child, label)
    if before is None:
        raise StillInUse("%s disappeared during cleanup" % label)
    if not stat.S_ISDIR(before.st_mode):
        fail(4, "%s is not a real directory" % label)
    try:
        descriptor = os.open(child, os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW, dir_fd=parent_fd)
    except (AttributeError, NotImplementedError):
        fail(5, "descriptor-relative no-follow command scratch cleanup support is unavailable")
    except FileNotFoundError:
        raise StillInUse("%s disappeared during cleanup" % label)
    except OSError as error:
        fail(4, "could not open %s without following links: %s" % (label, error))
    opened = os.fstat(descriptor)
    after = lstat_at(parent_fd, child, label)
    if after is None:
        os.close(descriptor)
        raise StillInUse("%s disappeared during cleanup" % label)
    if (not stat.S_ISDIR(opened.st_mode)
            or identity(before) != identity(opened) or identity(after) != identity(opened)):
        os.close(descriptor)
        fail(4, "%s changed while opening" % label)
    if identity(opened) != expected:
        os.close(descriptor)
        fail(4, "%s is not the directory this launcher recorded" % label)
    return descriptor


# A directory emptied just before is refilled only by a process still writing.
def remove_empty(parent_fd, child, label):
    try:
        os.rmdir(child, dir_fd=parent_fd)
    except FileNotFoundError:
        return
    except OSError as error:
        if error.errno in (errno.ENOTEMPTY, errno.EEXIST):
            raise StillInUse("could not remove %s: %s" % (label, error))
        fail(4, "could not remove %s: %s" % (label, error))


def remove_contents(directory_fd, label):
    try:
        names = sorted(os.listdir(directory_fd))
    except OSError as error:
        fail(4, "could not read %s: %s" % (label, error))
    for child in names:
        if child in ("", ".", "..") or "/" in child or "\x00" in child:
            fail(4, "command scratch cleanup encountered an unsafe name")
        child_label = label + "/" + child
        value = lstat_at(directory_fd, child, child_label)
        if value is None:
            continue
        if stat.S_ISDIR(value.st_mode):
            child_fd = open_directory(directory_fd, child, child_label, identity(value))
            try:
                remove_contents(child_fd, child_label)
            finally:
                os.close(child_fd)
            current = lstat_at(directory_fd, child, child_label)
            if current is None:
                continue
            if identity(current) != identity(value):
                fail(4, "command scratch cleanup target changed: %s" % child_label)
            remove_empty(directory_fd, child, child_label)
        else:
            # A command scratch holds arbitrary command temp entries, not a
            # sealed payload: regular files, symlinks, sockets and FIFOs are all
            # ordinary here. Each is unlinked by name relative to the open
            # descriptor, so a child symlink is removed and never traversed.
            current = lstat_at(directory_fd, child, child_label)
            if current is None:
                continue
            if identity(current) != identity(value):
                fail(4, "command scratch cleanup target changed: %s" % child_label)
            try:
                os.unlink(child, dir_fd=directory_fd)
            except FileNotFoundError:
                continue
            except OSError as error:
                fail(4, "could not remove %s: %s" % (child_label, error))


# One pass from the root down. A retry starts over, so every identity check
# runs again.
def remove_scratch():
    root_fd = None
    scratch_fd = None
    try:
        try:
            root_fd = open_canonical(root)
        except OSError as error:
            fail(4, "could not open the command scratch root without following links: %s" % error)
        opened_root = os.fstat(root_fd)
        if not stat.S_ISDIR(opened_root.st_mode) or identity(opened_root) != root_identity:
            fail(4, "the command scratch root changed since it was recorded")
        if lstat_at(root_fd, name, "the command scratch directory") is None:
            return
        scratch_fd = open_directory(root_fd, name, "the command scratch directory", scratch_identity)
        remove_contents(scratch_fd, name)
        os.close(scratch_fd)
        scratch_fd = None
        current = lstat_at(root_fd, name, "the command scratch directory")
        if current is None or identity(current) != scratch_identity:
            fail(4, "the command scratch directory changed during cleanup")
        remove_empty(root_fd, name, "the command scratch directory")
    except (AttributeError, NotImplementedError):
        fail(5, "descriptor-relative no-follow command scratch cleanup support is unavailable")
    finally:
        for descriptor in (scratch_fd, root_fd):
            if descriptor is not None:
                os.close(descriptor)


for attempt in range(1, ATTEMPTS + 1):
    try:
        remove_scratch()
        break
    except StillInUse as error:
        if attempt == ATTEMPTS:
            fail(75, "%s (after %d attempts)" % (error, ATTEMPTS))
        time.sleep(PAUSE_SECONDS)
'
}

# Allocate this invocation the directory and record what cleanup must find
# again: its own device/inode and its root parent device/inode. Nothing is
# written to disk about the owner — there is no sidecar and no new schema.
launcher_derive_command_scratch() {
  local home="${1:-}" program python_bin record rest name scratch_identity root_identity
  [ "$#" -eq 1 ] || return "$TRELLIS_EX_USAGE"
  launcher_absolute_path_is_clean "$home" || return "$TRELLIS_EX_USAGE"
  command -v python3 >/dev/null 2>&1 || {
    launcher_error "python3 with descriptor-relative no-follow support is required for the command scratch directory"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  python_bin="$(command -v python3)" || return "$TRELLIS_EX_UNAVAILABLE"
  program="$(launcher_command_scratch_create_program)" || return "$TRELLIS_EX_UNAVAILABLE"
  record="$(/usr/bin/env LC_ALL=C "$python_bin" -I -c "$program" "$home")" || return "$?"
  case "$record" in
    *$'\t'*$'\t'*) ;;
    *) return "$TRELLIS_EX_STATE" ;;
  esac
  name="${record%%$'\t'*}"
  rest="${record#*$'\t'}"
  scratch_identity="${rest%%$'\t'*}"
  root_identity="${rest#*$'\t'}"
  case "$name" in .cmd.*) ;; *) return "$TRELLIS_EX_STATE" ;; esac
  case "${name#.cmd.}" in ''|*[!0-9a-f]*) return "$TRELLIS_EX_STATE" ;; esac
  [[ "$scratch_identity" =~ ^[0123456789]+:[0123456789]+$ ]] || return "$TRELLIS_EX_STATE"
  [[ "$root_identity" =~ ^[0123456789]+:[0123456789]+$ ]] || return "$TRELLIS_EX_STATE"
  LAUNCHER_COMMAND_SCRATCH_ROOT="$home/state/scratch"
  LAUNCHER_COMMAND_SCRATCH_NAME="$name"
  LAUNCHER_COMMAND_SCRATCH_IDENTITY="$scratch_identity"
  LAUNCHER_COMMAND_SCRATCH_ROOT_IDENTITY="$root_identity"
  LAUNCHER_COMMAND_SCRATCH="$LAUNCHER_COMMAND_SCRATCH_ROOT/$name"
}

# Remove exactly the recorded directory, or refuse. This is the same class of
# guarantee as launcher_remove_snapshot: it is not protection against an
# arbitrary same-UID process mutating the namespace concurrently.
launcher_remove_command_scratch() {
  local root="${1:-}" name="${2:-}" scratch_identity="${3:-}" root_identity="${4:-}" program python_bin
  [ "$#" -eq 4 ] || return "$TRELLIS_EX_USAGE"
  launcher_absolute_path_is_clean "$root" || return "$TRELLIS_EX_USAGE"
  case "$name" in .cmd.*) ;; *) return "$TRELLIS_EX_USAGE" ;; esac
  case "${name#.cmd.}" in ''|*[!0-9a-f]*) return "$TRELLIS_EX_USAGE" ;; esac
  [[ "$scratch_identity" =~ ^[0123456789]+:[0123456789]+$ ]] || return "$TRELLIS_EX_USAGE"
  [[ "$root_identity" =~ ^[0123456789]+:[0123456789]+$ ]] || return "$TRELLIS_EX_USAGE"
  command -v python3 >/dev/null 2>&1 || {
    launcher_error "python3 with descriptor-relative command scratch cleanup support is required"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  python_bin="$(command -v python3)" || return "$TRELLIS_EX_UNAVAILABLE"
  program="$(launcher_command_scratch_remove_program)" || return "$TRELLIS_EX_UNAVAILABLE"
  LC_ALL=C "$python_bin" -I -c "$program" "$root" "$name" "$scratch_identity" "$root_identity"
}

LAUNCHER_COMMAND_SCRATCH=""
LAUNCHER_COMMAND_SCRATCH_ROOT=""
LAUNCHER_COMMAND_SCRATCH_NAME=""
LAUNCHER_COMMAND_SCRATCH_IDENTITY=""
LAUNCHER_COMMAND_SCRATCH_ROOT_IDENTITY=""
LAUNCHER_EXECUTION_SNAPSHOT=""
LAUNCHER_EXECUTION_SNAPSHOT_STORE=""
LAUNCHER_EXECUTION_SNAPSHOT_VERSION=""

launcher_cleanup() {
  local snapshot="${LAUNCHER_EXECUTION_SNAPSHOT:-}" releases="${LAUNCHER_EXECUTION_SNAPSHOT_STORE:-}" version="${LAUNCHER_EXECUTION_SNAPSHOT_VERSION:-}" rc=0
  local scratch="${LAUNCHER_COMMAND_SCRATCH:-}" scratch_root="${LAUNCHER_COMMAND_SCRATCH_ROOT:-}"
  local scratch_name="${LAUNCHER_COMMAND_SCRATCH_NAME:-}"
  local scratch_identity="${LAUNCHER_COMMAND_SCRATCH_IDENTITY:-}"
  local scratch_root_identity="${LAUNCHER_COMMAND_SCRATCH_ROOT_IDENTITY:-}" scratch_rc=0
  LAUNCHER_EXECUTION_SNAPSHOT=""
  LAUNCHER_EXECUTION_SNAPSHOT_STORE=""
  LAUNCHER_EXECUTION_SNAPSHOT_VERSION=""
  LAUNCHER_COMMAND_SCRATCH=""
  LAUNCHER_COMMAND_SCRATCH_ROOT=""
  LAUNCHER_COMMAND_SCRATCH_NAME=""
  LAUNCHER_COMMAND_SCRATCH_IDENTITY=""
  LAUNCHER_COMMAND_SCRATCH_ROOT_IDENTITY=""
  if [ -n "$snapshot" ]; then
    if [ -z "$releases" ] || [ -z "$version" ] ||
      ! launcher_remove_snapshot "$releases" "$snapshot" "$version"; then
      launcher_error "could not clean release execution snapshot"
      rc="$TRELLIS_EX_UNAVAILABLE"
    fi
  elif [ -n "$releases" ] || [ -n "$version" ]; then
    if [ -z "$releases" ] || [ -z "$version" ] ||
      ! launcher_remove_owned_snapshots "$releases" "$version"; then
      launcher_error "could not clean release execution snapshot"
      rc="$TRELLIS_EX_UNAVAILABLE"
    fi
  fi
  # After the snapshot, so snapshot cleanup keeps its status precedence: both
  # failures report the same unavailable class, and the retained scratch is
  # named rather than silently guessed at.
  if [ -n "$scratch" ]; then
    if [ -z "$scratch_root" ] || [ -z "$scratch_name" ] || [ -z "$scratch_identity" ] ||
      [ -z "$scratch_root_identity" ]; then
      scratch_rc=1
    else
      launcher_remove_command_scratch "$scratch_root" "$scratch_name" "$scratch_identity" "$scratch_root_identity" ||
        scratch_rc=$?
    fi
    if [ "$scratch_rc" -eq 75 ]; then
      launcher_error "warning: a process this command started is still writing; left its scratch directory behind: $scratch"
    elif [ "$scratch_rc" -ne 0 ]; then
      launcher_error "could not clean command scratch directory: $scratch"
      rc="$TRELLIS_EX_UNAVAILABLE"
    fi
  fi
  return "$rc"
}

# Forward HUP, INT or TERM to the heavy child as itself. Until the child has
# acknowledged that its INT and QUIT dispositions are reset, a signal is only
# queued (first one wins) and replayed as that same signal once it has: an INT
# sent earlier would meet Bash's inherited ignore and be lost, and INT must
# still end in 130 and HUP in 129.
launcher_heavy_forward() {
  launcher_heavy_forwarded=1
  if [ "${launcher_heavy_ready:-0}" = 1 ]; then
    kill -s "$1" "$launcher_heavy_child" 2>/dev/null
  else
    launcher_heavy_early="${launcher_heavy_early:-$1}"
  fi
}

# Test hooks (spec 054), honoured only when the caller's environment carries
# TRELLIS_HEAVY_TEST=1, read as data and never evaluated. Prints `pause` for
# TRELLIS_HEAVY_TEST_PAUSE=launcher-startup (the child waits one second before
# resetting INT, so a test can land a signal before the acknowledgement) and
# `fail-ready` for TRELLIS_HEAVY_TEST_FAIL=launcher-ready (the child's
# acknowledgement cannot be written); nothing otherwise.
launcher_heavy_test_hook() {
  local vars
  vars="$(printf '%s' "${launcher_heavy_caller_env#v1:}" | /usr/bin/base64 -d 2>/dev/null | /usr/bin/tr '\000' '\n')" || return 0
  # Exact decoded lines, without an early-exiting reader closing a printf pipe.
  vars=$'\n'"$vars"$'\n'
  case "$vars" in *$'\nTRELLIS_HEAVY_TEST=1\n'*) ;; *) return 0 ;; esac
  case "$vars" in
    *$'\nTRELLIS_HEAVY_TEST_PAUSE=launcher-startup\n'*) printf 'pause\n' ;;
    *$'\nTRELLIS_HEAVY_TEST_FAIL=launcher-ready\n'*) printf 'fail-ready\n' ;;
  esac
}

# Metadata-only routes, like --version: neither needs the payload, so neither
# pays for a release verify or an execution snapshot.
#
# launcher_usage is a pinned copy of usage() in scripts/trellis, so `trellis
# help` prints this launcher's own command list. A launcher is installed by
# `trellis configure` from the release it configures, so the two agree unless a
# release was adopted without reconfiguring.
launcher_usage() {
  cat <<'EOF'
trellis — Trellis management dispatcher
Usage: trellis <command> [args...]
       trellis --version  (configured release; skips payload verification)

Local setup and release commands:
  configure     Configure local machine state and install the stable launcher
  fleet         Manage local fleet settings
  launchd       Install or remove local disk-janitor LaunchAgents
  release       Install, verify, list, locate, or adopt immutable releases
  registry      Import, list, rebuild, or annotate the local registry
  show-config   Print portable policy plus validated local machine context
  attach        Attach one checkout to an immutable release
  detach        Remove owned local attachment surfaces
  recover       Recover an interrupted attachment transaction
  relink        Repair local release anchors
  task          Materialize a local scheduled-task input

Existing commands:
  doctor        Diagnose (and --fix) inheritance health
  conformance  Verify live documentation path citations
  disk-janitor  Reclaim build caches, dead worktrees, package stores
  gc            Reclaim unreachable releases, native binaries, and stale staging
  onboard       Onboard a project into Trellis
  upgrade       Install, verify, and explicitly adopt a named immutable release
                (launcher-only route; not runnable from this dispatcher)
  mirror        Publish the verified immutable policy payload to a mirror
  sync          Sync Claude hooks into managed projects
  skills        Manage Trellis-owned user skills (list, import, link, unlink)
  roster        Manage local machine model roster (discover, show, gaps, probe, latch, unlatch, classify, migrate)
  lean-audit    Audit mature-repo bloat, oversized files, and redundant test suites
  worktree      Create/repair/launch a worktree with Trellis inheritance seeded
  usage         Query repository-local usage federation (query, refresh, backfill, doctor, strip, watch, report)
  reread        Write a short-lived, logged reread-guard override (reread override --session ID --reason WHY)
  hill-climb    Record, measure, validate and resume optimization campaigns
  heavy         Run a test command in one of the machine's heavy (or --light) slots (--check, --status)
  bench         Measure Trellis hook, lifecycle and gate latency in a sandbox (--suite hooks|lifecycle|gate, --n N)
  merge         Merge a PR the Trellis way: queue it for the laptop merge queue, or run the full gate (--wait, --status)
EOF
}

# `trellis heavy --check` and `--status` read the slot table. Everything between
# each `#@pin` and `#@end` is a verbatim copy of scripts/lib/heavy-supervisor.pl;
# scripts/tests/launcher-exec-snapshot.bats requires each block to occur in that
# file as is, and runs both against the same slot directories.
launcher_heavy_metadata_perl() {
  cat <<'TRELLIS_HEAVY_METADATA_PL'
use strict;
use warnings;
use Fcntl qw(:DEFAULT :flock);
use JSON::PP ();
use MIME::Base64 ();
use Time::HiRes ();

my $EX_CONFIG = 78;

sub fail {
  my ($code, $message) = @_;
  print STDERR "trellis heavy: $message\n";
  exit $code;
}

#@pin
my %caller;
if (defined $ENV{TRELLIS_HEAVY_CALLER_ENV}) {
  my $blob = $ENV{TRELLIS_HEAVY_CALLER_ENV};
  $blob =~ s/^v1:// or fail($EX_CONFIG, 'unrecognised caller environment encoding from the launcher');
  for my $pair (split /\0/, MIME::Base64::decode_base64($blob)) {
    my ($key, $value) = split /=/, $pair, 2;
    $caller{$key} = $value if defined $value && length $key;
  }
} else {
  %caller = %ENV;
}
delete $caller{TRELLIS_HEAVY_CALLER_ENV};

my $test_mode = ($caller{TRELLIS_HEAVY_TEST} // '') eq '1';
sub test_knob { my $name = shift; return $test_mode ? $caller{$name} : undef; }

my $home = $ENV{TRELLIS_HOME} // '';
if ($home eq '') {
  length($ENV{HOME} // '') or fail($EX_CONFIG, 'HOME is required when TRELLIS_HOME is unset');
  $home = "$ENV{HOME}/.trellis";
}
my $config = "$home/config.json";
my $dir = "$home/locks/heavy";
my $override = test_knob('TRELLIS_HEAVY_DIR');
$dir = $override if defined $override && length $override;

my %POOL = (
  heavy => {key => 'heavy_slots',       default => 2, prefix => 'slot'},
  light => {key => 'heavy_light_slots', default => 4, prefix => 'light'},
  overflow => {prefix => 'gate-overflow'},
  admission => {prefix => 'gate-admission'},
  repo => {prefix => 'gate-repo'},
);

# Slot counts per pool: heavy_slots (absent means 2) and heavy_light_slots
# (absent means 4), each a JSON integer >= 1. Re-read on every poll. Returns
# ({heavy => N, light => L}) or (undef, one-line reason).
sub read_slots {
  # Only the embedded launcher metadata program defines this lexical cache
  # accessor. The standalone supervisor still reads afresh on every poll.
  return launcher_metadata_config() if defined &launcher_metadata_config;
  sysopen(my $fh, $config, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
    or return (undef, "cannot read machine config $config: $!");
  my $text = -f $fh ? _pp_slurp($fh, 1048576) : undef;
  close $fh;
  return (undef, "cannot read regular machine config $config") unless defined $text;
  return slot_counts($text);
}

sub slot_counts {
  my ($text) = @_;
  my $data = eval { JSON::PP->new->utf8->allow_bignum->decode($text) };
  return (undef, "machine config is not a JSON object: $config") unless ref $data eq 'HASH';
  my %n;
  for my $p (qw(heavy light)) {
    my $key = $POOL{$p}{key};
    if (!exists $data->{$key}) {
      $n{$p} = $POOL{$p}{default};
      next;
    }
    my $encoded = JSON::PP->new->allow_nonref->allow_bignum->canonical->encode($data->{$key});
    return (undef, "$key must be an integer >= 1 (found $encoded) in $config") unless $encoded =~ /\A[1-9][0-9]{0,5}\z/;
    $n{$p} = $encoded + 0;
  }
  $n{gate} = 1;
  if (exists $data->{process_gate_slots}) {
    my $raw = $data->{process_gate_slots};
    my $encoded = JSON::PP->new->allow_nonref->allow_bignum->encode($raw);
    if (!ref($raw) && $encoded =~ /\A[12]\z/) {
      $n{gate} = 0 + $encoded;
    } else {
      $n{gate_warning} = 'process_gate_slots must be an integer 1 or 2; using 1';
    }
  }
  return (\%n);
}

# The slot directory is private: mode 700, a real directory, owned by us.
sub prepare_dir {
  my $parent = $dir;
  $parent =~ s{/[^/]+/?$}{};
  for my $path ($parent, $dir) {
    next if $path eq '' || -e $path || -l $path;
    mkdir($path, 0700) or $!{EEXIST} or return "cannot create slot directory $path: $!";
  }
  my @st = lstat($dir);
  return "slot directory is missing: $dir" unless @st;
  return "slot directory must be a real directory, not a symlink: $dir" if -l _ || !-d _;
  return "slot directory must be owned by uid $<: $dir" unless $st[4] == $<;
  return sprintf('slot directory must have mode 700, found %03o: %s', $st[2] & 07777, $dir) if $st[2] & 077;
  return undef;
}

sub dir_id {
  my @st = stat($dir) or return undef;
  return "$st[0]:$st[1]";
}

sub slot_path { my ($p, $i) = @_; return "$dir/$POOL{$p}{prefix}-$i.lock"; }
sub info_path { my ($p, $i) = @_; return "$dir/$POOL{$p}{prefix}-$i.info"; }
sub token_path { my ($p, $i) = @_; return "$dir/$POOL{$p}{prefix}-$i.token"; }

# The holder's ownership token: written under the lock right after acquiring,
# removed while still holding just before release. Present means the holder
# has not released; nobody else can write one while the lock is held.
sub read_token {
  my ($p, $i) = @_;
  # A token is only a regular file of ours, mode 600, never reached through a
  # symlink; anything else is no token at all.
  sysopen(my $fh, token_path($p, $i), O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or return undef;
  my @st = stat($fh);
  unless (@st && -f _ && $st[4] == $< && ($st[2] & 07777) == 0600) {
    close $fh;
    return undef;
  }
  my $line = <$fh>;
  close $fh;
  return undef unless defined $line;
  chomp $line;
  return $line;
}

# Open (creating when absent) one slot file: O_NOFOLLOW, mode 600, never deleted.
sub open_slot {
  my ($p, $i) = @_;
  sysopen(my $fh, slot_path($p, $i), O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK, 0600) or return undef;
  my @st = stat($fh);
  # Existing ordinary/light permits may be pre-created in the private
  # directory. Only the new gate-specific locks require mode 0600.
  unless (@st && -f _ && $st[4] == $< &&
      ($p eq 'heavy' || $p eq 'light' || ($st[2] & 07777) == 0600)) {
    close $fh;
    return undef;
  }
  return $fh;
}

# Highest slot index present on disk, so retired slots stay visible.
sub max_slot_on_disk {
  my $p = shift;
  my $max = 0;
  opendir(my $dh, $dir) or return 0;
  for (readdir $dh) { $max = $1 if /^\Q$POOL{$p}{prefix}\E-([1-9][0-9]*)\.lock$/ && $1 > $max; }
  closedir $dh;
  return $max;
}

# The status probe: try LOCK_NB on a fresh description and release at once.
sub slot_is_held {
  my ($p, $i) = @_;
  return 0 unless -e slot_path($p, $i);
  my $fh = open_slot($p, $i) or return 0;
  my $held = !flock($fh, LOCK_EX | LOCK_NB) && ($!{EAGAIN} || $!{EWOULDBLOCK});
  close $fh;
  return $held;
}

sub read_info {
  my ($p, $i) = @_;
  open(my $fh, '<', info_path($p, $i)) or return undef;
  my $line = <$fh>;
  close $fh;
  return undef unless defined $line;
  chomp $line;
  my @fields = split /\t/, $line, 4;
  return @fields == 4 ? \@fields : undef;
}

sub held_summary {
  my ($p, $n) = @_;
  my @held;
  my $max = max_slot_on_disk($p);
  $max = $n if $n > $max;
  for my $i (($p eq 'heavy' ? (0) : ()), 1 .. $max) {
    next unless slot_is_held($p, $i);
    my $info = read_info($p, $i);
    push @held, "$i=" . ($info ? "$info->[1]/$info->[0]" : 'unknown');
  }
  return @held ? join(' ', @held) : 'none';
}

# Gate metadata never substitutes for a live, token-matched permit. Primary
# and overflow use separate records; overflow's token lives on its borrowed
# ordinary slot. Readers may get an unknown result while a holder exits.
sub monotime { return Time::HiRes::clock_gettime(Time::HiRes::CLOCK_MONOTONIC()); }
sub gate_path { return "$dir/gate-$_[0].json"; }

sub read_gate_record {
  my $kind = shift;
  sysopen(my $fh, gate_path($kind), O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or return undef;
  my @st = stat($fh);
  return undef unless @st && -f _ && $st[4] == $< && ($st[2] & 07777) == 0600 && $st[7] <= 32768;
  my $text = '';
  return undef unless defined(sysread($fh, $text, 32769)) && length($text) <= 32768;
  my $record = eval { JSON::PP->new->utf8->decode($text) };
  return ref($record) eq 'HASH' ? $record : undef;
}

sub write_gate_record {
  my ($kind, $record) = @_;
  my $path = gate_path($kind);
  my $tmp = "$path.tmp.$$";
  my $bytes = JSON::PP->new->utf8->encode($record);
  return 0 if length($bytes) > 32768;
  sysopen(my $fh, $tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600) or return 0;
  my $written = print {$fh} $bytes;
  my $closed = close $fh;
  return 1 if $written && $closed && rename($tmp, $path);
  unlink $tmp;
  return 0;
}

sub try_slot {
  my $fh = open_slot(@_) or return (undef, 'invalid');
  return ($fh, undef) if flock($fh, LOCK_EX | LOCK_NB);
  return (undef, ($!{EAGAIN} || $!{EWOULDBLOCK}) ? 'held' : 'invalid');
}

sub gate_live {
  my ($kind) = @_;
  my ($p, $i) = $kind eq 'primary' ? ('heavy', 0) : ('overflow', 1);
  # Status must not claim a failed probe means a vacant position. Missing
  # paths are free, but existing unreadable or corrupt lock files are unknown.
  if (!lstat(slot_path($p, $i))) { return $!{ENOENT} ? undef : {}; }
  my ($free, $state) = try_slot($p, $i);
  return undef if $free;
  return {} unless $state eq 'held';
  my $r = read_gate_record($kind) or return {};
  my ($slot, $token, $repo, $since, $worktree, $paths) = @$r{qw(slot token repo since worktree paths)};
  return {} unless defined $slot && ($kind eq 'primary' ? $slot eq '0' : $slot =~ /\A[1-9][0-9]{0,5}\z/);
  return {} unless defined $token && $token =~ /\A[0-9a-f]{32}\z/ && (read_token('heavy', $slot) // '') eq $token;
  return {} if $kind eq 'overflow' && !slot_is_held('heavy', $slot);
  # An unknown identity can hold the primary exclusively, but never overlap.
  return $r unless defined $repo;
  return {} unless $repo =~ /\A[0-9]+:[0-9]+\z/ && slot_is_held('repo', $repo)
    && defined $since && $since =~ /\A[0-9]+(?:\.[0-9]+)?\z/
    && defined $worktree && $worktree =~ m{\A/} && (!defined $paths || ref($paths) eq 'ARRAY');
  return $r;
}

sub gate_status {
  my ($n) = @_;
  my $primary = gate_live('primary');
  my $overflow = gate_live('overflow');
  my $last = read_gate_record('last') // {};
  my $reason = $last->{reason} // 'none';
  $reason = 'none' unless $reason =~ /\A(?:same-repo|ordinary-full|load|memory|swap|disk|probe-unknown|stagger|config|gate-full|none)\z/;
  my $detail = ($reason ne 'none' && defined $last->{detail} && !ref($last->{detail})
    && $last->{detail} =~ /\A[\x20-\x7e]{1,160}\z/) ? " ($last->{detail})" : '';
  my $effective = 1;
  my $sole = $primary // $overflow;
  if ($n->{gate} == 2 && (!$overflow || (defined $overflow->{slot} && $overflow->{slot} <= $n->{heavy}))) {
    if (($primary && $overflow && $primary->{repo} && $overflow->{repo}) ||
        ($sole && $sole->{repo} && ($last->{token} // '') eq $sole->{token}
         && $reason eq 'none' && ($last->{at} // '') =~ /\A[0-9]+(?:\.[0-9]+)?\z/
         && monotime() - $last->{at} >= 0 && monotime() - $last->{at} <= 5)) {
      $effective = 2;
    }
  }
  print "process_gate_slots=$n->{gate} effective_process_gate_slots=$effective last-denial=$reason$detail\n";
  for my $row (['primary', $primary], ['overflow', $overflow]) {
    my ($kind, $r) = @$row;
    my $label = "process-gate $kind";
    if (!$r) {
      print "$label: free\n";
    } elsif (!defined $r->{slot}) {
      print "$label: held (ownership unverified)\n";
    } else {
      my $info = read_info('heavy', $r->{slot});
      my $borrow = $kind eq 'overflow' ? " borrowed=slot-$r->{slot}" : '';
      my $drain = $kind eq 'overflow' && $effective == 1 ? ' (draining)' : '';
      my $where = defined $r->{worktree} ? ' worktree=' . shell_quote($r->{worktree}) : '';
      print "$label: held$drain$borrow", ($info ? " pid=$info->[0]" : ''), $where, holder_commit($info), "\n";
    }
  }
}

# The commit a process-gate holder is testing, from the PG_TESTS_HEAD its
# argv carries, so a waiting caller can tell whose push holds the slot.
sub holder_commit {
  my $info = shift;
  return '' unless $info && $info->[3] =~ /(?:\A|\s)PG_TESTS_HEAD=([0-9a-f]{7,64})(?=\s|\z)/;
  return " commit=$1";
}

# Bash %q-compatible quoting, so the info file's argv field round-trips through
# `eval "set -- $field"`.
sub shell_quote {
  my $s = shift;
  return "''" if $s eq '';
  return $s if $s =~ m{^[A-Za-z0-9_@%+=:,./-]+$};
  if ($s =~ /[\x00-\x1f\x7f]/) {
    (my $q = $s) =~ s/([\\'])/\\$1/g;
    $q =~ s/\t/\\t/g;
    $q =~ s/\n/\\n/g;
    $q =~ s/\r/\\r/g;
    $q =~ s/([\x00-\x1f\x7f])/sprintf('\\x%02x', ord $1)/ge;
    return "\$'$q'";
  }
  (my $q = $s) =~ s/'/'\\''/g;
  return "'$q'";
}
#@end

#@pin
my $mode = shift @ARGV // '';

if ($mode eq 'check') {
  my ($n, $why) = read_slots();
  fail($EX_CONFIG, $why) unless $n;
  my $problem = prepare_dir();
  fail($EX_CONFIG, $problem) if $problem;
  for my $p (qw(admission overflow)) {
    my $fh = open_slot($p, 1) or fail($EX_CONFIG, "cannot open $p permit in $dir");
  }
  my $primary = open_slot('heavy', 0) or fail($EX_CONFIG, "cannot open primary permit in $dir");
  print STDERR "trellis heavy: $n->{gate_warning}\n" if $n->{gate_warning};
  print "trellis heavy: ok (heavy_slots=$n->{heavy}, heavy_light_slots=$n->{light}, process_gate_slots=$n->{gate}, process_gate_protocol=2, slots in $dir)\n";
  exit 0;
}

if ($mode eq 'status') {
  my ($n, $why) = read_slots();
  fail($EX_CONFIG, $why) unless $n;
  my $problem = prepare_dir();
  fail($EX_CONFIG, $problem) if $problem;
  print STDERR "trellis heavy: $n->{gate_warning}\n" if $n->{gate_warning};
  print "heavy_slots=$n->{heavy} heavy_light_slots=$n->{light} dir=$dir\n";
  gate_status($n);
  for my $p (qw(heavy light)) {
    my $label = $POOL{$p}{prefix};
    my $max = max_slot_on_disk($p);
    $max = $n->{$p} if $n->{$p} > $max;
    for my $i (($p eq 'heavy' ? (0) : ()), 1 .. $max) {
      my $retired = $i > $n->{$p} ? ' (retired)' : '';
      if (!slot_is_held($p, $i)) {
        print "$label $i: free$retired\n";
        next;
      }
      my $info = read_info($p, $i);
      if ($info) {
        print "$label $i: held$retired lane=$info->[1] pid=$info->[0] since=$info->[2]", holder_commit($info), " argv=$info->[3]\n";
      } else {
        print "$label $i: held$retired unknown\n";
      }
    }
  }
  exit 0;
}
#@end
exit 2;
TRELLIS_HEAVY_METADATA_PL
}

# One closed-environment Perl operation validates config for every metadata
# route. The appended pinned supervisor helpers reuse this lexical object.
launcher_metadata_perl() {
  cat <<'TRELLIS_METADATA_PL'
use strict;
use warnings;
BEGIN {
  eval {
    require JSON::PP;
    if (($ARGV[0] // '') eq 'check' || ($ARGV[0] // '') eq 'status') {
      require Fcntl; require MIME::Base64;
    }
    1;
  } or do { print STDERR "trellis: metadata Perl modules are unavailable\n"; exit 5; };
}
my $metadata_mode = shift @ARGV // '';
my $metadata_argc = shift @ARGV // 0;
my $metadata_home = $ENV{TRELLIS_HOME} // '';
my $metadata_path = "$metadata_home/config.json";
my $metadata_legacy_json = 1;
my $metadata_schema_literal;
sub metadata_error { print STDERR "trellis: $_[0]\n"; exit 4; }

# JSON::PP owns grammar/value decoding. Express jq's legacy token spellings
# in standard JSON and bound its object-key/array stack before one decode.
sub metadata_json_text {
  my ($raw) = @_;
  if ($raw =~ s/^\xEF\xBB\xBF//) { $metadata_legacy_json = 0; }
  my $nul = index($raw, "\0");
  return undef if $nul >= 0; # NUL is malformed on every host (jq1.7/1.8 differ).
  my $text = $raw;
  # ASCII cannot contain malformed UTF8 or Unicode noncharacters. Keep every
  # JSON/field check, but load the strict decoder only when raw bytes need it.
  if ($raw =~ /[\x80-\xff]/) {
    eval { require Encode; 1 }
      or do { print STDERR "trellis: metadata Perl modules are unavailable\n"; exit 5; };
    $text = eval { Encode::decode('UTF-8', $raw, Encode::FB_CROAK()) };
    return undef unless defined $text;
    # Constant-time byte offsets, including on Linux Perl5.44.
    utf8::encode($text);
  }
  my ($out, $i, $depth, $top_key) = ('', 0, 0, '');
  while ($i < length $text) {
    my $c = substr($text, $i, 1);
    if ($c eq '"') {
      my $string_start = $i;
      $out .= $c; ++$i;
      my $closed = 0;
      while ($i < length $text) {
        $c = substr($text, $i++, 1);
        if ($c eq '"') { $out .= $c; $closed = 1; last; }
        if ($c eq '\\') {
          my $escape = substr($text, $i++, 1);
          if ($escape eq 'u') {
            my $hex = substr($text, $i, 4);
            return undef unless $hex =~ /\A[0-9a-fA-F]{4}\z/;
            $i += 4;
            my $code = hex $hex;
            if ($code >= 0xd800 && $code <= 0xdbff) {
              my $pair = substr($text, $i, 6);
              return undef unless $pair =~ /\A\\u([0-9a-fA-F]{4})\z/ && hex($1) >= 0xdc00 && hex($1) <= 0xdfff;
              $out .= '\\u'.$hex.$pair; $i += 6;
            } elsif ($code >= 0xdc00 && $code <= 0xdfff) {
              $out .= '\\ufffd'; $metadata_legacy_json = 0;
            } else { $out .= '\\u'.$hex; }
          } else { $out .= '\\'.$escape; }
        } else { $out .= $c; }
      }
      return undef unless $closed;
      if ($depth == 2) {
        # Anchored lookahead never copies the unconsumed file for each key.
        pos($text) = $i;
        if ($text =~ /\G[ \t\r\n]*:/gc) {
          $top_key = eval { JSON::PP->new->utf8->decode(substr($text, $string_start, $i-$string_start)) } // '';
        } elsif ($top_key eq 'schema_version') {
          $metadata_schema_literal = 'not-a-number';
        }
      }
      next;
    }
    if ($c =~ /[\{\[]/) {
      $metadata_schema_literal = 'not-a-number' if $depth == 2 && $top_key eq 'schema_version';
      $depth += $c eq '{' ? 2 : 1;
      return undef if $depth > 256;
      $out .= $c; ++$i; next;
    }
    if ($c =~ /[\}\]]/) { $depth -= $c eq '}' ? 2 : 1; $out .= $c; ++$i; next; }
    if ($c =~ /[\s,:]/) { $out .= $c; ++$i; next; }
    my $start = $i;
    ++$i while $i < length($text) && substr($text, $i, 1) !~ /[\s\[\]\{\},:"]/;
    return undef if $i == $start;
    my $token = substr($text, $start, $i-$start);
    my $output_start = length $out;
    if ($token =~ /[eE][+-]?([0-9]+)\z/ && length($1) > 6) {
      return undef; # bounded literal work; never expand arbitrary exponents
    }
    if ($token =~ /\A[+-]?nan\z/i) { $out .= 'null'; $metadata_legacy_json = 0; }
    elsif ($token =~ /\A([+-]?)inf(?:inity)?\z/i) { $out .= ($1 eq '-' ? '-' : '').'1.7976931348623157e308'; $metadata_legacy_json = 0; }
    elsif ($token =~ /\A([+-]?)([0-9]*)(?:\.([0-9]*))?([eE][+-]?[0-9]+)?\z/ && length(($2 // '').($3 // ''))) {
      my ($sign,$int,$frac,$exp) = ($1,$2,$3,$4 // '');
      $metadata_legacy_json = 0 unless $token =~ /\A-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?\z/;
      $int =~ s/^0+(?=[0-9])//; $int = '0' unless length $int;
      $out .= ($sign eq '-' ? '-' : '').$int.(defined($frac) ? '.'.(length($frac) ? $frac : '0') : '').$exp;
    } else { $out .= $token; }
    $metadata_schema_literal = substr($out, $output_start) if $depth == 2 && $top_key eq 'schema_version';
  }
  return $out;
}
sub metadata_encoded { JSON::PP->new->allow_nonref->canonical->encode($_[0]); }
sub metadata_string { defined($_[0]) && !ref($_[0]) && metadata_encoded($_[0]) =~ /\A"/; }
sub metadata_clean { metadata_string($_[0]) && $_[0] !~ /[\x00\x09\x0a\x0d]/; }
sub metadata_absolute { metadata_clean($_[0]) && $_[0] =~ m{\A/[^/]} && $_[0] !~ m{(?:\A|/)\.\.?(?:/|\z)}; }
sub metadata_closed {
  my ($v,$required,$optional) = @_;
  return 0 unless ref($v) eq 'HASH';
  my %allowed = map { $_ => 1 } (@$required,@$optional);
  return 0 if grep { !exists $allowed{$_} } keys %$v;
  return 0 if grep { !exists $v->{$_} } @$required;
  return 1;
}
sub metadata_fleet_name { metadata_clean($_[0]) && $_[0] =~ /\A[a-z0-9][a-z0-9._-]{0,63}\z/; }
sub metadata_fleet {
  my ($v) = @_;
  return 0 unless metadata_closed($v,['discovery_roots'],['shared_infra_root']);
  my $roots = $v->{discovery_roots};
  return 0 unless ref($roots) eq 'ARRAY' && @$roots;
  my %seen;
  for (@$roots) { return 0 unless metadata_absolute($_) && !$seen{$_}++; }
  return !exists($v->{shared_infra_root}) || metadata_absolute($v->{shared_infra_root});
}
sub metadata_one {
  my ($number) = @_;
  return 0 unless defined($number) && $number =~ /\A([0-9]+)(?:\.([0-9]+))?(?:[eE]([+-]?[0-9]+))?\z/;
  my ($int,$frac,$exp) = ($1,$2 // '',$3 // '0');
  my $significand = $int.$frac; $significand =~ s/^0+//; $significand =~ s/0+\z//;
  return 0 unless $significand eq '1';
  my $all = $int.$frac; $all =~ /(0*)\z/;
  my $needed = length($frac)-length($1);
  $exp =~ s/^\+//; $exp =~ s/^(-?)0+(?=[0-9])/$1/; $exp = '0' if $exp eq '-0';
  return $exp eq "$needed";
}
sub metadata_valid {
  my ($v) = @_;
  # Leave process_gate_slots and the overflow tuning keys for the heavy supervisor to diagnose.
  return 0 unless metadata_closed($v,[qw(schema_version source_root release_remote active_cli_release default_fleet fleets)],['$schema',qw(heavy_slots heavy_light_slots process_gate_slots process_gate_max_hold_seconds process_gate_overflow_load_per_cpu process_gate_overflow_disk_floor_gib process_gate_overflow_disk_floor_pct projects)]);
  return 0 if exists($v->{'$schema'}) && !(metadata_clean($v->{'$schema'}) && length($v->{'$schema'}));
  return 0 unless metadata_one($metadata_schema_literal);
  return 0 unless metadata_absolute($v->{source_root}) && metadata_clean($v->{release_remote}) && length($v->{release_remote});
  return 0 unless metadata_clean($v->{active_cli_release}) && $v->{active_cli_release} =~ /\A[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?\z/;
  return 0 unless metadata_fleet_name($v->{default_fleet});
  my $fleets = $v->{fleets};
  return 0 unless ref($fleets) eq 'HASH' && keys(%$fleets) && defined($fleets->{$v->{default_fleet}});
  for (keys %$fleets) { return 0 unless metadata_fleet_name($_) && metadata_fleet($fleets->{$_}); }
  return 1;
}
open(my $metadata_fh, '<', $metadata_path) or metadata_error("machine config failed validation: $metadata_path");
# Metadata alone has a byte budget; executable/canonical authority is unchanged.
my $metadata_limit = 32768;
my $metadata_raw = '';
while (length($metadata_raw) <= $metadata_limit) {
  my $n = read($metadata_fh, $metadata_raw, $metadata_limit+1-length($metadata_raw), length($metadata_raw));
  metadata_error("machine config failed validation: $metadata_path") unless defined $n;
  last if $n == 0;
}
my @metadata_stat = stat($metadata_fh); close $metadata_fh;
metadata_error("machine config failed validation: $metadata_path") unless @metadata_stat;
my $metadata_bytes = $metadata_stat[7];
if ($metadata_bytes > $metadata_limit || length($metadata_raw) > $metadata_limit) {
  metadata_error("metadata configuration exceeds $metadata_limit-byte limit (actual $metadata_bytes bytes): $metadata_path; command execution is unaffected");
}
metadata_error("machine config failed validation: $metadata_path") if $metadata_bytes != length($metadata_raw);
my $metadata_normal = metadata_json_text($metadata_raw);
my $metadata_data = eval { defined($metadata_normal) ? JSON::PP->new->utf8->max_depth(512)->decode($metadata_normal) : undef };
metadata_error("machine config failed validation: $metadata_path") unless metadata_valid($metadata_data);
if ($metadata_mode eq 'version') {
  if ($metadata_argc != 1) { print STDERR "trellis: --version takes no arguments\n"; exit 2; }
  print "trellis $metadata_data->{active_cli_release} (configured; not verified)\n"; exit 0;
}
if ($metadata_mode eq 'help') { exit 0; }
# Exists only in this trusted program: no environment or serialized cache.
sub launcher_metadata_config {
  return (undef,"machine config is not a JSON object: $metadata_path") unless $metadata_legacy_json;
  # JSON::PP may round numbers; the supervisor can validate the literal.
  return slot_counts($metadata_raw);
}
unshift @ARGV, $metadata_mode;
TRELLIS_METADATA_PL
  case "${1:-}" in
    check|status) launcher_heavy_metadata_perl ;;
  esac
}

launcher_metadata() {
  local home="$1" mode="$2" argc="$3" perl_bin program status
  perl_bin="$(command -v perl)" || {
    printf '%s\n' 'trellis: perl is required to read machine configuration' >&2
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  program="$(launcher_metadata_perl "$mode")" || return "$TRELLIS_EX_UNAVAILABLE"
  /usr/bin/env -i "HOME=${HOME-}" "TRELLIS_HOME=$home" \
    "TRELLIS_HEAVY_CALLER_ENV=$launcher_heavy_caller_env" \
    'PATH=/usr/bin:/bin:/usr/sbin:/sbin' "$perl_bin" -e "$program" "$mode" "$argc"
  status=$?
  if [ "$status" -eq 0 ] && [ "$mode" = help ]; then launcher_usage; fi
  return "$status"
}

trap 'launcher_cleanup' EXIT
trap 'launcher_cleanup; exit 129' HUP
trap 'launcher_cleanup; exit 130' INT
trap 'launcher_cleanup; exit 143' TERM
# Select only the T55-published immutable companion under the once-resolved
# home. Old scaffolds and an intentionally unpaired launcher keep the complete
# legacy verifier. Metadata/heavy remain there until T59/T60 qualify them.
launcher_native_run_if_available() {
  local home="$1" native rc
  shift
  case "${1:-}" in
    ''|help|-h|--help|--version) return 10 ;;
    hill-climb)
      # Only the shell verifier implements the measurement environment relay.
      if [ "${2-}" = measure ]; then return 10; fi
      ;;
    heavy)
      if [ "$#" -eq 2 ]; then
        case "$2" in --check|--status) return 10 ;; esac
      fi
      ;;
  esac
  native="$(launcher_native_companion_path "$home")"
  rc=$?
  case "$rc" in
    0) ;;
    10) return 10 ;;
    *) launcher_die "$TRELLIS_EX_STATE" "installed launcher companion pin is invalid" ;;
  esac
  [ -f "$native" ] && [ ! -L "$native" ] && [ -x "$native" ] ||
    launcher_die "$TRELLIS_EX_STATE" "installed launcher companion is unavailable: $native"
  "$native" launcher protocol-v1 >/dev/null 2>&1
  rc=$?
  case "$rc" in
    0) ;;
    5) return 10 ;; # verified T70 scaffold: legacy enforcement, never an allow
    *) launcher_die "$TRELLIS_EX_UNAVAILABLE" "installed launcher companion protocol is unavailable" ;;
  esac
  # T55 verifies these private immutable bytes at publication; doctor rehashes
  # them. The pinned companion is installed-launcher trust root, not a target
  # payload and not rehashed on every call. It proves the selected payload
  # before execution and retains its proof through child completion.
  exec /usr/bin/env -i \
    "HOME=${HOME-}" "TRELLIS_HOME=$home" "SSH_AUTH_SOCK=${SSH_AUTH_SOCK-}" \
    "TRELLIS_ATTACH_CALLER_PATH=$launcher_attach_caller_path" \
    "TRELLIS_HEAVY_CALLER_ENV=$launcher_heavy_caller_env" \
    'PATH=/usr/bin:/bin:/usr/sbin:/sbin' \
    "$native" launcher run-v1 -- "$@"
}

launcher_main() {
  local home_candidate home user_home config releases release_dir version cli payload snapshot snapshot_info release_json_sha256 ssh_auth_sock child_status cleanup_status command_scratch
  local -a attach_environment
  if [ "${1:-}" = "hook" ]; then
    [ -n "${TRELLIS_HOME:-}" ] ||
      launcher_die "$TRELLIS_EX_USAGE" "TRELLIS_HOME is required for SessionStart hook routes"
    [ -n "${HOME:-}" ] ||
      launcher_die "$TRELLIS_EX_USAGE" "HOME is required for SessionStart hook routes"
    launcher_absolute_path_is_clean "$HOME" ||
      launcher_die "$TRELLIS_EX_USAGE" "HOME must be an absolute canonical directory for SessionStart hook routes"
    user_home="$(launcher_real_directory "$HOME")" ||
      launcher_die "$TRELLIS_EX_STATE" "HOME is unavailable or not a real directory for SessionStart hook routes"
    [ "$user_home" = "$HOME" ] ||
      launcher_die "$TRELLIS_EX_USAGE" "HOME must be an absolute canonical directory for SessionStart hook routes"
    HOME="$user_home"
    export HOME
  fi


  if [ -n "${TRELLIS_HOME:-}" ]; then
    home_candidate="$TRELLIS_HOME"
  else
    [ -n "${HOME:-}" ] || launcher_die "$TRELLIS_EX_USAGE" "HOME is required when TRELLIS_HOME is unset"
    home_candidate="${HOME%/}/.trellis"
  fi
  while [ "${home_candidate%/}" != "$home_candidate" ] && [ "$home_candidate" != "/" ]; do
    home_candidate="${home_candidate%/}"
  done
  launcher_absolute_path_is_clean "$home_candidate" ||
    launcher_die "$TRELLIS_EX_USAGE" "TRELLIS_HOME must be an absolute, canonical path without traversal: $home_candidate"
  launcher_private_directory "$home_candidate" ||
    launcher_die "$TRELLIS_EX_STATE" "Trellis home is missing, not private, or not a real directory: $home_candidate"
  home="$(launcher_real_directory "$home_candidate")" ||
    launcher_die "$TRELLIS_EX_STATE" "could not canonicalize Trellis home: $home_candidate"

  TRELLIS_HOME="$home"
  export TRELLIS_HOME
  launcher_native_run_if_available "$home" "$@"

  config="$home/config.json"
  launcher_private_config "$config" ||
    launcher_die "$TRELLIS_EX_STATE" "machine config is missing, not private, or not a regular file: $config"
  # Metadata never needs the native companion, jq, a release or command
  # scratch. Its single closed-environment Perl operation owns admission.
  case "${1:-}" in
    --version) launcher_metadata "$home" version "$#"; return $? ;;
    ''|help|-h|--help) launcher_metadata "$home" help "$#"; return $? ;;
    heavy)
      if [ "$#" -eq 2 ]; then
        case "$2" in
          --check|--status) launcher_metadata "$home" "${2#--}" "$#"; return $? ;;
        esac
      fi
      ;;
  esac
  command -v jq >/dev/null 2>&1 ||
    launcher_die "$TRELLIS_EX_UNAVAILABLE" "jq is required to read machine configuration"
  TRELLIS_HOME="$home"
  export TRELLIS_HOME
  launcher_validate_machine_config "$config" ||
    launcher_die "$TRELLIS_EX_STATE" "machine config failed validation: $config"
  version="$(jq -r '.active_cli_release' "$config")" ||
    launcher_die "$TRELLIS_EX_STATE" "could not read active_cli_release from $config"

  command -v git >/dev/null 2>&1 ||
    launcher_die "$TRELLIS_EX_UNAVAILABLE" "git is required to verify immutable releases"

  releases="$home/releases"
  if [ -L "$releases" ]; then
    launcher_die "$TRELLIS_EX_STATE" "release store must not be a symlink: $releases"
  fi
  [ -d "$releases" ] ||
    launcher_die "$TRELLIS_EX_UNAVAILABLE" "release store is unavailable: $releases"
  [ "$(launcher_real_directory "$releases")" = "$home/releases" ] ||
    launcher_die "$TRELLIS_EX_STATE" "release store escapes canonical Trellis home: $releases"

  release_dir="$releases/$version"
  if [ ! -e "$release_dir" ] && [ ! -L "$release_dir" ]; then
    # Before the active release exists, the fixed launcher owns precisely one
    # route. It installs the configured version without invoking a mutable
    # dispatcher or release-script pathname, then returns to the caller.
    launcher_bootstrap_release_install "$home" "$config" "$releases" "$version" "$@"
    child_status=$?
    launcher_cleanup
    cleanup_status=$?
    trap - EXIT HUP INT TERM
    if [ "$cleanup_status" -gt "$child_status" ]; then
      child_status="$cleanup_status"
    fi
    return "$child_status"
  fi
  [ ! -L "$release_dir" ] && [ -d "$release_dir" ] ||
    launcher_die "$TRELLIS_EX_STATE" "configured release is not a real directory: $release_dir"
  [ "$(launcher_real_directory "$release_dir")" = "$releases/$version" ] ||
    launcher_die "$TRELLIS_EX_STATE" "configured release escapes release store: $release_dir"

  # One private command directory per invocation, derived under the already
  # validated home and handed to every child below as TMPDIR. Nothing ambient
  # reaches here: the POSIX bootstrap dropped the caller's TMPDIR before this
  # shell started, and the derivation reads only the validated home. It is
  # armed before the sealed snapshot so the snapshot producer's own heredocs
  # and helper temporaries already allocate inside it.
  launcher_derive_command_scratch "$home" ||
    launcher_die "$?" "could not derive a private command scratch directory under: $home/state/scratch"
  command_scratch="$LAUNCHER_COMMAND_SCRATCH"
  TMPDIR="$command_scratch"
  export TMPDIR

  # Select a complete, verified payload before any executable path is chosen.
  # Never hand the installed release path to a child: the only executable
  # payload is a sealed execution snapshot of its exact release.json.
  # Arm the release-store cleanup context before command substitution starts.
  # The producer records the owning shell in the sidecar of any directory it
  # creates; cleanup can recover that directory if the substitution returns
  # during a signal handoff. A persistent snapshot is not cleaned up; a per-run
  # one (older payloads) is, on the way out.
  LAUNCHER_EXECUTION_SNAPSHOT_STORE="$releases"
  LAUNCHER_EXECUTION_SNAPSHOT_VERSION="$version"
  snapshot_info="$(launcher_snapshot_verified_release "$releases" "$version")" || exit "$?"
  case "$snapshot_info" in
    *$'\t'*) ;;
    *) launcher_die "$TRELLIS_EX_STATE" "verified release snapshot did not return its pinned record digest" ;;
  esac
  snapshot="${snapshot_info%%$'\t'*}"
  release_json_sha256="${snapshot_info#*$'\t'}"
  case "$release_json_sha256" in ''|*[!0-9a-f]*)
    launcher_die "$TRELLIS_EX_STATE" "verified release snapshot returned an invalid record digest"
    ;;
  esac
  [ "${#release_json_sha256}" -eq 64 ] ||
    launcher_die "$TRELLIS_EX_STATE" "verified release snapshot returned an invalid record digest"
  if [ "$snapshot" = "$releases/.exec/$version-$release_json_sha256" ]; then
    LAUNCHER_EXECUTION_SNAPSHOT_STORE=""
    LAUNCHER_EXECUTION_SNAPSHOT_VERSION=""
  else
    [ "${snapshot%/*}" = "$releases" ] &&
      launcher_snapshot_name_is_safe "$releases" "${snapshot##*/}" "$version" ||
      launcher_die "$TRELLIS_EX_STATE" "verified release snapshot returned an unexpected path"
    LAUNCHER_EXECUTION_SNAPSHOT="$snapshot"
  fi
  cli="$snapshot/payload/scripts/trellis"
  payload="$snapshot/payload"
  [ -f "$cli" ] && [ ! -L "$cli" ] && [ -x "$cli" ] || {
    launcher_die "$TRELLIS_EX_STATE" "verified release snapshot has an invalid CLI path"
  }
  ssh_auth_sock="$(launcher_verified_ssh_auth_sock)"
  attach_environment=("PATH=/usr/bin:/bin:/usr/sbin:/sbin")
  case "${1:-}" in
    attach|onboard|worktree|doctor|show-config|bench|merge)
      attach_environment+=("TRELLIS_ATTACH_CALLER_PATH=$launcher_attach_caller_path")
      ;;
  esac
  if [ "${1:-}" = merge ]; then
    # shellcheck disable=SC2154  # set by bootstrap wrapper before eval
    attach_environment+=("TRELLIS_VERIFIED_LAUNCHER=$launcher_source")
  fi
  if [ "${1:-}" = heavy ]; then
    attach_environment+=("TRELLIS_HEAVY_CALLER_ENV=$launcher_heavy_caller_env")
  elif [ "${1-}" = hill-climb ] && [ "${2-}" = measure ]; then
    attach_environment+=("TRELLIS_HILL_CLIMB_CALLER_ENV=$launcher_hc_caller_env")
  fi
  if [ "${1:-}" = release ] || [ "${1:-}" = upgrade ]; then
    set -o pipefail
    launcher_emit_verified_command_bundle "$snapshot" "$release_json_sha256" "$1" "$version" |
      /usr/bin/env -i \
        "HOME=$HOME" "TRELLIS_HOME=$home" \
        "TRELLIS_VERIFIED_PAYLOAD=$payload" "TRELLIS_VERIFIED_RELEASE_VERSION=$version" \
        "TRELLIS_VERIFIED_SSH_AUTH_SOCK=$ssh_auth_sock" \
        "TMPDIR=$command_scratch" \
        "PATH=/usr/bin:/bin:/usr/sbin:/sbin" \
        /bin/bash --noprofile --norc -s -- "$@"
    child_status=$?
    set +o pipefail
    if [ "$child_status" -eq 0 ]; then
      launcher_preseal_installed_release "$releases" "$version" "$@" || child_status=$?
    else
      launcher_preseal_installed_release "$releases" "$version" "$@" || true
    fi
  elif [ "${1:-}" = heavy ] || { [ "${1-}" = hill-climb ] && [ "${2-}" = measure ]; }; then
    # Both supervisors own a process group. A heavy run can last an hour, and a trapped signal is deferred while Bash
    # waits on a foreground child. Run it in the background (keeping stdin) and
    # forward HUP, INT and TERM, so the supervisor tears its workload down now
    # rather than after the workload finishes on its own.
    # Bash starts a background child with INT and QUIT ignored, and an ignored
    # INT is simply lost. perl restores their default dispositions before the
    # dispatcher starts, then acknowledges by creating a ready file in this
    # command's private scratch directory; forwarding is held until then.
    launcher_heavy_child=
    launcher_heavy_ready=0
    launcher_heavy_early=
    launcher_heavy_forwarded=0
    launcher_heavy_ready_file="$command_scratch/heavy-child-ready"
    trap 'launcher_heavy_forward HUP' HUP
    trap 'launcher_heavy_forward INT' INT
    trap 'launcher_heavy_forward TERM' TERM
    /usr/bin/perl -e '
      my ($ready, $hook) = splice(@ARGV, 0, 2);
      if ($hook eq "pause") { print STDERR "trellis: test pause launcher-startup\n"; sleep 1; }
      $SIG{INT} = $SIG{QUIT} = "DEFAULT";
      $ready .= "/missing/heavy-child-ready" if $hook eq "fail-ready";
      # Without an acknowledgement the launcher would hold every signal for the
      # whole run, so failing to write it ends the child before exec.
      my $fh;
      unless (open($fh, ">", $ready) and close($fh)) {
        print STDERR "trellis: could not acknowledge heavy child readiness: $!\n";
        exit 5;
      }
      exec { $ARGV[0] } @ARGV;
      exit 127;
    ' "$launcher_heavy_ready_file" "$(launcher_heavy_test_hook)" \
      /usr/bin/env -i \
      "HOME=$HOME" "TRELLIS_HOME=$home" \
      "TRELLIS_VERIFIED_PAYLOAD=$payload" "TRELLIS_VERIFIED_RELEASE_VERSION=$version" \
      "TRELLIS_VERIFIED_SSH_AUTH_SOCK=$ssh_auth_sock" \
      "TMPDIR=$command_scratch" \
      "${attach_environment[@]}" \
      /bin/bash --noprofile --norc "$cli" "$@" <&0 &
    launcher_heavy_child=$!
    while [ ! -e "$launcher_heavy_ready_file" ] && kill -0 "$launcher_heavy_child" 2>/dev/null; do
      /bin/sleep 0.01
    done
    launcher_heavy_ready=1
    # Replay only to a child that is still there: once it is gone its pid may
    # already belong to someone else.
    if [ -n "$launcher_heavy_early" ] && kill -0 "$launcher_heavy_child" 2>/dev/null; then
      kill -s "$launcher_heavy_early" "$launcher_heavy_child" 2>/dev/null
    fi
    while :; do
      launcher_heavy_forwarded=0
      wait "$launcher_heavy_child"
      child_status=$?
      [ "$launcher_heavy_forwarded" = 1 ] || break
    done
    trap 'launcher_cleanup; exit 129' HUP
    trap 'launcher_cleanup; exit 130' INT
    trap 'launcher_cleanup; exit 143' TERM
  else
    /usr/bin/env -i \
      "HOME=$HOME" "TRELLIS_HOME=$home" \
      "TRELLIS_VERIFIED_PAYLOAD=$payload" "TRELLIS_VERIFIED_RELEASE_VERSION=$version" \
      "TRELLIS_VERIFIED_SSH_AUTH_SOCK=$ssh_auth_sock" \
      "TMPDIR=$command_scratch" \
      "${attach_environment[@]}" \
      /bin/bash --noprofile --norc "$cli" "$@"
    child_status=$?
  fi
  launcher_cleanup
  cleanup_status=$?
  trap - EXIT HUP INT TERM
  if [ "$cleanup_status" -gt "$child_status" ]; then
    child_status="$cleanup_status"
  fi
  return "$child_status"
}

launcher_main "$@"
