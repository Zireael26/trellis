#!/usr/bin/env bash
# Engine resolution the scanned tree cannot steer. Sourced (not run) by
# run-diff.sh and lib/osv.sh, after each has dropped inherited shell functions.
#
# `type -P` alone trusts PATH as inherited: a relative entry resolves against
# the cwd, and a caller's PATH may already hold a directory inside the project
# (`.tools`, `node_modules/.bin`) where the range can commit a fake scanner.
#
#   sg_path_sanitize [<project-dir>]  rebuild PATH from absolute, existing
#       entries only, and drop every entry whose physical path is inside the
#       project. Without a project dir only the relative/empty entries go.
#   sg_resolve_engine <name> <project-dir>  print its checked absolute path.
#       rc 1: not on PATH. rc 3: a path component or script interpreter is
#       inside the project, or its execution chain cannot be established.
#   sg_resolve_python <project-dir>  print the real python3 binary to run
#       directly with -I. rc 1: none on PATH. rc 3: it, or what it runs, is
#       inside the project, is a script, or cannot be established.
#
# Symlinks are followed with the system readlink at a fixed path, never one
# found on PATH: a PATH readlink could vouch for the very link it is asked
# about. No system readlink means no symlinked engine can be verified.
SG_READLINK=""
for _sg_rl in /usr/bin/readlink /bin/readlink; do
  if [ -x "$_sg_rl" ]; then SG_READLINK="$_sg_rl"; break; fi
done
builtin unset _sg_rl

sg_physical_dir() {
  (CDPATH='' builtin cd -P -- "$1" 2>/dev/null && builtin pwd -P)
}

# Discover the checkout without first executing a git that the as-yet-unknown
# checkout could supply. Git worktrees and submodules use a .git file; normal
# checkouts use a directory. With no marker, retain the old cwd fallback.
sg_project_from_cwd() {
  local dir next
  dir="$(builtin pwd -P)" || return 1
  while :; do
    if [ -e "$dir/.git" ] || [ -L "$dir/.git" ]; then
      builtin printf '%s\n' "$dir"
      return 0
    fi
    [ "$dir" != / ] || break
    next="${dir%/*}"
    dir="${next:-/}"
  done
  builtin pwd -P
}

# sg_inside <path> <dir>: <path> or one of its ancestors is <dir> itself, by
# filesystem identity (test -ef: device and inode), never by spelling. On a
# case-insensitive volume ProjectRoot and projectroot are one directory, and
# Bash's cd -P/pwd -P keep whichever spelling they were given.
# A relative <path> is taken from the cwd, so the walk always ends: every
# step of an absolute path drops its last component, and a step that cannot
# (at /) ends it. There is no depth cap: a cap would call a path nested
# deeper than it "outside", trusting it.
sg_inside() {
  local p="$1" next
  [ -n "$p" ] && [ -e "$2" ] || return 1
  case "$p" in /*) ;; *) p="$(builtin pwd)/$p" ;; esac
  while :; do
    if [ "$p" -ef "$2" ]; then return 0; fi
    next="${p%/*}"
    [ -n "$next" ] || next=/
    [ "$next" != "$p" ] || return 1
    p="$next"
  done
}

sg_path_sanitize() {
  local root="" entry phys kept="" orig_pwd="" old_pwd="${OLDPWD-}" old_set="${OLDPWD+1}"
  local -a entries=()
  if [ -n "${PWD:-}" ] && [ -d "$PWD" ]; then
    orig_pwd="$PWD"
    if [ -n "${1:-}" ]; then
      if ! CDPATH='' builtin cd -P -- "$1" 2>/dev/null; then
        if [ -n "$old_set" ]; then OLDPWD="$old_pwd"; else builtin unset OLDPWD; fi
        return 1
      fi
      root="$PWD"
      CDPATH='' builtin cd -- "$orig_pwd" 2>/dev/null || CDPATH='' builtin cd -P -- "$orig_pwd" 2>/dev/null || return 1
    fi
    IFS=: builtin read -r -a entries <<<"$PATH"
    for entry in ${entries[@]+"${entries[@]}"}; do
      case "$entry" in /*) ;; *) continue ;; esac
      CDPATH='' builtin cd -P -- "$entry" 2>/dev/null || continue
      phys="$PWD"
      if [ -n "$root" ] && sg_inside "$phys" "$root"; then continue; fi
      kept="${kept:+$kept:}$entry"
    done
    CDPATH='' builtin cd -- "$orig_pwd" 2>/dev/null || CDPATH='' builtin cd -P -- "$orig_pwd" 2>/dev/null || return 1
    if [ -n "$old_set" ]; then OLDPWD="$old_pwd"; else builtin unset OLDPWD; fi
    PATH="$kept"
    return 0
  fi
  if [ -n "${1:-}" ]; then
    root="$(sg_physical_dir "$1")" || return 1
  fi
  IFS=: builtin read -r -a entries <<<"$PATH"
  for entry in ${entries[@]+"${entries[@]}"}; do
    case "$entry" in /*) ;; *) continue ;; esac
    phys="$(sg_physical_dir "$entry")" || continue
    if [ -n "$root" ] && sg_inside "$phys" "$1"; then continue; fi
    kept="${kept:+$kept:}$entry"
  done
  PATH="$kept"
}

# Classify the leading bytes of a regular executable using shell builtins only
# (zero external /usr/bin/od forks). None of the 4-byte ELF or Mach-O magics
# contain a NUL byte, so a NUL-delimited read captures them. Four characters
# are at least four bytes in any locale, hence the prefix match. Never switch
# the locale here: Bash 5.3 can crash on that in a subshell when the caller has
# no locale set, and the crash reads as "unsafe program".
_sg_magic_kind() {
  local hdr=""
  IFS= builtin read -r -n 4 -d '' hdr 2>/dev/null < "$1" || true
  case "$hdr" in
    $'\x7fELF'*|$'\xcf\xfa\xed\xfe'*|$'\xce\xfa\xed\xfe'*|$'\xfe\xed\xfa\xcf'*|$'\xfe\xed\xfa\xce'*|$'\xca\xfe\xba\xbe'*|$'\xbe\xba\xfe\xca'*)
      _SG_MAGIC=native ;;
    '#!'*)
      _SG_MAGIC=script ;;
    *)
      _SG_MAGIC=other ;;
  esac
}

# sg_realpath <absolute-path>: follow every symlink, then canonicalize the dir.
_sg_realpath_var() {
  local p="$1" link dir="" n=0 orig_pwd="" old_pwd="${OLDPWD-}" old_set="${OLDPWD+1}"
  while [ -L "$p" ]; do
    n=$((n + 1))
    [ "$n" -le 40 ] || return 1
    [ -n "$SG_READLINK" ] || return 1
    link="$("$SG_READLINK" "$p")" || return 1
    case "$link" in /*) p="$link" ;; *) p="${p%/*}/$link" ;; esac
  done
  if [ -n "${PWD:-}" ] && [ -d "$PWD" ]; then
    orig_pwd="$PWD"
    if CDPATH='' builtin cd -P -- "${p%/*}" 2>/dev/null; then
      dir="$PWD"
    fi
    CDPATH='' builtin cd -- "$orig_pwd" 2>/dev/null || CDPATH='' builtin cd -P -- "$orig_pwd" 2>/dev/null || return 1
    if [ -n "$old_set" ]; then OLDPWD="$old_pwd"; else builtin unset OLDPWD; fi
    [ -n "$dir" ] || return 1
  else
    dir="$(sg_physical_dir "${p%/*}")" || return 1
  fi
  _SG_REALPATH="$dir/${p##*/}"
}

sg_realpath() {
  _sg_realpath_var "$@" || return $?
  builtin printf '%s\n' "$_SG_REALPATH"
}

# Walk *each* component and symlink, not just the final realpath. A link
# outside the checkout may bounce through a project-controlled link and back
# out again; accepting only the final target would trust that intermediate
# component. The only external reader used here is the fixed system readlink.
_sg_checked_path_var() {
  local pending="$1" root="$2" current=/ part rest candidate target links=0
  [ -d "$root" ] || return 3
  case "$pending" in /*) pending="${pending#/}" ;; *) pending="${PWD#/}/$pending" ;; esac
  while [ -n "$pending" ]; do
    part="${pending%%/*}"
    if [ "$part" = "$pending" ]; then rest=""; else rest="${pending#*/}"; fi
    pending="$rest"
    case "$part" in
      ''|.) continue ;;
      ..) current="${current%/*}"; [ -n "$current" ] || current=/; continue ;;
    esac
    candidate="${current%/}/$part"
    if sg_inside "$candidate" "$root"; then return 3; fi
    if [ -L "$candidate" ]; then
      links=$((links + 1))
      [ "$links" -le 40 ] && [ -n "$SG_READLINK" ] || return 3
      # If the scanned root itself contains the system reader, there is no
      # trusted primitive with which to follow a link.
      sg_inside "$SG_READLINK" "$root" && return 3
      target="$("$SG_READLINK" "$candidate")" || return 3
      [ -n "$target" ] || return 3
      case "$target" in /*) current=/; target="${target#/}" ;; esac
      pending="$target${pending:+/$pending}"
    else
      [ -e "$candidate" ] || return 3
      current="$candidate"
    fi
  done
  _SG_CHECKED_PATH="$current"
}

sg_checked_path() {
  _sg_checked_path_var "$@" || return $?
  builtin printf '%s\n' "$_SG_CHECKED_PATH"
}

# Check executable scripts as well as their interpreters. In particular env's
# interpreter is discovered only on a project-sanitized PATH. The actual
# interpreter must be native: a script shim can be outside the project yet
# choose a project-owned executable from the cwd or inherited environment.
# Reject ambiguous env options/assignments and scripts without a shebang:
# Bash otherwise runs executable text after ENOEXEC. A depth bound rejects cycles.
_sg_checked_program_var() {
  local path="$1" root="$2" depth="${3:-0}" real first interpreter env_program i
  local -a words=()
  [ "$depth" -lt 16 ] || return 3
  _sg_checked_path_var "$path" "$root" || return 3
  real="$_SG_CHECKED_PATH"
  [ -f "$real" ] && [ -x "$real" ] || return 3
  _sg_magic_kind "$real"
  case "$_SG_MAGIC" in
    native) ;;
    script)
      IFS= builtin read -r first < "$real" || [ -n "$first" ] || return 3
      first="${first#\#!}"
      IFS=$' \t' builtin read -r -a words <<< "$first"
      [ "${#words[@]}" -gt 0 ] || return 3
      interpreter="${words[0]}"
      case "$interpreter" in /*) ;; *) return 3 ;; esac
      _sg_checked_path_var "$interpreter" "$root" || return 3
      interpreter="$_SG_CHECKED_PATH"
      if { [ -e /usr/bin/env ] && [ "$interpreter" -ef /usr/bin/env ]; } \
         || { [ -e /bin/env ] && [ "$interpreter" -ef /bin/env ]; }; then
        _sg_checked_program_var "$interpreter" "$root" $((depth + 1)) || return 3
        i=1
        if [ "${words[$i]:-}" = -S ]; then i=$((i + 1)); fi
        if [ "${words[$i]:-}" = -- ]; then i=$((i + 1)); fi
        env_program="${words[$i]:-}"
        case "$env_program" in ''|-*|*=*|*\\*|*\'*|*\"*) return 3 ;; esac
        case "$env_program" in
          /*) interpreter="$env_program" ;;
          */*) return 3 ;;
          *) interpreter="$(sg_path_sanitize "$root" && builtin type -P "$env_program")" || return 3 ;;
        esac
      fi
      _sg_checked_program_var "$interpreter" "$root" $((depth + 1)) || return 3
      interpreter="$_SG_CHECKED_PROGRAM"
      _sg_magic_kind "$interpreter"
      [ "$_SG_MAGIC" = native ] || return 3
      ;;
    *) return 3 ;;
  esac
  _SG_CHECKED_PROGRAM="$real"
}

sg_checked_program() {
  _sg_checked_program_var "$@" || return $?
  builtin printf '%s\n' "$_SG_CHECKED_PROGRAM"
}

_sg_resolve_engine_var() {
  local bin
  bin="$(builtin type -P "$1")" || return 1
  [ -n "$bin" ] || return 1
  if ! _sg_checked_program_var "$bin" "$2"; then
    builtin printf 'security-gate: refusing %s at %s: unsafe path or interpreter for project %s\n' "$1" "$bin" "$2" >&2
    return 3
  fi
  # Preserve the checked entry's argv[0] (some multi-call binaries use it),
  # while requiring an absolute path. The checked links must stay stable for
  # the run, the same filesystem assumption made by sg_resolve_python.
  case "$bin" in /*) ;; *) bin="$PWD/$bin" ;; esac
  _SG_RESOLVED_ENGINE="$bin"
}

sg_resolve_engine() {
  _sg_resolve_engine_var "$@" || return $?
  builtin printf '%s\n' "$_SG_RESOLVED_ENGINE"
}

# Pin each bare helper to its checked path. Missing optional helpers retain
# their normal command-not-found behavior; an unsafe helper is never run.
sg_vet_helpers() {
  local root="$1" name rc
  shift
  for name in "$@"; do
    rc=0
    _sg_resolve_engine_var "$name" "$root" || rc=$?
    [ "$rc" -ne 3 ] || return 3
    [ "$rc" -ne 0 ] || builtin hash -p "$_SG_RESOLVED_ENGINE" "$name"
  done
}

# Read baseline's shared local configuration as data, never as shell. The
# accepted literal/default grammar matches the diff gate's pinned parser; the
# allowlist includes the documented shared keys even when only diff uses one.
sg_parse_local_config() {
  local line key val raw tail default n=0 whitespace=$' \t\r\n\v\f'
  # Literal shell patterns preserve C grammar without changing Bash's locale.
  SG_CONFIG_BAD_LINE=0
  while IFS= builtin read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line="${line#"${line%%[!$whitespace]*}"}"
    case "$line" in ''|'#'*) continue ;; esac
    SG_CONFIG_BAD_LINE="$n"
    case "$line" in *=*) ;; *) return 1 ;; esac
    key=${line%%=*} val=${line#*=}
    case "$key" in
      SECURITY_GATE_STACK_PROFILE|SECURITY_GATE_PROJECT_NAME|SECURITY_GATE_AUDIT_DIR|\
      SECURITY_GATE_SEMGREP_TIMEOUT|SECURITY_GATE_SHELLCHECK|SECURITY_GATE_SHELLCHECK_EXCLUDE_GLOBS|\
      SECURITY_GATE_GARAK_TARGET|SECURITY_GATE_GARAK_PROBES|SECURITY_GATE_GARAK_TIMEOUT|\
      SECURITY_GATE_LLM_TIMEOUT_S|SECURITY_GATE_STACK_VALIDATORS|LLM_PROVIDER|LLM_MODEL) ;;
      *) return 1 ;;
    esac
    default=false
    case "$val" in
      '"'*)
        val=${val#'"'}
        case "$val" in *'"'*) tail=${val#*'"'}; val=${val%%'"'*} ;; *) return 1 ;; esac
        case "$val" in
          '${'*':-'*'}')
            raw=${val#'${'}; raw=${raw%%':-'*}
            [ "$raw" = "$key" ] || return 1
            val=${val#*':-'}; val=${val%'}'}
            case "$val" in *'}'*) return 1 ;; esac
            default=true ;;
        esac
        case "$val" in *'$'*|*'`'*|*'\'*|*'"'*) return 1 ;; esac ;;
      "'"*)
        val=${val#"'"}
        case "$val" in *"'"*) tail=${val#*"'"}; val=${val%%"'"*} ;; *) return 1 ;; esac ;;
      *)
        raw=$val; val=${val%%[$whitespace]*}; tail=${raw#"$val"}
        case "$val" in *[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_./:,@+%=-]*) return 1 ;; esac ;;
    esac
    case "$tail" in
      '') ;;
      [$whitespace]*) tail=${tail#"${tail%%[!$whitespace]*}"}; case "$tail" in ''|'#'*) ;; *) return 1 ;; esac ;;
      *) return 1 ;;
    esac
    if [ "$default" = false ] || [ -z "${!key:-}" ]; then
      builtin printf -v "$key" '%s' "$val"
    fi
    builtin export "${key?}"
  done < "$1"
  # shellcheck disable=SC2034  # consumed by the calling baseline
  SG_CONFIG_BAD_LINE=0
}

# A python3 found on PATH may be a shim (pyenv's is `#!/usr/bin/env bash`)
# that picks what it runs from state the checkout or the caller's environment
# can set: the cwd's .python-version, PYENV_VERSION, PYENV_HOOK_PATH, PATH.
# Ask it once which binary it runs, from /, under `env -i` with only a
# sanitized PATH, HOME and LANG=C, running the file its path resolves to (the
# one just checked), not the lexical path whose links could change. Then
# vouch for the answer and run that binary directly, never the shim: a
# regular native executable (ELF or Mach-O, so no script or text Bash would
# interpret) outside the project by filesystem identity. A shim that cannot
# work from that minimal environment fails closed (rc 3).
#
# Trust boundary: the answer is the interpreter's own report, so an
# executable outside the project that the caller put on PATH is trusted to
# report honestly; env -i keeps PYTHONEXECUTABLE and __PYVENV_LAUNCHER__ from
# rewriting a real CPython's report. Directory entries on the resolved paths
# are assumed stable for the run (a concurrent swap is out of scope).
sg_resolve_python() {
  local candidate real exe env_bin rc=0 sanitized_path saved_path="$PATH"
  [ -d "$1" ] || return 3
  if [ -x /usr/bin/env ]; then env_bin=/usr/bin/env
  elif [ -x /bin/env ]; then env_bin=/bin/env
  else return 3
  fi
  if ! sg_path_sanitize "$1"; then
    PATH="$saved_path"
    return 3
  fi
  sanitized_path="$PATH"
  _sg_resolve_engine_var python3 "$1" || rc=$?
  PATH="$saved_path"
  [ "$rc" -eq 0 ] || return "$rc"
  candidate="$_SG_RESOLVED_ENGINE"
  _sg_realpath_var "$candidate" || return 3
  real="$_SG_REALPATH"
  if sg_inside "$real" "$1"; then return 3; fi
  exe="$(builtin cd / \
         && "$env_bin" -i PATH="$sanitized_path" HOME="${HOME:-/}" LANG=C \
              "$real" -I -c 'import sys; print(sys.executable)' 2>/dev/null)" || return 3
  case "$exe" in /*) ;; *) return 3 ;; esac
  case "$exe" in *$'\n'*) return 3 ;; esac
  _sg_checked_path_var "$exe" "$1" || return 3
  exe="$_SG_CHECKED_PATH"
  [ -f "$exe" ] && [ -x "$exe" ] || return 3
  if sg_inside "$exe" "$1"; then return 3; fi
  _sg_magic_kind "$exe"
  [ "$_SG_MAGIC" = native ] || return 3
  builtin printf '%s\n' "$exe"
}
