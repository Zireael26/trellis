#!/usr/bin/env bats
# Spec 087 W10/T37 (fix round 1): disk-janitor context-logs scope end-to-end.
# Apply removes only old gone-branch logs: live-branch logs, young (but
# gone-branch) logs and symlinks are refused. Two registered worktrees of
# one repo must plan exactly one row per log file.

bats_require_minimum_version 1.5.0

REPO_ROOT="$( cd "$BATS_TEST_DIRNAME/../.." && pwd )"
DJ="$REPO_ROOT/scripts/disk-janitor.sh"
STALE_TOUCH="200001010000"

setup() {
  SANDBOX="$(mktemp -d "$BATS_TEST_TMPDIR/dj-ctxlog.XXXXXX")"
  SANDBOX="$(cd "$SANDBOX" && pwd -P)"
  CANON="$SANDBOX/canonical"
  PROJECTS="$SANDBOX/projects"
  TRELLIS_HOME="$SANDBOX/.trellis"
  CFG="$CANON/trellis.config.json"
  mkdir -p "$CANON/audits" "$PROJECTS" "$TRELLIS_HOME" "$SANDBOX/tmp" "$SANDBOX/home"
  chmod 700 "$TRELLIS_HOME"
  export TRELLIS_CONFIG="$CFG" TRELLIS_HOME
  export TMPDIR="$SANDBOX/tmp" HOME="$SANDBOX/home"
  export DJ_BUILD_ACTIVE_OVERRIDE=0
  mkdir -p "$TRELLIS_HOME/releases"
  cat >"$CFG" <<'EOF'
{"schema_version": 2, "maintainer_name": "Test Maintainer", "github_user": "tester", "harnesses": ["claude"]}
EOF
  cat >"$TRELLIS_HOME/config.json" <<EOF
{
  "schema_version": 1,
  "source_root": "$CANON",
  "release_remote": "https://example.invalid/trellis.git",
  "active_cli_release": "1.2.3",
  "default_fleet": "personal",
  "fleets": {"personal": {"discovery_roots": ["$PROJECTS"]}}
}
EOF
  chmod 600 "$TRELLIS_HOME/config.json"
  printf '%s\n' '{"schema_version":1,"projects":{},"discovery_ignores":{}}' >"$TRELLIS_HOME/registry.json"
  chmod 600 "$TRELLIS_HOME/registry.json"
}

hash8() { printf '%s' "$1" | shasum -a 256 2>/dev/null | cut -c1-8; }

register_proj() {
  bash -c '. "$1/scripts/lib/trellis-home.sh"; . "$1/scripts/lib/local-registry.sh"; local_registry_register_worktree "$2" personal ctxlogproj "$3" 1.2.3 "[\"claude\"]" ""' _ "$REPO_ROOT" "$TRELLIS_HOME" "$1" >/dev/null
}

# make_repo <dir> — main + feat/gone + feat/live + feat/young branches;
# gone/young deleted; old gone & live logs + young gone log under .claude.
make_repo() {
  PROJ="$1"
  mkdir -p "$PROJ"
  git init -q -b main "$PROJ"
  git -C "$PROJ" -c user.name=t -c user.email=t@e.invalid -c commit.gpgsign=false commit -q --allow-empty -m seed
  git -C "$PROJ" checkout -qb feat/gone
  git -C "$PROJ" checkout -q main
  git -C "$PROJ" checkout -qb feat/live
  git -C "$PROJ" checkout -q main
  git -C "$PROJ" checkout -qb feat/young
  git -C "$PROJ" checkout -q main
  git -C "$PROJ" checkout -qb feat/gone-link
  git -C "$PROJ" checkout -q main
  git -C "$PROJ" branch -q -D feat/gone feat/young feat/gone-link
  mkdir -p "$PROJ/.claude/context-log"
  printf '# Context log\n## Branch\nfeat/gone\nGONE_MARKER\n' > "$PROJ/.claude/context-log/feat-gone-$(hash8 'feat/gone').md"
  printf '# Context log\n## Branch\nfeat/live\nLIVE_MARKER\n' > "$PROJ/.claude/context-log/feat-live-$(hash8 'feat/live').md"
  printf '# Context log\n## Branch\nfeat/young\nYOUNG_MARKER\n' > "$PROJ/.claude/context-log/feat-young-$(hash8 'feat/young').md"
  touch -t "$STALE_TOUCH" "$PROJ/.claude/context-log/feat-gone-$(hash8 'feat/gone').md" \
    "$PROJ/.claude/context-log/feat-live-$(hash8 'feat/live').md"
  GONE_LOG="$PROJ/.claude/context-log/feat-gone-$(hash8 'feat/gone').md"
  LIVE_LOG="$PROJ/.claude/context-log/feat-live-$(hash8 'feat/live').md"
  YOUNG_LOG="$PROJ/.claude/context-log/feat-young-$(hash8 'feat/young').md"
  LINK_LOG="$PROJ/.claude/context-log/feat-gone-link-$(hash8 'feat/gone-link').md"
  ln -s "$LIVE_LOG" "$LINK_LOG"
}

@test "CL.1 apply removes old gone-branch log, keeps live and young logs, refuses symlink" {
  make_repo "$PROJECTS/repo1"
  register_proj "$PROJ"

  run bash "$DJ" --report --scopes context-logs
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"$GONE_LOG"* ]] || { echo "gone log not planned: $output"; false; }
  [[ "$output" != *"$LIVE_LOG"* ]] || { echo "live log planned: $output"; false; }
  [[ "$output" != *"$YOUNG_LOG"* ]] || { echo "young log planned: $output"; false; }
  [ -f "$GONE_LOG" ] || { echo "report deleted the gone log"; false; }

  run bash "$DJ" --apply --yes --scopes context-logs </dev/null
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e "$GONE_LOG" ] || { echo "old gone-branch log survived apply"; false; }
  [ -f "$LIVE_LOG" ] || { echo "live-branch log removed"; false; }
  [ -f "$YOUNG_LOG" ] || { echo "young gone-branch log removed"; false; }
  [ -L "$LINK_LOG" ] || { echo "symlinked log was removed"; false; }
  [ -f "$LIVE_LOG" ] || { echo "symlink target removed"; false; }
}

@test "CL.2 two registered worktrees of one repo plan one row per gone log" {
  make_repo "$PROJECTS/repo2"
  git -C "$PROJ" checkout -qb feat/wt
  git -C "$PROJ" checkout -q main
  WT="$PROJECTS/repo2-wt"
  git -C "$PROJ" worktree add -q "$WT" feat/wt
  register_proj "$PROJ"
  register_proj "$WT"

  run bash "$DJ" --dry-run --scopes context-logs
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  local count
  count="$(printf '%s\n' "$output" | grep -c "feat-gone-$(hash8 'feat/gone').md" || true)"
  [ "$count" = "1" ] || { echo "gone log planned $count times (want 1): $output"; false; }
}
