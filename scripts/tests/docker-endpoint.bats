#!/usr/bin/env bats
# scripts/docker-endpoint.sh: every run gets one explicit DOCKER_HOST, DOCKER_CONTEXT
# is cleared, and nothing runs without an endpoint chosen on the command line.

REPO_ROOT="$(cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
load helpers/fake-docker

setup() {
  SANDBOX="$(mktemp -d "$BATS_TEST_TMPDIR/docker-endpoint.XXXXXX")"
  export HOME="$SANDBOX/home" FAKE_DOCKER_STATE="$SANDBOX/docker"
  mkdir -p "$HOME"
  install_fake_docker "$SANDBOX/bin"
  export PATH="$SANDBOX/bin:$PATH"
  export DOCKER_HOST=unix:///nonexistent/docker.sock DOCKER_CONTEXT=caller-context
  unset TC_HOST TESTCONTAINERS_TC_HOST XDG_RUNTIME_DIR
  # The default sockets --none checks: sandbox paths, absent unless a test makes one.
  export TRELLIS_DOCKER_ENDPOINT_TEST=1
  export TRELLIS_DOCKER_ENDPOINT_TEST_SOCKETS="$SANDBOX/var-run/docker.sock:$HOME/.docker/run/docker.sock"
  EP="$REPO_ROOT/scripts/docker-endpoint.sh"
  # Prints the endpoint variables the command sees.
  SHOW=(sh -c 'printf "host=%s context=%s\n" "${DOCKER_HOST-UNSET}" "${DOCKER_CONTEXT-UNSET}"')
}

teardown() { rm -rf "$SANDBOX"; }

@test "no endpoint option: usage error and the command does not run" {
  run "$EP" -- touch "$SANDBOX/ran"
  [ "$status" -eq 2 ] || false
  [[ "$output" == *"an explicit endpoint is required"* ]] || false
  [ ! -e "$SANDBOX/ran" ] || false
}

@test "two endpoint options are refused" {
  run "$EP" --none --host tcp://127.0.0.1:2375 -- touch "$SANDBOX/ran"
  [ "$status" -eq 2 ] || false
  [ ! -e "$SANDBOX/ran" ] || false
}

@test "--host sets DOCKER_HOST and clears DOCKER_CONTEXT" {
  run "$EP" --host tcp://10.0.0.5:2375 -- "${SHOW[@]}"
  [ "$status" -eq 0 ] || false
  [ "$output" = "host=tcp://10.0.0.5:2375 context=UNSET" ] || false
}

@test "--none points DOCKER_HOST at a socket that cannot exist" {
  unset DOCKER_HOST
  run "$EP" --none -- "${SHOW[@]}"
  [ "$status" -eq 0 ] || false
  [ "$output" = "host=unix:///nonexistent/docker.sock context=UNSET" ] || false
}

@test "--context resolves the context's endpoint, not the caller's" {
  printf 'ssh://laptop\n' > "$FAKE_DOCKER_STATE/contexts/laptop"
  run "$EP" --context laptop -- "${SHOW[@]}"
  [ "$status" -eq 0 ] || false
  [ "$output" = "host=ssh://laptop context=UNSET" ] || false
}

@test "an unknown context exits 78 and the command does not run" {
  run "$EP" --context missing -- touch "$SANDBOX/ran"
  [ "$status" -eq 78 ] || false
  [[ "$output" == *"cannot resolve Docker context missing"* ]] || false
  [ ! -e "$SANDBOX/ran" ] || false
}

@test "tc.host in ~/.testcontainers.properties is refused, --none included" {
  printf 'tc.host=tcp://elsewhere:2375\n' > "$HOME/.testcontainers.properties"
  run "$EP" --none -- touch "$SANDBOX/ran"
  [ "$status" -eq 78 ] || false
  [[ "$output" == *"sets tc.host"* ]] || false
  run "$EP" --host tcp://10.0.0.5:2375 -- touch "$SANDBOX/ran"
  [ "$status" -eq 78 ] || false
  [ ! -e "$SANDBOX/ran" ] || false
}

@test "--none refuses while a default socket Testcontainers falls back to exists" {
  mkdir -p "$HOME/.docker/run"
  : > "$HOME/.docker/run/docker.sock"
  run "$EP" --none -- touch "$SANDBOX/ran"
  [ "$status" -eq 78 ] || false
  [[ "$output" == *"cannot keep Testcontainers off $HOME/.docker/run/docker.sock"* ]] || false
  [ ! -e "$SANDBOX/ran" ] || false
  # --host is an explicit endpoint, so a local default socket does not stop it.
  run "$EP" --host tcp://10.0.0.5:2375 -- touch "$SANDBOX/ran"
  [ "$status" -eq 0 ] || false
}

@test "the default socket list is fixed outside test mode" {
  unset TRELLIS_DOCKER_ENDPOINT_TEST
  mkdir -p "$HOME/.docker/run"
  : > "$HOME/.docker/run/docker.sock"
  export TRELLIS_DOCKER_ENDPOINT_TEST_SOCKETS="$SANDBOX/none"
  run "$EP" --none -- touch "$SANDBOX/ran"
  [ "$status" -eq 78 ] || false
  [ ! -e "$SANDBOX/ran" ] || false
}

@test "TC_HOST and TESTCONTAINERS_TC_HOST are refused" {
  TC_HOST=tcp://elsewhere:2375 run "$EP" --none -- touch "$SANDBOX/ran"
  [ "$status" -eq 78 ] || false
  [[ "$output" == *"TC_HOST is set"* ]] || false
  TESTCONTAINERS_TC_HOST=tcp://elsewhere:2375 run "$EP" --host tcp://10.0.0.5:2375 -- touch "$SANDBOX/ran"
  [ "$status" -eq 78 ] || false
  [ ! -e "$SANDBOX/ran" ] || false
}

@test "tc.host with a whitespace separator is refused" {
  printf 'tc.host tcp://elsewhere:2375\n' > "$HOME/.testcontainers.properties"
  run "$EP" --none -- touch "$SANDBOX/ran"
  [ "$status" -eq 78 ] || false
  [[ "$output" == *"sets tc.host"* ]] || false
  printf 'tc.hostname=x\n' > "$HOME/.testcontainers.properties"
  run "$EP" --none -- touch "$SANDBOX/ran"
  [ "$status" -eq 0 ] || false
}

@test "--context refuses an option-like name and a context without a docker endpoint" {
  run "$EP" --context --help -- touch "$SANDBOX/ran"
  [ "$status" -eq 2 ] || false
  printf '<no value>\n' > "$FAKE_DOCKER_STATE/contexts/empty"
  run "$EP" --context empty -- touch "$SANDBOX/ran"
  [ "$status" -eq 78 ] || false
  [[ "$output" == *"cannot resolve Docker context empty"* ]] || false
  [ ! -e "$SANDBOX/ran" ] || false
  grep -q -- 'context inspect --format {{.Endpoints.docker.Host}} -- empty' "$FAKE_DOCKER_STATE/calls" || false
}

@test "other testcontainers properties are fine, and the command's status is returned" {
  printf 'ryuk.disabled=true\n' > "$HOME/.testcontainers.properties"
  run "$EP" --none -- sh -c 'exit 7'
  [ "$status" -eq 7 ] || false
}
