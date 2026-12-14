#!/usr/bin/env bash
# Deterministically expand the immutable inheritance payload into owned project
# leaves and HOME-scoped user leaves. Source this library or execute it with --payload.
#
# Exit classes: 0 success; 2 usage; 3 destination conflict; 4 invalid payload
# state; 5 unavailable local capability/path. Bash 3.2 compatible.

# Refuse non-Bash interpreters and Bash invoked as sh before Bash-only syntax.
if [ -z "${BASH_VERSION:-}" ] || shopt -oq posix; then
  printf '%s\n' 'surface-plan: requires Bash, not sh' >&2
  exit 2
fi

# A directly executed planner cannot inherit sourced functions from its parent.
# A sourced or verified in-memory bundle retains its local preload marker.
if [ "${BASH_SOURCE[0]-}" = "$0" ]; then
  unset TRELLIS_LIBS_PRELOADED
fi

if [ "${TRELLIS_LIBS_PRELOADED:-}" != 1 ]; then
  _SURFACE_PLAN_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
  # shellcheck source=trellis-home.sh
  . "$_SURFACE_PLAN_LIB_DIR/trellis-home.sh"
  # shellcheck source=skill-roots.sh
  . "$_SURFACE_PLAN_LIB_DIR/skill-roots.sh"
else
  _SURFACE_PLAN_LIB_DIR=""
fi

_SURFACE_PLAN_HARNESSES=()
_SURFACE_PLAN_DESTINATIONS=()
_SURFACE_PLAN_RECORDS=()
_SURFACE_PLAN_OPTIONAL_MISSING=()
_SURFACE_PLAN_TEMP_FILES=()
_SURFACE_PLAN_LAST_TMP=""
_SURFACE_PLAN_CANONICAL_HOME=""

# Session state and context-log scratch that hooks write into an attached root.
# They are never owned artifacts; attach adds them to the managed exclude block
# so `git status` stays clean. Exclude-file patterns, rooted at the worktree.
SURFACE_PLAN_STATE_EXCLUDES=(
  '/.claude/.fail-counter'
  '/.claude/.reread-state/'
  '/.claude/session-autonomy'
  '/.claude/session-surgical'
  '/.claude/context-log/'
  '/.pi/.reread-state/'
  '/context-log.md.tmp.*'
)

surface_plan_err() {
  printf 'surface-plan: %s\n' "$*" >&2
}

surface_plan_is_safe_text() {
  local value="${1:-}"
  [ -n "$value" ] || return 1
  case "$value" in
    *$'\t'*|*$'\n'*|*$'\r'*) return 1 ;;
  esac
  return 0
}

surface_plan_is_safe_relative_path() {
  local value="${1:-}"
  surface_plan_is_safe_text "$value" || return 1
  case "$value" in
    /*|*//*|.|..|./*|../*|*/.|*/..|*/./*|*/../*) return 1 ;;
  esac
  return 0
}

surface_plan_is_safe_destination() {
  local destination="${1:-}"
  surface_plan_is_safe_relative_path "$destination" || return 1
  case "$destination" in
    .[Gg][Ii][Tt]|.[Gg][Ii][Tt]/*|.[Tt][Rr][Ee][Ll][Ll][Ii][Ss]|.[Tt][Rr][Ee][Ll][Ll][Ii][Ss]/*) return 1 ;;
  esac
  return 0
}

surface_plan_realpath() {
  local candidate="${1:-}" parent base target hops=0 directory

  case "$candidate" in
    /*) ;;
    *) return 1 ;;
  esac

  while [ -L "$candidate" ]; do
    hops=$((hops + 1))
    [ "$hops" -le 40 ] || return 1
    target="$(readlink "$candidate")" || return 1
    case "$target" in
      /*) candidate="$target" ;;
      *)
        trellis_dirname_to directory "$candidate" || :
        candidate="$directory/$target"
        ;;
    esac
    trellis_dirname_to directory "$candidate" || :
    parent="$(cd -P "$directory" 2>/dev/null && pwd -P)" || return 1
    trellis_basename_to base "$candidate" || :
    candidate="$parent/$base"
  done

  trellis_dirname_to directory "$candidate" || :
  parent="$(cd -P "$directory" 2>/dev/null && pwd -P)" || return 1
  trellis_basename_to base "$candidate" || :
  [ -e "$parent/$base" ] || return 1
  printf '%s/%s\n' "$parent" "$base"
}

surface_plan_prepare_user_home() {
  local home="${HOME:-}" canonical canonical_check

  if ! trellis_home_require_absolute_safe_path "HOME" "$home" >/dev/null 2>&1; then
    surface_plan_err "HOME is required as a safe absolute path for user harness planning"
    return "$TRELLIS_EX_USAGE"
  fi
  case "$home" in
    *//*|*/)
      surface_plan_err "HOME must be a canonical absolute path for user harness planning"
      return "$TRELLIS_EX_USAGE"
      ;;
  esac
  if [ ! -d "$home" ] || [ -L "$home" ]; then
    surface_plan_err "HOME is unavailable or is a symlink for user harness planning"
    return "$TRELLIS_EX_UNAVAILABLE"
  fi
  canonical="$(CDPATH='' cd "$home" 2>/dev/null && pwd -P)" || {
    surface_plan_err "HOME cannot be canonicalized for user harness planning"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  canonical_check="$(surface_plan_realpath "$canonical" 2>/dev/null)" || canonical_check=""
  if ! trellis_home_require_absolute_safe_path "canonical HOME" "$canonical" >/dev/null 2>&1 \
     || [ ! -d "$canonical" ] || [ -L "$canonical" ] || [ "$canonical_check" != "$canonical" ]; then
    surface_plan_err "canonical HOME is malformed or unsafe"
    return "$TRELLIS_EX_STATE"
  fi
  _SURFACE_PLAN_CANONICAL_HOME="$canonical"
  return 0
}

surface_plan_resolve_home_destination() {
  local relative="$1" parent base remaining component candidate resolved

  if [ -z "$_SURFACE_PLAN_CANONICAL_HOME" ]; then
    surface_plan_err "internal error: canonical HOME is unavailable"
    return "$TRELLIS_EX_STATE"
  fi
  if ! surface_plan_is_safe_relative_path "$relative"; then
    surface_plan_err "unsafe HOME-relative destination: $relative"
    return "$TRELLIS_EX_STATE"
  fi

  resolved="$_SURFACE_PLAN_CANONICAL_HOME"
  case "$relative" in
    */*)
      parent="${relative%/*}"
      base="${relative##*/}"
      ;;
    *)
      parent="."
      base="$relative"
      ;;
  esac
  if [ "$parent" != "." ]; then
    remaining="$parent"
    while [ -n "$remaining" ]; do
      case "$remaining" in
        */*)
          component="${remaining%%/*}"
          remaining="${remaining#*/}"
          ;;
        *)
          component="$remaining"
          remaining=""
          ;;
      esac
      candidate="$resolved/$component"
      if [ -L "$candidate" ]; then
        surface_plan_err "HOME destination parent symlink escapes the canonical HOME safety boundary: $relative"
        return "$TRELLIS_EX_STATE"
      fi
      if [ -e "$candidate" ]; then
        if [ ! -d "$candidate" ]; then
          surface_plan_err "HOME destination parent is not a directory: $relative"
          return "$TRELLIS_EX_STATE"
        fi
      fi
      resolved="$candidate"
    done
  fi

  resolved="$resolved/$base"
  case "$resolved" in
    "$_SURFACE_PLAN_CANONICAL_HOME"/*) ;;
    *)
      surface_plan_err "HOME destination escapes canonical HOME: $relative"
      return "$TRELLIS_EX_STATE"
      ;;
  esac
  printf '%s\n' "$resolved"
}

surface_plan_payload_root() {
  local payload="${1:-}" payload_real

  if ! trellis_home_require_absolute_safe_path "payload root" "$payload" >/dev/null; then
    return "$TRELLIS_EX_USAGE"
  fi
  if [ ! -d "$payload" ]; then
    surface_plan_err "payload is unavailable: $payload"
    return "$TRELLIS_EX_UNAVAILABLE"
  fi
  payload_real="$(surface_plan_realpath "$payload")" || {
    surface_plan_err "payload cannot be resolved: $payload"
    return "$TRELLIS_EX_STATE"
  }
  if [ ! -d "$payload_real" ]; then
    surface_plan_err "payload is not a directory: $payload"
    return "$TRELLIS_EX_STATE"
  fi
  printf '%s\n' "$payload_real"
}

surface_plan_require_source() {
  local payload="$1" relative="$2" expected_type="$3"
  local source source_real

  if ! surface_plan_is_safe_relative_path "$relative"; then
    surface_plan_err "unsafe source path in immutable payload: $relative"
    return "$TRELLIS_EX_STATE"
  fi

  source="$payload/$relative"
  if [ ! -e "$source" ] && [ ! -L "$source" ]; then
    surface_plan_err "required source is missing from immutable payload: $relative"
    return "$TRELLIS_EX_STATE"
  fi

  source_real="$(surface_plan_realpath "$source")" || {
    surface_plan_err "source cannot be resolved from immutable payload: $relative"
    return "$TRELLIS_EX_STATE"
  }
  case "$source_real" in
    "$payload"/*) ;;
    *)
      surface_plan_err "source symlink escapes immutable payload: $relative"
      return "$TRELLIS_EX_STATE"
      ;;
  esac
  if [ "$source_real" != "$source" ]; then
    if [ "$relative" = "core-rules/CLAUDE.md" ] &&
       [ "$expected_type" = "file" ] &&
       [ -L "$source" ] &&
       [ "$(readlink "$source" 2>/dev/null || true)" = "AGENTS.md" ] &&
       [ "$source_real" = "$payload/core-rules/AGENTS.md" ] &&
       [ -f "$source_real" ] && [ ! -L "$source_real" ]; then
      return 0
    fi
    surface_plan_err "source symlink collision inside immutable payload: $relative"
    return "$TRELLIS_EX_STATE"
  fi

  case "$expected_type" in
    file)
      if [ ! -f "$source" ] || [ -L "$source" ]; then
        surface_plan_err "required source is not a regular file: $relative"
        return "$TRELLIS_EX_STATE"
      fi
      ;;
    directory)
      if [ ! -d "$source" ] || [ -L "$source" ]; then
        surface_plan_err "required source is not a directory: $relative"
        return "$TRELLIS_EX_STATE"
      fi
      ;;
    *)
      surface_plan_err "internal error: unknown source type $expected_type"
      return "$TRELLIS_EX_STATE"
      ;;
  esac
  return 0
}

surface_plan_require_source_parent() {
  local payload="$1" relative="$2" parent
  parent="$(dirname -- "$relative")"
  [ "$parent" = "." ] && return 0
  surface_plan_require_source "$payload" "$parent" directory
}

surface_plan_make_tempfile() {
  _SURFACE_PLAN_LAST_TMP="$(mktemp "${TMPDIR:-/tmp}/trellis-surface-plan.XXXXXX")" || {
    surface_plan_err "could not create a temporary planning file"
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  _SURFACE_PLAN_TEMP_FILES+=("$_SURFACE_PLAN_LAST_TMP")
}

surface_plan_cleanup() {
  local temporary
  for temporary in "${_SURFACE_PLAN_TEMP_FILES[@]+"${_SURFACE_PLAN_TEMP_FILES[@]}"}"; do
    [ -n "$temporary" ] && rm -f "$temporary"
  done
  _SURFACE_PLAN_TEMP_FILES=()
  _SURFACE_PLAN_LAST_TMP=""
}

surface_plan_assert_tree_safe() {
  local payload="$1" source="$2" temporary candidate relative resolved

  surface_plan_make_tempfile || return "$?"
  temporary="$_SURFACE_PLAN_LAST_TMP"
  if ! find -P "$source" -print0 > "$temporary"; then
    surface_plan_err "could not enumerate immutable source tree: ${source#"$payload"/}"
    return "$TRELLIS_EX_STATE"
  fi

  while IFS= read -r -d '' candidate; do
    relative="${candidate#"$payload"/}"
    if ! surface_plan_is_safe_relative_path "$relative"; then
      surface_plan_err "unsafe path inside immutable payload: $relative"
      return "$TRELLIS_EX_STATE"
    fi
    if [ -L "$candidate" ]; then
      resolved="$(surface_plan_realpath "$candidate")" || {
        surface_plan_err "source symlink cannot be resolved inside immutable payload: $relative"
        return "$TRELLIS_EX_STATE"
      }
      case "$resolved" in
        "$payload"/*)
          surface_plan_err "source symlink collision inside immutable payload: $relative"
          ;;
        *)
          surface_plan_err "source symlink escapes immutable payload: $relative"
          ;;
      esac
      return "$TRELLIS_EX_STATE"
    fi
  done < "$temporary"
  return 0
}

surface_plan_path_has_excluded_component() {
  local relative="$1" component remaining excluded
  shift
  remaining="$relative"
  while [ -n "$remaining" ]; do
    case "$remaining" in
      */*)
        component="${remaining%%/*}"
        remaining="${remaining#*/}"
        ;;
      *)
        component="$remaining"
        remaining=""
        ;;
    esac
    for excluded in "$@"; do
      [ "$component" = "$excluded" ] && return 0
    done
  done
  return 1
}

surface_plan_runtime_target() {
  local destination="$1" source="$2" parent remaining component up=""

  trellis_dirname_to parent -- "$destination"
  if [ "$parent" = "." ]; then
    printf '.trellis/runtime/%s\n' "$source"
    return 0
  fi

  remaining="$parent"
  while [ -n "$remaining" ]; do
    case "$remaining" in
      */*)
        component="${remaining%%/*}"
        remaining="${remaining#*/}"
        ;;
      *)
        component="$remaining"
        remaining=""
        ;;
    esac
    [ "$component" = "." ] && continue
    if [ -n "$up" ]; then
      up="$up/.."
    else
      up=".."
    fi
  done
  printf '%s/.trellis/runtime/%s\n' "$up" "$source"
}

surface_plan_project_target() {
  local destination="$1" source="$2" parent remaining component up=""

  parent="$(dirname -- "$destination")"
  if [ "$parent" = "." ]; then
    printf '%s\n' "$source"
    return 0
  fi
  remaining="$parent"
  while [ -n "$remaining" ]; do
    case "$remaining" in
      */*)
        component="${remaining%%/*}"
        remaining="${remaining#*/}"
        ;;
      *)
        component="$remaining"
        remaining=""
        ;;
    esac
    [ "$component" = "." ] && continue
    if [ -n "$up" ]; then
      up="$up/.."
    else
      up=".."
    fi
  done
  printf '%s/%s\n' "$up" "$source"
}

surface_plan_register_destination() {
  local destination="$1" existing
  for existing in "${_SURFACE_PLAN_DESTINATIONS[@]+"${_SURFACE_PLAN_DESTINATIONS[@]}"}"; do
    if [ "$existing" = "$destination" ]; then
      surface_plan_err "duplicate managed destination: $destination"
      return "$TRELLIS_EX_CONFLICT"
    fi
  done
  _SURFACE_PLAN_DESTINATIONS+=("$destination")
  return 0
}

# User destinations are absolute by construction; project destinations remain
# relative. Normalize every user destination in one Perl process so reserved
# control-path and duplicate detection cover Unicode canonical equivalence and
# full case folding rather than jq's ASCII-only folding. Duplicate checks are
# deliberately conservative on case-sensitive filesystems too, matching
# attachment's no-alias contract.
surface_plan_validate_user_destination_aliases() {
  local destination violation violation_kind violation_path
  local -a user_destinations=()

  for destination in "${_SURFACE_PLAN_DESTINATIONS[@]+"${_SURFACE_PLAN_DESTINATIONS[@]}"}"; do
    case "$destination" in
      /*) user_destinations+=("$destination") ;;
    esac
  done
  [ "${#user_destinations[@]}" -gt 0 ] || return 0

  if ! command -v perl >/dev/null 2>&1; then
    surface_plan_err "Perl Unicode normalization is required for user harness planning"
    return "$TRELLIS_EX_UNAVAILABLE"
  fi
  if ! violation="$(perl -MUnicode::Normalize -Mfeature=fc -CAO -e '
      my $home = NFC(fc(NFC(shift @ARGV)));
      my (%seen, %duplicates, %reserved);
      for my $path (@ARGV) {
        my $key = NFC(fc(NFC($path)));
        my $prefix = $home . "/";
        if (index($key, $prefix) == 0) {
          my ($first) = split m{/}, substr($key, length($prefix));
          $reserved{$key} = 1 if $first eq ".git" || $first eq ".trellis";
        }
        $duplicates{$key} = 1 if $seen{$key}++;
      }
      my @reserved = sort keys %reserved;
      my @duplicates = sort keys %duplicates;
      if (@reserved) {
        print "reserved\t", $reserved[0];
      } elsif (@duplicates) {
        print "duplicate\t", $duplicates[0];
      }
    ' -- "$_SURFACE_PLAN_CANONICAL_HOME" "${user_destinations[@]}")"; then
    surface_plan_err "Perl Unicode normalization is unavailable for user harness planning"
    return "$TRELLIS_EX_UNAVAILABLE"
  fi
  [ -n "$violation" ] || return 0
  violation_kind="${violation%%$'\t'*}"
  violation_path="${violation#*$'\t'}"
  case "$violation_kind" in
    reserved)
      surface_plan_err "reserved managed destination alias: $violation_path"
      return "$TRELLIS_EX_STATE"
      ;;
    duplicate)
      surface_plan_err "duplicate managed destination alias: $violation_path"
      return "$TRELLIS_EX_CONFLICT"
      ;;
    *)
      surface_plan_err "internal error: invalid user destination alias result"
      return "$TRELLIS_EX_STATE"
      ;;
  esac
}

surface_plan_add_link_record() {
  local harness="$1" source="$2" destination="$3" executable="$4" payload="${5:-}" deferrable="${6:-true}" target

  surface_plan_register_destination "$destination" || return "$?"
  if [ "$harness" = "user" ]; then
    if [ -z "$payload" ]; then
      surface_plan_err "internal error: user symlink record is missing its immutable payload"
      return "$TRELLIS_EX_STATE"
    fi
    target="$payload/$source"
  else
    target="$(surface_plan_runtime_target "$destination" "$source")" || return "$TRELLIS_EX_STATE"
  fi
  _SURFACE_PLAN_RECORDS+=(symlink "$harness" "$source" payload "$destination" "$target" "$executable" "" "" "" "" "" "" "$deferrable")
  return 0
}

surface_plan_add_project_link_record() {
  local harness="$1" source="$2" fallback_source="$3" destination="$4" deferrable="${5:-true}"
  local target fallback_target

  surface_plan_register_destination "$destination" || return "$?"
  target="$(surface_plan_project_target "$destination" "$source")" || return "$TRELLIS_EX_STATE"
  fallback_target="$(surface_plan_runtime_target "$destination" "$fallback_source")" || return "$TRELLIS_EX_STATE"
  _SURFACE_PLAN_RECORDS+=(symlink "$harness" "$source" project "$destination" "$target" false "$fallback_source" "$fallback_target" "" "" "" "" "$deferrable")
  return 0
}

surface_plan_add_render_record() {
  local collection="$1" harness="$2" template="$3" destination="$4" merge="$5" mode="$6" required="$7" render_if_absent="$8"
  local -a fields=(render "$harness" "$template" "" "$destination" "" "" "" "" "$merge" "$mode" "$required" "$render_if_absent" "")

  surface_plan_register_destination "$destination" || return "$?"
  case "$collection" in
    artifact) _SURFACE_PLAN_RECORDS+=("${fields[@]}") ;;
    optional-missing) _SURFACE_PLAN_OPTIONAL_MISSING+=("${fields[@]}") ;;
    *)
      surface_plan_err "internal error: unknown render record collection $collection"
      return "$TRELLIS_EX_STATE"
      ;;
  esac
  return 0
}

surface_plan_emit_direct_link() {
  local payload="$1" harness="$2" source="$3" destination="$4" executable="$5" deferrable="${6:-true}"
  if [ "$harness" = "user" ]; then
    destination="$(surface_plan_resolve_home_destination "$destination")" || return "$?"
    if [ -d "$payload/$source" ] && [ ! -L "$payload/$source" ]; then
      surface_plan_require_source "$payload" "$source" directory || return "$?"
      surface_plan_assert_tree_safe "$payload" "$payload/$source" || return "$?"
    else
      surface_plan_require_source "$payload" "$source" file || return "$?"
    fi
  else
    surface_plan_require_source "$payload" "$source" file || return "$?"
  fi
  surface_plan_add_link_record "$harness" "$source" "$destination" "$executable" "$payload" "$deferrable"
}

surface_plan_emit_project_link() {
  local payload="$1" harness="$2" source="$3" destination="$4" fallback_source="$5" deferrable="${6:-true}"
  surface_plan_require_source "$payload" "$fallback_source" file || return "$?"
  surface_plan_add_project_link_record "$harness" "$source" "$fallback_source" "$destination" "$deferrable"
}

surface_plan_emit_children_link() {
  local payload="$1" harness="$2" source="$3" destination_dir="$4" executable="$5"
  local entry_type="$6" suffix="$7" required_file="$8" recursive="$9" exclusions="${10}" deferrable="${11:-true}"
  local temporary candidate child_relative source_relative destination unsorted_file sorted_file
  local -a excluded_dirs=()
  local -a candidates=()
  local sorted_candidate candidate_base

  # Exclusions are validated single components, so slash is an exact separator.
  if [ -n "$exclusions" ]; then
    IFS=/ read -r -a excluded_dirs <<< "$exclusions"
  fi

  surface_plan_require_source "$payload" "$source" directory || return "$?"
  surface_plan_assert_tree_safe "$payload" "$payload/$source" || return "$?"

  surface_plan_make_tempfile || return "$?"
  temporary="$_SURFACE_PLAN_LAST_TMP"
  if ! find -P "$payload/$source" -print0 > "$temporary"; then
    surface_plan_err "could not enumerate immutable source children: $source"
    return "$TRELLIS_EX_STATE"
  fi

  while IFS= read -r -d '' candidate; do
    [ "$candidate" = "$payload/$source" ] && continue
    child_relative="${candidate#"$payload/$source/"}"
    if [ "$recursive" != "true" ]; then
      case "$child_relative" in
        */*) continue ;;
      esac
    fi
    if surface_plan_path_has_excluded_component "$child_relative" "${excluded_dirs[@]+"${excluded_dirs[@]}"}"; then
      continue
    fi

    case "$entry_type" in
      directory)
        if [ -d "$candidate" ] && [ ! -L "$candidate" ]; then
          candidates+=("$candidate")
        fi
        ;;
      file)
        trellis_basename_to candidate_base "$candidate" || :
        case "$candidate_base" in
          *"$suffix")
            if [ -f "$candidate" ] && [ ! -L "$candidate" ]; then
              candidates+=("$candidate")
            elif [ -e "$candidate" ]; then
              surface_plan_err "filtered source is not a regular file: ${candidate#"$payload"/}"
              return "$TRELLIS_EX_STATE"
            fi
            ;;
        esac
        ;;
      *)
        surface_plan_err "internal error: unknown source-child entry type $entry_type"
        return "$TRELLIS_EX_STATE"
        ;;
    esac
  done < "$temporary"

  if [ "${#candidates[@]}" -eq 0 ]; then
    return 0
  fi

  surface_plan_make_tempfile || return "$?"
  unsorted_file="$_SURFACE_PLAN_LAST_TMP"
  if ! printf '%s\n' "${candidates[@]}" > "$unsorted_file"; then
    surface_plan_err "could not stage immutable source candidates: $source"
    return "$TRELLIS_EX_STATE"
  fi
  surface_plan_make_tempfile || return "$?"
  sorted_file="$_SURFACE_PLAN_LAST_TMP"
  if ! /usr/bin/env LC_ALL=C sort "$unsorted_file" > "$sorted_file"; then
    surface_plan_err "could not sort immutable source candidates: $source"
    return "$TRELLIS_EX_STATE"
  fi
  while IFS= read -r sorted_candidate || [ -n "$sorted_candidate" ]; do
    child_relative="${sorted_candidate#"$payload/$source/"}"
    source_relative="$source/$child_relative"
    destination="$destination_dir/$child_relative"
    if [ "$harness" = "user" ]; then
      destination="$(surface_plan_resolve_home_destination "$destination")" || return "$?"
    fi

    if [ "$entry_type" = "directory" ] && [ -n "$required_file" ]; then
      surface_plan_require_source "$payload" "$source_relative/$required_file" file || return "$?"
    else
      surface_plan_require_source "$payload" "$source_relative" "$entry_type" || return "$?"
    fi
    surface_plan_add_link_record "$harness" "$source_relative" "$destination" "$executable" "$payload" "$deferrable" || return "$?"
  done < "$sorted_file"

  return 0
}

# `render_if_absent` marks a seed render: the payload owns the bytes only while
# the destination has none of its own. The planner emits the record without
# inspecting the final destination and remains no-write, so attach owns the
# create-only decision. Restricted to `replace` by the manifest validator:
# `explicit-json` already coexists with destination keys by merging, so a
# skip-if-exists rule there would only mean "never merge".
surface_plan_emit_render() {
  local payload="$1" harness="$2" template="$3" destination="$4" merge="$5" mode="$6" required="$7" render_if_absent="$8"
  local source_path
  if [ "$harness" = "user" ]; then
    destination="$(surface_plan_resolve_home_destination "$destination")" || return "$?"
  fi
  source_path="$payload/$template"
  surface_plan_require_source_parent "$payload" "$template" || return "$?"

  if [ -e "$source_path" ] || [ -L "$source_path" ]; then
    surface_plan_require_source "$payload" "$template" file || return "$?"
    surface_plan_add_render_record artifact "$harness" "$template" "$destination" "$merge" "$mode" "$required" "$render_if_absent"
    return "$?"
  fi

  if [ "$required" = "true" ]; then
    surface_plan_err "required render template is missing from immutable payload: $template"
    return "$TRELLIS_EX_STATE"
  fi
  surface_plan_add_render_record optional-missing "$harness" "$template" "$destination" "$merge" "$mode" "$required" "$render_if_absent"
}

surface_plan_emit_harness() {
  local payload="$1" manifest="$2" harness="$3" selected_json="${4:-null}" links_file render_file
  local kind source destination executable fallback entry_type suffix required_file recursive exclusions deferrable
  local template merge mode required render_if_absent

  if [ "$harness" = "user" ]; then
    surface_plan_prepare_user_home || return "$?"
  fi

  surface_plan_make_tempfile || return "$?"
  links_file="$_SURFACE_PLAN_LAST_TMP"
  if ! jq -j --arg harness "$harness" --argjson selected "$selected_json" '
    def consumer_match:
      if $selected == null or (has("consumers") | not) then true
      else any(.consumers[]; . as $c | $selected | index($c) != null) end;
    .harnesses[$harness].links[]
    | select(consumer_match)
    | (if has("source") then "direct" elif has("project_target") then "project" else "children" end), "\u0000",
      (.source // .project_target // .source_children), "\u0000", (.destination // .destination_dir), "\u0000",
      (.executable // false), "\u0000", (.fallback_source // ""), "\u0000", (.entry_type // ""), "\u0000",
      (.suffix // ""), "\u0000", (.required_file // ""), "\u0000", (.recursive // false), "\u0000",
      ((.exclude_dirs // []) | join("/")), "\u0000", (if has("deferrable") then .deferrable else true end), "\u0000"' "$manifest" > "$links_file"; then
    surface_plan_err "could not enumerate links for harness: $harness"
    return "$TRELLIS_EX_STATE"
  fi
  while IFS= read -r -d '' kind && IFS= read -r -d '' source &&
        IFS= read -r -d '' destination && IFS= read -r -d '' executable &&
        IFS= read -r -d '' fallback && IFS= read -r -d '' entry_type &&
        IFS= read -r -d '' suffix && IFS= read -r -d '' required_file &&
        IFS= read -r -d '' recursive && IFS= read -r -d '' exclusions &&
        IFS= read -r -d '' deferrable; do
    case "$kind" in
      direct) surface_plan_emit_direct_link "$payload" "$harness" "$source" "$destination" "$executable" "$deferrable" ;;
      project) surface_plan_emit_project_link "$payload" "$harness" "$source" "$destination" "$fallback" "$deferrable" ;;
      children) surface_plan_emit_children_link "$payload" "$harness" "$source" "$destination" "$executable" \
        "$entry_type" "$suffix" "$required_file" "$recursive" "$exclusions" "$deferrable" ;;
    esac || return "$?"
  done < "$links_file"

  surface_plan_make_tempfile || return "$?"
  render_file="$_SURFACE_PLAN_LAST_TMP"
  if ! jq -j --arg harness "$harness" --argjson selected "$selected_json" '
    def consumer_match:
      if $selected == null or (has("consumers") | not) then true
      else any(.consumers[]; . as $c | $selected | index($c) != null) end;
    .harnesses[$harness].render[]
    | select(consumer_match)
    | .template, "\u0000", .destination, "\u0000", .merge, "\u0000", .mode, "\u0000",
      .required, "\u0000", (.render_if_absent // false), "\u0000"' "$manifest" > "$render_file"; then
    surface_plan_err "could not enumerate renders for harness: $harness"
    return "$TRELLIS_EX_STATE"
  fi
  while IFS= read -r -d '' template && IFS= read -r -d '' destination &&
        IFS= read -r -d '' merge && IFS= read -r -d '' mode &&
        IFS= read -r -d '' required && IFS= read -r -d '' render_if_absent; do
    surface_plan_emit_render "$payload" "$harness" "$template" "$destination" "$merge" "$mode" "$required" "$render_if_absent" || return "$?"
  done < "$render_file"
  return 0
}

surface_plan_validate_manifest() {
  local manifest="$1" harness require_user=false require_pi=false require_agy=false require_opencode=false
  local shared_root pi_root codex_root claude_root destinations_file destination skill
  local shared_names="" pi_names="" codex_names="" nl pi_scan codex_scan shadowed

  for harness in "${_SURFACE_PLAN_HARNESSES[@]+"${_SURFACE_PLAN_HARNESSES[@]}"}"; do
    case "$harness" in
      user) require_user=true ;;
      pi) require_pi=true ;;
      antigravity) require_agy=true ;;
      opencode) require_opencode=true ;;
    esac
  done
  if ! jq -e --argjson require_user "$require_user" --argjson require_pi "$require_pi" \
      --argjson require_agy "$require_agy" --argjson require_opencode "$require_opencode" '
    def safe_text:
      if type != "string" then false
      else length > 0
        and (contains("\u0000") | not)
        and (contains("\t") | not)
        and (contains("\n") | not)
        and (contains("\r") | not)
      end;
    def safe_component:
      if safe_text then
        (contains("/") | not) and . != "." and . != ".."
      else false end;
    def safe_relative_path:
      if safe_text then
        (startswith("/") | not)
        and (endswith("/") | not)
        and (split("/") | (all(.[]; safe_component)))
      else false end;
    def safe_destination:
      if safe_relative_path then
        (ascii_downcase
         | . != ".git" and (startswith(".git/") | not)
         and . != ".trellis" and (startswith(".trellis/") | not))
      else false end;
    def valid_suffix:
      if safe_component then startswith(".") else false end;
    def allowed($allowed_keys): ((keys - $allowed_keys) | length) == 0;
    def optional_boolean($key):
      if has($key) then (.[$key] | type == "boolean") else true end;
    def valid_home_marker($home):
      if $home
      then has("destination_home") and .destination_home == true
      else (has("destination_home") | not)
      end;
    def valid_consumers($shared; $ver):
      if $ver == 3 and $shared then
        has("consumers")
        and (.consumers | (
          type == "array"
          and length > 0
          and all(.[]; . == "antigravity" or . == "claude" or . == "codex" or . == "opencode" or . == "pi")
          and ((unique | length) == length)
        ))
      else (has("consumers") | not) end;
    def valid_deferrable($home; $ver):
      if $ver == 3 and ($home | not) then optional_boolean("deferrable")
      else (has("deferrable") | not) end;
    def extra_link_keys($home; $shared; $ver):
      (if $ver == 3 and ($home | not) then ["deferrable"] else [] end)
      + (if $ver == 3 and $shared then ["consumers"] else [] end);
    def extra_render_keys($shared; $ver):
      if $ver == 3 and $shared then ["consumers"] else [] end;
    def valid_direct_link($home; $shared; $ver):
      if type == "object" and has("source") and has("destination")
         and (has("source_children") | not) and (has("project_target") | not)
      then
        allowed((if $home
                 then ["destination", "destination_home", "executable", "source"]
                 else ["destination", "executable", "source"]
                 end) + extra_link_keys($home; $shared; $ver))
        and valid_home_marker($home)
        and valid_consumers($shared; $ver)
        and valid_deferrable($home; $ver)
        and (.source | safe_relative_path)
        and (.destination | safe_destination)
        and optional_boolean("executable")
      else false end;
    def valid_project_link($home; $shared; $ver):
      if $home then false
      elif type == "object" and has("project_target") and has("fallback_source") and has("destination")
           and (has("source") | not) and (has("source_children") | not)
      then
        allowed(["destination", "fallback_source", "project_target"] + extra_link_keys($home; $shared; $ver))
        and valid_consumers($shared; $ver)
        and valid_deferrable($home; $ver)
        and (.project_target | safe_relative_path)
        and (.fallback_source | safe_relative_path)
        and (.destination | safe_destination)
      else false end;
    def valid_children_link($home; $shared; $ver):
      if type == "object" and has("source_children") and has("destination_dir") and has("entry_type")
         and (has("source") | not) and (has("project_target") | not)
      then
        allowed((if $home
                 then ["destination_dir", "destination_home", "entry_type", "executable", "exclude_dirs", "recursive", "required_file", "source_children", "suffix"]
                 else ["destination_dir", "entry_type", "executable", "exclude_dirs", "recursive", "required_file", "source_children", "suffix"]
                 end) + extra_link_keys($home; $shared; $ver))
        and valid_home_marker($home)
        and valid_consumers($shared; $ver)
        and valid_deferrable($home; $ver)
        and (.source_children | safe_relative_path)
        and (.destination_dir | safe_destination)
        and ((.entry_type == "file") or (.entry_type == "directory"))
        and optional_boolean("executable")
        and (if has("recursive") then (.recursive | type == "boolean") else true end)
        and (if has("exclude_dirs") then (.exclude_dirs | (type == "array" and all(.[]; safe_component))) else true end)
        and (if .entry_type == "file" then
               has("suffix") and (.suffix | valid_suffix)
               and (has("required_file") | not)
             else
               (has("suffix") | not)
               and ((has("recursive") | not) or .recursive == false)
               and (if has("required_file") then (.required_file | safe_relative_path) else true end)
             end)
      else false end;
    def valid_link($home; $shared; $ver):
      valid_direct_link($home; $shared; $ver) or valid_project_link($home; $shared; $ver) or valid_children_link($home; $shared; $ver);
    def valid_render($home; $shared; $ver):
      if type == "object" and has("template") and has("destination") and has("merge") and has("mode") and has("required")
      then
        allowed((if $home
                 then ["destination", "destination_home", "merge", "mode", "render_if_absent", "required", "template"]
                 else ["destination", "merge", "mode", "render_if_absent", "required", "template"]
                 end) + extra_render_keys($shared; $ver))
        and valid_home_marker($home)
        and valid_consumers($shared; $ver)
        and (.template | safe_relative_path)
        and (.destination | safe_destination)
        and ((.merge == "explicit-json") or (.merge == "replace"))
        and (.mode | (type == "string" and test("^0[0-7]{3}$")))
        and (.required | type == "boolean")
        and (if has("render_if_absent")
             then (.render_if_absent | type == "boolean") and .merge == "replace"
             else true end)
      else false end;
    def valid_harness($home; $shared; $ver):
      if type == "object" and has("links") and has("render")
      then
        allowed(["links", "render"])
        and (.links | (type == "array" and all(.[]; valid_link($home; $shared; $ver))))
        and (.render | (type == "array" and all(.[]; valid_render($home; $shared; $ver))))
      else false end;
    .schema_version as $manifest_schema_version
    | if type == "object"
       and ((keys | sort) == ["harnesses", "schema_version"])
       and (.schema_version == 1 or .schema_version == 2 or .schema_version == 3)
       and (.harnesses | (
         type == "object"
         and (
           (if $manifest_schema_version == 1 then
              ((keys | sort) == ["claude", "codex"])
              or ((keys | sort) == ["claude", "codex", "user"])
            elif $manifest_schema_version == 2 then
              ((keys | sort) == ["claude", "codex", "pi", "shared_agents"])
              or ((keys | sort) == ["claude", "codex", "pi", "shared_agents", "user"])
            else
              ((keys | sort) == ["antigravity", "claude", "codex", "opencode", "pi", "shared_agents"])
              or ((keys | sort) == ["antigravity", "claude", "codex", "opencode", "pi", "shared_agents", "user"])
            end)
         )
         and (if $require_user then has("user") else true end)
         and (if $require_pi then has("pi") and has("shared_agents") else true end)
         and (if $require_agy then $manifest_schema_version == 3 and has("antigravity") and has("shared_agents") else true end)
         and (if $require_opencode then $manifest_schema_version == 3 and has("opencode") and has("shared_agents") else true end)
       ))
    then
      (.harnesses.claude | valid_harness(false; false; $manifest_schema_version))
      and (.harnesses.codex | valid_harness(false; false; $manifest_schema_version))
      and (if $manifest_schema_version >= 2 then
             (.harnesses.pi | valid_harness(false; false; $manifest_schema_version))
             and (.harnesses.shared_agents | valid_harness(false; true; $manifest_schema_version))
           else true end)
      and (if $manifest_schema_version == 3 then
             (.harnesses.antigravity | valid_harness(false; false; 3))
             and (.harnesses.opencode | valid_harness(false; false; 3))
           else true end)
      and (if .harnesses | has("user") then (.harnesses.user | valid_harness(true; false; $manifest_schema_version)) else true end)
    else false end
  ' "$manifest" >/dev/null 2>&1; then
    surface_plan_err "inheritance manifest is malformed or unsafe: $manifest"
    return "$TRELLIS_EX_STATE"
  fi

  # Duplicate-exposure rule (SC2/SC3): one harness must never see the same
  # user skill name twice. The shared codex+pi root overlaps both solo
  # roots, so a name under the shared root may not repeat under the pi
  # solo root (pi would see it twice) nor under the codex solo root (codex
  # would see it twice). Root strings come from the harness table in
  # skill-roots.sh, not from literals here.
  if ! jq -e '.harnesses | has("user")' "$manifest" >/dev/null 2>&1; then
    return 0
  fi
  shared_root="$(skill_roots_for_harnesses codex pi)" || return "$?"
  pi_root="$(skill_roots_for_harnesses pi)" || return "$?"
  codex_root="$(skill_roots_for_harnesses codex)" || return "$?"
  claude_root="$(skill_roots_for_harnesses claude)" || return "$?"

  # A release user skill is delivered once. A project leaf of the same name in
  # the same discovery root would shadow it (pi and Codex read the project
  # root first), so every project expansion into that root must exclude it.
  # Manifests that predate single-delivery carry no exclude_dirs anywhere:
  # the shadowing contract did not exist for them, so planning them keeps
  # the previous behavior (deliver as before) instead of refusing. This keeps
  # new-code diagnosis of old payloads (seed diagnostics, historical
  # reconcile witnesses) working across the 069 boundary.
  if jq -e '[.. | objects | select(has("exclude_dirs"))] | length == 0' "$manifest" >/dev/null 2>&1; then
    : # pre-contract manifest; skip shadow enforcement below
  else
  if ! shadowed="$(jq -r --arg claude "$claude_root" --arg shared "$shared_root" \
    --arg pi "$pi_root" --arg codex "$codex_root" '
    [$claude, $shared, $pi, $codex] as $roots
    | [.harnesses.user.links[].destination | strings
       | select(contains("/"))
       | {root: (split("/")[:-1] | join("/")), name: (split("/") | last)}
       | select(.root as $root | $roots | index($root))] as $user_skills
    | [.harnesses | to_entries[] | select(.key != "user") | .value.links[]
       | . as $entry
       | $user_skills[]
       | select(
           if $entry | has("source_children")
           then .root == $entry.destination_dir
                and (.name as $name | ($entry.exclude_dirs // []) | index($name) | not)
           else (.root + "/" + .name) == $entry.destination
           end)
       | "\(.name)\t\(.root)"]
    | first // empty
  ' "$manifest")"; then
    surface_plan_err "could not compare user skills with project leaves: $manifest"
    return "$TRELLIS_EX_STATE"
  fi
  if [ -n "$shadowed" ]; then
    surface_plan_err "user skill '${shadowed%%$'\t'*}' is also a project leaf under '${shadowed#*$'\t'}': $manifest"
    return "$TRELLIS_EX_STATE"
  fi
  fi

  surface_plan_make_tempfile || return "$?"
  destinations_file="$_SURFACE_PLAN_LAST_TMP"
  if ! jq -r '.harnesses.user.links[] | select(has("destination")) | .destination' "$manifest" > "$destinations_file"; then
    surface_plan_err "could not enumerate user skill destinations: $manifest"
    return "$TRELLIS_EX_STATE"
  fi
  while IFS= read -r destination || [ -n "$destination" ]; do
    [ -n "$destination" ] || continue
    case "$destination" in
      "$shared_root"/*)
        skill="${destination#"$shared_root"/}"
        skill="${skill%%/*}"
        [ -n "$skill" ] || continue
        shared_names="${shared_names}${skill}
"
        ;;
      "$pi_root"/*)
        skill="${destination#"$pi_root"/}"
        skill="${skill%%/*}"
        [ -n "$skill" ] || continue
        pi_names="${pi_names}${skill}
"
        ;;
      "$codex_root"/*)
        skill="${destination#"$codex_root"/}"
        skill="${skill%%/*}"
        [ -n "$skill" ] || continue
        codex_names="${codex_names}${skill}
"
        ;;
    esac
  done < "$destinations_file"
  [ -n "$shared_names" ] || return 0
  nl='
'
  pi_scan="${nl}${pi_names}"
  codex_scan="${nl}${codex_names}"
  while IFS= read -r skill || [ -n "$skill" ]; do
    [ -n "$skill" ] || continue
    case "$pi_scan" in
      *"${nl}${skill}${nl}"*)
        surface_plan_err "user skill '$skill' is exposed twice to one harness via '$shared_root' and '$pi_root': $manifest"
        return "$TRELLIS_EX_STATE"
        ;;
    esac
    case "$codex_scan" in
      *"${nl}${skill}${nl}"*)
        surface_plan_err "user skill '$skill' is exposed twice to one harness via '$shared_root' and '$codex_root': $manifest"
        return "$TRELLIS_EX_STATE"
        ;;
    esac
  done <<< "$shared_names"
  return 0
}

# Expand only skill-root entries in an isolated planner. The virtual HOME keeps
# cross-harness validation independent of the operator's selected harness and
# filesystem; actual user planning still validates the real HOME separately.
surface_plan_skill_records() (
  local payload="$1" manifest="$2" harness="$3"
  _SURFACE_PLAN_DESTINATIONS=()
  _SURFACE_PLAN_RECORDS=()
  _SURFACE_PLAN_OPTIONAL_MISSING=()
  _SURFACE_PLAN_TEMP_FILES=()
  trap 'surface_plan_cleanup' EXIT
  surface_plan_prepare_user_home() { _SURFACE_PLAN_CANONICAL_HOME=/__trellis_surface_home__; }
  surface_plan_resolve_home_destination() { printf '%s/%s\n' "$_SURFACE_PLAN_CANONICAL_HOME" "$1"; }
  surface_plan_emit_harness "$payload" "$manifest" "$harness" || return "$?"
  surface_plan_json_array "${_SURFACE_PLAN_RECORDS[@]+"${_SURFACE_PLAN_RECORDS[@]}"}"
)

# The manifest-only SC2/SC3 checks above predate source_children and renders in
# the user surface. Check their actual emitted destinations, including renders,
# without treating an absent optional render as an exposed skill.
surface_plan_validate_expanded_skills() {
  local payload="$1" manifest="$2" shared pi codex claude filtered user project records harness violation rc enforce_shadow=true
  if jq -e '.harnesses | has("user")' "$manifest" >/dev/null 2>&1; then
    :
  else
    rc=$?
    [ "$rc" -eq 1 ] && return 0
    surface_plan_err "could not inspect user harness: $manifest"
    return "$TRELLIS_EX_STATE"
  fi
  shared="$(skill_roots_for_harnesses codex pi)" || return "$?"
  pi="$(skill_roots_for_harnesses pi)" || return "$?"
  codex="$(skill_roots_for_harnesses codex)" || return "$?"
  claude="$(skill_roots_for_harnesses claude)" || return "$?"

  # Avoid re-expanding the common direct-link-only manifest: the existing
  # manifest checks already cover it unless a skill-root render is present.
  if jq -e --arg shared "$shared" --arg pi "$pi" --arg codex "$codex" --arg claude "$claude" '
    [$shared, $pi, $codex, $claude] as $roots
    | def relevant: . as $d | any($roots[]; . as $r | $d == $r or ($d | startswith($r + "/")));
    any(.harnesses.user.links[]?; has("source_children") and (.destination_dir | relevant))
    or any(.harnesses[].render[]?; .destination | relevant)
  ' "$manifest" >/dev/null 2>&1; then
    :
  else
    rc=$?
    [ "$rc" -eq 1 ] && return 0
    surface_plan_err "could not inspect skill destinations: $manifest"
    return "$TRELLIS_EX_STATE"
  fi

  surface_plan_make_tempfile || return "$?"
  filtered="$_SURFACE_PLAN_LAST_TMP"
  if ! jq --arg shared "$shared" --arg pi "$pi" --arg codex "$codex" --arg claude "$claude" '
    [$shared, $pi, $codex, $claude] as $roots
    | def relevant: . as $d | any($roots[]; . as $r | $d == $r or ($d | startswith($r + "/")));
    .harnesses |= with_entries(
      .value.links |= map(select((.destination // .destination_dir) | relevant))
      | .value.render |= map(select(.destination | relevant)))
  ' "$manifest" > "$filtered"; then
    surface_plan_err "could not select skill destinations: $manifest"
    return "$TRELLIS_EX_STATE"
  fi
  user="$(surface_plan_skill_records "$payload" "$filtered" user)" || return "$?"
  project='[]'
  # Legacy manifests with no exclude_dirs predate project-shadow enforcement.
  if jq -e '[.. | objects | select(has("exclude_dirs"))] | length == 0' "$manifest" >/dev/null 2>&1; then
    enforce_shadow=false
  else
    rc=$?
    if [ "$rc" -ne 1 ]; then
      surface_plan_err "could not inspect project shadow contract: $manifest"
      return "$TRELLIS_EX_STATE"
    fi
    for harness in antigravity claude codex opencode pi shared_agents; do
      if jq -e --arg harness "$harness" '.harnesses | has($harness)' "$filtered" >/dev/null 2>&1; then
        :
      else
        rc=$?
        [ "$rc" -eq 1 ] && continue
        surface_plan_err "could not inspect project harness: $manifest"
        return "$TRELLIS_EX_STATE"
      fi
      records="$(surface_plan_skill_records "$payload" "$filtered" "$harness")" || return "$?"
      project="$(jq -cn --argjson a "$project" --argjson b "$records" '$a + $b')" || return "$TRELLIS_EX_STATE"
    done
  fi
  if ! violation="$(jq -nr --argjson user "$user" --argjson project "$project" --argjson shadow "$enforce_shadow" \
      --arg shared "$shared" --arg pi "$pi" --arg codex "$codex" --arg claude "$claude" '
    def names($root): [.[] | .destination | select(startswith($root + "/"))
      | ltrimstr($root + "/") | split("/")[0]] | unique;
    ($user | map(.destination |= ltrimstr("/__trellis_surface_home__/"))) as $u
    | ($u | names($shared)) as $shared_names
    | ($u | names($pi)) as $pi_names
    | ($u | names($codex)) as $codex_names
    | ([ $shared_names[] as $n
         | if ($pi_names | index($n)) != null then "duplicate\t\($n)\t\($shared)\t\($pi)"
           elif ($codex_names | index($n)) != null then "duplicate\t\($n)\t\($shared)\t\($codex)"
           else empty end ]
       + (if $shadow then
           [[$claude, $shared, $pi, $codex][] as $root
            | ($u | names($root))[] as $n
            | select(($project | names($root) | index($n)) != null)
            | "shadow\t\($n)\t\($root)"]
          else [] end)) | first // empty
  ')"; then
    surface_plan_err "could not compare expanded skill destinations: $manifest"
    return "$TRELLIS_EX_STATE"
  fi
  if [ -n "$violation" ]; then
    surface_plan_err "conflicting expanded skill exposure: $violation: $manifest"
    return "$TRELLIS_EX_STATE"
  fi
  return 0
}

surface_plan_normalize_harnesses() {
  local requested canonical present
  _SURFACE_PLAN_HARNESSES=()

  if [ "$#" -eq 0 ]; then
    _SURFACE_PLAN_HARNESSES=(claude codex)
    return 0
  fi

  for requested in "$@"; do
    case "$requested" in
      antigravity|claude|codex|opencode|pi|user) ;;
      *)
        surface_plan_err "unknown harness: ${requested:-<empty>}"
        return "$TRELLIS_EX_USAGE"
        ;;
    esac
  done

  for canonical in antigravity claude codex opencode pi user; do
    present=false
    for requested in "$@"; do
      if [ "$requested" = "$canonical" ]; then
        present=true
        break
      fi
    done
    if [ "$present" = true ]; then
      _SURFACE_PLAN_HARNESSES+=("$canonical")
    fi
  done
  return 0
}

surface_plan_json_array() {
  if [ "$#" -eq 0 ]; then
    printf '[]\n'
    return 0
  fi
  # Each record holds kind, harness, source, scope, destination, target,
  # executable, fallback source/target, merge, mode, required, render-if-absent,
  # deferrable.
  printf '%s\0' "$@" | jq -Rsc '
    split("\u0000")[:-1]
    | [range(0; length; 14) as $i | .[$i:$i+14]
       | {kind: .[0], harness: .[1], source: .[2], destination: .[4]}
         + (if .[0] == "symlink" then
              {source_scope: .[3], target: .[5], executable: (.[6] | fromjson), deferrable: (.[13] | fromjson)}
              + (if .[3] == "project" then
                   {fallback_source: .[7], fallback_source_scope: "payload", fallback_target: .[8],
                    target_policy: "project-if-present-else-payload"}
                 else {} end)
            else {template: .[2], merge: .[9], mode: .[10], required: (.[11] | fromjson), render_if_absent: (.[12] | fromjson)}
            end)]'
}

surface_plan_write_json() {
  local harnesses artifacts optional_missing state_excludes plan

  harnesses="$(jq -cn --args '$ARGS.positional' "${_SURFACE_PLAN_HARNESSES[@]+"${_SURFACE_PLAN_HARNESSES[@]}"}")" || return "$TRELLIS_EX_STATE"
  state_excludes="$(jq -cn --args '$ARGS.positional' "${SURFACE_PLAN_STATE_EXCLUDES[@]}")" || return "$TRELLIS_EX_STATE"
  artifacts="$(surface_plan_json_array "${_SURFACE_PLAN_RECORDS[@]+"${_SURFACE_PLAN_RECORDS[@]}"}")" || return "$TRELLIS_EX_STATE"
  optional_missing="$(surface_plan_json_array "${_SURFACE_PLAN_OPTIONAL_MISSING[@]+"${_SURFACE_PLAN_OPTIONAL_MISSING[@]}"}")" || return "$TRELLIS_EX_STATE"
  plan="$(trellis_jq -n \
    --argjson harnesses "$harnesses" \
    --argjson artifacts "$artifacts" \
    --argjson optional_missing "$optional_missing" \
    --argjson state_excludes "$state_excludes" \
    '{schema_version: 1, harnesses: $harnesses, artifacts: ($artifacts | sort_by([.harness, .destination, .kind, .source])), optional_missing: ($optional_missing | sort_by([.harness, .destination, .kind, .source])), state_excludes: $state_excludes}')" || {
      surface_plan_err "could not encode inheritance plan"
      return "$TRELLIS_EX_STATE"
    }
  printf '%s\n' "$plan" | jq -S . || {
    surface_plan_err "could not format inheritance plan"
    return "$TRELLIS_EX_STATE"
  }
}

surface_plan_emit() {
  local payload="${1:-}" payload_root manifest harness emit_shared=false
  [ "$#" -gt 0 ] && shift

  (
    _SURFACE_PLAN_DESTINATIONS=()
    _SURFACE_PLAN_RECORDS=()
    _SURFACE_PLAN_OPTIONAL_MISSING=()
    _SURFACE_PLAN_TEMP_FILES=()
    _SURFACE_PLAN_LAST_TMP=""
    _SURFACE_PLAN_CANONICAL_HOME=""
    trap 'surface_plan_cleanup' EXIT

    trellis_home_require_jq || return "$?"
    surface_plan_normalize_harnesses "$@" || return "$?"
    payload_root="$(surface_plan_payload_root "$payload")" || return "$?"
    # Accept either an immutable release payload root or its canonical
    # core-rules directory. The release/runtime callers pass the former; the
    # operator-facing acceptance probe passes the latter.
    if [ "$(basename "$payload_root")" = "core-rules" ] \
       && [ -f "$payload_root/inheritance-manifest.json" ] \
       && [ ! -L "$payload_root/inheritance-manifest.json" ]; then
      payload_root="$(dirname "$payload_root")"
    fi
    surface_plan_require_source "$payload_root" "core-rules/inheritance-manifest.json" file || return "$?"
    manifest="$payload_root/core-rules/inheritance-manifest.json"
    surface_plan_validate_manifest "$manifest" || return "$?"
    surface_plan_validate_expanded_skills "$payload_root" "$manifest" || return "$?"

    manifest_schema="$(jq -r '.schema_version' "$manifest")"
    if [ "$manifest_schema" = 2 ]; then
      for harness in "${_SURFACE_PLAN_HARNESSES[@]+"${_SURFACE_PLAN_HARNESSES[@]}"}"; do
        case "$harness" in codex|pi) emit_shared=true ;; esac
      done
      if [ "$emit_shared" = true ]; then
        surface_plan_emit_harness "$payload_root" "$manifest" shared_agents || return "$?"
      fi
    elif [ "$manifest_schema" = 3 ]; then
      selected_json="$(jq -cn --args '$ARGS.positional' "${_SURFACE_PLAN_HARNESSES[@]+"${_SURFACE_PLAN_HARNESSES[@]}"}")" || return "$TRELLIS_EX_STATE"
      if jq -e --argjson selected "$selected_json" '
        any(.harnesses.shared_agents.links[]?, .harnesses.shared_agents.render[]?;
          any(.consumers[]; . as $c | $selected | index($c) != null))
      ' "$manifest" >/dev/null 2>&1; then
        surface_plan_emit_harness "$payload_root" "$manifest" shared_agents "$selected_json" || return "$?"
      fi
    fi

    for harness in "${_SURFACE_PLAN_HARNESSES[@]+"${_SURFACE_PLAN_HARNESSES[@]}"}"; do
      surface_plan_emit_harness "$payload_root" "$manifest" "$harness" || return "$?"
    done
    surface_plan_validate_user_destination_aliases || return "$?"
    surface_plan_write_json
  )
}

surface_plan_usage() {
  cat <<'EOF'
Usage: surface-plan.sh --payload ABSOLUTE_PAYLOAD_OR_CORE_RULES_PATH [--harness antigravity|claude|codex|opencode|pi|user]...

Expand the immutable inheritance payload into a deterministic, no-write JSON plan.
The payload may be the release root or its canonical core-rules directory.
With no --harness selectors, emits Claude Code and Codex in canonical order.
EOF
}

surface_plan_main() {
  local payload="" argument
  local -a harnesses=()

  while [ "$#" -gt 0 ]; do
    argument="$1"
    case "$argument" in
      --payload)
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
          surface_plan_err "--payload requires an absolute path"
          return "$TRELLIS_EX_USAGE"
        fi
        payload="$2"
        shift 2
        ;;
      --payload=*)
        payload="${argument#--payload=}"
        if [ -z "$payload" ]; then
          surface_plan_err "--payload requires an absolute path"
          return "$TRELLIS_EX_USAGE"
        fi
        shift
        ;;
      --harness)
        if [ "$#" -lt 2 ] || [ -z "$2" ]; then
          surface_plan_err "--harness requires antigravity, claude, codex, opencode, pi, or user"
          return "$TRELLIS_EX_USAGE"
        fi
        harnesses+=("$2")
        shift 2
        ;;
      --harness=*)
        harnesses+=("${argument#--harness=}")
        shift
        ;;
      --help|-h)
        surface_plan_usage
        return 0
        ;;
      --)
        shift
        if [ "$#" -gt 0 ]; then
          surface_plan_err "unexpected positional argument: $1"
          return "$TRELLIS_EX_USAGE"
        fi
        ;;
      *)
        surface_plan_err "unknown option: $argument"
        return "$TRELLIS_EX_USAGE"
        ;;
    esac
  done

  if [ -z "$payload" ]; then
    surface_plan_err "--payload is required"
    surface_plan_usage >&2
    return "$TRELLIS_EX_USAGE"
  fi
  surface_plan_emit "$payload" "${harnesses[@]+"${harnesses[@]}"}"
}

if [ "${TRELLIS_LIBS_PRELOADED:-}" != 1 ] && [ "${BASH_SOURCE[0]}" = "$0" ]; then
  surface_plan_main "$@"
fi
