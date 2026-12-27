#!/usr/bin/env bash
# health-checks.sh — shared deterministic check library for trellis doctor.
#
# Single source of truth for "what healthy looks like." Sourced by
# scripts/doctor.sh (P1) and optional operator audits (P3). Defines
# small, composable check functions. Each takes EXPLICIT path arguments —
# NO global cwd assumptions, NO reliance on the caller's working directory —
# emits a human-readable message on stdout, and returns a status code:
#
#   0  HC_OK    — healthy
#   1  HC_ERROR — inheritance broken (project gets no parent rules) / canonical
#                 off-main or dirty. Caller must exit non-zero on any of these.
#   2  HC_WARN  — degraded (missing skill, hook drift, missing @-import
#                 fallback, missing harness parity). Still exit 0.
#   3  HC_INFO  — informational (version-pin lag; rules current via symlink).
#
# Callers MUST capture the status without tripping `set -e`, e.g.
#   if msg=$(hc_canonical_on_main "$root"); then rc=0; else rc=$?; fi
#
# Tier-0 functions take the CANONICAL clone path as their first argument and
# probe it with `git -C "<canonical>" ...` — never the caller's cwd, because
# doctor runs from worktrees (the naive-cwd trap, ADR Tier-0).
#
# bash 3.2 compatible: no associative arrays, no `mapfile`, no `declare -A`.

# File-backed JSON transport is also available to standalone health readers.
if ! command -v trellis_jq >/dev/null 2>&1; then
  _HC_LIB_DIR="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
  # shellcheck source=trellis-home.sh
  . "$_HC_LIB_DIR/trellis-home.sh"
  unset _HC_LIB_DIR
fi

if ! command -v semver_compare >/dev/null 2>&1; then
  _HC_LIB_DIR="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
  # shellcheck source=semver.sh
  . "$_HC_LIB_DIR/semver.sh"
  unset _HC_LIB_DIR
fi

# The harness version probes resolve and execute binaries only through the
# trusted-directory contract in attachment.sh. Portable doctor sources it
# first; legacy doctor and standalone audits source this file alone, so
# load it the same way when it is not already present.
if ! declare -F _attachment_sanitized_path >/dev/null 2>&1; then
  _HC_LIB_DIR="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
  # shellcheck source=attachment.sh
  . "$_HC_LIB_DIR/attachment.sh"
  unset _HC_LIB_DIR
fi

# Capture this library directory once at source time so helpers located beside
# health-checks.sh (such as suite_workspace.py) remain reachable regardless of
# caller cwd or symlinked entrypoints.
_HC_SCRIPT_LIB_DIR="$(CDPATH='' cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"

# Status-code constants (exported so doctor.sh can reference by name).
HC_OK=0
HC_ERROR=1
HC_WARN=2
HC_INFO=3
export HC_OK HC_ERROR HC_WARN HC_INFO

# Print status<TAB>message rows for the host container runtime. An explicit
# app path keeps the predicate hermetic in tests; doctor passes the real path.
# This is report-only: an absent CLI is not a container-runtime failure.
hc_container_runtime_rows() {
  local app="${1:-/Applications/Docker.app}" os docker_cli="" resolved="" context=""
  os="$(uname -s)" || os=""
  if [ "$os" != Darwin ]; then
    printf '%s\t%s\n' "$HC_INFO" 'container-runtime n/a (not macOS)'
    return 0
  fi

  docker_cli="$(command -v docker 2>/dev/null)" || docker_cli=""
  if [ -n "$docker_cli" ]; then
    resolved="$(realpath "$docker_cli" 2>/dev/null)" || resolved=""
  fi
  case "$resolved" in
    "$app"/*) printf '%s\t%s\n' "$HC_WARN" 'docker-cli-from-desktop' ;;
  esac
  if [ -e "$app" ] && { [ -z "$resolved" ] || [ "${resolved#"$app"/}" = "$resolved" ]; }; then
    printf '%s\t%s\n' "$HC_INFO" 'docker-desktop-dormant'
  fi
  # The active context is resolved once for both WARN rows below: the colima
  # drift row needs it only when colima exists, while the hooks-visibility row
  # needs it on any machine with a docker CLI and no exported host.
  if [ -n "$docker_cli" ] && [ "${DOCKER_HOST+x}" != x ]; then
    context="$(docker context show 2>/dev/null)" || context=""
  fi
  if ! command -v colima >/dev/null 2>&1; then
    printf '%s\t%s\n' "$HC_INFO" 'colima-not-installed'
  elif [ -n "$docker_cli" ] && [ "${DOCKER_HOST+x}" != x ] && [ "$context" != colima ]; then
    printf '%s\t%s\n' "$HC_WARN" 'docker-context-not-colima'
  fi
  # Keep the legacy-hook reminder alongside the colima-fleet drift row above:
  # current pre-push dispatchers snapshot the endpoint before HOME isolation, but hooks
  # rendered before 1.5.3 need re-adoption or an exported DOCKER_HOST.
  if [ -n "$docker_cli" ] && [ "${DOCKER_HOST+x}" != x ] && [ "$context" != default ]; then
    printf '%s\t%s\n' "$HC_WARN" "docker-host-unset-for-hooks: DOCKER_HOST is unset and the active docker context is '$context'; hooks rendered before 1.5.3 lose contexts under their private HOME; re-adopt with 1.5.3+ or export DOCKER_HOST (e.g. docker context inspect --format '{{.Endpoints.docker.Host}}')"
  fi
}

# Print status<TAB>message rows for the disk-janitor LaunchAgents under
# USER_HOME/Library/LaunchAgents (spec 059 R3). Every org.trellis.disk-janitor*
# .plist must equal the installer's expected ProgramArguments and schedule
# exactly, through the same dj_agent_matches the installer refuses with; any
# difference is an error — except a previous release's agent (scopes predating
# context-logs, nothing else differs), which is stale: a WARN naming the exact
# re-render command, never an ERROR on a machine that simply has not upgraded
# its agents yet. A name not ending in .plist is reported as disabled.
# Read-only; an explicit USER_HOME keeps the predicate hermetic in tests.
hc_disk_janitor_agent_rows() {
  local user_home="$1" trellis_home="$2" rows state path detail mismatched=false
  local tool_path_file line legacy_path dir entry
  local -a legacy_dirs=()
  [ -n "$user_home" ] || return 0
  # Compare against the canonical spellings the installer renders.
  user_home="$(CDPATH='' cd "$user_home" && pwd -P)" || return 0
  if [ -d "$trellis_home" ]; then
    trellis_home="$(CDPATH='' cd "$trellis_home" && pwd -P)" || return 0
  fi

  # D8: Doctor warns when TRELLIS_HOME/state/disk-janitor/tool-path names a missing directory
  # and warns when tool-path lacks gh.
  tool_path_file="$trellis_home/state/disk-janitor/tool-path"
  if [ -f "$tool_path_file" ]; then
    local has_gh=false
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        ''|'#'*) continue ;;
      esac
      if [ ! -d "$line" ]; then
        printf '%s\t%s\n' "$HC_WARN" "disk-janitor tool-path: entry names a missing directory: $line"
      else
        if [ -x "$line/gh" ] && [ ! -d "$line/gh" ]; then
          has_gh=true
        fi
      fi
    done < "$tool_path_file"
    if [ "$has_gh" = false ]; then
      printf '%s\t%s\n' "$HC_WARN" "disk-janitor tool-path: lacks gh"
    fi
  fi

  # Watchdog entry check when plist is absent but entry point file exists
  local watchdog_plist="$user_home/Library/LaunchAgents/org.trellis.pi-spill-watchdog.plist"
  local watchdog_entry="$trellis_home/state/disk-janitor/pi-spill-watchdog"
  if [ ! -f "$watchdog_plist" ] && [ -f "$watchdog_entry" ]; then
    if ! dj_agent_verify_watchdog_entry "$trellis_home"; then
      printf '%s\t%s\n' "$HC_WARN" "disk-janitor agent: $watchdog_entry is degraded (watchdog entry point bytes or mode mismatch; remedy: trellis launchd --with-pi-watchdog)"
    fi
  fi

  if [ ! -d "$user_home/Library/LaunchAgents" ]; then
    printf '%s\t%s\n' "$HC_INFO" 'disk-janitor agents: none installed'
    return 0
  fi

  # D8: Doctor warns when a legacy plist's EnvironmentVariables.PATH names a missing directory.
  for entry in "$user_home/Library/LaunchAgents"/org.trellis.disk-janitor* "$user_home/Library/LaunchAgents"/org.trellis.pi-spill-watchdog*; do
    [ -f "$entry" ] || continue
    case "$entry" in
      *.disabled-*|*.disabled) continue ;;
      *.plist) ;;
      *) continue ;;
    esac
    if dj_agent_has "$entry" EnvironmentVariables.PATH; then
      if dj_agent_value "$entry" EnvironmentVariables.PATH string; then
        legacy_path="$DJ_AGENT_VALUE"
        local old_ifs="$IFS"
        IFS=':'
        # shellcheck disable=SC2206
        legacy_dirs=($legacy_path)
        IFS="$old_ifs"
        for dir in "${legacy_dirs[@]+"${legacy_dirs[@]}"}"; do
          [ -n "$dir" ] || continue
          if [ ! -d "$dir" ]; then
            printf '%s\t%s\n' "$HC_WARN" "disk-janitor agent: $entry EnvironmentVariables.PATH names a missing directory: $dir"
          fi
        done
      fi
    fi
    if dj_agent_value "$entry" ProgramArguments array; then
      local count="$DJ_AGENT_VALUE"
      case "$count" in ''|*[!0-9]*) count=0 ;; esac
      local pi=0 p_str=" "
      while [ "$pi" -lt "$count" ]; do
        if dj_agent_value "$entry" "ProgramArguments.$pi" string; then
          p_str="$p_str$DJ_AGENT_VALUE "
        fi
        pi=$((pi + 1))
      done
      if dj_agent_has_forbidden_docker_args "$p_str"; then
        printf '%s\t%s\n' "$HC_ERROR" "disk-janitor agent: $entry contains forbidden docker volume/image/container removal arguments"
      fi
    fi
  done
  rows="$(dj_agent_scan "$user_home/Library/LaunchAgents" "$user_home" "$trellis_home")"
  if [ -z "$rows" ]; then
    printf '%s\t%s\n' "$HC_INFO" 'disk-janitor agents: none installed'
    return 0
  fi
  while IFS="$(printf '\t')" read -r state path detail; do
    case "$state" in
      match)
        printf '%s\t%s\n' "$HC_OK" "disk-janitor agent: $path matches the installer's expected arguments and schedule" ;;
      degraded)
        printf '%s\t%s\n' "$HC_WARN" "disk-janitor agent: $path is degraded ($detail)" ;;
      stale)
        printf '%s\t%s\n' "$HC_WARN" "disk-janitor agent: $path is stale ($detail)" ;;
      mismatch)
        printf '%s\t%s\n' "$HC_ERROR" "disk-janitor agent: $path does not match the installer's expected arguments and schedule ($detail); remedy: $(dj_agent_remedy "$path")"
        mismatched=true
        ;;
      unreadable)
        printf '%s\t%s\n' "$HC_ERROR" "disk-janitor agents: cannot inspect $path ($detail); restore read and search access"
        ;;
      disabled)
        printf '%s\t%s\n' "$HC_INFO" "disk-janitor agent: $path is disabled ($detail; launchd does not load it)" ;;
    esac
  done <<< "$rows"
  if "$mismatched"; then
    printf '%s\t%s\n' "$HC_INFO" "disk-janitor agents: after the remedy, $DJ_AGENT_REMEDY_NEXT"
  fi
}

hc_diagnostic_escape() (
  export LC_ALL=C && printf '%q' "${1-}"
)
# hc_doctor_summary_exit_code <error-count> <recorded-class>
# Reduce a portable doctor's summary to its public exit class. A clean summary
# always exits successfully; any error without a recorded positive class falls
# back to the canonical HC_ERROR boolean.
hc_doctor_summary_exit_code() {
  local error_count="${1:-0}" recorded_class="${2:-0}"
  case "$error_count" in
    0)
      printf '%s\n' "$HC_OK"
      ;;
    [1-9]|[1-9][0-9]*)
      case "$recorded_class" in
        [1-9]|[1-9][0-9]*) printf '%s\n' "$recorded_class" ;;
        *)                 printf '%s\n' "$HC_ERROR" ;;
      esac
      ;;
    *)
      printf '%s\n' "$HC_ERROR"
      ;;
  esac
}


# Canonical sets — the full inheritance surface a healthy project carries.
# Kept here (not in doctor.sh) so audits share the same definition of "full".
HC_CANONICAL_SKILLS="process-gate security-gate aeo-gate spec orchestrate debrief writing wiki-maintain wiki-skill-propose"
# Project-seeded commands only. `constitution`, `trellis-doctor`, and
# `disk-janitor` are control-plane diagnostics run from the canonical checkout
# and are intentionally outside this set.
HC_CANONICAL_COMMANDS="primer primer-refresh primer-check explore"
export HC_CANONICAL_SKILLS HC_CANONICAL_COMMANDS

# Spec 049 harness table. The user-skill root mapping lives in
# skill-roots.sh; source it here (when not already loaded, e.g. via
# surface-plan.sh) so standalone consumers of this library share the one
# table instead of duplicating root literals.
if ! command -v skill_roots_for_harnesses >/dev/null 2>&1; then
  _HC_LIB_DIR="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
  # shellcheck source=skill-roots.sh
  . "$_HC_LIB_DIR/skill-roots.sh"
  unset _HC_LIB_DIR
fi
# Spec 059: the disk-janitor agent expectation shared with the launchd
# installer, loaded the same way so the two can never disagree.
if ! command -v dj_agent_scan >/dev/null 2>&1; then
  _HC_LIB_DIR="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
  # shellcheck source=disk-janitor-agents.sh
  . "$_HC_LIB_DIR/disk-janitor-agents.sh"
  unset _HC_LIB_DIR
fi

# ---------------------------------------------------------------------------
# Small helpers (pure where possible).
# ---------------------------------------------------------------------------

# Resolve a symlink's literal target (one level — matches how onboard writes
# absolute-target links). Prints the target, or empty if not a symlink.
hc_link_target() {
  local link="$1"
  [ -L "$link" ] || { printf ''; return 0; }
  readlink "$link"
}

# Extract the first `## [vX.Y.Z]` version token from a CHANGELOG, skipping the
# `## Unreleased` heading. Prints the bare version (no leading v), or empty.
hc_changelog_latest_version() {
  local changelog="$1"
  [ -f "$changelog" ] || { printf ''; return 0; }
  # First heading of the form `## [vX.Y.Z]` (Keep-a-Changelog style).
  # grep -o keeps us off sed-flavor portability concerns.
  grep -oE '^## \[v[0-9]+\.[0-9]+\.[0-9]+[^]]*\]' "$changelog" 2>/dev/null \
    | head -n 1 \
    | grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+[^]]*' \
    | sed 's/^v//'
}

# Compare two SemVer strings. Prints the higher; equal precedence prints the
# first value. Invalid inputs return nonzero without output.
hc_higher_version() {
  local comparison
  comparison="$(semver_compare "$1" "$2")" || return "$?"
  if [ "$comparison" = -1 ]; then
    printf '%s\n' "$2"
  else
    printf '%s\n' "$1"
  fi
}

# ===========================================================================
# TIER 0 — global preconditions. Probe $canonical via `git -C`, never cwd.
# Each takes the canonical clone path as $1.
# ===========================================================================

# hc_canonical_on_main <canonical>
# ERROR if the canonical clone is NOT on `main`. A canonical checkout on a
# feature/detached branch silently feeds every project stale rules (incident
# #2). on-main is the load-bearing OK condition.
hc_canonical_on_main() {
  local canon="$1" branch
  if ! git -C "$canon" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "canonical clone is not a git work tree: $canon"
    return "$HC_ERROR"
  fi
  branch="$(git -C "$canon" rev-parse --abbrev-ref HEAD 2>/dev/null || echo '')"
  if [ "$branch" = "main" ]; then
    echo "canonical clone is on main"
    return "$HC_OK"
  fi
  if [ "$branch" = "HEAD" ] || [ -z "$branch" ]; then
    echo "canonical clone is in detached HEAD (expected: main) — every project inherits stale rules"
    return "$HC_ERROR"
  fi
  echo "canonical clone is on '$branch' (expected: main) — every project inherits this branch's rules"
  return "$HC_ERROR"
}

# hc_canonical_clean <canonical>
# ERROR if the canonical working tree has uncommitted changes — those leak
# into every project's inheritance with no version trail.
hc_canonical_clean() {
  local canon="$1" dirty
  if ! git -C "$canon" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "canonical clone is not a git work tree: $canon"
    return "$HC_ERROR"
  fi
  dirty="$(git -C "$canon" status --porcelain 2>/dev/null)"
  if [ -n "$dirty" ]; then
    echo "canonical clone has uncommitted changes — projects inherit unversioned rules"
    return "$HC_ERROR"
  fi
  echo "canonical clone is clean"
  return "$HC_OK"
}

# hc_canonical_sync <canonical>
# READ-ONLY divergence check against the LOCAL origin/main tracking ref
# (NO network fetch). Being ahead of origin is normal for the source-of-truth
# clone and is NEVER an error. Behind is at most INFO. No origin/main ref =>
# OK (silent skip).
hc_canonical_sync() {
  local canon="$1" ahead behind
  if ! git -C "$canon" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "canonical clone is not a git work tree: $canon"
    return "$HC_ERROR"
  fi
  if ! git -C "$canon" rev-parse --verify --quiet origin/main >/dev/null 2>&1; then
    echo "no local origin/main tracking ref — sync check skipped (no network probe)"
    return "$HC_OK"
  fi
  ahead="$(git -C "$canon" rev-list --count origin/main..HEAD 2>/dev/null || echo 0)"
  behind="$(git -C "$canon" rev-list --count HEAD..origin/main 2>/dev/null || echo 0)"
  if [ "${behind:-0}" -gt 0 ]; then
    echo "canonical is $behind commit(s) behind origin/main (ahead $ahead) — consider pulling"
    return "$HC_INFO"
  fi
  if [ "${ahead:-0}" -gt 0 ]; then
    echo "canonical is $ahead commit(s) ahead of origin/main (normal for source-of-truth)"
    return "$HC_OK"
  fi
  echo "canonical is in sync with origin/main"
  return "$HC_OK"
}

# hc_conformance_passes <canonical>
# Runs the repo's conformance-check.sh (doc path refs resolve) if present.
# Missing script => OK (skip): minimal fixtures / consumer clones may not
# carry it, and a missing optional tool must not trip Tier-0.
hc_conformance_passes() {
  local canon="$1"
  local script="$canon/scripts/conformance-check.sh"
  if [ ! -x "$script" ] && [ ! -f "$script" ]; then
    echo "conformance-check.sh not present — skipped"
    return "$HC_OK"
  fi
  # READ-ONLY CONTRACT: doctor's read-only guarantee transitively depends on
  # this external script. conformance-check.sh MUST stay side-effect-free
  # (no writes to the canonical clone or projects; mktemp-only scratch, cleaned
  # up). If a future change there mutates state, it silently breaks doctor's
  # read-only property — keep it audited.
  if bash "$script" --quiet >/dev/null 2>&1; then
    echo "conformance-check passes (doc path refs resolve)"
    return "$HC_OK"
  fi
  echo "conformance-check FAILED — spec docs reference missing files (run scripts/conformance-check.sh)"
  return "$HC_ERROR"
}

# hc_version_changelog_coherent <canonical>
# VERSION (core-rules/VERSION — the pin source upgrade.sh treats as canonical)
# should match the latest released CHANGELOG entry. Missing either input =>
# OK (skip). A mismatch is WARN (release-hygiene, not inheritance-breaking).
hc_version_changelog_coherent() {
  local canon="$1"
  local version_file="$canon/core-rules/VERSION"
  local changelog="$canon/CHANGELOG.md"
  local ver cl_ver
  if [ ! -f "$version_file" ]; then
    echo "core-rules/VERSION not present — coherence check skipped"
    return "$HC_OK"
  fi
  ver="$(tr -d '[:space:]' < "$version_file" 2>/dev/null || echo '')"
  if [ -z "$ver" ]; then
    echo "core-rules/VERSION is empty — coherence check skipped"
    return "$HC_OK"
  fi
  cl_ver="$(hc_changelog_latest_version "$changelog")"
  if [ -z "$cl_ver" ]; then
    echo "no released version heading in CHANGELOG.md — coherence check skipped"
    return "$HC_OK"
  fi
  if [ "$ver" = "$cl_ver" ]; then
    echo "VERSION ($ver) matches latest CHANGELOG entry"
    return "$HC_OK"
  fi
  echo "VERSION ($ver) does not match latest CHANGELOG entry (v$cl_ver) — release metadata drift"
  return "$HC_WARN"
}

# hc_tooling_noninteractive_path
# Tooling baseline (NOT inheritance). Git hooks run in a NON-LOGIN, non-
# interactive shell. The 2026-05-31 incident: node/pnpm were on PATH only for
# login shells, so git hooks resolved a different (brew) Node with no pnpm —
# breaking pnpm/corepack and Node-26-sensitive tests. Durable fix was a PATH
# prepend in ~/.zshenv so non-login shells inherit the nvm Node + pnpm.
# This check flags any tool that resolves INTERACTIVELY but vanishes in a
# non-login shell — the precise regression signature. No false positive for a
# tool that simply isn't installed (we only probe tools already on PATH).
# Portable: the probe only runs when the login shell is zsh; skipped otherwise.
# WARN at worst — never blocks inheritance.
hc_tooling_noninteractive_path() {
  case "${SHELL:-}" in
    *zsh) ;;
    *) echo "non-login PATH probe skipped (login shell is not zsh)"; return "$HC_OK" ;;
  esac
  command -v zsh >/dev/null 2>&1 || { echo "non-login PATH probe skipped (zsh not found)"; return "$HC_OK"; }
  local tool missing=""
  for tool in node pnpm npm yarn bun; do
    if command -v "$tool" >/dev/null 2>&1; then
      zsh -c "command -v $tool >/dev/null 2>&1" 2>/dev/null || missing="$missing $tool"
    fi
  done
  if [ -n "$missing" ]; then
    echo "tools on PATH interactively but MISSING in a non-login shell:$missing — git hooks (non-login) lose them; add a PATH prepend to ~/.zshenv (see gotchas: non-login hooks)"
    return "$HC_WARN"
  fi
  echo "node + package managers resolve in both login and non-login shells"
  return "$HC_OK"
}

# hc_resolve_python_tool <project> <tool>
# Mirrors stop-verify's pinned-project precedence without executing the selected
# tool. Direct .venv paths prevent a global shim from winning; uv
# is considered only when its lockfile is present.
hc_resolve_python_tool() {
  local proj="$1" tool="$2"

  if [ -x "$proj/.venv/bin/$tool" ]; then
    printf '%s' "$proj/.venv/bin/$tool"
  elif [ -f "$proj/uv.lock" ] && command -v uv >/dev/null 2>&1; then
    printf '%s run %s' "$(command -v uv)" "$tool"
  elif command -v "$tool" >/dev/null 2>&1; then
    command -v "$tool"
  fi
}

# hc_gate_interpreters <project>
# Read-only interpreter diagnostics for stop-verify's Node/Python gates.
# Missing tools are explicit but advisory, so unrelated inheritance checks still
# run and retain their own verdict.
hc_gate_interpreters() {
  local proj="$1" node python mypy pytest
  node="$(command -v node 2>/dev/null || true)"
  python="$(hc_resolve_python_tool "$proj" python)"
  mypy="$(hc_resolve_python_tool "$proj" mypy)"
  pytest="$(hc_resolve_python_tool "$proj" pytest)"

  [ -n "$node" ] || node="unavailable"
  [ -n "$python" ] || python="unavailable"
  [ -n "$mypy" ] || mypy="unavailable"
  [ -n "$pytest" ] || pytest="unavailable"

  echo "gate-interpreters: node=$node; python=$python; mypy=$mypy; pytest=$pytest"
  return "$HC_OK"
}

# ===========================================================================
# TIER 1 — per active project. Each takes the project dir as $1 and the
# canonical clone path as $2 so the function can compute the expected target
# without touching globals.
# ===========================================================================

# Return the expected literal link text for an absolute target under the active
# symlink style. Relative links are computed from the link's containing dir.
hc_expected_link_target() {
  local target="$1" link="$2"
  if [ "${SYMLINK_STYLE:-absolute}" = "relative" ] && command -v python3 >/dev/null 2>&1; then
    python3 -I - "$target" "$(dirname "$link")" <<'PY'
import os
import sys
print(os.path.relpath(sys.argv[1], sys.argv[2]), end="")
PY
  else
    printf '%s' "$target"
  fi
}

# hc_rules_symlink <project> <canonical>
# ERROR if .claude/rules/trellis.md is missing, not a symlink, or resolves to
# anything other than <canonical>/core-rules/CLAUDE.md (incident #1: missing
# link, or stale cross-machine target like /Users/helios/...).
hc_rules_symlink() {
  local proj="$1" canon="$2"
  local link="$proj/.claude/rules/trellis.md"
  local expected
  expected="$(hc_expected_link_target "$canon/core-rules/CLAUDE.md" "$link")"
  if [ ! -L "$link" ]; then
    if [ -e "$link" ]; then
      echo "rules: .claude/rules/trellis.md exists but is not a symlink"
      return "$HC_ERROR"
    fi
    echo "rules: .claude/rules/trellis.md missing — project runs unparented"
    return "$HC_ERROR"
  fi
  local target
  target="$(readlink "$link")"
  if [ "$target" != "$expected" ]; then
    echo "rules: trellis.md → '$target' (expected '$expected') — stale/wrong target, parent rules dropped"
    return "$HC_ERROR"
  fi
  if [ ! -e "$link" ]; then
    echo "rules: trellis.md → '$target' is a dangling symlink — parent rules dropped"
    return "$HC_ERROR"
  fi
  echo "rules: trellis.md resolves to canonical"
  return "$HC_OK"
}

# hc_import_resolves <project> <canonical>
# Inspects the project's own CLAUDE.md for an @-import of the canonical rules.
# A CLAUDE.md may carry several @-lines (e.g. @docs/strategy.md) — we look for
# one ending in core-rules/CLAUDE.md.
#   - canonical @-line present and == expected      -> OK
#   - canonical-looking @-line pointing elsewhere   -> ERROR (dead import, #1)
#   - no canonical @-line at all                     -> WARN (fallback missing)
hc_import_resolves() {
  local proj="$1" canon="$2"
  local claudemd="$proj/CLAUDE.md"
  local expected="$canon/core-rules/CLAUDE.md"
  if [ ! -f "$claudemd" ]; then
    echo "import: no project CLAUDE.md — @-import fallback absent"
    return "$HC_WARN"
  fi
  # Pull all @-import lines (lines beginning with @, optional leading space).
  local imports line path matched_canonical=""
  imports="$(grep -E '^[[:space:]]*@' "$claudemd" 2>/dev/null || true)"
  if [ -n "$imports" ]; then
    while IFS= read -r line; do
      # Strip leading whitespace and the leading @.
      path="${line#"${line%%[![:space:]]*}"}"
      path="${path#@}"
      # Trim trailing whitespace.
      path="${path%"${path##*[![:space:]]}"}"
      case "$path" in
        */core-rules/CLAUDE.md)
          matched_canonical="$path"
          break
          ;;
      esac
    done <<EOF
$imports
EOF
  fi
  if [ -z "$matched_canonical" ]; then
    echo "import: no @<canonical>/core-rules/CLAUDE.md line in CLAUDE.md — symlink-only, no fallback"
    return "$HC_WARN"
  fi
  if [ "$matched_canonical" != "$expected" ]; then
    echo "import: @-import → '$matched_canonical' (expected '$expected') — dead/cross-machine import"
    return "$HC_ERROR"
  fi
  echo "import: @-import matches canonical"
  return "$HC_OK"
}

# hc_skills_symlinks <project> <canonical>
# WARN if any of the full canonical skill set is missing or its symlink does
# not resolve. Checks every rostered skill is PRESENT (subset) — extra skills like
# process-gate-local are fine and not flagged.
hc_skills_symlinks() {
  local proj="$1" canon="$2"
  local skills_dir="$proj/.claude/skills"
  local canon_skills="$canon/core-rules/skills"
  local s missing="" broken=""
  for s in $HC_CANONICAL_SKILLS; do
    local link="$skills_dir/$s"
    if [ ! -e "$link" ] && [ ! -L "$link" ]; then
      missing="$missing $s"
      continue
    fi
    if [ -L "$link" ]; then
      local target
      target="$(readlink "$link")"
      if [ "$target" != "$(hc_expected_link_target "$canon_skills/$s" "$link")" ] || [ ! -e "$link" ]; then
        broken="$broken $s"
      fi
    fi
  done
  if [ -n "$missing" ] || [ -n "$broken" ]; then
    local detail=""
    [ -n "$missing" ] && detail="missing:${missing}"
    [ -n "$broken" ] && detail="$detail broken:${broken}"
    echo "skills: incomplete canonical set —${detail# }"
    return "$HC_WARN"
  fi
  echo "skills: full canonical set resolves"
  return "$HC_OK"
}

# hc_commands_symlinks <project> <canonical>
# WARN if any of the full canonical command set is missing or unresolved.
# Commands are seeded under .claude/commands/<name>.md.
hc_commands_symlinks() {
  local proj="$1" canon="$2"
  local cmd_dir="$proj/.claude/commands"
  local canon_cmd="$canon/core-rules/commands"
  local c missing="" broken=""
  for c in $HC_CANONICAL_COMMANDS; do
    local link="$cmd_dir/$c.md"
    if [ ! -e "$link" ] && [ ! -L "$link" ]; then
      missing="$missing $c"
      continue
    fi
    if [ -L "$link" ]; then
      local target
      target="$(readlink "$link")"
      if [ "$target" != "$(hc_expected_link_target "$canon_cmd/$c.md" "$link")" ] || [ ! -e "$link" ]; then
        broken="$broken $c"
      fi
    fi
  done
  if [ -n "$missing" ] || [ -n "$broken" ]; then
    local detail=""
    [ -n "$missing" ] && detail="missing:${missing}"
    [ -n "$broken" ] && detail="$detail broken:${broken}"
    echo "commands: incomplete canonical set —${detail# }"
    return "$HC_WARN"
  fi
  echo "commands: full canonical set resolves"
  return "$HC_OK"
}

# hc_loaded_definitions <project> <canonical>
# WARN above 40 loaded definitions (spec 087 W9/T39, OQ-5): the distinct
# skill names under .claude/skills + .agents/skills, the command names
# under .claude/commands, and the distinct hook members wired in
# .claude/settings.json + .claude/settings.local.json. Attached projects
# wire Trellis hooks in settings.local.json as native dispatcher commands
# (args ["hook","event",<harness>,<event>]), so a dispatcher entry is
# expanded through the member table in native event.rs `members()` for
# the entry's event + matcher tools; plain commands keep basename
# counting. Informational only — doctor never removes a definition; the
# skill audit proposes removals.
hc_loaded_definitions() {
  local proj="$1"
  local names="" entry base skill_count command_count hook_count total
  for entry in "$proj"/.claude/skills/* "$proj"/.agents/skills/*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    names="${names}${entry##*/}
"
  done
  skill_count=$(printf '%s' "$names" | LC_ALL=C sort -u | grep -c . || true)
  names=""
  for entry in "$proj"/.claude/commands/*.md; do
    [ -e "$entry" ] || continue
    base="${entry##*/}"
    names="${names}${base%.md}
"
  done
  command_count=$(printf '%s' "$names" | LC_ALL=C sort -u | grep -c . || true)
  names=""
  if command -v jq >/dev/null 2>&1; then
    local settings_file members_out
    for settings_file in "$proj/.claude/settings.json" "$proj/.claude/settings.local.json"; do
      [ -f "$settings_file" ] || continue
      members_out=$(jq -r '
        def members_for($ev; $tool):
          if $ev == "PreToolUse" then
            if $tool == "Bash" then ["block-destructive", "pr-gate-shiftleft"]
            elif $tool == "Skill" then ["skill-preload-guard"]
            elif ($tool == "Edit" or $tool == "MultiEdit" or $tool == "Write" or $tool == "apply_patch") then ["reread-guard"]
            else [] end
          elif $ev == "UserPromptExpansion" then ["skill-slash-guard"]
          elif $ev == "PostToolUse" then
            if $tool == "Read" then ["track-read"]
            elif ($tool == "Edit" or $tool == "MultiEdit" or $tool == "Write") then ["post-edit-verify", "slop-tripwire", "track-read"]
            elif $tool == "apply_patch" then ["post-edit-verify", "slop-tripwire", "track-read"]
            elif $tool == "Bash" then ["hookspath-guard"]
            else [] end
          elif $ev == "SessionStart" then ["session-start"]
          elif $ev == "PreCompact" then ["save-context-log"]
          elif $ev == "Stop" then ["attach-verdict", "spec-gate", "stop-verify", "ui-verify", "stamp-turn"]
          elif $ev == "WorktreeCreate" then ["trellis-worktree-create"]
          elif $ev == "WorktreeRemove" then ["trellis-worktree-remove"]
          else [] end;
        def expand($ev; $matcher):
          if $matcher == null or $matcher == "" then
            (["Bash", "Skill", "Edit", "MultiEdit", "Write", "Read", "apply_patch"]
             | map(members_for($ev; .)) | add // []) | unique
          else
            (($matcher | split("|")) | map(members_for($ev; .)) | add // []) | unique
          end;
        (.hooks // {}) | to_entries[] | .key as $ev | .value[] | .matcher as $m | .hooks[]
        | if ((.args // [] | index("event")) != null)
             or ((.command // "") | contains(" hook event "))
             or ((.command // "") | contains("\"$1\" event")) then
            expand($ev; $m)[]
          elif ((.command // "") | contains("hook session-start ")) then
            "session-start"
          else
            ((.command // "") | split(" ") | last | split("/") | last | rtrimstr("\"")) as $b
            | select($b != "") | $b
          end
      ' "$settings_file" 2>/dev/null || true)
      [ -n "$members_out" ] || continue
      names="${names}${members_out}
"
    done
  fi
  hook_count=$(printf '%s' "$names" | LC_ALL=C sort -u | grep -c . || true)
  case "$skill_count" in ''|*[!0-9]*) skill_count=0 ;; esac
  case "$command_count" in ''|*[!0-9]*) command_count=0 ;; esac
  case "$hook_count" in ''|*[!0-9]*) hook_count=0 ;; esac
  total=$((skill_count + command_count + hook_count))
  if [ "$total" -gt 40 ]; then
    echo "loaded definitions: $total (skills $skill_count + commands $command_count + hook members $hook_count; over the 40 ceiling)"
    return "$HC_WARN"
  fi
  echo "loaded definitions: $total (skills $skill_count + commands $command_count + hook members $hook_count)"
  return "$HC_OK"
}

# hc_harness_artifacts <project> <harness>
# Harness-conditional parity, checked per enabled harness. The caller passes
# ONE harness name and invokes once per enabled harness.
#   codex       -> AGENTS.md, .agents/rules, .agents/skills, .agents/workflows, .codex/hooks
#   claude      -> nothing extra (Claude is the baseline surface)
# WARN if any required artifact for that enabled harness is missing.
hc_harness_artifacts() {
  local proj="$1" harness="$2"
  local missing=""
  case "$harness" in
    codex)
      [ -e "$proj/AGENTS.md" ]         || missing="$missing AGENTS.md"
      [ -e "$proj/.agents/rules" ]     || missing="$missing .agents/rules"
      [ -e "$proj/.agents/skills" ]    || missing="$missing .agents/skills"
      [ -e "$proj/.agents/workflows" ] || missing="$missing .agents/workflows"
      [ -e "$proj/.codex/hooks" ]      || missing="$missing .codex/hooks"
      ;;
    claude)
      echo "harness[$harness]: baseline surface (no extra artifacts)"
      return "$HC_OK"
      ;;
    *)
      echo "harness[$harness]: unknown harness — no parity rule"
      return "$HC_OK"
      ;;
  esac
  if [ -n "$missing" ]; then
    echo "harness[$harness]: missing parity artifact(s) —${missing}"
    return "$HC_WARN"
  fi
  echo "harness[$harness]: parity artifacts present"
  return "$HC_OK"
}

# hc_codex_process_gate_local_parity <project>
# WARN if a Codex-enabled project carries a different process-gate-local config
# than Claude. These files are intentionally project-owned (not canonical
# symlinks), but Codex must inherit the same per-project commands, ADR paths,
# stack profile, and PR-size policy Claude sees.
hc_codex_process_gate_local_parity() {
  local proj="$1"
  local claude_cfg="$proj/.claude/skills/process-gate-local/local.config.sh"
  local codex_cfg="$proj/.agents/skills/process-gate-local/local.config.sh"

  if [ ! -e "$claude_cfg" ] && [ ! -e "$codex_cfg" ]; then
    echo "codex-process-gate-local: no project-local config on either harness"
    return "$HC_OK"
  fi
  if [ ! -f "$claude_cfg" ]; then
    echo "codex-process-gate-local: Codex config exists but Claude baseline is missing"
    return "$HC_WARN"
  fi
  if [ ! -f "$codex_cfg" ]; then
    echo "codex-process-gate-local: Claude config exists but Codex copy is missing"
    return "$HC_WARN"
  fi
  if cmp -s "$claude_cfg" "$codex_cfg"; then
    echo "codex-process-gate-local: matches Claude project-local config"
    return "$HC_OK"
  fi
  echo "codex-process-gate-local: differs from Claude project-local config — Codex sees different process gates"
  return "$HC_WARN"
}

# hc_hook_freshness <project> <canonical>
# WARN if any project-side Claude hook .sh copy drifts from canonical
# (parent-hook-drift class). Hooks are COPIES (not symlinks), compared by
# SHA-256 against <canonical>/core-rules/hooks/*.sh. A missing .claude/hooks
# dir is WARN (project not wired for hooks at all).
hc_hook_freshness() {
  local proj="$1" canon="$2"
  local canon_hooks="$canon/core-rules/hooks"
  local proj_hooks="$proj/.claude/hooks"
  if [ ! -d "$canon_hooks" ]; then
    echo "hooks: canonical hooks dir absent — freshness check skipped"
    return "$HC_OK"
  fi
  if [ ! -d "$proj_hooks" ]; then
    echo "hooks: .claude/hooks/ missing — hook stack not installed"
    return "$HC_WARN"
  fi
  local src fn dst src_sha dst_sha missing="" stale=""
  for src in "$canon_hooks"/*.sh; do
    [ -e "$src" ] || continue
    fn="$(basename "$src")"
    dst="$proj_hooks/$fn"
    if [ ! -f "$dst" ]; then
      missing="$missing $fn"
      continue
    fi
    src_sha="$(shasum -a 256 "$src" | awk '{print $1}')"
    dst_sha="$(shasum -a 256 "$dst" | awk '{print $1}')"
    if [ "$src_sha" != "$dst_sha" ]; then
      stale="$stale $fn"
    fi
  done
  if [ -n "$missing" ] || [ -n "$stale" ]; then
    local detail=""
    [ -n "$missing" ] && detail="missing:${missing}"
    [ -n "$stale" ] && detail="$detail stale:${stale}"
    echo "hooks: drift vs canonical —${detail# }"
    return "$HC_WARN"
  fi
  echo "hooks: all canonical hook copies in sync"
  return "$HC_OK"
}

# hc_settings_wiring <project> <canonical>
# WARN if .claude/settings.json is missing, invalid, or fails to wire every
# canonical hook. settings.json is the ONLY thing that seeds hook *wiring*; a
# MISSING canonical wiring means a hook is installed but never fires.
#
# Superset semantics (not exact match): the project must contain every canonical
# (event, matcher, command) wiring, but MAY add its own hooks and tune timeouts.
# Projects legitimately extend the baseline — e.g. a project-specific boundary
# check, or a longer stop-verify timeout for a big suite — and that is not drift.
# Only an absent canonical wiring is. Timeouts are intentionally not compared.
hc_settings_wiring() {
  local proj="$1" canon="$2"
  local settings="$proj/.claude/settings.json"
  local template="$canon/core-rules/templates/claude-settings.json"
  if [ ! -f "$settings" ]; then
    echo "settings: .claude/settings.json missing — hooks unwired"
    return "$HC_WARN"
  fi
  if [ ! -f "$template" ]; then
    echo "settings: canonical template absent — wiring check skipped"
    return "$HC_OK"
  fi
  if ! command -v jq >/dev/null 2>&1; then
    echo "settings: jq unavailable — wiring check skipped"
    return "$HC_OK"
  fi
  # Flatten each file to one "event<TAB>matcher<TAB>command" line per wired hook
  # (matcher-less events use "*"). Timeout is deliberately excluded.
  local extract='.hooks // {} | to_entries[] | .key as $e | .value[]
    | (.matcher // "*") as $m | (.hooks // [])[] | [$e, $m, .command] | @tsv'
  local proj_pairs canon_pairs missing names line
  proj_pairs="$(jq -r "$extract" "$settings" 2>/dev/null)" || proj_pairs="ERR"
  if [ "$proj_pairs" = "ERR" ]; then
    echo "settings: .claude/settings.json is not valid JSON"
    return "$HC_WARN"
  fi
  canon_pairs="$(jq -r "$extract" "$template" 2>/dev/null || true)"
  # Portable set difference (no process substitution — mirrors this library):
  # collect canonical wirings absent from the project.
  missing=""
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    printf '%s\n' "$proj_pairs" | grep -Fxq -- "$line" || missing="${missing}${line}"$'\n'
  done <<EOF
$canon_pairs
EOF
  if [ -n "$missing" ]; then
    names="$(printf '%s' "$missing" | awk -F'\t' 'NF{n=$3; sub(/.*\//,"",n); printf "%s ", n}')"
    echo "settings: missing canonical hook wiring —${names% }"
    return "$HC_WARN"
  fi
  echo "settings: canonical hook wiring present (project extensions OK)"
  return "$HC_OK"
}

# hc_worktree_links_ok <main-checkout> <worktree> <canonical>
# Return 0 when every legacy direct-link inheritance symlink present in the MAIN
# checkout also exists in WORKTREE and resolves to the same destination.
#
# Until v1.0.0-rc.25 this question was answered by shelling out to
# `seed-inheritance-symlinks.sh --legacy-mirror --verify-only`. The cutover
# removed that mode, and a diagnosis must not depend on a writer, so the
# verification half lives here now. It is READ-ONLY by construction: it creates
# nothing and repairs nothing, which is exactly the split the cutover draws.
#
# Enumeration matches the mirror it replaces: symlinks at depth <= 2 under
# .claude/.agents whose resolved destination is inside the canonical clone,
# plus the control-plane root AGENTS.md link. Comparison is by RESOLVED
# destination, so an
# absolute link and an equivalent relative one are both correct; a missing link,
# a non-symlink, and a link to somewhere else are all offences.
hc_worktree_links_ok() {
  local main="$1" wt="$2" canon="$3" dir link relpath resolved dest
  command -v python3 >/dev/null 2>&1 || return 0
  for dir in "$main/.claude" "$main/.agents"; do
    [ -d "$dir" ] || continue
    while IFS= read -r link; do
      [ -n "$link" ] || continue
      relpath="${link#"$main"/}"
      resolved="$(hc_realpath "$link")" || continue
      case "$resolved" in
        "$canon"/*) ;;
        *) continue ;;
      esac
      dest="$wt/$relpath"
      [ -L "$dest" ] || return 1
      [ "$(hc_realpath "$dest")" = "$resolved" ] || return 1
    done < <(find "$dir" -maxdepth 2 -type l 2>/dev/null)
  done
  if [ -L "$main/AGENTS.md" ]; then
    resolved="$(hc_realpath "$main/AGENTS.md")"
    case "$resolved" in
      "$canon"/*)
        [ -L "$wt/AGENTS.md" ] || return 1
        [ "$(hc_realpath "$wt/AGENTS.md")" = "$resolved" ] || return 1
        ;;
    esac
  fi
  return 0
}

hc_realpath() {
  python3 -I - "$1" <<'HCPY'
import os
import sys
print(os.path.realpath(sys.argv[1]), end="")
HCPY
}

# hc_worktree_offenders <project> <canonical>
# Helper (not an hc_ check): prints one offending linked-worktree path per line.
# Used by hc_worktree_inheritance to build the WARN message AND by doctor.sh's
# WARN-branch to fill PLAN_SEED_WORKTREES without re-running full check logic.
# Prints nothing and returns 0 when there are no offending worktrees.
# Skips worktrees that no longer exist on disk (detached-but-deleted worktrees).
hc_worktree_offenders() {
  local proj="$1" canon="$2"
  # If the project is not a git repo, there are no worktrees to check.
  local wt_list
  wt_list="$(git -C "$proj" worktree list --porcelain 2>/dev/null || true)"
  [ -z "$wt_list" ] && return 0
  # Parse all 'worktree <path>' entries; skip the first (the main checkout).
  local first_seen=0 wt_path line
  while IFS= read -r line; do
    case "$line" in
      "worktree "*)
        wt_path="${line#worktree }"
        if [ "$first_seen" -eq 0 ]; then
          first_seen=1
          continue  # skip the main checkout
        fi
        # Only probe linked worktrees that still exist on disk.
        [ -d "$wt_path" ] || continue
        # This row IS the legacy direct-link inheritance contract, so it is
        # verified directly against the main checkout's links. It deliberately
        # does NOT consult seed-inheritance-symlinks.sh: its legacy mirror mode
        # was removed at v1.0.0-rc.25 and refuses, while its portable default
        # answers a different question entirely (whether this worktree's local
        # ATTACHMENT is committed and current against its recorded release) and
        # returns 0 for any clone the local registry does not opt in — which a
        # legacy clone always is. Either verdict would be evidence about
        # something other than direct links.
        if ! hc_worktree_links_ok "$proj" "$wt_path" "$canon"; then
          printf '%s\n' "$wt_path"
        fi
        ;;
    esac
  done <<EOF
$wt_list
EOF
}

# hc_worktree_inheritance <project> <canonical>
# WARN if any linked git worktree of the project is missing Trellis inheritance
# symlinks. Compares each linked worktree (found via
# `git worktree list --porcelain`; the first entry — the main checkout — is
# always skipped) against the main checkout through hc_worktree_links_ok.
#   - Not a git repo, no linked worktrees, or no python3 -> OK (silent)
#   - Any linked worktree missing/mismatched symlinks     -> WARN
# Classification: WARN / [manual]. Since v1.0.0-rc.25 the repair is the clone's
# migration (`trellis migrate --prepare` then `trellis attach`), not a
# per-worktree re-seed: the mirror writer that used to own that is gone.
hc_worktree_inheritance() {
  local proj="$1" canon="$2"
  # Guard: project must be a git repo (doctor.bats's healthy fixture is NOT
  # git-inited — only doctor-fix.bats's version is).
  if ! git -C "$proj" rev-parse --git-dir >/dev/null 2>&1; then
    echo "worktree-inheritance: not a git repo — check skipped"
    return "$HC_OK"
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    echo "worktree-inheritance: python3 unavailable — link resolution skipped"
    return "$HC_OK"
  fi
  # A stub interpreter on PATH (for example /usr/bin/python3 without the
  # Command Line Tools) makes every hc_realpath fail. That is an unknown, not
  # a healthy worktree, so probe the interpreter before trusting silence.
  if ! python3 -I -c 'pass' >/dev/null 2>&1; then
    echo "worktree-inheritance: python3 unavailable or non-functional — link resolution skipped"
    return "$HC_OK"
  fi
  local offenders wt_count
  offenders="$(hc_worktree_offenders "$proj" "$canon")"
  if [ -z "$offenders" ]; then
    # Either no linked worktrees or all are healthy.
    echo "worktree-inheritance: all linked worktrees carry inheritance symlinks"
    return "$HC_OK"
  fi
  # Count and list offenders.
  wt_count="$(printf '%s\n' "$offenders" | grep -c .)"
  local detail=""
  while IFS= read -r wt; do
    [ -n "$wt" ] && detail="$detail $wt"
  done <<EOF
$offenders
EOF
  echo "worktree-inheritance: $wt_count linked worktree(s) missing inheritance symlinks —${detail}"
  return "$HC_WARN"
}

# hc_version_pin_lag <project> <canonical>
# INFO if the project's own pin (<project>/.trellis.config.json .trellis_version)
# trails the canonical core-rules/VERSION. Rules themselves are current via the
# symlink; only pinned features trail — hence INFO, never ERROR. A project with
# no per-project pin is OK (it inherits live, unpinned).
hc_version_pin_lag() {
  local proj="$1" canon="$2"
  local proj_cfg="$proj/.trellis.config.json"
  local version_file="$canon/core-rules/VERSION"
  local canon_ver pin higher
  if [ ! -f "$version_file" ]; then
    echo "version: canonical core-rules/VERSION absent — pin-lag check skipped"
    return "$HC_OK"
  fi
  canon_ver="$(tr -d '[:space:]' < "$version_file" 2>/dev/null || echo '')"
  [ -z "$canon_ver" ] && { echo "version: canonical VERSION empty — pin-lag check skipped"; return "$HC_OK"; }
  if [ ! -f "$proj_cfg" ]; then
    echo "version: no per-project pin (inherits live canonical $canon_ver)"
    return "$HC_OK"
  fi
  if ! command -v jq >/dev/null 2>&1; then
    echo "version: jq unavailable — pin-lag check skipped"
    return "$HC_OK"
  fi
  pin="$(jq -r '.trellis_version // empty' "$proj_cfg" 2>/dev/null || echo '')"
  if [ -z "$pin" ]; then
    echo "version: no trellis_version pin (inherits live canonical $canon_ver)"
    return "$HC_OK"
  fi
  if [ "$pin" = "$canon_ver" ]; then
    echo "version: pin ($pin) matches canonical"
    return "$HC_OK"
  fi
  higher="$(hc_higher_version "$pin" "$canon_ver")"
  if [ "$higher" = "$pin" ]; then
    # Project pin ahead of canonical — unusual but not a lag; report neutrally.
    echo "version: pin ($pin) is ahead of canonical ($canon_ver)"
    return "$HC_OK"
  fi
  echo "version: pin ($pin) lags canonical ($canon_ver) — pinned features trail"
  return "$HC_INFO"
}

# ===========================================================================
hc_turbo_fix_hint() {
  printf '%s' 'in turbo.json, add "!.next/cache/**" and "!.next/dev/**" after ".next/**" in the task'"'"'s outputs (e.g. ["...", ".next/**", "!.next/cache/**", "!.next/dev/**"]) — keeps Next'"'"'s incremental + dev caches out of the Turbo cache'
}

# hc_turbo_outputs <project>
# RECURRENCE GUARD for the fleet-wide build-cache blowup (disk-janitor feature,
# finding #2). WARN if the project's turbo.json has any task whose `outputs[]`
# carries a `.next/**`-class glob WITHOUT a matching `!.next/cache/**` negation —
# the exact misconfiguration that let Next's cache get tarred into every Turbo
# cache entry. Inspects both turbo v2 (`.tasks`) and v1 (`.pipeline`) shapes.
#   - no turbo.json / already-scoped / no .next glob -> OK
#   - jq unavailable / unreadable or invalid turbo.json -> WARN: could not check
#   - any task with an unscoped .next/** outputs glob -> WARN + fix
# REPORT-ONLY: turbo.json is a user-owned project file — doctor NEVER auto-edits
# it (same policy as the CLAUDE.md @-import). doctor.sh must NOT add a --fix
# action for this check; it only prints the one-line fix as a suggested action.
#
# Self-contained: the jq predicate below is DUPLICATED from
# disk-janitor-lib.sh's dj_turbo_outputs_unscoped (deliberate — health-checks.sh
# must not take a runtime source dependency on disk-janitor-lib.sh). The
# fix-hint string is shared via hc_turbo_fix_hint above.
hc_turbo_outputs() {
  local proj="$1"
  local turbo="$proj/turbo.json"
  if [ ! -f "$turbo" ]; then
    echo "turbo-outputs: no turbo.json — recurrence check skipped"
    return "$HC_OK"
  fi
  if ! command -v jq >/dev/null 2>&1; then
    printf 'turbo-outputs: could not check %s: jq unavailable\n' "$turbo"
    return "$HC_WARN"
  fi
  # A task is "unscoped" iff its outputs contain a positive `.next/**`-class glob
  # (a string with `.next/` AND `**`, not starting with `!`) but NO `!.next/cache`
  # negation. Probe v2 `.tasks` and v1 `.pipeline`; emit "unscoped" if any match.
  local verdict
  if verdict="$(jq -r '
    ((.tasks // {}) + (.pipeline // {}))
    | to_entries
    | map(
        (.value.outputs // []) as $o
        | (($o | map(select(type == "string"
              and (startswith("!") | not)
              and (contains(".next/"))
              and (contains("**"))
            )) | length) > 0) as $has_next
        | (($o | map(select(type == "string"
              and startswith("!")
              and (contains(".next/cache"))
            )) | length) > 0) as $has_neg
        | ($has_next and ($has_neg | not))
      )
    | if any(.) then "unscoped" else "scoped" end
  ' "$turbo" 2>&1)"; then
    :
  else
    printf 'turbo-outputs: could not check %s: %s\n' "$turbo" "${verdict//$'\n'/; }"
    return "$HC_WARN"
  fi
  if [ "$verdict" = "unscoped" ]; then
    echo "turbo-outputs: turbo.json has an unscoped .next/** outputs glob (Next caches get tarred into the Turbo cache) — fix: $(hc_turbo_fix_hint)"
    return "$HC_WARN"
  fi
  if [ "$verdict" != "scoped" ]; then
    printf 'turbo-outputs: could not check %s: unexpected jq result\n' "$turbo"
    return "$HC_WARN"
  fi
  echo "turbo-outputs: turbo.json outputs are scoped (no unscoped .next/** glob)"
  return "$HC_OK"
}

# ===========================================================================
# PROCESS-ENFORCEMENT PLACEHOLDERS (design 2026-06-02 §3 Phase 0).
# Registered (defined in the standard hc_* form) so doctor wiring can land
# incrementally without a later >7-file phase. Each is a no-op that returns
# HC_OK (pass/skip cleanly) until the owning phase fills it in. They are NOT
# yet wired into scripts/doctor.sh — Phase 8a wires them into the run order —
# so they do not change doctor's verdict while stubbed. Intended signatures are
# documented in each header so the filling phase knows the expected arguments.
# Bodies take no arguments to stay shellcheck-clean (no unused-var SC2034).
# ===========================================================================

# hc_reviewer_resolvable <project> <canonical>
# STATIC (DL-P8a-01/02): NEVER invokes the reviewer — doctor runs this across
# every registered project as a read-only sweep. When the active runtime (or
# canonical tree) ships lib/code-reviewer.sh, verify every deployed hook
# surface (.claude/hooks/lib, .codex/hooks/lib) also has code-reviewer.sh.
hc_reviewer_resolvable() {
  local proj="$1" root="$2" dir wired=false missing=""
  [ -e "$proj/.trellis/runtime" ] && root="$proj/.trellis/runtime"
  if [ ! -f "$root/core-rules/hooks/lib/code-reviewer.sh" ]; then
    echo "reviewer-resolvable: no reviewer ladder in active runtime (OK)"
    return "$HC_OK"
  fi
  for dir in .claude/hooks .codex/hooks; do
    [ -d "$proj/$dir/lib" ] || continue
    wired=true
    [ -f "$proj/$dir/lib/code-reviewer.sh" ] || missing="${missing:+$missing; }$dir/lib/code-reviewer.sh MISSING"
  done
  if [ "$wired" = false ]; then
    echo "reviewer-resolvable: no hook surface deployed — runtime code-reviewer.sh available (OK)"
    return "$HC_OK"
  fi
  if [ -n "$missing" ]; then
    echo "reviewer-resolvable: reviewer library missing ($missing)"
    return "$HC_WARN"
  fi
  echo "reviewer-resolvable: deployed hook surfaces have code-reviewer.sh"
  return "$HC_OK"
}

# hc_ui_screenshot_path <project> <canonical>
# STATIC (DL-P8a-01/03): NEVER runs a screenshot tool. UI project = the project
# tracks at least one file whose final path segment ends in a UI extension
# (.tsx/.jsx/.vue/.svelte/.html/.css — matching ui-verify-core's UI_REGEX),
# enumerated via `git ls-files` (doctor runs outside a turn, so it keys off
# TRACKED files, never "changed files"). "No resolvable screenshot path" =
# UI_SHOT_CMD is empty AND playwright is not on PATH. UI project AND no
# resolvable tool -> WARN with a remediation hint. Otherwise OK. The <canonical>
# arg ($2) is part of the standard signature but unused here.
hc_ui_screenshot_path() {
  local proj="$1"
  local ui_count
  # pipefail-safe: `grep -c` reads all input (no SIGPIPE on grep short-circuit)
  # and `|| true` swallows grep's exit-1-on-no-match. Each ls-files line is one
  # path, so the `$`-anchored extension test matches the final path segment.
  ui_count="$(git -C "$proj" ls-files 2>/dev/null \
    | grep -ciE '\.(tsx|jsx|vue|svelte|html|css)$' || true)"
  if [ "${ui_count:-0}" -le 0 ]; then
    echo "ui-screenshot-path: no tracked UI source files — not a UI project (OK)"
    return "$HC_OK"
  fi
  if [ -n "${UI_SHOT_CMD:-}" ] || command -v playwright >/dev/null 2>&1; then
    echo "ui-screenshot-path: UI project with a resolvable screenshot tool"
    return "$HC_OK"
  fi
  echo "ui-screenshot-path: UI project but no screenshot tool resolves — configure UI_SHOT_CMD or install playwright (ui-verify can't capture)"
  return "$HC_WARN"
}

# hc_prepush_wired_runall <project> <canonical>
# STATIC (DL-P8a-01/04): NEVER executes the hook — running pre-push runs the
# WHOLE merge gate incl. tests. Resolves the ACTIVE pre-push the way git itself
# does, honoring core.hooksPath (mirrors resolve_prepush_target() in
# lib/prepush-target.sh) so native-git-hooks projects (core.hooksPath=.githooks,
# e.g. Unity and polyglot-monorepo projects) are inspected at .githooks/pre-push instead of
# being falsely WARNed:
#   hp = git config --local core.hooksPath
#   hp empty   -> .git/hooks/pre-push, BUT husky-classic also keeps the real gate
#                 body at .husky/pre-push, so a .husky/pre-push is honored too.
#   hp=.husky/_ (husky v9) -> the real gate body is .husky/pre-push.
#   hp other   -> (hp absolute ? hp : <worktree>/hp)/pre-push.
# Whichever ACTIVE hook exists is grep'd for the literal substring `run-all.sh`
# (accepting either a .claude/ or .agents/ path): found -> OK; present but not
# wired -> WARN (bypassed); none exists -> WARN (unwired). A stale .git/hooks or
# inactive .husky hook is NOT consulted unless it is the one git would run, so
# the check cannot report a false positive. The <canonical> arg ($2) is part of
# the standard signature but unused.
hc_prepush_wired_runall() {
  local proj="$1"
  local husky="$proj/.husky/pre-push"
  # Plain `git config` honors git's effective precedence (a local value already
  # wins over a global one), so this matches the hook git actually runs and the
  # canonical resolver in lib/prepush-target.sh; `|| true` keeps set -e/-u quiet
  # when $proj is not a git repo.
  local hp
  hp="$(git -C "$proj" config core.hooksPath 2>/dev/null || true)"

  local hook=""
  if [ -z "$hp" ]; then
    # No hooksPath: git runs .git/hooks/pre-push. Husky-classic keeps the real
    # gate body at .husky/pre-push, so honor that first when it exists.
    if [ -f "$husky" ]; then
      hook="$husky"
    elif [ -f "$proj/.git/hooks/pre-push" ]; then
      hook="$proj/.git/hooks/pre-push"
    fi
  elif [ "$hp" = ".husky/_" ] || [ "${hp%/.husky/_}" != "$hp" ]; then
    # husky v9 wrapper dir (relative OR absolute — `husky init` writes the
    # absolute form): the real gate body lives at .husky/pre-push.
    [ -f "$husky" ] && hook="$husky"
  else
    # Native hooks dir. A relative hooksPath is resolved against the worktree
    # root (git's own interpretation; falls back to $proj if rev-parse fails).
    local abs_hooks toplevel
    case "$hp" in
      /*) abs_hooks="$hp" ;;
      *)
        toplevel="$(git -C "$proj" rev-parse --show-toplevel 2>/dev/null || true)"
        abs_hooks="${toplevel:-$proj}/$hp"
        ;;
    esac
    [ -f "$abs_hooks/pre-push" ] && hook="$abs_hooks/pre-push"
  fi

  if [ -z "$hook" ]; then
    echo "prepush-wired-runall: no pre-push hook — merge gate not wired (install process-gate's pre-push)"
    return "$HC_WARN"
  fi
  # -F: literal substring (the `.` in run-all.sh must not act as a wildcard).
  if grep -qF 'run-all.sh' "$hook" 2>/dev/null; then
    echo "prepush-wired-runall: pre-push references process-gate run-all.sh"
    return "$HC_OK"
  fi
  echo "prepush-wired-runall: pre-push present but not wired to run-all.sh — merge gate bypassed (re-seed the canonical pre-push)"
  return "$HC_WARN"
}

# hc_claudemd_budget <canonical> (aliased as hc_agentsmd_budget)
# Enforces <=200 lines (attention cliff) and a hard 6,500-byte ceiling on
# canonical core-rules/AGENTS.md (or legacy core-rules/CLAUDE.md). The byte
# target the root declares for itself ("≤N bytes") may lower the ceiling, never
# raise it.
hc_claudemd_budget() {
  local canon="$1"
  local claudemd="$canon/core-rules/CLAUDE.md"
  local rel="core-rules/CLAUDE.md"
  if [ -f "$canon/core-rules/AGENTS.md" ] && [ ! -L "$canon/core-rules/AGENTS.md" ]; then
    claudemd="$canon/core-rules/AGENTS.md"
    rel="core-rules/AGENTS.md"
  fi
  local budget=200
  local byte_budget=6500
  if [ ! -f "$claudemd" ]; then
    echo "claudemd-budget: $rel absent — line-budget check skipped"
    return "$HC_OK"
  fi
  local lines bytes declared
  declared="$(grep -oE '≤[0-9][0-9,]* bytes' "$claudemd" 2>/dev/null | head -1 | tr -cd '0-9')"
  if [ -n "$declared" ] && [ "$declared" -lt "$byte_budget" ]; then byte_budget="$declared"; fi
  lines="$(awk 'END{print NR}' "$claudemd" 2>/dev/null || echo 0)"
  bytes="$(wc -c < "$claudemd" 2>/dev/null | tr -d '[:space:]' || echo 0)"
  [ -n "$lines" ] || lines=0
  [ -n "$bytes" ] || bytes=0
  if [ "$lines" -gt "$budget" ]; then
    echo "claudemd-budget: $rel is $lines lines (budget: $budget) — past the attention cliff where instructions get partially ignored; trim or split reference into sibling docs"
    return "$HC_WARN"
  fi
  if [ "$bytes" -gt "$byte_budget" ]; then
    echo "claudemd-budget: $rel is $bytes bytes (budget: $byte_budget) — exceeds the 6,500-byte ceiling or the lower target the file declares; move detail to core-rules/references/root-detail.md"
    return "$HC_WARN"
  fi
  echo "claudemd-budget: $rel is $lines lines (budget: $budget)"
  return "$HC_OK"
}

hc_agentsmd_budget() {
  hc_claudemd_budget "$@"
}

# hc_root_governance <canonical>
# Spec 087 W12: the parent root grows only through a row in the "## Root
# ledger" table of core-rules/references/rule-governance.md. The newest row is
# the high-water mark: a root larger than it is an ERROR, a smaller root WARNs
# until a row records the new size, and a row that raises the size over the row
# before it must name its PR (#<n> or a /pull/<n> URL) or it is an ERROR.
hc_root_governance() {
  local canon="$1"
  local root="$canon/core-rules/AGENTS.md" rel="core-rules/AGENTS.md"
  local ledger="$canon/core-rules/references/rule-governance.md"
  if [ ! -f "$root" ] || [ -L "$root" ]; then
    root="$canon/core-rules/CLAUDE.md"
    rel="core-rules/CLAUDE.md"
  fi
  if [ ! -f "$root" ] || [ ! -f "$ledger" ]; then
    echo "root-governance: no parent root or no rule-governance.md ledger — skipped"
    return "$HC_OK"
  fi
  local scan last bad malformed bytes
  # Prints "malformed <date>" for a Root bytes cell that is not one number,
  # "bad <date> <bytes>" per growth row without a PR, then "last <bytes>".
  scan="$(awk -F'|' '
    /^## / { on = ($0 ~ /^## Root ledger[[:space:]]*$/); next }
    on && $2 ~ /^ *[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] *$/ {
      d = $2; gsub(/ /, "", d)
      b = $3; gsub(/^[[:space:]]+|[[:space:]]+$/, "", b); sub(/[[:space:]]*(bytes|B)$/, "", b)
      if (b !~ /^[0-9][0-9,]*$/) { print "malformed " d; next }
      gsub(/,/, "", b)
      if (n++ && b + 0 > prev + 0 && $4 !~ /#[0-9]+|\/pull\/[0-9]+/) print "bad " d " " b
      prev = b
    }
    END { if (n) print "last " prev }
  ' "$ledger" 2>/dev/null)"
  last="$(printf '%s\n' "$scan" | awk '$1 == "last" { print $2 }')"
  bad="$(printf '%s\n' "$scan" | awk '$1 == "bad" { print $2 " (" $3 " bytes)"; exit }')"
  malformed="$(printf '%s\n' "$scan" | awk '$1 == "malformed" { print $2; exit }')"
  if [ -n "$malformed" ]; then
    echo "root-governance: ledger row $malformed has a Root bytes cell that is not a single number — fix the row; the ledger is unreadable until then"
    return "$HC_ERROR"
  fi
  if [ -z "$last" ]; then
    echo "root-governance: core-rules/references/rule-governance.md has no Root ledger rows — the root's size is ungoverned"
    return "$HC_ERROR"
  fi
  if [ -n "$bad" ]; then
    echo "root-governance: ledger row $bad raises the root without naming its PR (#<n> or /pull/<n>)"
    return "$HC_ERROR"
  fi
  bytes="$(wc -c < "$root" 2>/dev/null | tr -d '[:space:]')"
  [ -n "$bytes" ] || bytes=0
  if [ "$bytes" -gt "$last" ]; then
    echo "root-governance: $rel is $bytes bytes, above the ledger's $last — it grew without a rule-governance.md ledger row naming the PR"
    return "$HC_ERROR"
  fi
  if [ "$bytes" -lt "$last" ]; then
    echo "root-governance: $rel is $bytes bytes, below the ledger's $last — add a ledger row with the new size so later growth is caught"
    return "$HC_WARN"
  fi
  echo "root-governance: $rel is $bytes bytes, matching the newest ledger row"
  return "$HC_OK"
}

# Codex config-intent observation, not a native activation or enforcement probe.
# Only recognize a single boolean hooks declaration in the exact [features] table;
# this narrow line scanner is not a TOML validator. Defaults and runtime state are
# unknown. No project arg: reads HARNESSES + per-machine config, never invokes Codex.
hc_codex_hooks_enabled() {
  if ! pg_has_harness codex 2>/dev/null; then
    echo "codex-runtime: n/a (codex not an enabled harness)"
    return "$HC_OK"
  fi
  if ! hc_harness_bin codex >/dev/null 2>&1; then
    echo "codex-runtime: cannot invoke codex CLI (not found on PATH); native activation unverified"
    return "$HC_WARN"
  fi
  local cfg="${CODEX_HOME:-$HOME/.codex}/config.toml"
  if [ ! -e "$cfg" ] && [ ! -L "$cfg" ]; then
    echo "codex-runtime: $cfg absent; configured intent unknown; native activation unverified"
    return "$HC_INFO"
  fi
  if [ ! -f "$cfg" ] || [ ! -r "$cfg" ]; then
    echo "codex-runtime: cannot read $cfg; configured intent unknown; native activation unverified"
    return "$HC_WARN"
  fi
  local intent
  if ! intent="$(awk '
      /^[[:space:]]*\[features\][[:space:]]*(#.*)?$/ { in_f=1; tables++; next }
      /^[[:space:]]*\[/ { in_f=0 }
      in_f && /^[[:space:]]*hooks[[:space:]]*=/ {
        declarations++
        if ($0 ~ /^[[:space:]]*hooks[[:space:]]*=[[:space:]]*true[[:space:]]*(#.*)?$/) value="true"
        else if ($0 ~ /^[[:space:]]*hooks[[:space:]]*=[[:space:]]*false[[:space:]]*(#.*)?$/) value="false"
        else value="unknown"
      }
      END { print (tables == 1 && declarations == 1 ? value : "unknown") }
    ' "$cfg" 2>/dev/null)"; then
    echo "codex-runtime: failed to read $cfg; configured intent unknown; native activation unverified"
    return "$HC_WARN"
  fi
  case "$intent" in
    true|false)
      echo "codex-runtime: configured intent: [features] hooks = $intent; native activation unverified"
      [ "$intent" = false ] && return "$HC_WARN"
      ;;
    *) echo "codex-runtime: configured intent unknown (unset, unrecognized or ambiguous declaration in $cfg); native activation unverified" ;;
  esac
  return "$HC_INFO"
}

# ===========================================================================
# PORTABLE LOCAL-STATE HEALTH
#
# These checks consume only validated TRELLIS_HOME state, the local registry,
# immutable installed payloads, and attachment ownership.  They never infer a
# checkout from tracked policy or accept mutable source-checkout runtime paths.
# ===========================================================================

# Registry harnesses are already validated by the caller. Structural evidence
# establishes installation only; no native runtime evidence is consumed here.
hc_harness_capability_observation() {
  local harnesses="$1" release_ok="$2" owner_state="$3" surfaces_ok="$4"
  local installation=unverified harness
  if [ "$release_ok" = true ] && [ "$owner_state" = attached ] && [ "$surfaces_ok" = true ]; then
    installation=verified
  fi
  while IFS= read -r harness; do
    printf 'harness-capability: %s installation=%s; native-loaded=unknown; native-exercised=unknown\n' "$harness" "$installation"
    case "$harness" in
      pi)
        printf '%s\n' 'harness-capability: pi hard Stop=unsupported (completion uses agent_before_settle refusal/continuation via .pi/extensions/trellis.ts); settled/post-action=advisory; portable post-compaction recovery=unsupported'
        ;;
      antigravity)
        printf '%s\n' 'harness-capability: antigravity hooks=.agents/hooks.json (SessionStart, PreInvocation, PreToolUse, PostToolUse, Stop); PreCompact=unsupported; personal ~/.gemini/antigravity/skills overrides workspace .agents/skills on name collision'
        ;;
      opencode)
        printf '%s\n' 'harness-capability: opencode mode=instructions-only (.opencode/opencode.json -> .agents/AGENTS.md); turn-time hooks=unsupported; enforcement=Git pre-push/post-checkout only'
        ;;
    esac
  done < <(printf '%s\n' "$harnesses" | jq -r '.[]')
  return "$HC_INFO"
}

# Per-harness reload/restart instructions and trust status for attached projects.
# Surfaces the same guidance release adopt prints without claiming live delivery.
hc_harness_reload_and_trust() {
  local harnesses="$1" project_root="${2:-}" codex_cfg="${3:-}"
  local harness line rc="$HC_INFO"
  while IFS= read -r harness; do
    [ -n "$harness" ] || continue
    line="$(attachment_harness_reload_and_trust_line "$harness" "$project_root" "$codex_cfg")"
    printf 'harness-reload: %s\n' "$line"
    if [ "$harness" = codex ]; then
      case "$line" in
        *project-trust=untrusted*|*hooks-feature=false*)
          rc="$HC_WARN"
          ;;
      esac
    fi
  done < <(printf '%s\n' "$harnesses" | jq -r '.[]')
  return "$rc"
}

hc_portable_sha256_file() {
  local path="$1" output
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  if declare -F _attachment_hash >/dev/null; then _attachment_hash "$path"; return "$?"; fi
  output="$(shasum -a 256 "$path" 2>/dev/null)" ||
    output="$(sha256sum "$path" 2>/dev/null)" || return 1
  printf '%s\n' "${output%% *}"
}

hc_portable_sha256_text() {
  local value="$1" output
  if declare -F _attachment_hash_text >/dev/null; then _attachment_hash_text "$value"; return "$?"; fi
  output="$(printf '%s' "$value" | shasum -a 256 2>/dev/null)" ||
    output="$(printf '%s' "$value" | sha256sum 2>/dev/null)" || return 1
  printf '%s\n' "${output%% *}"
}

hc_portable_decode_base64() {
  local value="$1"
  printf '%s' "$value" | base64 -D 2>/dev/null ||
    printf '%s' "$value" | base64 -d 2>/dev/null
}

# Execute the planner bytes selected by the installed release record without
# ever sourcing an installed pathname.  The release directory is replaceable
# by its owner, so verification followed by `. "$payload/..."` is still a code
# execution race.  This descriptor-relative reader pins release.json, reads the
# two planner sources without following links, checks their Git blob identities,
# and emits nothing until both verified sources are resident in memory.
hc_portable_emit_verified_surface_plan_bundle() {
  local home="$1" version="$2" expected_digest="$3" releases python_bin
  releases="$(TRELLIS_HOME="$home" release_store_canonical_releases_dir)" || return 1
  python_bin="$(command -v python3)" || return 1
  "$python_bin" -I - "$releases" "$version" "$expected_digest" <<'PY'
import hashlib
import json
import os
import stat
import sys

releases, version, expected_digest = sys.argv[1:4]
O_DIRECTORY = getattr(os, "O_DIRECTORY", 0)
O_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)
SOURCES = ("scripts/lib/trellis-home.sh", "scripts/lib/skill-roots.sh", "scripts/lib/surface-plan.sh")


def fail(message):
    sys.stderr.write("health-checks: %s\n" % message)
    raise SystemExit(1)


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


def safe_relative(path):
    return (
        isinstance(path, str)
        and bool(path)
        and not path.startswith("/")
        and not path.endswith("/")
        and "//" not in path
        and all(part not in ("", ".", "..") for part in path.split("/"))
    )


def lstat_at(parent_fd, name, label):
    try:
        return os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    except (AttributeError, NotImplementedError):
        fail("descriptor-relative no-follow release reads are unavailable")
    except OSError as error:
        fail("could not inspect %s without following links: %s" % (label, error))


def open_directory(parent_fd, name, label):
    before = lstat_at(parent_fd, name, label)
    if not stat.S_ISDIR(before.st_mode):
        fail("%s is not a real directory" % label)
    try:
        descriptor = os.open(
            name, os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW, dir_fd=parent_fd
        )
    except (AttributeError, NotImplementedError):
        fail("descriptor-relative no-follow release reads are unavailable")
    except OSError as error:
        fail("could not open %s without following links: %s" % (label, error))
    opened = os.fstat(descriptor)
    after = lstat_at(parent_fd, name, label)
    if (
        not stat.S_ISDIR(opened.st_mode)
        or identity(before) != identity(opened)
        or identity(after) != identity(opened)
    ):
        os.close(descriptor)
        fail("%s changed while opening" % label)
    return descriptor


def read_regular(root_fd, relative):
    if not safe_relative(relative):
        fail("release source path is unsafe")
    parts = relative.split("/")
    parent_fd = os.dup(root_fd)
    file_fd = None
    try:
        for component in parts[:-1]:
            child_fd = open_directory(parent_fd, component, "release source directory")
            os.close(parent_fd)
            parent_fd = child_fd
        name = parts[-1]
        before = lstat_at(parent_fd, name, "release source " + relative)
        if not stat.S_ISREG(before.st_mode):
            fail("release source is not a regular file: %s" % relative)
        try:
            file_fd = os.open(name, os.O_RDONLY | O_NOFOLLOW, dir_fd=parent_fd)
        except (AttributeError, NotImplementedError):
            fail("descriptor-relative no-follow release reads are unavailable")
        except OSError as error:
            fail("could not open release source without following links: %s" % error)
        opened = os.fstat(file_fd)
        if not stat.S_ISREG(opened.st_mode) or identity(before) != identity(opened):
            fail("release source changed while opening: %s" % relative)
        chunks = []
        while True:
            chunk = os.read(file_fd, 1024 * 1024)
            if not chunk:
                break
            chunks.append(chunk)
        payload = b"".join(chunks)
        after = lstat_at(parent_fd, name, "release source " + relative)
        final = os.fstat(file_fd)
        if fingerprint(before) != fingerprint(after) or fingerprint(before) != fingerprint(final):
            fail("release source changed while reading: %s" % relative)
        return payload, opened
    finally:
        if file_fd is not None:
            os.close(file_fd)
        os.close(parent_fd)


def git_blob_oid(payload):
    return hashlib.sha1(("blob %d\0" % len(payload)).encode("ascii") + payload).hexdigest()


if not O_DIRECTORY or not O_NOFOLLOW:
    fail("descriptor-relative no-follow release reads are unavailable")
if len(expected_digest) != 64 or any(ch not in "0123456789abcdef" for ch in expected_digest):
    fail("pinned release record digest is invalid")

releases_fd = None
release_fd = None
try:
    releases_fd = os.open(releases, os.O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
    if not stat.S_ISDIR(os.fstat(releases_fd).st_mode):
        fail("release store is not a directory")
    release_fd = open_directory(releases_fd, version, "installed release")
    record_bytes, _ = read_regular(release_fd, "release.json")
    if hashlib.sha256(record_bytes).hexdigest() != expected_digest:
        fail("installed release record changed after verification")
    try:
        record = json.loads(record_bytes.decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError):
        fail("installed release record is malformed")
    if record.get("version") != version or not isinstance(record.get("tree"), list):
        fail("installed release record does not describe the selected version")
    tree = {}
    for entry in record["tree"]:
        if not isinstance(entry, dict):
            fail("installed release record tree is malformed")
        path, mode, oid = entry.get("path"), entry.get("mode"), entry.get("oid")
        if (
            not safe_relative(path)
            or mode not in ("100644", "100755", "120000")
            or not isinstance(oid, str)
            or len(oid) != 40
            or any(ch not in "0123456789abcdef" for ch in oid)
            or path in tree
        ):
            fail("installed release record tree is malformed")
        tree[path] = (mode, oid)

    verified = []
    for relative in SOURCES:
        expected = tree.get(relative)
        if expected is None:
            fail("installed release is missing planner source: %s" % relative)
        payload, source_stat = read_regular(release_fd, "payload/" + relative)
        actual_mode = "100755" if source_stat.st_mode & 0o111 else "100644"
        if (actual_mode, git_blob_oid(payload)) != expected:
            fail("planner source does not match installed release record: %s" % relative)
        verified.append(payload)

    # A child process does not inherit the functions loaded by this bundle.
    output = [b"TRELLIS_LIBS_PRELOADED=1\nexport -n TRELLIS_LIBS_PRELOADED\n"]
    for payload in verified:
        output.extend((b"\n", payload, b"" if payload.endswith(b"\n") else b"\n"))
    output.append(b'\nsurface_plan_main "$@"\n')
    sys.stdout.buffer.write(b"".join(output))
except OSError as error:
    fail("could not read installed planner without following links: %s" % error)
finally:
    if release_fd is not None:
        os.close(release_fd)
    if releases_fd is not None:
        os.close(releases_fd)
PY
}

# Add only declarative metadata needed by health checks while the release is
# still pinned: expanded source-child destination roots and immutable JSON
# template leaves.  No executable bytes are consulted here.
hc_portable_surface_plan_metadata() (
  local plan="$1" payload="$2" manifest directories count index source expected
  manifest="$payload/core-rules/inheritance-manifest.json"
  _attachment_canonical_file "$manifest" || return 1
  directories="$(printf '%s\n' "$plan" | jq -cS --slurpfile manifest "$manifest" '
    .harnesses as $selected
    | [($selected[] as $harness | $manifest[0].harnesses[$harness].links[]?),
       ($manifest[0].harnesses.shared_agents.links[]?
        | (.consumers // ["codex","pi"]) as $consumers
        | select(any($selected[]; . as $h | ($consumers | index($h)) != null)))]
    | map(select(has("source_children"))
      | (.source_children | split("/") | last) as $source_kind
      | select($source_kind == "skills" or $source_kind == "commands" or $source_kind == "agents")
      | .destination_dir)
    | unique | sort
  ')" || return 1
  plan="$(printf '%s\n' "$plan" | trellis_jq -cS --argjson directories "$directories" \
    '.source_child_directories = $directories')" || return 1
  count="$(printf '%s\n' "$plan" | jq '[.artifacts[] | select(.kind == "render" and .merge == "explicit-json")] | length')" ||
    return 1
  index=0
  while [ "$index" -lt "$count" ]; do
    source="$(printf '%s\n' "$plan" | jq -r --argjson index "$index" \
      '[.artifacts[] | select(.kind == "render" and .merge == "explicit-json")][$index].source')" ||
      return 1
    _attachment_canonical_file "$payload/$source" || return 1
    expected="$(jq -cS '
      def leaves($value; $path):
        if ($value | type) == "object"
        then if ($value | length) == 0 then [{path:$path,value:$value}]
             else [$value | to_entries[] | leaves(.value; $path + [.key])] | add
             end
        else [{path:$path,value:$value}]
        end;
      if type == "object" then leaves(. ; []) | sort_by(.path)
      else error("explicit-json template must be an object")
      end
    ' "$payload/$source")" || return 1
    plan="$(printf '%s\n' "$plan" | trellis_jq -cS --argjson index "$index" --argjson expected "$expected" '
      ([.artifacts | to_entries[]
        | select(.value.kind == "render" and .value.merge == "explicit-json")][$index].key) as $artifact
      | .artifacts[$artifact].expected_owned_keys = $expected
    ')" || return 1
    index=$((index + 1))
  done
  printf '%s\n' "$plan" | jq -S .
)

# One expanded plan per process (spec 074 T5), pinned by
# hc_portable_surface_plan_pin. Its key holds this shell's $$, the home,
# version, payload, harness selection and the release.json digest the plan was
# expanded under. A reuse skips only the expansion: every call still locates
# the release afresh (ACL refusal, then a stamp sweep or the full verify),
# verifies it, and pins the digest before and after. Sourcing discards any
# inherited value and neither variable is exported.
unset _HC_SURFACE_PLAN_MEMO _HC_SURFACE_PLAN_MEMO_KEY _HC_HOOK_SCAN_MEMO_KEY _HC_HOOK_SCAN_MEMO_STATE _HC_HOOK_SCAN_MEMO_RC
_HC_SURFACE_PLAN_MEMO=""
_HC_SURFACE_PLAN_MEMO_KEY=""

# Expand a release plan using only planner code verified and read into memory.
# The record digest is pinned before execution and the entire release remains
# bound throughout, so declarative payload drift is also refused. Outside a
# guarded diagnostic scope both checks run release_store_audit; inside one they
# recheck the fingerprint of this operation's full audit. A stamp alone never
# stands in for an audit.
_hc_release_path_for_home() {
  local TRELLIS_HOME="$1"
  release_store_release_path "$2" 2>/dev/null
}

_hc_releases_dir_for_home() {
  local TRELLIS_HOME="$1"
  release_store_canonical_releases_dir 2>/dev/null
}

hc_portable_payload_surface_plan() (
  local home="${1:-}" version="${2:-}" payload="${3:-}" release_dir releases digest current plan ro_rc
  [ "$#" -ge 3 ] || return 1
  shift 3
  local -a harness_args=()
  local harness
  for harness in "$@"; do
    case "$harness" in
      antigravity|claude|codex|opencode|pi|user) ;;
      *) return 1 ;;
    esac
    harness_args+=(--harness "$harness")
  done
  version="$(release_store_normalize_version "$version")" || return 1
  if ! release_dir="$(_hc_release_path_for_home "$home" "$version")"; then
    release_dir="$(TRELLIS_HOME="$home" release_store_locate "$version" 2>/dev/null)" || return 1
  fi
  [ "$payload" = "$release_dir/payload" ] || return 1
  releases="$(TRELLIS_HOME="$home" release_store_canonical_releases_dir)" || return 1
  ro_rc=0
  _hc_doctor_release_verified_readonly "$home" "$version" || ro_rc=$?
  [ "$ro_rc" -eq 2 ] && return 1
  if [ "$ro_rc" -eq 0 ] && [ -n "${_HC_DOCTOR_VERIFIED_LAST_DIGEST:-}" ]; then
    digest="$_HC_DOCTOR_VERIFIED_LAST_DIGEST"
  else
    digest="$(TRELLIS_HOME="$home" release_store_release_json_sha256_no_follow "$releases" "$version")" ||
      return 1
  fi
  # _hc_portable_scoped_release_audit is strictly stronger than
  # release_store_locate (full audit + ACL check, never accepts a stamp alone).
  _hc_portable_scoped_release_audit "$home" "$version" >/dev/null 2>&1 || return 1
  ro_rc=0
  _hc_doctor_release_verified_readonly "$home" "$version" || ro_rc=$?
  [ "$ro_rc" -eq 2 ] && return 1
  if [ "$ro_rc" -eq 0 ] && [ -n "${_HC_DOCTOR_VERIFIED_LAST_DIGEST:-}" ]; then
    current="$_HC_DOCTOR_VERIFIED_LAST_DIGEST"
  else
    current="$(TRELLIS_HOME="$home" release_store_release_json_sha256_no_follow "$releases" "$version")" ||
      return 1
  fi
  [ "$current" = "$digest" ] || return 1
  if [ -n "$_HC_SURFACE_PLAN_MEMO_KEY" ] &&
     [ "$_HC_SURFACE_PLAN_MEMO_KEY" = "$(hc_portable_surface_plan_key "$home" "$version" "$payload" "$digest" "$@")" ]; then
    printf '%s\n' "$_HC_SURFACE_PLAN_MEMO"
    return 0
  fi
  plan="$(
    set -o pipefail
    hc_portable_emit_verified_surface_plan_bundle "$home" "$version" "$digest" |
      /usr/bin/env -i \
        HOME="${HOME:-/}" \
        TRELLIS_HOME="$home" \
        TMPDIR="${TMPDIR:-/tmp}" \
        PATH="${PATH:-/usr/bin:/bin}" \
        LC_ALL=C \
        bash -s -- --payload "$payload" ${harness_args[@]+"${harness_args[@]}"}
  )" || return 1
  plan="$(hc_portable_surface_plan_metadata "$plan" "$payload")" || return 1
  _hc_portable_scoped_release_audit "$home" "$version" >/dev/null 2>&1 || return 1
  ro_rc=0
  _hc_doctor_release_verified_readonly "$home" "$version" || ro_rc=$?
  [ "$ro_rc" -eq 2 ] && return 1
  if [ "$ro_rc" -eq 0 ] && [ -n "${_HC_DOCTOR_VERIFIED_LAST_DIGEST:-}" ]; then
    current="$_HC_DOCTOR_VERIFIED_LAST_DIGEST"
  else
    current="$(TRELLIS_HOME="$home" release_store_release_json_sha256_no_follow "$releases" "$version")" ||
      return 1
  fi
  [ "$current" = "$digest" ] || return 1
  printf '%s\n' "$plan"
)

hc_portable_surface_plan_key() {
  local home="$1" version="$2" payload="$3" digest="$4" tab=$'\t'
  shift 4
  printf '%s\n' "$$$tab$home$tab$version$tab$payload$tab$digest$tab$*"
}

# Expand the plan once in this shell, so the checks after it reuse it. The
# release.json digest must be the same before and after the expansion, or
# nothing is pinned. Pinning decides nothing: a failure leaves each check to
# expand the plan itself and report its own finding.
hc_portable_surface_plan_pin() {
  local home="$1" version="$2" payload="$3" releases before after plan key
  shift 3
  version="$(release_store_normalize_version "$version" 2>/dev/null)" || { _HC_SURFACE_PLAN_MEMO=""; _HC_SURFACE_PLAN_MEMO_KEY=""; return 1; }
  releases="$(TRELLIS_HOME="$home" release_store_canonical_releases_dir 2>/dev/null)" || { _HC_SURFACE_PLAN_MEMO=""; _HC_SURFACE_PLAN_MEMO_KEY=""; return 1; }
  if _hc_doctor_release_verified_readonly "$home" "$version" &&
     [ -n "${_HC_DOCTOR_VERIFIED_LAST_DIGEST:-}" ]; then
    before="$_HC_DOCTOR_VERIFIED_LAST_DIGEST"
  else
    before="$(TRELLIS_HOME="$home" release_store_release_json_sha256_no_follow "$releases" "$version" 2>/dev/null)" ||
      { _HC_SURFACE_PLAN_MEMO=""; _HC_SURFACE_PLAN_MEMO_KEY=""; return 1; }
  fi
  # 1.5.1: a plan already pinned under this exact key (same process, home,
  # release digest, payload and harnesses) stays; doctor pins every row, and
  # a large checkout's 224 rows share one plan. Each use still re-verifies the release.
  key="$(hc_portable_surface_plan_key "$home" "$version" "$payload" "$before" "$@")"
  [ -z "$_HC_SURFACE_PLAN_MEMO_KEY" ] || [ "$_HC_SURFACE_PLAN_MEMO_KEY" != "$key" ] || return 0
  _HC_SURFACE_PLAN_MEMO=""
  _HC_SURFACE_PLAN_MEMO_KEY=""
  plan="$(hc_portable_payload_surface_plan "$home" "$version" "$payload" "$@" 2>/dev/null)" || return 1
  if _hc_doctor_release_verified_readonly "$home" "$version" &&
     [ "${_HC_DOCTOR_VERIFIED_LAST_DIGEST:-}" = "$before" ]; then
    :
  else
    after="$(TRELLIS_HOME="$home" release_store_release_json_sha256_no_follow "$releases" "$version" 2>/dev/null)" ||
      return 1
    [ "$before" = "$after" ] || return 1
  fi
  _HC_SURFACE_PLAN_MEMO="$plan"
  _HC_SURFACE_PLAN_MEMO_KEY="$key"
}

hc_portable_normalize_harnesses() {
  local raw="${1:-}" normalized
  normalized="$(printf '%s\n' "$raw" | jq -cS '
    if type == "array" and length > 0
       and all(.[]; . == "antigravity" or . == "claude" or . == "codex" or . == "opencode" or . == "pi")
    then unique | sort
    else error("invalid harness set")
    end
  ' 2>/dev/null)" || return 1
  printf '%s\n' "$normalized"
}

# This mirrors attach_exclude_block, but derives the block from the installed
# immutable payload's surface planner rather than trusting bytes in an owner
# record. A planner older than state_excludes wrote its block without them, so
# their absence is that release's exact plan.
hc_portable_expected_exclude_block() (
  local home="$1" release="$2" payload="$3" registry_harnesses="$4" deferred="${5:-[]}"
  local normalized plan harness
  local -a harnesses=()
  normalized="$(hc_portable_normalize_harnesses "$registry_harnesses")" || return 1
  while IFS= read -r harness; do
    [ -n "$harness" ] && harnesses+=("$harness")
  done < <(printf '%s\n' "$normalized" | jq -r '.[]')
  plan="$(hc_portable_payload_surface_plan "$home" "$release" "$payload" "${harnesses[@]}")" ||
    return 1
  printf '%s\n' '# --- Trellis local attachment exclude block ---'
  printf '%s\n' "$plan" | trellis_jq -r --argjson deferred "$deferred" '
    ($deferred | map(.path)) as $skip
    | ["/.trellis/runtime"]
      + [.artifacts[].destination | . as $d | select(($skip | index($d)) == null) | "/" + .]
      + (.state_excludes // [])
    | unique | sort | .[]
  ' || return 1
  printf '%s\n' '# --- end Trellis local attachment exclude block ---'
)

# A contextual render is attachment state, not an instruction to consult the
# caller's process environment.  The owner records the attach-time context;
# validate it against the selected local machine before using the immutable
# renderer to reconstruct owned bytes.
hc_portable_owner_render_context() (
  local home="$1" owner="$2" context
  context="$(jq -c '.render_context // empty' "$owner" 2>/dev/null)" || return 1
  [ -n "$context" ] || return 1
  attachment_contextual_render_context_validate "$context" "$home" >/dev/null 2>&1 || return 1
  printf '%s\n' "$context"
)

# Exact read-only equivalent of trellis_home_validate_config's schema check.
# Calling that writer-facing helper would chmod the config, so doctor mirrors
# its validation and intentionally does not repair permissions during a read.
hc_portable_machine_config() {
  local home="$1" cfg="$1/config.json" schema home_mode config_mode
  if ! _attachment_canonical_dir "$home"; then
    echo "machine state: TRELLIS_HOME is unavailable, noncanonical, or has a symlink component: $home"
    return "$HC_ERROR"
  fi
  if ! home_mode="$(local_registry_mode "$home" 2>/dev/null)"; then
    echo "machine state: could not inspect TRELLIS_HOME permissions: $home"
    return "$HC_ERROR"
  fi
  if [ "$home_mode" != 700 ]; then
    echo "machine state: TRELLIS_HOME permissions must be 0700, found $home_mode: $home"
    return "$HC_ERROR"
  fi
  if [ -L "$cfg" ] || [ ! -f "$cfg" ]; then
    echo "machine state: missing or non-regular local config: $cfg — run trellis configure"
    return "$HC_ERROR"
  fi
  if ! config_mode="$(local_registry_mode "$cfg" 2>/dev/null)"; then
    echo "machine state: could not inspect local config permissions: $cfg"
    return "$HC_ERROR"
  fi
  if [ "$config_mode" != 600 ]; then
    echo "machine state: local config permissions must be 0600, found $config_mode: $cfg"
    return "$HC_ERROR"
  fi
  schema="$(trellis_home_schema_path)"
  if [ ! -f "$schema" ]; then
    echo "machine state: local machine schema is unavailable: $schema"
    return "$HC_ERROR"
  fi
  if ! jq -e 'type == "object"' "$cfg" >/dev/null 2>&1; then
    echo "machine state: config is not a JSON object: $cfg"
    return "$HC_ERROR"
  fi
  if ! jq -e '
    def no_machine_controls:
      type == "string" and all(explode[]; . >= 32 and (. < 127 or . > 159));
    def absolute_safe_path:
      no_machine_controls
      and startswith("/")
      and length >= 2
      and (startswith("//") | not)
      and (test("(^|/)(\\.|\\.\\.)(/|$)") | not);
    def closed_object($required; $optional):
      type == "object"
      and ((keys_unsorted - ($required + $optional)) | length == 0)
      and (($required - keys_unsorted) | length == 0);
    def fleet_name:
      no_machine_controls and test("^[a-z0-9][a-z0-9._-]{0,63}$");
    def version:
      no_machine_controls and test("^[0-9]+\\.[0-9]+\\.[0-9]+(-[0-9A-Za-z.-]+)?(\\+[0-9A-Za-z.-]+)?$");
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
    and ((has("$schema") | not) or (.["$schema"] | no_machine_controls and length > 0))
    and .schema_version == 1
    and (.source_root | absolute_safe_path)
    and (.release_remote | no_machine_controls and length > 0)
    and (.active_cli_release | version)
    and (.default_fleet | fleet_name)
    and (.fleets | type == "object" and length >= 1)
    and ([.fleets | keys[] | fleet_name] | all)
    and (.fleets[.default_fleet] != null)
    and ([.fleets[] | fleet_config] | all)
  ' "$cfg" >/dev/null 2>&1; then
    echo "machine state: invalid local config at $cfg — run trellis configure with an explicit source and fleet"
    return "$HC_ERROR"
  fi
  echo "machine state: validated local config at $cfg"
  return "$HC_OK"
}

hc_portable_source_root() {
  local home="$1" cfg source canonical
  cfg="$home/config.json"
  source="$(jq -r '.source_root // empty' "$cfg" 2>/dev/null)" || source=""
  if ! canonical="$(trellis_home_require_source_root "$source" 2>/dev/null)"; then
    echo "source checkout: configured source_root is unavailable or not a Trellis policy checkout (${source:-unset}) — run trellis configure"
    return "$HC_ERROR"
  fi
  echo "source checkout: validated management source $canonical (not used for attached runtime)"
  return "$HC_OK"
}

hc_portable_release_store() {
  local home="$1"
  if TRELLIS_HOME="$home" release_store_verify >/dev/null 2>&1; then
    echo "immutable releases: every installed payload passed integrity verification"
    return "$HC_OK"
  fi
  echo "immutable releases: installed release store is unavailable, corrupt, or unsafe — run trellis release verify"
  return "$HC_ERROR"
}

# The diagnostic scope never imports a proof from the environment. It uses the
# stamp only to capture a fine-ctime-qualified preflight fingerprint, then runs
# a fresh full audit and re-stats every captured dependency before any reuse.
# These arrays are shell memory, inherited by operation-local subshells only.
unset _HC_DIAG_AUDIT_HOME _HC_DIAG_AUDIT_VERSION _HC_DIAG_AUDIT_ACTIVE \
  _HC_DIAG_AUDIT_PATHS _HC_DIAG_AUDIT_KINDS _HC_DIAG_AUDIT_ROWS \
  _HC_DIAG_EXTRA_HOME _HC_DIAG_EXTRA_VERSION _HC_DIAG_EXTRA_ACTIVE _HC_DIAG_EXTRA_INVALID \
  _HC_DIAG_EXTRA_PATHS _HC_DIAG_EXTRA_KINDS _HC_DIAG_EXTRA_ROWS \
  _HC_DIAG_OWNER_HOME _HC_DIAG_OWNER_PATH _HC_DIAG_OWNER_TOKEN _HC_DIAG_OWNER_ACTIVE _HC_DIAG_OWNER_INVALID \
  _HC_DIAG_OWNER_FIELDS_READY _HC_DIAG_OWNER_RELEASE _HC_DIAG_OWNER_ROOT \
  _HC_DIAG_OWNER_HARNESSES _HC_DIAG_OWNER_DEFERRED _HC_DIAG_OWNER_LEAVES
_HC_DIAG_AUDIT_HOME=""
_HC_DIAG_AUDIT_VERSION=""
_HC_DIAG_AUDIT_ACTIVE=0
_HC_DIAG_AUDIT_PATHS=()
_HC_DIAG_AUDIT_KINDS=()
_HC_DIAG_AUDIT_ROWS=()
_HC_DIAG_EXTRA_HOME=""
_HC_DIAG_EXTRA_VERSION=""
_HC_DIAG_EXTRA_ACTIVE=0
_HC_DIAG_EXTRA_INVALID=0
_HC_DIAG_EXTRA_PATHS=()
_HC_DIAG_EXTRA_KINDS=()
_HC_DIAG_EXTRA_ROWS=()
_HC_DIAG_OWNER_HOME=""
_HC_DIAG_OWNER_PATH=""
_HC_DIAG_OWNER_TOKEN=""
_HC_DIAG_OWNER_ACTIVE=0
_HC_DIAG_OWNER_INVALID=0
_HC_DIAG_OWNER_FIELDS_READY=0
_HC_DIAG_OWNER_RELEASE=""
_HC_DIAG_OWNER_ROOT=""
_HC_DIAG_OWNER_HARNESSES=""
_HC_DIAG_OWNER_DEFERRED=""
_HC_DIAG_OWNER_LEAVES=""
export -n _HC_DIAG_AUDIT_HOME _HC_DIAG_AUDIT_VERSION _HC_DIAG_AUDIT_ACTIVE \
  _HC_DIAG_AUDIT_PATHS _HC_DIAG_AUDIT_KINDS _HC_DIAG_AUDIT_ROWS \
  _HC_DIAG_EXTRA_HOME _HC_DIAG_EXTRA_VERSION _HC_DIAG_EXTRA_ACTIVE _HC_DIAG_EXTRA_INVALID \
  _HC_DIAG_EXTRA_PATHS _HC_DIAG_EXTRA_KINDS _HC_DIAG_EXTRA_ROWS \
  _HC_DIAG_OWNER_HOME _HC_DIAG_OWNER_PATH _HC_DIAG_OWNER_TOKEN _HC_DIAG_OWNER_ACTIVE _HC_DIAG_OWNER_INVALID \
  _HC_DIAG_OWNER_FIELDS_READY _HC_DIAG_OWNER_RELEASE _HC_DIAG_OWNER_ROOT \
  _HC_DIAG_OWNER_HARNESSES _HC_DIAG_OWNER_DEFERRED _HC_DIAG_OWNER_LEAVES

_hc_portable_clear_audit_scope() {
  _HC_DIAG_AUDIT_HOME=""
  _HC_DIAG_AUDIT_VERSION=""
  _HC_DIAG_AUDIT_ACTIVE=0
  _HC_DIAG_AUDIT_PATHS=()
  _HC_DIAG_AUDIT_KINDS=()
  _HC_DIAG_AUDIT_ROWS=()
  _HC_DIAG_EXTRA_HOME=""
  _HC_DIAG_EXTRA_VERSION=""
  _HC_DIAG_EXTRA_ACTIVE=0
  _HC_DIAG_EXTRA_INVALID=0
  _HC_DIAG_EXTRA_PATHS=()
  _HC_DIAG_EXTRA_KINDS=()
  _HC_DIAG_EXTRA_ROWS=()
  _HC_DIAG_OWNER_HOME=""
  _HC_DIAG_OWNER_PATH=""
  _HC_DIAG_OWNER_TOKEN=""
  _HC_DIAG_OWNER_ACTIVE=0
  _HC_DIAG_OWNER_INVALID=0
  _HC_DIAG_OWNER_FIELDS_READY=0
  _HC_DIAG_OWNER_RELEASE=""
  _HC_DIAG_OWNER_ROOT=""
  _HC_DIAG_OWNER_HARNESSES=""
  _HC_DIAG_OWNER_DEFERRED=""
  _HC_DIAG_OWNER_LEAVES=""
  export -n _HC_DIAG_AUDIT_HOME _HC_DIAG_AUDIT_VERSION _HC_DIAG_AUDIT_ACTIVE \
    _HC_DIAG_AUDIT_PATHS _HC_DIAG_AUDIT_KINDS _HC_DIAG_AUDIT_ROWS \
    _HC_DIAG_EXTRA_HOME _HC_DIAG_EXTRA_VERSION _HC_DIAG_EXTRA_ACTIVE _HC_DIAG_EXTRA_INVALID \
    _HC_DIAG_EXTRA_PATHS _HC_DIAG_EXTRA_KINDS _HC_DIAG_EXTRA_ROWS \
    _HC_DIAG_OWNER_HOME _HC_DIAG_OWNER_PATH _HC_DIAG_OWNER_TOKEN _HC_DIAG_OWNER_ACTIVE _HC_DIAG_OWNER_INVALID \
    _HC_DIAG_OWNER_FIELDS_READY _HC_DIAG_OWNER_RELEASE _HC_DIAG_OWNER_ROOT \
    _HC_DIAG_OWNER_HARNESSES _HC_DIAG_OWNER_DEFERRED _HC_DIAG_OWNER_LEAVES
}

_hc_portable_audit_scope_matches() {
  local -a _TRELLIS_RELEASE_STAMP_PATHS _TRELLIS_RELEASE_STAMP_KINDS _TRELLIS_RELEASE_STAMP_ROWS
  [ "${#_HC_DIAG_AUDIT_PATHS[@]}" -gt 0 ] || return 1
  _TRELLIS_RELEASE_STAMP_PATHS=("${_HC_DIAG_AUDIT_PATHS[@]}")
  _TRELLIS_RELEASE_STAMP_KINDS=("${_HC_DIAG_AUDIT_KINDS[@]}")
  _TRELLIS_RELEASE_STAMP_ROWS=("${_HC_DIAG_AUDIT_ROWS[@]}")
  _release_stamp_matches
}

_hc_portable_extra_scope_matches() {
  local -a _TRELLIS_RELEASE_STAMP_PATHS _TRELLIS_RELEASE_STAMP_KINDS _TRELLIS_RELEASE_STAMP_ROWS
  [ "${#_HC_DIAG_EXTRA_PATHS[@]}" -gt 0 ] || return 1
  _TRELLIS_RELEASE_STAMP_PATHS=("${_HC_DIAG_EXTRA_PATHS[@]}")
  _TRELLIS_RELEASE_STAMP_KINDS=("${_HC_DIAG_EXTRA_KINDS[@]}")
  _TRELLIS_RELEASE_STAMP_ROWS=("${_HC_DIAG_EXTRA_ROWS[@]}")
  _release_stamp_matches
}

_hc_portable_owner_scope_matches() {
  local token
  token="$(_local_registry_file_token "${_HC_DIAG_OWNER_PATH%/*}" "$_HC_DIAG_OWNER_PATH" "$_HC_DIAG_OWNER_HOME")" || return 1
  export -n token
  [ "$token" = "$_HC_DIAG_OWNER_TOKEN" ]
}

_hc_portable_audit_scopes_match() {
  [ "$_HC_DIAG_EXTRA_INVALID" = 0 ] && [ "$_HC_DIAG_OWNER_INVALID" = 0 ] || return 1
  [ "$_HC_DIAG_AUDIT_ACTIVE" != 1 ] || _hc_portable_audit_scope_matches || return 1
  [ "$_HC_DIAG_EXTRA_ACTIVE" != 1 ] || _hc_portable_extra_scope_matches || return 1
  [ "$_HC_DIAG_OWNER_ACTIVE" != 1 ] || _hc_portable_owner_scope_matches || return 1
}

# Capture owner identity before any owner checks. A coarse/unavailable token
# leaves owner evaluation on the legacy route, without a cached snapshot.
_hc_portable_owner_scope_begin() {
  local home="$1" owner="$2" token
  [ "$_HC_DIAG_AUDIT_ACTIVE" = 1 ] || return 0
  if [ "$_HC_DIAG_OWNER_ACTIVE" = 1 ]; then
    if [ "$_HC_DIAG_OWNER_HOME" = "$home" ] && [ "$_HC_DIAG_OWNER_PATH" = "$owner" ] &&
       _hc_portable_owner_scope_matches; then return 0; fi
    _HC_DIAG_OWNER_INVALID=1
    export -n _HC_DIAG_OWNER_INVALID
    return 1
  fi
  token="$(_local_registry_file_token "${owner%/*}" "$owner" "$home")" || return 0
  export -n token
  _HC_DIAG_OWNER_HOME="$home"
  _HC_DIAG_OWNER_PATH="$owner"
  _HC_DIAG_OWNER_TOKEN="$token"
  _HC_DIAG_OWNER_ACTIVE=1
  export -n _HC_DIAG_OWNER_HOME _HC_DIAG_OWNER_PATH _HC_DIAG_OWNER_TOKEN _HC_DIAG_OWNER_ACTIVE
}

# After the canonical owner predicate, decode all owner fields needed by the
# surface predicate in one jq pass. Its result is never an ownership verdict.
# The original file remains the input to the unchanged render and owned-key
# checks, and must match this capture through the final operation postflight.
_hc_portable_owner_capture_surface_fields() {
  local owner="$1" release root harnesses deferred leaves
  [ "$_HC_DIAG_OWNER_ACTIVE" = 1 ] && [ "$_HC_DIAG_OWNER_PATH" = "$owner" ] || return 0
  if ! _hc_portable_owner_scope_matches; then
    _HC_DIAG_OWNER_INVALID=1
    export -n _HC_DIAG_OWNER_INVALID
    return 1
  fi
  if IFS= read -r -d '' release && IFS= read -r -d '' root &&
     IFS= read -r -d '' harnesses && IFS= read -r -d '' deferred &&
     IFS= read -r -d '' leaves; then
    _HC_DIAG_OWNER_RELEASE="$release"
    _HC_DIAG_OWNER_ROOT="$root"
    _HC_DIAG_OWNER_HARNESSES="$harnesses"
    _HC_DIAG_OWNER_DEFERRED="$deferred"
    _HC_DIAG_OWNER_LEAVES="$leaves"
    _HC_DIAG_OWNER_FIELDS_READY=1
    export -n _HC_DIAG_OWNER_RELEASE _HC_DIAG_OWNER_ROOT _HC_DIAG_OWNER_HARNESSES \
      _HC_DIAG_OWNER_DEFERRED _HC_DIAG_OWNER_LEAVES _HC_DIAG_OWNER_FIELDS_READY
  fi < <(jq -j '
    . as $owner | ($owner.artifacts + ($owner.pre_existing // [])) as $all
    | (any($all[]; .path | startswith(".pi/"))) as $has_pi
    | ($owner.release // ""), "\u0000", $owner.worktree_root, "\u0000",
      ((if $owner.schema_version == 2 then ($owner.harnesses | unique | sort)
        else [$all[] | if (.path | startswith(".codex/")) then "codex"
          elif (.path | startswith(".pi/")) then "pi"
          elif (.path | startswith(".claude/")) then "claude"
          elif (($has_pi | not) and (.path == "AGENTS.md" or (.path | startswith(".agents/")))) then "codex"
          else empty end] | unique | sort end) | tojson), "\u0000",
      (($owner.pre_existing // []) | tojson), "\u0000",
      ([$owner.artifacts[] | select(.kind != "parent" and .kind != "directory")
        | {kind:.kind,path:.path,target:(.target // null)}] | sort_by(.path, .kind) | tojson), "\u0000"
  ' "$owner" 2>/dev/null)
  export -n release root harnesses deferred leaves
  if ! _hc_portable_owner_scope_matches; then
    _HC_DIAG_OWNER_INVALID=1
    export -n _HC_DIAG_OWNER_INVALID
    return 1
  fi
}

# A checkout can select a different attachment release from the active CLI.
# Bind that second release independently, in this shell, before reusing it.
# A missing/coarse stamp leaves that release on the unchanged legacy path.
_hc_portable_prepare_extra_audit() {
  local home="$1" version="$2" release_dir rc=0
  if ! release_dir="$(TRELLIS_HOME="$home" release_store_release_path "$version" 2>/dev/null)" ||
     ! release_stamp_check "$home" "$release_dir" || [ -z "${_TRELLIS_RELEASE_STAMP_KEY:-}" ]; then
    TRELLIS_HOME="$home" release_store_audit "$version"
    return "$?"
  fi
  _HC_DIAG_EXTRA_PATHS=("${_TRELLIS_RELEASE_STAMP_PATHS[@]}")
  _HC_DIAG_EXTRA_KINDS=("${_TRELLIS_RELEASE_STAMP_KINDS[@]}")
  _HC_DIAG_EXTRA_ROWS=("${_TRELLIS_RELEASE_STAMP_ROWS[@]}")
  export -n _HC_DIAG_EXTRA_PATHS _HC_DIAG_EXTRA_KINDS _HC_DIAG_EXTRA_ROWS
  # This first comparison binds the stamp's lists. One that cannot be made
  # leaves the release on the legacy path, as a missing stamp does.
  if ! _hc_portable_extra_scope_matches; then
    _HC_DIAG_EXTRA_PATHS=() _HC_DIAG_EXTRA_KINDS=() _HC_DIAG_EXTRA_ROWS=()
    TRELLIS_HOME="$home" release_store_audit "$version"
    return "$?"
  fi
  _TRELLIS_RELEASE_STORE_VERIFY_MEMO=""
  export -n _TRELLIS_RELEASE_STORE_VERIFY_MEMO
  TRELLIS_HOME="$home" release_store_audit "$version" || rc=$?
  export -n _TRELLIS_RELEASE_STORE_VERIFY_MEMO
  if ! _hc_portable_extra_scope_matches; then
    _HC_DIAG_EXTRA_INVALID=1
    export -n _HC_DIAG_EXTRA_INVALID
    return "$TRELLIS_EX_STATE"
  fi
  [ "$rc" -eq 0 ] || return "$rc"
  _HC_DIAG_EXTRA_HOME="$home"
  _HC_DIAG_EXTRA_VERSION="$version"
  _HC_DIAG_EXTRA_ACTIVE=1
  export -n _HC_DIAG_EXTRA_HOME _HC_DIAG_EXTRA_VERSION _HC_DIAG_EXTRA_ACTIVE _HC_DIAG_EXTRA_INVALID
}

# Read-only doctor only (never --fix, never show-config, never exported):
# per-version map populated strictly from full-verified entries recorded in
# _TRELLIS_RELEASE_STORE_VERIFY_MEMO during this same process (never *.lock,
# never newly installed or unverified versions), bound to each version's full
# release_stamp_check dependency list (every ancestor anchor, release dir,
# release.json, stamp, and every payload entry with fine-ctime qualification).
# Any unverified version, missing/coarse stamp, or stat drift returns 1 so
# callers run the unchanged full audit/locate path.
unset _HC_DOCTOR_VERIFIED_KEYS _HC_DOCTOR_VERIFIED_DIRS _HC_DOCTOR_VERIFIED_DIGESTS \
  _HC_DOCTOR_VERIFIED_OFFSETS _HC_DOCTOR_VERIFIED_COUNTS \
  _HC_DOCTOR_VERIFIED_PATHS _HC_DOCTOR_VERIFIED_KINDS _HC_DOCTOR_VERIFIED_ROWS \
  _HC_DOCTOR_VERIFIED_LAST_DIGEST
_HC_DOCTOR_VERIFIED_KEYS=()
_HC_DOCTOR_VERIFIED_DIRS=()
_HC_DOCTOR_VERIFIED_DIGESTS=()
_HC_DOCTOR_VERIFIED_OFFSETS=()
_HC_DOCTOR_VERIFIED_COUNTS=()
_HC_DOCTOR_VERIFIED_PATHS=()
_HC_DOCTOR_VERIFIED_KINDS=()
_HC_DOCTOR_VERIFIED_ROWS=()
_HC_DOCTOR_VERIFIED_LAST_DIGEST=""
export -n _HC_DOCTOR_VERIFIED_KEYS _HC_DOCTOR_VERIFIED_DIRS _HC_DOCTOR_VERIFIED_DIGESTS \
  _HC_DOCTOR_VERIFIED_OFFSETS _HC_DOCTOR_VERIFIED_COUNTS \
  _HC_DOCTOR_VERIFIED_PATHS _HC_DOCTOR_VERIFIED_KINDS _HC_DOCTOR_VERIFIED_ROWS \
  _HC_DOCTOR_VERIFIED_LAST_DIGEST

_hc_doctor_bind_verified_releases() {
  local home="$1" releases pid canon digest skip allow ver prov norm off cnt
  _HC_DOCTOR_VERIFIED_KEYS=()
  _HC_DOCTOR_VERIFIED_DIRS=()
  _HC_DOCTOR_VERIFIED_DIGESTS=()
  _HC_DOCTOR_VERIFIED_OFFSETS=()
  _HC_DOCTOR_VERIFIED_COUNTS=()
  _HC_DOCTOR_VERIFIED_PATHS=()
  _HC_DOCTOR_VERIFIED_KINDS=()
  _HC_DOCTOR_VERIFIED_ROWS=()
  _HC_DOCTOR_VERIFIED_LAST_DIGEST=""
  export -n _HC_DOCTOR_VERIFIED_KEYS _HC_DOCTOR_VERIFIED_DIRS _HC_DOCTOR_VERIFIED_DIGESTS \
    _HC_DOCTOR_VERIFIED_OFFSETS _HC_DOCTOR_VERIFIED_COUNTS \
    _HC_DOCTOR_VERIFIED_PATHS _HC_DOCTOR_VERIFIED_KINDS _HC_DOCTOR_VERIFIED_ROWS \
    _HC_DOCTOR_VERIFIED_LAST_DIGEST
  declare -F release_stamp_check >/dev/null && declare -F _release_stamp_matches >/dev/null || return 0
  releases="$(_hc_releases_dir_for_home "$home")" || return 0
  [ -n "${_TRELLIS_RELEASE_STORE_VERIFY_MEMO:-}" ] || return 0
  while IFS=$'\t' read -r pid canon digest skip allow ver prov; do
    [ "$pid" = "$$" ] && [ "$skip" = 0 ] && [ "$allow" = 0 ] && [ "$prov" = full ] || continue
    [ -n "$ver" ] && [ -n "$canon" ] && [ -n "$digest" ] || continue
    case "$ver" in *.lock) continue ;; esac
    norm="$(release_store_normalize_version "$ver" 2>/dev/null)" || continue
    [ "$norm" = "$ver" ] && [ "$canon" = "$releases/$ver" ] || continue
    release_stamp_check "$home" "$canon" || continue
    [ -n "${_TRELLIS_RELEASE_STAMP_KEY:-}" ] || continue
    cnt="${#_TRELLIS_RELEASE_STAMP_PATHS[@]}"
    [ "$cnt" -gt 0 ] || continue
    _release_stamp_matches || continue
    [ "$(release_store_release_json_sha256_no_follow "$releases" "$ver" 2>/dev/null)" = "$digest" ] || continue
    _release_stamp_matches || continue
    off="${#_HC_DOCTOR_VERIFIED_PATHS[@]}"
    _HC_DOCTOR_VERIFIED_KEYS+=("$$:$home:$ver")
    _HC_DOCTOR_VERIFIED_DIRS+=("$canon")
    _HC_DOCTOR_VERIFIED_DIGESTS+=("$digest")
    _HC_DOCTOR_VERIFIED_OFFSETS+=("$off")
    _HC_DOCTOR_VERIFIED_COUNTS+=("$cnt")
    _HC_DOCTOR_VERIFIED_PATHS+=("${_TRELLIS_RELEASE_STAMP_PATHS[@]}")
    _HC_DOCTOR_VERIFIED_KINDS+=("${_TRELLIS_RELEASE_STAMP_KINDS[@]}")
    _HC_DOCTOR_VERIFIED_ROWS+=("${_TRELLIS_RELEASE_STAMP_ROWS[@]}")
  done <<EOF
${_TRELLIS_RELEASE_STORE_VERIFY_MEMO}
EOF
  export -n _HC_DOCTOR_VERIFIED_KEYS _HC_DOCTOR_VERIFIED_DIRS _HC_DOCTOR_VERIFIED_DIGESTS \
    _HC_DOCTOR_VERIFIED_OFFSETS _HC_DOCTOR_VERIFIED_COUNTS \
    _HC_DOCTOR_VERIFIED_PATHS _HC_DOCTOR_VERIFIED_KINDS _HC_DOCTOR_VERIFIED_ROWS
}

_hc_doctor_release_verified_readonly() {
  local home="$1" version="$2" norm key i=0 n="${#_HC_DOCTOR_VERIFIED_KEYS[@]}" dir off cnt
  local -a _TRELLIS_RELEASE_STAMP_PATHS _TRELLIS_RELEASE_STAMP_KINDS _TRELLIS_RELEASE_STAMP_ROWS
  _HC_DOCTOR_VERIFIED_LAST_DIGEST=""
  [ "$n" -gt 0 ] || return 1
  case "$version" in ''|*.lock) return 1 ;; esac
  norm="$(release_store_normalize_version "$version" 2>/dev/null)" || return 1
  [ "$norm" = "$version" ] || return 1
  key="$$:$home:$version"
  while [ "$i" -lt "$n" ]; do
    if [ "${_HC_DOCTOR_VERIFIED_KEYS[$i]}" = "$key" ]; then
      dir="${_HC_DOCTOR_VERIFIED_DIRS[$i]}"
      if [ "$dir" != "$(_hc_release_path_for_home "$home" "$version")" ]; then
        _TRELLIS_RELEASE_STORE_VERIFY_MEMO=""
        _TRELLIS_RELEASE_STAMP_KEY=""
        export -n _TRELLIS_RELEASE_STORE_VERIFY_MEMO _TRELLIS_RELEASE_STAMP_KEY
        return 2
      fi
      off="${_HC_DOCTOR_VERIFIED_OFFSETS[$i]}"
      cnt="${_HC_DOCTOR_VERIFIED_COUNTS[$i]}"
      _TRELLIS_RELEASE_STAMP_PATHS=("${_HC_DOCTOR_VERIFIED_PATHS[@]:$off:$cnt}")
      _TRELLIS_RELEASE_STAMP_KINDS=("${_HC_DOCTOR_VERIFIED_KINDS[@]:$off:$cnt}")
      _TRELLIS_RELEASE_STAMP_ROWS=("${_HC_DOCTOR_VERIFIED_ROWS[@]:$off:$cnt}")
      if ! _release_stamp_matches; then
        # A bound release drifted in place: evict the stale same-process verify
        # memo and stamp key so fallback verification cannot trust them even if
        # release.json itself is unchanged.
        _TRELLIS_RELEASE_STORE_VERIFY_MEMO=""
        _TRELLIS_RELEASE_STAMP_KEY=""
        export -n _TRELLIS_RELEASE_STORE_VERIFY_MEMO _TRELLIS_RELEASE_STAMP_KEY
        return 2
      fi
      _HC_DOCTOR_VERIFIED_LAST_DIGEST="${_HC_DOCTOR_VERIFIED_DIGESTS[$i]}"
      return 0
    fi
    i=$((i + 1))
  done
  return 1
}

_hc_portable_scoped_release_audit() {
  local home="$1" version="$2" ro_rc=0
  _hc_doctor_release_verified_readonly "$home" "$version" || ro_rc=$?
  if [ "$ro_rc" -eq 0 ]; then
    return 0
  elif [ "$ro_rc" -eq 2 ]; then
    _TRELLIS_RELEASE_STORE_VERIFY_MEMO=""
    export -n _TRELLIS_RELEASE_STORE_VERIFY_MEMO
    TRELLIS_HOME="$home" release_store_audit "$version"
    return "$?"
  fi
  if [ "$_HC_DIAG_AUDIT_ACTIVE" = 1 ]; then
    if [ "$_HC_DIAG_AUDIT_HOME" = "$home" ] && [ "$_HC_DIAG_AUDIT_VERSION" = "$version" ]; then
      _hc_portable_audit_scope_matches || return "$TRELLIS_EX_STATE"
      return 0
    fi
    if [ "$_HC_DIAG_EXTRA_ACTIVE" = 1 ]; then
      if [ "$_HC_DIAG_EXTRA_HOME" = "$home" ] && [ "$_HC_DIAG_EXTRA_VERSION" = "$version" ]; then
        _hc_portable_extra_scope_matches || return "$TRELLIS_EX_STATE"
        return 0
      fi
    else
      _hc_portable_prepare_extra_audit "$home" "$version"
      return "$?"
    fi
  fi
  TRELLIS_HOME="$home" release_store_audit "$version"
}

# Run the diagnostic body only after the full audit; publish its captured output
# only if the exact preflight fingerprint still matches after the body. A stamp
# miss or unavailable/coarse fingerprint takes the unchanged legacy route.
# Fingerprint drift is a refusal, not permission to use a later stamp or memo.
_hc_portable_guarded_release_run() {
  local home="$1" version="$2" release_dir rc=0 audit_rc=0 tmp_root="" out=""
  shift 2
  _hc_portable_clear_audit_scope
  if ! declare -F release_stamp_check >/dev/null || ! declare -F _release_stamp_matches >/dev/null ||
     ! release_dir="$(TRELLIS_HOME="$home" release_store_release_path "$version" 2>/dev/null)" ||
     ! release_stamp_check "$home" "$release_dir" || [ -z "${_TRELLIS_RELEASE_STAMP_KEY:-}" ]; then
    "$@"
    return "$?"
  fi
  _HC_DIAG_AUDIT_PATHS=("${_TRELLIS_RELEASE_STAMP_PATHS[@]}")
  _HC_DIAG_AUDIT_KINDS=("${_TRELLIS_RELEASE_STAMP_KINDS[@]}")
  _HC_DIAG_AUDIT_ROWS=("${_TRELLIS_RELEASE_STAMP_ROWS[@]}")
  export -n _HC_DIAG_AUDIT_PATHS _HC_DIAG_AUDIT_KINDS _HC_DIAG_AUDIT_ROWS
  # This first comparison binds the stamp's lists. One that cannot be made
  # takes the legacy route, as a missing stamp does.
  if ! _hc_portable_audit_scope_matches; then
    _hc_portable_clear_audit_scope
    "$@"
    return "$?"
  fi
  # A same-shell full or stamp memo is not this operation's full audit.
  _TRELLIS_RELEASE_STORE_VERIFY_MEMO=""
  export -n _TRELLIS_RELEASE_STORE_VERIFY_MEMO
  TRELLIS_HOME="$home" release_store_audit "$version" >/dev/null 2>&1 || audit_rc=$?
  export -n _TRELLIS_RELEASE_STORE_VERIFY_MEMO
  if ! _hc_portable_audit_scope_matches; then
    _hc_portable_clear_audit_scope
    echo 'show-config: release changed during audit; refusing' >&2
    return "$TRELLIS_EX_STATE"
  fi
  if [ "$audit_rc" -eq 0 ]; then
    _HC_DIAG_AUDIT_HOME="$home"
    _HC_DIAG_AUDIT_VERSION="$version"
    _HC_DIAG_AUDIT_ACTIVE=1
    export -n _HC_DIAG_AUDIT_HOME _HC_DIAG_AUDIT_VERSION _HC_DIAG_AUDIT_ACTIVE
  fi
  # If the full audit refused, the body may still produce legacy diagnostic
  # rows, but it cannot reuse a proof. Keep the original fingerprint around
  # that fallback too: repairing a release mid-operation cannot rebind it.
  tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/trellis-health-audit.XXXXXX")" || {
    _hc_portable_clear_audit_scope
    return "$TRELLIS_EX_UNAVAILABLE"
  }
  out="$tmp_root/output"
  # Keep the callback in this shell: it may discover a distinct attachment
  # release and add its independent proof to the final postflight.
  if "$@" > "$out"; then rc=0; else rc=$?; fi
  if { [ "$audit_rc" -eq 0 ] && ! _hc_portable_audit_scopes_match; } ||
     { [ "$audit_rc" -ne 0 ] && ! _hc_portable_audit_scope_matches; }; then
    rm -rf "${tmp_root:?}"
    _hc_portable_clear_audit_scope
    echo 'show-config: release or owner changed during diagnostic; refusing stale rows' >&2
    [ "$rc" -ge "$TRELLIS_EX_STATE" ] && return "$rc"
    return "$TRELLIS_EX_STATE"
  fi
  cat "$out" || rc="$TRELLIS_EX_UNAVAILABLE"
  rm -rf "${tmp_root:?}"
  _hc_portable_clear_audit_scope
  [ "$rc" -ge "$audit_rc" ] || rc="$audit_rc"
  return "$rc"
}

# A passed row requires a full audit. Within a guarded diagnostic operation it
# may reuse that operation's audit only while every captured dependency matches;
# otherwise release_store_audit never accepts an earlier locate's stamp hit.
HC_PORTABLE_RELEASE_PATH=""
hc_portable_release() {
  local home="$1" version="$2" rc
  # shellcheck disable=SC2034  # Out-parameter: doctor reads it after this check returns.
  HC_PORTABLE_RELEASE_PATH=""
  if _hc_portable_scoped_release_audit "$home" "$version" >/dev/null 2>&1; then
    # shellcheck disable=SC2034  # Out-parameter: doctor reads it after this check returns.
    HC_PORTABLE_RELEASE_PATH="$(_hc_release_path_for_home "$home" "$version")" || HC_PORTABLE_RELEASE_PATH=""
    echo "immutable release: $version passed installed payload integrity verification"
    return "$HC_OK"
  else
    rc=$?
  fi
  case "$rc" in
    "$TRELLIS_EX_UNAVAILABLE")
      echo "immutable release: $version is unavailable — install or explicitly adopt a verified release"
      ;;
    *)
      echo "immutable release: $version is corrupt or unsafe — run trellis release verify $version before attach/relink"
      ;;
  esac
  return "$HC_ERROR"
}

# The store can be internally sound while config.json points its CLI selection
# at an absent release.  Treat that selection as machine health, not a later
# best-effort repair detail.
HC_PORTABLE_ACTIVE_CLI_RELEASE=""
hc_portable_active_cli_release() {
  local home="$1" release
  # shellcheck disable=SC2034  # Out-parameter: doctor reads it after this check returns.
  HC_PORTABLE_ACTIVE_CLI_RELEASE=""
  release="$(jq -r '.active_cli_release // empty' "$home/config.json" 2>/dev/null)" || release=""
  if [ -z "$release" ]; then
    echo "active CLI release: local config has no usable active_cli_release"
    return "$HC_ERROR"
  fi
  # shellcheck disable=SC2034  # Out-parameter: doctor reads it after this check returns.
  HC_PORTABLE_ACTIVE_CLI_RELEASE="$release"
  hc_portable_release "$home" "$release"
}


# Leaked release scratch (spec 067 §6.3, R6): `.tmp.*` entries under the
# release store, split reapable now / not yet. Read-only; only
# `trellis release reap-tmp --fix` removes them. Deliberate deltas from §6.3:
# the row always prints, so a leak stays visible below the thresholds, and a
# refused entry also WARNs because it needs an operator's eyes. Bytes cover the
# classifiable entries only, and sizing stops past the 1 GiB threshold.
hc_release_tmp_scratch() {
  local home="$1" summary entries bytes reapable reapable_bytes refused capped message bytes_text reapable_text
  summary="$(TRELLIS_HOME="$home" release_store_reap_tmp summary 1073741824 2>/dev/null)" || true
  read -r entries bytes reapable reapable_bytes refused capped <<EOF
$summary
EOF
  case "${entries:-}:${bytes:-}:${reapable:-}:${reapable_bytes:-}:${refused:-}:${capped:-}" in
    *[!0-9:]*|*::*|:*|*:)
      echo "release scratch: .tmp.* entries under the release store could not be measured — run trellis release reap-tmp"
      return "$HC_WARN"
      ;;
  esac
  bytes_text="$bytes bytes"
  reapable_text="$reapable_bytes bytes"
  if [ "$capped" = 1 ]; then
    bytes_text="over $bytes bytes (sizing stopped past 1 GiB)"
    reapable_text="at least $reapable_bytes bytes"
  fi
  message="release scratch: $entries .tmp.* entries, $bytes_text; $reapable reapable now ($reapable_text), $((entries - reapable - refused)) not yet, $refused refused"
  if [ "$entries" -gt 50 ] || [ "$bytes" -gt 1073741824 ] || [ "$refused" -gt 0 ]; then
    echo "$message — review with trellis release reap-tmp, then remove with --fix"
    return "$HC_WARN"
  fi
  echo "$message"
  return "$HC_OK"
}

# Owner files are local authority.  Verify their canonical private ancestry
# before inspecting even an absent final file so a symlinked state subtree is
# never accepted as an inert attachment.
hc_portable_owner_path_is_safe() {
  local home="$1" owner="$2" checkout_id="$3" worktree_id="$4" expected parent
  expected="$home/state/attachments/$checkout_id/$worktree_id.json"
  [ "$owner" = "$expected" ] || return 1
  _attachment_valid_absolute "$expected" || return 1
  _attachment_canonical_dir "$home" && [ "$(_attachment_mode "$home")" = 700 ] || return 1
  for parent in "$home/state" "$home/state/attachments" "$home/state/attachments/$checkout_id"; do
    if [ -e "$parent" ] || [ -L "$parent" ]; then
      _attachment_canonical_dir "$parent" && [ "$(_attachment_mode "$parent")" = 700 ] || return 1

    else
      return 0
    fi
  done
  return 0
}

# The machine-scoped user attachment has no registry row to bind it. Its owner
# is nevertheless local authority, so require the same canonical private state
# boundary before classifying even an absent final owner. A genuinely absent
# attachments directory remains the ordinary unmanaged state.
hc_portable_user_owner_path_is_safe() {
  local home="$1" owner="$2" expected parent
  expected="$home/attachments/user.json"
  parent="$home/attachments"
  [ "$owner" = "$expected" ] || return 1
  _attachment_valid_absolute "$expected" || return 1
  _attachment_canonical_dir "$home" && [ "$(_attachment_mode "$home")" = 700 ] || return 1
  if [ ! -e "$parent" ] && [ ! -L "$parent" ]; then
    return 0
  fi
  _attachment_canonical_dir "$parent" && [ "$(_attachment_mode "$parent")" = 700 ] ||
    return 1
  if [ -e "$expected" ] || [ -L "$expected" ]; then
    _attachment_no_symlink_components "$expected" 0
  else
    _attachment_no_symlink_components "$expected" 1
  fi
}

# User journals are transaction authority even when no owner is currently
# visible. Doctor validates and reports them; it never recovers, finalizes, or
# removes one during a read-only run.
HC_PORTABLE_USER_TRANSACTION_STATE=""
hc_portable_user_transaction_state() {
  local home="$1" state="$1/state" journals="$1/state/user-attachment-journals"
  local entry name found=false
  HC_PORTABLE_USER_TRANSACTION_STATE="none"
  if [ ! -e "$state" ] && [ ! -L "$state" ]; then
    return 0
  fi
  _attachment_canonical_dir "$state" && [ "$(_attachment_mode "$state")" = 700 ] ||
    return 1
  if [ ! -e "$journals" ] && [ ! -L "$journals" ]; then
    return 0
  fi
  _attachment_canonical_dir "$journals" && [ "$(_attachment_mode "$journals")" = 700 ] ||
    return 1
  for entry in "$journals"/* "$journals"/.[!.]* "$journals"/..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    name="${entry##*/}"
    case "$name" in
      attach.json|detach.json) ;;
      *) return 1 ;;
    esac
    _attachment_canonical_file "$entry" && [ "$(_attachment_mode "$entry")" = 600 ] ||
      return 1
    case "$name" in
      attach.json) _attachment_user_journal_json_valid "$entry" >/dev/null 2>&1 || return 1 ;;
      detach.json) _attachment_user_detach_journal_valid "$entry" >/dev/null 2>&1 || return 1 ;;
    esac
    found=true
  done
  if [ "$found" = true ]; then
    HC_PORTABLE_USER_TRANSACTION_STATE="pending"
  fi
  return 0
}

# The immutable user-surface plan is the authority for every owned leaf.
# Transaction-created parents are allowed only as unique strict ancestors of a
# planned leaf; this prevents a forged owner from gaining later detach authority
# over an unrelated directory.
hc_portable_user_owner_matches_payload() {
  local owner="$1" payload="$2" plan="$3"
  trellis_jq -e --arg payload "$payload" --argjson plan "$plan" '
    .artifacts as $artifacts
    | ([$plan.artifacts[]
        | select(.kind == "symlink" or .kind == "render")
        | .destination] | unique) as $planned_leaves
    | ([$artifacts[] | select(.kind == "parent") | .destination]) as $parents
    | (($artifacts | map(.destination) | unique | length) == ($artifacts | length))
    and (($parents | unique | length) == ($parents | length))
    and all($parents[];
      . as $parent
      | any($planned_leaves[]; startswith($parent + "/")))
    and
    ([$artifacts[]
      | select(.kind == "symlink")
      | {destination,kind,source,target}]
      | sort_by([.destination,.kind,.source,.target]))
    ==
    ([$plan.artifacts[]
      | select(.kind == "symlink")
      | {destination,kind,source,target:($payload + "/" + .source)}]
      | sort_by([.destination,.kind,.source,.target]))
    and
    ([$artifacts[]
      | select(.kind == "file")
      | if has("source")
        then {destination,kind,source,mode}
        else {destination,kind,source:null,mode}
        end]
      | sort_by([.destination,.kind,.source,.mode]))
    ==
    ([$plan.artifacts[]
      | select(.kind == "render")
      | if .merge == "replace"
        then {destination:.destination,kind:"file",source:($payload + "/" + .source),mode:.mode}
        else {destination:.destination,kind:"file",source:null,mode:.mode}
        end]
      | sort_by([.destination,.kind,.source,.mode]))
    and
    ([.renders[] | {destination,merge,mode}] | sort_by(.destination))
    ==
    ([$plan.artifacts[]
      | select(.kind == "render" and .merge == "explicit-json")
      | {destination,merge,mode}]
      | sort_by(.destination))
  ' "$owner" >/dev/null 2>&1
}

# Explicit-json renders preserve unrelated operator keys. Validate the immutable
# mode and leaf set, the owner artifact/render cross-records, the recorded
# after-image bytes, and the current owned leaves without comparing unrelated
# operator content.
hc_portable_user_owned_keys_match_payload() (
  local owner="$1" plan="$2" render destination planned mode expected actual artifact_sha after_sha
  local temporary home release payload template context rendered user_root duplicate_status native_render
  hc_user_render_owned_values() {
    printf '%s\n' "$1" | jq -cS '
      def leaves($value; $path):
        if ($value | type) == "object" and ($value | length) > 0
        then [$value | to_entries[] | leaves(.value; $path + [.key])] | add
        else [{path:$path,value:$value}] end;
      leaves(.; []) | sort_by(.path)
    '
  }
  hc_user_no_duplicate_owned_hooks() {
    duplicate_status=0
    jq -e --argjson keys "$2" '
      . as $live
      | any($keys[] | select((.path | length) == 2 and .path[0] == "hooks");
          . as $owned
          | [$owned.value[]? | objects | .hooks[]?] as $canonical
          | [($live | getpath($owned.path))[]? | objects | .hooks[]?] as $actual
          | any($canonical[]; . as $hook
              | ([$actual[] | select(. == $hook)] | length)
                > ([$canonical[] | select(. == $hook)] | length)))
    ' "$1" >/dev/null 2>&1 || duplicate_status=$?
    case "$duplicate_status" in
      0) printf 'user surface: duplicate owned hook registration at %s\n' "$destination" >&2; return 1 ;;
      1) return 0 ;;
      *) return 1 ;;
    esac
  }
  temporary="$(mktemp "${TMPDIR:-/tmp}/trellis-health-user-render.XXXXXX")" || return 1
  trap 'rm -f "$temporary"' EXIT HUP INT TERM
  while IFS= read -r render; do
    [ -n "$render" ] || continue
    destination="$(printf '%s\n' "$render" | jq -r '.destination')" || return 1
    planned="$(printf '%s\n' "$plan" | jq -c --arg destination "$destination" '
      [.artifacts[]
       | select(.kind == "render" and .merge == "explicit-json" and .destination == $destination)]
      | if length == 1 then .[0] else empty end
    ')" || return 1
    [ -n "$planned" ] || return 1
    mode="$(printf '%s\n' "$planned" | jq -r '.mode')" || return 1
    expected="$(printf '%s\n' "$planned" | jq -cS '.expected_owned_keys')" || return 1
    [ "$expected" != null ] || return 1
    actual="$(printf '%s\n' "$render" | jq -cS '.owned_keys | sort_by(.path)')" || return 1
    native_render=false
    if printf '%s\n' "$expected" | jq -e 'any(.. | objects; .command? == "__TRELLIS_LAUNCHER__")' >/dev/null; then
      native_render=true
      # The verified template metadata is pre-render data. Derive exact native
      # values against the actual user root, just as the local render proof
      # does, and never infer authorization from values recorded in the owner.
      home="${owner%/attachments/user.json}"
      release="$(jq -r '.release' "$owner")" || return 1
      payload="$(TRELLIS_HOME="$home" release_store_locate "$release")/payload" || return 1
      template="$(printf '%s\n' "$planned" | jq -r '.source')" || return 1
      _attachment_canonical_file "$payload/$template" || return 1
      context="$(attachment_contextual_render_context "$home")" || return 1
      user_root="$(printf '%s\n' "$context" | jq -r '.user_home')" || return 1
      rendered="$(attachment_contextual_template_render "$payload/$template" "$template" "$context" "$user_root")" || return 1
      expected="$(hc_user_render_owned_values "$rendered")" || return 1
      if [ "$actual" != "$expected" ]; then
        # A canonical R2 registration stays valid after client discovery starts
        # selecting R1. Never force R1 below its support floor.
        rendered="$(
          attachment_claude_on_failure_supported() { return 1; }
          attachment_contextual_template_render "$payload/$template" "$template" "$context" "$user_root"
        )" || return 1
        expected="$(hc_user_render_owned_values "$rendered")" || return 1
      fi
    fi
    [ "$actual" = "$expected" ] || return 1
    [ "$(printf '%s\n' "$render" | jq -r '.mode')" = "$mode" ] || return 1
    [ "$(printf '%s\n' "$render" | jq -r '.after_mode')" = "$mode" ] || return 1
    after_sha="$(printf '%s\n' "$render" | jq -r '.after_sha256')" || return 1
    artifact_sha="$(jq -r --arg destination "$destination" --arg mode "$mode" '
      [.artifacts[]
       | select(.kind == "file" and .destination == $destination and (has("source") | not))]
      | if length == 1 and .[0].mode == $mode then .[0].sha256 else empty end
    ' "$owner")" || return 1
    [ -n "$artifact_sha" ] && [ "$artifact_sha" = "$after_sha" ] || return 1
    hc_portable_decode_base64 "$(printf '%s\n' "$render" | jq -r '.after_base64')" > "$temporary" ||
      return 1
    [ "$(hc_portable_sha256_file "$temporary")" = "$after_sha" ] || return 1
    jq -e 'type == "object"' "$temporary" >/dev/null 2>&1 || return 1
    _attachment_user_json_keys_match "$temporary" "$expected" || return 1
    if [ "$native_render" = true ]; then
      hc_user_no_duplicate_owned_hooks "$temporary" "$expected" || return 1
    fi
    [ -f "$destination" ] && [ ! -L "$destination" ] || return 1
    _attachment_mode_matches "$destination" "$mode" || return 1
    _attachment_user_json_keys_match "$destination" "$expected" || return 1
    if [ "$native_render" = true ]; then
      hc_user_no_duplicate_owned_hooks "$destination" "$expected" || return 1
    fi
  done < <(jq -c '.renders[]' "$owner")
)

HC_PORTABLE_USER_SURFACE_STATE=""
hc_portable_user_surface() {
  local home="$1" owner="$1/attachments/user.json" release active release_path payload plan owner_record
  HC_PORTABLE_USER_SURFACE_STATE=""
  if ! hc_portable_user_owner_path_is_safe "$home" "$owner"; then
    HC_PORTABLE_USER_SURFACE_STATE="corrupt"
    echo "user surface: owner state path is noncanonical, symlinked, or has unsafe private permissions"
    return "$HC_ERROR"
  fi
  if ! hc_portable_user_transaction_state "$home"; then
    HC_PORTABLE_USER_SURFACE_STATE="corrupt"
    echo "user surface: user attachment journal authority is noncanonical, corrupt, or has unsafe private permissions"
    return "$HC_ERROR"
  fi
  if [ "$HC_PORTABLE_USER_TRANSACTION_STATE" = pending ]; then
    HC_PORTABLE_USER_SURFACE_STATE="corrupt"
    echo "user surface: a user attachment transaction journal is pending; no recovery or cleanup was attempted"
    return "$HC_ERROR"
  fi
  if [ ! -e "$owner" ] && [ ! -L "$owner" ]; then
    HC_PORTABLE_USER_SURFACE_STATE="unmanaged"
    echo "user surface: unmanaged (no committed user owner record)"
    return "$HC_INFO"
  fi
  if ! _attachment_user_owner_json_valid "$owner" >/dev/null 2>&1; then
    HC_PORTABLE_USER_SURFACE_STATE="corrupt"
    echo "user surface: owner record is invalid or has unsafe permissions"
    return "$HC_ERROR"
  fi
  if ! _attachment_user_home_paths_match "$owner"; then
    HC_PORTABLE_USER_SURFACE_STATE="conflict"
    echo "user surface: committed owner belongs to a different canonical HOME"
    return "$HC_ERROR"
  fi
  release="$(jq -r '.release // empty' "$owner" 2>/dev/null)" || release=""
  active="$(jq -r '.active_cli_release // empty' "$home/config.json" 2>/dev/null)" || active=""
  if [ -z "$release" ] || [ -z "$active" ]; then
    HC_PORTABLE_USER_SURFACE_STATE="corrupt"
    echo "user surface: owner or local active release pointer is unavailable"
    return "$HC_ERROR"
  fi
  if [ "$release" != "$active" ]; then
    HC_PORTABLE_USER_SURFACE_STATE="stale"
    echo "user surface: owner release $release is stale; active CLI release is $active — run trellis relink --user"
    return "$HC_ERROR"
  fi
  if ! release_path="$(TRELLIS_HOME="$home" release_store_locate "$release" 2>/dev/null)"; then
    HC_PORTABLE_USER_SURFACE_STATE="stale"
    echo "user surface: recorded release $release is unavailable, corrupt, or unsafe"
    return "$HC_ERROR"
  fi
  payload="$release_path/payload"
  if ! plan="$(hc_portable_payload_surface_plan "$home" "$release" "$payload" user 2>/dev/null)"; then
    HC_PORTABLE_USER_SURFACE_STATE="corrupt"
    echo "user surface: immutable user-surface manifest is unavailable or invalid for the recorded release"
    return "$HC_ERROR"
  fi
  if ! hc_portable_user_owner_matches_payload "$owner" "$payload" "$plan"; then
    HC_PORTABLE_USER_SURFACE_STATE="conflict"
    echo "user surface: committed owner does not match the immutable user-surface manifest"
    return "$HC_ERROR"
  fi
  if ! hc_portable_user_owned_keys_match_payload "$owner" "$plan"; then
    HC_PORTABLE_USER_SURFACE_STATE="conflict"
    echo "user surface: committed explicit-json keys do not match the immutable user-surface template"
    return "$HC_ERROR"
  fi
  owner_record="$(jq -c . "$owner" 2>/dev/null)" || {
    HC_PORTABLE_USER_SURFACE_STATE="corrupt"
    echo "user surface: could not read committed owner state"
    return "$HC_ERROR"
  }
  if ! _attachment_user_validate_sources "$owner_record" "$payload"; then
    HC_PORTABLE_USER_SURFACE_STATE="conflict"
    echo "user surface: owner source or target does not match the recorded immutable release"
    return "$HC_ERROR"
  fi
  if ! _attachment_user_verify_owner_artifacts_impl "$home" "$owner"; then
    HC_PORTABLE_USER_SURFACE_STATE="conflict"
    echo "user surface: a Trellis-owned leaf is missing, modified, has the wrong mode or target, or conflicts with an unowned artifact"
    return "$HC_ERROR"
  fi
  # shellcheck disable=SC2034  # Out-parameter: doctor reads it after this check returns.
  HC_PORTABLE_USER_SURFACE_STATE="attached"
  echo "user surface: exact committed owner, immutable release, owned leaves, and explicit-json keys match"
  return "$HC_OK"
}

# hc_user_skill_roots <home> <trellis-home>
# Report-only Trellis user-skill store check (spec 049 SC5). Inspects the
# harness skill roots under the checked account HOME and WARNs on real
# directories (stray copies, with the `trellis skills import` remedy),
# dangling links, links whose target is foreign (resolves neither under the
# active release payload nor under $TRELLIS_HOME/skills), and one skill name
# visible twice to a single harness per the skill-roots.sh table (the shared
# .agents/skills root overlapping the pi/codex solo roots). Symlinks
# resolving under the active release payload or the skill store are
# Trellis-owned and ok. Harness-managed entries are exempt:
# .claude/skills/synced, .codex/skills/.system, and dot-files. Never repairs;
# --fix behavior is unchanged.
hc_user_skill_roots() {
  local home="$1" trellis_home="$2"
  local release payload_dir store_dir canonical
  local claude_root shared_root pi_root codex_root
  local root rootdir entry name owned shared_entry display
  local stray="" dangling="" foreign="" unexpected="" dupes="" unreadable="" findings=""
  if [ -z "$home" ] || [ ! -d "$home" ]; then
    echo "user skills: account home is unavailable: $home"
    return "$HC_WARN"
  fi
  if [ -z "$trellis_home" ] || [ ! -d "$trellis_home" ]; then
    echo "user skills: Trellis home is unavailable: $trellis_home"
    return "$HC_WARN"
  fi
  # Root strings come from the harness table, not from literals here.
  if ! claude_root="$(skill_roots_for_harnesses claude)" \
    || ! shared_root="$(skill_roots_for_harnesses codex pi)" \
    || ! pi_root="$(skill_roots_for_harnesses pi)" \
    || ! codex_root="$(skill_roots_for_harnesses codex)"; then
    echo "user skills: failed to resolve harness skill roots"
    return "$HC_WARN"
  fi
  release="$(jq -r '.active_cli_release // empty' "$trellis_home/config.json" 2>/dev/null)" || release=""
  payload_dir=""
  if [ -n "$release" ]; then
    if _hc_doctor_release_verified_readonly "$trellis_home" "$release"; then
      payload_dir="$(_hc_release_path_for_home "$trellis_home" "$release")" || payload_dir=""
    else
      payload_dir="$(TRELLIS_HOME="$trellis_home" release_store_locate "$release" 2>/dev/null)" || payload_dir=""
    fi
    if [ -n "$payload_dir" ] && [ -d "$payload_dir/payload" ]; then
      payload_dir="$payload_dir/payload"
    else
      payload_dir=""
    fi
  fi
  store_dir="$trellis_home/skills"
  if [ -d "$store_dir" ]; then
    canonical="$(CDPATH='' cd "$store_dir" 2>/dev/null && pwd -P)" || canonical=""
    [ -n "$canonical" ] && store_dir="$canonical"
  fi
  if [ -d "$payload_dir" ]; then
    canonical="$(CDPATH='' cd "$payload_dir" 2>/dev/null && pwd -P)" || canonical=""
    [ -n "$canonical" ] && payload_dir="$canonical"
  fi
  for root in "$claude_root" "$shared_root" "$codex_root" "$pi_root"; do
    [ -n "$root" ] || continue
    rootdir="$home/$root"
    [ -d "$rootdir" ] || continue
    if [ ! -r "$rootdir" ] || [ ! -x "$rootdir" ]; then
      printf -v display '%q' "$rootdir"
      unreadable="$unreadable $display"
      continue
    fi
    for entry in "$rootdir"/*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue
      name="${entry##*/}"
      case "$name" in .* ) continue ;; esac
      if [ "$root" = "$claude_root" ] && [ "$name" = synced ]; then continue; fi
      if [ -L "$entry" ]; then
        if [ ! -e "$entry" ]; then
          dangling="$dangling $root/$name"
          continue
        fi
        canonical="$(CDPATH='' cd "$entry" 2>/dev/null && pwd -P)" || canonical=""
        owned=false
        if [ -n "$canonical" ]; then
          # Children of the store or payload only: a link resolving to
          # either root itself is not a skill and stays foreign.
          case "$canonical" in "$store_dir"/*) owned=true ;; esac
          if [ -n "$payload_dir" ]; then
            case "$canonical" in "$payload_dir"/*) owned=true ;; esac
          fi
        fi
        if [ "$owned" != true ]; then
          foreign="$foreign $root/$name"
        fi
      elif [ -d "$entry" ]; then
        stray="$stray $root/$name"
      else
        # A non-directory, non-link file is not a skill copy and the
        # import remedy does not apply to it; report it generically.
        unexpected="$unexpected $root/$name"
      fi
    done
  done
  # Duplicate exposure: the shared codex+pi root overlaps both solo roots,
  # so a name present under the shared root may not repeat under either
  # solo root. Presence is checked on disk (exact name match); a repeated
  # name WARNs here in addition to whatever each link itself reports above.
  for root in "$pi_root" "$codex_root"; do
    [ -n "$root" ] && [ "$root" != "$shared_root" ] || continue
    rootdir="$home/$root"
    [ -d "$rootdir" ] || continue
    for entry in "$rootdir"/*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue
      name="${entry##*/}"
      case "$name" in .* ) continue ;; esac
      shared_entry="$home/$shared_root/$name"
      if [ -e "$shared_entry" ] || [ -L "$shared_entry" ]; then
        dupes="$dupes $name ($shared_root + $root)"
      fi
    done
  done
  if [ -n "$unreadable" ]; then
    findings="could not check skill roots:${unreadable} (read or search access unavailable)"
  fi
  if [ -n "$stray" ]; then
    [ -z "$findings" ] || findings="${findings}; "
    findings="${findings}stray copy:${stray} (move it into the store with 'trellis skills import <dir>')"
  fi
  if [ -n "$dangling" ]; then
    [ -n "$findings" ] && findings="${findings}; "
    findings="${findings}dangling link:${dangling}"
  fi
  if [ -n "$foreign" ]; then
    [ -n "$findings" ] && findings="${findings}; "
    findings="${findings}foreign link:${foreign} (not under the active release payload or the skill store)"
  fi
  if [ -n "$unexpected" ]; then
    [ -n "$findings" ] && findings="${findings}; "
    findings="${findings}unexpected file:${unexpected} (not a skill link or directory)"
  fi
  if [ -n "$dupes" ]; then
    [ -n "$findings" ] && findings="${findings}; "
    findings="${findings}visible twice to one harness:${dupes}"
  fi
  if [ -z "$findings" ]; then
    echo "user skills: harness skill roots clean"
    return "$HC_OK"
  fi
  echo "user skills: ${findings}"
  return "$HC_WARN"
}

# A checkout has one recorded hook authority. A managed path must resolve to one
# healthy hook-owning attachment; an operator-owned path is deliberately outside
# the managed dispatcher and needs no managed payload check.
HC_PORTABLE_HOOK_STATE=""
hc_portable_managed_hooks() {
  local home="$1" owner="$2" enabled checkout_id release common block_hash owner_dir
  local hook_authority memo_key="" rc
  HC_PORTABLE_HOOK_STATE=""
  if ! jq -e '
    if has("git_hooks")
    then (.git_hooks | type == "object" and has("enabled") and (.enabled | type == "boolean"))
    else true
    end
  ' "$owner" >/dev/null 2>&1; then
    HC_PORTABLE_HOOK_STATE="missing"
    return 1
  fi
  enabled="$(jq -r '.git_hooks.enabled // false' "$owner")" || return 1
  hook_authority="$(_attachment_verify_adoption_hooks "$home" "$owner")" || {
    HC_PORTABLE_HOOK_STATE="conflict"
    return 1
  }
  case "$enabled:$hook_authority" in
    true:managed|true:operator-owned)
      HC_PORTABLE_HOOK_STATE="direct"
      return 0
      ;;
    false:operator-owned)
      HC_PORTABLE_HOOK_STATE="operator-owned"
      return 0
      ;;
    false:managed) ;;
    *) HC_PORTABLE_HOOK_STATE="corrupt"; return 1 ;;
  esac

  checkout_id="$(jq -r '.checkout_id' "$owner")" || return 1
  release="$(jq -r '.release' "$owner")" || return 1
  common="$(jq -r '.exclude.git_common_dir // empty' "$owner")" || return 1
  block_hash="$(jq -r '.exclude.managed_block_sha256 // empty' "$owner")" || return 1
  [ -n "$common" ] && [ -n "$block_hash" ] || { HC_PORTABLE_HOOK_STATE="corrupt"; return 1; }
  owner_dir="$home/state/attachments/$checkout_id"
  _attachment_canonical_dir "$owner_dir" &&
    [ "$(_attachment_mode "$owner_dir")" = 700 ] || {
      HC_PORTABLE_HOOK_STATE="missing"
      return 1
    }
  # 1.5.1: the sibling scan below reads every owner in the checkout, and its
  # verdict is the same for every non-hook-owning sibling. Read-only doctor
  # (HC_PORTABLE_SCAN_MEMO=1) reuses it for the next row of the same checkout
  # while the scan inputs and every owner file's identity and stat are
  # unchanged; for 141 owners it was most of a 44-minute doctor run.
  # The key proves only the owner records unchanged: the scan also verifies
  # the hook owner's worktree artifacts and hook authority, which can change
  # between rows. That is the verify-then-report window any per-row check
  # has, longer at scale, and acceptable only because this doctor is
  # read-only; --fix never reuses it.
  if [ "${HC_PORTABLE_SCAN_MEMO:-0}" = 1 ] &&
     memo_key="$(_hc_portable_owner_dir_fingerprint "$owner_dir")"; then
    memo_key="$checkout_id|$release|$common|$block_hash|$memo_key"
    if [ "$memo_key" = "${_HC_HOOK_SCAN_MEMO_KEY:-}" ]; then
      HC_PORTABLE_HOOK_STATE="$_HC_HOOK_SCAN_MEMO_STATE"
      return "$_HC_HOOK_SCAN_MEMO_RC"
    fi
  else
    memo_key=""
  fi
  _hc_portable_managed_hooks_scan "$home" "$checkout_id" "$release" "$common" "$block_hash" "$owner_dir"
  rc=$?
  if [ -n "$memo_key" ]; then
    _HC_HOOK_SCAN_MEMO_KEY="$memo_key"
    _HC_HOOK_SCAN_MEMO_STATE="$HC_PORTABLE_HOOK_STATE"
    _HC_HOOK_SCAN_MEMO_RC="$rc"
  fi
  return "$rc"
}

# One line digest of a private owner directory and each owner file in it:
# name, device, inode, mode, links, owner, size and nanosecond times.
_hc_portable_owner_dir_fingerprint() {
  perl -MDigest::SHA=sha256_hex -MTime::HiRes=lstat -e '
    my $dir = shift; my @rows;
    opendir(my $dh, $dir) or exit 1;
    my @names = sort grep { /\.json\z/ } readdir($dh);
    closedir($dh);
    for my $path ($dir, map { "$dir/$_" } @names) {
      my @s = lstat($path) or exit 1;
      push @rows, join("\0", $path, @s[0..4,7,9,10]);
    }
    print sha256_hex(join("\n", @rows)), "\n";
  ' "$1"
}

_hc_portable_managed_hooks_scan() {
  local home="$1" checkout_id="$2" release="$3" common="$4" block_hash="$5" owner_dir="$6"
  local candidate candidate_checkout candidate_worktree candidate_enabled hook_authority hook_owner_count=0
  for candidate in "$owner_dir"/*.json; do
    [ -e "$candidate" ] || [ -L "$candidate" ] || continue
    [ -f "$candidate" ] && [ ! -L "$candidate" ] &&
      [ "$(_attachment_mode "$candidate")" = 600 ] || {
        HC_PORTABLE_HOOK_STATE="corrupt"
        return 1
      }
    _attachment_owner_json_valid "$candidate" >/dev/null 2>&1 || {
      HC_PORTABLE_HOOK_STATE="corrupt"
      return 1
    }
    candidate_checkout="$(jq -r '.checkout_id' "$candidate")" || return 1
    candidate_worktree="$(jq -r '.worktree_id' "$candidate")" || return 1
    [ "$candidate_checkout" = "$checkout_id" ] &&
      hc_portable_owner_path_is_safe "$home" "$candidate" "$candidate_checkout" "$candidate_worktree" || {
        HC_PORTABLE_HOOK_STATE="corrupt"
        return 1
      }
    # NOT `.git_hooks.enabled // empty`: jq's `//` treats `false` as absent, so a
    # non-hook-owning worktree -- the exact case this scan exists to bless --
    # collapsed to empty and fell through to `corrupt`. Every secondary worktree
    # in a multi-worktree checkout reported a phantom ownership error.
    candidate_enabled="$(hc_json_bool "$(jq -c '.git_hooks // {}' "$candidate")" enabled)" || return 1
    case "$candidate_enabled" in
      false) continue ;;
      true) ;;
      *) HC_PORTABLE_HOOK_STATE="corrupt"; return 1 ;;
    esac
    jq -e --arg release "$release" --arg common "$common" --arg block_hash "$block_hash" '
      .release == $release
      and .exclude.git_common_dir == $common
      and .exclude.managed_block_sha256 == $block_hash
      and .exclude.managed_by_attachment == true
    ' "$candidate" >/dev/null 2>&1 || {
      HC_PORTABLE_HOOK_STATE="conflict"
      return 1
    }
    _hc_portable_verify_secondary_owner_artifacts "$candidate" "$home" || {
      HC_PORTABLE_HOOK_STATE="conflict"
      return 1
    }
    hook_authority="$(_attachment_verify_adoption_hooks "$home" "$candidate")" || {
      HC_PORTABLE_HOOK_STATE="conflict"
      return 1
    }
    case "$hook_authority" in
      managed|operator-owned) ;;
      *) HC_PORTABLE_HOOK_STATE="corrupt"; return 1 ;;
    esac
    hook_owner_count=$((hook_owner_count + 1))
  done
  [ "$hook_owner_count" -eq 1 ] || {
    HC_PORTABLE_HOOK_STATE="missing"
    return 1
  }
  # shellcheck disable=SC2034  # Out-parameter: doctor reads it after this check returns.
  HC_PORTABLE_HOOK_STATE="shared"
  return 0
}

# Report active Git configuration drift separately from dispatcher-state
# integrity. Package installers can replace core.hooksPath without touching the
# managed dispatcher bytes, so checking only the state directory leaves the
# operator without the concrete ownership failure or policy remedy.
HC_PORTABLE_HOOKS_AUTHORITY=""
hc_portable_hooks_path() {
  local home="$1" root="$2" checkout_id="$3" owner="$4" expected authority status enabled current sibling
  local current_display root_display expected_display cause="" drifted=false
  HC_PORTABLE_HOOKS_AUTHORITY=""
  expected="$home/state/git-hooks/$checkout_id"
  expected_display="$(hc_diagnostic_escape "$expected")" || return "$HC_ERROR"
  enabled="$(jq -r '.git_hooks.enabled // false' "$owner" 2>/dev/null)" || enabled=""
  authority="$(_attachment_hooks_authority "$home" "$owner")"
  status=$?
  # Attach records a linked worktree as {"enabled":false}: the hook-owning
  # worktree's dispatcher serves the whole checkout, so its loss is drift here
  # too, not an operator's choice. Managed is what hookspath-check.sh, which
  # session start uses, calls managed: a sibling record or the dispatcher.
  if [ "$enabled" != true ]; then
    if [ -d "$expected" ] && [ ! -L "$expected" ]; then
      enabled=true
    else
      for sibling in "$home/state/attachments/$checkout_id/"*.json; do
        [ -f "$sibling" ] && [ ! -L "$sibling" ] || continue
        jq -e '.git_hooks.enabled == true and (.git_hooks.managed_hooks_path // "") != ""' "$sibling" >/dev/null 2>&1 || continue
        enabled=true
        break
      done
    fi
  fi
  if [ "$enabled" = true ]; then
    if [ "$status" -eq 3 ] || { [ "$status" -eq 0 ] && [ "$authority" = operator-owned ]; }; then
      drifted=true
    fi
  fi
  if [ "$drifted" = true ]; then
    if current="$(_attachment_hooks_current_path "$root" 2>/dev/null)"; then
      [ -n "$current" ] || current='<unset>'
    else
      if [ "$?" -eq 3 ]; then
        root_display="$(hc_diagnostic_escape "$root")" || return "$HC_ERROR"
        printf 'git hook authority: multiple local core.hooksPath values in %s; the Trellis managed dispatcher is %s — restore with: git config --replace-all core.hooksPath %s\n' \
          "$root_display" "$expected_display" "$expected_display"
        return "$HC_ERROR"
      fi
      current='<unavailable>'
    fi
    current_display="$(hc_diagnostic_escape "$current")" || return "$HC_ERROR"
    root_display="$(hc_diagnostic_escape "$root")" || return "$HC_ERROR"
    if [ "$current" = .husky/_ ]; then
      cause=' (likely cause: Husky prepare after a package install)'
    fi
    printf '%s\n' "git hook authority: core.hooksPath is $current_display in $root_display; the Trellis managed dispatcher is $expected_display; run trellis doctor --fix, which repairs it only when it is safe$cause"
    return "$HC_ERROR"
  fi
  if [ "$status" -ne 0 ]; then
    case "$status" in
      4)
        echo "git hook authority: could not read exactly one local core.hooksPath; expected the Trellis managed dispatcher at $expected_display — no repair was attempted"
        ;;
      *)
        echo "git hook authority: core.hooksPath differs from the Trellis managed dispatcher at $expected_display — the portable dispatcher must own core.hooksPath; .husky/ never carries Trellis hooks; no repair was attempted"
        ;;
    esac
    return "$HC_ERROR"
  fi
  case "$authority" in
    managed)
      # shellcheck disable=SC2034  # Out-parameter: doctor reads it after this check returns.
      HC_PORTABLE_HOOKS_AUTHORITY="$authority"
      echo "git hook authority: core.hooksPath matches the Trellis managed dispatcher at $expected_display"
      return "$HC_OK"
      ;;
    operator-owned)
      # shellcheck disable=SC2034  # Out-parameter: doctor reads it after this check returns.
      HC_PORTABLE_HOOKS_AUTHORITY="$authority"
      echo "git hook authority: operator-owned; the recorded operator core.hooksPath remains active — no repair was attempted"
      return "$HC_INFO"
      ;;
    *)
      echo "git hook authority: could not classify core.hooksPath authority — no repair was attempted"
      return "$HC_ERROR"
      ;;
  esac
}

# --- spec 055 R4.6: narrow core.hooksPath repair ------------------------------
#
# `trellis doctor --fix` repairs exactly one drift: husky's `prepare` replaced
# the managed dispatcher with `.husky/_`. It writes the recorded managed path
# only when every preflight condition holds, under the checkout lock that attach
# and detach take (which serializes it against Trellis writers, not husky), and
# re-reads before claiming success. A refusal changes nothing, prints no bare
# `git config` command, and names the failed condition, the worktree and its
# remedy. The re-read detects interference up to that point only.

# hc_hooks_path_restore <root> <prior> <prior-set>
# Put core.hooksPath back to exactly what preflight read. A null prior
# (prior-set=false) means "unset", never an empty string.
hc_hooks_path_restore() {
  local root="$1" prior="$2" prior_set="$3" rc
  if [ "$prior_set" = true ]; then
    git -C "$root" config --local core.hooksPath "$prior"
    return $?
  fi
  git -C "$root" config --local --unset-all core.hooksPath
  rc=$?
  # 5: nothing to unset, which is the state being restored.
  [ "$rc" -eq 0 ] || [ "$rc" -eq 5 ]
}

# _hc_hooks_path_read <root>: every local core.hooksPath value, one per line, in
# HC_HOOKS_PATH_VALUES; returns git's status (1: unset). The sentinel keeps a
# trailing empty value, which git honours as the last one and which command
# substitution would otherwise strip.
HC_HOOKS_PATH_VALUES=""
_hc_hooks_path_read() {
  local out rc
  out="$(git -C "$1" config --local --get-all core.hooksPath 2>/dev/null && printf .)"
  rc=$?
  out="${out%.}"
  HC_HOOKS_PATH_VALUES="${out%$'\n'}"
  return "$rc"
}

# True when .husky/ holds a git hook file outside husky's own `_/` runner dir.
_hc_husky_has_project_hooks() {
  local dir="$1/.husky" entry base
  [ -d "$dir" ] || return 1
  for entry in "$dir"/* "$dir"/.[!.]*; do
    [ -f "$entry" ] || [ -L "$entry" ] || continue
    base="${entry##*/}"
    case "$base" in
      pre-push|post-checkout) return 0 ;;
    esac
    _attachment_hooks_is_passthrough_name "$base" && return 0
  done
  return 1
}

_hc_hooks_path_refuse() {
  printf 'core.hooksPath repair refused in %s: %s; remedy: %s; nothing was changed\n' \
    "$(hc_diagnostic_escape "$1")" "$2" "$3"
  return 1
}

# Every worktree `git worktree list` knows must be an attached Trellis worktree:
# the core.hooksPath being repaired lives in the config every one of them
# shares. Attach enables hooks only on the worktree that owns the shared
# exclude block and records every linked worktree as {"enabled":false}, so
# exactly one record has hooks enabled with this managed path and every other
# attached worktree has a valid disabled record. Unattached siblings stay gated
# by the restored dispatcher until sync; they do not block repair. Leaves every
# owner record, one per line in list
# order, in HC_HOOKS_PATH_OWNERS; the enabled one in HC_HOOKS_PATH_ENABLED; the
# disabled ones in HC_HOOKS_PATH_DISABLED as "<sha256> <path>" lines.
HC_HOOKS_PATH_OWNERS=""
HC_HOOKS_PATH_ENABLED=""
HC_HOOKS_PATH_DISABLED=""
_hc_hooks_path_worktrees_ok() {
  local home="$1" root="$2" checkout="$3" managed="$4" line path="" prunable=false wroot wid wowner
  local list enabled enabled_roots="" enabled_root="" enabled_wid="" count=0 sum
  local remedy='detach every worktree of the checkout, then attach the owning worktree first'
  HC_HOOKS_PATH_OWNERS=""
  HC_HOOKS_PATH_ENABLED=""
  HC_HOOKS_PATH_DISABLED=""
  list="$(git -C "$root" worktree list --porcelain 2>/dev/null)" ||
    _hc_hooks_path_refuse "$root" 'git could not list the worktrees of this checkout' 'repair the repository, then run trellis doctor --fix again' || return 1
  while IFS= read -r line || [ -n "$path" ]; do
    case "$line" in
      'worktree '*) path="${line#worktree }"; prunable=false; continue ;;
      prunable*) prunable=true; continue ;;
      '') ;;
      *) continue ;;
    esac
    [ -n "$path" ] || continue
    if [ "$prunable" = true ] || [ ! -d "$path" ]; then
      _hc_hooks_path_refuse "$root" "worktree $(hc_diagnostic_escape "$path") is prunable" 'git worktree prune'
      return 1
    fi
    wroot="$(CDPATH='' cd -P "$path" && pwd -P)" || return 1
    wid="$(hc_portable_sha256_text "$wroot")" || return 1
    wowner="$home/state/attachments/$checkout/$wid.json"
    if [ ! -e "$wowner" ] && [ ! -L "$wowner" ]; then
      printf 'worktree %s is not attached; its pushes are refused by the managed dispatcher until synced: trellis worktree sync %s\n' \
        "$(hc_diagnostic_escape "$wroot")" "$(hc_diagnostic_escape "$wroot")"
      path=""
      continue
    fi
    if [ ! -f "$wowner" ] || [ -L "$wowner" ]; then
      _hc_hooks_path_refuse "$root" "worktree $(hc_diagnostic_escape "$wroot") has an owner record that is a symlink or not a regular file" "$remedy"
      return 1
    fi
    enabled="$(jq -r '.git_hooks.enabled // false' "$wowner" 2>/dev/null)" || enabled=""
    if [ "$enabled" = true ]; then
      if [ "$(jq -r '.git_hooks.managed_hooks_path // empty' "$wowner" 2>/dev/null)" != "$managed" ]; then
        _hc_hooks_path_refuse "$root" "worktree $(hc_diagnostic_escape "$wroot") has Trellis git hooks enabled with another managed path" "$remedy"
        return 1
      fi
      count=$((count + 1))
      enabled_roots="${enabled_roots:+$enabled_roots, }$(hc_diagnostic_escape "$wroot")"
      enabled_root="$wroot"
      enabled_wid="$wid"
      HC_HOOKS_PATH_ENABLED="$wowner"
    elif [ "$enabled" = false ] && _attachment_owner_json_valid "$wowner" >/dev/null 2>&1; then
      sum="$(_attachment_hash "$wowner")" || return 1
      HC_HOOKS_PATH_DISABLED="$HC_HOOKS_PATH_DISABLED$sum $wowner
"
    else
      _hc_hooks_path_refuse "$root" "worktree $(hc_diagnostic_escape "$wroot") has an owner record that is neither hooks-enabled nor a valid record with Trellis git hooks disabled" "$remedy"
      return 1
    fi
    HC_HOOKS_PATH_OWNERS="$HC_HOOKS_PATH_OWNERS$wowner
"
    path=""
  done <<EOF
$list

EOF
  if [ "$count" -ne 1 ]; then
    if [ "$count" -eq 0 ]; then
      _hc_hooks_path_refuse "$root" 'no worktree of this checkout has an owner record with Trellis git hooks enabled' "$remedy"
    else
      _hc_hooks_path_refuse "$root" "more than one worktree of this checkout has Trellis git hooks enabled ($enabled_roots)" "$remedy"
    fi
    return 1
  fi
  # The one enabled record must be the exclude-owning worktree's, bound to it.
  if [ "$(jq -r --arg checkout "$checkout" --arg wid "$enabled_wid" \
       '.checkout_id == $checkout and .worktree_id == $wid and .exclude.managed_by_attachment == true' \
       "$HC_HOOKS_PATH_ENABLED" 2>/dev/null)" != true ]; then
    _hc_hooks_path_refuse "$root" "worktree $(hc_diagnostic_escape "$enabled_root") has Trellis git hooks enabled but its owner record is not bound to that worktree or does not own the shared exclude block" "$remedy"
    return 1
  fi
  return 0
}

# hc_hooks_path_fix_needed <owner> <root>: prints "drift" when hooks are enabled
# and the local core.hooksPath is not exactly the recorded managed path.
hc_hooks_path_fix_needed() {
  local owner="$1" root="$2" managed values
  [ "$(jq -r '.git_hooks.enabled // false' "$owner" 2>/dev/null)" = true ] || return 0
  managed="$(jq -r '.git_hooks.managed_hooks_path // empty' "$owner" 2>/dev/null)" || return 0
  _hc_hooks_path_read "$root"
  values="$HC_HOOKS_PATH_VALUES"
  [ -n "$managed" ] && [ "$values" = "$managed" ] || printf 'drift\n'
}

# --- spec 055 R4.6a: `trellis doctor --fix --adopt-husky` ---------------------
#
# Adopts husky's `.husky/_` as the recorded previous hooks path, so the managed
# dispatcher chains to husky's hooks, then lets R4.6 restore core.hooksPath.
# The write set is every file strict verification ties to that previous path:
# one passthrough shim per passthrough-eligible hook name in `.husky/_/`, the
# hooks-enabled owner record, and the previous-hooks-path sidecar every
# worktree of the checkout shares. Default hooks dir shims, which a null
# previous calls for, are removed first: once core.hooksPath names .husky/_,
# git no longer runs that dir. Linked worktrees' {"enabled":false} records
# cannot carry a previous path, so they are validated and never written.
# Shims come from this process's generator, which is the one every verifier
# uses, so the preflight requires the active CLI release to be the release the
# records name. The set is written shims, then record, then sidecar, and rolled
# back in reverse on any failure, including a failure of the R4.6 repair that
# follows it.

HC_ADOPT_NAMES=""
HC_ADOPT_BACKUP=""
HC_ADOPT_CREATED=""
HC_ADOPT_DEFAULTS=""
HC_ADOPT_REMOVED=""

# All records name one release, that release is the active CLI release, and its
# installed payload verifies.
_hc_adopt_husky_release_preflight() {
  local home="$1" root="$2" o r release="" releases="" active root_display
  root_display="$(hc_diagnostic_escape "$root")"
  while IFS= read -r o; do
    [ -n "$o" ] || continue
    r="$(jq -r '.release // empty' "$o" 2>/dev/null)" || r=""
    case " $releases " in *" ${r:-<none>} "*) ;; *) releases="${releases:+$releases }${r:-<none>}" ;; esac
    [ -n "$release" ] || release="$r"
  done <<EOF
$HC_HOOKS_PATH_OWNERS
EOF
  case "$releases" in
    *' '*|''|'<none>')
      _hc_hooks_path_refuse "$root" "the owner records of this checkout name more than one release ($(hc_diagnostic_escape "$releases"))" \
        'trellis release adopt so every worktree of this checkout records one release, then run trellis doctor --fix --adopt-husky again'
      return 1
      ;;
  esac
  active="$(jq -r '.active_cli_release // empty' "$home/config.json" 2>/dev/null)" || active=""
  if [ "$active" != "$release" ]; then
    _hc_hooks_path_refuse "$root" "the active CLI release $(hc_diagnostic_escape "${active:-<unset>}") differs from the recorded release $(hc_diagnostic_escape "$release"), and every verifier builds passthrough shims with the active CLI's generator" \
      "trellis configure --release $(hc_diagnostic_escape "$release"), or detach and attach $root_display at $(hc_diagnostic_escape "${active:-<unset>}")"
    return 1
  fi
  if ! TRELLIS_HOME="$home" release_store_verify "$release" >/dev/null 2>&1; then
    _hc_hooks_path_refuse "$root" "the recorded release $(hc_diagnostic_escape "$release") payload is missing or its manifest does not verify" \
      "trellis release install $(hc_diagnostic_escape "$release"), then trellis release verify $(hc_diagnostic_escape "$release")"
    return 1
  fi
}

# The enabled record's previous is present and null, the shared sidecar is one
# empty line, and every passthrough-named entry in the managed dir is a default
# hooks dir shim, byte for byte at mode 700: any other entry is foreign.
_hc_adopt_husky_set_preflight() {
  local root="$1" managed="$2" o="$HC_HOOKS_PATH_ENABLED" entry base found="" stored
  HC_ADOPT_DEFAULTS=""
  if [ "$(jq -r '.git_hooks | has("previous_hooks_path") and .previous_hooks_path == null' "$o" 2>/dev/null)" != true ]; then
    _hc_hooks_path_refuse "$root" 'the hooks-enabled owner record does not record a null previous core.hooksPath; --adopt-husky adopts only over a null previous' \
      "detach and attach $(hc_diagnostic_escape "$root")"
    return 1
  fi
  if ! stored="$(_attachment_hooks_read_sidecar "$managed/previous-hooks-path" true)" || [ -n "$stored" ]; then
    _hc_hooks_path_refuse "$root" "the shared previous-hooks-path sidecar in $(hc_diagnostic_escape "$managed") is not one empty line" \
      'trellis release adopt (regenerates the managed hook state)'
    return 1
  fi
  for entry in "$managed"/?* "$managed"/.[!.]* "$managed"/..?*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    base="${entry##*/}"
    _attachment_hooks_is_passthrough_name "$base" || continue
    if _attachment_hooks_file_matches "$entry" "$(_attachment_hooks_default_passthrough_shim_body "$base")" 700 ||
       { [ "$base" = commit-msg ] && _attachment_hooks_legacy_commit_msg_shim_matches "$entry"; }; then
      HC_ADOPT_DEFAULTS="$HC_ADOPT_DEFAULTS$base
"
    else
      found="${found:+$found, }$(hc_diagnostic_escape "$base")"
    fi
  done
  if [ -n "$found" ]; then
    _hc_hooks_path_refuse "$root" "the managed dir $(hc_diagnostic_escape "$managed") already holds passthrough-named entries: $found" \
      'inspect them; Trellis will not overwrite an entry it did not create, and a detach and attach rebuilds the managed dir'
    return 1
  fi
  HC_ADOPT_NAMES="$(_attachment_hooks_expected_passthrough_names "$root" .husky/_)" || return 1
}

# Replace <path> atomically: a temp file in the same directory, then rename.
_hc_adopt_replace_file() {
  local path="$1" content="$2" mode="$3" tmp
  tmp="$(mktemp "$(dirname "$path")/.${path##*/}.XXXXXX")" || return 1
  if chmod "$mode" "$tmp" && printf '%s\n' "$content" > "$tmp" && mv -f "$tmp" "$path"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# Put back the original bytes and mode kept in <backup>, atomically.
_hc_adopt_restore_file() {
  local backup="$1" path="$2" tmp
  tmp="$(mktemp "$(dirname "$path")/.${path##*/}.XXXXXX")" || return 1
  if cp -p "$backup" "$tmp" && mv -f "$tmp" "$path"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# True when every linked worktree's disabled record still validates and holds
# the bytes the preflight hashed.
_hc_adopt_disabled_unchanged() {
  local sum o
  while IFS=' ' read -r sum o; do
    [ -n "$sum" ] || continue
    _attachment_owner_json_valid "$o" >/dev/null 2>&1 || return 1
    [ "$(_attachment_hash "$o")" = "$sum" ] || return 1
  done <<EOF
$HC_HOOKS_PATH_DISABLED
EOF
}

# Writes the set: shims, then the enabled record, then the sidecar; then strict
# verification of the enabled record, and every disabled record unchanged.
# Originals are kept in HC_ADOPT_BACKUP.
_hc_adopt_husky_commit() {
  local home="$1" root="$2" managed="$3" record="$HC_HOOKS_PATH_ENABLED" name tmp json
  HC_ADOPT_CREATED=""
  HC_ADOPT_REMOVED=""
  HC_ADOPT_BACKUP="$(mktemp -d "${TMPDIR:-/tmp}/trellis-adopt-husky.XXXXXX")" || return 1
  chmod 700 "$HC_ADOPT_BACKUP" || return 1
  cp -p "$managed/previous-hooks-path" "$HC_ADOPT_BACKUP/sidecar" || return 1
  cp -p "$record" "$HC_ADOPT_BACKUP/record" || return 1

  while IFS= read -r name; do
    [ -n "$name" ] || continue
    cp -p "$managed/$name" "$HC_ADOPT_BACKUP/default-$name" || return 1
    rm -f "$managed/$name" || return 1
    HC_ADOPT_REMOVED="$HC_ADOPT_REMOVED$name
"
  done <<EOF
$HC_ADOPT_DEFAULTS
EOF

  while IFS= read -r name; do
    [ -n "$name" ] || continue
    tmp="$(mktemp "$managed/.$name.XXXXXX")" || return 1
    if ! { chmod 700 "$tmp" &&
           printf '%s\n' "$(_attachment_hooks_passthrough_shim_body "$name")" > "$tmp" &&
           release_store_rename_no_clobber "$tmp" "$managed/$name" 2>/dev/null; }; then
      rm -f "$tmp"
      return 1
    fi
    HC_ADOPT_CREATED="$HC_ADOPT_CREATED$name
"
  done <<EOF
$HC_ADOPT_NAMES
EOF

  json="$(jq -cS '.git_hooks.previous_hooks_path = ".husky/_"' "$record")" || return 1
  _hc_adopt_replace_file "$record" "$json" "$(_attachment_mode "$HC_ADOPT_BACKUP/record")" || return 1

  # Test seam: a failure after the shims and the record, before the sidecar.
  [ "${DOCTOR_FIX_FAULT_PHASE:-}" != adopt-husky-before-sidecar ] || return 1
  _hc_adopt_replace_file "$managed/previous-hooks-path" ".husky/_" "$(_attachment_mode "$HC_ADOPT_BACKUP/sidecar")" || return 1

  # Test seam: husky adds a hook name between the preflight and the post-check.
  case "${DOCTOR_FIX_FAULT_PHASE:-}" in
    adopt-husky-new-hook)
      printf '#!/usr/bin/env sh\n. "$(dirname "$0")/h"\n' > "$root/.husky/_/sendemail-validate"
      chmod 755 "$root/.husky/_/sendemail-validate"
      ;;
  esac
  _attachment_hooks_state_owned_matches "$home" "$record" >/dev/null 2>&1 || return 1
  _hc_adopt_disabled_unchanged
}

# Reverse order: sidecar, record, every shim this repair created, then every
# default hooks dir shim it removed. Then re-verify that each is back to its
# original bytes and mode, each created shim is gone (or restored, where it
# replaced a default one), and every disabled record is unchanged. The backup is kept, and
# named, when that fails.
_hc_adopt_husky_rollback() {
  local managed="$1" record="$HC_HOOKS_PATH_ENABLED" name ok=true
  [ -n "$HC_ADOPT_BACKUP" ] || return 0
  # Every original is kept before the first write, so a missing backup is a
  # file this repair never wrote.
  if [ -f "$HC_ADOPT_BACKUP/sidecar" ]; then
    _hc_adopt_restore_file "$HC_ADOPT_BACKUP/sidecar" "$managed/previous-hooks-path" || ok=false
  fi
  if [ -f "$HC_ADOPT_BACKUP/record" ]; then
    _hc_adopt_restore_file "$HC_ADOPT_BACKUP/record" "$record" || ok=false
  fi
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    rm -f "$managed/$name" || ok=false
  done <<EOF
$HC_ADOPT_CREATED
EOF
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    _hc_adopt_restore_file "$HC_ADOPT_BACKUP/default-$name" "$managed/$name" || ok=false
  done <<EOF
$HC_ADOPT_REMOVED
EOF

  if [ -f "$HC_ADOPT_BACKUP/sidecar" ]; then
    cmp -s "$HC_ADOPT_BACKUP/sidecar" "$managed/previous-hooks-path" &&
      [ "$(_attachment_mode "$HC_ADOPT_BACKUP/sidecar")" = "$(_attachment_mode "$managed/previous-hooks-path")" ] || ok=false
  fi
  if [ -f "$HC_ADOPT_BACKUP/record" ]; then
    cmp -s "$HC_ADOPT_BACKUP/record" "$record" &&
      [ "$(_attachment_mode "$HC_ADOPT_BACKUP/record")" = "$(_attachment_mode "$record")" ] || ok=false
  fi
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    printf '%s' "$HC_ADOPT_REMOVED" | grep -Fxq -- "$name" && continue
    [ ! -e "$managed/$name" ] && [ ! -L "$managed/$name" ] || ok=false
  done <<EOF
$HC_ADOPT_CREATED
EOF
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    cmp -s "$HC_ADOPT_BACKUP/default-$name" "$managed/$name" &&
      [ "$(_attachment_mode "$HC_ADOPT_BACKUP/default-$name")" = "$(_attachment_mode "$managed/$name")" ] || ok=false
  done <<EOF
$HC_ADOPT_REMOVED
EOF
  _hc_adopt_disabled_unchanged || ok=false
  [ "$ok" = true ] || return 1
  rm -rf "$HC_ADOPT_BACKUP"
  HC_ADOPT_BACKUP=""
}

# Prints the rollback outcome after a failure; returns 2 when the set is back
# to its original bytes and modes, 3 when it is not.
_hc_adopt_husky_rollback_report() {
  local root_display="$1" managed="$2" cause="$3"
  if _hc_adopt_husky_rollback "$managed"; then
    printf 'husky adoption rolled back in %s after %s: the hooks-enabled owner record and the previous-hooks-path sidecar are restored to their original bytes and mode, every passthrough shim this repair created is removed, and every linked worktree record is unchanged\n' \
      "$root_display" "$cause"
    return 2
  fi
  printf 'husky adoption failed in %s after %s and its rollback did not verify; the original record and sidecar are kept in %s; remedy: restore them from there, then detach and attach every worktree of this checkout\n' \
    "$root_display" "$cause" "$(hc_diagnostic_escape "$HC_ADOPT_BACKUP")"
  return 3
}

# hc_hooks_path_fix <home> <root> <owner> <dry-run:true|false> [adopt-husky:true|false] [lock-held:true|false]
# Returns 0 repaired (or, under dry-run, planned), 1 refused with nothing
# changed, 2 failed after the write and restored, 3 failed after the write and
# not restored, 4 nothing to repair. Prints one line per outcome. lock-held
# true means the caller already holds this checkout's lock (the attach
# post-job, which decides contention itself rather than reporting a refusal).
hc_hooks_path_fix() {
  local home="$1" root="$2" owner="$3" dry_run="${4:-false}" adopt="${5:-false}" held="${6:-false}" enabled managed values rc identity checkout common
  enabled="$(jq -r '.git_hooks.enabled // false' "$owner" 2>/dev/null)" || return 4
  [ "$enabled" = true ] || return 4
  managed="$(jq -r '.git_hooks.managed_hooks_path // empty' "$owner" 2>/dev/null)" || return 4
  [ -n "$managed" ] || return 4
  _hc_hooks_path_read "$root"
  rc=$?
  values="$HC_HOOKS_PATH_VALUES"
  [ "$rc" -ne 0 ] || [ "$values" != "$managed" ] || return 4
  identity="$(local_registry_identity_for_root "$root" 2>/dev/null)" ||
    { _hc_hooks_path_refuse "$root" 'the checkout identity could not be read' 'run trellis doctor and resolve the identity row first'; return 1; }
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || return 1
  common="$(printf '%s\n' "$identity" | jq -r '.git_common_dir')" || return 1
  if [ "$held" = true ]; then
    _hc_hooks_path_fix_locked "$home" "$root" "$owner" "$dry_run" "$checkout" "$managed" "$adopt"
    return "$?"
  fi
  attachment_checkout_lock_reclaim "$home" "$checkout" "$common" >/dev/null 2>&1
  if ! attachment_checkout_lock_acquire "$home" "$checkout" "$common" >/dev/null 2>&1; then
    _hc_hooks_path_refuse "$root" 'another Trellis writer holds the checkout lock' 'let it finish, then run trellis doctor --fix again'
    return 1
  fi
  _hc_hooks_path_fix_locked "$home" "$root" "$owner" "$dry_run" "$checkout" "$managed" "$adopt"
  rc=$?
  _attachment_checkout_lock_release >/dev/null 2>&1
  return "$rc"
}

_hc_hooks_path_fix_locked() {
  local home="$1" root="$2" owner="$3" dry_run="$4" checkout="$5" managed="$6" adopt="${7:-false}"
  local values rc count previous root_display adopting=false linked shims
  root_display="$(hc_diagnostic_escape "$root")"
  _hc_hooks_path_worktrees_ok "$home" "$root" "$checkout" "$managed" || return 1

  _hc_hooks_path_read "$root"
  rc=$?
  values="$HC_HOOKS_PATH_VALUES"
  count=0
  [ "$rc" -ne 0 ] || count="$(printf '%s\n' "$values" | wc -l | tr -d ' ')"
  if [ "$count" -ne 1 ] || [ "$values" != ".husky/_" ]; then
    _hc_hooks_path_refuse "$root" 'the local core.hooksPath is not exactly one value equal to .husky/_' \
      "inspect it with git -C $root_display config --show-origin --get-all core.hooksPath; Trellis will not overwrite a value it did not record"
    return 1
  fi

  previous="$(jq -r '.git_hooks.previous_hooks_path // empty' "$owner" 2>/dev/null)" || return 1
  if [ "$adopt" = true ] && [ "$previous" != ".husky/_" ]; then
    if [ -n "$previous" ]; then
      _hc_hooks_path_refuse "$root" "the recorded previous core.hooksPath is $(hc_diagnostic_escape "$previous"), not null; --adopt-husky adopts only over a null previous" \
        "detach and attach $root_display"
      return 1
    fi
    _hc_adopt_husky_release_preflight "$home" "$root" || return 1
    _hc_adopt_husky_set_preflight "$root" "$managed" || return 1
    adopting=true
  fi

  if ! _attachment_hooks_state_matches "$home" "$owner" >/dev/null 2>&1; then
    _hc_hooks_path_refuse "$root" 'the managed dispatcher does not verify' 'trellis release adopt (regenerates the dispatcher)'
    return 1
  fi

  if [ "$adopting" = false ] && [ "$previous" != ".husky/_" ] &&
     { [ -n "$previous" ] || _hc_husky_has_project_hooks "$root"; }; then
    _hc_hooks_path_refuse "$root" 'the recorded previous core.hooksPath is not .husky/_ and .husky/ holds project hooks that would stop running' \
      'trellis doctor --fix --adopt-husky'
    return 1
  fi

  linked="$(printf '%s' "$HC_HOOKS_PATH_DISABLED" | grep -c .)"
  shims="$(printf '%s' "$HC_ADOPT_NAMES" | grep -c .)"
  if [ "$dry_run" = true ]; then
    [ "$adopting" = false ] ||
      printf 'husky adoption planned in %s: .husky/_ as the previous hooks path in the hooks-enabled owner record and the shared sidecar, with %s passthrough shim(s); %s linked worktree record(s) left unchanged (dry run; nothing was changed)\n' \
        "$root_display" "$shims" "$linked"
    printf 'core.hooksPath repair planned in %s: .husky/_ -> %s (dry run; nothing was changed)\n' \
      "$root_display" "$(hc_diagnostic_escape "$managed")"
    return 0
  fi

  if [ "$adopting" = true ]; then
    _hc_adopt_husky_commit "$home" "$root" "$managed" ||
      { _hc_adopt_husky_rollback_report "$root_display" "$managed" 'a failed write or post-check'; return $?; }
  fi
  _hc_hooks_path_write_verified "$home" "$root" "$owner" "$managed"
  rc=$?
  if [ "$adopting" = true ]; then
    if [ "$rc" -eq 0 ]; then
      rm -rf "$HC_ADOPT_BACKUP"
      printf 'husky adopted in %s: .husky/_ is the previous hooks path in the hooks-enabled owner record and the shared sidecar; %s passthrough shim(s) created; %s linked worktree record(s) unchanged\n' \
        "$root_display" "$shims" "$linked"
      return 0
    fi
    _hc_adopt_husky_rollback_report "$root_display" "$managed" 'the core.hooksPath repair failed' || [ "$?" -eq 2 ] || rc=3
    [ "$rc" -ne 1 ] || rc=2
  fi
  return "$rc"
}

# The R4.6 write, its re-read and re-verification, and its own restore.
_hc_hooks_path_write_verified() {
  local home="$1" root="$2" owner="$3" managed="$4" values rc root_display observed
  root_display="$(hc_diagnostic_escape "$root")"
  git -C "$root" config --local core.hooksPath "$managed" || {
    printf 'core.hooksPath repair could not write in %s; nothing was changed\n' "$root_display"
    return 1
  }
  # Test seam: interference between the write and the re-read.
  case "${DOCTOR_FIX_FAULT_PHASE:-}" in
    hooks-path-second-value) git -C "$root" config --local --add core.hooksPath /trellis-fault/second-value ;;
    hooks-path-invalidate-dispatcher) printf '#\n' >> "$managed/pre-push" ;;
    hooks-path-unset) git -C "$root" config --local --unset-all core.hooksPath ;;
  esac

  _hc_hooks_path_read "$root"
  rc=$?
  values="$HC_HOOKS_PATH_VALUES"
  if [ "$rc" -eq 0 ] && [ "$values" = "$managed" ]; then
    # Test seam: the re-verification fails with the state left intact.
    if [ "${DOCTOR_FIX_FAULT_PHASE:-}" != hooks-path-reverify-fails ] &&
       _attachment_hooks_state_matches "$home" "$owner" >/dev/null 2>&1; then
      printf 'core.hooksPath repaired in %s: .husky/_ -> %s\n' "$root_display" "$(hc_diagnostic_escape "$managed")"
      return 0
    fi
    # Still exactly the value this repair wrote: put back what preflight read.
    if hc_hooks_path_restore "$root" ".husky/_" true; then
      printf 'core.hooksPath repair failed: the managed dispatcher no longer verifies in %s; restored .husky/_; remedy: trellis release adopt\n' "$root_display"
      return 2
    fi
    printf 'core.hooksPath repair failed in %s and the restore of .husky/_ failed; inspect it with git -C %s config --show-origin --get-all core.hooksPath\n' \
      "$root_display" "$root_display"
    return 3
  fi
  observed=""
  [ "$rc" -ne 0 ] ||
    observed="$(printf '%s\n' "$values" | while IFS= read -r v; do hc_diagnostic_escape "$v"; printf ' '; done)"
  printf 'core.hooksPath changed during the repair in %s; observed values: %s; nothing was restored because they are not the value this repair wrote\n' \
    "$root_display" "${observed:-<unset>}"
  return 3
}

# Spec 055 R2.7: a record holding a control-only toolchain makes the managed
# pre-push refuse every push from its worktree. WARN with the refresh remedy;
# otherwise stay silent (HC_OK, no text). An unreadable record is reported by
# the ownership rows, not here.
hc_portable_toolchain_provenance() {
  local root="$1" owner="$2" joined="" root_display
  joined="$(jq -er 'if (.toolchain_path | type) == "array" then .toolchain_path | join(":") else empty end' \
    "$owner" 2>/dev/null)" || return "$HC_OK"
  trellis_toolchain_control_only "$joined" || return "$HC_OK"
  root_display="$(hc_diagnostic_escape "$root")" || return "$HC_ERROR"
  echo "toolchain provenance: the recorded toolchain is the sanitized control PATH, so every push from this worktree is refused; run trellis attach --refresh-toolchain $root_display"
  return "$HC_WARN"
}

# Spec 1.3.11: the gate payload runs with the recorded toolchain PATH, so a
# docker reachable in the caller's shell is unreachable inside hooks when its
# directory is absent from the record. WARN naming the caller directory with
# the refresh remedy; otherwise stay silent (HC_OK, no text). An unreadable
# record is reported by the ownership rows, not here.
hc_portable_docker_toolchain() {
  local root="$1" owner="$2" caller_docker="" caller_dir="" actual="" recorded="" entry="" root_display
  caller_docker="$(command -v docker 2>/dev/null)" || caller_docker=""
  [ -n "$caller_docker" ] || return "$HC_OK"
  case "$caller_docker" in /*) ;; *) return "$HC_OK" ;; esac
  caller_dir="$(dirname "$caller_docker")" || return "$HC_OK"
  actual="$(CDPATH='' cd "$caller_dir" 2>/dev/null && pwd -P)" || actual="$caller_dir"
  recorded="$(jq -r '.toolchain_path[]? // empty' "$owner" 2>/dev/null)" || return "$HC_OK"
  [ -n "$recorded" ] || return "$HC_OK"
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    if [ "$entry" = "$actual" ]; then
      return "$HC_OK"
    fi
  done <<< "$recorded"
  root_display="$(hc_diagnostic_escape "$root")" || return "$HC_ERROR"
  echo "docker-not-on-recorded-toolchain: docker resolves at $caller_docker on the caller PATH, but its directory $actual is not in the recorded toolchain PATH for $root_display, so the gate cannot reach docker; run trellis attach --refresh-toolchain $root_display"
  return "$HC_WARN"
}

# Spec 1.3.11 / Spec 067 P1d-3 (T14): the shared diff-base resolver derives its
# base from the policy branch, else the remote default. Resolution follows
# default_branch_ref in
# core-rules/{githooks,husky}/pre-push (refs/remotes/origin/HEAD, then
# origin/main, then origin/master), except that the declared policy
# template.branch is tried first, as db_defbranch does in diff-base.sh.
# WARN when the checkout has an origin remote but nothing resolves
# (remote-default-unresolved). INFO (not WARN) when origin/HEAD differs from
# policy template.branch (remote-default-not-protected): it blocks nothing.
# Silent otherwise, and silent whenever git cannot answer, which the
# ownership rows already report.
hc_portable_remote_default() {
  local root="$1" head_target="" candidate="" resolved="" toplevel="" policy="" f head_branch="" missing_refs=""
  git -C "$root" config --get remote.origin.url >/dev/null 2>&1 || return "$HC_OK"

  toplevel="$(git -C "$root" rev-parse --show-toplevel 2>/dev/null)" || toplevel="$root"
  if [ -n "${DB_POLICY_OVERRIDE:-}" ]; then
    policy="$DB_POLICY_OVERRIDE"
  elif command -v jq >/dev/null 2>&1; then
    for f in "$toplevel/.trellis.json" "$toplevel/.trellis.config.json" "$root/.trellis.json" "$root/.trellis.config.json"; do
      [ -f "$f" ] || continue
      policy="$(jq -r '.template.branch // empty' "$f" 2>/dev/null)" || continue
      [ -n "$policy" ] && break
    done
    if [ -z "$policy" ] && [ -n "${TRELLIS_ROOT:-}" ] && [ -f "$TRELLIS_ROOT/trellis.config.json" ]; then
      policy="$(jq -r '.template.branch // empty' "$TRELLIS_ROOT/trellis.config.json" 2>/dev/null)" || policy=""
    fi
  fi
  policy="${policy:-main}"
  policy="${policy#refs/heads/}"
  policy="${policy#refs/remotes/origin/}"

  if head_target=$(git -C "$root" symbolic-ref -q refs/remotes/origin/HEAD 2>/dev/null) && [ -n "$head_target" ]; then
    if git -C "$root" rev-parse -q --verify "$head_target^{commit}" >/dev/null 2>&1; then
      resolved="$head_target"
    fi
  fi

  if [ -n "$resolved" ]; then
    head_branch="${resolved#refs/remotes/origin/}"
    head_branch="${head_branch#refs/heads/}"
    if [ "$head_branch" != "$policy" ]; then
      echo "remote-default-not-protected: origin/HEAD resolves to $resolved, which differs from policy template.branch '$policy'; the shared diff-base resolver prefers the policy branch — remedy: git remote set-head origin $policy"
      return "$HC_INFO"
    fi
    return "$HC_OK"
  fi

  for candidate in "$policy" main master; do
    if git -C "$root" rev-parse -q --verify "refs/remotes/origin/$candidate^0" >/dev/null 2>&1; then
      return "$HC_OK"
    fi
  done

  missing_refs="refs/remotes/origin/HEAD, origin/main and origin/master"
  if [ "$policy" != main ] && [ "$policy" != master ]; then
    missing_refs="refs/remotes/origin/HEAD, origin/$policy, origin/main and origin/master"
  fi
  echo "remote-default-unresolved: no remote default resolves for origin ($missing_refs are all missing); the pre-push gate cannot derive a base — remedy: git remote set-head origin -a"
  return "$HC_WARN"
}

# Spec 055 R2.7: caller-PATH forwarding lives in the launcher, which `configure`
# never replaces once one differs. WARN when the installed launcher is not
# byte-identical to the active release's scripts/trellis-launcher.sh; otherwise
# stay silent. A missing active release is reported by the machine rows.
hc_launcher_currency() {
  local user_home="$1" home="$2" installed release release_path payload_launcher native_manifest result rc pin_lines pinned=0
  local deps target version digest launcher_digest extra platform launcher_dir launcher_policy
  installed="$user_home/.local/bin/trellis"
  # A nonempty or duplicated bootstrap pin is an expected native installation.
  # A broken config/release cannot silently turn it into a legacy OK.
  if [ -f "$installed" ]; then
    pin_lines=$(grep '^launcher_native_entry=' "$installed" 2>/dev/null) || pin_lines=""
    [ -z "$pin_lines" ] || [ "$pin_lines" = "launcher_native_entry=''" ] || pinned=1
  fi
  release="$(jq -r '.active_cli_release // empty' "$home/config.json" 2>/dev/null)" || release=""
  if [ -z "$release" ]; then
    [ "$pinned" = 0 ] && return "$HC_OK"
    echo "launcher currency: native bootstrap has no valid active release"
    return "$HC_ERROR"
  fi
  if _hc_doctor_release_verified_readonly "$home" "$release"; then
    release_path="$(_hc_release_path_for_home "$home" "$release")" || release_path=""
  else
    release_path="$(TRELLIS_HOME="$home" release_store_locate "$release" 2>/dev/null)" || release_path=""
  fi
  if [ -z "$release_path" ]; then
    [ "$pinned" = 0 ] && return "$HC_OK"
    echo "launcher currency: native bootstrap release could not be verified"
    return "$HC_ERROR"
  fi
  payload_launcher="$release_path/payload/scripts/trellis-launcher.sh"
  native_manifest="$release_path/payload/core-rules/native/artifacts.json"
  if [ ! -f "$native_manifest" ] && [ "$pinned" = 1 ]; then
    echo "launcher currency: native bootstrap has no release manifest"
    return "$HC_ERROR"
  fi
  if [ -f "$native_manifest" ]; then
    # The verified source template contains blank pin slots; compare the
    # installed launcher against the *rendered* bytes, not that raw template.
    # Read the companion through a private no-follow descriptor chain and
    # hash its bytes; codesign alone is not tamper evidence (F6). Resolve the
    # launcher's physical directory only after confirming this host has an
    # asset; legacy-only hosts may not have an installed launcher directory.
    launcher_policy=$(trellis_home_launcher_directory_policy_python) || {
      echo "launcher currency: shared launcher directory policy is unavailable"
      return "$HC_ERROR"
    }
    result=$( { printf '%s\n' "$launcher_policy"; /bin/cat <<'PY'
import hashlib, json, os, platform, re, stat, sys
home, installed, source, manifest, release = sys.argv[1:]
def require(ok, why):
    if not ok: raise ValueError(why)
def identity(s):
    return (s.st_dev,s.st_ino,s.st_mode,s.st_uid,s.st_nlink,s.st_size,s.st_mtime_ns,s.st_ctime_ns)
def read_fd(fd):
    before=os.fstat(fd); chunks=[]
    while True:
        data=os.read(fd,65536)
        if not data: break
        chunks.append(data)
    require(identity(before)==identity(os.fstat(fd)), 'file changed while reading')
    return b''.join(chunks), before
def pairs(values):
    d={}
    for k,v in values:
        require(k not in d, 'duplicate manifest key'); d[k]=v
    return d
try:
    with open(manifest,'rb') as f: d=json.load(f,object_pairs_hook=pairs)
    target={('Darwin','arm64'):'aarch64-apple-darwin',('Linux','x86_64'):'x86_64-unknown-linux-musl',('Linux','aarch64'):'aarch64-unknown-linux-musl'}.get((platform.system(),platform.machine()))
    require(isinstance(d,dict) and isinstance(d.get('assets'),dict), 'invalid native manifest')
    if target not in d['assets']: raise SystemExit(10)
    a=d['assets'][target]; version=d.get('version'); digest=a.get('sha256')
    require(version==release and re.fullmatch(r'[0-9A-Za-z.+-]+',version or '') and not version.startswith('.'), 'native release mismatch')
    require(isinstance(digest,str) and re.fullmatch('[0-9a-f]{64}',digest), 'invalid companion digest')
    require(a.get('path')==target+'/trellis-hooks' and type(a.get('size')) is int, 'invalid companion metadata')
    home=os.path.realpath(home)
    fd=os.open(home,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
    try:
        for part in ('bin','native',version,target,digest):
            child=os.open(part,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW,dir_fd=fd)
            os.close(fd); fd=child; s=os.fstat(fd)
            require(s.st_uid==os.getuid() and stat.S_IMODE(s.st_mode)==0o700, 'native directory is not private')
        leaf=os.open('trellis-hooks',os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK,dir_fd=fd)
        try:
            data,s=read_fd(leaf)
            require(stat.S_ISREG(s.st_mode) and s.st_uid==os.getuid() and stat.S_IMODE(s.st_mode)==0o500, 'unsafe native companion')
            require(identity(s)==identity(os.stat('trellis-hooks',dir_fd=fd,follow_symlinks=False)), 'native companion name changed')
        finally: os.close(leaf)
    finally: os.close(fd)
    require(len(data)==a['size'] and hashlib.sha256(data).hexdigest()==digest, 'native companion digest mismatch')
    entry=os.path.join(home,'bin','native',version,target,digest,'trellis-hooks')
    quote=lambda s:"'"+s.replace("'", "'\\''")+"'"
    rendered=open(source,encoding='utf-8').read()
    for key,value in (('launcher_native_entry',entry),('launcher_native_sha256',digest),('launcher_native_version',version)):
        needle=key+"=''\n"; require(rendered.count(needle)==1, 'launcher pin slots invalid')
        rendered=rendered.replace(needle,key+'='+quote(value)+'\n')
    launcher_dir=os.path.realpath(os.path.dirname(installed))
    parent=os.open(launcher_dir,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
    try:
        directory=os.fstat(parent)
        require(launcher_directory_safe(directory), 'unsafe launcher directory')
        leaf=os.open('trellis',os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK,dir_fd=parent)
        try:
            actual,s=read_fd(leaf)
            require(stat.S_ISREG(s.st_mode) and s.st_uid==os.getuid() and s.st_mode & 0o111 and not s.st_mode & 0o022, 'unsafe installed launcher')
            require(identity(s)==identity(os.stat('trellis',dir_fd=parent,follow_symlinks=False)), 'installed launcher name changed')
        finally: os.close(leaf)
    finally: os.close(parent)
    expected=rendered.encode()
    require(actual==expected, 'installed launcher does not match rendered release')
    # The ledger is an additional ownership proof, never the source of the
    # expected bytes: a matching forged launcher/ledger pair is not current.
    launcher_digest=hashlib.sha256(expected).hexdigest()
    fd=os.open(home,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW)
    try:
        for part in ('bin','launchers',launcher_digest):
            child=os.open(part,os.O_RDONLY|os.O_DIRECTORY|os.O_NOFOLLOW,dir_fd=fd)
            os.close(fd); fd=child; s=os.fstat(fd)
            require(s.st_uid==os.getuid() and stat.S_IMODE(s.st_mode)==0o700, 'launcher ledger directory is not private')
        leaf=os.open('trellis',os.O_RDONLY|os.O_NOFOLLOW|os.O_NONBLOCK,dir_fd=fd)
        try:
            retained,s=read_fd(leaf)
            require(stat.S_ISREG(s.st_mode) and s.st_uid==os.getuid() and s.st_nlink==1 and stat.S_IMODE(s.st_mode)==0o500, 'unsafe launcher ledger')
            require(identity(s)==identity(os.stat('trellis',dir_fd=fd,follow_symlinks=False)), 'launcher ledger name changed')
        finally: os.close(leaf)
    finally: os.close(fd)
    require(retained==expected and hashlib.sha256(retained).hexdigest()==launcher_digest, 'launcher ledger bytes mismatch')
    print(target,version,digest,launcher_digest)
except (OSError,ValueError,TypeError,KeyError,UnicodeError) as e:
    print(str(e),file=sys.stderr); raise SystemExit(1)
PY
    } | /usr/bin/python3 -I - "$home" "$installed" "$payload_launcher" "$native_manifest" "$release" ) && {
      # Reuse the exact path-only release-store ACL listing check used by
      # Stop, without executing a helper selected from the project checkout.
      read -r target version digest launcher_digest extra <<< "$result"
      case "$target" in
        aarch64-apple-darwin) platform=Darwin ;;
        x86_64-unknown-linux-musl|aarch64-unknown-linux-musl) platform=Linux ;;
        *) echo "launcher currency: native target is invalid"; return "$HC_ERROR" ;;
      esac
      [ -n "$version" ] && [ -n "$digest" ] && [ -n "$launcher_digest" ] && [ -z "${extra:-}" ] || { echo "launcher currency: native identity is invalid"; return "$HC_ERROR"; }
      home=$(CDPATH='' cd "$home" 2>/dev/null && pwd -P) || { echo "launcher currency: native home is unavailable"; return "$HC_ERROR"; }
      launcher_dir=$(CDPATH='' cd "${installed%/*}" 2>/dev/null && pwd -P) || { echo "launcher currency: launcher directory is unavailable"; return "$HC_ERROR"; }
      deps="${BASH_SOURCE[0]%/*}/../../core-rules/hooks/lib/deps.sh"
      # shellcheck source=core-rules/hooks/lib/deps.sh
      if [ ! -f "$deps" ] || ! ( . "$deps"; _se_paths_no_acl "$platform" "$home" "$home/bin" "$home/bin/native" \
          "$home/bin/native/$version" "$home/bin/native/$version/$target" "$home/bin/native/$version/$target/$digest" \
          "$home/bin/native/$version/$target/$digest/trellis-hooks" "$home/bin/launchers" "$home/bin/launchers/$launcher_digest" \
          "$home/bin/launchers/$launcher_digest/trellis" "$launcher_dir" "$launcher_dir/trellis" ); then
        echo "launcher currency: native bootstrap, launcher or ledger path carries an ACL or could not be inspected"
        return "$HC_ERROR"
      fi
      return "$HC_OK"
    }
    rc=$?
    if [ "$rc" -ne 10 ] || [ "$pinned" = 1 ]; then
      echo "launcher currency: native bootstrap or companion is invalid: $(hc_diagnostic_escape "$result")"
      return "$HC_ERROR"
    fi
  fi
  [ -f "$payload_launcher" ] || return "$HC_OK"
  if [ -f "$installed" ] && cmp -s "$installed" "$payload_launcher"; then
    return "$HC_OK"
  fi
  echo "launcher currency: the installed launcher $(hc_diagnostic_escape "$installed") is not identical to release $release's scripts/trellis-launcher.sh, so caller PATH forwarding is not guaranteed; reinstall it (docs/UPGRADING.md, \"Reinstalling the launcher\")"
  return "$HC_WARN"
}

# Resolve a harness binary the way the launcher leaves it reachable: doctor
# runs under the stripped control PATH (/usr/bin:/bin:/usr/sbin:/sbin) with
# the caller's PATH forwarded as TRELLIS_ATTACH_CALLER_PATH, so a binary
# installed beside the harness the user actually runs (for example agy in
# ~/.local/bin) is invisible to a plain `command -v`. Resolution goes
# through _attachment_trusted_harness_bin — the same trusted-directory
# contract attachment_claude_code_version uses — searching the caller PATH
# first, then the running PATH, and executing nothing from a relative,
# project-local, temp or writable-by-others directory. There is no
# `command -v` fallback: it would happily resolve `./<name>` from a
# hostile PATH. Prints the resolved path; status 1 when absent from every
# trusted directory.
hc_harness_bin() {
  _attachment_trusted_harness_bin "$1"
}

# Claude Code 2.1.294 fixed prompt-hook fail-open and the hook skip on a matcher
# failure, both of which let a PreToolUse guard's decision lapse; 2.1.295 added
# the hook `onFailure` key. Attach renders exec-form hooks with onFailure only at
# or above it, else the shell-form wiring (attachment_claude_on_failure_supported).
# WARN below 2.1.295, stay silent at or above it, INFO when the installed
# version can't be read.
HC_CLAUDE_CODE_MIN_VERSION=2.1.295
hc_claude_code_version() {
  local version rc=0
  # 1: no claude found; 2: found, but no X.Y.Z from --version.
  version="$(attachment_claude_code_version)" || rc=$?
  if [ "$rc" -eq 1 ]; then
    echo "claude-code version: unreadable (claude not found on PATH); the $HC_CLAUDE_CODE_MIN_VERSION hook floor is unverified"
    return "$HC_INFO"
  fi
  if [ "$rc" -ne 0 ] || [ -z "$version" ]; then
    echo "claude-code version: unreadable (claude --version gave no X.Y.Z); the $HC_CLAUDE_CODE_MIN_VERSION hook floor is unverified"
    return "$HC_INFO"
  fi
  [ "$(hc_higher_version "$version" "$HC_CLAUDE_CODE_MIN_VERSION")" = "$version" ] && return "$HC_OK"
  echo "claude-code version: $version is below $HC_CLAUDE_CODE_MIN_VERSION; 2.1.294 fixed prompt-hook fail-open and 2.1.295 added hook onFailure, so attached settings render the shell-form hooks without onFailure and only the guard supervisor fails closed; update Claude Code, then detach + attach"
  return "$HC_WARN"
}

# The recommended pi setup (AGENT_PI_SETUP.md) supports pi 1.5.2 and above.
# WARN below it, or when pi is missing but a registered checkout selects the pi
# harness; INFO when pi is missing and unselected, or its version can't be read
# (including a `pi --version` that outlives the timeout); silent at or above it.
HC_PI_MIN_VERSION=1.5.2
HC_PI_VERSION_TIMEOUT_SECONDS=10
hc_pi_version() {
  local registry="${1:-}" version pi_bin="" probe_path=""
  if _attachment_resolve_harness pi; then pi_bin="$_ATTACHMENT_TRUST_BIN"; else pi_bin=""; fi
  if [ -z "$pi_bin" ]; then
    if [ -f "$registry" ] &&
       jq -e 'any(.projects[]?.checkouts[]?.harnesses[]?; . == "pi")' "$registry" >/dev/null 2>&1; then
      echo "pi version: pi not found on PATH, but a registered checkout selects the pi harness; install pi $HC_PI_MIN_VERSION or later (AGENT_PI_SETUP.md step 1)"
      return "$HC_WARN"
    fi
    echo "pi version: pi not found on PATH and no registered checkout selects the pi harness"
    return "$HC_INFO"
  fi
  probe_path="${_ATTACHMENT_TRUST_CACHE_PROBE:-}"
  [ -n "$probe_path" ] || probe_path="/usr/bin:/bin:/usr/sbin:/sbin"
  version="$(perl -e '$ENV{PATH} = shift; alarm shift; exec @ARGV' "$probe_path" "$HC_PI_VERSION_TIMEOUT_SECONDS" "$pi_bin" --version </dev/null 2>/dev/null \
    | head -n 1 | grep -oE '^[0-9]+\.[0-9]+\.[0-9]+')" || version=""
  if [ -z "$version" ]; then
    echo "pi version: unreadable (pi --version gave no X.Y.Z within ${HC_PI_VERSION_TIMEOUT_SECONDS}s); the $HC_PI_MIN_VERSION floor is unverified"
    return "$HC_INFO"
  fi
  [ "$(hc_higher_version "$version" "$HC_PI_MIN_VERSION")" = "$version" ] && return "$HC_OK"
  echo "pi version: $version is below $HC_PI_MIN_VERSION, the floor of the recommended pi setup; update pi (AGENT_PI_SETUP.md step 1)"
  return "$HC_WARN"
}

HC_AGY_MIN_VERSION=1.5.9
HC_AGY_VERSION_TIMEOUT_SECONDS=10
hc_agy_version() {
  local registry="${1:-}" version agy_bin="" probe_path=""
  if _attachment_resolve_harness agy; then agy_bin="$_ATTACHMENT_TRUST_BIN"; else agy_bin=""; fi
  if [ -z "$agy_bin" ]; then
    if [ -f "$registry" ] &&
       jq -e 'any(.projects[]?.checkouts[]?.harnesses[]?; . == "antigravity")' "$registry" >/dev/null 2>&1; then
      echo "agy version: agy not found on PATH, but a registered checkout selects the antigravity harness; install agy CLI $HC_AGY_MIN_VERSION or later"
      return "$HC_WARN"
    fi
    echo "agy version: agy not found on PATH and no registered checkout selects the antigravity harness"
    return "$HC_INFO"
  fi
  probe_path="${_ATTACHMENT_TRUST_CACHE_PROBE:-}"
  [ -n "$probe_path" ] || probe_path="/usr/bin:/bin:/usr/sbin:/sbin"
  version="$(perl -e '$ENV{PATH} = shift; alarm shift; exec @ARGV' "$probe_path" "$HC_AGY_VERSION_TIMEOUT_SECONDS" "$agy_bin" --version </dev/null 2>/dev/null \
    | head -n 1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)" || version=""
  if [ -z "$version" ]; then
    echo "agy version: unreadable (agy --version gave no X.Y.Z within ${HC_AGY_VERSION_TIMEOUT_SECONDS}s); the $HC_AGY_MIN_VERSION floor is unverified"
    return "$HC_INFO"
  fi
  [ "$(hc_higher_version "$version" "$HC_AGY_MIN_VERSION")" = "$version" ] && return "$HC_OK"
  echo "agy version: $version is below $HC_AGY_MIN_VERSION, the agy CLI compatibility floor; update agy"
  return "$HC_WARN"
}

HC_OPENCODE_MIN_VERSION=2.0.25
HC_OPENCODE_VERSION_TIMEOUT_SECONDS=10
hc_opencode_version() {
  local registry="${1:-}" version opencode_bin="" probe_path=""
  if _attachment_resolve_harness opencode; then opencode_bin="$_ATTACHMENT_TRUST_BIN"; else opencode_bin=""; fi
  if [ -z "$opencode_bin" ]; then
    if [ -f "$registry" ] &&
       jq -e 'any(.projects[]?.checkouts[]?.harnesses[]?; . == "opencode")' "$registry" >/dev/null 2>&1; then
      echo "opencode version: opencode not found on PATH, but a registered checkout selects the opencode harness; install OpenCode $HC_OPENCODE_MIN_VERSION or later"
      return "$HC_WARN"
    fi
    echo "opencode version: opencode not found on PATH and no registered checkout selects the opencode harness"
    return "$HC_INFO"
  fi
  probe_path="${_ATTACHMENT_TRUST_CACHE_PROBE:-}"
  [ -n "$probe_path" ] || probe_path="/usr/bin:/bin:/usr/sbin:/sbin"
  version="$(perl -e '$ENV{PATH} = shift; alarm shift; exec @ARGV' "$probe_path" "$HC_OPENCODE_VERSION_TIMEOUT_SECONDS" "$opencode_bin" --version </dev/null 2>/dev/null \
    | head -n 1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)" || version=""
  if [ -z "$version" ]; then
    echo "opencode version: unreadable (opencode --version gave no X.Y.Z within ${HC_OPENCODE_VERSION_TIMEOUT_SECONDS}s); the $HC_OPENCODE_MIN_VERSION floor is unverified"
    return "$HC_INFO"
  fi
  [ "$(hc_higher_version "$version" "$HC_OPENCODE_MIN_VERSION")" = "$version" ] && return "$HC_OK"
  echo "opencode version: $version is below $HC_OPENCODE_MIN_VERSION, the OpenCode compatibility floor; update opencode"
  return "$HC_WARN"
}

# The bright-line PreToolUse guards are registered as `perl guard-supervise.pl`.
# Without perl that command cannot start, and Claude Code treats the failure as
# a non-blocking error, so the guarded tool call runs. ERROR, silent when found.
hc_guard_supervisor_perl() {
  command -v perl >/dev/null 2>&1 && return "$HC_OK"
  echo "guard supervisor: perl not found on PATH; the bright-line PreToolUse guards (guard-supervise.pl) cannot run, and Claude Code lets the guarded tool calls through — install perl"
  return "$HC_ERROR"
}

# INFO when TRELLIS_HOME config.json sets projects.<root>.stop_checks.fast for
# any project (spec 072): the setting is retired at Stop, which names it and
# never runs it, and the push gate reads only tracked commands, so its coverage
# must come from one. WARN when the value would be ignored because the
# file fails the hook's checks (owned by this user, mode 0600 or stricter, in a
# directory with no group or other write bit). Silent when nothing is set.
hc_stop_checks_fast() {
  local cfg="$1/config.json" roots
  [ -f "$cfg" ] || return "$HC_OK"
  roots="$(jq -r '[(.projects // {}) | objects | to_entries[]
      | select(.value | objects | .stop_checks | objects | .fast | strings | length > 0)
      | .key | gsub("[[:cntrl:]]"; "?")] | join(", ")' "$cfg" 2>/dev/null)" || return "$HC_OK"
  [ -n "$roots" ] || return "$HC_OK"
  if perl -e '
    my $f = shift;
    (my $d = $f) =~ s{/[^/]*$}{};
    my @l = lstat $f;
    my @d = stat $d;
    exit !(@l && ($l[2] & 0170000) == 0100000 && $l[4] == $> && ($l[2] & 07177) == 0
      && @d && ($d[2] & 022) == 0);' "$cfg"; then
    echo "stop_checks.fast: set for $roots but retired: Stop never runs it and the push gate reads only tracked commands, so its coverage must come from a tracked gate command (PROCESS_GATE_TEST_CMD in process-gate-local/local.config.sh)"
    return "$HC_INFO"
  fi
  echo "stop_checks.fast: set for $roots but ignored: $cfg must be a regular file you own with mode 0600 or stricter, in a directory with no group or other write bit"
  return "$HC_WARN"
}

# WARN when a bright-line guard registration (the PreToolUse guards and the
# UserPromptExpansion skill-slash-guard) is not stall-safe: not started
# through guard-supervise.pl, a client timeout below 30 s, or a supervisor file
# that is not there (the entry would then deny every guarded call). The
# attach-rendered Claude settings must also carry `onFailure: "block"` when the
# installed Claude Code supports it. A native-bearing `release adopt` (either
# generation ships core-rules/native/artifacts.json) re-renders owned settings
# from the new release's template; a legacy-to-legacy adoption never rewrites
# them, so on that path they change only on detach + attach. A legacy
# direct-copy .claude/settings.json is checked too.
# hc_native_attachment_verified <root> <claude|codex>
# Succeeds when the harness is not natively attached to this worktree, or when
# its native attachment checks out: a committed, private owner record for this
# worktree that owns the harness render, the owned runtime anchor, the release
# template and artifact manifest, a regular rendered settings file, and a
# private, ACL-free companion matching its pinned digest. Fails on anything it
# cannot verify: once the release ships this host's asset and a native
# template, the settings must be a readable regular native render, and a
# corrupt artifact manifest or template is never read as a legacy release.
# Only an absent manifest or an absent host asset is legacy, and not when the
# settings or the owner record's owned keys are native. Until spec 087 N-TB this was the doctor half of the retired
# turn-baseline arming check; doctor keeps it without the prompt route.
hc_native_attachment_verified() {
  local root="$1" harness="$2" hdir file template home common checkout worktree owner runtime
  local settings_native=0 attached=0 evidence owner_harness owner_render owner_release anchor
  local platform target version digest companion art deps manifest template_native owner_native=0
  case "$harness" in
    claude) hdir=.claude; file=.claude/settings.local.json; template=claude-settings.local.json ;;
    codex) hdir=.codex; file=.codex/hooks.json; template=codex-hooks.local.json ;;
    *) return 1 ;;
  esac
  command -v jq >/dev/null 2>&1 || return 1
  if [ -f "$root/$file" ] && [ -r "$root/$file" ] && jq -e 'any(.. | strings; contains("/bin/native/"))' "$root/$file" >/dev/null 2>&1; then
    settings_native=1; attached=1
  fi
  home="${TRELLIS_HOME:-${HOME%/}/.trellis}"
  if ! root=$(git -C "$root" rev-parse --show-toplevel 2>/dev/null) ||
     ! root=$(CDPATH='' cd "$root" 2>/dev/null && pwd -P) ||
     ! common=$(git -C "$root" rev-parse --git-common-dir 2>/dev/null); then
    [ "$attached" = 0 ]; return
  fi
  case "$common" in /*) ;; *) common="$root/$common" ;; esac
  common=$(CDPATH='' cd "$common" 2>/dev/null && pwd -P) || return 1
  checkout=$(_attachment_hash_text "$common") && worktree=$(_attachment_hash_text "$root") || return 1
  owner="$home/state/attachments/$checkout/$worktree.json"
  owner_harness=0 owner_render=0 owner_release=''
  if [ -e "$owner" ] || [ -L "$owner" ]; then
    [ -f "$owner" ] && [ ! -L "$owner" ] || return 1
    home=$(CDPATH='' cd "$home" 2>/dev/null && pwd -P) || return 1
    owner="$home/state/attachments/$checkout/$worktree.json"
    /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB /usr/bin/perl -e '
      my ($file,@dirs)=@ARGV;
      for my $dir (@dirs) { my @s=lstat($dir); exit 1 unless @s && ($s[2] & 0170000)==0040000 && $s[4]==$< && ($s[2] & 07777)==0700 }
      my @s=lstat($file); exit !(@s && ($s[2] & 0170000)==0100000 && $s[4]==$< && ($s[2] & 07777)==0600)' \
      "$owner" "$home" "$home/state" "$home/state/attachments" "$home/state/attachments/$checkout" 2>/dev/null || return 1
    evidence=$(jq -er --arg root "$root" --arg co "$checkout" --arg wt "$worktree" --arg prefix "$hdir/" --arg p "$file" '
      if type == "object" and .status == "committed" and .project_root == $root and .worktree_root == $root
        and .checkout_id == $co and .worktree_id == $wt and (.renders | type == "array") then
      [(any((.renders[]?, .artifacts[]?, .pre_existing[]?);
         (.path? | type == "string") and (.path | startswith($prefix))) | if . then "1" else "0" end),
       (any(.renders[]; .path == $p) | if . then "1" else "0" end),
       (try (any(.renders[] | select(.path == $p) | .owned_keys[]?.value | .. | strings; contains("/bin/native/"))
         | if . then "1" else "0" end) catch "0"),
       (.release | tojson)] | @tsv
      else error("not a committed owner") end' "$owner" 2>/dev/null) || return 1
    IFS=$'\t' read -r owner_harness owner_render owner_native owner_release <<< "$evidence"
    [ "$owner_harness" = 0 ] || attached=1
  fi
  [ "$attached" = 1 ] || return 0
  runtime="$root/.trellis/runtime"
  template="$runtime/core-rules/templates/$template"
  [ -f "$template" ] && [ -r "$template" ] || return 1
  template_native=$(jq -ser '
    if length == 1 and (.[0] | type == "object") then
      .[0] | any(.. | objects; .command? == "__TRELLIS_LAUNCHER__") | if . then "1" else "0" end
    else error("not one object") end' "$template" 2>/dev/null) || return 1
  case "$(uname -sm 2>/dev/null)" in
    'Darwin arm64') platform=Darwin; target=aarch64-apple-darwin ;;
    'Linux x86_64') platform=Linux; target=x86_64-unknown-linux-musl ;;
    'Linux aarch64') platform=Linux; target=aarch64-unknown-linux-musl ;;
    *) [ "$settings_native" = 0 ] && [ "$owner_native" = 0 ]; return ;;
  esac
  manifest="$runtime/core-rules/native/artifacts.json"
  art=''
  if [ -e "$manifest" ] || [ -L "$manifest" ]; then
    [ -f "$manifest" ] && [ ! -L "$manifest" ] && [ -r "$manifest" ] || return 1
    art=$(jq -ser --arg t "$target" '
      if length == 1 and (.[0] | type == "object") and (.[0].assets | type == "object") then .[0] |
        if .assets | has($t) | not then ""
        else [(.version | strings | select(length > 0 and test("^[0-9A-Za-z.+-]+$") and (startswith(".") | not))),
              (.assets[$t].sha256 | strings | select(test("^[0-9a-f]{64}$")))]
          | if length == 2 then @tsv else error("unusable host asset") end end
      else error("not an artifact manifest") end' "$manifest" 2>/dev/null) || return 1
  fi
  # A release that ships no native asset for this host renders the legacy
  # surface; the legacy diagnostics judge it, unless the settings or the
  # owned keys are native.
  if [ -z "$art" ] || [ "$template_native" = 0 ]; then
    [ "$settings_native" = 0 ] && [ "$owner_native" = 0 ]; return
  fi
  IFS=$'\t' read -r version digest <<< "$art"
  [ "$owner_render" = 1 ] && [ "$owner_release" = "\"$version\"" ] || return 1
  [ -f "$root/$file" ] && [ ! -L "$root/$file" ] && [ "$settings_native" = 1 ] || return 1
  [ -L "$runtime" ] && anchor=$(readlink "$runtime") || return 1
  jq -e --arg target "$anchor" '
    [.artifacts[]? | select(.kind == "symlink" and .path == ".trellis/runtime" and .target == $target)] | length == 1' \
    "$owner" >/dev/null 2>&1 || return 1
  companion="$home/bin/native/$version/$target/$digest/trellis-hooks"
  /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB /usr/bin/perl -MDigest::SHA -e '
    my ($file,$digest,@dirs)=@ARGV;
    for my $dir (@dirs) { my @s=lstat($dir); exit 1 unless @s && ($s[2] & 0170000)==0040000 && $s[4]==$< && ($s[2] & 07777)==0700 }
    my @s=lstat($file); exit 1 unless @s && ($s[2] & 0170000)==0100000 && $s[4]==$< && ($s[2] & 07777)==0500;
    my $c = Digest::SHA->new(256); eval { $c->addfile($file, "b"); 1 } or exit 1;
    exit !($c->hexdigest eq $digest);' \
    "$companion" "$digest" "$home/bin" "$home/bin/native" "$home/bin/native/$version" \
    "$home/bin/native/$version/$target" "$home/bin/native/$version/$target/$digest" 2>/dev/null || return 1
  deps="${BASH_SOURCE[0]%/*}/../../core-rules/hooks/lib/deps.sh"
  [ -f "$deps" ] || return 1
  # shellcheck source=core-rules/hooks/lib/deps.sh disable=SC1090
  ( . "$deps"; _se_paths_no_acl "$platform" "$home" "$home/state" "$home/state/attachments" \
      "$home/state/attachments/$checkout" "$owner" "$home/bin" "$home/bin/native" "$home/bin/native/$version" \
      "$home/bin/native/$version/$target" "$home/bin/native/$version/$target/$digest" "$companion" )
}

# Status 0 only when this shell finds no claude at all, but the one in the
# toolchain OWNER recorded at attach supports onFailure. Attach and adopt chose
# the direct render from that claude, so a doctor started without it on PATH
# must not call the render damaged. A claude this shell does find has the last
# word.
_hc_recorded_claude_supported() {
  [ "$(attachment_claude_decision)" = absent ] &&
    [ "$(attachment_claude_recorded_decision "$1")" = supported ]
}

# The owner record path of the canonical ROOT in HOME.
_hc_owner_path() (
  local home="$1" root="$2" common
  unset CDPATH
  common="$(git -C "$root" rev-parse --git-common-dir 2>/dev/null)" || return 1
  case "$common" in /*) ;; *) common="$root/$common" ;; esac
  common="$(cd "$common" 2>/dev/null && pwd -P)" || return 1
  _attachment_ownership_path "$home" "$(_attachment_hash_text "$common")" "$(_attachment_hash_text "$root")"
)

hc_guard_registrations() {
  local root="$1" file harness home context template source expected
  # Report malformed settings by path before the shared fail-closed arming
  # check; a syntax error is not necessarily a native companion problem.
  for file in .claude/settings.local.json .claude/settings.json .codex/hooks.json; do
    if [ -f "$root/$file" ] && [ -r "$root/$file" ] && command -v jq >/dev/null 2>&1 &&
      ! jq -se 'length == 1 and (.[0] | type == "object")' "$root/$file" >/dev/null 2>&1; then
      echo "guard registration: $file: malformed settings"
      return "$HC_ERROR"
    fi
  done
  for harness in claude codex; do
    hc_native_attachment_verified "$root" "$harness" || {
      echo "guard registration: $harness native wiring or companion could not be verified"; return "$HC_ERROR";
    }
  done
  # Native is not represented by legacy .sh filenames: a render that names the
  # companion under /bin/native/ is compared with its expected render before
  # the legacy diagnostics below.
  local -a native_harnesses=() native_files=() native_templates=() native_sources=() native_triples=()
  local guard_tmp="" guard_idx=0
  for harness in claude codex; do
    if [ "$harness" = claude ]; then
      file=.claude/settings.local.json; template=claude-settings.local.json
    else
      file=.codex/hooks.json; template=codex-hooks.local.json
    fi
    [ -f "$root/$file" ] && jq -e 'any(.. | strings; contains("/bin/native/"))' "$root/$file" >/dev/null 2>&1 || continue
    native_harnesses+=("$harness")
    native_files+=("$file")
    native_templates+=("$template")
    native_sources+=("$root/.trellis/runtime/core-rules/templates/$template")
  done
  if [ "${#native_harnesses[@]}" -gt 0 ]; then
    home="${TRELLIS_HOME:-${HOME%/}/.trellis}"
    context="$(attachment_contextual_render_context "$home" 2>/dev/null)" || {
      echo "guard registration: ${native_harnesses[0]} native render context is invalid"; return "$HC_ERROR";
    }
    if [ "${#native_harnesses[@]}" -gt 1 ] && declare -F attachment_contextual_template_render_batch >/dev/null 2>&1; then
      guard_tmp="$(mktemp -d "${TMPDIR:-/tmp}/trellis-guard-render.XXXXXX" 2>/dev/null)" || guard_tmp=""
      if [ -n "$guard_tmp" ]; then
        guard_idx=0
        while [ "$guard_idx" -lt "${#native_harnesses[@]}" ]; do
          native_triples+=("${native_sources[$guard_idx]}" "core-rules/templates/${native_templates[$guard_idx]}" "$guard_tmp/r-$guard_idx.json")
          guard_idx=$((guard_idx + 1))
        done
        if ! attachment_contextual_template_render_batch "$context" "$root" "${native_triples[@]}"; then
          rm -rf "$guard_tmp"
          guard_tmp=""
        fi
      fi
    fi
    guard_idx=0
    while [ "$guard_idx" -lt "${#native_harnesses[@]}" ]; do
      harness="${native_harnesses[$guard_idx]}"
      file="${native_files[$guard_idx]}"
      template="${native_templates[$guard_idx]}"
      source="${native_sources[$guard_idx]}"
      if [ -n "$guard_tmp" ] && [ -f "$guard_tmp/r-$guard_idx.json" ]; then
        expected="$(cat "$guard_tmp/r-$guard_idx.json")"
      else
        expected="$(attachment_contextual_template_render "$source" "core-rules/templates/$template" "$context" "$root" 2>/dev/null)" || {
          [ -z "$guard_tmp" ] || rm -rf "$guard_tmp"
          echo "guard registration: $harness native expected render is unavailable"; return "$HC_ERROR";
        }
      fi
      # The direct (R1) or adapter (R2) form is chosen from the claude found
      # by the renderer: `release adopt` looks in the toolchains recorded at
      # attach (before 1.11.0 it looked nowhere), doctor on the caller's PATH.
      # R2 stays a valid render of the same release, so either canonical form
      # passes, exactly as the owned-render check reconstructs both; never
      # trust the recorded argv instead.
      if [ "$harness" = claude ] && ! hc_guard_registration_rows_match "$expected" "$harness" "$root/$file"; then
        expected="$(
          attachment_claude_on_failure_supported() { return 1; }
          attachment_contextual_template_render "$source" "core-rules/templates/$template" "$context" "$root" 2>/dev/null
        )" || {
          [ -z "$guard_tmp" ] || rm -rf "$guard_tmp"
          echo "guard registration: $harness native expected render is unavailable"; return "$HC_ERROR";
        }
        if ! hc_guard_registration_rows_match "$expected" "$harness" "$root/$file" &&
           _hc_recorded_claude_supported "$(_hc_owner_path "$home" "$root")"; then
          expected="$(
            attachment_claude_on_failure_supported() { return 0; }
            attachment_contextual_template_render "$source" "core-rules/templates/$template" "$context" "$root" 2>/dev/null
          )" || expected='{}'
        fi
      fi
      if ! hc_guard_registration_rows_match "$expected" "$harness" "$root/$file"; then
        [ -z "$guard_tmp" ] || rm -rf "$guard_tmp"
        echo "guard registration: $harness native member coverage or wiring differs from its expected render — re-render it with trellis release adopt or detach + attach"
        return "$HC_ERROR"
      fi
      guard_idx=$((guard_idx + 1))
    done
    [ -z "$guard_tmp" ] || rm -rf "$guard_tmp"
  fi
  hc_guard_registrations_legacy "$root"
}

# Compare exact effective command/argv and matcher, allowing a longer client
# timeout and independent project hooks. A native row cannot silently
# disappear just because legacy .sh regexes matched zero.
hc_guard_registration_rows_match() {
  local expected="$1" harness="$2" settings="$3"
  jq -e --argjson expected "$expected" --arg h "$harness" '
          def rows($doc): [ ["PreToolUse","UserPromptExpansion"][] as $event
            | $doc.hooks[$event][]? | . as $block | .hooks[]?
            | {event:$event, type, matcher:($block.matcher // ".*"), command, args:(.args // null), onFailure:(.onFailure // null), timeout} ];
          def covers($rows; $name): any($rows[]; . as $r | $r.event == "PreToolUse" and (try ($name | test($r.matcher)) catch false));
          rows($expected) as $want | rows(.) as $have |
          ($want | length > 0)
          and covers($want; "Bash") and covers($want; "Edit") and covers($want; "MultiEdit") and covers($want; "Write")
          and (if $h == "claude" then covers($want; "Skill") and any($want[]; .event == "UserPromptExpansion") else true end)
          and all($want[]; . as $w | any($have[]; .event == $w.event and .matcher == $w.matcher
            and .type == "command" and .type == $w.type and .command == $w.command and .args == $w.args and .onFailure == $w.onFailure
            and (.timeout | type == "number" and . >= 30 and floor == .)))
        ' "$settings" >/dev/null 2>&1
}

# The legacy (.sh guard) half of hc_guard_registrations.
hc_guard_registrations_legacy() {
  local root="$1" file rows found="" guard timeout on_failure sup path problem bad on_failure_supported=""
  for file in .claude/settings.local.json .claude/settings.json .codex/hooks.json; do
    [ -f "$root/$file" ] || continue
    # Exec form (`args`) names the supervisor as the argument after
    # `guard-supervise`; shell form quotes it inside the command string.
    if ! rows="$(jq -r '
      (.hooks.PreToolUse[]?, .hooks.UserPromptExpansion[]?) | .hooks[]?
      | ([.command // ""] + (.args // []) | join(" ")) as $text
      | select($text | test("/(block-destructive|reread-guard|state-guard|skill-preload-guard|skill-slash-guard)\\.sh"))
      | [($text | capture("/(?<g>[a-z-]+)\\.sh") | .g), (.timeout // "unset"), (.onFailure // "none"),
         (if has("args")
          then (.args | index("guard-supervise")) as $i | if $i == null then "" else .args[$i + 1] // "" end
          else (.command | capture("guard-supervise \"(?<p>[^\"]+)\"") | .p) // "" end)] | @tsv' "$root/$file" 2>/dev/null)"; then
      found="${found:+$found; }$file: unreadable"
      continue
    fi
    while IFS=$'\t' read -r guard timeout on_failure sup; do
      [ -n "$guard" ] || continue
      problem="" bad=false
      case "$timeout" in ''|*[!0-9]*) bad=true ;; *) [ "$timeout" -ge 30 ] || bad=true ;; esac
      if [ -z "$sup" ]; then
        problem=", unsupervised"
      else
        path="${sup//\$\{CODEX_PROJECT_DIR:-\$\{CLAUDE_PROJECT_DIR:-\$PWD\}\}/$root}"
        path="${path//\$\{CLAUDE_PROJECT_DIR\}/$root}"
        path="${path//\$CLAUDE_PROJECT_DIR/$root}"
        [ -f "$path" ] || problem=", supervisor missing"
      fi
      if [ "$file" = .claude/settings.local.json ] && [ "$on_failure" != block ]; then
        if [ -z "$on_failure_supported" ]; then
          on_failure_supported=no
          attachment_claude_on_failure_supported && on_failure_supported=yes
        fi
        [ "$on_failure_supported" = no ] || problem="$problem, no onFailure block"
      fi
      [ -z "$problem" ] && [ "$bad" = false ] || found="${found:+$found; }$file: $guard (timeout $timeout$problem)"
    done <<< "$rows"
  done
  [ -n "$found" ] || return "$HC_OK"
  echo "guard registration not stall-safe: $found — re-render it with trellis release adopt (native-bearing) or detach + attach"
  return "$HC_WARN"
}

# Verify every owned leaf except the runtime anchor.  This distinguishes the
# one safe relink condition (only runtime absent) from any conflicting mutation.
hc_portable_owner_without_runtime_exact() {
  local home="$1" owner="$2" record root artifact render
  record="$(jq -c . "$owner")" || return 1
  _attachment_contextual_render_context_record_valid "$record" "$home" || return 1
  _attachment_validate_roots "$record" || return 1
  _attachment_validate_ids "$record" || return 1
  _attachment_render_pairings_valid "$record" || return 1
  root="$(printf '%s\n' "$record" | jq -r '.worktree_root')" || return 1
  while IFS= read -r artifact; do
    [ -n "$artifact" ] || continue
    _attachment_parent_safe "$root" "$(printf '%s\n' "$artifact" | jq -r '.path')" || return 1
    _attachment_artifact_exact "$root" "$artifact" || return 1
  done < <(printf '%s\n' "$record" | jq -c '
    . as $owner
    | (($owner.renders // []) | map(.path)) as $render_paths
    | $owner.artifacts[] as $artifact
    | select($artifact.path != ".trellis/runtime")
    | select(($render_paths | index($artifact.path)) == null)
    | $artifact
  ')
  while IFS= read -r render; do
    _attachment_render_owned_keys_exact "$root" "$render" || return 1
  done < <(printf '%s\n' "$record" | jq -c '(.renders // [])[]')
  return 0
}

# A private, conservative implementation of the canonical owner-artifact
# predicates for a single guarded diagnostic. Metadata and Git identity still
# use the canonical checks. The child holds each traversed directory and leaf
# through one typed jq comparison and postflight; no verdict is cached. Any
# unsupported shape, changed input, or operational error is a miss, and the
# caller asks the original predicates for their exact result and diagnostics.
_hc_portable_owner_artifacts_batch() {
  # The shared one-pass owner verifier (scripts/lib/owner_verify.py), the
  # single authority for batched owner checks; any miss takes the shell pass.
  local owner="$1" home="$2" verdict
  verdict="$(attachment_owner_artifact_verdicts "$home" "$owner")" || return 1
  [ "$verdict" = "0"$'\t'"$owner" ]
}

# Doctor's invocation-local, positive-only artifact results. Never import them
# from the environment or share them with show-config's audit scope.
unset _HC_DOCTOR_OWNER_HOME _HC_DOCTOR_OWNER_COUNT _HC_DOCTOR_OWNER_PATHS _HC_DOCTOR_OWNER_TOKENS
_HC_DOCTOR_OWNER_HOME=""
_HC_DOCTOR_OWNER_COUNT=0
_HC_DOCTOR_OWNER_PATHS=()
_HC_DOCTOR_OWNER_TOKENS=()
export -n _HC_DOCTOR_OWNER_HOME _HC_DOCTOR_OWNER_COUNT _HC_DOCTOR_OWNER_PATHS _HC_DOCTOR_OWNER_TOKENS

# Keep full timestamps from TRELLIS_HOME down to the owner, but only identity
# and mode for its strict ancestors: sibling creates in HOME or /tmp must not
# discard every row. An ancestor currently redirected still changes identity.
_hc_doctor_owner_chain_token() {
  local owner="$1" home="$2" token="$3" cursor="${1%/*}" line
  local first=1 above_home=0 file_seen=0 dev ino mode uid
  while IFS= read -r line; do
    if [ "$first" -eq 1 ]; then
      [ "$line" = 1 ] || return 1
      printf '%s\n' "$line"
      first=0
    elif [ -n "$cursor" ]; then
      if [ "$above_home" -eq 1 ]; then
        IFS=$'\t' read -r dev ino _ mode _ _ uid <<< "$line"
        [ -n "$dev" ] && [ -n "$ino" ] && [ -n "$mode" ] && [ -n "$uid" ] || return 1
        printf '%s\t%s\t%s\t%s\n' "$dev" "$ino" "$mode" "$uid"
      else
        printf '%s\n' "$line"
      fi
      [ "$cursor" != "$home" ] || above_home=1
      if [ "$cursor" = / ]; then cursor=""; else
        cursor="${cursor%/*}"
        [ -n "$cursor" ] || cursor=/
      fi
    else
      [ "$file_seen" -eq 0 ] || return 1
      printf '%s\n' "$line"
      file_seen=1
    fi
  done <<< "$token"
  [ "$first" -eq 0 ] && [ "$above_home" -eq 1 ] && [ -z "$cursor" ] && [ "$file_seen" -eq 1 ]
}

_hc_doctor_owner_artifacts_verified() {
  local owner="$1" home="$2" i=0 token
  [ "$_HC_DOCTOR_OWNER_HOME" = "$home" ] || return 1
  while [ "$i" -lt "$_HC_DOCTOR_OWNER_COUNT" ]; do
    if [ "${_HC_DOCTOR_OWNER_PATHS[$i]}" = "$owner" ]; then
      token="$(_local_registry_file_token "${owner%/*}" "$owner" /)" || return 1
      token="$(_hc_doctor_owner_chain_token "$owner" "$home" "$token")" || return 1
      [ -n "$token" ] && [ "$token" = "${_HC_DOCTOR_OWNER_TOKENS[$i]}" ]
      return "$?"
    fi
    i=$((i + 1))
  done
  return 1
}

_hc_portable_verify_owner_artifacts() {
  local owner="$1" home="$2"
  if _hc_doctor_owner_artifacts_verified "$owner" "$home"; then
    return 0
  fi
  if [ "$_HC_DIAG_AUDIT_ACTIVE" = 1 ] && [ "$_HC_DIAG_OWNER_ACTIVE" = 1 ] &&
     [ "$_HC_DIAG_OWNER_HOME" = "$home" ] && [ "$_HC_DIAG_OWNER_PATH" = "$owner" ] &&
     _hc_portable_owner_scope_matches &&
     _hc_portable_owner_artifacts_batch "$owner" "$home" >/dev/null 2>&1 &&
     _hc_portable_owner_scope_matches; then
    return 0
  fi
  _attachment_verify_owner_artifacts "$owner" "$home"
}

# Hook authority can belong to another worktree. Its owner gets an independent
# before/after token; it is never placed in the primary owner's memo or exported.
# Any uncertainty, including a changed token, delegates to the original check.
_hc_portable_verify_secondary_owner_artifacts() {
  local owner="$1" home="$2" _hc_secondary_before="" _hc_secondary_after=""
  export -n _hc_secondary_before _hc_secondary_after
  if [ "$_HC_DIAG_AUDIT_ACTIVE" = 1 ] && [ "$_HC_DIAG_OWNER_ACTIVE" = 1 ] &&
     [ "$_HC_DIAG_OWNER_HOME" = "$home" ] && [ "$_HC_DIAG_OWNER_PATH" != "$owner" ] &&
     _hc_portable_owner_scope_matches &&
     _hc_secondary_before="$(_local_registry_file_token "${owner%/*}" "$owner" "$home")" &&
     export -n _hc_secondary_before && [ -n "$_hc_secondary_before" ] &&
     _hc_portable_owner_artifacts_batch "$owner" "$home" >/dev/null 2>&1 &&
     _hc_secondary_after="$(_local_registry_file_token "${owner%/*}" "$owner" "$home")" &&
     export -n _hc_secondary_after && [ "$_hc_secondary_before" = "$_hc_secondary_after" ] &&
     _hc_portable_owner_scope_matches; then
    return 0
  fi
  _attachment_verify_owner_artifacts "$owner" "$home"
}

HC_PORTABLE_OWNER_STATE=""
HC_PORTABLE_OWNER_HOOKS_ONLY=false
# Pi symlink owners record literal targets; the shared validator also checks
# resolved bytes against release.json and validates literal parent modes.
hc_portable_pi_artifacts() {
  # Doctor/show-config accept the sole trellis.ts link plus sealed runtime rule
  # data; the shared validator requires a dispatcher only for older manifests.
  local owner="$1" root="$2" payload="$3" source_root
  jq -e 'any((.artifacts + (.pre_existing // []))[]; .path | startswith(".pi/"))' \
    "$owner" >/dev/null 2>&1 || return 0
  source_root="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)" || return 1
  python3 -I "$source_root/core-rules/skills/process-gate/scripts/lib/pi-artifacts.py" \
    "$root" "$payload" .pi/extensions/trellis.ts .pi/hooks/dispatch.sh < "$owner"
}

hc_portable_owner() {
  local home="$1" owner="$2" root="$3" fleet="$4" project_id="$5"
  local checkout_id="$6" worktree_id="$7" attachment_id="$8" release="$9"
  local expected identity expected_runtime
  HC_PORTABLE_OWNER_STATE=""
  HC_PORTABLE_OWNER_HOOKS_ONLY=false
  if [ -L "$root" ] || [ ! -d "$root" ]; then
    HC_PORTABLE_OWNER_STATE="corrupt"
    echo "attachment ownership: registered worktree root is unavailable or a raw symlink: $root"
    return "$HC_ERROR"
  fi
  if ! hc_portable_owner_path_is_safe "$home" "$owner" "$checkout_id" "$worktree_id"; then
    HC_PORTABLE_OWNER_STATE="corrupt"
    echo "attachment ownership: owner state path is noncanonical, symlinked, or has unsafe private parent permissions"
    return "$HC_ERROR"
  fi

  if [ -L "$owner" ] || [ ! -f "$owner" ]; then
    if [ -n "$attachment_id" ]; then
      HC_PORTABLE_OWNER_STATE="conflict"
      echo "attachment ownership: registry attachment_id has no committed bound owner record; local attachment state is corrupt"
      return "$HC_ERROR"
    fi
    HC_PORTABLE_OWNER_STATE="missing"
    echo "attachment ownership: no committed owner record for this registered checkout/worktree"
    return "$HC_INFO"
  fi
  if [ -z "$attachment_id" ]; then
    HC_PORTABLE_OWNER_STATE="conflict"
    echo "attachment ownership: registry record lacks attachment_id; refusing to accept an unbound owner"
    return "$HC_ERROR"
  fi
  if ! _attachment_owner_json_valid "$owner" >/dev/null 2>&1; then
    HC_PORTABLE_OWNER_STATE="corrupt"
    echo "attachment ownership: owner record is invalid or has unsafe permissions: $owner"
    return "$HC_ERROR"
  fi
  identity="$(local_registry_identity_for_root "$root" 2>/dev/null)" || {
    HC_PORTABLE_OWNER_STATE="corrupt"
    echo "attachment ownership: registered root no longer resolves to a canonical Git worktree"
    return "$HC_ERROR"
  }
  if ! printf '%s\n' "$identity" | jq -e --arg checkout "$checkout_id" --arg worktree "$worktree_id" \
      '.checkout_id == $checkout and .worktree_id == $worktree' >/dev/null 2>&1; then
    HC_PORTABLE_OWNER_STATE="conflict"
    echo "attachment ownership: current Git identity disagrees with the local registry row"
    return "$HC_ERROR"
  fi
  expected="$(jq -cn \
    --arg project_root "$root" \
    --arg root "$root" --arg fleet "$fleet" --arg project_id "$project_id" \
    --arg checkout_id "$checkout_id" --arg worktree_id "$worktree_id" \
    --arg attachment_id "$attachment_id" --arg release "$release" \
    '{project_root:$project_root,worktree_root:$root,fleet:$fleet,project_id:$project_id,checkout_id:$checkout_id,worktree_id:$worktree_id,attachment_id:$attachment_id,release:$release}')" ||
    {
      HC_PORTABLE_OWNER_STATE="corrupt"
      echo "attachment ownership: could not construct expected local identity"
      return "$HC_ERROR"
    }
  if ! jq -e --argjson expected "$expected" '
    {project_root, worktree_root, fleet, project_id, checkout_id, worktree_id, attachment_id, release} == $expected
  ' "$owner" >/dev/null 2>&1; then
    HC_PORTABLE_OWNER_STATE="conflict"
    echo "attachment ownership: owner record does not exactly match its registry checkout/worktree identity"
    return "$HC_ERROR"
  fi
  if ! expected_runtime="$(TRELLIS_HOME="$home" release_store_release_path "$release" 2>/dev/null)"; then
    HC_PORTABLE_OWNER_STATE="corrupt"
    echo "attachment ownership: registry release cannot resolve to an immutable release path"
    return "$HC_ERROR"
  fi
  expected_runtime="$expected_runtime/payload"
  if ! jq -e --arg expected_runtime "$expected_runtime" '
    [.artifacts[] | select(.path == ".trellis/runtime")] as $runtime
    | ($runtime | length) == 1
    and $runtime[0].kind == "symlink"
    and $runtime[0].target == $expected_runtime
  ' "$owner" >/dev/null 2>&1; then
    HC_PORTABLE_OWNER_STATE="conflict"
    echo "attachment ownership: runtime anchor does not exactly match the registry-selected immutable release"
    return "$HC_ERROR"
  fi
  if [ ! -e "$root/.trellis/runtime" ] && [ ! -L "$root/.trellis/runtime" ]; then
    if hc_portable_owner_without_runtime_exact "$home" "$owner" &&
       hc_portable_managed_hooks "$home" "$owner"; then
      HC_PORTABLE_OWNER_STATE="runtime-missing"
      echo "attachment ownership: committed owner and managed hooks are intact but its Trellis runtime anchor is missing"
      return "$HC_ERROR"
    fi
    HC_PORTABLE_OWNER_STATE="conflict"
    echo "attachment ownership: runtime anchor is missing and another Trellis-owned artifact or managed hook changed"
    return "$HC_ERROR"
  fi
  local artifact_diagnostic
  if ! artifact_diagnostic="$(_hc_portable_verify_owner_artifacts "$owner" "$home" 2>&1)"; then
    HC_PORTABLE_OWNER_STATE="conflict"
    # show-config reports the last line, so the finding goes after its detail.
    [ -z "$artifact_diagnostic" ] || printf '%s\n' "$artifact_diagnostic"
    echo "attachment ownership: for a tracked regular file replacing a native symlink, run trellis attach --refresh-artifacts --home $(hc_diagnostic_escape "$home") $(hc_diagnostic_escape "$root"); restore other drift before retrying"
    echo "attachment ownership: a Trellis-owned artifact is missing, modified, or escapes its recorded state"
    return "$HC_ERROR"
  fi
  if ! hc_portable_pi_artifacts "$owner" "$root" "$expected_runtime"; then
    HC_PORTABLE_OWNER_STATE="conflict"
    echo "attachment ownership: owner-recorded Pi artifacts could not be verified"
    return "$HC_ERROR"
  fi
  if ! hc_portable_managed_hooks "$home" "$owner"; then
    HC_PORTABLE_OWNER_STATE="conflict"
    # Everything but the hook authority verified: the core.hooksPath repair
    # (spec 055 R4.6) may run its own preflight on this row.
    # shellcheck disable=SC2034  # Out-parameter: doctor reads it after this check returns.
    HC_PORTABLE_OWNER_HOOKS_ONLY=true
    echo "attachment ownership: the required managed hook authority is missing, disabled, modified, or escapes its recorded state"
    return "$HC_ERROR"
  fi
  HC_PORTABLE_OWNER_STATE="attached"
  echo "attachment ownership: exact committed owner, owned artifacts, and managed hooks match"
  return "$HC_OK"
}

# jq's `//` treats `false` as absent, so `.flag // empty` yields "" for a
# boolean that is legitimately false. Both shared-checkout checks below read a
# flag that is false on every worktree that does not own the shared resource --
# the exact rows they exist to bless -- so the collapse turned them corrupt.
# Prints "true"/"false" when the field is a present boolean, "" otherwise.
hc_json_bool() {
  jq -r --arg field "$2" '
    if (.[$field] | type) == "boolean" then (.[$field] | tostring) else "" end
  ' <<<"$1"
}

HC_PORTABLE_EXCLUDE_STATE=""
hc_portable_exclude_parse() {
  local file="$1" block_file="$2" rc
  [ "$#" -eq 2 ] || return 1
  [ -f "$block_file" ] && [ ! -L "$block_file" ] || return 1
  if [ ! -e "$file" ] && [ ! -L "$file" ]; then
    printf 'none\n'
    return 0
  fi
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  command -v python3 >/dev/null 2>&1 || return 1
  python3 -I - "$file" "$block_file" <<'PY'
import sys

source_path, block_path = sys.argv[1:3]
begin = b"# --- Trellis local attachment exclude block ---"
end = b"# --- end Trellis local attachment exclude block ---"


def fail():
    raise SystemExit(1)


def lines_with_offsets(data):
    start = 0
    while start < len(data):
        newline = data.find(b"\n", start)
        if newline < 0:
            yield data[start:], False
            return
        yield data[start:newline + 1], True
        start = newline + 1


try:
    with open(source_path, "rb") as source_file:
        source = source_file.read()
    with open(block_path, "rb") as block_file:
        expected = block_file.read()
except OSError:
    fail()

if not expected.startswith(begin + b"\n") or not expected.endswith(end + b"\n"):
    fail()
def exact_marker_counts(data):
    counts = [0, 0]
    for line, terminated in lines_with_offsets(data):
        body = line[:-1] if terminated else line
        if body == begin:
            counts[0] += 1
        elif body == end:
            counts[1] += 1
    return counts

if exact_marker_counts(expected) != [1, 1]:
    fail()
marker_counts = [0, 0]


inside = False
matches = 0
block_lines = []
for line, terminated in lines_with_offsets(source):
    body = line[:-1] if terminated else line
    if not inside:
        if body == begin:
            marker_counts[0] += 1
            if not terminated or matches:
                fail()
            inside = True
            block_lines = [line]
        elif body == end:
            marker_counts[1] += 1
            fail()
    else:
        if body == begin:
            marker_counts[0] += 1
            fail()
        block_lines.append(line)
        if body == end:
            marker_counts[1] += 1
            if not terminated or b"".join(block_lines) != expected:
                fail()
            matches += 1
            inside = False
            block_lines = []

if marker_counts == [0, 0]:
    print("none")
    raise SystemExit(0)
if marker_counts != [1, 1] or inside or matches != 1:
    fail()
print("one")
PY
  rc=$?
  [ "$rc" -eq 0 ] || return 1
}

hc_portable_excludes() (
  local home="$1" owner="$2" payload="$3" registry_harnesses="$4" release
  local exclude path common expected_hash expected_exists expected64
  local before_exists before_hash before64 block64 block_hash managed_by_attachment root actual_common
  local before_file after_file block_file expected_file expected_after_file size last empty_hash block_state
  local actual_hash surrounding_drift=false
  release="$(jq -r '.release // empty' "$owner" 2>/dev/null)" || release=""
  [ -n "$release" ] || {
    HC_PORTABLE_EXCLUDE_STATE="corrupt"
    echo "managed excludes: owner release is unavailable"
    return "$HC_ERROR"
  }
  HC_PORTABLE_EXCLUDE_STATE=""
  exclude="$(jq -c '.exclude' "$owner" 2>/dev/null)" || {
    HC_PORTABLE_EXCLUDE_STATE="corrupt"
    echo "managed excludes: owner record has no readable exclude state"
    return "$HC_ERROR"
  }
  path="$(printf '%s\n' "$exclude" | jq -r '.path // empty')" || path=""
  common="$(printf '%s\n' "$exclude" | jq -r '.git_common_dir // empty')" || common=""
  expected_hash="$(printf '%s\n' "$exclude" | jq -r '.after_sha256 // empty')" || expected_hash=""
  expected_exists="$(printf '%s\n' "$exclude" | jq -r '.after_exists // empty')" || expected_exists=""
  expected64="$(printf '%s\n' "$exclude" | jq -r '.after_base64 // empty')" || expected64=""
  before_exists="$(printf '%s\n' "$exclude" | jq -r '.before_exists // empty')" || before_exists=""
  before_hash="$(printf '%s\n' "$exclude" | jq -r '.before_sha256 // empty')" || before_hash=""
  before64="$(printf '%s\n' "$exclude" | jq -r '.before_base64 // empty')" || before64=""
  block64="$(printf '%s\n' "$exclude" | jq -r '.managed_block_base64 // empty')" || block64=""
  block_hash="$(printf '%s\n' "$exclude" | jq -r '.managed_block_sha256 // empty')" || block_hash=""
  managed_by_attachment="$(hc_json_bool "$exclude" managed_by_attachment)" || managed_by_attachment=""
  if [ -z "$path" ] || [ -z "$common" ] || [ -z "$expected_hash" ] || [ -z "$expected64" ] ||
     [ -z "$before_hash" ] || [ -z "$block_hash" ]; then
    HC_PORTABLE_EXCLUDE_STATE="corrupt"
    echo "managed excludes: owner record is incomplete"
    return "$HC_ERROR"
  fi
  root="$(jq -r '.worktree_root // empty' "$owner")" || root=""
  actual_common="$(_attachment_git_common_dir "$root" 2>/dev/null)" || actual_common=""
  if [ -z "$actual_common" ] || [ "$common" != "$actual_common" ] ||
     [ "$path" != "$actual_common/info/exclude" ]; then
    HC_PORTABLE_EXCLUDE_STATE="conflict"
    echo "managed excludes: owner exclude path no longer matches this worktree's Git common directory"
    return "$HC_ERROR"
  fi
  before_file="$(mktemp "${TMPDIR:-/tmp}/trellis-health-exclude.before.XXXXXX")" ||
    { HC_PORTABLE_EXCLUDE_STATE="corrupt"; echo "managed excludes: could not create a verification scratch file"; return "$HC_ERROR"; }
  after_file="$(mktemp "${TMPDIR:-/tmp}/trellis-health-exclude.after.XXXXXX")" ||
    { rm -f "$before_file"; HC_PORTABLE_EXCLUDE_STATE="corrupt"; echo "managed excludes: could not create a verification scratch file"; return "$HC_ERROR"; }
  block_file="$(mktemp "${TMPDIR:-/tmp}/trellis-health-exclude.block.XXXXXX")" ||
    { rm -f "$before_file" "$after_file"; HC_PORTABLE_EXCLUDE_STATE="corrupt"; echo "managed excludes: could not create a verification scratch file"; return "$HC_ERROR"; }
  expected_file="$(mktemp "${TMPDIR:-/tmp}/trellis-health-exclude.expected.XXXXXX")" ||
    { rm -f "$before_file" "$after_file" "$block_file"; HC_PORTABLE_EXCLUDE_STATE="corrupt"; echo "managed excludes: could not create a verification scratch file"; return "$HC_ERROR"; }
  expected_after_file="$(mktemp "${TMPDIR:-/tmp}/trellis-health-exclude.composed.XXXXXX")" ||
    { rm -f "$before_file" "$after_file" "$block_file" "$expected_file"; HC_PORTABLE_EXCLUDE_STATE="corrupt"; echo "managed excludes: could not create a verification scratch file"; return "$HC_ERROR"; }
  trap 'rm -f "$before_file" "$after_file" "$block_file" "$expected_file" "$expected_after_file"' EXIT
  hc_portable_decode_base64 "$before64" > "$before_file" &&
    hc_portable_decode_base64 "$expected64" > "$after_file" &&
    hc_portable_decode_base64 "$block64" > "$block_file" || {
      HC_PORTABLE_EXCLUDE_STATE="corrupt"
      echo "managed excludes: owner block or byte encoding is corrupt"
      return "$HC_ERROR"
    }
  empty_hash="$(hc_portable_sha256_text '')" || return "$HC_ERROR"
  case "$before_exists" in
    true) [ "$(hc_portable_sha256_file "$before_file")" = "$before_hash" ] || {
      HC_PORTABLE_EXCLUDE_STATE="corrupt"; echo "managed excludes: owner before-image hash is corrupt"; return "$HC_ERROR"; } ;;
    false) [ "$(wc -c < "$before_file" | tr -d ' ')" -eq 0 ] && [ "$before_hash" = "$empty_hash" ] || {
      HC_PORTABLE_EXCLUDE_STATE="corrupt"; echo "managed excludes: owner empty before-image is corrupt"; return "$HC_ERROR"; } ;;
    *) HC_PORTABLE_EXCLUDE_STATE="corrupt"; echo "managed excludes: owner before-image state is invalid"; return "$HC_ERROR" ;;
  esac
  hc_portable_expected_exclude_block "$home" "$release" "$payload" "$registry_harnesses" \
    "$(jq -c '.pre_existing // []' "$owner")" > "$expected_file" || {
    HC_PORTABLE_EXCLUDE_STATE="corrupt"
    echo "managed excludes: immutable payload cannot derive the exact native surface block"
    return "$HC_ERROR"
  }
  if [ "$(hc_portable_sha256_file "$block_file")" != "$block_hash" ] ||
     ! cmp -s "$block_file" "$expected_file"; then
    HC_PORTABLE_EXCLUDE_STATE="conflict"
    echo "managed excludes: owner block does not match the exact immutable native surface plan"
    return "$HC_ERROR"
  fi
  case "$managed_by_attachment" in
    true)
      cat "$before_file" > "$expected_after_file" || return "$HC_ERROR"
      size="$(wc -c < "$before_file" | tr -d ' ')" || return "$HC_ERROR"
      if [ "$size" -gt 0 ]; then
        last="$(dd if="$before_file" bs=1 skip=$((size - 1)) count=1 2>/dev/null | od -An -tx1 | tr -d ' \n')" || return "$HC_ERROR"
        [ "$last" = 0a ] || printf '\n' >> "$expected_after_file" || return "$HC_ERROR"
      fi
      cat "$expected_file" >> "$expected_after_file" || return "$HC_ERROR"
      ;;
    false) cp "$before_file" "$expected_after_file" || return "$HC_ERROR" ;;
    *) HC_PORTABLE_EXCLUDE_STATE="corrupt"; echo "managed excludes: owner managed-block state is invalid"; return "$HC_ERROR" ;;
  esac
  if [ "$expected_exists" != true ] ||
     [ "$(hc_portable_sha256_file "$after_file")" != "$expected_hash" ] ||
     ! cmp -s "$after_file" "$expected_after_file"; then
    HC_PORTABLE_EXCLUDE_STATE="corrupt"
    echo "managed excludes: owner after-image does not exactly derive from its immutable block and recorded user bytes"
    return "$HC_ERROR"
  fi
  if [ -L "$path" ] || [ ! -f "$path" ]; then
    HC_PORTABLE_EXCLUDE_STATE="conflict"
    echo "managed excludes: expected immutable block is missing, duplicated, or modified at $path"
    return "$HC_ERROR"
  fi
  block_state="$(hc_portable_exclude_parse "$path" "$expected_file")" || {
    HC_PORTABLE_EXCLUDE_STATE="conflict"
    echo "managed excludes: expected immutable block is missing, duplicated, or modified at $path"
    return "$HC_ERROR"
  }
  [ "$block_state" = one ] || {
    HC_PORTABLE_EXCLUDE_STATE="conflict"
    echo "managed excludes: expected immutable block is missing, duplicated, or modified at $path"
    return "$HC_ERROR"
  }
  actual_hash="$(hc_portable_sha256_file "$path")" || {
    HC_PORTABLE_EXCLUDE_STATE="conflict"
    echo "managed excludes: could not hash $path"
    return "$HC_ERROR"
  }
  if [ "$actual_hash" != "$expected_hash" ] || ! cmp -s "$path" "$expected_after_file"; then
    surrounding_drift=true
  fi
  # shellcheck disable=SC2034  # Out-parameter: doctor reads it after this check returns.
  HC_PORTABLE_EXCLUDE_STATE="ok"
  if [ "$surrounding_drift" = true ]; then
    echo "managed excludes: exact immutable native-surface block matches; surrounding user bytes drifted at $path"
  else
    echo "managed excludes: exact immutable native-surface block and surrounding user bytes match ownership"
  fi
  return "$HC_OK"
)
hc_portable_verify_payload_render_record() (
  local home="$1" owner="$2" payload="$3" record="$4" context="${5:-}"
  local merge template destination mode source expected expected_render render_record artifact_record tmp_root="" before_path before_document after_path reconstructed_path
  local before_exists before64 before_mode before_hash expected_before_hash after64 after_hash
  local actual_root rendered_template reconstruction derived_keys preserved_prefix=false
  trellis_read_nul_fields merge template destination mode < <(jq -j '
    [.merge, .template, .destination, .mode][] | ., "\u0000"' <<< "$record") || return 1
  source="$payload/$template"
  _attachment_canonical_file "$source" || return 1
  case "$merge" in
    replace)
      expected="$(jq -cn --arg path "$destination" \
        --arg sha "$(hc_portable_sha256_file "$source")" --arg mode "$mode" \
        '{path:$path,kind:"file",sha256:$sha,mode:$mode}')" || return 1
      jq -e --arg path "$destination" --argjson expected "$expected" '
        ([.artifacts[] | select(.path == $path)]) == [$expected]
        and ([.renders[] | select(.path == $path)] | length) == 0
      ' "$owner" >/dev/null 2>&1
      return $?
      ;;
    explicit-json)
      actual_root="$(jq -r '.worktree_root' "$owner")" || return 1
      _attachment_canonical_dir "$actual_root" || return 1
      if [ "$destination" = .opencode/opencode.json ] &&
         { [ -e "$actual_root/.opencode/opencode.jsonc" ] || [ -L "$actual_root/.opencode/opencode.jsonc" ]; }; then
        return 1
      fi
      jq -se 'length == 1 and (.[0] | type == "object")' "$source" >/dev/null 2>&1 || return 1
      render_record="$(jq -c --arg path "$destination" '
        [.renders[] | select(.path == $path)]
        | if length == 1 then .[0] else empty end
      ' "$owner")" || return 1
      artifact_record="$(jq -c --arg path "$destination" '
        [.artifacts[] | select(.path == $path)]
        | if length == 1 then .[0] else empty end
      ' "$owner")" || return 1
      [ -n "$render_record" ] && [ -n "$artifact_record" ] || return 1
      trellis_read_nul_fields before_exists before64 before_mode before_hash after64 after_hash < <(jq -j '
        [.before_exists, .before_base64, .before_mode, .before_sha256, .after_base64, .after_sha256][]
        | ., "\u0000"' <<< "$render_record") || return 1
      tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/trellis-health-render.XXXXXX")" || return 1
      trap 'rm -rf "$tmp_root"' EXIT HUP INT TERM
      # The scratch becomes the render's project root, which must be canonical;
      # /tmp and the macOS /var/folders TMPDIR are reached through symlinks.
      tmp_root="$(cd "$tmp_root" && pwd -P)" || return 1
      after_path="$tmp_root/after.json"
      case "$before_exists" in
        true)
          [ "$before_mode" != null ] || return 1
          mkdir -p "$tmp_root/$(dirname "$destination")" || return 1
          before_path="$tmp_root/$destination"
          hc_portable_decode_base64 "$before64" > "$before_path" || return 1
          [ "$(hc_portable_sha256_file "$before_path")" = "$before_hash" ] || return 1
          jq -se 'length == 1 and (.[0] | type == "object")' "$before_path" >/dev/null 2>&1 || return 1
          chmod "$before_mode" "$before_path" || return 1
          before_document="$before_path"
          ;;
        false)
          expected_before_hash="$(hc_portable_sha256_text '')" || return 1
          [ -z "$before64" ] && [ "$before_mode" = null ] && [ "$before_hash" = "$expected_before_hash" ] || return 1
          before_document="$tmp_root/before-document.json"
          printf '{}\n' > "$before_document" || return 1
          ;;
        *) return 1 ;;
      esac
      if jq -e --argjson keys "$(printf '%s\n' "$render_record" | jq -c '.owned_keys')" '
        . as $before | any($keys[]; .path as $p
          | ($p | length) == 2 and $p[0] == "hooks"
            and (($before | getpath($p)) | type) == "array")
      ' "$before_document" >/dev/null 2>&1; then preserved_prefix=true; fi
      if [ -f "$payload/core-rules/native/artifacts.json" ] || [ "$preserved_prefix" = true ]; then
        actual_root="$(jq -r '.worktree_root' "$owner")" || return 1
        _attachment_canonical_dir "$actual_root" || return 1
        _attachment_parent_safe "$actual_root" "$destination" || return 1
        rendered_template="$tmp_root/current-template.json"
        # Concrete native argv roots bind the real attachment, never this
        # verifier's reconstruction scratch directory. The verified payload's
        # own retained companion binds policy; a global management-launcher
        # repin must not invalidate this older checkout's exact source render.
        attachment_contextual_template_render "$source" "$template" "$context" "$actual_root" > "$rendered_template" || return 1
        reconstruction="$(settings_owned_json reconstruct "$before_document" '[]' "$rendered_template")" || return 1
        derived_keys="$(printf '%s\n' "$reconstruction" | jq -c '.owned_keys')" || return 1
        if ! printf '%s\n' "$render_record" | jq -e --argjson keys "$derived_keys" '
          (.owned_keys | sort_by(.path)) == ($keys | sort_by(.path))
        ' >/dev/null; then
          # R2 remains valid after a Claude client upgrade. Reconstruct that
          # canonical fallback too, rather than treating client discovery at
          # health-check time as the historical render selection. Never force
          # R1 on a client below its support floor, or trust recorded argv.
          (
            attachment_claude_on_failure_supported() { return 1; }
            attachment_contextual_template_render "$source" "$template" "$context" "$actual_root"
          ) > "$rendered_template" || return 1
          reconstruction="$(settings_owned_json reconstruct "$before_document" '[]' "$rendered_template")" || return 1
          derived_keys="$(printf '%s\n' "$reconstruction" | jq -c '.owned_keys')" || return 1
          if ! printf '%s\n' "$render_record" | jq -e --argjson keys "$derived_keys" '
               (.owned_keys | sort_by(.path)) == ($keys | sort_by(.path))
             ' >/dev/null && _hc_recorded_claude_supported "$owner"; then
            (
              attachment_claude_on_failure_supported() { return 0; }
              attachment_contextual_template_render "$source" "$template" "$context" "$actual_root"
            ) > "$rendered_template" || return 1
            reconstruction="$(settings_owned_json reconstruct "$before_document" '[]' "$rendered_template")" || return 1
            derived_keys="$(printf '%s\n' "$reconstruction" | jq -c '.owned_keys')" || return 1
          fi
        fi
        printf '%s\n' "$render_record" | jq -e --argjson keys "$derived_keys" \
          --argjson created "$(printf '%s\n' "$reconstruction" | jq -c '.created_paths')" --arg mode "$mode" '
          .merge == "explicit-json" and .mode == $mode and .after_mode == $mode
          and .created_paths == $created
          and ((.owned_keys | sort_by(.path)) == ($keys | sort_by(.path)))
        ' >/dev/null || return 1
        hc_portable_decode_base64 "$after64" > "$after_path" || return 1
        [ "$(hc_portable_sha256_file "$after_path")" = "$after_hash" ] || return 1
        jq -se 'length == 1 and (.[0] | type == "object")' "$after_path" >/dev/null 2>&1 || return 1
        reconstructed_path="$tmp_root/reconstructed.json"
        printf '%s\n' "$reconstruction" | jq -S '.after' > "$reconstructed_path" || return 1
        [ "$(hc_portable_sha256_file "$reconstructed_path")" = "$after_hash" ] || return 1
        cmp -s "$reconstructed_path" "$after_path" || return 1
        printf '%s\n' "$artifact_record" | jq -e --arg mode "$mode" --arg hash "$after_hash" --arg path "$destination" '
          .kind == "file" and .path == $path and .mode == $mode and .sha256 == $hash
        ' >/dev/null || return 1
        _attachment_mode_matches "$actual_root/$destination" "$mode" || return 1
        attach_detach_json_keys_match "$actual_root/$destination" "$derived_keys" || return 1
        return 0
      fi
      expected="$(attach_json_render_plan "$tmp_root" "$payload" "$record" "$context" 2>/dev/null)" || return 1
      expected_render="$(printf '%s\n' "$expected" | jq -c '.render')" || return 1
      hc_portable_decode_base64 "$after64" > "$after_path" || return 1
      [ "$(hc_portable_sha256_file "$after_path")" = "$after_hash" ] || return 1
      jq -se 'length == 1 and (.[0] | type == "object")' "$after_path" >/dev/null 2>&1 || return 1
      reconstructed_path="$tmp_root/reconstructed.json"
      printf '%s\n' "$render_record" |
        jq -eS --slurpfile before "$before_document" '
          def set_owned($document; $path; $value):
            if ($path | length) == 0 then $value
            else $path[0] as $key
              | $document
              | .[$key] = set_owned((.[$key] // {}); $path[1:]; $value)
            end;
          if (
            .owned_keys | type == "array"
            and all(.[];
              (keys | sort) == ["path", "value"]
              and (.path | type == "array" and length > 0)
              and all(.path[]; type == "string")
            )
          ) then
            reduce .owned_keys[] as $owned_key ($before[0];
              set_owned(.; $owned_key.path; $owned_key.value)
            )
          else error("invalid owned keys")
          end
        ' > "$reconstructed_path" 2>/dev/null || return 1
      [ "$(hc_portable_sha256_file "$reconstructed_path")" = "$after_hash" ] || return 1
      printf '%s\n' "$render_record" | trellis_jq -e --arg mode "$mode" --argjson expected "$expected_render" '
        .merge == "explicit-json"
        and .mode == $mode
        and .after_mode == $mode
        and .before_exists == $expected.before_exists
        and .before_sha256 == $expected.before_sha256
        and .before_base64 == $expected.before_base64
        and .before_mode == $expected.before_mode
        and .created_paths == $expected.created_paths
        and (([.owned_keys[].path] | sort) == ([$expected.owned_keys[].path] | sort))
      ' >/dev/null 2>&1 || return 1
      printf '%s\n' "$artifact_record" | trellis_jq -e --arg mode "$mode" --argjson render "$render_record" '
        .kind == "file"
        and .path == $render.path
        and .mode == $render.after_mode
        and .mode == $mode
        and .sha256 == $render.after_sha256
      ' >/dev/null 2>&1
      return $?
      ;;
    *) return 1 ;;
  esac
)

# Positive-only batch verifier for explicit-json renders under a native-bearing
# payload: runs reconstruct + after-byte/sha256/artifact checks + live owned-key
# verification for every render in one Python process using the same
# _settings_owned_json_program authority. Any miss (R2 fallback, non-explicit-json
# merge, formatting difference, or error) returns 10 and the per-record shell
# loop decides.
_hc_portable_verify_payload_renders_batch() {
  local owner="$1" payload="$2" plan="$3" context="$4" deferred="$5"
  local actual_root tmp_root="" rows_file="" settings merge template destination mode source idx=0 rendered
  local -a batch_args=() render_triples=()
  [ -f "$payload/core-rules/native/artifacts.json" ] || return 10
  declare -F _settings_owned_json_program >/dev/null 2>&1 || return 10
  command -v python3 >/dev/null 2>&1 || return 10
  actual_root="$(jq -r '.worktree_root' "$owner" 2>/dev/null)" || return 10
  _attachment_canonical_dir "$actual_root" || return 10
  tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/trellis-health-render-batch.XXXXXX")" || return 10
  rows_file="$tmp_root/render-rows.nul"
  if ! printf '%s\n' "$plan" | trellis_jq -j --argjson deferred "$deferred" '
    .artifacts[]
    | select(.kind == "render")
    | .destination as $d | select(($deferred | index($d)) == null)
    | .merge, "\u0000", .template, "\u0000", .destination, "\u0000", .mode, "\u0000"' > "$rows_file" 2>/dev/null; then
    rm -rf "$tmp_root"; return 10
  fi
  merge=""
  while IFS= read -r -d '' merge; do
    if ! { IFS= read -r -d '' template && IFS= read -r -d '' destination && IFS= read -r -d '' mode; }; then
      rm -rf "$tmp_root"; return 10
    fi
    source="$payload/$template"
    if ! _attachment_canonical_file "$source"; then
      rm -rf "$tmp_root"; return 10
    fi
    case "$merge" in
      replace)
        batch_args+=(replace "$destination" "$mode" "$source" "")
        idx=$((idx + 1))
        ;;
      explicit-json)
        if ! _attachment_parent_safe "$actual_root" "$destination"; then
          rm -rf "$tmp_root"; return 10
        fi
        if [ "$destination" = .opencode/opencode.json ] &&
           { [ -e "$actual_root/.opencode/opencode.jsonc" ] || [ -L "$actual_root/.opencode/opencode.jsonc" ]; }; then
          rm -rf "$tmp_root"; return 10
        fi
        rendered="$tmp_root/rendered-$idx.json"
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
    return 0
  fi
  if [ "${#render_triples[@]}" -gt 0 ]; then
    if ! { [ -n "$context" ] && [ "$context" != null ] &&
           declare -F attachment_contextual_template_render_batch >/dev/null 2>&1 &&
           attachment_contextual_template_render_batch "$context" "$actual_root" "${render_triples[@]}"; }; then
      local r_i=0
      while [ "$r_i" -lt "${#render_triples[@]}" ]; do
        if ! attachment_contextual_template_render "${render_triples[$r_i]}" "${render_triples[$((r_i + 1))]}" "$context" "$actual_root" > "${render_triples[$((r_i + 2))]}" 2>/dev/null; then
          rm -rf "$tmp_root"; return 10
        fi
        r_i=$((r_i + 3))
      done
    fi
  fi
  settings="$(_settings_owned_json_program)" || { rm -rf "$tmp_root"; return 10; }
  if /usr/bin/env TRELLIS_SETTINGS_OWNED_JSON_PROGRAM="$settings" LC_ALL=C python3 -B -I - "$owner" "$actual_root" "${batch_args[@]}" <<'PY'
import base64, copy, hashlib, json, os, stat, sys

owner_path, actual_root = sys.argv[1:3]
items = sys.argv[3:]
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

def read_single_object(path):
    with open(path, "rb") as f:
        raw = f.read()
    obj = ns["parse"](raw.decode("utf-8"))
    if type(obj) is not dict or not jq_safe_json(obj):
        raise ValueError("not jq-safe object")
    return obj, raw

try:
    owner, _ = read_single_object(owner_path)
    renders = owner.get("renders")
    artifacts = owner.get("artifacts")
    if type(renders) is not list or type(artifacts) is not list:
        sys.exit(10)
    empty_sha = sha256_bytes(b"")
    for i in range(0, len(items), 5):
        merge_kind, dest, mode, source_path, rendered_path = items[i:i + 5]
        if merge_kind == "replace":
            with open(source_path, "rb") as f:
                src_sha = sha256_bytes(f.read())
            am = [a for a in artifacts if type(a) is dict and a.get("path") == dest]
            rm = [r for r in renders if type(r) is dict and r.get("path") == dest]
            if len(am) != 1 or len(rm) != 0:
                sys.exit(10)
            if not ns["same"](am[0], {"path": dest, "kind": "file", "sha256": src_sha, "mode": mode}):
                sys.exit(10)
            continue
        read_single_object(source_path)
        rm = [r for r in renders if type(r) is dict and r.get("path") == dest]
        am = [a for a in artifacts if type(a) is dict and a.get("path") == dest]
        if len(rm) != 1 or len(am) != 1:
            sys.exit(10)
        rr, ar = rm[0], am[0]
        before_exists = rr.get("before_exists")
        before64 = rr.get("before_base64")
        before_mode = rr.get("before_mode")
        before_hash = rr.get("before_sha256")
        after64 = rr.get("after_base64")
        after_hash = rr.get("after_sha256")
        if before_exists is True:
            if before_mode is None or type(before64) is not str:
                sys.exit(10)
            before_bytes = base64.b64decode(before64.encode("ascii"), validate=True)
            if sha256_bytes(before_bytes) != before_hash:
                sys.exit(10)
            base = ns["parse"](before_bytes.decode("utf-8"))
            if type(base) is not dict or not jq_safe_json(base):
                sys.exit(10)
        elif before_exists is False:
            if before64 != "" or before_mode is not None or before_hash != empty_sha:
                sys.exit(10)
            base = {}
        else:
            sys.exit(10)
        template, _ = read_single_object(rendered_path)
        t_leaves = ns["leaves"](template)
        ns["event_ownership"] = {tuple(k["path"]) for k in t_leaves if ns["event_path"](k["path"])}
        residual = copy.deepcopy(base)
        for key in t_leaves:
            p = key["path"]
            if ns["event_path"](p) and ns["restored_event_prefix"](ns["lookup"](base, p), key):
                rest = ns["event_residual"](ns["lookup"](base, p), key["value"])
                if rest:
                    ns["set_path"](residual, p, rest)
                else:
                    ns["delete_path"](residual, p)
        saved_argv = sys.argv
        sys.argv = ["reconstruct"]
        try:
            after_obj = ns["merge"](residual, template)
        finally:
            sys.argv = saved_argv
        if not jq_safe_json(after_obj):
            sys.exit(10)
        derived_keys = t_leaves
        created_paths = [list(p) for p in sorted({tuple(p) for p in ns["objects"](template) if ns["lookup"](base, p) is ns["missing"]})]
        if (rr.get("merge") != "explicit-json" or rr.get("mode") != mode or rr.get("after_mode") != mode
                or not ns["same"](rr.get("created_paths"), created_paths)):
            sys.exit(10)
        rec_keys = rr.get("owned_keys")
        if type(rec_keys) is not list:
            sys.exit(10)
        if not all(type(x) is dict and type(x.get("path")) is list and all(type(seg) is str for seg in x["path"]) for x in rec_keys):
            sys.exit(10)
        if not ns["same"](sorted(rec_keys, key=lambda x: x["path"]), sorted(derived_keys, key=lambda x: x["path"])):
            sys.exit(10)
        if type(after64) is not str:
            sys.exit(10)
        after_bytes = base64.b64decode(after64.encode("ascii"), validate=True)
        if sha256_bytes(after_bytes) != after_hash:
            sys.exit(10)
        after_parsed = ns["parse"](after_bytes.decode("utf-8"))
        if type(after_parsed) is not dict or not jq_safe_json(after_parsed):
            sys.exit(10)
        reconstructed_bytes = (json.dumps(after_obj, sort_keys=True, indent=2, ensure_ascii=False) + "\n").encode("utf-8")
        if reconstructed_bytes != after_bytes or sha256_bytes(reconstructed_bytes) != after_hash:
            sys.exit(10)
        if not ns["same"](ar, {"kind": "file", "path": dest, "mode": mode, "sha256": after_hash}):
            sys.exit(10)
        live_path = os.path.join(actual_root, dest)
        st = os.lstat(live_path)
        if not stat.S_ISREG(st.st_mode) or format(stat.S_IMODE(st.st_mode), "o") != mode.lstrip("0"):
            sys.exit(10)
        live_obj, _ = read_single_object(live_path)
        ns["valid_owned"](derived_keys)
        ns["event_ownership"] = {tuple(k["path"]) for k in derived_keys if ns["event_path"](k["path"])}
        if ns["detail"](live_obj, derived_keys):
            sys.exit(10)
except Exception:
    sys.exit(10)
PY
  then
    rm -rf "$tmp_root"
    return 0
  fi
  rm -rf "$tmp_root"
  return 10
}

hc_portable_verify_payload_renders() (
  local home="$1" owner="$2" payload="$3" plan="$4"
  local runtime_lib runtime_script context="" expected_paths actual_paths record deferred
  runtime_lib="$payload/scripts/lib/attachment.sh"
  runtime_script="$payload/scripts/attach-project.sh"
  _attachment_canonical_file "$runtime_lib" || return 1
  _attachment_canonical_file "$runtime_script" || return 1
  # shellcheck disable=SC1090  # Path is resolved at runtime by design: an installed release
  # is the only authority, so this must never be a constant checkout path.
  . "$runtime_lib" || return 1
  # shellcheck disable=SC1090  # Path is resolved at runtime by design: an installed release
  # is the only authority, so this must never be a constant checkout path.
  . "$runtime_script" || return 1
  type attachment_contextual_render_required >/dev/null 2>&1 ||
    type attachment_contextual_template_render >/dev/null 2>&1 ||
    type attachment_contextual_render_context_validate >/dev/null 2>&1 ||
    type attach_json_render_plan >/dev/null 2>&1 || return 1
  deferred="$(jq -c '[(.pre_existing // [])[].path]' "$owner")" || return 1
  expected_paths="$(printf '%s\n' "$plan" | trellis_jq -cS --argjson deferred "$deferred" '
    [.artifacts[]
     | select(.kind == "render" and .merge == "explicit-json")
     | .destination
     | . as $d | select(($deferred | index($d)) == null)] | sort
  ')" || return 1
  actual_paths="$(jq -cS '[.renders[] | .path] | sort' "$owner")" || return 1
  [ "$actual_paths" = "$expected_paths" ] || return 1
  if attachment_contextual_render_required "$plan"; then
    context="$(hc_portable_owner_render_context "$home" "$owner")" || return 1
  elif ! jq -e '(has("render_context") | not) or .render_context == null' "$owner" >/dev/null 2>&1; then
    return 1
  fi
  if _hc_portable_verify_payload_renders_batch "$owner" "$payload" "$plan" "$context" "$deferred"; then
    return 0
  fi
  local fallback_file=""
  fallback_file="$(mktemp "${TMPDIR:-/tmp}/trellis-health-render-fallback.XXXXXX")" || return 1
  if ! printf '%s\n' "$plan" | trellis_jq -j --argjson deferred "$deferred" '
    .artifacts[]
    | select(.kind == "render")
    | .destination as $d | select(($deferred | index($d)) == null)
    | tojson, "\u0000"' > "$fallback_file"; then
    rm -f "$fallback_file"
    return 1
  fi
  record=""
  while IFS= read -r -d '' record; do
    [ -n "$record" ] || { record=""; continue; }
    hc_portable_verify_payload_render_record "$home" "$owner" "$payload" "$record" "$context" || {
      rm -f "$fallback_file"
      return 1
    }
    record=""
  done < "$fallback_file"
  rm -f "$fallback_file"
  [ -z "$record" ] || return 1
)

# Attach defers three leaf shapes to the project and records them on the owner
# (attach_deferred_leaves in scripts/attach-project.sh). Doctor cannot take that
# record on trust: a forged or stale entry would otherwise hide a leaf that is
# genuinely missing. So re-derive the SAME decision from the immutable manifest
# and the checkout — the entry has to name a leaf the manifest still plans, in
# the shape that qualifies for deferral, and the checkout still has to hold it.
#
# The re-derivation is per RECORDED REASON, not merely per kind, and the two
# symlink reasons are mutually exclusive by construction — one needs a symlink
# at the destination, the other a regular file. So an authored `AGENTS.md` that
# is later deleted fails (nothing qualifies), and one later REPLACED by the
# managed symlink also fails: the checkout now derives `pre-existing-symlink`
# while the owner still claims `project-authored-file`, and a leaf that changed
# shape under a live attachment is drift the operator should see, not a state
# doctor should quietly re-label.
hc_portable_deferred_leaves_still_justified() {
  local root="$1" payload="$2" plan="$3" deferred="$4" project_claude="$5"
  local entry kind path target reason record
  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    kind="$(printf '%s\n' "$entry" | jq -r '.kind')" || return 1
    path="$(printf '%s\n' "$entry" | jq -r '.path')" || return 1
    target="$(printf '%s\n' "$entry" | jq -r '.target // ""')" || return 1
    reason="$(printf '%s\n' "$entry" | jq -r '.reason')" || return 1
    case "$kind" in
      symlink)
        printf '%s\n' "$plan" | jq -e --arg path "$path" --arg target "$target" --argjson project_claude "$project_claude" '
          [.artifacts[]
           | select(.kind == "symlink" and .destination == $path)
           | (if .source_scope == "project"
              then (if $project_claude then .target else .fallback_target end)
              else .target end)] == [$target]
        ' >/dev/null 2>&1 || return 1
        case "$reason" in
          pre-existing-symlink)
            _attachment_symlink_matches "$root/$path" "$target" || return 1
            ;;
          project-authored-file)
            record="$(printf '%s\n' "$plan" | jq -c --arg path "$path" '
              first(.artifacts[] | select(.kind == "symlink" and .destination == $path))')" || return 1
            [ -n "$record" ] || return 1
            _attachment_symlink_destination_authored "$record" "$root" "$payload" "$path" || return 1
            ;;
          *) return 1 ;;
        esac
        ;;
      file)
        printf '%s\n' "$plan" | jq -e --arg path "$path" '
          [.artifacts[]
           | select(.kind == "render" and .destination == $path and (.render_if_absent // false))]
          | length == 1
        ' >/dev/null 2>&1 || return 1
        [ -e "$root/$path" ] || [ -L "$root/$path" ] || return 1
        ;;
      *) return 1 ;;
    esac
  done < <(printf '%s\n' "$deferred" | jq -c '.[]')
  return 0
}

HC_PORTABLE_SURFACE_STATE=""
hc_portable_native_surfaces() (
  local home="$1" owner="$2" payload="$3" registry_harnesses="$4" root owner_harnesses normalized_registry
  local expected actual plan project_claude=false harness deferred release
  local -a harnesses=()
  HC_PORTABLE_SURFACE_STATE=""
  if [ "$_HC_DIAG_OWNER_FIELDS_READY" = 1 ] && [ "$_HC_DIAG_OWNER_PATH" = "$owner" ]; then
    release="$_HC_DIAG_OWNER_RELEASE"
  else
    release="$(jq -r '.release // empty' "$owner" 2>/dev/null)" || release=""
  fi
  if [ -z "$release" ]; then
    HC_PORTABLE_SURFACE_STATE="corrupt"
    echo "native surfaces: owner release is unavailable"
    return "$HC_ERROR"
  fi
  normalized_registry="$(hc_portable_normalize_harnesses "$registry_harnesses")" || {
    HC_PORTABLE_SURFACE_STATE="conflict"
    echo "native surfaces: registry harness selection is empty or invalid"
    return "$HC_ERROR"
  }
  if [ "$_HC_DIAG_OWNER_FIELDS_READY" = 1 ] && [ "$_HC_DIAG_OWNER_PATH" = "$owner" ]; then
    root="$_HC_DIAG_OWNER_ROOT"
  else
    root="$(jq -r '.worktree_root' "$owner" 2>/dev/null)" || root=""
  fi
  if [ -z "$root" ] || [ -L "$root" ] || [ ! -d "$root" ]; then
    HC_PORTABLE_SURFACE_STATE="corrupt"
    echo "native surfaces: owner worktree root is unavailable or symlinked"
    return "$HC_ERROR"
  fi
  if [ "$_HC_DIAG_OWNER_FIELDS_READY" = 1 ] && [ "$_HC_DIAG_OWNER_PATH" = "$owner" ]; then
    owner_harnesses="$_HC_DIAG_OWNER_HARNESSES"
  else
    owner_harnesses="$(jq -cS '
    if .schema_version == 2 then
      (.harnesses | unique | sort)
    else
      (.artifacts + (.pre_existing // [])) as $leaves
      | (any($leaves[]; .path | startswith(".pi/"))) as $has_pi
      | [$leaves[]
        | if (.path | startswith(".codex/")) then "codex"
          elif (.path | startswith(".pi/")) then "pi"
          elif (.path | startswith(".claude/")) then "claude"
          elif (($has_pi | not) and (.path == "AGENTS.md" or (.path | startswith(".agents/")))) then "codex"
          else empty end] | unique | sort
    end
    ' "$owner" 2>/dev/null)" || owner_harnesses=""
  fi
  if [ "$owner_harnesses" != "$normalized_registry" ]; then
    HC_PORTABLE_SURFACE_STATE="conflict"
    echo "native surfaces: registry harness selection does not exactly match the committed attachment owner"
    return "$HC_ERROR"
  fi
  while IFS= read -r harness; do harnesses+=("$harness"); done < <(printf '%s\n' "$normalized_registry" | jq -r '.[]')
  if [ -f "$root/CLAUDE.md" ] && [ ! -L "$root/CLAUDE.md" ]; then project_claude=true; fi
  plan="$(hc_portable_payload_surface_plan "$home" "$release" "$payload" "${harnesses[@]}")" || {
    HC_PORTABLE_SURFACE_STATE="corrupt"
    echo "native surfaces: installed immutable inheritance manifest is invalid for this attachment"
    return "$HC_ERROR"
  }
  if [ "$_HC_DIAG_OWNER_FIELDS_READY" = 1 ] && [ "$_HC_DIAG_OWNER_PATH" = "$owner" ]; then
    deferred="$_HC_DIAG_OWNER_DEFERRED"
  else
    deferred="$(jq -c '.pre_existing // []' "$owner" 2>/dev/null)" || deferred=""
  fi
  if [ -z "$deferred" ]; then
    HC_PORTABLE_SURFACE_STATE="corrupt"
    echo "native surfaces: owner record has no readable project-owned deferral list"
    return "$HC_ERROR"
  fi
  if ! hc_portable_deferred_leaves_still_justified "$root" "$payload" "$plan" "$deferred" "$project_claude"; then
    HC_PORTABLE_SURFACE_STATE="conflict"
    echo "native surfaces: a leaf recorded as project-owned no longer matches the immutable manifest or the checkout"
    return "$HC_ERROR"
  fi
  expected="$(printf '%s\n' "$plan" | trellis_jq -cS --arg payload "$payload" --argjson project_claude "$project_claude" --argjson deferred "$deferred" '
    .artifacts as $artifacts
    | ($deferred | map(.path)) as $skip
    | ([{path:".trellis/runtime",kind:"symlink",target:$payload}]
       + [$artifacts[] | select(.kind == "symlink") | .destination as $d | select(($skip | index($d)) == null)
          | {path:.destination,kind:"symlink",
             target:(if .source_scope == "project"
                     then (if $project_claude then .target else .fallback_target end)
                     else .target end)}]
       + [$artifacts[] | select(.kind == "render") | .destination as $d | select(($skip | index($d)) == null)
          | {path:.destination,kind:"file",target:null}])
    | sort_by(.path, .kind)
  ')" || {
    HC_PORTABLE_SURFACE_STATE="corrupt"
    echo "native surfaces: could not normalize installed inheritance manifest"
    return "$HC_ERROR"
  }
  if [ "$_HC_DIAG_OWNER_FIELDS_READY" = 1 ] && [ "$_HC_DIAG_OWNER_PATH" = "$owner" ]; then
    actual="$_HC_DIAG_OWNER_LEAVES"
  else
    actual="$(jq -cS '
      [.artifacts[]
       | select(.kind != "parent" and .kind != "directory")
       | {path:.path,kind:.kind,target:(.target // null)}]
      | sort_by(.path, .kind)
    ' "$owner" 2>/dev/null)" || actual=""
  fi
  if [ "$actual" != "$expected" ]; then
    HC_PORTABLE_SURFACE_STATE="conflict"
    echo "native surfaces: committed leaves differ from the exact immutable inheritance manifest"
    return "$HC_ERROR"
  fi
  if ! hc_portable_verify_payload_renders "$home" "$owner" "$payload" "$plan"; then
    HC_PORTABLE_SURFACE_STATE="conflict"
    echo "native surfaces: committed render bytes, ownership, or live owned keys are invalid"
    return "$HC_ERROR"
  fi
  # shellcheck disable=SC2034  # Out-parameter: doctor reads it after this check returns.
  HC_PORTABLE_SURFACE_STATE="ok"
  echo "native surfaces: $(printf '%s\n' "$normalized_registry" | jq -r 'join(", ")') match the selected immutable harness manifest"
  return "$HC_OK"
)

# health_checks_missing_leaves <project-root> [registry-harnesses-json]
#                              [trellis-home] [release]
#
# Installed runtimes are expanded through the descriptor-verified in-memory
# planner. The management checkout is the sole no-anchor exception: its already
# loaded planner and tracked manifest are its own authority.
health_checks_missing_leaves() (
  local root="$1" registry_harnesses="${2:-}" home="${3:-}" release="${4:-}"
  local runtime payload manifest normalized plan directories destinations installed=false
  local destination joined="" harness
  local -a harnesses=() missing=()

  runtime="$root/.trellis/runtime"
  if [ -L "$runtime" ]; then
    installed=true
    payload="$(CDPATH='' cd "$runtime" 2>/dev/null && pwd -P)" || {
      echo "manifest leaves: not checked because the installed runtime anchor is unavailable"
      return "$HC_INFO"
    }
    _attachment_canonical_dir "$payload" || {
      echo "manifest leaves: not checked because the installed runtime payload is not canonical"
      return "$HC_INFO"
    }
    if [ -z "$home" ] || [ -z "$release" ]; then
      echo "manifest leaves: installed release authority is unavailable"
      return "$HC_ERROR"
    fi
  elif [ -e "$runtime" ]; then
    echo "manifest leaves: not checked because the runtime anchor is not a symlink"
    return "$HC_INFO"
  elif _attachment_canonical_file "$root/trellis.config.json" &&
       _attachment_canonical_file "$root/core-rules/inheritance-manifest.json" &&
       _attachment_canonical_file "$root/scripts/lib/surface-plan.sh"; then
    payload="$root"
  else
    echo "manifest leaves: not checked because this project has no installed runtime anchor"
    return "$HC_INFO"
  fi

  if [ -n "$registry_harnesses" ]; then
    normalized="$(hc_portable_normalize_harnesses "$registry_harnesses")" || {
      echo "manifest leaves: registry harness selection is empty or invalid"
      return "$HC_ERROR"
    }
  else
    normalized='["claude","codex"]'
  fi
  while IFS= read -r harness; do
    [ -n "$harness" ] && harnesses+=("$harness")
  done < <(printf '%s\n' "$normalized" | jq -r '.[]')

  if [ "$installed" = true ]; then
    plan="$(hc_portable_payload_surface_plan "$home" "$release" "$payload" "${harnesses[@]}")" || {
      echo "manifest leaves: installed inheritance manifest could not be expanded"
      return "$HC_ERROR"
    }
  else
    manifest="$payload/core-rules/inheritance-manifest.json"
    _attachment_canonical_file "$manifest" || {
      echo "manifest leaves: source inheritance manifest is unavailable"
      return "$HC_ERROR"
    }
    plan="$(surface_plan_emit "$payload" "${harnesses[@]}")" || {
      echo "manifest leaves: source inheritance manifest could not be expanded"
      return "$HC_ERROR"
    }
    plan="$(hc_portable_surface_plan_metadata "$plan" "$payload")" || {
      echo "manifest leaves: source inheritance metadata is invalid"
      return "$HC_ERROR"
    }
  fi
  directories="$(printf '%s\n' "$plan" | jq -cS '.source_child_directories')" || {
    echo "manifest leaves: installed skill, command, and agent declarations are invalid"
    return "$HC_ERROR"
  }
  destinations="$(printf '%s\n' "$plan" | trellis_jq -r --argjson directories "$directories" '
    [.artifacts[]
     | select(.kind == "symlink")
     | .destination as $destination
     | select([$directories[] as $directory
               | $destination | startswith($directory + "/")] | any)
     | $destination]
    | unique | sort | .[]
  ' 2>/dev/null)" || {
    echo "manifest leaves: expanded skill, command, and agent leaves are invalid"
    return "$HC_ERROR"
  }

  while IFS= read -r destination; do
    [ -n "$destination" ] || continue
    [ -e "$root/$destination" ] || [ -L "$root/$destination" ] || missing+=("$destination")
  done <<EOF
$destinations
EOF

  if [ "${#missing[@]}" -eq 0 ]; then
    echo "manifest leaves: all declared skill, command, and agent leaves are present"
    return "$HC_OK"
  fi
  for destination in "${missing[@]}"; do
    joined="${joined}${joined:+, }$destination"
  done
  echo "manifest leaves: missing declared leaf(s): $joined — detach then attach the project to render the installed release manifest"
  return "$HC_ERROR"
)

# hc_portable_attachment
# The strict local attachment predicate used by show-config.  A display may
# mention an attachment only after the exact registry/owner binding, immutable
# payload, managed excludes, native leaves/renders/runtime, and managed hooks
# all validate against the selected local state.
HC_PORTABLE_ATTACHMENT_RELEASE_PATH=""
HC_PORTABLE_ATTACHMENT_STATE=""
hc_portable_attachment() {
  local home="$1" owner="$2" root="$3" fleet="$4" project_id="$5"
  local checkout_id="$6" worktree_id="$7" attachment_id="$8" release="$9"
  local harness_list="${10}" release_path
  HC_PORTABLE_ATTACHMENT_RELEASE_PATH=""
  HC_PORTABLE_ATTACHMENT_STATE=""
  _hc_portable_owner_scope_begin "$home" "$owner" || return "$HC_ERROR"
  hc_portable_owner "$home" "$owner" "$root" "$fleet" "$project_id" \
    "$checkout_id" "$worktree_id" "$attachment_id" "$release" || return "$HC_ERROR"
  if ! _hc_portable_owner_capture_surface_fields "$owner"; then
    HC_PORTABLE_OWNER_STATE="corrupt"
    echo "attachment ownership: owner changed while the diagnostic was running"
    return "$HC_ERROR"
  fi
  if [ "$HC_PORTABLE_OWNER_STATE" != attached ]; then
    echo "attachment: exact owner verification did not reach an attached state"
    return "$HC_ERROR"
  fi
  hc_portable_release "$home" "$release" || return "$HC_ERROR"
  if ! release_path="$(TRELLIS_HOME="$home" release_store_locate "$release" 2>/dev/null)"; then
    echo "attachment: verified immutable release disappeared before strict attachment verification"
    return "$HC_ERROR"
  fi
  # Excludes and native surfaces expand the same plan: the registry harness
  # selection over this owner's release, which hc_portable_owner matched.
  local normalized harness
  local -a harnesses=()
  if normalized="$(hc_portable_normalize_harnesses "$harness_list")"; then
    while IFS= read -r harness; do
      [ -n "$harness" ] && harnesses+=("$harness")
    done < <(printf '%s\n' "$normalized" | jq -r '.[]')
    [ "${#harnesses[@]}" -eq 0 ] ||
      hc_portable_surface_plan_pin "$home" "$release" "$release_path/payload" "${harnesses[@]}" || :
  fi
  hc_portable_excludes "$home" "$owner" "$release_path/payload" "$harness_list" ||
    return "$HC_ERROR"
  hc_portable_native_surfaces "$home" "$owner" "$release_path/payload" "$harness_list" || return "$HC_ERROR"
  # shellcheck disable=SC2034  # Out-parameter: doctor reads it after this check returns.
  HC_PORTABLE_ATTACHMENT_RELEASE_PATH="$release_path"
  # shellcheck disable=SC2034  # Out-parameter: doctor reads it after this check returns.
  HC_PORTABLE_ATTACHMENT_STATE="attached"
  echo "attachment: exact registry, owner, immutable payload, excludes, native surfaces, and managed hooks match"
  return "$HC_OK"
}

# Only unambiguously generated compatibility artifacts count. A project-owned
# CLAUDE.md, .claude/, or .agents/ directory alone is never legacy.
hc_portable_legacy_marker() {
  local root="$1" path target
  for path in ".trellis.config.json" ".claude/rules/se-core.md" ".agents/rules/se-core.md"; do
    if [ -e "$root/$path" ] || [ -L "$root/$path" ]; then printf '%s\n' "$path"; return 0; fi
  done
  for path in ".claude/rules/trellis.md" ".agents/rules/trellis.md"; do
    if [ -L "$root/$path" ]; then
      target="$(readlink "$root/$path" 2>/dev/null || true)"
      case "$target" in */core-rules/CLAUDE.md)
        case "$target" in */.trellis/runtime/*) ;; *) printf '%s\n' "$path"; return 0 ;; esac ;;
      esac
    fi
  done
  if [ -f "$root/CLAUDE.md" ] && [ ! -L "$root/CLAUDE.md" ] &&
     /usr/bin/env LC_ALL=C grep -Eq '^@/.*/core-rules/CLAUDE\.md$' "$root/CLAUDE.md"; then printf '%s\n' 'CLAUDE.md'; return 0; fi
  if [ -f "$root/.gitignore" ] && [ ! -L "$root/.gitignore" ] &&
     /usr/bin/env LC_ALL=C grep -qF '# --- Trellis inheritance symlinks' "$root/.gitignore"; then printf '%s\n' '.gitignore'; return 0; fi
  return 1
}

HC_PORTABLE_LAYOUT=""
HC_PORTABLE_LAYOUT_MARKER=""
hc_portable_layout() {
  local root="$1" owner_state="${2:-missing}" registry_project_id="${3:-}" manifest="$1/.trellis.json"
  local manifest_state="absent" manifest_project_id="" marker runtime_present=false
  HC_PORTABLE_LAYOUT=""
  HC_PORTABLE_LAYOUT_MARKER=""
  if [ -e "$manifest" ] || [ -L "$manifest" ]; then
    if [ -L "$manifest" ] || [ ! -f "$manifest" ] ||
       ! manifest_project_id="$(local_registry_manifest_project_id "$manifest" 2>/dev/null)"; then
      manifest_state="corrupt"
    elif [ -n "$registry_project_id" ] && [ "$manifest_project_id" != "$registry_project_id" ]; then
      manifest_state="corrupt"
    else
      manifest_state="portable"
    fi
  fi
  marker="$(hc_portable_legacy_marker "$root" 2>/dev/null || true)"
  # shellcheck disable=SC2034  # Out-parameter: doctor reads it after this check returns.
  [ -n "$marker" ] && HC_PORTABLE_LAYOUT_MARKER="$marker"
  if [ -e "$root/.trellis/runtime" ] || [ -L "$root/.trellis/runtime" ]; then runtime_present=true; fi
  if [ "$manifest_state" = corrupt ]; then
    HC_PORTABLE_LAYOUT="corrupt"
    echo "layout: corrupt portable project manifest at .trellis.json (missing/invalid or project_id disagrees with local registry)"
    return "$HC_ERROR"
  fi
  case "$owner_state" in
    missing|attached|runtime-missing) ;;
    *)
      HC_PORTABLE_LAYOUT="corrupt"
      echo "layout: corrupt — local attachment ownership is $owner_state, not repairable automatically"
      return "$HC_ERROR"
      ;;
  esac
  if [ -n "$marker" ] && { [ "$manifest_state" = portable ] || [ "$runtime_present" = true ] || [ "$owner_state" = attached ] || [ "$owner_state" = runtime-missing ]; }; then
    HC_PORTABLE_LAYOUT="mixed/conflict"
    echo "layout: mixed/conflict — portable attachment coexists with explicit compatibility artifact $marker"
    return "$HC_ERROR"
  fi
  if [ -n "$marker" ]; then
    HC_PORTABLE_LAYOUT="compatibility-legacy"
    echo "layout: explicit compatibility legacy ($marker) — run trellis migrate --prepare before portable attach"
    return "$HC_WARN"
  fi
  case "$owner_state" in
    attached|runtime-missing)
      if [ "$manifest_state" != portable ]; then
        HC_PORTABLE_LAYOUT="corrupt"
        echo "layout: corrupt — committed attachment lacks its portable manifest"
        return "$HC_ERROR"
      fi
      HC_PORTABLE_LAYOUT="portable-attached"
      if [ "$runtime_present" = true ]; then echo "layout: portable-attached"; return "$HC_OK"; fi
      echo "layout: portable-attached with a missing Trellis runtime anchor"
      return "$HC_ERROR"
      ;;
    missing)
      if [ "$runtime_present" = true ]; then
        HC_PORTABLE_LAYOUT="corrupt"
        echo "layout: corrupt — runtime anchor exists without exact committed ownership"
        return "$HC_ERROR"
      fi
      if [ "$manifest_state" = portable ]; then
        HC_PORTABLE_LAYOUT="inert-non-user"
        echo "layout: inert non-user portable manifest (not locally attached)"
        return "$HC_OK"
      fi
      # shellcheck disable=SC2034  # Out-parameter: doctor reads it after this check returns.
      HC_PORTABLE_LAYOUT="inert-non-user"
      echo "layout: inert non-user (no Trellis local attachment)"
      return "$HC_OK"
      ;;
  esac
}

# ===========================================================================
# ANTI-SLOP PRESENCE (spec 037-anti-slop, plan §4 file 17 — criterion C7).
# ===========================================================================

# hc_anti_slop_config_marker <project> <marker> <candidate-relpath...>
# Prints the first root-level candidate that carries the literal marker; status 1
# when none does. Root-level only, one grep per existing candidate: doctor sweeps
# every registered row, so this stays O(configs) and never walks a tree.
hc_anti_slop_config_marker() {
  local proj="$1" marker="$2" f
  shift 2
  for f in "$@"; do
    [ -f "$proj/$f" ] || continue
    if grep -qF "$marker" "$proj/$f" 2>/dev/null; then
      printf '%s\n' "$f"
      return 0
    fi
  done
  return 1
}

# hc_anti_slop_profile <project>
# READ-ONLY presence report for the anti-slop tier: is a language profile config
# installed, and is `gate_profiles.anti_slop.posture` declared in .trellis.json.
# Reports presence ONLY — it never repairs, never installs, and never returns
# HC_ERROR/HC_WARN, so it cannot fail a row or move doctor's exit. v1 is the
# advisory era (spec §4 non-goal: no blocking enforcement), so ABSENCE is HC_INFO,
# not a warning: most projects have not been rolled out to yet and a warning per
# row would be exactly the warning-fatigue the spec's failure persona names.
# Only `present config + valid posture` is HC_OK.
#
# Detection keys off each profile's own greppable marker, because the profiles
# ship as FRAGMENTS merged into a project's existing config (skills/anti-slop/
# profiles/*/), so there is no Trellis-owned file to look for:
#   oxlint — the vendored plugin's name in the project's Oxlint config
#   ruff   — the ANN401 rule the Python profile's ruff fragment selects
#   mypy   — the ignore-without-code error code its mypy fragment enables
# A project that hand-rolled the same marker reads as installed; presence is the
# claim, and this row is advisory, so that is the right side to err on.
#
# Marker strings AND candidate lists are the same three the two scripts this row
# reports on resolve with (SLOP_OXLINT_PLUGIN / SLOP_*_CONFIGS in
# core-rules/hooks/lib/slop-patterns.sh, consumed by check-slop.sh and
# audit-slop.sh). Doctor cannot source that lib — it runs from the management
# checkout against projects whose libs may not be synced yet — so the lists are
# repeated here and have to be edited together, or this row claims "profile config
# present" for a config the gate never looks at.
#
# Wired into doctor's PORTABLE per-project row loop only. Legacy compatibility
# mode documents its read-only output as byte-identical to the pre-portable
# doctor, and a diagnosed pre-cutover layout has no posture to report anyway.
hc_anti_slop_profile() {
  local proj="$1" manifest="$1/.trellis.json"
  local found="" hit posture="" posture_note=""

  if hit="$(hc_anti_slop_config_marker "$proj" 'anti-slop' \
      oxlint.config.ts oxlint.config.mts oxlint.config.cts \
      oxlint.config.js oxlint.config.mjs oxlint.config.cjs oxlint.config.json \
      .oxlintrc.json)"; then
    found="$found oxlint:$hit"
  fi
  if hit="$(hc_anti_slop_config_marker "$proj" 'ANN401' ruff.toml .ruff.toml pyproject.toml)"; then
    found="$found ruff:$hit"
  fi
  if hit="$(hc_anti_slop_config_marker "$proj" 'ignore-without-code' \
      mypy.ini .mypy.ini setup.cfg pyproject.toml)"; then
    found="$found mypy:$hit"
  fi
  found="${found# }"

  if [ ! -f "$manifest" ]; then
    posture_note="no portable manifest to declare a posture in"
  elif ! command -v jq >/dev/null 2>&1; then
    posture_note="jq is unavailable, so the posture is undetermined"
  elif ! posture="$(jq -r '.gate_profiles.anti_slop.posture // empty' "$manifest" 2>/dev/null)"; then
    posture=""
    posture_note="an unreadable .trellis.json leaves the posture undetermined"
  fi
  # The declared value is never echoed: it comes from a project file this reader
  # does not require to be strict-clean, and the portable terminal-safety helper
  # lives in a library legacy mode does not source. Naming the enum is enough.
  case "$posture" in
    off|advisory|enforced) ;;
    '') [ -n "$posture_note" ] || posture_note="no gate_profiles.anti_slop.posture declared" ;;
    *)
      posture=""
      posture_note="declared posture is not one of off|advisory|enforced"
      ;;
  esac

  if [ -n "$found" ] && [ -n "$posture" ]; then
    echo "anti-slop: profile config present ($found) + posture=$posture"
    return "$HC_OK"
  fi
  if [ -n "$found" ]; then
    echo "anti-slop: profile config present ($found) but $posture_note — the gate row stays n/a until a posture is set"
    return "$HC_INFO"
  fi
  if [ -n "$posture" ]; then
    echo "anti-slop: posture=$posture declared with no profile config installed — detection falls back to the shared pattern set"
    return "$HC_INFO"
  fi
  echo "anti-slop: no profile config installed and $posture_note — not rolled out here (advisory era: absence is informational)"
  return "$HC_INFO"
}

# hc_project_rules <project>
# Root rule: a project AGENTS.md (CLAUDE.md as legacy fallback) holds
# project-specific rules only, under 5 KB, with no verbatim copy of the parent
# layer. READ-ONLY, WARN or nothing; scripts/check-project-agents-md.sh measures.
hc_project_rules() {
  local proj="$1" dir="${BASH_SOURCE[0]%/*}" script out summary dupn
  [ "$dir" != "${BASH_SOURCE[0]}" ] || dir=.
  script="$dir/../check-project-agents-md.sh"
  [ -f "$script" ] || return "$HC_OK"
  out="$(bash "$script" "$proj" 2>/dev/null)" && return "$HC_OK"
  [ -n "$out" ] || return "$HC_OK"
  summary="$(printf '%s\n' "$out" | sed -n 's/^project-rules: //p' | sed 's/:$//' | paste -sd ';' - | sed 's/;/; /g')"
  dupn="$(printf '%s\n' "$out" | grep -c '^  [0-9][0-9]*:' || true)"
  [ "$dupn" -eq 0 ] || summary="$summary ($dupn lines; scripts/check-project-agents-md.sh lists them)"
  echo "project-rules: $summary"
  return "$HC_WARN"
}

# hc_deprecated_policy_keys <project>
# 1.7.0 accepts and ignores the retired `autonomy` and `mandatory_pipeline`
# keys in .trellis.json (1.6.x compat: no new keys, no level, no spec gate).
# INFO when either is set, silent (base status, no output) when neither is —
# the caller reports only on a non-zero status, like hc_test_runner_exposure.
hc_deprecated_policy_keys() {
  local proj="${1:-}" manifest="${1:-}/.trellis.json" keys=""
  [ -n "$proj" ] && [ -f "$manifest" ] || return "$HC_OK"
  command -v jq >/dev/null 2>&1 || return "$HC_OK"
  keys="$(jq -r 'if type == "object" then . as $obj | ["autonomy", "mandatory_pipeline"] | map(select(. as $k | $obj | has($k))) | join(" ") else "" end' "$manifest" 2>/dev/null || true)"
  [ -n "$keys" ] || return "$HC_OK"
  echo "deprecated policy keys in .trellis.json: $keys (accepted and ignored in 1.7.0 — no autonomy level, no mandatory pipeline; safe to remove)"
  return "$HC_INFO"
}

# hc_deprecated_policy_file_keys <trellis.config.json>
# The fleet-policy sibling of hc_deprecated_policy_keys: the portable policy
# file config-load validates (autonomy_default / autonomy /
# mandatory_pipeline) is accepted-and-ignored the same way. INFO naming the
# keys when any is set, silent (base status, no output) otherwise.
hc_deprecated_policy_file_keys() {
  local file="${1:-}" keys=""
  [ -n "$file" ] && [ -f "$file" ] || return "$HC_OK"
  command -v jq >/dev/null 2>&1 || return "$HC_OK"
  keys="$(jq -r 'if type == "object" then . as $obj | ["autonomy_default", "autonomy", "mandatory_pipeline"] | map(select(. as $k | $obj | has($k))) | join(" ") else "" end' "$file" 2>/dev/null || true)"
  [ -n "$keys" ] || return "$HC_OK"
  echo "deprecated policy keys in trellis.config.json: $keys (accepted and ignored in 1.7.0 — no autonomy level, no mandatory pipeline; safe to remove)"
  return "$HC_INFO"
}

# hc_deprecated_fleet_policy_keys <trellis-home>
# Resolve the fleet policy file the way doctor validates the source checkout
# (hc_portable_source_root): <source_root>/trellis.config.json from the
# machine config, then report its deprecated keys.
hc_deprecated_fleet_policy_keys() {
  local home="${1:-}" cfg="${1:-}/config.json" source="" canonical=""
  [ -n "$home" ] && [ -f "$cfg" ] || return "$HC_OK"
  command -v jq >/dev/null 2>&1 || return "$HC_OK"
  source="$(jq -r '.source_root // empty' "$cfg" 2>/dev/null || true)"
  [ -n "$source" ] || return "$HC_OK"
  # Resolve through the same validated helper hc_portable_source_root uses,
  # so a source_root that only canonicalizes (or fails to) is treated the
  # same way by both rows; an unvalidatable root stays silent here (the
  # source-checkout row already reports it as an error).
  canonical="$(trellis_home_require_source_root "$source" 2>/dev/null)" || return "$HC_OK"
  hc_deprecated_policy_file_keys "$canonical/trellis.config.json"
}

# hc_test_runner_exposure <project>
# Spec 055 R3.2 — READ-ONLY, conservative heuristic for vitest collecting the
# payload's tests. `.trellis/runtime` is a symlink to the absolute payload path;
# tinyglobby follows it and vitest reads no ignore file, so an unexcluded vitest
# walks the payload. Payloads from 1.3.7 carry no tests; older ones do.
#
# It never loads a config. It runs only when the runtime resolves to a payload
# holding a JS/TS `*.test.*` or `*.spec.*` file, and reads `vitest.config.*`,
# any `vite.config.*` with `test[[:space:]]*:`, and every file a package.json
# script passes with `--config`, bare, single-quoted or JSON-escaped
# double-quoted (`\"path\"`). A config passes only when, with `//` and `/* */`
# comments stripped (outside string literals), it matches HC_VITEST_EXCLUDE_ERE:
# a literal `'**/.trellis/**'` (or `.trellis/**`) inside an `exclude: [` array.
# An exclude built from a variable does not pass (a documented false positive).
# Known gap: coverage.exclude can match this heuristic without setting test.exclude.
# The row WARNs unless every config read passes, and always when a
# `vitest.workspace.*` or `test.projects` is present. No payload tests, or no
# config read and no workspace, means no row: nothing printed, HC_OK returned.
#
# The ERE holds a literal backtick, never `\x60`, and runs under BSD
# /usr/bin/grep -E, which is what a stock macOS doctor has. The EREs use POSIX
# [[:space:]], never the GNU `\s` extension.
HC_VITEST_EXCLUDE_ERE='exclude[[:space:]]*:[[:space:]]*\[[^]]*[`'"'"'"](\*\*/)?\.trellis/\*\*[`'"'"'"]'

hc_grep_e() {
  if [ -x /usr/bin/grep ]; then /usr/bin/grep -E "$@"; else grep -E "$@"; fi
}

# Print <file> as one line with // and /* */ comments removed. Quoted strings
# (', ", `) are copied verbatim, so '**/.trellis/**' never reads as a comment.
hc_strip_js_comments() {
  awk -v q="'" '
    { src = src $0 "\n" }
    END {
      n = length(src); out = ""; state = 0
      for (i = 1; i <= n; i++) {
        c = substr(src, i, 1); d = substr(src, i + 1, 1)
        if (state == 0) {
          if (c == "/" && d == "/") { state = 4; i++; continue }
          if (c == "/" && d == "*") { state = 5; i++; continue }
          if (c == q) state = 1
          else if (c == "\"") state = 2
          else if (c == "`") state = 3
          out = out c
        } else if (state <= 3) {
          out = out c
          if (c == "\\") { out = out d; i++; continue }
          if ((state == 1 && c == q) || (state == 2 && c == "\"") || (state == 3 && c == "`")) state = 0
        } else if (state == 4) {
          if (c == "\n") { out = out c; state = 0 }
        } else if (c == "*" && d == "/") {
          state = 0; i++
        }
      }
      gsub(/\n/, " ", out)
      print out
    }' "$1"
}

hc_test_runner_exposure() {
  local proj="$1" runtime payload configs="" config stripped rel failing="" reasons="" f
  local sq="'" esc_dq='\"'
  runtime="$proj/.trellis/runtime"
  [ -e "$runtime" ] || return "$HC_OK"
  payload="$(CDPATH='' cd -P -- "$runtime" 2>/dev/null && pwd -P)" || return "$HC_OK"
  # No -q: an early grep exit would SIGPIPE find and read as "no tests".
  find "$payload" -type f \( -name '*.test.*' -o -name '*.spec.*' \) -print 2>/dev/null |
    hc_grep_e '\.(test|spec)\.[cm]?[jt]sx?$' >/dev/null || return "$HC_OK"

  for f in "$proj"/vitest.config.*; do
    [ -f "$f" ] && configs="$configs${f#"$proj"/}"$'\n'
  done
  for f in "$proj"/vite.config.*; do
    [ -f "$f" ] || continue
    stripped="$(hc_strip_js_comments "$f")"
    hc_grep_e -q 'test[[:space:]]*:' <<<"$stripped" && configs="$configs${f#"$proj"/}"$'\n'
  done
  if [ -f "$proj/package.json" ]; then
    while IFS= read -r rel; do
      rel="${rel#--config}"
      rel="${rel#=}"
      rel="${rel#"${rel%%[![:space:]]*}"}"
      case "$rel" in
        "$sq"*"$sq") rel="${rel#"$sq"}"; rel="${rel%"$sq"}" ;;
        "$esc_dq"*"$esc_dq") rel="${rel#"$esc_dq"}"; rel="${rel%"$esc_dq"}" ;;
      esac
      rel="${rel#./}"
      [ -n "$rel" ] && [ -f "$proj/$rel" ] && configs="$configs$rel"$'\n'
    done < <(hc_grep_e -o -- '--config(=|[[:space:]]+)('"'[^']+'"'|\\"[^"\\]+\\"|[^[:space:]"'"'"'\\;&|]+)' \
      "$proj/package.json" 2>/dev/null)
  fi

  for f in "$proj"/vitest.workspace.*; do
    [ -f "$f" ] && reasons="$reasons; ${f#"$proj"/} is present"
  done
  while IFS= read -r config; do
    [ -n "$config" ] || continue
    stripped="$(hc_strip_js_comments "$proj/$config")"
    if hc_grep_e -q 'projects[[:space:]]*:' <<<"$stripped"; then
      reasons="$reasons; $config declares test.projects"
    fi
    hc_grep_e -q "$HC_VITEST_EXCLUDE_ERE" <<<"$stripped" || failing="$failing $config"
  done < <(printf '%s' "$configs" | /usr/bin/env LC_ALL=C sort -u)

  [ -z "$failing" ] || reasons="$reasons; no literal '**/.trellis/**' in test.exclude of:$failing"
  [ -n "$reasons" ] || return "$HC_OK"
  echo "test-runner exposure: .trellis/runtime holds JS/TS test files that vitest may collect — ${reasons#; } — add '**/.trellis/**' to test.exclude (core-rules/inheritance.md, Test runners and the runtime anchor)"
  return "$HC_WARN"
}

# Stale roster copies (owner direction 2026-12-07): herdr-foreman/roles.json is
# the single source of routing rules and SessionStart prints its digest, so a
# copy of model/effort routes in project instructions or project memory goes
# stale at the next roster update. WARN or nothing. A file counts as a copy when
# its non-pointer lines name at least three distinct roster model/effort pairs
# ("Sol xhigh", "haiku-xhigh", "gpt-6.2-sol:xhigh"); a line that mentions
# model-routing.md or roles.json is a pointer and never counts. Symlinks are
# skipped. Read-only: it never edits the files it names.
hc_roster_copies() {
  local proj="$1" home="$2" roles out
  roles="$(unset CDPATH; cd -P -- "$(dirname "${BASH_SOURCE[0]}")/../.." 2>/dev/null && pwd -P)/core-rules/skills/herdr-foreman/roles.json"
  [ -f "$roles" ] || return "$HC_OK"
  out="$(python3 -I - "$roles" "$proj" "$home" <<'PY' 2>/dev/null
import json, os, re, sys
roles_path, proj, home = sys.argv[1:4]
proj = proj.rstrip(os.sep) or os.sep
cfg = json.load(open(roles_path, encoding="utf-8"))
current = {(name.split("-")[0], agent["effort"]) for name, agent in cfg["agents"].items()}
routing = cfg.get("claude_roles", {}).get("routing", {})
for row in routing.get("rows", []):
    current.add((row["model"], row["effort"]))
    if "escalate_to" in row:
        current.add((row["model"], row["escalate_to"]))
models = sorted({name.split("-")[0] for name in cfg["agents"]} | {m for m, _ in current}, key=len, reverse=True)
# Between model and effort only spacing and markup: Opus high, haiku-xhigh,
# sol:xhigh, opus/high, bold, backticks and table cells, or the effort alone in
# parens. The effort word is lowercase and whole, so a High/Low column, a
# parenthesised low cost or a high-level design is not a route.
pair = re.compile(r"(?<![a-z0-9_])(?P<model>" + "|".join(map(re.escape, models)) +
                  r")(?:[ -]?\d+(?:\.\d+)*)?(?:[\s:/|)*\x60_-]*(?P<paren>\()[\s*\x60]*|[\s:/|)*\x60_-]+)"
                  r"(?-i:(?P<effort>low|medium|high|xhigh|max))(?![a-z0-9_-])(?(paren)[\s*\x60]*\))", re.I)
pointer = re.compile(r"model-routing\.md|roles\.json")
files = [os.path.join(proj, rel) for rel in ("CLAUDE.md", "AGENTS.md", ".claude/CLAUDE.md")]
memory = os.path.join(home, ".claude", "projects", re.sub(r"[^A-Za-z0-9]", "-", proj), "memory")
if os.path.isdir(memory) and not os.path.islink(memory):
    files += sorted(os.path.join(memory, n) for n in os.listdir(memory) if n.endswith(".md"))
found = []
for path in files:
    if os.path.islink(path) or not os.path.isfile(path):
        continue
    try:
        text = open(path, encoding="utf-8", errors="replace").read()
    except OSError:
        continue
    pairs = set()
    for line in text.splitlines():
        if pointer.search(line):
            continue
        pairs.update((m.group("model").lower(), m.group("effort")) for m in pair.finditer(line))
    if len(pairs) >= 3:
        stale = len(pairs - current)
        shown = path[len(proj) + 1:] if path.startswith(proj + os.sep) else path.replace(home, "~", 1)
        found.append(f"{shown} ({len(pairs)} pairs, {stale} not in the current roster)")
if found:
    print("roster copies: " + "; ".join(found) +
          " — replace the copied routes with a pointer to core-rules/references/model-routing.md; SessionStart already prints the Claude roster")
PY
)" || return "$HC_OK"
  [ -n "$out" ] || return "$HC_OK"
  printf '%s\n' "$out"
  return "$HC_WARN"
}

# Read-only mode/ownership/symlink check for $TRELLIS_HOME/roster.json and its
# parent directory, independent of Python. Prints a "; "-joined problem list on
# stdout (empty when clean). Never follows symlinks, never opens or modifies files.
_hc_machine_roster_mode_issues() {
  local roster="$1" parent perl_bin="" stat_bin="" issues="" p_issues="" uid="" mode=""
  parent="${roster%/*}"
  [ "$parent" != "$roster" ] || parent="."
  if command -v perl >/dev/null 2>&1; then
    perl_bin="perl"
  elif [ -x /usr/bin/perl ]; then
    perl_bin="/usr/bin/perl"
  fi
  if [ -n "$perl_bin" ]; then
    "$perl_bin" -MFcntl=:mode -e '
      my ($parent, $roster) = @ARGV;
      my @out;
      if (my @p = lstat($parent)) {
        my @pi;
        push @pi, "not a directory" unless S_ISDIR($p[2]);
        push @pi, "owned by uid $p[4], expected $<" if $p[4] != $<;
        my $pm = $p[2] & 07777;
        push @pi, sprintf("mode %04o, expected 0700", $pm) if $pm != 0700;
        push @out, "parent directory: " . join("; ", @pi) if @pi;
      } else {
        push @out, "cannot stat parent directory ($!)";
      }
      if (my @r = lstat($roster)) {
        if (S_ISLNK($r[2])) {
          push @out, "symlink is not permitted (expected regular file, mode 0600)";
        } else {
          my @ri;
          push @ri, "not a regular file" unless S_ISREG($r[2]);
          push @ri, "owned by uid $r[4], expected $<" if $r[4] != $<;
          my $rm = $r[2] & 07777;
          push @ri, sprintf("mode %04o, expected 0600", $rm) if $rm != 0600;
          push @out, @ri if @ri;
        }
      } else {
        push @out, "cannot stat roster ($!)";
      }
      print join("; ", @out) if @out;
    ' -- "$parent" "$roster" 2>/dev/null
    return 0
  fi
  if command -v stat >/dev/null 2>&1; then
    stat_bin="stat"
  elif [ -x /usr/bin/stat ]; then
    stat_bin="/usr/bin/stat"
  fi
  if [ -n "$stat_bin" ]; then
    if read -r uid mode < <("$stat_bin" -f '%u %Mp%Lp' "$parent" 2>/dev/null || "$stat_bin" -c '%u %04a' "$parent" 2>/dev/null); then
      [ -d "$parent" ] && [ ! -L "$parent" ] || p_issues="not a directory"
      [ "$uid" = "${UID:-}" ] || p_issues="${p_issues:+$p_issues; }owned by uid $uid, expected ${UID:-}"
      [ "$mode" = "0700" ] || p_issues="${p_issues:+$p_issues; }mode $mode, expected 0700"
      [ -z "$p_issues" ] || issues="parent directory: $p_issues"
    fi
  fi
  if [ -L "$roster" ]; then
    issues="${issues:+$issues; }symlink is not permitted (expected regular file, mode 0600)"
  elif [ -n "$stat_bin" ]; then
    if read -r uid mode < <("$stat_bin" -f '%u %Mp%Lp' "$roster" 2>/dev/null || "$stat_bin" -c '%u %04a' "$roster" 2>/dev/null); then
      [ -f "$roster" ] || issues="${issues:+$issues; }not a regular file"
      [ "$uid" = "${UID:-}" ] || issues="${issues:+$issues; }owned by uid $uid, expected ${UID:-}"
      [ "$mode" = "0600" ] || issues="${issues:+$issues; }mode $mode, expected 0600"
    fi
  fi
  [ -z "$issues" ] || printf '%s' "$issues"
  return 0
}

_hc_machine_roster_emit_failure() {
  local shown="$1" mode_issues="$2" diag_err="$3"
  if [ -n "$mode_issues" ] && [ -n "$diag_err" ]; then
    printf 'machine roster: %s: %s; %s\n' "$shown" "$mode_issues" "$diag_err"
    return "$HC_ERROR"
  fi
  if [ -n "$mode_issues" ]; then
    printf 'machine roster: %s: %s\n' "$shown" "$mode_issues"
    return "$HC_ERROR"
  fi
  printf 'machine roster: %s: %s\n' "$shown" "$diag_err"
  return "$HC_WARN"
}

# Machine roster ($TRELLIS_HOME/roster.json): read-only diagnosis of the
# machine-local roster read by core-rules/skills/herdr-foreman/scripts/resolve-roles.py.
# Silent (HC_OK) when roster.json does not exist or passes every check. Returns
# HC_ERROR naming the exact problem(s) — wrong file or parent mode with expected
# 0600/0700, symlink, or the exact JSON path of each unknown field or seat —
# without ever rewriting or chmodding the roster. A failed diagnosis (missing
# python3, missing resolver or schema, or Python crash) is never reported as OK:
# it returns HC_WARN (or HC_ERROR when mode/symlink issues are also present).
hc_machine_roster() {
  local home="$1" roster shown script_dir repo_root resolver mode_issues="" out="" rc=0
  [ -n "$home" ] || return "$HC_OK"
  roster="$home/roster.json"
  if [ ! -e "$roster" ] && [ ! -L "$roster" ]; then
    return "$HC_OK"
  fi
  if command -v tr >/dev/null 2>&1; then
    shown="$(printf '%s' "$roster" | LC_ALL=C tr '\000-\037\177' '?')"
  elif [ -x /usr/bin/tr ]; then
    shown="$(printf '%s' "$roster" | LC_ALL=C /usr/bin/tr '\000-\037\177' '?')"
  else
    shown="$roster"
  fi
  mode_issues="$(_hc_machine_roster_mode_issues "$roster")"

  script_dir="${BASH_SOURCE[0]%/*}"
  [ "$script_dir" != "${BASH_SOURCE[0]}" ] || script_dir="."
  repo_root="$(unset CDPATH; cd -P -- "$script_dir/../.." 2>/dev/null && pwd -P)" || repo_root=""
  resolver="${repo_root:+$repo_root/core-rules/skills/herdr-foreman/scripts/resolve-roles.py}"
  if [ -z "$resolver" ] || [ ! -f "$resolver" ]; then
    _hc_machine_roster_emit_failure "$shown" "$mode_issues" "diagnosis failed (resolver missing)" || return "$?"
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    _hc_machine_roster_emit_failure "$shown" "$mode_issues" "diagnosis failed (python3 not found)" || return "$?"
  fi
  out="$(python3 -I -B - "$resolver" "$roster" <<'PY' 2>/dev/null
import importlib.util, re, sys
sys.dont_write_bytecode = True
resolver_path, roster_path = sys.argv[1:3]
try:
    spec = importlib.util.spec_from_file_location("trellis_doctor_roster", resolver_path)
    if spec is None or spec.loader is None:
        raise ImportError("resolver spec unavailable")
    rr = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(rr)
    problems = rr.diagnose_roster(roster_path)
except Exception as exc:
    print("diagnosis failed ({0})".format(type(exc).__name__))
    raise SystemExit(2)
if problems:
    shown = re.sub(r"[\x00-\x1f\x7f]", "?", roster_path)
    print("machine roster: {0}: {1}".format(shown, "; ".join(problems)))
    raise SystemExit(1)
PY
)" || rc=$?
  if [ "$rc" -eq 0 ] && [ -z "$out" ]; then
    if [ -n "$mode_issues" ]; then
      printf 'machine roster: %s: %s\n' "$shown" "$mode_issues"
      return "$HC_ERROR"
    fi
    return "$HC_OK"
  fi
  if [ "$rc" -eq 1 ]; then
    case "$out" in
      'machine roster: '*)
        printf '%s\n' "$out"
        return "$HC_ERROR"
        ;;
    esac
  fi
  if [ "$rc" -eq 2 ]; then
    case "$out" in
      'diagnosis failed ('*)
        _hc_machine_roster_emit_failure "$shown" "$mode_issues" "$out" || return "$?"
        ;;
    esac
  fi
  _hc_machine_roster_emit_failure "$shown" "$mode_issues" "diagnosis failed (python3 exited $rc)" || return "$?"
}

# Scratch reap (owner rule 2026-12-07): agent scratch that must survive a reboot
# lives in ~/scratch/<project>/<YYYYMMDD>-<topic>/, and ~/scratch/reap.sh lists
# the entries idle for 14 days without a .keep file. Doctor runs that list in
# its default dry-run mode and reports it as a WARN; it never passes --apply, so
# only the operator moves anything. No reap.sh (or a symlinked one) is a quiet
# skip. Doctor runs it only when ~/scratch and reap.sh are real paths owned by
# this user and writable by no one else. It runs in its own process group:
# after 60 s (or the second argument) the whole group gets TERM, then KILL, and
# anything it leaves behind when it exits gets KILL, so a find or du it started
# cannot hold the output pipe and hang doctor.
hc_scratch_reap() {
  local home="$1" limit="${2:-60}" reap out rc=0 count
  [ -n "$home" ] || return "$HC_OK"
  reap="$home/scratch/reap.sh"
  [ -f "$reap" ] && [ ! -L "$reap" ] || return "$HC_OK"
  if [ -L "$home/scratch" ] ||
     ! perl -e 'for (@ARGV) { my @s = lstat($_) or exit 1; exit 1 if $s[4] != $< || ($s[2] & 022) }' \
       "$home/scratch" "$reap"; then
    echo "scratch reap: ~/scratch/reap.sh not run — it or ~/scratch is a symlink, not yours, or group/world-writable"
    return "$HC_WARN"
  fi
  out="$(cd "$home/scratch" && /usr/bin/env HOME="$home" perl -e '
    my $limit = shift;
    defined(my $pid = fork) or exit 127;
    if (!$pid) { setpgrp(0, 0); exec @ARGV or exit 127 }
    setpgrp($pid, $pid);
    $SIG{ALRM} = sub { kill "TERM", -$pid; sleep 1; kill "KILL", -$pid; waitpid($pid, 0); exit 124 };
    alarm $limit;
    waitpid($pid, 0);
    my $st = $?;
    alarm 0;
    kill "KILL", -$pid;
    exit($st & 127 ? 128 + ($st & 127) : $st >> 8);
  ' "$limit" bash "$reap" </dev/null 2>&1)" || rc=$?
  out="$(printf '%s\n' "$out" | LC_ALL=C tr -d '\000-\010\013-\037' | sed '/^$/d')"
  if [ "$rc" -eq 124 ]; then
    echo "scratch reap: ~/scratch/reap.sh (dry run) did not finish in $limit s and was stopped — run it by hand to see why"
    return "$HC_WARN"
  fi
  if [ "$rc" -ne 0 ]; then
    echo "scratch reap: ~/scratch/reap.sh (dry run) exited $rc — run it by hand to see why"
    return "$HC_WARN"
  fi
  [ -n "$out" ] || return "$HC_OK"
  count="$(printf '%s\n' "$out" | wc -l | tr -d '[:space:]')"
  echo "scratch reap: $count idle ~/scratch entr$([ "$count" -eq 1 ] && echo y || echo ies) without .keep — $(printf '%s\n' "$out" | paste -sd ';' - | sed 's/;/; /g') — add a .keep with a reason or run ~/scratch/reap.sh --apply yourself (doctor never applies it)"
  return "$HC_WARN"
}

# _hc_suite_glob_matches <path> <pattern>
# Segment-aware glob matcher for PROCESS_GATE_SUITE_EXCLUDE_PATHS (Bash 3.2 safe).
_hc_suite_glob_matches() {
  local path="$1" pattern="$2" part="${1%%/*}" glob="${2%%/*}"
  if [ "$glob" = '**' ]; then
    [ "$pattern" != '**' ] || return 0
    _hc_suite_glob_matches "$path" "${pattern#*/}" && return 0
    case "$path" in */*) _hc_suite_glob_matches "${path#*/}" "$pattern" && return 0 ;; esac
    return 1
  fi
  # shellcheck disable=SC2053 # $glob is deliberately an unquoted pattern
  [[ "$part" == $glob ]] || return 1
  case "$pattern" in
    */*) case "$path" in */*) _hc_suite_glob_matches "${path#*/}" "${pattern#*/}" ;; *) return 1 ;; esac ;;
    *) [[ "$path" != */* ]] ;;
  esac
}

# Workspace-only glob matcher with pnpm/npm dot:false semantics (wildcards do
# not match dot-prefixed segments unless the glob segment starts with `.`).
_hc_suite_ws_glob_matches() {
  local path="$1" pattern="$2" part="${1%%/*}" glob="${2%%/*}"
  if [ "$glob" = '**' ]; then
    if [ "$pattern" = '**' ]; then
      case "/$path" in */.*) return 1 ;; esac
      return 0
    fi
    _hc_suite_ws_glob_matches "$path" "${pattern#*/}" && return 0
    case "$part" in .*) return 1 ;; esac
    case "$path" in */*) _hc_suite_ws_glob_matches "${path#*/}" "$pattern" && return 0 ;; esac
    return 1
  fi
  case "$part" in
    .*) case "$glob" in .*) ;; *) return 1 ;; esac ;;
  esac
  # shellcheck disable=SC2053 # $glob is deliberately an unquoted pattern
  [[ "$part" == $glob ]] || return 1
  case "$pattern" in
    */*) case "$path" in */*) _hc_suite_ws_glob_matches "${path#*/}" "${pattern#*/}" ;; *) return 1 ;; esac ;;
    *) [[ "$path" != */* ]] ;;
  esac
}

_hc_load_suite_workspace_patterns() {
  local proj="$1" helper="${_HC_SCRIPT_LIB_DIR:-}/suite_workspace.py" out="" rc=0 line saw_meta=0
  _hc_ws_patterns=()
  _hc_ws_uncertain=0
  _hc_ws_nonjs_uncertain=0
  if [ -f "$helper" ] && command -v python3 >/dev/null 2>&1; then
    out="$(python3 -I -B "$helper" --tagged --root "$proj" 2>/dev/null)" || rc=$?
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      case "$line" in
        $'meta\tuncertain:js') saw_meta=1; _hc_ws_uncertain=1 ;;
        $'meta\tuncertain:other') saw_meta=1; _hc_ws_uncertain=1; _hc_ws_nonjs_uncertain=1 ;;
        *) _hc_ws_patterns+=("$line") ;;
      esac
    done <<< "$out"
    if [ "$rc" -ne 0 ] && [ "$saw_meta" -eq 0 ]; then
      _hc_ws_uncertain=1
      _hc_ws_nonjs_uncertain=1
    fi
    return 0
  fi
  if [ -e "$proj/pnpm-workspace.yaml" ] || [ -L "$proj/pnpm-workspace.yaml" ]; then
    _hc_ws_uncertain=1
  fi
  if [ -e "$proj/Cargo.toml" ] || [ -L "$proj/Cargo.toml" ] ||
     [ -e "$proj/go.work" ] || [ -L "$proj/go.work" ]; then
    _hc_ws_uncertain=1
    _hc_ws_nonjs_uncertain=1
  fi
  if [ -e "$proj/package.json" ] || [ -L "$proj/package.json" ]; then
    if [ -f "$proj/package.json" ] && [ ! -L "$proj/package.json" ] && command -v jq >/dev/null 2>&1 &&
       out="$(jq -r '
         def safe_list:
           if any(contains("\n") or contains("\r") or contains("\u0000") or test("^\\s|\\s$")) then error("unsafe workspace entry")
           else .[] end;
         if type != "object" then error("not object")
         elif .workspaces == null then empty
         elif (.workspaces | type == "array") and (.workspaces | all(type == "string")) then (.workspaces | safe_list)
         elif (.workspaces | type == "object") and ((.workspaces.packages == null) or ((.workspaces.packages | type == "array") and (.workspaces.packages | all(type == "string")))) then ((.workspaces.packages // []) | safe_list)
         else error("unsupported workspaces")
         end
       ' "$proj/package.json" 2>/dev/null)"; then
      local bs='\' seen_neg=0 chk=""
      while IFS= read -r line; do
        [ -z "$line" ] || {
          case "$line" in
            '!!'*) _hc_ws_uncertain=1; continue ;;
            '!'*) seen_neg=1; chk="${line#!}" ;;
            *)
              if [ "$seen_neg" -eq 1 ]; then
                _hc_ws_uncertain=1
                continue
              fi
              chk="$line"
              ;;
          esac
          case "$chk" in
            /*) _hc_ws_uncertain=1; continue ;;
          esac
          while [ "${chk%/}" != "$chk" ]; do chk="${chk%/}"; done
          case "$chk" in
            ''|'.'|*'/.'|'**'|*'/**'|*'!'*|*'?'*|*'{'*|*'}'*|*'('*|*')'*|*'['*|*']'*|*"$bs"*|*'"'*|*"'"*|*'|'*|*'`'*|*'$'*|*'//'*|*'/./'*|*'..'*)
              _hc_ws_uncertain=1 ;;
            *) _hc_ws_patterns+=("js	$line") ;;
          esac
        }
      done <<< "$out"
    else
      _hc_ws_uncertain=1
    fi
  fi
  return 0
}

_hc_suite_dir_has_member_manifest() {
  local proj="$1" dir="$2" kind="$3"
  if [ "$kind" = js ]; then
    [ -f "$proj/$dir/package.json" ] && return 0
    return 1
  fi
  [ -f "$proj/$dir/go.mod" ] || [ -f "$proj/$dir/Cargo.toml" ]
}

_hc_suite_cargo_prefix_covers() {
  local proj="$1" prefix="$2" path="$3" helper="${_HC_SCRIPT_LIB_DIR:-}/suite_workspace.py" manifest=""
  [ -n "$prefix" ] || return 1
  if [ "$prefix" = "." ]; then
    manifest="Cargo.toml"
  else
    manifest="$prefix/Cargo.toml"
  fi
  [ -f "$proj/$manifest" ] || return 1
  if [ -f "$helper" ] && command -v python3 >/dev/null 2>&1; then
    python3 -I -B "$helper" --root "$proj" --cargo-prefix="$prefix" --cargo-vendor-path="$path" >/dev/null 2>&1 && return 0
  fi
  return 1
}

_hc_suite_vendor_prefix_established() {
  local proj="$1" prefix="$2" path="$3"
  [ -n "$prefix" ] || return 1
  if [ -f "$proj/$prefix/go.mod" ] && [ -f "$proj/$prefix/vendor/modules.txt" ]; then
    return 0
  fi
  if [ -f "$proj/$prefix/composer.json" ] && {
    [ -f "$proj/$prefix/vendor/autoload.php" ] || [ -d "$proj/$prefix/vendor/composer" ];
  }; then
    return 0
  fi
  if [ -f "$proj/$prefix/Gemfile" ] && [ -d "$proj/$prefix/vendor/bundle" ]; then
    return 0
  fi
  _hc_suite_cargo_prefix_covers "$proj" "$prefix" "$path" && return 0
  return 1
}

_hc_suite_cargo_any_ancestor_covers() {
  local proj="$1" anc="$2" path="$3"
  while [ -n "$anc" ]; do
    _hc_suite_cargo_prefix_covers "$proj" "$anc" "$path" && return 0
    case "$anc" in
      */*) anc="${anc%/*}" ;;
      *) break ;;
    esac
  done
  _hc_suite_cargo_prefix_covers "$proj" "." "$path" && return 0
  return 1
}

_hc_suite_vendor_boundary_established() {
  local proj="$1" vendor_dir="$2" path="$3"
  local immediate="${vendor_dir%/vendor}"
  _hc_suite_vendor_prefix_established "$proj" "$immediate" "$path" && return 0
  case "$immediate" in
    */*) _hc_suite_cargo_any_ancestor_covers "$proj" "${immediate%/*}" "$path" && return 0 ;;
    *) _hc_suite_cargo_prefix_covers "$proj" "." "$path" && return 0 ;;
  esac
  return 1
}

# Evaluates JS and non-JS workspace patterns independently for a single directory.
# Sets _hc_ws_matched_js, _hc_ws_negated_js, _hc_ws_matched_other, _hc_ws_negated_other.
_hc_suite_dir_is_workspace_member() {
  local dir="$1" is_nm="$2" raw_pat kind pat neg
  _hc_ws_matched_js=0
  _hc_ws_negated_js=0
  _hc_ws_matched_other=0
  _hc_ws_negated_other=0
  for raw_pat in ${_hc_ws_patterns[@]+"${_hc_ws_patterns[@]}"}; do
    kind="other"
    pat="$raw_pat"
    case "$raw_pat" in
      $'\t'*) pat="${raw_pat#$'\t'}" ;;
      *$'\t'*) kind="${raw_pat%%$'\t'*}"; pat="${raw_pat#*$'\t'}" ;;
    esac
    neg=0
    case "$pat" in
      '!'*) neg=1; pat="${pat#!}" ;;
    esac
    while [ "${pat#./}" != "$pat" ]; do pat="${pat#./}"; done
    while [ "${pat%/}" != "$pat" ]; do pat="${pat%/}"; done
    [ -n "$pat" ] || continue
    if [ "$is_nm" -eq 1 ] && [ "$kind" = js ]; then
      continue
    fi
    if _hc_suite_ws_glob_matches "$dir" "$pat"; then
      if [ "$kind" = js ]; then
        if [ "$neg" -eq 1 ]; then
          _hc_ws_matched_js=0
          _hc_ws_negated_js=1
        else
          _hc_ws_matched_js=1
          _hc_ws_negated_js=0
        fi
      else
        if [ "$neg" -eq 1 ]; then
          _hc_ws_matched_other=0
          _hc_ws_negated_other=1
        else
          _hc_ws_matched_other=1
          _hc_ws_negated_other=0
        fi
      fi
    fi
  done
}

_hc_suite_is_workspace_member() {
  local proj="$1" path="$2" dir seg is_nm=0 js_blocked=0 other_blocked=0
  local _hc_ws_matched_js=0 _hc_ws_negated_js=0 _hc_ws_matched_other=0 _hc_ws_negated_other=0
  case "$path" in
    */*) dir="${path%/*}" ;;
    *) return 1 ;;
  esac
  case "$path" in
    node_modules/*|*/node_modules/*) is_nm=1 ;;
  esac
  while :; do
    _hc_suite_dir_is_workspace_member "$dir" "$is_nm"
    if [ "$js_blocked" -eq 0 ]; then
      if [ "$_hc_ws_matched_js" -eq 1 ] && _hc_suite_dir_has_member_manifest "$proj" "$dir" js; then
        return 0
      fi
      if [ "$_hc_ws_negated_js" -eq 1 ] && _hc_suite_dir_has_member_manifest "$proj" "$dir" js; then
        js_blocked=1
      fi
    fi
    if [ "$other_blocked" -eq 0 ]; then
      if [ "$_hc_ws_matched_other" -eq 1 ] && _hc_suite_dir_has_member_manifest "$proj" "$dir" other; then
        return 0
      fi
      if [ "$_hc_ws_negated_other" -eq 1 ] && _hc_suite_dir_has_member_manifest "$proj" "$dir" other; then
        other_blocked=1
      fi
    fi
    seg="${dir##*/}"
    case "$seg" in
      node_modules|third_party) return 1 ;;
      vendor)
        case "$dir" in
          */vendor)
            _hc_suite_vendor_boundary_established "$proj" "$dir" "$path" && return 1 ;;
          *) return 1 ;;
        esac
        ;;
    esac
    case "$dir" in
      */*) dir="${dir%/*}" ;;
      *) return 1 ;;
    esac
  done
}

_hc_suite_is_established_nested_vendor() {
  local proj="$1" path="$2" rest="$2" prefix="" head_part=""
  case "$path" in
    */vendor/*)
      _hc_suite_cargo_any_ancestor_covers "$proj" "${path%/vendor/*}" "$path" && return 0
      ;;
    *) return 1 ;;
  esac
  while :; do
    if [ -n "$prefix" ]; then
      case "$rest" in
        vendor/*)
          prefix="$prefix/vendor"
          _hc_suite_vendor_prefix_established "$proj" "$prefix" "$path" && return 0
          rest="${rest#vendor/}"
          continue
          ;;
      esac
    fi
    case "$rest" in
      */vendor/*)
        head_part="${rest%%/vendor/*}"
        if [ -n "$prefix" ]; then
          prefix="$prefix/vendor/$head_part"
        else
          prefix="$head_part"
        fi
        _hc_suite_vendor_prefix_established "$proj" "$prefix" "$path" && return 0
        rest="${rest#*/vendor/}"
        ;;
      *) break ;;
    esac
  done
  return 1
}

_hc_suite_is_excluded_by_config() {
  local path="$1" pat
  shift
  for pat in "$@"; do
    while [ "${pat#./}" != "$pat" ]; do pat="${pat#./}"; done
    while [ "${pat%/}" != "$pat" ]; do pat="${pat%/}"; done
    [ -n "$pat" ] || continue
    case "$pat" in
      *[*?\[]*)
        _hc_suite_glob_matches "$path" "$pat" && return 0
        case "$pat" in
          *'/**') ;;
          *) _hc_suite_glob_matches "$path" "$pat/**" && return 0 ;;
        esac
        ;;
      *)
        case "$path" in
          "$pat"|"$pat"/*) return 0 ;;
        esac
        ;;
    esac
  done
  return 1
}

_hc_suite_path_excluded() {
  local proj="$1" path="$2"
  shift 2
  _hc_suite_is_excluded_by_config "$path" "$@" && return 0
  _hc_suite_is_workspace_member "$proj" "$path" && return 1
  case "$path" in
    node_modules/*|*/node_modules/*)
      [ "${_hc_ws_nonjs_uncertain:-0}" -eq 1 ] && return 1
      return 0 ;;
    vendor/*|third_party/*|*/third_party/*)
      [ "${_hc_ws_uncertain:-0}" -eq 1 ] && return 1
      return 0 ;;
    */vendor/*)
      [ "${_hc_ws_uncertain:-0}" -eq 1 ] && return 1
      _hc_suite_is_established_nested_vendor "$proj" "$path" && return 0
      return 1
      ;;
  esac
  return 1
}

_hc_pg_config_token() {
  local re_dq='^"([^"$`;\\]*)"(.*)$'
  local re_sq="^'([^'\$\`;]*)'(.*)\$"
  local re_bare='^([A-Za-z0-9_./:@%+,=-]+)(.*)$'
  if [[ "$rest" =~ $re_dq ]] || [[ "$rest" =~ $re_sq ]] || [[ "$rest" =~ $re_bare ]]; then
    tok="${BASH_REMATCH[1]}"
    rest="${BASH_REMATCH[2]}"
    return 0
  fi
  return 1
}

# Read PROCESS_GATE_TEST_CMD and PROCESS_GATE_SUITE_EXCLUDE_PATHS from a
# process-gate local.config.sh strictly as data (never sourced/executed).
# Populates caller's _hc_pg_test_cmd and _hc_pg_excludes array.
_hc_pg_parse_config_file() {
  local file="$1" line name="" value rest tok array_name=""
  local re_array='^(PROCESS_GATE_[A-Z0-9_]+)=\((.*)$'
  local re_scalar='^(PROCESS_GATE_[A-Z0-9_]+)=(.*)$'
  local re_default='^"\$\{(PROCESS_GATE_[A-Z0-9_]+):-([^"$`;\\}]*)\}"(.*)$'
  local re_tail='^([[:space:]]+#.*)?[[:space:]]*$'
  local -a parsed_excludes=()
  local parsed_test_cmd="" saw_test_cmd=0 saw_excludes=0
  [ -f "$file" ] && [ ! -L "$file" ] && [ -r "$file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    if [ -z "$array_name" ]; then
      case "$line" in ''|'#'*) continue ;; esac
      if [[ "$line" =~ $re_array ]]; then
        array_name="${BASH_REMATCH[1]}"; rest="${BASH_REMATCH[2]}"
        if [ "$array_name" = PROCESS_GATE_SUITE_EXCLUDE_PATHS ]; then
          parsed_excludes=()
          saw_excludes=1
        fi
      elif [[ "$line" =~ $re_scalar ]]; then
        name="${BASH_REMATCH[1]}"; rest="${BASH_REMATCH[2]}"; value=""
        if [[ "$rest" =~ $re_default ]] && [ "${BASH_REMATCH[1]}" = "$name" ]; then
          value="${BASH_REMATCH[2]}"
          rest="${BASH_REMATCH[3]}"
        elif [ -n "$rest" ] && [[ ! "$rest" =~ $re_tail ]]; then
          _hc_pg_config_token || return 1
          value="$tok"
        fi
        [[ "$rest" =~ $re_tail ]] || return 1
        if [ "$name" = PROCESS_GATE_TEST_CMD ]; then
          parsed_test_cmd="$value"
          saw_test_cmd=1
        elif [ "$name" = PROCESS_GATE_SUITE_EXCLUDE_PATHS ]; then
          parsed_excludes=()
          [ -z "$value" ] || parsed_excludes=("$value")
          saw_excludes=1
        fi
        continue
      else
        return 1
      fi
    else
      rest="$line"
    fi
    while :; do
      rest="${rest#"${rest%%[![:space:]]*}"}"
      case "$rest" in
        ''|'#'*) break ;;
        ')'*)
          rest="${rest#)}"
          [[ "$rest" =~ $re_tail ]] || return 1
          array_name=""
          break
          ;;
      esac
      _hc_pg_config_token || return 1
      case "$rest" in
        ''|[[:space:]]*|')'*)
          if [ "$array_name" = PROCESS_GATE_SUITE_EXCLUDE_PATHS ]; then
            parsed_excludes+=("$tok")
          fi
          ;;
        *) return 1 ;;
      esac
    done
  done < "$file"
  [ -z "$array_name" ] || return 1
  [ "$saw_test_cmd" -eq 0 ] || _hc_pg_test_cmd="$parsed_test_cmd"
  if [ "$saw_excludes" -eq 1 ]; then
    _hc_pg_excludes=(${parsed_excludes[@]+"${parsed_excludes[@]}"})
  fi
  return 0
}

_hc_pytest_config() {
  [ -f "$1" ] || return 1
  case "${1##*/}" in
    pytest.ini|.pytest.ini) return 0 ;;
    pyproject.toml) grep -Eq '^[[:space:]]*\[[[:space:]]*tool\.pytest(\.ini_options)?[[:space:]]*\]' "$1" 2>/dev/null ;;
    setup.cfg) grep -Eq '^[[:space:]]*\[tool:pytest\]' "$1" 2>/dev/null ;;
    tox.ini) grep -Eq '^[[:space:]]*\[pytest\]' "$1" 2>/dev/null ;;
    *) return 1 ;;
  esac
}

_hc_js_has_real_test() {
  local pkg="$1"
  [ -f "$pkg" ] && [ ! -L "$pkg" ] || return 1
  if command -v jq >/dev/null 2>&1; then
    jq -es --arg placeholder 'echo "Error: no test specified" && exit 1' '
      if length == 1 and (.[0] | type == "object") then
        .[0].scripts.test | type == "string" and length > 0 and . != $placeholder
      else
        false
      end
    ' "$pkg" >/dev/null 2>&1
    return $?
  fi
  sed -n '/"scripts"[[:space:]]*:/,/^[[:space:]]*}/p' "$pkg" 2>/dev/null \
    | grep -Eq '"test"[[:space:]]*:' 2>/dev/null
}

# hc_multi_suite_test_cmd <project>
# WARN-class (prints one actionable line, returns HC_WARN) when a project's
# tracked suite inventory has more than one first-party test suite (excluding
# vendor/, third_party/, node_modules/ and PROCESS_GATE_SUITE_EXCLUDE_PATHS)
# and no PROCESS_GATE_TEST_CMD is declared in process-gate-local/local.config.sh.
# Silent HC_OK otherwise. Never mutates the project and never executes config.
hc_multi_suite_test_cmd() {
  local proj="$1"
  [ -n "$proj" ] && [ -d "$proj" ] || return "$HC_OK"
  git -C "$proj" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return "$HC_OK"

  local _hc_pg_test_cmd="" cfg loaded=0
  local -a _hc_pg_excludes=()
  for cfg in \
    "$proj/.agents/skills/process-gate-local/local.config.sh" \
    "$proj/.claude/skills/process-gate-local/local.config.sh"; do
    if [ -f "$cfg" ] && [ ! -L "$cfg" ]; then
      if _hc_pg_parse_config_file "$cfg"; then
        loaded=1
      fi
    fi
  done
  if [ "$loaded" -eq 0 ] && [ -f "$proj/.claude/skills/process-gate/local.config.sh" ] &&
     [ ! -L "$proj/.claude/skills/process-gate/local.config.sh" ]; then
    _hc_pg_parse_config_file "$proj/.claude/skills/process-gate/local.config.sh" || true
  fi
  if [ -n "$_hc_pg_test_cmd" ]; then
    return "$HC_OK"
  fi

  local inv_file path dir config known
  local root_pytest=0 root_js=0 root_go=0 root_cargo=0 root_cargo_lock=0 _hc_ws_uncertain=0 _hc_ws_nonjs_uncertain=0
  local -a suites=() nested_pytest_roots=() nested_cargo_manifests=() cargo_members=() _hc_ws_patterns=()
  _hc_load_suite_workspace_patterns "$proj"
  for config in pytest.ini .pytest.ini pyproject.toml setup.cfg tox.ini; do
    if _hc_pytest_config "$proj/$config"; then root_pytest=1; fi
  done
  [ ! -f "$proj/conftest.py" ] || root_pytest=1

  inv_file="$(umask 077; mktemp "${TMPDIR:-/tmp}/hc-suite-inv.XXXXXXXX" 2>/dev/null)" || return "$HC_OK"
  if ! git -C "$proj" ls-files -z -- Cargo.lock ':(glob)**/Cargo.toml' \
      ':(glob)**/go.mod' ':(glob)**/go.work' ':(glob)**/package.json' \
      ':(glob)**/pytest.ini' ':(glob)**/.pytest.ini' ':(glob)**/pyproject.toml' \
      ':(glob)**/setup.cfg' ':(glob)**/tox.ini' ':(glob)**/conftest.py' \
      ':(glob)**/test_*.py' ':(glob)**/*_test.py' \
      > "$inv_file" 2>/dev/null; then
    rm -f "$inv_file"
    return "$HC_OK"
  fi

  while IFS= read -r -d '' path; do
    _hc_suite_is_excluded_by_config "$path" ${_hc_pg_excludes[@]+"${_hc_pg_excludes[@]}"} && continue
    case "$path" in
      conftest.py|test_*.py|*_test.py|*/conftest.py|*/test_*.py)
        dir="$path"
        local found_boundary=0 bfile="" rel_under=""
        while [[ "$dir" = */* ]]; do
          dir="${dir%/*}"
          for bfile in pyproject.toml setup.cfg pytest.ini .pytest.ini tox.ini; do
            if [ -f "$proj/$dir/$bfile" ]; then
              found_boundary=1
              break 2
            fi
          done
        done
        if [ "$found_boundary" -eq 1 ]; then
          _hc_suite_is_excluded_by_config "$dir/$bfile" ${_hc_pg_excludes[@]+"${_hc_pg_excludes[@]}"} && continue
          rel_under="${path#"$dir"/}"
          case "$rel_under" in
            node_modules/*|*/node_modules/*|vendor/*|*/vendor/*|third_party/*|*/third_party/*)
              _hc_suite_path_excluded "$proj" "$path" ${_hc_pg_excludes[@]+"${_hc_pg_excludes[@]}"} && continue ;;
            *)
              if _hc_suite_path_excluded "$proj" "$path" ${_hc_pg_excludes[@]+"${_hc_pg_excludes[@]}"} &&
                 _hc_suite_path_excluded "$proj" "$dir/$bfile" ${_hc_pg_excludes[@]+"${_hc_pg_excludes[@]}"}; then
                continue
              fi ;;
          esac
          for known in ${nested_pytest_roots[@]+"${nested_pytest_roots[@]}"}; do
            [ "$known" != "$dir" ] || continue 2
          done
          nested_pytest_roots+=("$dir")
          continue
        fi
        _hc_suite_path_excluded "$proj" "$path" ${_hc_pg_excludes[@]+"${_hc_pg_excludes[@]}"} && continue
        root_pytest=1
        continue
        ;;
    esac
    _hc_suite_path_excluded "$proj" "$path" ${_hc_pg_excludes[@]+"${_hc_pg_excludes[@]}"} && continue
    case "$path" in
      Cargo.lock) root_cargo_lock=1 ;;
      Cargo.toml) root_cargo=1 ;;
      */Cargo.toml) nested_cargo_manifests+=("$path") ;;
      go.mod|go.work) root_go=1 ;;
      */go.mod) suites+=("Go (go test at ${path%/*})") ;;
      */go.work) suites+=("Go workspace (go test at ${path%/*})") ;;
      package.json)
        if _hc_js_has_real_test "$proj/package.json"; then root_js=1; fi
        ;;
      */package.json)
        if _hc_js_has_real_test "$proj/$path"; then
          suites+=("JavaScript (package.json test at ${path%/*})")
        fi
        ;;
      */pytest.ini|*/.pytest.ini|*/pyproject.toml|*/setup.cfg|*/tox.ini)
        if _hc_pytest_config "$proj/$path"; then
          dir="${path%/*}"
          for known in ${nested_pytest_roots[@]+"${nested_pytest_roots[@]}"}; do
            [ "$known" != "$dir" ] || continue 2
          done
          nested_pytest_roots+=("$dir")
        fi
        ;;
    esac
  done < "$inv_file"
  rm -f "$inv_file"

  if [ "$root_cargo" -eq 1 ] && [ "$root_cargo_lock" -eq 1 ] &&
     [ "${nested_cargo_manifests[0]+present}" = present ] && command -v cargo >/dev/null 2>&1 &&
     command -v jq >/dev/null 2>&1; then
    local abs_proj mpath
    abs_proj="$(unset CDPATH; cd -P -- "$proj" 2>/dev/null && pwd -P)" || abs_proj="$proj"
    while IFS= read -r mpath; do
      [ -n "$mpath" ] || continue
      mpath="${mpath#"$abs_proj"/}"
      mpath="${mpath#"$proj"/}"
      cargo_members+=("$mpath")
    done < <(cd "$proj" && cargo metadata --format-version 1 --no-deps --locked --offline 2>/dev/null |
      jq -r '.workspace_members as $m | .packages[] | select(.id as $id | $m | index($id)) | .manifest_path' 2>/dev/null || true)
  fi

  local -a all_suites=()
  [ "$root_js" -eq 0 ] || all_suites+=("JavaScript (package.json test)")
  [ "$root_pytest" -eq 0 ] || all_suites+=("Python (pytest)")
  [ "$root_go" -eq 0 ] || all_suites+=("Go (go test)")
  [ "$root_cargo" -eq 0 ] || all_suites+=("Rust (cargo test)")
  for known in ${suites[@]+"${suites[@]}"}; do
    all_suites+=("$known")
  done
  for dir in ${nested_pytest_roots[@]+"${nested_pytest_roots[@]}"}; do
    all_suites+=("Python (pytest at $dir)")
  done
  local cmanifest covered cmember
  for cmanifest in ${nested_cargo_manifests[@]+"${nested_cargo_manifests[@]}"}; do
    covered=0
    for cmember in ${cargo_members[@]+"${cargo_members[@]}"}; do
      if [ "$cmanifest" = "$cmember" ]; then covered=1; break; fi
    done
    [ "$covered" -eq 1 ] || all_suites+=("Rust (cargo test at ${cmanifest%/*})")
  done

  if [ "${#all_suites[@]}" -le 1 ]; then
    return "$HC_OK"
  fi

  local joined="" s
  for s in "${all_suites[@]}"; do
    joined="${joined:+$joined, }$s"
  done
  printf 'process-gate test command: %d test suites detected (%s) with no PROCESS_GATE_TEST_CMD declared — set a project-wide PROCESS_GATE_TEST_CMD in .claude/skills/process-gate-local/local.config.sh\n' \
    "${#all_suites[@]}" "$joined"
  return "$HC_WARN"
}
