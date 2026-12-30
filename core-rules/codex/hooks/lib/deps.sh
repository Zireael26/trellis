#!/usr/bin/env bash
# Shared dependency helpers for Trellis hooks.
# Sourced by each hook. Sibling location: lib/ alongside the hook scripts.
#
# Plan task: P3.5 (extract shared hook utilities).
#
# Ship rules:
#   - sync-hooks.sh / sync-codex-hooks.sh copy this file alongside *.sh.
#   - onboard-project.sh seeds .claude/hooks/lib/ + .codex/hooks/lib/.
#   - Functions are prefixed _se_ to avoid clashing with consumer scripts.

# _se_require_jq <hook-name> [block]
#   - if jq is available → return 0
#   - with `block` (bright-line PreToolUse guards) → a block document + exit 2.
#     TRELLIS_NO_JQ_DEGRADE never applies here: a bright-line guard must not
#     become a no-op.
#   - if TRELLIS_NO_JQ_DEGRADE=1   → write a stderr breadcrumb + exit 0
#   - otherwise                    → write stderr install help + exit 1
#
# Replaces the inline `if ! command -v jq ...; then exit 0; fi` pattern that
# silently dropped enforcement on jq-less environments (audit §3.2 / P1.5).
_se_require_jq() {
  local hook="${1:-hook}"
  if command -v jq >/dev/null 2>&1; then return 0; fi
  if [ "${2:-}" = block ]; then
    printf '{"decision":"block","reason":"%s: jq required but not found; refusing"}\n' "$hook"
    echo "${hook}: jq required but not found; refusing — install jq (brew install jq | apt-get install -y jq); TRELLIS_NO_JQ_DEGRADE does not apply to this guard" >&2
    exit 2
  fi
  if [ "${TRELLIS_NO_JQ_DEGRADE:-0}" = "1" ]; then
    echo "${hook}: jq not found; TRELLIS_NO_JQ_DEGRADE=1 — degrading to no-op (install jq: brew install jq | apt-get install -y jq)" >&2
    exit 0
  fi
  echo "${hook}: jq required but not found — install jq (brew install jq | apt-get install -y jq) or set TRELLIS_NO_JQ_DEGRADE=1 to allow degradation" >&2
  exit 1
}

# _se_project_dir
#   - prints CODEX_PROJECT_DIR if set, else CLAUDE_PROJECT_DIR if set, else $PWD
#   - replaces the duplicated `${CODEX_PROJECT_DIR:-${CLAUDE_PROJECT_DIR:-$PWD}}`
#     fallback in 6+ hooks across both harnesses.
_se_project_dir() {
  printf '%s' "${CODEX_PROJECT_DIR:-${CLAUDE_PROJECT_DIR:-$PWD}}"
}

# _se_harness_home <root>
#   - selects the fixed per-harness runtime namespace beneath <root>.
#   - only the validated enum value TRELLIS_HARNESS=pi selects .pi; unset,
#     codex, and every other value preserve the existing .codex default.
#   - callers cannot supply an arbitrary filesystem destination through env.
_se_harness_home() {
  local root="$1"
  case "${TRELLIS_HARNESS:-codex}" in
    pi) printf '%s/.pi' "$root" ;;
    antigravity) printf '%s/.agents' "$root" ;;
    *) printf '%s/.codex' "$root" ;;
  esac
}

# _se_emit_hook_context <HookEventName> <message>
#   - emits Codex's current event-specific advisory shape.
#   - SessionStart/PostToolUse/SubagentStart/UserPromptSubmit context is not a
#     top-level `additionalContext`; Codex 0.142+ requires it under
#     `hookSpecificOutput` with the matching hookEventName.
_se_emit_hook_context() {
  local event="$1" msg="$2"
  jq -nc --arg event "$event" --arg msg "$msg" \
    '{hookSpecificOutput: {hookEventName: $event, additionalContext: $msg}}'
}

# _se_emit_system_message <message>
#   - emits a Stop-safe advisory. Codex Stop output does not accept
#     `additionalContext`; `systemMessage` is part of the Stop output schema.
_se_emit_system_message() {
  local msg="$1"
  jq -nc --arg msg "$msg" '{systemMessage: $msg}'
}

# _se_repo_root <dir>
#   - prints the canonical repo root resolved via `git rev-parse --git-common-dir`
#     (one level up from the common dir), so worktree sessions still see
#     `context-log.md` and `gotchas.md` at the main checkout.
#   - falls back to <dir> when git is unavailable, the path is not a git repo,
#     or any step fails — never errors. Caller can treat the output as a
#     directory path regardless.
#
# Replaces the inline `__se_repo_root` block in the three context-log hooks
# (session-context, save-context-log, post-compact-context) on both harnesses.
# See `audits/2026-05-11-cross-project-process-audit.md` and the
# `0001-fix-hooks-context-log-canonical-root.patch` history.
_se_repo_root() {
  local dir="$1" common
  command -v git >/dev/null 2>&1 || { printf '%s' "$dir"; return; }
  # One git process: --git-common-dir fails outside a repository exactly where
  # a separate --is-inside-work-tree probe fails (both set up the repository
  # first and print "false"/a path with status 0 inside .git or a bare repo).
  common=$(git -C "$dir" rev-parse --git-common-dir 2>/dev/null) || { printf '%s' "$dir"; return; }
  [ -n "$common" ] || { printf '%s' "$dir"; return; }
  case "$common" in
    /*) ;;
    *) common="${dir}/${common}" ;;
  esac
  ( cd "${common}/.." 2>/dev/null && pwd ) || printf '%s' "$dir"
}

# _se_in_repo_file <root> <relative-path>
#   - succeeds for a regular file when neither it nor any directory between it
#     and <root> is a symlink. A repository can carry a link to any file this
#     user can read, and SessionStart shows the model what it reads.
_se_in_repo_file() {
  local at="$1" rest="$2/"
  while [ -n "$rest" ]; do
    at="$at/${rest%%/*}"
    rest="${rest#*/}"
    [ ! -L "$at" ] || return 1
  done
  [ -f "$at" ]
}

# --- Context-log redaction ---
# _SCL_REDACT
#   - the one list of secret shapes hidden from saved session text, as a jq
#     `def redact` to put before a program. Both deps.sh files hold it unchanged
#     (save-context-log.bats compares them), and native save.rs holds the same
#     rows (REDACTIONS); its unit test compares them with these.
#   - a private key goes from its BEGIN line to its END line, to the end of the
#     text when END is missing, and from the start when only END is there.
# shellcheck disable=SC2034  # Read by the cores that source this file.
_SCL_REDACT='def redact:
  gsub("AKIA[0-9A-Z]{16}"; "[REDACTED]")
  | gsub("sk-ant-[A-Za-z0-9_-]{20,}"; "[REDACTED]")
  | gsub("sk-[A-Za-z0-9_-]{20,}"; "[REDACTED]")
  | gsub("gh[pousr]_[A-Za-z0-9]{20,}"; "[REDACTED]")
  | gsub("github_pat_[A-Za-z0-9_]{20,}"; "[REDACTED]")
  | gsub("xox[baprs]-[A-Za-z0-9-]{10,}"; "[REDACTED]")
  | gsub("Bearer [A-Za-z0-9._~+/=-]{20,}"; "Bearer [REDACTED]")
  | gsub("([Rr][Ee][Dd][Ii][Ss][Ss]?|[Mm][Oo][Nn][Gg][Oo][Dd][Bb]([+][Ss][Rr][Vv])?|([Pp][Oo][Ss][Tt][Gg][Rr][Ee][Ss]([Qq][Ll])?|[Mm][Yy][Ss][Qq][Ll])([+][A-Za-z0-9_]+)?|[Mm][Aa][Rr][Ii][Aa][Dd][Bb])://([^ \\t\\r\\n\\x22\\x27]*([?&;]|u0026)[A-Za-z0-9_.-]*[Pp][Aa][Ss][Ss]([Ww]([Oo][Rr])?[Dd]([1-3]|[Ss][Hh][Aa]1)?|[Pp][Hh][Rr][Aa][Ss][Ee])=[^& \\t\\r\\n\\x22\\x27]+|[^:@/ \\t\\r\\n\\x22\\x27]*:[^/ \\t\\r\\n\\x22\\x27]+@)"; "[REDACTED]")
  | gsub("X-(Goog|Amz)-Signature(=|%3[Dd])[0-9A-Fa-f]{64,}"; "[REDACTED]")
  | gsub("([?&;]|u0026|%26|%3[Ff])sig(=|%3[Dd])([A-Za-z0-9+/]|%(25)?2[BbFf]){43}(=|%(25)?3[Dd])"; "[REDACTED]")
  | gsub("([?&;]|u0026|%26|%3[Ff])Signature(=|%3[Dd])([A-Za-z0-9~_+/=-]|%(25)?(2[BbFf]|3[Dd]|7[Ee])){64,}"; "[REDACTED]")
  | gsub("-----BEGIN [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----(?s:.)*?(?:-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----|\\z)"; "[REDACTED PRIVATE KEY]")
  | gsub("\\A(?s:.)*-----END [A-Z0-9 ]*PRIVATE KEY(?: BLOCK)?-----"; "[REDACTED PRIVATE KEY]");'

# --- Per-branch context log (spec 087 W10/T35) ---
# _se_context_log_hash8 <raw-name>
#   - first 8 hex of SHA-256 of the UNSANITISED name (no trailing newline),
#     so two branch names that sanitise alike never share a file. Fails
#     (prints nothing) when no sha256 tool answers with 64 lowercase hex.
_se_context_log_hash8() {
  local raw="$1" sum=""
  if command -v sha256sum >/dev/null 2>&1; then
    sum=$(printf '%s' "$raw" | sha256sum 2>/dev/null) || sum=""
    sum=${sum%%[[:space:]]*}
    case "$sum" in *[!0-9a-f]*) sum="" ;; esac
    [ "${#sum}" -eq 64 ] || sum=""
  fi
  if [ -z "$sum" ] && command -v shasum >/dev/null 2>&1; then
    sum=$(printf '%s' "$raw" | shasum -a 256 2>/dev/null) || sum=""
    sum=${sum#"${sum%%[![:space:]]*}"}
    sum=${sum%%[[:space:]]*}
    case "$sum" in *[!0-9a-f]*) sum="" ;; esac
    [ "${#sum}" -eq 64 ] || sum=""
  fi
  [ -n "$sum" ] || return 1
  printf '%s' "${sum:0:8}"
}

# _se_context_log_raw_name <project-dir>
#   - the current branch name, or for a detached HEAD the worktree directory
#     basename, or outside a repo the project directory basename. Never the
#     literal "HEAD" of a detached checkout.
_se_context_log_raw_name() {
  local dir="$1" branch="" top=""
  if command -v git >/dev/null 2>&1; then
    branch=$(git -C "$dir" rev-parse --abbrev-ref HEAD 2>/dev/null) || branch=""
    if [ -n "$branch" ] && [ "$branch" != "HEAD" ]; then
      printf '%s' "$branch"
      return 0
    fi
    top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || top=""
    [ -n "$top" ] && dir="$top"
  fi
  while [ "$dir" != "/" ] && [ "${dir%/}" != "$dir" ]; do dir="${dir%/}"; done
  printf '%s' "${dir##*/}"
}

# _se_context_log_filename <raw-name>
#   - "<sanitised>-<hash8>.md": every byte outside [A-Za-z0-9._-] becomes
#     '-', then the hash of the unsanitised name disambiguates collisions.
_se_context_log_filename() {
  local raw="$1" sanitised hash8=""
  sanitised=$(printf '%s' "$raw" | LC_ALL=C tr -c 'A-Za-z0-9._-' '-')
  [ -n "$sanitised" ] || sanitised="worktree"
  hash8=$(_se_context_log_hash8 "$raw") || hash8="00000000"
  printf '%s-%s.md' "$sanitised" "$hash8"
}

# _se_context_log_path <canonical-root> <project-dir>
#   - the per-branch log under the canonical root:
#     <root>/.claude/context-log/<branch>-<hash8>.md. Under the canonical
#     root (not the worktree) so removing a worktree does not delete it.
_se_context_log_path() {
  printf '%s/.claude/context-log/%s' "$1" "$(_se_context_log_filename "$(_se_context_log_raw_name "$2")")"
}

# _se_context_log_is_main <project-dir>
#   - true when the checkout is the main worktree (git dir == common dir),
#     or outside a git repo (no other checkout exists to fold into).
_se_context_log_is_main() {
  local dir="$1" gd="" common="" canon_gd canon_common
  command -v git >/dev/null 2>&1 || return 0
  gd=$(git -C "$dir" rev-parse --git-dir 2>/dev/null) || return 0
  common=$(git -C "$dir" rev-parse --git-common-dir 2>/dev/null) || return 0
  [ -n "$gd" ] && [ -n "$common" ] || return 0
  case "$gd" in /*) ;; *) gd="$dir/$gd" ;; esac
  case "$common" in /*) ;; *) common="$dir/$common" ;; esac
  canon_gd=$(CDPATH='' cd "$gd" 2>/dev/null && pwd -P) || return 0
  canon_common=$(CDPATH='' cd "$common" 2>/dev/null && pwd -P) || return 0
  [ "$canon_gd" = "$canon_common" ]
}

# _se_context_log_legacy_branch <file>
#   - prints the branch recorded in a legacy log's ## Branch section, or
#     nothing when the file has none (its writer always emitted one inside
#     a work tree, so a missing line means the writer branch is unproven).
_se_context_log_legacy_branch() {
  awk '/^## Branch$/{getline; print; exit}' "$1" 2>/dev/null
}

# _se_context_log_read_path <canonical-root> <project-dir>
#   - the per-branch log for this checkout when it exists; else the legacy
#     root context-log.md, but only on the main checkout AND only when the
#     legacy file's recorded ## Branch equals this checkout's raw name
#     (a branch-less legacy file qualifies only outside a work tree, where
#     the writer emits no Branch section), so switching branches in the
#     main checkout never injects another branch's legacy log (and a
#     mixed-release 1.6.x writer rewriting the root file cannot feed a
#     foreign log either); else the per-branch
#     path (which does not exist yet). Always prints a path and returns 0;
#     callers stat it.
_se_context_log_read_path() {
  local root="$1" dir="$2" candidate
  candidate=$(_se_context_log_path "$root" "$dir")
  if [ -f "$candidate" ]; then
    printf '%s' "$candidate"
    return 0
  fi
  if _se_context_log_is_main "$dir" && [ -f "$root/context-log.md" ]; then
    local legacy_branch
    legacy_branch=$(_se_context_log_legacy_branch "$root/context-log.md")
    if [ "$legacy_branch" = "$(_se_context_log_raw_name "$dir")" ]; then
      printf '%s' "$root/context-log.md"
      return 0
    fi
    # Outside a work tree the writer emits no ## Branch section, so a
    # branch-less legacy log there is this directory's own and may fall
    # back; inside a work tree a missing branch line proves nothing.
    if [ -z "$legacy_branch" ] && ! git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      printf '%s' "$root/context-log.md"
      return 0
    fi
  fi
  printf '%s' "$candidate"
}

# _se_state_key <transcript_path> <session_id>
#   - prints the 16-hex state key for the re-read guard's per-session state
#     files, or prints NOTHING (empty) on any failure (caller fails-open).
#   - SOURCE precedence: session_id PRIMARY, transcript_path FALLBACK,
#     literal "default" last. (DL-P5-09: session_id is reliably present on every
#     Claude/Codex event; transcript_path is NullableString with cross-event
#     population unconfirmed — keying off it first risked stamp-turn and the
#     guard deriving DIFFERENT keys → the guard reads a never-written .epoch →
#     permanent silent permit. One shared helper ELIMINATES the drift class.)
#   - SUM = SHA-256 of SRC; key = first 16 hex of the sum's first field. The
#     digest comes from sha256sum where it exists (coreutils; macOS 14+), one C
#     process against shasum's perl start, and from shasum otherwise or when
#     sha256sum prints anything but 64 lowercase hex.
_se_state_key() {
  local tp="${1:-}" sid="${2:-}" src sum=""
  if [ -n "$sid" ]; then
    src="$sid"
  elif [ -n "$tp" ]; then
    src="$tp"
  else
    src="default"
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    sum=$(printf '%s' "$src" | sha256sum 2>/dev/null) || sum=""
    sum=${sum%%[[:space:]]*}
    case "$sum" in *[!0-9a-f]*) sum="" ;; esac
    [ "${#sum}" -eq 64 ] || sum=""
  fi
  if [ -z "$sum" ]; then
    sum=$(printf '%s' "$src" | shasum -a 256 2>/dev/null) || return 1
    sum=${sum#"${sum%%[![:space:]]*}"}
    sum=${sum%%[[:space:]]*}
  fi
  [ -n "$sum" ] || return 1
  printf '%s' "${sum:0:16}"
}

# _se_stop_sha256_text <bytes> — full digest for the Stop reuse key. The
# input is already held in a shell variable so a malformed/failed sha256sum
# can be retried with shasum without re-reading a consumed pipe. Both tools
# must return a 64-byte lowercase hex digest; uncertainty is a reuse miss.
_se_stop_sha256_text() {
  local src="$1" sum=""
  if command -v sha256sum >/dev/null 2>&1; then
    sum=$(printf '%s' "$src" | sha256sum 2>/dev/null) || sum=""
    sum=${sum%%[[:space:]]*}
    case "$sum" in *[!0-9a-f]*) sum="" ;; esac
    [ "${#sum}" -eq 64 ] || sum=""
  fi
  if [ -z "$sum" ]; then
    command -v shasum >/dev/null 2>&1 || return 1
    sum=$(printf '%s' "$src" | shasum -a 256 2>/dev/null) || return 1
    sum=${sum%%[[:space:]]*}
    case "$sum" in *[!0-9a-f]*) return 1 ;; esac
    [ "${#sum}" -eq 64 ] || return 1
  fi
  printf '%s' "$sum"
}

# _se_normpath <path>
#   - prints a LEXICALLY normalized path. No file-existence required (must work
#     for new files). bash 3.2 / BSD-awk safe — pure string ops, NO realpath /
#     readlink -f (absent / non-portable on macOS).
#   - Normalize (DL-P5-10): strip a leading './'; collapse '//' to '/'; collapse
#     '/./' to '/'; resolve a real 'X/../' segment lexically; drop a trailing
#     '/' (but keep a bare '/'). The SAME normalized spelling must be produced
#     on the store side (track-read) and the compare side (reread-guard), so
#     './foo' ≡ 'foo' ≡ 'a/../foo'. A near-no-op for Claude's absolute paths;
#     this fixes the Codex relative-path IN_SET self-block.
_se_normpath() {
  local p="${1:-}"
  [ -n "$p" ] || { printf '%s' "$p"; return; }
  # Already normal (no empty, "." or ".." segment, no trailing "/"): the awk
  # pass below would print it unchanged, so skip that process.
  case "/${p#/}/" in
    *//*|*/./*|*/../*) ;;
    *) printf '%s' "$p"; return ;;
  esac
  # awk does the segment work so the '..' resolution is robust; it preserves a
  # leading '/' (absolute) and the './' / '//' / '/./' collapses lexically.
  printf '%s' "$p" | awk '
    {
      path = $0
      # remember whether the path is absolute, then split on "/".
      abs = (substr(path, 1, 1) == "/") ? 1 : 0
      n = split(path, parts, "/")
      top = 0            # stack depth of the resolved output segments
      for (i = 1; i <= n; i++) {
        seg = parts[i]
        if (seg == "" || seg == ".") {
          # empty segment (from "//" or leading/trailing "/") or "." → drop.
          continue
        }
        if (seg == "..") {
          if (top > 0 && stack[top] != "..") {
            # pop a real preceding segment (lexical X/.. resolution).
            top--
          } else if (abs) {
            # ".." at the root of an absolute path → drop (stays at root).
            continue
          } else {
            # leading ".." on a relative path has nothing to pop → keep it.
            stack[++top] = ".."
          }
          continue
        }
        stack[++top] = seg
      }
      out = ""
      for (i = 1; i <= top; i++) {
        out = (out == "") ? stack[i] : out "/" stack[i]
      }
      if (abs) {
        out = "/" out          # bare "/" survives (out == "" → just "/")
      } else if (out == "") {
        out = "."              # relative path that normalized to nothing → "."
      }
      printf "%s", out
    }
  '
}

# --- Stop state ----------------------------------------------------------------
# Stop compares the tree with its last recorded decision in
# <git-dir>/trellis-local/last-verified.json (deps-heavy.sh). Same-uid files
# cannot be made unforgeable: an agent that deliberately rewrites the record
# can still suppress the demand (accepted residual, hooks.md § stop-verify);
# the push gate re-checks what it reads.

# _se_stop_sha256 — hash stdin in the selected utility's native output format.
# Prefer existing shasum (macOS); select before reading stdin, never retry a
# failed command against an already-consumed stream.
_se_stop_sha256() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum
  else
    return 1
  fi
}

# _se_stop_state_dir <dir>
#   - prints <TRELLIS_HOME|~/.trellis>/state/stop-verify/<16 hex of the
#     worktree's physical path>, outside any worktree, so Stop's fingerprint
#     cache never dirties the tree it measures and linked worktrees stay
#     separate. Fails outside a git worktree or without TRELLIS_HOME/HOME.
#     Creates nothing.
_se_stop_state_dir() {
  local home top sum
  if [ -n "${TRELLIS_HOME:-}" ]; then
    home="$TRELLIS_HOME"
  elif [ -n "${HOME:-}" ]; then
    home="$HOME/.trellis"
  else
    return 1
  fi
  top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) && [ -n "$top" ] || return 1
  top=$(CDPATH='' cd -P "$top" 2>/dev/null && pwd -P) || return 1
  sum=$({ printf '%s' "$top" | _se_stop_sha256; } 2>/dev/null) || return 1
  sum=${sum%% *}
  [ "${#sum}" -eq 64 ] || return 1
  printf '%s/state/stop-verify/%s' "$home" "${sum:0:16}"
}

# Release-store ACL listing semantics, restricted to the exact trusted paths:
# Darwin -e exposes ACL rows even when @ hides +; GNU ls marks ACLs with +.
# A malformed or incomplete listing is unknown. Pure Bash parsing adds no
# process beyond the one /bin/ls for all entries.
_se_acl_listing_safe() {
  local listing="$1" expected="$2" line mode links who group size month day clock name permissions suffix count=0
  case "$expected" in ''|*[!0-9]*) return 1 ;; esac
  [ "$expected" -gt 0 ] || return 1
  while IFS= read -r line; do
    [ -n "$line" ] || return 1
    IFS=$' \t' read -r mode links who group size month day clock name <<< "$line"
    [ -n "$mode" ] && [ -n "$links" ] && [ -n "$who" ] && [ -n "$group" ] \
      && [ -n "$size" ] && [ -n "$month" ] && [ -n "$day" ] && [ -n "$clock" ] && [ -n "$name" ] || return 1
    case "$links:$size:$day" in *[!0-9:]*) return 1 ;; esac
    [ "${#mode}" -ge 10 ] && [ "${#mode}" -le 11 ] || return 1
    case "${mode:0:1}" in -|d) ;; *) return 1 ;; esac
    permissions=${mode:1:9}; suffix=${mode:10}
    case "$permissions" in *[!rwxstST-]*) return 1 ;; esac
    case "$suffix" in ''|'@'|'.') ;; *) return 1 ;; esac
    count=$((count + 1))
  done <<< "$listing"
  [ "$count" -eq "$expected" ]
}
_se_paths_no_acl() {
  local platform="$1" listing
  shift
  [ "$#" -gt 0 ] || return 1
  case "$platform" in
    Darwin) listing=$(/usr/bin/env LC_ALL=C TIME_STYLE=locale /bin/ls -lde "$@" 2>/dev/null) || return 1 ;;
    Linux) listing=$(/usr/bin/env LC_ALL=C TIME_STYLE=locale /bin/ls -ld "$@" 2>/dev/null) || return 1 ;;
    *) return 1 ;;
  esac
  _se_acl_listing_safe "$listing" "$#"
}

# Functions only the Stop, edit-verification, spec, receipt, context-save and
# doctor paths use live in lib/deps-heavy.sh beside this file, so the hooks
# that never call them do not parse them. _se_load_heavy sources it once, from
# the same directory (and so the same proven, embedded or stamped copy) as this
# file. A missing, symlinked or unloadable copy fails closed: it returns 70 and
# the stubs below exit 70 rather than run with an absent function.
_se_load_heavy() {
  [ -z "${__se_heavy_loaded:-}" ] || return 0
  local lib="${BASH_SOURCE[0]%/*}/deps-heavy.sh"
  # shellcheck source=deps-heavy.sh disable=SC1090
  if [ ! -f "$lib" ] || [ -L "$lib" ] || ! . "$lib" || [ "${__se_heavy_loaded:-}" != 1 ]; then
    printf 'trellis hooks: %s is missing or failed to load; refusing\n' "$lib" >&2
    return 70
  fi
}

# First-call stubs: load deps-heavy.sh, then call the real definition.
# Sourcing this file again replaces any loaded definitions with these stubs, so
# the loaded flag is cleared with them; otherwise a stub would call itself.
unset __se_heavy_loaded
_se_inherited_project_mismatch() { _se_load_heavy || exit 70; _se_inherited_project_mismatch "$@"; }
_se_fp_classify() { _se_load_heavy || exit 70; _se_fp_classify "$@"; }
_se_hook_state_git() { _se_load_heavy || exit 70; _se_hook_state_git "$@"; }
_se_flagged_candidates() { _se_load_heavy || exit 70; _se_flagged_candidates "$@"; }
_se_index_stamp() { _se_load_heavy || exit 70; _se_index_stamp "$@"; }
_se_unmasked_index() { _se_load_heavy || exit 70; _se_unmasked_index "$@"; }
_se_flagged_changed_files() { _se_load_heavy || exit 70; _se_flagged_changed_files "$@"; }
_se_flagged_changed_lines() { _se_load_heavy || exit 70; _se_flagged_changed_lines "$@"; }
_se_tree_fingerprint() { _se_load_heavy || exit 70; _se_tree_fingerprint "$@"; }
_se_ui_presentation_fingerprint() { _se_load_heavy || exit 70; _se_ui_presentation_fingerprint "$@"; }
_se_lv_range_files() { _se_load_heavy || exit 70; _se_lv_range_files "$@"; }
_se_nul_lines() { _se_load_heavy || exit 70; _se_nul_lines "$@"; }
_se_stat_lines() { _se_load_heavy || exit 70; _se_stat_lines "$@"; }
_se_find_eslint_config() { _se_load_heavy || exit 70; _se_find_eslint_config "$@"; }
_se_node_bin() { _se_load_heavy || exit 70; _se_node_bin "$@"; }
_se_stop_receipt_file() { _se_load_heavy || exit 70; _se_stop_receipt_file "$@"; }
_se_stop_receipt_match() { _se_load_heavy || exit 70; _se_stop_receipt_match "$@"; }
_se_stop_receipt_write() { _se_load_heavy || exit 70; _se_stop_receipt_write "$@"; }
_se_kill_tree() { _se_load_heavy || exit 70; _se_kill_tree "$@"; }
_se_kill_identities() { _se_load_heavy || exit 70; _se_kill_identities "$@"; }
_se_kill_survivors() { _se_load_heavy || exit 70; _se_kill_survivors "$@"; }
_se_kill_wait() { _se_load_heavy || exit 70; _se_kill_wait "$@"; }
_se_stop_fast_config() { _se_load_heavy || exit 70; _se_stop_fast_config "$@"; }
_se_ignored_digest() { _se_load_heavy || exit 70; _se_ignored_digest "$@"; }
_se_tool_closure() { _se_load_heavy || exit 70; _se_tool_closure "$@"; }
_se_env_moves_code() { _se_load_heavy || exit 70; _se_env_moves_code "$@"; }
_se_prepare_toolchain_shims() { _se_load_heavy || exit 70; _se_prepare_toolchain_shims "$@"; }
_se_find_js_linter() { _se_load_heavy || exit 70; _se_find_js_linter "$@"; }
_se_last_verified_file() { _se_load_heavy || exit 70; _se_last_verified_file "$@"; }
_se_last_verified_match() { _se_load_heavy || exit 70; _se_last_verified_match "$@"; }
_se_last_verified_read() { _se_load_heavy || exit 70; _se_last_verified_read "$@"; }
_se_reconcile_lv_head_obligation() { _se_load_heavy || exit 70; _se_reconcile_lv_head_obligation "$@"; }
_se_last_verified_write() { _se_load_heavy || exit 70; _se_last_verified_write "$@"; }
_se_last_verified_put() { _se_load_heavy || exit 70; _se_last_verified_put "$@"; }
_se_deferred_head_file() { _se_load_heavy || exit 70; _se_deferred_head_file "$@"; }
_se_deferred_head_put() { _se_load_heavy || exit 70; _se_deferred_head_put "$@"; }
_se_escaped_head_file() { _se_load_heavy || exit 70; _se_escaped_head_file "$@"; }
_se_escaped_head_put() { _se_load_heavy || exit 70; _se_escaped_head_put "$@"; }
_se_deferred_head_clear() { _se_load_heavy || exit 70; _se_deferred_head_clear "$@"; }
_se_last_verified_write_deferred() { _se_load_heavy || exit 70; _se_last_verified_write_deferred "$@"; }
_se_last_verified_write_escaped() { _se_load_heavy || exit 70; _se_last_verified_write_escaped "$@"; }
_se_advised_file() { _se_load_heavy || exit 70; _se_advised_file "$@"; }
_se_advised_digest() { _se_load_heavy || exit 70; _se_advised_digest "$@"; }
_se_advised_match() { _se_load_heavy || exit 70; _se_advised_match "$@"; }
_se_advised_write() { _se_load_heavy || exit 70; _se_advised_write "$@"; }
_se_advised_clear() { _se_load_heavy || exit 70; _se_advised_clear "$@"; }

_se_review_merge_base() {
  local root="${1:-$PWD}" deps_dir candidate resolver="" sha=""
  deps_dir="$(unset CDPATH; cd -- "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd -P)" || deps_dir=""
  for candidate in \
    "$root/.claude/skills/process-gate/scripts/lib/diff-base.sh" \
    "$root/.agents/skills/process-gate/scripts/lib/diff-base.sh" \
    "${TRELLIS_ROOT:+$TRELLIS_ROOT/core-rules/skills/process-gate/scripts/lib/diff-base.sh}" \
    "${deps_dir:+$deps_dir/../../skills/process-gate/scripts/lib/diff-base.sh}" \
    "${deps_dir:+$deps_dir/../../../skills/process-gate/scripts/lib/diff-base.sh}"; do
    [ -n "$candidate" ] && [ -f "$candidate" ] && { resolver="$candidate"; break; }
  done
  if [ -n "$resolver" ]; then
    sha=$(
      cd "$root" 2>/dev/null || exit 1
      # shellcheck source=/dev/null
      . "$resolver" && db_resolve --mode push >/dev/null 2>&1 && printf '%s' "$DB_BASE_SHA"
    ) || sha=""
  fi
  [ -n "$sha" ] || sha=$(git -C "$root" rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null || true)
  printf '%s' "$sha"
}
