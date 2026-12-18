#!/usr/bin/env bats

setup() {
  SCRIPTS="$(cd "$BATS_TEST_DIRNAME/.." && pwd -P)"
  DIR="$(cd "$BATS_TEST_TMPDIR" && pwd -P)"
  export HOME="$DIR/home" TRELLIS_HOME="$DIR/state" GIT_CONFIG_GLOBAL="$DIR/gitconfig"
  export TMPDIR="$DIR/tmp" PYTHONDONTWRITEBYTECODE=1 GIT_CONFIG_NOSYSTEM=1
  mkdir -p "$HOME" "$TRELLIS_HOME" "$TMPDIR" "$DIR/project"
  chmod 700 "$TRELLIS_HOME"
  cd "$DIR/project" || return 1
  HC=("$SCRIPTS/trellis" hill-climb)
  CLIMB=(--campaign wave --climb HC-1)
}

teardown() {
  if [ -n "$job" ]; then kill -TERM "$job" 2>/dev/null || true; fi
  find "$TRELLIS_HOME" -type d -exec chmod u+w {} +
}

@test "hill-climb unit invariants run on default and system Python" {
  for py in python3 /usr/bin/python3; do
    if [ "$py" = /usr/bin/python3 ] && [ ! -x "$py" ]; then continue; fi
    "$py" -B -m unittest discover -s "$SCRIPTS/tests/hill_climb" -p 'test_*.py' -v
  done
}

init_wave() {
  python3 -B -S -c 'import sys; sys.path.insert(0,sys.argv[1]); import test_hill_climb as t; t.fixtures()' "$SCRIPTS/tests/hill_climb"
  "${HC[@]}" init --campaign wave --plan - < plan.json
  "${HC[@]}" protocol "${CLIMB[@]}" --file protocol.json
  record baseline
}

record() {
  "${HC[@]}" record "${CLIMB[@]}" --type "$1" --data "$1.json"
}

@test "dispatcher records, resumes, exports, closes and reconciles a campaign" {
  init_wave
  record iteration_started
  run "${HC[@]}" validate
  [ "$status" = 1 ]
  "${HC[@]}" validate --allow-open
  "${HC[@]}" status --format json | jq -e '.[0].climbs[0].open_iterations == [1]'
  record iteration_result
  "${HC[@]}" close --campaign wave --outcome outcome.json --render-summary
  grep 'HC-1 cpu.speed1' docs/hill-climb/campaigns/wave/SUMMARY.md
  "${HC[@]}" validate
  "${HC[@]}" history --surface cpu.speed1 --format json | jq -e 'length == 4 and .[-1].type == "campaign_closed"'
  "${HC[@]}" transfer export "${CLIMB[@]}" --tags cpu,cache
  "${HC[@]}" transfer list --tag cpu | jq -e '.[0].relative_gain_pct == 20'
  "${HC[@]}" digest --include-transfers --tag cpu | grep 'transfer'
  run "${HC[@]}" status --store .trellis/private
  [ "$status" = 2 ]
  run "${HC[@]}" validate --store .trellis
  [ "$status" = 2 ]
}

@test "range validation rejects rewriting a committed log even with a valid replacement" {
  git init -q
  git config user.name Fixture
  git config user.email fixture@example.invalid
  init_wave
  git add .
  git commit -qm baseline
  record iteration_started
  record iteration_result
  git add .
  git commit -qm attempt
  "${HC[@]}" validate --range HEAD~1..HEAD
  log=docs/hill-climb/campaigns/wave/HC-1/events.jsonl
  sed 's/faster/slower/' "$log" > changed
  mv changed "$log"
  git commit -qam rewrite
  run "${HC[@]}" validate --range HEAD~1..HEAD
  [ "$status" = 1 ]
  [[ "$output" == *append-only* ]] || false
}

@test "holdout is consumed only once, including outside git" {
  init_wave
  digest="$(jq -r .holdout_sha256 protocol.json)"
  "${HC[@]}" holdout reserve "${CLIMB[@]}" --digest "$digest"
  run "${HC[@]}" holdout reserve "${CLIMB[@]}" --digest "$digest"
  [ "$status" = 4 ]
  "${HC[@]}" holdout status --digest "$digest" | jq -e '.[] | .retired'
  "${HC[@]}" validate
}

@test "disk admission serializes simultaneous requests and releases" {
  export TRELLIS_HILL_CLIMB_ALLOW_TEST_OVERRIDES=1
  export TRELLIS_HILL_CLIMB_STATVFS_OVERRIDE="$((100 << 30)):$((25 << 30))"
  "${HC[@]}" admit-disk --lease-id a --reserve-gib 5 &
  first=$!
  "${HC[@]}" admit-disk --lease-id b --reserve-gib 5 &
  second=$!
  a=0; b=0
  wait "$first" || a=$?
  wait "$second" || b=$?
  [ "$a:$b" = 0:3 ] || [ "$a:$b" = 3:0 ]
  jq -e '.[] | .statvfs_override == true' "$TRELLIS_HOME/state/hill-climb/disk-leases.json"
  lease="$("${HC[@]}" admit-disk --status | jq -r '.leases | keys[]')"
  "${HC[@]}" admit-disk --release --lease-id "$lease" | jq -e '.leases == {}'
}

@test "timeout kills a TERM-resistant descendant after the leader exits" {
  run "${HC[@]}" measure --exclusive --timeout 0.3 -- sh -c \
    'sh -c "trap \"\" TERM; echo \$\$ > pid; exec sleep 15" & wait'
  [ "$status" = 124 ]
  [ -s pid ]
  ! kill -0 "$(cat pid)" 2>/dev/null
  run "${HC[@]}" measure --exclusive -- sh -c 'exit 17'
  [ "$status" = 17 ]
  run "${HC[@]}" measure --exclusive -- ./missing-benchmark
  [ "$status" = 5 ]
}

install_fixture() {
  LAUNCHER="$DIR/trellis"
  cp "$SCRIPTS/trellis-launcher.sh" "$LAUNCHER"
  chmod 755 "$LAUNCHER"
  release="$TRELLIS_HOME/releases/1.2.3"
  payload="$release/payload"
  mkdir -p "$payload/scripts/lib"
  cp "$SCRIPTS/trellis" "$SCRIPTS/hill-climb.sh" "$payload/scripts/"
  cp -R "$SCRIPTS/lib/hill_climb" "$payload/scripts/lib/"
  jq -n --arg root "$DIR/project" '{
    schema_version:1, source_root:$root, release_remote:"fixture://release",
    active_cli_release:"1.2.3", default_fleet:"personal", fleets:{personal:{discovery_roots:[$root]}}
  }' > "$TRELLIS_HOME/config.json"
  chmod 600 "$TRELLIS_HOME/config.json"
  python3 -B "$SCRIPTS/tests/helpers/fixture-tree-manifest.py" "$payload" > "$DIR/manifest"
  jq -n --slurpfile tree "$DIR/manifest" '{
    schema_version:1, version:"1.2.3", tag:"v1.2.3", commit:("0"*40), remote:"fixture://release", tree:$tree
  }' > "$release/release.json"
  chmod -R a-w "$release"
}

@test "installed launcher restores caller env for measure and runs under system Python" {
  install_fixture
  export HC_MARKER='with spaces=ok'
  "$LAUNCHER" hill-climb measure --exclusive --repetitions 2 --json -- /bin/sh -c \
    'test "$HC_MARKER" = "with spaces=ok" && test -z "$TRELLIS_HILL_CLIMB_CALLER_ENV" && pwd >> cwd' > timings
  jq -e '.repetitions | length == 2' timings
  [ "$(head -1 cwd)" = "$DIR/project" ]
  run env TRELLIS_VERIFIED_PAYLOAD=x "$SCRIPTS/hill-climb.sh" measure --exclusive -- true
  [ "$status" = 5 ]
}

@test "installed launcher forwards TERM and drains the benchmark process group" {
  install_fixture
  "$LAUNCHER" hill-climb measure --exclusive --timeout 15 -- /bin/sh -c \
    'trap "touch stopped; exit 0" TERM; echo $$ > ready; sleep 20 & wait' &
  job=$!
  for _ in {1..300}; do [ ! -s ready ] || break; sleep 0.05; done
  [ -s ready ]
  kill -TERM "$job"
  rc=0
  wait "$job" || rc=$?
  job=
  [ "$rc" = 143 ]
  [ -f stopped ]
  ! kill -0 "$(cat ready)" 2>/dev/null
}

@test "installed launcher preserves HUP and INT signal identities" {
  install_fixture
  python3 -B -S - "$LAUNCHER" <<'PY'
import os, signal, subprocess, sys, time
from pathlib import Path

for sig in [signal.SIGHUP, signal.SIGINT]:
    ready = Path(sig.name)
    child = subprocess.Popen([sys.argv[1], "hill-climb", "measure", "--exclusive", "--timeout", "15",
                              "--", "/bin/sh", "-c",
                              f"trap 'touch {sig.name}.caught; exit 0' {sig.name[3:]}; "
                              f"echo $$ > {ready}; sleep 20 & wait"], start_new_session=True)
    try:
        for _ in range(300):
            if ready.exists() and ready.stat().st_size:
                break
            time.sleep(0.05)
        assert ready.exists()
        child.send_signal(sig)
        assert child.wait(timeout=8) == 128 + sig
        assert Path(sig.name + ".caught").exists()
    finally:
        if child.poll() is None:
            child.terminate()
            child.wait(timeout=8)
PY
}

@test "installed launcher never relays caller environment on non-measure routes" {
  install_fixture
  # Observe the environment at dispatcher entry in a separately sealed fixture.
  chmod -R u+w "$release"
  cat > "$payload/scripts/trellis" <<'SH'
#!/bin/bash
test -z "$HC_MARKER" && test -z "${TRELLIS_HILL_CLIMB_CALLER_ENV+x}"
SH
  python3 -B "$SCRIPTS/tests/helpers/fixture-tree-manifest.py" "$payload" > "$DIR/manifest"
  jq --slurpfile tree "$DIR/manifest" '.tree=$tree' "$release/release.json" > "$DIR/updated"
  mv "$DIR/updated" "$release/release.json"
  chmod -R a-w "$release"
  env HC_MARKER=private "$LAUNCHER" hill-climb status
}

@test "mirror staging excludes docs/hill-climb while publishing the CLI" {
  PAYLOAD_ROOT="$DIR/source"
  stage="$DIR/stage"
  RESTORE_PARENT=''
  mkdir -p "$PAYLOAD_ROOT/docs/hill-climb/campaigns/demo" "$PAYLOAD_ROOT/scripts" "$stage"
  touch "$PAYLOAD_ROOT/docs/hill-climb/campaigns/demo/plan.json"
  cp "$SCRIPTS/hill-climb.sh" "$PAYLOAD_ROOT/scripts/"
  source "$SCRIPTS/lib/mirror-lint.sh"
  awk '/^# Positive publication allowlist\./,/^mirror_require_real_parent\(\) \{/ {
         if (!/^mirror_require_real_parent/) print
       }
       /^stage_verified_payload\(\) \{/,/^}/ {print}' "$SCRIPTS/sync-to-template.sh" > "$DIR/policy"
  source "$DIR/policy"
  stage_verified_payload
  [ -x "$stage/scripts/hill-climb.sh" ]
  [ ! -e "$stage/docs/hill-climb" ]
}
