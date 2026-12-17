#!/usr/bin/env bash
# Shared default-branch resolver (Spec 087 §6.15 W15).
# Sourced by process-gate and merge-check scripts. Do not run directly.
#
# pg_resolve_default_branch [<repo-dir>]
#   Resolves the repository's real default branch (never hardcoded "main"):
#   1. Require an `origin` remote in <repo-dir>; fail closed if missing.
#   2. Read `gh repo view --json defaultBranchRef` in <repo-dir>.
#   3. Cross-check against live `git ls-remote --symref origin HEAD`.
#      A missing `origin`, a failed read on either side, an empty branch name,
#      or a mismatch between `gh` and `origin HEAD` fails closed (returns 1).
#   4. Sync the local `refs/remotes/origin/HEAD` via `git remote set-head origin -a`
#      (or `set-head origin <branch>` if the remote tracking ref already exists
#      locally; fetches `refs/heads/<branch>:refs/remotes/origin/<branch>` first
#      when missing so `set-head origin -a` succeeds after a rename).
#   Sets PG_DEFAULT_BRANCH and PG_DEFAULT_TIP (40-character SHA from ls-remote)
#   and prints `<branch>\t<tip_sha>` on stdout.

pg_default_branch_run_bounded() {
  local secs="$1"; shift
  if command -v timeout >/dev/null 2>&1; then
    timeout -k 5 "$secs" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout -k 5 "$secs" "$@"
  else
    perl -e '
      use POSIX ();
      my $secs = shift @ARGV;
      my $pid = fork();
      exit 125 if !defined $pid;
      if ($pid == 0) { POSIX::setsid(); exec @ARGV or POSIX::_exit(127); }
      $SIG{ALRM} = sub { kill("TERM", -$pid); select(undef, undef, undef, 0.5); kill("KILL", -$pid); waitpid($pid, 0); exit(142); };
      alarm $secs;
      waitpid($pid, 0);
      my $st = $?;
      exit($st & 127 ? 128 + ($st & 127) : $st >> 8);
    ' "$secs" "$@"
  fi
}

pg_resolve_default_branch() {
  local dir="${1:-${PWD:-.}}" gh_branch="" ls_out="" sym_branch="" tip_sha="" line=""
  local net_timeout="${TRELLIS_MERGE_CHECK_GH_TIMEOUT:-60}"
  case "$net_timeout" in ''|0|*[!0-9]*) net_timeout=60 ;; esac
  PG_DEFAULT_BRANCH=""
  PG_DEFAULT_TIP=""

  if [ ! -d "$dir" ]; then
    printf 'default-branch: directory does not exist: %s\n' "$dir" >&2
    return 1
  fi
  if ! git -C "$dir" remote get-url origin >/dev/null 2>&1; then
    printf 'default-branch: missing origin remote in %s\n' "$dir" >&2
    return 1
  fi
  if ! command -v gh >/dev/null 2>&1; then
    printf 'default-branch: gh CLI is unavailable\n' >&2
    return 1
  fi

  gh_branch="$(cd "$dir" && pg_default_branch_run_bounded "$net_timeout" gh repo view --json defaultBranchRef --jq '.defaultBranchRef.name // empty' 2>/dev/null)" || gh_branch=""
  if [ -z "$gh_branch" ]; then
    printf 'default-branch: gh repo view could not read defaultBranchRef\n' >&2
    return 1
  fi

  if ! ls_out="$(pg_default_branch_run_bounded "$net_timeout" env GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never git -C "$dir" ls-remote --symref origin HEAD </dev/null 2>/dev/null)" || [ -z "$ls_out" ]; then
    printf 'default-branch: git ls-remote --symref origin HEAD failed\n' >&2
    return 1
  fi

  while IFS= read -r line; do
    case "$line" in
      'ref: refs/heads/'*$'\tHEAD')
        sym_branch="${line#ref: refs/heads/}"
        sym_branch="${sym_branch%$'\tHEAD'}"
        ;;
      *$'\tHEAD')
        tip_sha="${line%$'\tHEAD'}"
        ;;
    esac
  done <<< "$ls_out"

  if [ -z "$sym_branch" ]; then
    printf 'default-branch: origin HEAD symref did not resolve to refs/heads/*\n' >&2
    return 1
  fi
  case "$tip_sha" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
    *)
      printf 'default-branch: origin HEAD did not return a 40-char commit SHA (got: %s)\n' "${tip_sha:-<empty>}" >&2
      return 1
      ;;
  esac
  if [ "$gh_branch" != "$sym_branch" ]; then
    printf 'default-branch: mismatch between gh (%s) and origin HEAD (%s)\n' "$gh_branch" "$sym_branch" >&2
    return 1
  fi

  # Ensure the remote-tracking ref exists locally before `remote set-head -a`
  # so a renamed default branch updates `refs/remotes/origin/HEAD` cleanly.
  if ! git -C "$dir" rev-parse -q --verify "refs/remotes/origin/$sym_branch^0" >/dev/null 2>&1; then
    pg_default_branch_run_bounded "$net_timeout" env GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never git -C "$dir" fetch --no-tags -q origin "+refs/heads/$sym_branch:refs/remotes/origin/$sym_branch" </dev/null >/dev/null 2>&1 || {
      printf 'default-branch: failed to fetch origin/%s\n' "$sym_branch" >&2
      return 1
    }
  fi
  if ! pg_default_branch_run_bounded "$net_timeout" env GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never git -C "$dir" remote set-head origin -a </dev/null >/dev/null 2>&1; then
    printf 'default-branch: git remote set-head origin -a failed\n' >&2
    return 1
  fi

  # shellcheck disable=SC2034
  PG_DEFAULT_BRANCH="$sym_branch"
  # shellcheck disable=SC2034
  PG_DEFAULT_TIP="$tip_sha"
  printf '%s\t%s\n' "$sym_branch" "$tip_sha"
}
