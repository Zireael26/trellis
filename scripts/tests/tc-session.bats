#!/usr/bin/env bats
# scripts/tc-session.sh: Testcontainers cleanup removes only the sessions its own
# log names. A foreign session's container or network must survive every mode,
# including a daemon whose --filter is not trusted (the label is re-read).

REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
load helpers/fake-docker

OWN=aaaaaaaa-1111-2222-3333-444444444444
FOREIGN=bbbbbbbb-5555-6666-7777-888888888888
JAVA=cccccccc-9999-0000-1111-222222222222

setup() {
  SANDBOX="$(mktemp -d "$BATS_TEST_TMPDIR/tc-session.XXXXXX")"
  export HOME="$SANDBOX/home" FAKE_DOCKER_STATE="$SANDBOX/docker"
  mkdir -p "$HOME"
  install_fake_docker "$SANDBOX/bin"
  export PATH="$SANDBOX/bin:$PATH"
  export DOCKER_HOST=tcp://fake:2375
  unset FAKE_DOCKER_IGNORE_FILTER FAKE_DOCKER_RM_FAIL FAKE_DOCKER_RM_RACE TRELLIS_TC_SESSION_LOG
  TC="$REPO_ROOT/scripts/tc-session.sh"
  LOG="$SANDBOX/sessions.log"
  add_object c own-db "org.testcontainers.session-id=$OWN"
  add_object n own-net "org.testcontainers.session-id=$OWN"
  add_object c foreign-db "org.testcontainers.session-id=$FOREIGN"
  add_object n foreign-net "org.testcontainers.session-id=$FOREIGN"
  add_object c plain "com.example.app=web"
}

teardown() { rm -rf "$SANDBOX"; }

exists() { [ -f "$FAKE_DOCKER_STATE/$1/$2" ]; }

@test "cleanup removes the logged session's container and network and nothing else" {
  printf '%s\t2026-12-07T00:00:00Z\town-db\n' "$OWN" > "$LOG"
  run "$TC" cleanup --log "$LOG"
  [ "$status" -eq 0 ] || false
  ! exists c own-db || false
  ! exists n own-net || false
  exists c foreign-db || false
  exists n foreign-net || false
  exists c plain || false
}

@test "an untrusted --filter cannot make cleanup remove a foreign session" {
  export FAKE_DOCKER_IGNORE_FILTER=1
  printf '%s\n' "$OWN" > "$LOG"
  run "$TC" cleanup --log "$LOG"
  [ "$status" -eq 0 ] || false
  ! exists c own-db || false
  exists c foreign-db || false
  exists n foreign-net || false
  exists c plain || false
  [[ "$output" == *"left container foreign-db alone"* ]] || false
}

@test "the Java label key (sessionId) is cleaned up too" {
  add_object c java-db "org.testcontainers.sessionId=$JAVA"
  printf '%s\n' "$JAVA" > "$LOG"
  run "$TC" cleanup --log "$LOG"
  [ "$status" -eq 0 ] || false
  ! exists c java-db || false
  exists c own-db || false
}

@test "run cleans up recorded sessions, reports unrecorded ones, and leaves them alone" {
  # The workload starts and records its own container through the exported
  # log while a container of another session appears on the daemon.
  cat > "$SANDBOX/workload" <<'SH'
#!/bin/sh
printf 'org.testcontainers.session-id=dddddddd-0000-0000-0000-000000000001\n' > "$FAKE_DOCKER_STATE/c/late-own"
"$TC" record --log "$TRELLIS_TC_SESSION_LOG" late-own || exit 9
printf 'org.testcontainers.session-id=eeeeeeee-0000-0000-0000-000000000002\n' > "$FAKE_DOCKER_STATE/c/stranger"
exit 3
SH
  chmod 755 "$SANDBOX/workload"
  export TC
  run "$TC" run --log "$LOG" -- "$SANDBOX/workload"
  [ "$status" -eq 3 ] || false
  ! exists c late-own || false
  exists c stranger || false
  exists c foreign-db || false
  [[ "$output" == *"session eeeeeeee-0000-0000-0000-000000000002: appeared during the run but was not recorded; left alone"* ]] || false
  [[ "$output" == *"session dddddddd-0000-0000-0000-000000000001: recorded by this run"* ]] || false
}

@test "run turns success into failure when its cleanup fails" {
  printf '%s\n' "$OWN" > "$LOG"
  export FAKE_DOCKER_RM_FAIL=1
  run "$TC" run --log "$LOG" -- true
  [ "$status" -eq 1 ] || false
  [[ "$output" == *"could not remove container own-db"* ]] || false
}

@test "record logs the session id and refuses a container without one" {
  run "$TC" record --log "$LOG" own-db
  [ "$status" -eq 0 ] || false
  [[ "$(cut -f1,3 "$LOG")" == "$OWN"$'\t'own-db ]] || false
  run "$TC" record --log "$LOG" plain
  [ "$status" -eq 1 ] || false
  [ "$(wc -l < "$LOG" | tr -d ' ')" = 1 ] || false
}

@test "a malformed log line is reported and removes nothing" {
  printf '# comment\n\nnot an id!\n' > "$LOG"
  export FAKE_DOCKER_IGNORE_FILTER=1
  run "$TC" cleanup --log "$LOG"
  [ "$status" -eq 1 ] || false
  [[ "$output" == *"ignoring malformed log line: not an id!"* ]] || false
  [ ! -e "$FAKE_DOCKER_STATE/removed" ] || false
}

@test "without DOCKER_HOST every mode exits 78 before calling docker" {
  unset DOCKER_HOST
  printf '%s\n' "$OWN" > "$LOG"
  run "$TC" cleanup --log "$LOG"
  [ "$status" -eq 78 ] || false
  run "$TC" run --log "$LOG" -- touch "$SANDBOX/ran"
  [ "$status" -eq 78 ] || false
  [ ! -e "$SANDBOX/ran" ] || false
  [ ! -e "$FAKE_DOCKER_STATE/calls" ] || false
  exists c own-db || false
}

@test "list prints each session id once and removes nothing" {
  run "$TC" list
  [ "$status" -eq 0 ] || false
  [ "$output" = "$OWN"$'\n'"$FOREIGN" ] || false
  [ ! -e "$FAKE_DOCKER_STATE/removed" ] || false
}

@test "the logged session's named volume is removed, a foreign one is not" {
  add_object v own-vol "org.testcontainers.session-id=$OWN"
  add_object v foreign-vol "org.testcontainers.session-id=$FOREIGN"
  printf '%s\n' "$OWN" > "$LOG"
  run "$TC" cleanup --log "$LOG"
  [ "$status" -eq 0 ] || false
  ! exists v own-vol || false
  exists v foreign-vol || false
  export FAKE_DOCKER_IGNORE_FILTER=1
  add_object v own-vol2 "org.testcontainers.session-id=$OWN"
  run "$TC" cleanup --log "$LOG"
  [ "$status" -eq 0 ] || false
  ! exists v own-vol2 || false
  exists v foreign-vol || false
}

@test "a removal that Ryuk wins is not a failure: run keeps its status 0" {
  printf '%s\n' "$OWN" > "$LOG"
  export FAKE_DOCKER_RM_RACE=gone
  run "$TC" run --log "$LOG" -- true
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  ! exists c own-db || false
  [[ "$output" == *"was removed by someone else"* ]] || false
  exists c foreign-db || false
}

@test "a removal Ryuk has in progress is not a failure once the object goes" {
  printf '%s\n' "$OWN" > "$LOG"
  export FAKE_DOCKER_RM_RACE=progress
  run "$TC" cleanup --log "$LOG"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  ! exists c own-db || false
  ! exists n own-net || false
}

@test "record reports a container with no labels at all instead of a template error" {
  add_object c bare
  run "$TC" record --log "$LOG" bare
  [ "$status" -eq 1 ] || false
  [[ "$output" == *"container bare has no Testcontainers session id"* ]] || false
  [[ "$output" != *"untyped nil"* ]] || false
}

@test "usage errors exit 2" {
  run "$TC" cleanup
  [ "$status" -eq 2 ] || false
  run "$TC" run --log "$LOG" true
  [ "$status" -eq 2 ] || false
  run "$TC" prune
  [ "$status" -eq 2 ] || false
}
