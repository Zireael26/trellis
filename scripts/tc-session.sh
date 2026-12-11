#!/usr/bin/env bash
# tc-session — log Testcontainers session ids and clean up only your own.
#
#   tc-session.sh run --log FILE -- <cmd...>        run, then clean up the sessions the run logged
#   tc-session.sh record --log FILE CONTAINER...    log the session id of each container
#   tc-session.sh cleanup --log FILE                remove containers, networks and volumes of logged sessions
#   tc-session.sh list                              print every session id on the endpoint (read only)
#
# Testcontainers labels each container, network and volume it creates with a random
# per-process session id (org.testcontainers.session-id in Node and Python,
# org.testcontainers.sessionId in Java). Ryuk normally removes a session when
# its process dies; with Ryuk disabled, or after a SIGKILL, the containers
# stay. A cleanup that removes "every Testcontainers container" or prunes also
# removes other projects' live fixtures on a shared daemon, so this helper
# removes a container, network or volume only when its session id is in the
# log FILE, and re-reads the label of every candidate before removing it. Ryuk
# may be removing the same objects at the same moment: a removal that fails
# because the object is gone, or goes within 5 s, counts as done.
#
# The log is written by the run itself: `run` exports TRELLIS_TC_SESSION_LOG,
# and the test setup records each started container, either with
# `tc-session.sh record --log "$TRELLIS_TC_SESSION_LOG" <container-id>` or by
# appending the container's session-id label as one line. Lines are
# "<session-id>[<TAB>...]"; blank lines and # comments are ignored. `run` also
# logs, without touching them, sessions that appeared during the run but were
# not recorded (another project's run, or a test that did not record).
#
# DOCKER_HOST must be set (see docker-endpoint.sh): cleanup never runs against
# an endpoint picked by default.
#
# Exit: run returns the command's status (a failed cleanup turns 0 into 1);
# 2 on a usage error; 78 when DOCKER_HOST is unset; 1 when a docker call fails.

set -euo pipefail
# Ids are split on newlines and never globbed.
set -f

LABELS=(org.testcontainers.session-id org.testcontainers.sessionId)
ID_RE='^[A-Za-z0-9][A-Za-z0-9-]{7,63}$'

usage() {
  cat <<'EOF'
Usage: tc-session.sh run --log FILE -- <cmd...>
       tc-session.sh record --log FILE CONTAINER...
       tc-session.sh cleanup --log FILE
       tc-session.sh list

Removes only containers, networks and volumes whose Testcontainers session id is in
FILE; never prunes. Requires an explicit DOCKER_HOST.
EOF
}

usage_error() {
  printf 'tc-session: %s\n' "$1" >&2
  printf '%s\n' 'tc-session: run: tc-session.sh --help' >&2
  exit 2
}

say() { printf 'tc-session: %s\n' "$*" >&2; }

# Session ids present on the endpoint, one per line, sorted.
endpoint_sessions() {
  local label found=
  for label in "${LABELS[@]}"; do
    found+="$(docker ps -a --filter "label=$label" --format "{{.Label \"$label\"}}")"$'\n' || return 1
    found+="$(docker network ls --filter "label=$label" --format "{{.Label \"$label\"}}")"$'\n' || return 1
    found+="$(docker volume ls --filter "label=$label" --format "{{.Label \"$label\"}}")"$'\n' || return 1
  done
  printf '%s' "$found" | { grep -E "$ID_RE" || true; } | env LC_ALL=C sort -u
}

# Logged session ids, one per line, sorted. Refuses a malformed line rather
# than guessing which part of it is an id.
logged_sessions() {
  [ -f "$log" ] || return 0
  (
    status=0
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in ''|'#'*) continue ;; esac
      id="${line%%[[:space:]]*}"
      if [[ "$id" =~ $ID_RE ]]; then
        printf '%s\n' "$id"
      else
        say "ignoring malformed log line: $line"
        status=1
      fi
    done < "$log"
    exit "$status"
  ) | env LC_ALL=C sort -u
}

# remove_owned KIND ID: KIND is container, network or volume.
remove_owned() {
  local kind="$1" id="$2" label list inspect labels remove objs obj actual err failed=0
  case "$kind" in
    container) list=(ps -aq --no-trunc); inspect=(inspect --type container); labels=.Config.Labels; remove=(rm -f -v) ;;
    network) list=(network ls -q --no-trunc); inspect=(network inspect); labels=.Labels; remove=(network rm) ;;
    volume) list=(volume ls -q); inspect=(volume inspect); labels=.Labels; remove=(volume rm) ;;
  esac
  for label in "${LABELS[@]}"; do
    objs="$(docker "${list[@]}" --filter "label=$label=$id")" || {
      say "could not list $kind objects of session $id"
      failed=1
      continue
    }
    while IFS= read -r obj <&4; do
      [ -n "$obj" ] || continue
      actual="$(docker "${inspect[@]}" --format "{{with $labels}}{{index . \"$label\"}}{{end}}" -- "$obj" 2>/dev/null)" || actual=
      if [ "$actual" != "$id" ]; then
        say "left $kind $obj alone: its $label is '$actual', not $id"
        continue
      fi
      if err="$(docker "${remove[@]}" -- "$obj" 2>&1 >/dev/null)"; then
        say "removed $kind $obj (session $id)"
      elif gone_soon "$obj" "${list[@]}" --filter "label=$label=$id"; then
        say "$kind $obj (session $id) was removed by someone else (Ryuk)"
      else
        say "could not remove $kind $obj (session $id): $err"
        failed=1
      fi
    done 4<<< "$objs"
  done
  return "$failed"
}

# gone_soon OBJ LIST-ARGS...: OBJ leaves the listing within 5 s. A listing that
# fails proves nothing, so it counts as still there.
gone_soon() {
  local obj="$1" i listed
  shift
  for i in 1 2 3 4 5 6 7 8 9 10; do
    listed="$(docker "$@")" || return 1
    printf '%s\n' "$listed" | grep -Fxq -- "$obj" || return 0
    [ "$i" = 10 ] || sleep 0.5
  done
  return 1
}

cleanup_logged() {
  local id ids failed=0
  ids="$(logged_sessions)" || failed=1
  for id in $ids; do
    # Containers first: a network or volume still in use cannot be removed.
    remove_owned container "$id" || failed=1
    remove_owned network "$id" || failed=1
    remove_owned volume "$id" || failed=1
  done
  return "$failed"
}

require_endpoint() {
  [ -n "${DOCKER_HOST:-}" ] && return 0
  say 'DOCKER_HOST is unset; choose the endpoint explicitly (docker-endpoint.sh --context NAME -- ...)'
  exit 78
}

mode="${1-}"
[ "$#" -gt 0 ] && shift
case "$mode" in
  -h|--help) usage; exit 0 ;;
  run|record|cleanup|list) ;;
  '') usage_error 'a mode is required: run, record, cleanup or list' ;;
  *) usage_error "unknown mode: $mode" ;;
esac

log=
if [ "$mode" != list ]; then
  case "${1-}" in
    --log) [ "$#" -ge 2 ] && [ -n "$2" ] || usage_error '--log requires a file'; log="$2"; shift 2 ;;
    --log=?*) log="${1#--log=}"; shift ;;
    *) usage_error "$mode requires --log FILE" ;;
  esac
  case "$log" in /*) ;; *) log="$PWD/$log" ;; esac
fi
case "$mode" in
  run) [ "${1-}" = -- ] || usage_error 'run needs -- before the command'; shift
       [ "$#" -gt 0 ] || usage_error 'a command is required after --' ;;
  record) [ "$#" -gt 0 ] || usage_error 'record needs at least one container id' ;;
  *) [ "$#" -eq 0 ] || usage_error "$mode takes no further arguments" ;;
esac
require_endpoint

case "$mode" in
  list) endpoint_sessions ;;
  record)
    for container in "$@"; do
      id=
      for label in "${LABELS[@]}"; do
        # A container without labels has nil .Config.Labels, which index alone rejects.
        [ -n "$id" ] || id="$(docker inspect --type container --format "{{with .Config.Labels}}{{index . \"$label\"}}{{end}}" -- "$container")" || id=
      done
      [[ "$id" =~ $ID_RE ]] || { say "container $container has no Testcontainers session id"; exit 1; }
      printf '%s\t%s\t%s\n' "$id" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$container" >> "$log"
      say "recorded session $id (container $container)"
    done
    ;;
  cleanup) cleanup_logged ;;
  run)
    : >> "$log"
    before="$(endpoint_sessions)" || { say "cannot list sessions on $DOCKER_HOST"; exit 1; }
    # An interrupt ends the command, not this cleanup; its status is kept.
    signal=
    trap 'signal=129' HUP
    trap 'signal=130' INT
    trap 'signal=143' TERM
    status=0
    TRELLIS_TC_SESSION_LOG="$log" "$@" || status=$?
    own="$(logged_sessions)" || true
    for id in $(env LC_ALL=C comm -13 <(printf '%s\n' "$before") <(endpoint_sessions)); do
      if printf '%s\n' "$own" | grep -Fxq -- "$id"; then
        say "session $id: recorded by this run"
      else
        say "session $id: appeared during the run but was not recorded; left alone"
      fi
    done
    if ! cleanup_logged && [ "$status" -eq 0 ]; then status=1; fi
    exit "${signal:-$status}"
    ;;
esac
