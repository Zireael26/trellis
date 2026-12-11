#!/usr/bin/env bash
# docker-endpoint — run a command against an explicitly chosen Docker endpoint.
#
#   docker-endpoint.sh --context NAME -- <cmd...>   DOCKER_HOST from `docker context inspect NAME`
#   docker-endpoint.sh --host URL -- <cmd...>       DOCKER_HOST=URL
#   docker-endpoint.sh --none -- <cmd...>           DOCKER_HOST=unix:///nonexistent/docker.sock
#
# With DOCKER_HOST unset, Docker clients pick an endpoint on their own: the CLI
# uses the current context, and Testcontainers and dockerode probe
# /var/run/docker.sock and ~/.docker/run/docker.sock. On a Mac whose socket
# bridges to another machine, a test run then creates containers on that
# machine without anyone choosing it. This wrapper always sets DOCKER_HOST,
# clears DOCKER_CONTEXT, and refuses to run without one of the three options.
#
# Testcontainers does not stop at DOCKER_HOST. It tries tc.host (from
# ~/.testcontainers.properties) first, then DOCKER_HOST, and when the endpoint
# it tried does not answer it falls through to the default sockets:
# /var/run/docker.sock, $XDG_RUNTIME_DIR/docker.sock, ~/.docker/run/docker.sock,
# ~/.docker/desktop/docker.sock and /run/user/<uid>/docker.sock. So:
#   - a tc.host line, or a TC_HOST or TESTCONTAINERS_TC_HOST variable, is
#     refused as a second, implicit choice;
#   - --none, for hosts that must not run containers at all, refuses to run
#     while any default socket exists, because Testcontainers would find it
#     after the unreachable DOCKER_HOST fails. Plain Docker clients fail fast;
#   - with --context or --host, an endpoint that is down still lets
#     Testcontainers fall through to a default socket on this machine.
#
# Exit: the command's status; 2 on a usage error; 78 when the endpoint cannot
# be resolved, something overrides it, or --none finds a default socket.

set -euo pipefail

NONE_HOST=unix:///nonexistent/docker.sock

refuse() { printf 'docker-endpoint: %s\n' "$1" >&2; exit 78; }

# The sockets Testcontainers falls back to, one per line. Tests replace the list
# with TRELLIS_DOCKER_ENDPOINT_TEST_SOCKETS, honoured only with
# TRELLIS_DOCKER_ENDPOINT_TEST=1.
default_sockets() {
  if [ "${TRELLIS_DOCKER_ENDPOINT_TEST:-0}" = 1 ] && [ -n "${TRELLIS_DOCKER_ENDPOINT_TEST_SOCKETS+x}" ]; then
    printf '%s\n' "$TRELLIS_DOCKER_ENDPOINT_TEST_SOCKETS" | tr ':' '\n'
    return 0
  fi
  printf '%s\n' /var/run/docker.sock "$HOME/.docker/run/docker.sock" "$HOME/.docker/desktop/docker.sock" \
    "/run/user/$(id -u)/docker.sock"
  [ -z "${XDG_RUNTIME_DIR:-}" ] || printf '%s\n' "$XDG_RUNTIME_DIR/docker.sock"
}

usage() {
  cat <<'EOF'
Usage: docker-endpoint.sh --context NAME -- <cmd...>
       docker-endpoint.sh --host URL -- <cmd...>
       docker-endpoint.sh --none -- <cmd...>

Runs <cmd> with DOCKER_HOST set to one explicit endpoint and DOCKER_CONTEXT
cleared, so no Docker client falls back to a default socket.
EOF
}

usage_error() {
  printf 'docker-endpoint: %s\n' "$1" >&2
  printf '%s\n' 'docker-endpoint: run: docker-endpoint.sh --help' >&2
  exit 2
}

choice=
value=
set_choice() {
  [ -z "$choice" ] || usage_error "choose one of --context, --host or --none (got --$choice and --$1)"
  choice="$1"
  value="${2-}"
}
while [ "$#" -gt 0 ]; do
  case "$1" in
    --context|--host)
      [ "$#" -ge 2 ] && [ -n "$2" ] || usage_error "$1 requires a value"
      case "$2" in -*) usage_error "$1 requires a value, got option-like '$2'" ;; esac
      set_choice "${1#--}" "$2"; shift 2 ;;
    --none) set_choice none; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    *) usage_error "unexpected argument: $1 (put the command after --)" ;;
  esac
done
[ -n "$choice" ] || usage_error 'an explicit endpoint is required: --context NAME, --host URL or --none'
[ "$#" -gt 0 ] || usage_error 'a command is required after --'

properties="${HOME:-}/.testcontainers.properties"
# Java properties separate key and value by =, : or whitespace.
if [ -f "$properties" ] && grep -Eq '^[[:space:]]*tc\.host([[:space:]]*[=:]|[[:space:]]|$)' "$properties"; then
  refuse "$properties sets tc.host, which Testcontainers prefers over DOCKER_HOST; remove it"
fi
for var in TC_HOST TESTCONTAINERS_TC_HOST; do
  [ -z "${!var+x}" ] || refuse "$var is set, which Testcontainers may prefer over DOCKER_HOST; unset it"
done

case "$choice" in
  none)
    host="$NONE_HOST"
    while IFS= read -r socket; do
      [ -n "$socket" ] || continue
      if [ -e "$socket" ] || [ -L "$socket" ]; then
        refuse "--none cannot keep Testcontainers off $socket: it falls back to that socket when DOCKER_HOST fails; stop or remove it, or choose --context"
      fi
    done < <(default_sockets)
    ;;
  host) host="$value" ;;
  context)
    host="$(docker context inspect --format '{{.Endpoints.docker.Host}}' -- "$value" 2>/dev/null)" || host=
    # A context without a docker endpoint prints "<no value>"; only a URL is an endpoint.
    [[ "$host" =~ ^[a-z][a-z0-9+.-]*:// ]] || refuse "cannot resolve Docker context $value to an endpoint (got '$host')"
    ;;
esac

unset DOCKER_CONTEXT
export DOCKER_HOST="$host"
exec "$@"
