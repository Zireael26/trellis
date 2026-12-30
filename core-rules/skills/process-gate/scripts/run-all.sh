#!/usr/bin/env bash
# Run all canonical gates + project-local stack-profile validators.
# Usage: run-all.sh [--range=<gitspec> | --base=<ref>] [--mode=push|merge]
# Output: a single verdict block as defined in SKILL.md.
#
# --mode (default merge) controls PR-shape downgrade (DL-P7-02): at push, a
# FAIL in the PR-shape gates (PR hygiene, Docs discipline) is remapped
# to WARN so a WIP push is not blocked on shape. The always-hard gates
# (Secrets, Bypass markers, Tests, Security) NEVER downgrade at any mode. At
# merge the verdict is strict — no downgrade. A MISSING --mode resolves to merge
# (the fail-closed default); an UNKNOWN --mode VALUE is refused by the argument
# guard below rather than reinterpreted, so a typo is reported, not silently
# downgraded to the strict mode. Merge mode takes NO default range: without an
# explicit --range or --base it refuses with exit 1 before any check runs (a
# scratch clone with no local main/master would otherwise gate only
# HEAD~1..HEAD).
#
# Gate config (process-gate-local/local.config.sh, stack validators, the
# secrets allowlist) is read from the range BASE as data, never from the tree
# under review. A range that changes gate config is gated with the base config
# and prints a notice; at merge it is BLOCKED until the repo owner has posted
# `gate-config-approved: <head sha>` on the PR (read via gh; no override).
# A push that targets main/master (pre-push passes --target=main) is BLOCKED
# on a gate-config change even with an approved PR. Every BLOCKED exit renders
# an Overall line; callers treat a passing rc without one as a failure.

# Drop every function this shell already has — imported from the environment
# (exported BASH_FUNC_*) or planted by a startup file — before anything runs,
# so none can stand in for a command and none is passed on to a row. Every
# command name can be shadowed, `builtin`, `unset` and `set` included; a
# variable assignment cannot. POSIXLY_CORRECT turns on POSIX mode, where the
# special builtins (`unset`, `set`) are found before functions, so the first
# purge cannot be intercepted; the rest go once `builtin` is the real one.
# (Same prologue as security-gate/scripts/run-diff.sh.)
POSIXLY_CORRECT=y
unset -f builtin command type set unset compgen
set +o posix
builtin unset POSIXLY_CORRECT
while builtin read -r __pg_fn; do
  builtin unset -f "$__pg_fn"
done < <(builtin compgen -A function)
builtin unset __pg_fn
set -uo pipefail
# No startup file runs in anything this aggregator launches: rows start with
# `bash -p` (no imported functions, no BASH_ENV), and only validators get the
# trusted BASH_ENV guard set below. A startup file inherited by run-all itself
# has already run before this line, so direct callers launch it clean:
# bash -p run-all.sh (the pre-push carriers do).
unset BASH_ENV ENV
# Tests scope/receipt inputs are gate-owned, never caller-supplied.
unset PG_TESTS_BASE PG_TESTS_HEAD PG_TESTS_RECEIPT_FILE
_pg_fast_eligible_remote="${PG_FAST_PUSH_ELIGIBLE_REMOTE:-}"
_pg_policy_remote="${PG_PUSH_POLICY_REMOTE:-}"
_pg_prepush_rh_remote="${TRELLIS_PREPUSH_REMOTE_HEAD_REMOTE:-}"
_pg_prepush_rh_branch="${TRELLIS_PREPUSH_REMOTE_HEAD_BRANCH:-}"
_pg_prepush_rh_sha="${TRELLIS_PREPUSH_REMOTE_HEAD_SHA:-}"
_pg_prepush_empty_head="${TRELLIS_PREPUSH_EMPTY_REMOTE_HEAD:-}"
_pg_prepush_tips="${TRELLIS_PREPUSH_REMOTE_TIPS_FILE:-}"
unset PG_FAST_PUSH_ELIGIBLE_REMOTE PG_PUSH_POLICY_REMOTE
unset TRELLIS_PREPUSH_REMOTE_HEAD_REMOTE TRELLIS_PREPUSH_REMOTE_HEAD_BRANCH TRELLIS_PREPUSH_REMOTE_HEAD_SHA
unset TRELLIS_PREPUSH_EMPTY_REMOTE_HEAD TRELLIS_PREPUSH_REMOTE_TIPS_FILE

SKILL_DIR="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib/common.sh
. "$SKILL_DIR/scripts/lib/common.sh"
# A startup file may already have run in this shell: drop any functions it
# planted over the tools before the gate uses them.
pg_unshadow

# common.sh sets `set -euo pipefail`. The aggregator INTENTIONALLY runs
# child gates that may exit non-zero (warn=2, fail=1) — disable -e so those
# returns get captured into RESULTS rather than exiting the aggregator.
set +e

# --- argument guard -------------------------------------------------------
# Neither pg_parse_range nor pg_parse_mode has an unknown-argument arm: they
# scan for their own prefix and silently ignore everything else. That made
# `run-all.sh --help` — and any typo'd flag — start a FULL gate run against the
# defaulted range instead of reporting the mistake. Observed 2026-09-07: a
# `--help` invocation launched a complete four-shard suite. Validate here,
# before any gate work, and refuse rather than launch. Documented valid flags
# are --range=<gitspec>, --base=<ref> (spec 067), --mode=push|merge and
# --target=main.
pg_usage() {
  printf 'Usage: run-all.sh [--range=<gitspec> | --base=<ref>] [--mode=push|merge|checks|review] [--branch=<name>] [--target=main]\n'
  printf '\n'
  printf '  --range=<gitspec>  commit range to gate, used verbatim\n'
  printf '  --base=<ref>       gate merge-base(<ref>, HEAD)..HEAD. Merge, checks and\n'
  printf '                     review modes need --range or --base and take no default;\n'
  printf '                     in push mode with neither flag the diff-base resolver\n'
  printf '                     (lib/diff-base.sh) picks the base; if it cannot,\n'
  printf '                     every commit not on local main (else master) is\n'
  printf '                     gated, else the run refuses (never HEAD~1..HEAD)\n'
  printf '  --mode=push|merge|checks|review\n'
  printf '                     verdict strictness (default merge when the flag is\n'
  printf '                     absent; any other value is refused, not remapped)\n'
  printf '  --branch=<name>    branch name forwarded to check-pr.sh on detached checkouts\n'
  printf '  --target=main      the push targets main/master (set by pre-push): a\n'
  printf '                     gate-config change is BLOCKED, approved or not\n'
  printf '  --fast-eligible=<remote>\n'
  printf '                     pre-push proved a non-default branch push to <remote>;\n'
  printf '                     cross-checked live against git ls-remote --symref\n'
  printf '  --skip-review      render the merge-mode Review row n/a: for pre-PR local\n'
  printf '                     acceptance (herdr-foreman accept-branch) only; a PR\n'
  printf '                     merge never passes it\n'
  printf '  --tag-push         full Tests unless a verified release tag can reuse\n'
  printf '  --release-tag=REF:OID  pushed tag identity; reverified by Tests\n'
  printf '  --config-base=left read gate config from the left side of an a...b range\n'
  printf '  -h, --help         print this and exit without running any gate\n'
}
_pg_range=""; _pg_base=""; _pg_branch=""; _pg_policy_rev_arg=""
_pg_tag_args=()
# --config-base=left: for an a...b range, read gate config from a (the live
# default tip the merge queue builds on) instead of merge-base(a, b). The diff
# and the approvals still follow the range. Only the flag sets it.
unset PG_CONFIG_BASE_SIDE
for arg in "$@"; do
  case "$arg" in
    -h|--help)
      pg_usage
      exit 0
      ;;
    --config-base=left)
      PG_CONFIG_BASE_SIDE=left
      export PG_CONFIG_BASE_SIDE
      ;;
    --config-base=*)
      printf 'run-all.sh: unknown --config-base value: %s (supported: left)\n' "${arg#--config-base=}" >&2
      exit 2
      ;;
    --mode=*)
      # Validate the VALUE, not just the shape. pg_parse_mode resolves any
      # unknown value to `merge` silently; fail-closed is the right default but
      # a typo should be reported, not reinterpreted. Supported values are
      # exactly those documented in the usage line and the header comment.
      case "${arg#--mode=}" in
        push|merge|checks|review) ;;
        *)
          printf 'run-all.sh: unknown --mode value: %s (supported: push, merge, checks, review)\n' "${arg#--mode=}" >&2
          pg_usage >&2
          exit 2
          ;;
      esac
      ;;
    --branch=*)
      if [ -z "${arg#--branch=}" ]; then
        printf 'run-all.sh: --branch= requires a branch name\n' >&2
        pg_usage >&2
        exit 2
      fi
      _pg_branch="${arg#--branch=}"
      ;;
    --fast-eligible=*)
      if [ -z "${arg#--fast-eligible=}" ]; then
        printf 'run-all.sh: --fast-eligible= requires a remote name\n' >&2
        pg_usage >&2
        exit 2
      fi
      _pg_fast_eligible_remote="${arg#--fast-eligible=}"
      ;;
    --policy-rev=*)
      if [ -z "${arg#--policy-rev=}" ]; then
        printf 'run-all.sh: --policy-rev= requires a commit\n' >&2
        pg_usage >&2
        exit 2
      fi
      _pg_policy_rev_arg="${arg#--policy-rev=}"
      ;;
    --tag-push|--release-tag=*) _pg_tag_args+=("$arg") ;;
    --target=main|--skip-review|--force-full-tests) ;;
    --target=*)
      printf 'run-all.sh: unknown --target value: %s (supported: main)\n' "${arg#--target=}" >&2
      pg_usage >&2
      exit 2
      ;;
    --range=*)
      if [ -z "${arg#--range=}" ]; then
        printf 'run-all.sh: --range= requires a gitspec\n' >&2
        pg_usage >&2
        exit 2
      fi
      _pg_range="${arg#--range=}"
      ;;
    --base=*)
      if [ -z "${arg#--base=}" ]; then
        printf 'run-all.sh: --base= requires a ref\n' >&2
        pg_usage >&2
        exit 2
      fi
      _pg_base="${arg#--base=}"
      ;;
    *)
      printf 'run-all.sh: unknown argument: %s\n' "$arg" >&2
      pg_usage >&2
      exit 2
      ;;
  esac
done

PG_MODE="$(pg_parse_mode "$@")"
export PG_MODE
PG_TARGET_MAIN=false
PG_TAG_PUSH=false
PG_SKIP_REVIEW=false
PG_FORCE_FULL_TESTS=false
for arg in "$@"; do
  [ "$arg" != --target=main ] || PG_TARGET_MAIN=true
  [ "$arg" != --tag-push ] || PG_TAG_PUSH=true
  [ "$arg" != --skip-review ] || PG_SKIP_REVIEW=true
  [ "$arg" != --force-full-tests ] || PG_FORCE_FULL_TESTS=true
done
# Coordinator ruling 1.3.11 (fail-closed merge range): merge mode never
# defaults a range. Without an explicit --range or --base a scratch clone with
# no local main/master would gate only HEAD~1..HEAD while reporting a full
# merge verdict. Refuse here — one place, before any check runs — with the
# BLOCKED code (exit 1): the pre-push rc mapping lets exit 2 through as
# NEEDS-CHANGES warn, so only 1 fails the push closed. --base satisfies it
# (spec 067: pr-gate-shiftleft passes --base=<PR base>); any explicit --range
# is unaffected in either mode.
if [ "$PG_MODE" != push ] && [ -z "$_pg_range" ] && [ -z "$_pg_base" ]; then
  printf '%s mode requires --range/--base\n' "$PG_MODE" >&2
  exit 1
fi
# Spec 067: resolve once in this shell, so every row and the receipt printed
# under the verdict header share one range. An explicit --range stays verbatim
# (R1) and is gated even when the resolver cannot verify it; --base must
# resolve, and no flag must resolve or take the D1 main/master fallback
# (pg_resolve_diff_base), or the run stops before any check. This block never
# refuses on mode; merge mode's own --range/--base requirement is 1.3.11's,
# ahead of it.
if [ -n "$_pg_range" ] && [ -n "$_pg_base" ]; then
  printf 'run-all.sh: pass --range or --base, not both\n' >&2
  pg_usage >&2
  exit 2
fi
pg_resolve_diff_base "$@"; _pg_db_rc=$?
DIFF_BASE_RECEIPT="$(db_receipt)"
RANGE="${_pg_range:-$DB_RANGE}"
if [ -z "$_pg_range" ] && [ "$_pg_db_rc" -ne 0 ]; then
  printf '%s\nrun-all.sh: %s\n' "$DIFF_BASE_RECEIPT" "$DB_REASON" >&2
  exit 1
fi
PROJECT_DIR="$(pg_project_dir)"
# Snapshot the Tests endpoints before any row can move a ref. Three-dot uses
# its merge-base, and an explicit head need not be the checkout HEAD.
_pg_tests_range="$RANGE"
if _pg_tests_base="$(pg_range_base "$PROJECT_DIR" "$RANGE")" &&
   _pg_tests_head="$(pg_range_head "$PROJECT_DIR" "$RANGE")"; then
  _pg_tests_range="$_pg_tests_base..$_pg_tests_head"
else
  _pg_tests_base=""; _pg_tests_head=""
fi

# The first push of the default branch to an empty repository: no pull request
# can exist before it. The managed dispatcher proves with a live ls-remote that
# the remote has no refs and names the pushed commit (attachment.sh
# trellis_resolve_prepush_empty_remote); it must be this range's head, from the
# empty tree. Only the open-PR rule (the PR lookup in PR hygiene, and Review)
# is waived. Every other row runs and blocks, gate-config changes included.
PG_FIRST_PUSH=false
if [ -n "$_pg_prepush_empty_head" ] && [ "$PG_MODE" = merge ] && [ "$PG_TARGET_MAIN" = true ] &&
   [ "${TRELLIS_ALLOW_MAIN_PUSH:-}" = 1 ] &&
   [ "$RANGE" = "$(git -C "$PROJECT_DIR" hash-object -t tree /dev/null 2>/dev/null)..$_pg_prepush_empty_head" ]; then
  PG_FIRST_PUSH=true
  printf 'open-PR rule waived: TRELLIS_ALLOW_MAIN_PUSH=1 is set and a live git ls-remote found no refs in the remote, so this first push of %s can have no pull request. Every other check still runs.\n\n' "$_pg_prepush_empty_head"
fi

# A refusal that still renders a verdict: callers treat a passing rc without an
# Overall line as a failure, so every early BLOCKED carries one.
pg_blocked_verdict() {
  local blocked_label="BLOCKED"
  case "$PG_MODE" in
    checks) blocked_label="CHECKS (BLOCKED)" ;;
    review) blocked_label="REVIEW (BLOCKED)" ;;
  esac
  printf "## process-gate verdict (mode=%s)\n\n%s\n\nOverall: %s\n\n" "$PG_MODE" "$1" "$blocked_label"
  exit 1
}

# pg_verify_fast_eligible_remote <dir> <remote>: verify <remote> is a configured
# remote whose local refs/remotes/<remote>/HEAD symbolic-ref matches live
# `git ls-remote --symref <remote> HEAD`. Any missing ref, unconfigured URL or
# mismatch fails closed (returns 1) so the fast push profile cannot activate.
# Also require the live default commit SHA itself to be present locally
# (fetching if absent) rather than substituting a stale cached tracking tip.
# Run a command in its own process group with a hard wall-clock deadline so a
# stalled remote transport or credential helper cannot hang pre-push.
pg_run_bounded() {
  local secs="$1"
  shift
  case "$secs" in ''|*[!0-9]*) secs=15 ;; esac
  secs=$((10#$secs))
  if [ "$secs" -lt 1 ] || [ "$secs" -gt 15 ]; then secs=15; fi
  if [ -x /usr/bin/perl ]; then
    /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB /usr/bin/perl -e '
      use POSIX ();
      my $secs = shift @ARGV;
      my $pid = fork();
      exit 125 if !defined $pid;
      if ($pid == 0) { POSIX::setsid(); exec @ARGV or POSIX::_exit(127); }
      my $cleanup = sub {
        my ($sig) = @_;
        kill("TERM", -$pid);
        select(undef, undef, undef, 0.5);
        kill("KILL", -$pid);
        waitpid($pid, 0);
        exit($sig eq "ALRM" ? 142 : ($sig eq "HUP" ? 129 : ($sig eq "INT" ? 130 : 143)));
      };
      $SIG{ALRM} = sub { $cleanup->("ALRM") };
      $SIG{TERM} = sub { $cleanup->("TERM") };
      $SIG{INT}  = sub { $cleanup->("INT") };
      $SIG{HUP}  = sub { $cleanup->("HUP") };
      alarm $secs;
      waitpid($pid, 0);
      my $st = $?;
      exit($st & 127 ? 128 + ($st & 127) : $st >> 8);
    ' "$secs" "$@"
  elif command -v timeout >/dev/null 2>&1; then
    timeout -k 5 "$secs" "$@"
  elif command -v gtimeout >/dev/null 2>&1; then
    gtimeout -k 5 "$secs" "$@"
  else
    return 125
  fi
}

PG_VERIFY_DEFAULT_COMMIT=""
pg_verify_fast_eligible_remote() {
  local dir="$1" remote="$2" fetch_url="" push_url="" local_sym="" local_branch="" ls_out="" live_branch="" live_tip="" line=""
  local net_timeout="${PG_REMOTE_HEAD_TIMEOUT:-15}"
  PG_VERIFY_DEFAULT_COMMIT=""
  [ -n "$remote" ] || return 1
  fetch_url="$(git -C "$dir" remote get-url -- "$remote" 2>/dev/null)" || return 1
  push_url="$(git -C "$dir" remote get-url --push -- "$remote" 2>/dev/null)" || return 1
  [ -n "$fetch_url" ] && [ "$fetch_url" = "$push_url" ] || return 1
  local_sym="$(git -C "$dir" symbolic-ref -q "refs/remotes/$remote/HEAD" 2>/dev/null)" || return 1
  env GIT_NO_LAZY_FETCH=1 git -C "$dir" rev-parse -q --verify "${local_sym}^0" >/dev/null 2>&1 || return 1
  local_branch="${local_sym#"refs/remotes/$remote/"}"
  [ -n "$local_branch" ] && [ "$local_branch" != "$local_sym" ] || return 1
  if [ -n "$_pg_prepush_rh_remote" ] && [ "$_pg_prepush_rh_remote" = "$remote" ] && [ "$_pg_prepush_rh_branch" = "$local_branch" ]; then
    case "$_pg_prepush_rh_sha" in
      ''|*[!0-9a-fA-F]*) ;;
      *)
        if { [ "${#_pg_prepush_rh_sha}" -eq 40 ] || [ "${#_pg_prepush_rh_sha}" -eq 64 ]; } &&
           env GIT_NO_LAZY_FETCH=1 git -C "$dir" cat-file -e "${_pg_prepush_rh_sha}^{commit}" 2>/dev/null; then
          PG_VERIFY_DEFAULT_COMMIT="$_pg_prepush_rh_sha"
          return 0
        fi
        ;;
    esac
  fi
  ls_out="$(pg_run_bounded "$net_timeout" env GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never git -C "$dir" ls-remote --symref -- "$remote" HEAD </dev/null 2>/dev/null)" || return 1
  while IFS= read -r line; do
    case "$line" in
      'ref: refs/heads/'*$'\tHEAD')
        live_branch="${line#ref: refs/heads/}"
        live_branch="${live_branch%$'\tHEAD'}"
        ;;
      *$'\tHEAD')
        live_tip="${line%$'\tHEAD'}"
        ;;
    esac
  done <<< "$ls_out"
  [ -n "$live_branch" ] && [ "$live_branch" = "$local_branch" ] || return 1
  case "$live_tip" in
    ''|*[!0-9a-fA-F]*) return 1 ;;
  esac
  [ "${#live_tip}" -eq 40 ] || [ "${#live_tip}" -eq 64 ] || return 1
  if ! env GIT_NO_LAZY_FETCH=1 git -C "$dir" cat-file -e "${live_tip}^{commit}" 2>/dev/null; then
    pg_run_bounded "$net_timeout" env GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never git -C "$dir" fetch --no-tags -q -- "$remote" "refs/heads/$live_branch" </dev/null >/dev/null 2>&1 || true
    env GIT_NO_LAZY_FETCH=1 git -C "$dir" cat-file -e "${live_tip}^{commit}" 2>/dev/null || return 1
  fi
  PG_VERIFY_DEFAULT_COMMIT="$live_tip"
  [ -n "$PG_VERIFY_DEFAULT_COMMIT" ]
}

# Separate the diff endpoints from the trusted policy revision. On feature-branch
# pushes, resolve the verified default tip BEFORE loading config so an unapproved
# prior feature push can never supply policy (Secrets skip/allowlist, Tests cmd,
# or split overrides) for the next push. Load config ONCE into clean state.
PG_POLICY_REV=""
PG_FAST_REMOTE_VERIFIED=false
if [ -n "$_pg_policy_rev_arg" ]; then
  PG_POLICY_REV="$(git -C "$PROJECT_DIR" rev-parse --verify -q "${_pg_policy_rev_arg}^{commit}" 2>/dev/null)" ||
    pg_blocked_verdict "process-gate cannot resolve policy revision $_pg_policy_rev_arg"
fi
if [ "$PG_MODE" = push ] && [ "${#_pg_tag_args[@]}" -eq 0 ] && [ "$PG_TARGET_MAIN" = false ]; then
  if [ -n "$_pg_fast_eligible_remote" ] && pg_verify_fast_eligible_remote "$PROJECT_DIR" "$_pg_fast_eligible_remote"; then
    PG_FAST_REMOTE_VERIFIED=true
    PG_POLICY_REV="$PG_VERIFY_DEFAULT_COMMIT"
  elif [ -z "$PG_POLICY_REV" ] && [ -n "${_pg_policy_remote:-$_pg_fast_eligible_remote}" ]; then
    # Live check failed or remote lacked HEAD symref (takes full path), but still
    # prefer the remote default tracking ref over an unapproved prior feature tip.
    _pg_pr_remote="${_pg_policy_remote:-$_pg_fast_eligible_remote}"
    _pg_cached_sym="$(git -C "$PROJECT_DIR" symbolic-ref -q "refs/remotes/$_pg_pr_remote/HEAD" 2>/dev/null || true)"
    for _pg_cand_ref in "$_pg_cached_sym" "refs/remotes/$_pg_pr_remote/main" "refs/remotes/$_pg_pr_remote/master"; do
      [ -n "$_pg_cand_ref" ] || continue
      if PG_POLICY_REV="$(env GIT_NO_LAZY_FETCH=1 git -C "$PROJECT_DIR" rev-parse --verify -q "${_pg_cand_ref}^{commit}" 2>/dev/null)"; then
        break
      fi
    done
    unset _pg_pr_remote _pg_cached_sym _pg_cand_ref
  fi
fi

# Config comes from the trusted policy revision (or range BASE) as data, never
# from the tree under review: a range cannot loosen the gate that judges it.
# PROCESS_GATE_SPLIT defaults to 1 (opt-out with PROCESS_GATE_SPLIT=0 in base
# config) and cannot be forced from the caller's environment.
unset PROCESS_GATE_SPLIT PROCESS_GATE_FAST_TEST_CMD PROCESS_GATE_FAST_TYPECHECK_CMD PROCESS_GATE_FAST_LINT_CMD PROCESS_GATE_PUSH_CAP_SECONDS
PG_CONFIG_ERROR=""
if [ -n "$PG_POLICY_REV" ]; then
  pg_load_config --range="$RANGE" --policy-rev="$PG_POLICY_REV" >/dev/null ||
    pg_blocked_verdict "${PG_CONFIG_ERROR:-process-gate default-tip config did not load}"
else
  pg_load_config --range="$RANGE" >/dev/null ||
    pg_blocked_verdict "${PG_CONFIG_ERROR:-process-gate local config did not load}"
fi

PG_FAST_PUSH=false
PG_SPLIT_BASE_COMMIT=""
if [ "$PG_FAST_REMOTE_VERIFIED" = true ] && [ "${PROCESS_GATE_SPLIT:-1}" = "1" ]; then
  PG_FAST_PUSH=true
  PG_SPLIT_BASE_COMMIT="$PG_VERIFY_DEFAULT_COMMIT"
  PG_FAST_PUSH_START="$(python3 -I -c 'import time; print(f"{time.time():.3f}")' 2>/dev/null || date +%s)"
fi

# pg_audit_dir_values: read a security-gate local config on stdin with the
# security gate's own data grammar (run-diff.sh parse_config_data): blank and
# comment lines, and SECURITY_GATE_*/LLM_* = a bare word, '...', "..." without
# $ ` \, or "${KEY:-literal}" naming its own key. Prints every value assigned
# to SECURITY_GATE_AUDIT_DIR; non-zero when any line is not data.
pg_audit_dir_values() {
  local line key val raw tail whitespace=$' \t\r\n\v\f'
  # Literal shell patterns also preserve invalid bytes; UTF-8 EREs do not.
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[!$whitespace]*}"}"
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in *=*) ;; *) return 1 ;; esac
    key=${line%%=*} val=${line#*=}
    case "$key" in SECURITY_GATE_?*) raw=${key#SECURITY_GATE_} ;; LLM_?*) raw=${key#LLM_} ;; *) return 1 ;; esac
    case "$raw" in *[!ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_]*) return 1 ;; esac
    case "$val" in
      '"'*)
        val=${val#'"'}
        case "$val" in *'"'*) tail=${val#*'"'}; val=${val%%'"'*} ;; *) return 1 ;; esac
        case "$val" in
          '${'*':-'*'}')
            raw=${val#'${'}; raw=${raw%%':-'*}
            [ "$raw" = "$key" ] || return 1
            val=${val#*':-'}; val=${val%'}'}
            case "$val" in *'}'*) return 1 ;; esac ;;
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
    [ "$key" != SECURITY_GATE_AUDIT_DIR ] || printf '%s\n' "$val"
  done
}

# pg_add_audit_dir <dir>: add a normalised audit dir to PG_AUDIT_DIRS.
pg_add_audit_dir() {
  local d="$1"
  while [ "${d#./}" != "$d" ]; do d="${d#./}"; done
  while [ "${d%/}" != "$d" ]; do d="${d%/}"; done
  [ -z "$d" ] || PG_AUDIT_DIRS+=("$d")
}

# The security gate reads baselines from SECURITY_GATE_AUDIT_DIR (default
# audits), which the environment or its base-side local config may set. Every
# candidate dir is gate-config namespace (pg_is_gate_config_path): audits/,
# the environment's (which can only add one) and every value either config
# twin assigns. A config the security gate would not read as data makes every
# *-baseline-*.json at any depth gate config (PG_AUDIT_ANY).
PG_AUDIT_DIRS=(audits)
PG_AUDIT_ANY=false
pg_add_audit_dir "${SECURITY_GATE_AUDIT_DIR:-}"
for _rel in .claude/skills/security-gate-local/local.config.sh .agents/skills/security-gate-local/local.config.sh; do
  _rc=0
  pg_base_path "$PROJECT_DIR" "$PG_CONFIG_BASE" "$_rel" || _rc=$?
  case "$_rc" in
    0) ;;
    1) continue ;;
    *) pg_blocked_verdict "security-gate local config $_rel at range base $PG_CONFIG_BASE is not a regular file, or is reached through a symlink (or could not be read)" ;;
  esac
  _content="$(git -C "$PROJECT_DIR" show "$PG_CONFIG_BASE:./$_rel")" ||
    pg_blocked_verdict "process-gate cannot read $_rel at range base $PG_CONFIG_BASE"
  if _values="$(pg_audit_dir_values <<< "$_content")"; then
    while IFS= read -r _v; do
      pg_add_audit_dir "$_v"
    done <<< "$_values"
  else
    PG_AUDIT_ANY=true
  fi
done
unset _rel _rc _content _values _v

# Bash 3.2 compatibility: parallel arrays instead of associative arrays.
# idx: 0 PR hygiene, 1 Secrets, 2 Bypass markers, 3 Tests & coverage,
#      4 Docs discipline, 5 Stack profile, 6 Security (diff),
#      8 Anti-slop (idx 7 retired with Analyze).
LABELS=("PR hygiene" "Secrets" "Bypass markers" "Tests & coverage" "Docs discipline" "Stack profile" "Security (diff)" "" "Anti-slop")
RESULTS=("" "" "" "" "" "" "" "" "")
FINDINGS=("" "" "" "" "" "" "" "" "")

set_result() {
  local idx="$1" status="$2" out="$3"
  RESULTS[$idx]="$status"
  FINDINGS[$idx]="$out"
}

# PR-shape downgrade set (DL-P7-02): a FAIL in these gates is remapped to WARN
# ONLY when PG_MODE=push. The always-hard gates (1 Secrets, 2 Bypass markers,
# 3 Tests, 6 Security) are deliberately absent and NEVER downgrade. Stack
# profile (5) is set inline (not via run_gate) and keeps its validator verdict.
pg_is_pr_shape_idx() {
  case "$1" in
    0|4) return 0 ;;
    *)   return 1 ;;
  esac
}

# Non-short-reading line-prefix check (never trips SIGPIPE under pipefail on >64 KiB output).
pg_has_line_prefix() {
  local text="$1" prefix="$2"
  case "$text" in
    "$prefix"*|*$'\n'"$prefix"*) return 0 ;;
    *) return 1 ;;
  esac
}

run_gate() {
  local idx="$1" script="$2"
  local out rc status gate_range="$RANGE" pr_status_file="" pr_hard_ai=0
  local -a policy_args=() extra_args=()
  shift 2
  [ "$idx" != 3 ] || gate_range="$_pg_tests_range"
  [ -z "${PG_POLICY_REV:-}" ] || policy_args=("--policy-rev=$PG_POLICY_REV")
  if [ "$idx" = 0 ] && [ -n "${PG_SCRATCH:-}" ] && [ -d "${PG_SCRATCH:-}" ]; then
    pr_status_file="$PG_SCRATCH/pr-hard-fail.$$.status"
    : > "$pr_status_file"
    extra_args=("--status-file=$pr_status_file")
  fi
  out="$(env -u BASH_ENV -u ENV bash -p "$script" --range="$gate_range" ${policy_args[@]+"${policy_args[@]}"} ${extra_args[@]+"${extra_args[@]}"} "$@" 2>&1)"; rc=$?
  case "$rc" in
    0)
      if [ "$idx" != 6 ] && pg_has_line_prefix "$out" "notice "; then
        status="notice"
      else
        status="pass"
      fi
      ;;
    2) status="warn" ;;
    *) status="fail" ;;
  esac
  if [ "$idx" = 0 ]; then
    if [ -n "$pr_status_file" ] && [ -s "$pr_status_file" ] && grep -Fxq 'hard_fail=ai-attribution' "$pr_status_file"; then
      pr_hard_ai=1
    elif pg_has_line_prefix "$out" "  ai-attribution: "; then
      pr_hard_ai=1
    fi
    [ -z "$pr_status_file" ] || rm -f "$pr_status_file"
  fi
  # Mode-aware downgrade: at push, a PR-shape FAIL becomes WARN. Never at merge,
  # never for the always-hard gates. Keyed on idx membership + PG_MODE, except
  # that AI attribution (structured status or "ai-attribution:" findings) is not
  # PR shape: it stays a push failure, so a commit made with the commit-msg hook
  # skipped cannot reach the remote (merge never re-reads commits).
  if [ "$status" = "fail" ] && [ "$PG_MODE" = "push" ] && pg_is_pr_shape_idx "$idx" &&
     [ "$pr_hard_ai" -eq 0 ]; then
    status="warn"
    out="${out}"$'\n'"  [process-gate] mode=push: PR-shape FAIL downgraded to WARN (would BLOCK at merge)"
  fi
  set_result "$idx" "$status" "$out"
}

# pg_normalize_rel <path>: collapse `.`/`..` in a project-relative path. Prints
# nothing for a path that escapes the project.
pg_normalize_rel() {
  local parts part kept=() k=0 i out
  IFS=/ read -r -a parts <<< "$1"
  for part in ${parts[@]+"${parts[@]}"}; do
    case "$part" in
      ''|.) ;;
      ..) [ "$k" -gt 0 ] || return 0; k=$((k - 1)) ;;
      *) kept[k]="$part"; k=$((k + 1)) ;;
    esac
  done
  [ "$k" -gt 0 ] || return 0
  out="${kept[0]}"
  for ((i = 1; i < k; i++)); do out="$out/${kept[i]}"; done
  printf '%s\n' "$out"
}

# pg_normalize_abs <absolute path>: collapse `//`, `.` and `..` lexically.
pg_normalize_abs() {
  local parts part kept=() k=0 i out=""
  IFS=/ read -r -a parts <<< "$1"
  for part in ${parts[@]+"${parts[@]}"}; do
    case "$part" in
      ''|.) ;;
      ..) [ "$k" -eq 0 ] || k=$((k - 1)) ;;
      *) kept[k]="$part"; k=$((k + 1)) ;;
    esac
  done
  for ((i = 0; i < k; i++)); do out="$out/${kept[i]}"; done
  printf '%s\n' "${out:-/}"
}

# project_rel_of <absolute path>: the project-relative path of a validator
# named by absolute path. Only the PROJECT ROOT is resolved physically: the
# path is normalised lexically and matched against the root's logical or
# physical spelling, or against an outside directory whose physical path is
# exactly the root (a symlinked alias of the root). Nothing below the root is
# resolved in the working tree: pg_base_path walks the rest in the BASE tree,
# so a range cannot redirect a validator through its own directory symlinks.
# Prints nothing when the path is outside the project, or reaches into it
# through a symlink to a subdirectory.
project_rel_of() {
  local p prefix="" part rest phys
  p="$(pg_normalize_abs "$1")"
  case "$p" in
    "$PROJECT_LOG"/*) pg_normalize_rel "${p#"$PROJECT_LOG"/}"; return ;;
    "$PROJECT_PHYS"/*) pg_normalize_rel "${p#"$PROJECT_PHYS"/}"; return ;;
  esac
  rest="${p#/}"
  while :; do
    case "$rest" in
      */*) ;;
      *) return 0 ;;
    esac
    part="${rest%%/*}"; rest="${rest#*/}"
    prefix="$prefix/$part"
    [ -d "$prefix" ] || return 0
    phys="$(cd -P "$prefix" 2>/dev/null && pwd -P)" || return 0
    case "$phys" in
      "$PROJECT_PHYS") pg_normalize_rel "$rest"; return ;;
      "$PROJECT_PHYS"/*) return 0 ;;
    esac
  done
}

# stack_validator_rels <validator>: the project-relative paths a validator
# resolves to, in lookup order, spelled lexically. An absolute path maps
# through project_rel_of; one outside the project has none. Callers check each
# against the base tree with pg_base_path.
stack_validator_rels() {
  local v="$1" dir dirs=()
  case "$v" in
    /*) project_rel_of "$v"; return ;;
  esac
  if [ -n "${CLAUDE_PROJECT_DIR:-}" ] && [ -z "${CODEX_PROJECT_DIR:-}" ]; then
    dirs=(
      .claude/skills/process-gate-local
      .agents/skills/process-gate-local
      .claude/skills/process-gate
      .agents/skills/process-gate
    )
  else
    dirs=(
      .agents/skills/process-gate-local
      .claude/skills/process-gate-local
      .agents/skills/process-gate
      .claude/skills/process-gate
    )
  fi
  for dir in "${dirs[@]}"; do
    pg_normalize_rel "$dir/$v"
  done
}

# materialise_base <path>: copy every regular-file blob at <path> in the range
# base (one file, or a tree recursively) into PG_TRUSTED_ROOT under the same
# project-relative path, keeping the exec bit of 100755 blobs. Symlinks and
# submodules are never copied. Non-zero when git cannot list or read the base.
# Status framing as in lib/common.sh (an empty record ends the data).
materialise_base() {
  local rec rc="" ended=0 meta path dir
  while IFS= read -r -d '' rec; do
    if [ "$ended" -eq 1 ]; then rc="$rec"; continue; fi
    if [ -z "$rec" ]; then ended=1; continue; fi
    meta="${rec%%$'\t'*}"; path="${rec#*$'\t'}"
    case "$meta" in
      "100644 blob "*|"100755 blob "*) ;;
      *) continue ;;
    esac
    case "$path" in
      */*) dir="$PG_TRUSTED_ROOT/${path%/*}" ;;
      *) dir="$PG_TRUSTED_ROOT" ;;
    esac
    mkdir -p "$dir" || return 1
    git -C "$PROJECT_DIR" cat-file blob "${meta##* }" > "$PG_TRUSTED_ROOT/$path" || return 1
    case "$meta" in
      "100755 "*) chmod 755 "$PG_TRUSTED_ROOT/$path" || return 1 ;;
    esac
  done < <(git -C "$PROJECT_DIR" --literal-pathspecs ls-tree -r -z "$PG_CONFIG_BASE" -- "$1" 2>/dev/null; printf '\0%s\0' "$?")
  [ "$rc" = 0 ]
}

# resolve_stack_validator <validator>: print the path to run. Project
# validators run only as their range-BASE copy under PG_TRUSTED_ROOT; a
# relative name not in the project falls back to the canonical skill. On
# refusal prints the reason (never a path) and returns non-zero: a validator
# outside the project, or one that is not a regular file at the base.
resolve_stack_validator() {
  local v="$1" rel rels rc candidate

  if [ -z "$v" ]; then
    return 1
  fi

  # The first match returns, so take the whole list first: a producer still
  # printing to this loop would die on, or complain about, a closed pipe.
  rels="$(stack_validator_rels "$v")"
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    rc=0
    pg_base_path "$PROJECT_DIR" "$PG_CONFIG_BASE" "$rel" || rc=$?
    case "$rc" in
      0)
        candidate="$PG_TRUSTED_ROOT/$rel"
        # -f (regular-file), NOT -x: the validator is run via `bash "$vpath"`
        # (idx-5 block), so the exec bit is irrelevant. The base copy keeps no
        # exec bit and must resolve, not be treated as missing (DL-P7-08).
        if [ -f "$candidate" ]; then
          printf "%s" "$candidate"
          return 0
        fi
        ;;
      1) ;;
      *)
        printf 'validator refused: %s at the range base is not a regular file, or is reached through a symlink' "$rel"
        return 1
        ;;
    esac
  done <<< "$rels"

  case "$v" in
    /*)
      if [ -z "$rels" ]; then
        printf 'validator refused: %s is outside the project (unsupported)' "$v"
        return 1
      fi
      ;;
    *)
      candidate="$SKILL_DIR/$v"
      # -f (regular-file), NOT -x — see the project arm above (DL-P7-08).
      if [ -f "$candidate" ]; then
        printf "%s" "$candidate"
        return 0
      fi
      ;;
  esac
  printf 'validator missing: %s' "$v"
  return 1
}

# validator_dep_rels: PROCESS_GATE_VALIDATOR_DEPS (project-relative helper
# files or directories validators execute or source), normalised. An absolute
# or escaping entry prints `!<entry>` so the caller refuses it.
validator_dep_rels() {
  local d rel
  for d in ${PROCESS_GATE_VALIDATOR_DEPS[@]+"${PROCESS_GATE_VALIDATOR_DEPS[@]}"}; do
    [ -n "$d" ] || continue
    case "$d" in
      /*) printf '!%s\n' "$d"; continue ;;
    esac
    rel="$(pg_normalize_rel "$d")"
    if [ -n "$rel" ]; then
      printf '%s\n' "$rel"
    else
      printf '!%s\n' "$d"
    fi
  done
}

# pg_is_gate_config_path <path>: the reserved gate-config namespace. The case
# arm is the security gate's is_security_config_path (run-diff.sh) verbatim:
# both gate-local twins, this gate's deprecated config, secrets-allowlist.txt,
# the scanners' root config, the B0-6 loader paths (.pi, .agents/agents,
# .agents/workflows and .agents/skills at any depth), .trellis/ and
# .trellis.json at any depth, and .envrc/.env* at any depth, matched by path
# only: their contents are never read. Its audit-dir arm is generalised here:
# baselines in every audit dir the security gate may read (PG_AUDIT_DIRS,
# folded with the paths), or at any depth when its config is not data.
# Callers pass the path already folded (gate_config_changes: NFKC + casefold;
# a path with any non-ASCII byte is gate config before it gets here), and the
# match is case-insensitive too: on a case-insensitive checkout `.PI/x` lands
# in `.pi/`.
pg_is_gate_config_path() {
  local rc=1 d
  shopt -s nocasematch
  if [ "$PG_AUDIT_ANY" = true ]; then
    case "$1" in *-baseline-*.json) rc=0 ;; esac
  fi
  for d in "${PG_AUDIT_DIRS_FOLDED[@]}"; do
    case "$1" in "$d"/*-baseline-*.json) rc=0 ;; esac
  done
  case "$1" in
    .claude/skills/security-gate-local|.claude/skills/security-gate-local/*|\
    .claude/skills/process-gate-local|.claude/skills/process-gate-local/*|\
    .agents/skills/process-gate-local|.agents/skills/process-gate-local/*|\
    .claude/skills/process-gate/local.config.sh|\
    secrets-allowlist.txt|*/secrets-allowlist.txt|\
    .agents/skills/security-gate-local|.agents/skills/security-gate-local/*|\
    .gitleaks.toml|.gitleaksignore|.semgrepignore|osv-scanner.toml|\
    .pi|.pi/*|*/.pi|*/.pi/*|\
    .agents/agents|.agents/agents/*|*/.agents/agents|*/.agents/agents/*|\
    .agents/workflows|.agents/workflows/*|*/.agents/workflows|*/.agents/workflows/*|\
    .agents/skills|.agents/skills/*|*/.agents/skills|*/.agents/skills/*|\
    .trellis|.trellis/*|*/.trellis|*/.trellis/*|\
    .envrc|*/.envrc|.env*|*/.env*|\
    .trellis.json|*/.trellis.json) rc=0 ;;
  esac
  shopt -u nocasematch
  return "$rc"
}

# gate_config_changes: one display line per gate-config path the range adds,
# changes or deletes — the namespace in pg_is_gate_config_path — plus the
# base config's stack
# validators and declared validator dependencies. Reads NUL-delimited names so
# any filename is matched exactly; the status record follows an empty record,
# so no filename can be taken for it. Non-zero when the list cannot be read.
#
# Release-owner ruling: a changed path with ANY non-ASCII byte, anywhere, is
# gate config (a case-insensitive filesystem folds `.agents/ſkills/x` into
# `.agents/skills/x`, and no look-alike heuristic is complete). ASCII paths are
# matched in their NFKC + casefold form, so case variants of the protected set
# count too. One python3 -I call folds the whole list; the same helper as the
# security gate's (run-diff.sh).
PG_FOLD_PY='
import os, sys, unicodedata


def fold(text):
    return unicodedata.normalize("NFKC", unicodedata.normalize("NFKC", text).casefold())


out = sys.stdout.buffer
for item in sys.stdin.buffer.read().split(b"\0"):
    if not item:
        continue
    # Any non-ASCII byte anywhere in the raw path makes it gate config.
    flag = b"1" if any(byte > 0x7F for byte in item) else b"0"
    out.write(flag + os.fsencode(fold(os.fsdecode(item))) + b"\0")
'
gate_config_changes() {
  local f v rel rc="" ended=0 hit i n k
  local paths=() folded=()
  PG_AUDIT_DIRS_FOLDED=()
  while IFS= read -r -d '' f; do
    if [ "$ended" -eq 1 ]; then rc="$f"; continue; fi
    if [ -z "$f" ]; then ended=1; continue; fi
    paths+=("$f")
  done < <(git -C "$PROJECT_DIR" diff --name-only --no-renames --ignore-submodules=none -z "$RANGE" 2>/dev/null; printf '\0%s\0' "$?")
  [ "$rc" = 0 ] || return 1
  n="${#paths[@]}"
  [ "$n" -gt 0 ] || return 0
  # The audit dirs go through the same fold, ahead of the paths.
  k="${#PG_AUDIT_DIRS[@]}"
  rc="" ended=0
  while IFS= read -r -d '' f; do
    if [ "$ended" -eq 1 ]; then rc="$f"; continue; fi
    if [ -z "$f" ]; then ended=1; continue; fi
    if [ "${#PG_AUDIT_DIRS_FOLDED[@]}" -lt "$k" ]; then
      PG_AUDIT_DIRS_FOLDED+=("${f:1}")
    else
      folded+=("$f")
    fi
  done < <(printf '%s\0' "${PG_AUDIT_DIRS[@]}" "${paths[@]}" | python3 -I -c "$PG_FOLD_PY" 2>/dev/null
    printf '\0%s\0' "$?")
  [ "$rc" = 0 ] && [ "${#PG_AUDIT_DIRS_FOLDED[@]}" -eq "$k" ] && [ "${#folded[@]}" -eq "$n" ] || return 1
  for ((i = 0; i < n; i++)); do
    f="${paths[i]}"
    hit=false
    if [ "${folded[i]:0:1}" = 1 ] || pg_is_gate_config_path "${folded[i]:1}"; then
      hit=true
    else
      while IFS= read -r rel; do
        case "$f" in
          "${rel#!}"|"${rel#!}"/*) hit=true; break ;;
        esac
      done < <(validator_dep_rels
        for v in ${PROCESS_GATE_STACK_VALIDATORS[@]+"${PROCESS_GATE_STACK_VALIDATORS[@]}"}; do
          [ -n "$v" ] && stack_validator_rels "$v"
        done)
    fi
    [ "$hit" = true ] || continue
    case "$f" in
      *[[:cntrl:]]*) printf '  changed: %q\n' "$f" ;;
      *) printf '  changed: %s\n' "$f" ;;
    esac
  done
}

# gate_config_approval <head-sha>: the merge-mode approval for a range that
# changes gate config — `gate-config-approved: <head-sha>` from the repo owner
# (or an org admin) on the one open PR at that head (pg_owner_approval in
# lib/common.sh). Sets APPROVAL_PR, APPROVAL_AUTHOR, APPROVAL_PERMISSION and
# APPROVAL_LINE, or APPROVAL_REASON on failure. There is no override.
gate_config_approval() {
  # shellcheck source=lib/pr.sh
  . "$SKILL_DIR/scripts/lib/pr.sh"
  pg_owner_approval "$1" '^[[:space:]]*gate-config-approved:[[:space:]]*([0-9a-f]+)[[:space:]]*$' \
    "gate config changed in range: merge requires gate-config-approved: $1 from the repo owner on the PR"
}

PROJECT_PHYS="$(cd -P "$PROJECT_DIR" 2>/dev/null && pwd -P)" ||
  pg_blocked_verdict "process-gate cannot resolve the physical project directory $PROJECT_DIR"
case "$PROJECT_DIR" in
  /*) PROJECT_LOG="$(pg_normalize_abs "$PROJECT_DIR")" ;;
  *) PROJECT_LOG="$PROJECT_PHYS" ;;
esac
# The checkout under test, absolute: validators' cwd and PROCESS_GATE_PROJECT_DIR.
PG_CHECKOUT="$PROJECT_LOG"

# The trusted code root: the range base's process-gate-local trees (both
# twins), project validators and declared validator dependencies, copied out of
# the base commit. Set here, never taken from the caller's environment.
PG_TRUSTED_ROOT=""
PG_ROW_SCRATCH=""
PG_ROW_PIDS=()
pg_cleanup_all() {
  local _pid
  for _pid in ${PG_ROW_PIDS[@]+"${PG_ROW_PIDS[@]}"}; do
    pkill -TERM -P "$_pid" 2>/dev/null || true
    kill "$_pid" 2>/dev/null || true
    wait "$_pid" 2>/dev/null || true
  done
  [ -z "${PG_ROW_SCRATCH:-}" ] || rm -rf "$PG_ROW_SCRATCH"
  [ -z "${PG_TRUSTED_ROOT:-}" ] || rm -rf "$PG_TRUSTED_ROOT"
}
trap 'pg_cleanup_all' EXIT

PG_TRUSTED_ROOT="$(mktemp -d 2>/dev/null || mktemp -d -t process-gate-base)" ||
  pg_blocked_verdict "process-gate cannot create a private directory for base validators"
PG_TRUSTED_ROOT="$(cd -P "$PG_TRUSTED_ROOT" && pwd -P)" ||
  pg_blocked_verdict "process-gate cannot resolve its private validator directory"
PG_ROW_SCRATCH="$(umask 077; mktemp -d 2>/dev/null || mktemp -d -t process-gate-rows)" ||
  pg_blocked_verdict "process-gate cannot create a private directory for concurrent gate rows"
PG_ROW_SCRATCH="$(cd -P "$PG_ROW_SCRATCH" && pwd -P)" ||
  pg_blocked_verdict "process-gate cannot resolve its private row directory"

pg_unshadow
for _tree in .agents/skills/process-gate-local .claude/skills/process-gate-local; do
  materialise_base "$_tree" ||
    pg_blocked_verdict "process-gate cannot copy $_tree from range base $PG_CONFIG_BASE"
done
while IFS= read -r _dep; do
  case "$_dep" in
    '!'*) pg_blocked_verdict "process-gate validator dependency ${_dep#!} is not a project-relative path" ;;
  esac
  _rc=0
  pg_base_path "$PROJECT_DIR" "$PG_CONFIG_BASE" "$_dep" || _rc=$?
  case "$_rc" in
    0|3) materialise_base "$_dep" ||
      pg_blocked_verdict "process-gate cannot copy validator dependency $_dep from range base $PG_CONFIG_BASE" ;;
    1) pg_blocked_verdict "process-gate validator dependency $_dep is missing at range base $PG_CONFIG_BASE" ;;
    *) pg_blocked_verdict "process-gate validator dependency $_dep at range base $PG_CONFIG_BASE is not a regular file or directory, or is reached through a symlink" ;;
  esac
done < <(validator_dep_rels)
for _v in ${PROCESS_GATE_STACK_VALIDATORS[@]+"${PROCESS_GATE_STACK_VALIDATORS[@]}"}; do
  [ -n "$_v" ] || continue
  while IFS= read -r _rel; do
    _rc=0
    pg_base_path "$PROJECT_DIR" "$PG_CONFIG_BASE" "$_rel" || _rc=$?
    [ "$_rc" -eq 0 ] || continue
    materialise_base "$_rel" ||
      pg_blocked_verdict "process-gate cannot copy validator $_rel from range base $PG_CONFIG_BASE"
  done < <(stack_validator_rels "$_v")
done
unset _tree _dep _rc _v _rel

pg_unshadow
CONFIG_CHANGES="$(gate_config_changes)" ||
  pg_blocked_verdict "process-gate cannot list (or, with python3, fold) the files changed in $RANGE"
if [ -n "$CONFIG_CHANGES" ]; then
  HEAD_SHA="$(pg_range_head "$PROJECT_DIR" "$RANGE")" ||
    pg_blocked_verdict "process-gate cannot resolve the head of $RANGE"
  printf '## gate config changed in range\n\n'
  printf 'gate config changed in range: gated with BASE config; merge requires gate-config-approved: %s\n' "$HEAD_SHA"
  printf '%s\n' "$CONFIG_CHANGES"
  printf '\n'
  if [ "$PG_TARGET_MAIN" = true ]; then
    pg_blocked_verdict "gate config changed in range: a push that targets main/master cannot change gate config, approved or not; merge it through its PR"
  fi
  if [ "$PG_MODE" = merge ] || [ "$PG_MODE" = review ]; then
    APPROVAL_PR="" APPROVAL_AUTHOR="" APPROVAL_PERMISSION="" APPROVAL_LINE="" APPROVAL_REASON=""
    pg_unshadow
    gate_config_approval "$HEAD_SHA" || pg_blocked_verdict "$APPROVAL_REASON"
    printf 'gate config approved on PR #%s by %s (%s permission): "%s"\n\n' "$APPROVAL_PR" "$APPROVAL_AUTHOR" "$APPROVAL_PERMISSION" "$APPROVAL_LINE"
  fi
fi

pg_write_row_scratch() {
  local idx="$1" status="$2" out="$3"
  printf '%s\n' "$status" > "$PG_ROW_SCRATCH/$idx.status"
  # Trailing sentinel dot preserves intentional trailing newlines across $(< ...).
  printf '%s.' "$out" > "$PG_ROW_SCRATCH/$idx.out"
}

pg_collect_row_scratch() {
  local idx="$1" status="" raw=""
  if [ ! -s "$PG_ROW_SCRATCH/$idx.status" ] || [ ! -s "$PG_ROW_SCRATCH/$idx.out" ]; then
    set_result "$idx" "fail" "process-gate row ${LABELS[$idx]} exited unexpectedly without recording status"
    return 0
  fi
  IFS= read -r status < "$PG_ROW_SCRATCH/$idx.status"
  raw="$(< "$PG_ROW_SCRATCH/$idx.out")"
  set_result "$idx" "$status" "${raw%.}"
}

pg_spawn_gate() {
  local idx="$1"
  (
    run_gate "$@"
    pg_write_row_scratch "$idx" "${RESULTS[$idx]}" "${FINDINGS[$idx]}"
  ) &
  PG_ROW_PIDS+=("$!")
}

pg_run_stack_row() {
  pg_unshadow
  local profile="${PROCESS_GATE_STACK_PROFILE:-}"
  if [ -z "$profile" ] || [ "$profile" = "n-a" ]; then
    set_result 5 "n/a" "profile=${profile:-<unset>} (no validators run)"
  elif [ -z "${PROCESS_GATE_STACK_VALIDATORS+set}" ]; then
    set_result 5 "n/a" "profile=$profile; PROCESS_GATE_STACK_VALIDATORS unset (no validators run)"
  else
    local validators=("${PROCESS_GATE_STACK_VALIDATORS[@]:-}")
    local nonblank=0 v vpath vout vrc worst combined
    for v in "${validators[@]}"; do
      [ -n "$v" ] && nonblank=$((nonblank + 1))
    done
    if [ "$nonblank" -eq 0 ]; then
      set_result 5 "n/a" "profile=$profile; PROCESS_GATE_STACK_VALIDATORS empty (no validators run)"
    elif [ ! -s "$SKILL_DIR/scripts/lib/validator-env.sh" ]; then
      set_result 5 "fail" "validator source guard missing: scripts/lib/validator-env.sh — re-run the skill rollout"
    else
      worst="pass"; combined=""
      for v in "${validators[@]}"; do
        [ -z "$v" ] && continue
        if ! vpath="$(resolve_stack_validator "$v")"; then
          combined="${combined}${vpath:-validator missing: $v}"$'\n'
          worst="fail"; continue
        fi
        # The trusted roots and the source guard are set here, never inherited.
        # The validator's bytes come from the base copy; it runs against the
        # checkout under test: PROCESS_GATE_PROJECT_DIR names it and is the cwd.
        # No `-p` here: it would skip the BASH_ENV guard. The purge above
        # already left no function to import.
        vout="$(cd "$PG_CHECKOUT" &&
        PROCESS_GATE_PROJECT_DIR="$PG_CHECKOUT" PG_TRUSTED_ROOT="$PG_TRUSTED_ROOT" \
        PG_SKILL_ROOT="$SKILL_DIR" PG_GATE_RANGE="$RANGE" \
        BASH_ENV="$SKILL_DIR/scripts/lib/validator-env.sh" bash "$vpath" --range="$RANGE" 2>&1)"; vrc=$?
        combined="${combined}${vout}"$'\n'
        case "$vrc" in
          0)
            if [ "$worst" = "pass" ] && pg_has_line_prefix "$vout" "notice "; then
              worst="notice"
            fi
            ;;
          2)
            case "$worst" in pass|notice) worst="warn" ;; esac
            ;;
          *) worst="fail" ;;
        esac
      done
      set_result 5 "$worst" "$combined"
    fi
  fi
}

pg_run_slop_row() {
  # Anti-slop (idx 8) — posture-driven from the project's
  # `gate_profiles.anti_slop.posture`. Set inline rather than via run_gate because
  # the row needs an `n/a` state and no exit code carries one: check-slop.sh's rc
  # says only whether it blocks (1 = posture `enforced` with findings), while its
  # first printed token carries the level. So an `advisory` project's findings
  # surface as ⚠️ warn — NEEDS CHANGES, never BLOCKED — and an undeclared or `off`
  # project renders ➖ n/a. Deliberately absent from the PR-shape downgrade set:
  # the only posture that can fail is one the project opted into.
  #
  # Existence is checked FIRST, and a missing script is a FAIL. The row reads the
  # level off check-slop.sh's exit code first and its first printed token second:
  # a nonzero rc fails the row even with no contract token, and past the contract
  # tokens (pass/warn/fail/info) the `*)` arm fails rather than rendering n/a —
  # historically this arm rendered n/a, the only gate in this aggregator that
  # failed open. Every run_gate gate lands a missing script in its
  # `*) status="fail"` arm; this one says so explicitly.
  if [ ! -f "$SKILL_DIR/scripts/check-slop.sh" ]; then
    set_result 8 "fail" "fail Anti-slop: validator not found at scripts/check-slop.sh — this process-gate leaf predates gate row 9; re-run the skill rollout"
  else
    local slop_out slop_rc slop_token slop_first
    local -a slop_policy_args=()
    [ -z "${PG_POLICY_REV:-}" ] || slop_policy_args=("--policy-rev=$PG_POLICY_REV")
    slop_out="$(env -u BASH_ENV -u ENV bash -p "$SKILL_DIR/scripts/check-slop.sh" --range="$RANGE" ${slop_policy_args[@]+"${slop_policy_args[@]}"} 2>&1)"; slop_rc=$?
    slop_first="${slop_out%%$'\n'*}"
    slop_first="${slop_first#"${slop_first%%[![:space:]]*}"}"
    slop_token="${slop_first%%[[:space:]]*}"
    if [ "$slop_rc" -ne 0 ]; then
      set_result 8 "fail" "$slop_out"
    else
      case "$slop_token" in
        pass)   set_result 8 "pass"   "$slop_out" ;;
        notice) set_result 8 "notice" "$slop_out" ;;
        warn)   set_result 8 "warn"   "$slop_out" ;;
        fail)   set_result 8 "fail"   "$slop_out" ;;
        info)   set_result 8 "n/a"    "$slop_out" ;;
        *)      set_result 8 "fail"   "$slop_out" ;;
      esac
    fi
  fi
}

# Launch all independent read-only static rows concurrently, wait for completion,
# and collect their outputs into RESULTS/FINDINGS in exact deterministic order.
_pg_pr_args=()
[ -z "$_pg_branch" ] || _pg_pr_args+=("--branch=$_pg_branch")
[ "$PG_FIRST_PUSH" != true ] || _pg_pr_args+=(--first-push)
[ "$PG_MODE" != push ] || [ -z "$_pg_prepush_tips" ] || _pg_pr_args+=("--published-tips=$_pg_prepush_tips")

trap 'pg_cleanup_all; exit 130' INT
trap 'pg_cleanup_all; exit 143' TERM
if [ "$PG_MODE" = checks ]; then
  set_result 0 "n/a" "PR hygiene: skipped in mode=checks (evaluated in mode=review)"
  pg_spawn_gate 1 "$SKILL_DIR/scripts/check-secrets.sh"
  pg_spawn_gate 2 "$SKILL_DIR/scripts/check-bypass.sh"
  pg_spawn_gate 4 "$SKILL_DIR/scripts/check-docs.sh"
  (
    pg_run_stack_row
    pg_write_row_scratch 5 "${RESULTS[5]}" "${FINDINGS[5]}"
  ) &
  PG_ROW_PIDS+=("$!")
  _pg_sec_args=()
  [ "$PG_TARGET_MAIN" != true ] || _pg_sec_args+=(--target=main)
  [ "$PG_TAG_PUSH" != true ] || _pg_sec_args+=(--tag-push)
  pg_spawn_gate 6 "$SKILL_DIR/scripts/check-security-diff.sh" ${_pg_sec_args[@]+"${_pg_sec_args[@]}"}
  (
    pg_run_slop_row
    pg_write_row_scratch 8 "${RESULTS[8]}" "${FINDINGS[8]}"
  ) &
  PG_ROW_PIDS+=("$!")
  _pg_static_collect=(1 2 4 5 6 8)
elif [ "$PG_MODE" = review ]; then
  pg_spawn_gate 0 "$SKILL_DIR/scripts/check-pr.sh" ${_pg_pr_args[@]+"${_pg_pr_args[@]}"}
  for _pg_skip_idx in 1 2 4 5 6 8; do
    set_result "$_pg_skip_idx" "n/a" "${LABELS[$_pg_skip_idx]}: skipped in mode=review (evaluated in mode=checks)"
  done
  unset _pg_skip_idx
  _pg_static_collect=(0)
elif [ "$PG_FAST_PUSH" = true ]; then
  # Fast push profile (W15, split on): PR hygiene, secrets, conflict/bypass
  # markers. Heavy security diff, docs, stack validators and anti-slop
  # run in the laptop merge check (--mode=checks) instead.
  pg_spawn_gate 0 "$SKILL_DIR/scripts/check-pr.sh" ${_pg_pr_args[@]+"${_pg_pr_args[@]}"}
  pg_spawn_gate 1 "$SKILL_DIR/scripts/check-secrets.sh"
  pg_spawn_gate 2 "$SKILL_DIR/scripts/check-bypass.sh"
  for _pg_skip_idx in 4 5 6 8; do
    set_result "$_pg_skip_idx" "n/a" "${LABELS[$_pg_skip_idx]}: skipped in fast push profile (evaluated in merge check)"
  done
  unset _pg_skip_idx
  _pg_static_collect=(0 1 2)
else
  pg_spawn_gate 0 "$SKILL_DIR/scripts/check-pr.sh" ${_pg_pr_args[@]+"${_pg_pr_args[@]}"}
  pg_spawn_gate 1 "$SKILL_DIR/scripts/check-secrets.sh"
  pg_spawn_gate 2 "$SKILL_DIR/scripts/check-bypass.sh"
  pg_spawn_gate 4 "$SKILL_DIR/scripts/check-docs.sh"

  (
    pg_run_stack_row
    pg_write_row_scratch 5 "${RESULTS[5]}" "${FINDINGS[5]}"
  ) &
  PG_ROW_PIDS+=("$!")

  # Security (diff) (idx 6) — always-hard. Adapter wraps security-gate run-diff.sh.
  # A push that targets main/master is passed on: run-diff refuses a change to
  # its own gate config there, approved or not.
  _pg_sec_args=()
  [ "$PG_TARGET_MAIN" != true ] || _pg_sec_args+=(--target=main)
  [ "$PG_TAG_PUSH" != true ] || _pg_sec_args+=(--tag-push)
  pg_spawn_gate 6 "$SKILL_DIR/scripts/check-security-diff.sh" ${_pg_sec_args[@]+"${_pg_sec_args[@]}"}

  (
    pg_run_slop_row
    pg_write_row_scratch 8 "${RESULTS[8]}" "${FINDINGS[8]}"
  ) &
  PG_ROW_PIDS+=("$!")
  _pg_static_collect=(0 1 2 4 5 6 8)
fi

for _pg_pid in ${PG_ROW_PIDS[@]+"${PG_ROW_PIDS[@]}"}; do
  wait "$_pg_pid"
done
PG_ROW_PIDS=()
trap - INT TERM

for _pg_static_idx in "${_pg_static_collect[@]}"; do
  pg_collect_row_scratch "$_pg_static_idx"
done
unset _pg_pid _pg_static_idx _pg_static_collect

# Review tier (spec 087 W4, W8), merge and review modes: check-review.sh computes the
# tier from the changed paths and requires the head's verdicts and, on high,
# the owner's approval. A missing script fails the row, like every other row.
# A push that targets the default branch (--target=main) has no PR to review;
# pre-push already refuses it unless the owner allowed that push.
PG_REVIEW_RESULT=""
PG_REVIEW_FINDINGS=""
# The Review row may be left out only when no PR exists. A merge-mode run
# that would leave it out (--skip-review for local acceptance, or a push that
# targets the default branch) first asks gh for open PRs at the gated head; gh
# resolves the repo itself (GH_REPO, then any GitHub remote, whatever its
# name). One or more open PRs mean the row runs whatever was passed. Only a
# lookup that succeeds and finds none renders n/a; anything else (no lib/pr.sh,
# no gh, no GitHub remote gh can use, an unresolvable head, a truncated
# search) fails the row closed.
_pg_review_skip=""
_pg_skip_note=""
if [ "$PG_FIRST_PUSH" = true ]; then
  _pg_review_skip=first-push
elif [ "$PG_MODE" = merge ] && { [ "$PG_SKIP_REVIEW" = true ] || [ "$PG_TARGET_MAIN" = true ]; }; then
  _pg_skip_why="--skip-review"
  [ "$PG_TARGET_MAIN" != true ] || _pg_skip_why="push to the default branch"
  _pg_skip_head=""
  if [ ! -f "$SKILL_DIR/scripts/lib/pr.sh" ] || ! . "$SKILL_DIR/scripts/lib/pr.sh" ||
     ! declare -F pg_open_pr_at_head >/dev/null; then
    _pg_review_skip=lookup-failed
    _pg_skip_note="$_pg_skip_why: lib/pr.sh is missing or did not load; cannot tell whether a PR exists"
  elif ! _pg_skip_head="$(pg_range_head "$PROJECT_DIR" "$RANGE" 2>/dev/null)" || [ -z "$_pg_skip_head" ]; then
    _pg_review_skip=lookup-failed
    _pg_skip_note="$_pg_skip_why: cannot resolve the head of $RANGE to look for an open PR"
  elif pg_open_pr_at_head "$_pg_skip_head"; then
    _pg_skip_note="$_pg_skip_why ignored: PR #$PG_PR_NUMBER is open at head $_pg_skip_head; the Review row runs"
  else
    case "$PG_PR_REASON" in
      "no open PR has head "*)
        _pg_review_skip=no-pr ;;
      [0-9]*" open PRs have head "*)
        _pg_skip_note="$_pg_skip_why ignored: $PG_PR_REASON; the Review row runs" ;;
      *)
        _pg_review_skip=lookup-failed
        _pg_skip_note="$_pg_skip_why: $PG_PR_REASON; cannot tell whether a PR exists" ;;
    esac
  fi
  [ -z "$_pg_skip_note" ] || printf '%s\n\n' "$_pg_skip_note"
fi
if [ "$PG_MODE" = merge ] && [ "$_pg_review_skip" = lookup-failed ]; then
  PG_REVIEW_RESULT="fail"
  PG_REVIEW_FINDINGS="fail Review: $_pg_skip_note"
elif [ "$_pg_review_skip" = first-push ]; then
  PG_REVIEW_RESULT="n/a"
  PG_REVIEW_FINDINGS="Review: not run (first push to an empty repository)"
elif [ "$PG_MODE" = merge ] && [ "$_pg_review_skip" = no-pr ]; then
  PG_REVIEW_RESULT="n/a"
  PG_REVIEW_FINDINGS="Review: not run ($_pg_skip_why: gh found no open PR at head $_pg_skip_head)"
elif { [ "$PG_MODE" = merge ] || [ "$PG_MODE" = review ]; } && [ ! -f "$SKILL_DIR/scripts/check-review.sh" ]; then
  PG_REVIEW_RESULT="fail"
  PG_REVIEW_FINDINGS="fail Review: validator not found at scripts/check-review.sh — re-run the skill rollout"
elif [ "$PG_MODE" = merge ] || [ "$PG_MODE" = review ]; then
  _pg_rev_out="$(env -u BASH_ENV -u ENV bash -p "$SKILL_DIR/scripts/check-review.sh" --range="$RANGE" 2>&1)"
  _pg_rev_rc=$?
  case "$_pg_rev_rc" in
    0) PG_REVIEW_RESULT="pass" ;;
    2) PG_REVIEW_RESULT="warn" ;;
    *) PG_REVIEW_RESULT="fail" ;;
  esac
  PG_REVIEW_FINDINGS="${_pg_skip_note:+$_pg_skip_note
}$_pg_rev_out"
  unset _pg_rev_out _pg_rev_rc
fi

# All cheap rows run before Tests. At push only, an always-hard failure has
# already refused the push: do not start the battery or imply it passed.
# Merge and checks still run every active row; review skips Tests.
tests_blocked=false
if [ "$PG_MODE" = review ]; then
  set_result 3 "n/a" "Tests: not run (mode=review: evaluated in mode=checks)"
  tests_scope="not run"
else
  if [ "$PG_MODE" = push ]; then
    for i in 1 2 5 6 8; do
      if [ "${RESULTS[$i]}" = fail ]; then
        tests_blocked=true
        break
      fi
    done
  fi
  if [ "$tests_blocked" = true ]; then
    set_result 3 "n/a" "Tests: not run (mode=push: always-hard cheap row failed; battery skipped)"
  else
    _pg_tests_args=("--mode=$PG_MODE")
    [ "$PG_TARGET_MAIN" != true ] || _pg_tests_args+=(--target=main)
    [ "$PG_FORCE_FULL_TESTS" != true ] || _pg_tests_args+=(--force-full-tests)
    [ -n "$_pg_range$_pg_base" ] || _pg_tests_args+=(--docs-policy-default-range)
    if [ "$PG_FAST_PUSH" = true ]; then
      _pg_fast_cap="${PROCESS_GATE_PUSH_CAP_SECONDS:-120}"
      case "$_pg_fast_cap" in
        [1-9]|[1-9][0-9]|1[01][0-9]|120) ;;
        *) _pg_fast_cap=120 ;;
      esac
      _pg_fast_now="$(python3 -I -c 'import time; print(f"{time.time():.3f}")' 2>/dev/null || date +%s)"
      _pg_fast_rem="$(python3 -I -c 'import math, sys; r = max(1, int(math.floor(float(sys.argv[1]) - (float(sys.argv[2]) - float(sys.argv[3]))))); print(r)' "$_pg_fast_cap" "$_pg_fast_now" "$PG_FAST_PUSH_START" 2>/dev/null || printf '%s' "$_pg_fast_cap")"
      _pg_tests_args+=("--fast-push" "--fast-cap=$_pg_fast_rem" "--split-base=$PG_SPLIT_BASE_COMMIT")
    fi
    run_gate 3 "$SKILL_DIR/scripts/check-tests.sh" "${_pg_tests_args[@]}" ${_pg_tag_args[@]+"${_pg_tag_args[@]}"}
  fi
fi

# Only exact checker findings count; captured command output is indented
# further. Take the final canonical scope and strictly bind a docs policy
# record to the resolved endpoints and claimed outcome, even on a failed row.
pg_tests_scope_records() {
  local line kind n expected='' docs_count=0 child_count=0 bad=0 report=''
  local oid='([0-9a-f]{40}|[0-9a-f]{64})'
  local context_re="^  (tests: docs-policy v1 base=$oid head=$oid policy=$oid paths=([1-9][0-9]*) battery=(not-required|targeted))$"
  local scope_re='^  Tests: (full|partial|not run|unknown|affected \(fast-push\)|deferred \(push-cap\)|deferred: gate-config-only push \(merge runs the suite\)|reused: configured command|narrowed: [1-9][0-9]* selected|no-tests: docs-only|narrowed \((docs-only|release-metadata): [1-9][0-9]* files\))$'
  docs_policy_record=''
  tests_scope=unknown
  while IFS= read -r line; do
    case "$line" in
      '  tests: docs-policy'*)
        docs_count=$((docs_count + 1))
        if [[ "$line" =~ $context_re ]] &&
           [ "${BASH_REMATCH[2]}" = "$_pg_tests_base" ] && [ "${BASH_REMATCH[3]}" = "$_pg_tests_head" ] &&
           [ "${#BASH_REMATCH[4]}" -eq "${#_pg_tests_base}" ]; then
          docs_policy_record="${BASH_REMATCH[1]}"
          n="${BASH_REMATCH[5]}"; kind="${BASH_REMATCH[6]}"
        else
          bad=1
        fi
        continue ;;
      '  tests: no-tests scope reported by configured command')
        child_count=$((child_count + 1)); continue ;;
    esac
    if [[ "$line" =~ $scope_re ]]; then tests_scope="${BASH_REMATCH[1]}"; fi
    report="$report$line"$'\n'
  done <<<"${FINDINGS[3]}"
  case "$tests_scope" in
    'affected (fast-push)'|'deferred (push-cap)')
      [ "$PG_FAST_PUSH" = true ] || bad=1 ;;
    'deferred: gate-config-only push (merge runs the suite)')
      { [ "$PG_MODE" = push ] && [ "$PG_TARGET_MAIN" = false ] && [ "${#_pg_tag_args[@]}" -eq 0 ]; } || bad=1 ;;
    'no-tests: docs-only')
      # The existing child receipt has its own provenance, never a docs policy.
      if [ "$child_count" -eq 1 ] && [ "$docs_count" -eq 0 ] && [ "$PG_MODE" = push ]; then
        :
      else
        expected=not-required
      fi ;;
    'narrowed (docs-only: '*)
      expected=either; [ "$tests_scope" = "narrowed (docs-only: ${n:-} files)" ] || bad=1 ;;
    'narrowed (release-metadata: '*)
      expected=targeted; [ "$tests_scope" = "narrowed (release-metadata: ${n:-} files)" ] || bad=1 ;;
  esac
  if [ -n "$expected" ]; then
    if [ "$docs_count" -ne 1 ] || [ "$child_count" -ne 0 ] ||
       { [ "$expected" != either ] && [ "$expected" != "${kind:-}" ]; }; then bad=1; fi
  elif [ "$docs_count" -ne 0 ] || { [ "$child_count" -ne 0 ] && [ "$tests_scope" != 'no-tests: docs-only' ]; }; then
    bad=1
  fi
  if [ "$PG_FORCE_FULL_TESTS" = true ] && [ "$tests_scope" != full ]; then
    bad=1
  fi
  if [ "$bad" -eq 1 ]; then
    docs_policy_record=''
    tests_scope=unknown
    report+="  invalid or missing checker-owned docs-policy record for the Tests scope"$'\n'
    RESULTS[3]=fail
  fi
  FINDINGS[3]="${report%$'\n'}"
}
docs_policy_record=""
tests_scope="unknown"
if [ "$PG_MODE" = review ]; then
  tests_scope="not run"
else
  pg_tests_scope_records
fi

# --- Render verdict --------------------------------------------------------
glyph() {
  case "$1" in
    pass)   printf "✅ pass" ;;
    notice) printf "ℹ️  notice" ;;
    warn)   printf "⚠️  warn" ;;
    fail)   printf "❌ fail" ;;
    n/a)    printf "➖ n/a"  ;;
    *)      printf "%s" "$1" ;;
  esac
}

overall="MERGEABLE"
# idx 7 is always empty (retired with Analyze); "" and "notice" match neither fail nor warn.
for r in "${RESULTS[@]}" ${PG_REVIEW_RESULT:+"$PG_REVIEW_RESULT"}; do
  case "$r" in
    fail) overall="BLOCKED"; break ;;
    warn) [ "$overall" = "MERGEABLE" ] && overall="NEEDS CHANGES" ;;
  esac
done
if [ "$PG_MODE" = checks ]; then
  case "$overall" in
    MERGEABLE)       overall="CHECKS" ;;
    "NEEDS CHANGES") overall="CHECKS (NEEDS CHANGES)" ;;
    BLOCKED)         overall="CHECKS (BLOCKED)" ;;
  esac
elif [ "$PG_MODE" = review ]; then
  case "$overall" in
    MERGEABLE)       overall="REVIEW" ;;
    "NEEDS CHANGES") overall="REVIEW (NEEDS CHANGES)" ;;
    BLOCKED)         overall="REVIEW (BLOCKED)" ;;
  esac
fi

printf "## process-gate verdict (mode=%s)\n\n" "$PG_MODE"
printf "%s\n\n" "$DIFF_BASE_RECEIPT"
[ "$tests_blocked" != true ] || tests_scope='not run'
for i in 0 1 2 3 4 5 6 8; do
  printf "%-18s %s" "${LABELS[$i]}:" "$(glyph "${RESULTS[$i]}")"
  [ "$i" != 3 ] || printf ' — %s' "$tests_scope"
  if [ "$i" -eq 8 ] && [ "${RESULTS[$i]}" = n/a ] &&
     [[ "${FINDINGS[$i]}" == *'jq unavailable; advisory check did not run'* ]]; then
    printf ' — jq unavailable; advisory check did not run'
  fi
  printf '\n'
done
if [ -n "$PG_REVIEW_RESULT" ]; then
  printf "%-18s %s" "Review:" "$(glyph "$PG_REVIEW_RESULT")"
  [ "$PG_FIRST_PUSH" != true ] || printf ' — waived (first push to an empty repository)'
  printf '\n'
fi
# Security (W6) is its own merge-blocking verdict beside Overall, so a producer
# can post it as a separate status: tests green never stand in for it. The
# merge check posts trellis/security from this line (MERGEABLE only).
case "${RESULTS[6]}" in
  pass) security_verdict="MERGEABLE" ;;
  warn) security_verdict="NEEDS CHANGES" ;;
  n/a) security_verdict="not run" ;;
  *) security_verdict="BLOCKED" ;;
esac
printf "\nOverall: %s\n\nTests: %s\n\nSecurity: %s\n\n" "$overall" "$tests_scope" "$security_verdict"
if [ "$PG_FAST_PUSH" = true ]; then
  _pg_fast_end="$(python3 -I -c 'import time; print(f"{time.time():.3f}")' 2>/dev/null || date +%s)"
  _pg_fast_elapsed="$(python3 -I -c 'import sys; print(f"{max(0.0, float(sys.argv[1]) - float(sys.argv[2])):.3f}")' "$_pg_fast_end" "$PG_FAST_PUSH_START" 2>/dev/null || printf '0.000')"
  printf 'push-check-timing: elapsed_s=%s cap_s=%s split=1 scope=%s\n\n' "$_pg_fast_elapsed" "${_pg_fast_cap:-120}" "$tests_scope"
fi
[ -z "$docs_policy_record" ] || printf '%s\n\n' "$docs_policy_record"
# Pass rows normally hide checker output. Preserve the bypass check's coverage
# limitation there; non-pass rows already show it in the Findings section.
if [ "${RESULTS[2]}" = pass ]; then
  bypass_coverage="$(printf '%s\n' "${FINDINGS[2]}" | grep -E '^  (Bypass|Husky) coverage:' || true)"
  [ -z "$bypass_coverage" ] || printf '%s\n\n' "$bypass_coverage"
fi
# A passing security row would otherwise hide the diff's parse and base-compare
# notes, what the scan cost, and a rescan that cleared a timeout.
if [ "${RESULTS[6]}" = pass ]; then
  semgrep_notice="$(printf '%s\n' "${FINDINGS[6]}" | grep -E '^semgrep: (PartialParsing skipped \(minified/generated bundle\): [1-9][0-9]* target\(s\)|PartialParsing warning \(untouched by PR\): [1-9][0-9]* target\(s\)|[1-9][0-9]* finding\(s\) also present at base, not counted|parse error also present at base \(pre-existing parser gap\): [1-9][0-9]* target\(s\)|base comparison unavailable; pre-existing findings not filtered|rescanned [1-9][0-9]* timed-out file\(s\) alone; [0-9]+ completed)$|^security-gate: OSV medium advisory with no fix already on base \(informational\): [1-9][0-9]* finding\(s\)$|^Scan cost: +semgrep [0-9-]+s \(jobs [0-9]+\), .+$' || true)"
  [ -z "$semgrep_notice" ] || printf '%s\n\n' "$semgrep_notice"
fi
# Cache identity and the tag rerun supplement the canonical scope; neither is
# parsed as a second Tests scope or allowed to override its result.
tests_receipt="$(printf '%s\n' "${FINDINGS[3]}" | awk '
  /^  tests: reused verdict [0-9a-f]+ \(tree [0-9a-f]+, ran [^)]*\)$/ {
    if (!found) { sub(/^  /, ""); print; found = 1 }
  }
')"
[ -z "$tests_receipt" ] || printf '%s\n\n' "$tests_receipt"
tag_receipt="$(printf '%s\n' "${FINDINGS[3]}" | sed -n 's/^  \(tests: tag-reading suites executed\)$/\1/p')"
[ -z "$tag_receipt" ] || printf '%s\n\n' "$tag_receipt"
if [ "$tests_blocked" = true ]; then
  printf "%s\n\n" "${FINDINGS[3]}"
fi

has_findings=false
for i in 0 1 2 3 4 5 6 8; do
  case "${RESULTS[$i]}" in
    pass|n/a|"") ;;
    *) has_findings=true; break ;;
  esac
done
if [ -n "$PG_REVIEW_RESULT" ] && [ "$PG_REVIEW_RESULT" != "pass" ] && [ "$PG_REVIEW_RESULT" != "n/a" ]; then
  has_findings=true
fi
if [ "$has_findings" = true ]; then
  printf "## Findings\n\n"
  for i in 0 1 2 3 4 5 6 8; do
    case "${RESULTS[$i]}" in
      pass|n/a|"") ;;
      *) printf "### %s\n%s\n\n" "${LABELS[$i]}" "${FINDINGS[$i]}" ;;
    esac
  done
  if [ -n "$PG_REVIEW_RESULT" ] && [ "$PG_REVIEW_RESULT" != "pass" ] && [ "$PG_REVIEW_RESULT" != "n/a" ]; then
    printf "### Review\n%s\n\n" "$PG_REVIEW_FINDINGS"
  fi
fi

case "$overall" in
  MERGEABLE|CHECKS|REVIEW) exit 0 ;;
  "NEEDS CHANGES"|"CHECKS (NEEDS CHANGES)"|"REVIEW (NEEDS CHANGES)") exit 2 ;;
  BLOCKED|"CHECKS (BLOCKED)"|"REVIEW (BLOCKED)") exit 1 ;;
esac
