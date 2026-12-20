#!/usr/bin/env bash
# Campaign 1 [M] harness: synthetic fleet release adoption.
#
# Builds a fully fenced machine (scratch HOME, TRELLIS_HOME, GIT_CONFIG_GLOBAL)
# with two sealed releases cut from this checkout's own payload (1.8.1 and
# 1.9.0), N synthetic repos with M-1 linked worktrees each, every worktree
# attached to 1.8.1 for claude, codex and antigravity. It then times
# `release.sh adopt 1.9.0 --all` from the installed 1.9.0 payload, drains any
# detached attach postjobs, verifies every worktree's end state and prints one
# compact JSON summary on stdout. The real ~/.trellis, registry and operator
# projects are never read or written; the scratch tree is removed on EXIT.
#
# Usage: bench_fleet_adopt.sh [--checkouts N] [--worktrees-per-checkout M]
#                             [--postjob on|off] [--count-forks]
#
# Measurement notes:
# - release.sh re-execs itself under `env -i` with a fixed PATH, which drops
#   TRELLIS_ATTACH_POSTJOB and any PATH prefix. The harness enters with the
#   same clean environment the re-exec would build (TRELLIS_RELEASE_CLEAN_ENV=1
#   plus the verified-payload carrier) and adds only the two bench knobs, so
#   postjob=off and the counting PATH actually reach adopt.
# - --count-forks counts PATH-resolved invocations only. Callers that rebuild
#   PATH under `env -i` (release_git, launcher stat/python probes) or exec an
#   absolute binary bypass the wrappers, so counts are lower bounds. The
#   wrappers also add one /bin/sh exec per call: compare timings only between
#   runs that agree on --count-forks.
#
# This file doubles as a library for bench_attach_single.sh: sourcing it
# defines the bench_* helpers without running main.

set -euo pipefail

BENCH_REPO_ROOT="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd -P)"
BENCH_OLD_VERSION=1.8.1
BENCH_NEW_VERSION=1.9.0
BENCH_FORK_TOOLS=(jq shasum git python3 perl)
BENCH_HARNESSES=(claude codex antigravity)
BENCH_SYSTEM_PATH=/usr/bin:/bin:/usr/sbin:/sbin
BENCH_SCRATCH=""
BENCH_POSTJOB=on
BENCH_COUNT_FORKS=false

bench_die() {
  printf 'bench: %s\n' "$*" >&2
  exit 1
}

bench_now() {
  perl -MTime::HiRes=time -e 'printf "%.6f\n", time'
}

bench_elapsed() {
  awk -v a="$1" -v b="$2" 'BEGIN { printf "%.3f\n", b - a }'
}

# Postjobs are detached grandchildren; use the repo's ps-based fixture waiter
# (never full-argv process-name grep) so only this scratch machine's postjobs are observed.
bench_wait_postjobs() {
  local limit="${1:-900}"
  python3 -B -I "$BENCH_REPO_ROOT/scripts/tests/helpers/wait-fixture-postjobs.py" "$BENCH_SCRATCH" "$limit"
}

# Pending or running verdicts: a postjob that lost the checkout lock retries
# with backoff, so a verdict can still be outstanding between process scans.
bench_postjobs_pending() {
  local file
  for file in "$TRELLIS_HOME"/state/attachment-status/*/*.json; do
    [ -f "$file" ] || continue
    case "$(jq -r '.state' "$file" 2>/dev/null)" in
      pending|running) return 0 ;;
    esac
  done
  return 1
}

bench_drain_postjobs() {
  local limit="${1:-900}" start=$SECONDS remaining
  while :; do
    remaining=$((limit - (SECONDS - start)))
    [ "$remaining" -gt 0 ] || bench_die "attach postjobs still running after ${limit}s"
    bench_wait_postjobs "$remaining" || bench_die "attach postjobs wait failed after ${limit}s"
    bench_postjobs_pending || return 0
    sleep 0.05
  done
}

bench_loadavg() {
  sysctl -n vm.loadavg 2>/dev/null | awk '{ print $2 }' || echo null
}

bench_cleanup() {
  local rc=$?
  if [ "${BENCH_KEEP_SCRATCH:-}" = 1 ]; then
    printf 'bench: scratch kept at %s\n' "$BENCH_SCRATCH" >&2
  elif [ -n "$BENCH_SCRATCH" ] && [ -d "$BENCH_SCRATCH" ]; then
    # A postjob still writing into the scratch tree would race the removal.
    if bench_wait_postjobs 120; then
      find "$BENCH_SCRATCH" -type d -exec chmod u+w {} + 2>/dev/null || true
      rm -rf "$BENCH_SCRATCH"
    else
      printf 'bench: postjobs still active; scratch preserved at %s\n' "$BENCH_SCRATCH" >&2
      [ "$rc" -ne 0 ] || rc=1
    fi
  fi
  exit "$rc"
}

# Counting wrappers: one per tool, each appends a byte to its counter and
# execs the binary the production PATH would have chosen.
bench_install_fork_wrappers() {
  local dir="$BENCH_SCRATCH/forkbin" counters="$BENCH_SCRATCH/forks" tool real
  mkdir -p "$dir" "$counters"
  for tool in "${BENCH_FORK_TOOLS[@]}"; do
    real="$(env PATH="$BENCH_SYSTEM_PATH" sh -c 'command -v "$1"' bench-resolve "$tool")" ||
      bench_die "$tool is not on $BENCH_SYSTEM_PATH"
    : > "$counters/$tool"
    printf '#!/bin/sh\nprintf . >> %q\nexec %q "$@"\n' "$counters/$tool" "$real" > "$dir/$tool"
    chmod 755 "$dir/$tool"
  done
  BENCH_FORK_PREFIX="$dir:"
}

bench_fork_reset() {
  local tool
  [ "$BENCH_COUNT_FORKS" = true ] || return 0
  for tool in "${BENCH_FORK_TOOLS[@]}"; do
    : > "$BENCH_SCRATCH/forks/$tool"
  done
}

# Prints {"jq":n,...} for the counters accumulated since the last reset.
bench_fork_snapshot() {
  local tool args=()
  for tool in "${BENCH_FORK_TOOLS[@]}"; do
    args+=(--argjson "$tool" "$(wc -c < "$BENCH_SCRATCH/forks/$tool" | tr -d ' ')")
  done
  jq -cn "${args[@]}" '$ARGS.named'
}

# Release source cut from this checkout, minus the payload-exclude list. The
# shipped native manifest, adapter and companions stay in: antigravity hooks
# refuse to register without a native companion.
bench_build_release_source() {
  local version="$1" source="$BENCH_SCRATCH/release-src-$1" entry
  mkdir -p "$source"
  cp -R "$BENCH_REPO_ROOT/core-rules" "$BENCH_REPO_ROOT/scripts" "$source/"
  while IFS= read -r entry; do
    case "$entry" in ''|'#'*|*..*|/*) continue ;; esac
    rm -rf "${source:?}/${entry%/}"
  done < "$BENCH_REPO_ROOT/core-rules/payload-exclude.txt"
  printf '%s\n' "$version" > "$source/core-rules/VERSION"
  printf '%s\n' "$source"
}

# Install this host's shipped companion under TRELLIS_HOME the way a native
# release install lays it out (private 0700 dirs, 0500 leaf), then pin the
# stable launcher's three native slots to it, as the native bootstrap does.
bench_install_native_companion() {
  local manifest="$BENCH_REPO_ROOT/core-rules/native/artifacts.json" target digest version dir
  case "$(uname -s)/$(uname -m)" in
    Darwin/arm64) target=aarch64-apple-darwin ;;
    Linux/x86_64) target=x86_64-unknown-linux-musl ;;
    *) bench_die "no shipped native companion for $(uname -s)/$(uname -m)" ;;
  esac
  digest="$(jq -r --arg t "$target" '.assets[$t].sha256' "$manifest")"
  version="$(jq -r '.version' "$manifest")"
  dir="$TRELLIS_HOME/bin/native/$version/$target/$digest"
  mkdir -p "$dir"
  chmod 700 "$TRELLIS_HOME/bin" "$TRELLIS_HOME/bin/native" "$TRELLIS_HOME/bin/native/$version" \
    "$TRELLIS_HOME/bin/native/$version/$target" "$dir"
  cp "$BENCH_REPO_ROOT/core-rules/native/$target/trellis-hooks" "$dir/trellis-hooks"
  chmod 500 "$dir/trellis-hooks"
  env BENCH_PIN_ENTRY="$dir/trellis-hooks" BENCH_PIN_SHA="$digest" BENCH_PIN_VERSION="$version" \
    perl -0pi -e '
      for my $k (qw(entry sha256 version)) {
        my $v = $ENV{"BENCH_PIN_" . ($k eq "sha256" ? "SHA" : uc $k)};
        my $n = () = /^launcher_native_\Q$k\E=\x27\x27$/mg;
        die "launcher pin slot $k: $n matches\n" unless $n == 1;
        s/^launcher_native_\Q$k\E=\x27\x27$/launcher_native_$k=\x27$v\x27/m;
      }
    ' "$HOME/.local/bin/trellis"
}

bench_setup_machine() {
  local version source tmp
  BENCH_SCRATCH="$(mktemp -d "${TMPDIR:-/tmp}/trellis-bench-c1.XXXXXX")"
  BENCH_SCRATCH="$(CDPATH='' cd "$BENCH_SCRATCH" && pwd -P)"
  trap bench_cleanup EXIT
  trap 'exit 130' INT TERM

  unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX \
    TRELLIS_CONFIG TRELLIS_LIBS_PRELOADED BASH_ENV ENV SSH_AUTH_SOCK
  export HOME="$BENCH_SCRATCH/user"
  export TRELLIS_HOME="$BENCH_SCRATCH/trellis"
  export GIT_CONFIG_GLOBAL="$BENCH_SCRATCH/gitconfig"
  export GIT_CONFIG_NOSYSTEM=1
  mkdir -p "$HOME" "$TRELLIS_HOME"
  cat > "$GIT_CONFIG_GLOBAL" <<'EOF'
[user]
	name = Trellis Bench
	email = bench@example.invalid
[init]
	defaultBranch = main
[commit]
	gpgsign = false
[tag]
	gpgSign = false
[core]
	autocrlf = false
EOF
  # release.sh runs on the control PATH, as its own re-exec would. attach
  # refuses a control-only caller PATH (spec 055), so callers also get an
  # empty scratch toolchain dir standing in for the operator's shell PATH.
  BENCH_FORK_PREFIX=""
  if [ "$BENCH_COUNT_FORKS" = true ]; then
    bench_install_fork_wrappers
  fi
  mkdir -p "$BENCH_SCRATCH/toolbin"
  BENCH_RELEASE_PATH="$BENCH_FORK_PREFIX$BENCH_SYSTEM_PATH"
  BENCH_CALLER_PATH="$BENCH_FORK_PREFIX$BENCH_SCRATCH/toolbin:$BENCH_SYSTEM_PATH"

  # The sanctioned fixture route: bootstrap release through the store seam,
  # then every later release through the stable launcher.
  REPO_ROOT="$BENCH_REPO_ROOT"
  # shellcheck source=scripts/tests/helpers/release-fixture.bash
  . "$BENCH_REPO_ROOT/scripts/tests/helpers/release-fixture.bash"
  release_fixture_bootstrap "$HOME" "$TRELLIS_HOME" "$BENCH_SCRATCH" >/dev/null ||
    bench_die 'bootstrap release install failed'
  for version in "$BENCH_OLD_VERSION" "$BENCH_NEW_VERSION"; do
    source="$(bench_build_release_source "$version")"
    release_fixture_install "$HOME" "$TRELLIS_HOME" "$version" "$source" ||
      bench_die "release $version install failed"
  done
  bench_install_native_companion
  tmp="$TRELLIS_HOME/config.next"
  jq --arg v "$BENCH_NEW_VERSION" '.active_cli_release = $v' "$TRELLIS_HOME/config.json" > "$tmp"
  mv "$tmp" "$TRELLIS_HOME/config.json"
  chmod 600 "$TRELLIS_HOME/config.json"

  # release.sh admits only a private .cmd.* child of the home's scratch root.
  BENCH_CMD_SCRATCH="$TRELLIS_HOME/state/scratch/.cmd.bench"
  mkdir -p "$BENCH_CMD_SCRATCH"
  chmod 700 "$TRELLIS_HOME/state" "$TRELLIS_HOME/state/scratch" "$BENCH_CMD_SCRATCH"
  BENCH_PAYLOAD="$TRELLIS_HOME/releases/$BENCH_NEW_VERSION/payload"
  [ -f "$BENCH_PAYLOAD/scripts/release.sh" ] || bench_die "no installed $BENCH_NEW_VERSION payload"
}

# The environment release.sh's own clean re-exec builds, plus the bench knobs.
bench_release() {
  env -i "HOME=$HOME" "TRELLIS_HOME=$TRELLIS_HOME" \
    "TRELLIS_VERIFIED_PAYLOAD=$BENCH_PAYLOAD" \
    "TRELLIS_VERIFIED_RELEASE_VERSION=$BENCH_NEW_VERSION" \
    "TRELLIS_VERIFIED_SSH_AUTH_SOCK=" \
    "TRELLIS_RELEASE_SCRATCH_CANDIDATE=$BENCH_CMD_SCRATCH" \
    "TRELLIS_RELEASE_CLEAN_ENV=1" "PATH=$BENCH_RELEASE_PATH" \
    "TRELLIS_ATTACH_POSTJOB=$BENCH_POSTJOB" \
    /bin/bash --noprofile --norc "$BENCH_PAYLOAD/scripts/release.sh" "$@"
}

# attach-project.sh / doctor.sh from the installed payload, fenced the same way.
# Fleet setup always attaches with postjobs on (the production default) so both
# A/B arms start from identical, verdict-complete fleets; only adopt toggles.
bench_payload_script() {
  local script="$1"
  shift
  env -i "HOME=$HOME" "TRELLIS_HOME=$TRELLIS_HOME" "PATH=$BENCH_CALLER_PATH" \
    "GIT_CONFIG_GLOBAL=$GIT_CONFIG_GLOBAL" "GIT_CONFIG_NOSYSTEM=1" \
    "TMPDIR=$BENCH_CMD_SCRATCH" "TRELLIS_ATTACH_POSTJOB=${BENCH_SCRIPT_POSTJOB:-on}" \
    /bin/bash --noprofile --norc "$BENCH_PAYLOAD/scripts/$script" "$@"
}

bench_attach() {
  local root="$1" release="$2" harness args=()
  for harness in "${BENCH_HARNESSES[@]}"; do
    args+=(--harness "$harness")
  done
  bench_payload_script attach-project.sh attach --home "$TRELLIS_HOME" \
    --fleet personal --release "$release" "${args[@]}" "$root"
}

# make a committed repo carrying a portable project id
bench_make_project() {
  local root="$1" project_id="$2"
  mkdir -p "$root"
  git init -q "$root"
  printf '{"schema_version":1,"project_id":"%s"}\n' "$project_id" > "$root/.trellis.json"
  printf '# %s\n' "$project_id" > "$root/README.md"
  git -C "$root" add .trellis.json README.md
  git -C "$root" commit -qm fixture
}

bench_owner_for_root() {
  local root="$1" owner
  for owner in "$TRELLIS_HOME"/state/attachments/*/*.json; do
    [ -f "$owner" ] && [ ! -L "$owner" ] || continue
    [ "$(jq -r '.worktree_root' "$owner")" = "$root" ] || continue
    printf '%s\n' "$owner"
    return 0
  done
  return 1
}

# Returns 0 when ROOT is fully on VERSION; otherwise prints the first failed
# check. Managed git hooks are checkout-wide: linked worktrees record
# git_hooks.enabled=false and share the hooks of their checkout's owner.
bench_verify_root() {
  local root="$1" version="$2" owner managed common payload file render sibling
  payload="$TRELLIS_HOME/releases/$version/payload"
  owner="$(bench_owner_for_root "$root")" || { echo 'owner record missing'; return 1; }
  [ "$(jq -r '.release' "$owner")" = "$version" ] || { echo "owner release $(jq -r '.release' "$owner")"; return 1; }
  [ "$(readlink "$root/.trellis/runtime")" = "$payload" ] || { echo "runtime -> $(readlink "$root/.trellis/runtime")"; return 1; }
  managed=""
  for sibling in "${owner%/*}"/*.json; do
    managed="$(jq -r 'select(.git_hooks.enabled == true) | .git_hooks.managed_hooks_path // empty' "$sibling")"
    [ -z "$managed" ] || break
  done
  [ -n "$managed" ] || { echo 'checkout has no managed hooks owner'; return 1; }
  [ "$(git -C "$root" config --get core.hooksPath)" = "$managed" ] || { echo 'core.hooksPath not managed'; return 1; }
  for file in post-checkout pre-push release-payload; do
    [ -f "$managed/$file" ] || { echo "hook $file missing"; return 1; }
  done
  [ "$(cat "$managed/release-payload")" = "$payload" ] || { echo "hooks release-payload $(cat "$managed/release-payload")"; return 1; }
  for render in .claude/settings.local.json .codex/hooks.json .agents/hooks.json; do
    jq -e 'type == "object"' "$root/$render" >/dev/null 2>&1 || { echo "render $render invalid"; return 1; }
  done
  common="$(git -C "$root" rev-parse --path-format=absolute --git-common-dir)"
  awk '
    /^# --- Trellis local attachment exclude block ---$/ { begins++; inside = 1; next }
    /^# --- end Trellis local attachment exclude block ---$/ { ends++; inside = 0; next }
    inside && $0 == "/.trellis/runtime" { runtime = 1 }
    END { exit !(begins == 1 && ends == 1 && runtime) }
  ' "$common/info/exclude" || { echo 'info/exclude block invalid'; return 1; }
}

# Attachment-check verdicts recorded as ok for the current owner, across the
# fleet (informational: adopt with postjob=off leaves them for the next Stop).
bench_status_ok_count() {
  local version="$1"
  cat "$TRELLIS_HOME"/state/attachment-status/*/*.json 2>/dev/null |
    jq -s --arg v "$version" '[.[] | select(.state == "ok" and .release == $v)] | length'
}

bench_fleet_usage() {
  sed -n '14,15p' "${BASH_SOURCE[0]}" | sed 's/^# //'
}

bench_fleet_main() {
  local checkouts=4 per=5 total i j root project failures=0 detail
  local t0 t1 t2 adopt_rc=0 adopt_s drain_s total_s per_s forks='null' forks_per='null'
  local setup_t0 setup_s attach_s load_before load_after
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --checkouts) checkouts="${2:?}"; shift 2 ;;
      --worktrees-per-checkout) per="${2:?}"; shift 2 ;;
      --postjob) BENCH_POSTJOB="${2:?}"; shift 2 ;;
      --count-forks) BENCH_COUNT_FORKS=true; shift ;;
      -h|--help) bench_fleet_usage; return 0 ;;
      *) bench_fleet_usage >&2; return 2 ;;
    esac
  done
  case "$checkouts:$per" in *[!0-9:]*|:*|*:) bench_die 'counts must be positive integers' ;; esac
  [ "$checkouts" -ge 1 ] && [ "$per" -ge 1 ] || bench_die 'counts must be positive integers'
  case "$BENCH_POSTJOB" in on|off) ;; *) bench_die '--postjob must be on or off' ;; esac
  total=$((checkouts * per))

  setup_t0="$(bench_now)"
  bench_setup_machine
  setup_s="$(bench_elapsed "$setup_t0" "$(bench_now)")"

  # Fleet: N main checkouts, M-1 linked worktrees each, all on the old release.
  local -a roots=()
  for ((i = 1; i <= checkouts; i++)); do
    project="bench-proj-$i"
    root="$BENCH_SCRATCH/fleet/$project"
    bench_make_project "$root" "$project"
    roots+=("$root")
    for ((j = 2; j <= per; j++)); do
      git -C "$root" worktree add -q -b "wt-$j" "$BENCH_SCRATCH/fleet/$project-wt-$j"
      roots+=("$BENCH_SCRATCH/fleet/$project-wt-$j")
    done
  done
  t0="$(bench_now)"
  for root in "${roots[@]}"; do
    bench_attach "$root" "$BENCH_OLD_VERSION" >/dev/null 2>"$BENCH_SCRATCH/attach.err" || {
      cat "$BENCH_SCRATCH/attach.err" >&2
      bench_die "attach failed: $root"
    }
  done
  bench_drain_postjobs
  attach_s="$(bench_elapsed "$t0" "$(bench_now)")"
  for root in "${roots[@]}"; do
    detail="$(bench_verify_root "$root" "$BENCH_OLD_VERSION")" || bench_die "pre-adopt state wrong for $root: $detail"
  done

  bench_fork_reset
  load_before="$(bench_loadavg)"
  t0="$(bench_now)"
  bench_release adopt "$BENCH_NEW_VERSION" --all > "$BENCH_SCRATCH/adopt.log" 2>&1 || adopt_rc=$?
  t1="$(bench_now)"
  bench_drain_postjobs
  t2="$(bench_now)"
  load_after="$(bench_loadavg)"
  if [ "$BENCH_COUNT_FORKS" = true ]; then
    forks="$(bench_fork_snapshot)"
    forks_per="$(jq -c --argjson n "$total" 'with_entries(.value = ((.value / $n * 100 | round) / 100))' <<<"$forks")"
  fi
  if [ "$adopt_rc" -ne 0 ]; then
    tail -n 40 "$BENCH_SCRATCH/adopt.log" >&2
  fi

  for root in "${roots[@]}"; do
    if ! detail="$(bench_verify_root "$root" "$BENCH_NEW_VERSION")"; then
      failures=$((failures + 1))
      printf 'bench: %s: %s\n' "$root" "$detail" >&2
    fi
  done

  adopt_s="$(bench_elapsed "$t0" "$t1")"
  drain_s="$(bench_elapsed "$t1" "$t2")"
  total_s="$(bench_elapsed "$t0" "$t2")"
  per_s="$(awk -v t="$total_s" -v n="$total" 'BEGIN { printf "%.3f\n", t / n }')"
  jq -cn \
    --arg postjob "$BENCH_POSTJOB" --argjson count_forks "$BENCH_COUNT_FORKS" \
    --argjson checkouts "$checkouts" --argjson per "$per" --argjson total "$total" \
    --argjson rc "$adopt_rc" --argjson adopt "$adopt_s" --argjson drain "$drain_s" \
    --argjson tot "$total_s" --argjson per_wt "$per_s" \
    --argjson setup "$setup_s" --argjson attach "$attach_s" \
    --argjson forks "$forks" --argjson forks_per "$forks_per" \
    --argjson verified "$((total - failures))" \
    --argjson status_ok "$(bench_status_ok_count "$BENCH_NEW_VERSION")" \
    --arg from "$BENCH_OLD_VERSION" --arg to "$BENCH_NEW_VERSION" \
    --argjson load_before "$load_before" --argjson load_after "$load_after" \
    --arg bash "${BASH_VERSION}" --arg os "$(uname -sr)" '{
      bench: "fleet_adopt", postjob: $postjob, count_forks: $count_forks,
      from: $from, to: $to,
      checkouts: $checkouts, worktrees_per_checkout: $per, worktrees: $total,
      adopt_exit: $rc,
      adopt_wall_seconds: $adopt, postjob_drain_seconds: $drain,
      total_seconds: $tot, seconds_per_worktree: $per_wt,
      forks_total: $forks, forks_per_worktree: $forks_per,
      verified_worktrees: $verified, postjob_status_ok: $status_ok, end_state_ok: ($verified == $total and $rc == 0),
      fixture_setup_seconds: $setup, fixture_attach_seconds: $attach,
      host: {os: $os, bash: $bash, loadavg_1m_before: $load_before, loadavg_1m_after: $load_after}
    }'
  [ "$adopt_rc" -eq 0 ] && [ "$failures" -eq 0 ]
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  bench_fleet_main "$@"
fi
