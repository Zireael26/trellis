# Fake docker CLI for docker-endpoint.bats and tc-session.bats.
#
# State lives under $FAKE_DOCKER_STATE:
#   c/<id>          a container; each line is a label "key=value"
#   n/<id>          a network, same format
#   v/<id>          a volume, same format
#   contexts/<name> the endpoint host of a docker context
#   calls           one line per invocation (argv joined by spaces)
#   removed         one line per removed object: "container <id>", "network <id>" or "volume <id>"
# FAKE_DOCKER_IGNORE_FILTER=1 makes "ps -q" and "network ls -q" return every
# object whatever --filter says, so a caller that trusts the filter without
# re-reading the label removes the wrong objects.
# FAKE_DOCKER_RM_FAIL=1 makes every removal fail.
# FAKE_DOCKER_RM_RACE=gone makes a removal lose a race with Ryuk: the object is
# gone and the call fails. FAKE_DOCKER_RM_RACE=progress makes it fail while
# Ryuk's removal is still in progress; the object goes before the next listing.
# An object with no labels at all has nil labels, so a bare {{index .Labels ...}}
# fails as it does on a real daemon; {{with ...}} guards it.

install_fake_docker() {
  mkdir -p "$1" "$FAKE_DOCKER_STATE/c" "$FAKE_DOCKER_STATE/n" "$FAKE_DOCKER_STATE/v" "$FAKE_DOCKER_STATE/contexts" "$FAKE_DOCKER_STATE/pending"
  cat > "$1/docker" <<'FAKE'
#!/usr/bin/env bash
set -u
state="${FAKE_DOCKER_STATE:?}"
printf '%s\n' "$*" >> "$state/calls"
label_of() { sed -n "s/^$2=//p" "$1" | head -n 1; }
# Print ids in DIR matching the --filter value (label=K or label=K=V).
matching() {
  local dir="$1" filter="$2" f key value
  for f in "$dir"/*; do
    [ -e "$f" ] || continue
    if [ "${FAKE_DOCKER_IGNORE_FILTER:-0}" != 1 ] && [ -n "$filter" ]; then
      key="${filter#label=}"
      case "$key" in
        *=*) value="${key#*=}"; key="${key%%=*}"; [ "$(label_of "$f" "$key")" = "$value" ] || continue ;;
        *) grep -q "^$key=" "$f" || continue ;;
      esac
    fi
    printf '%s\n' "${f##*/}"
  done
}
# list DIR ARGS...: "ps"/"network ls" with -q or --format {{.Label "K"}}.
list() {
  local dir="$1" filter= format= quiet=0 id key p
  shift
  # Removals Ryuk had in progress have finished.
  for p in "$state"/pending/*; do
    [ -e "$p" ] || continue
    rm -f "$(cat "$p")" "$p"
  done
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --filter) filter="$2"; shift 2 ;;
      --format) format="$2"; shift 2 ;;
      -q|-aq) quiet=1; shift ;;
      *) shift ;;
    esac
  done
  for id in $(matching "$dir" "$filter"); do
    if [ "$quiet" = 1 ]; then printf '%s\n' "$id"; continue; fi
    key="$(printf '%s' "$format" | sed -n 's/.*Label "\([^"]*\)".*/\1/p')"
    label_of "$dir/$id" "$key"
  done
}
# inspect DIR ARGS...: --format {{index .X "K"}} ID
inspect() {
  local dir="$1" format= id= key
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --format) format="$2"; shift 2 ;;
      --type) shift 2 ;;
      --) shift ;;
      *) id="$1"; shift ;;
    esac
  done
  [ -f "$dir/$id" ] || { echo "Error: No such object: $id" >&2; exit 1; }
  if ! grep -q . "$dir/$id" && [[ "$format" != *"{{with "* ]]; then
    echo 'template: :1:2: executing "" at <index .Labels>: error calling index: index of untyped nil' >&2
    exit 1
  fi
  key="$(printf '%s' "$format" | sed -n 's/.*index [^ ]* "\([^"]*\)".*/\1/p')"
  label_of "$dir/$id" "$key"
}
remove() {
  local kind="$1" dir="$2" id
  shift 2
  for id in "$@"; do
    case "$id" in -*) continue ;; esac
    [ "${FAKE_DOCKER_RM_FAIL:-0}" != 1 ] || { echo "Error: cannot remove $id" >&2; exit 1; }
    case "${FAKE_DOCKER_RM_RACE:-}" in
      gone) rm -f "$dir/$id"; echo "Error response from daemon: No such $kind: $id" >&2; exit 1 ;;
      progress) printf '%s\n' "$dir/$id" > "$state/pending/$kind-$id"
                echo "Error response from daemon: removal of $kind $id is already in progress" >&2; exit 1 ;;
    esac
    [ -f "$dir/$id" ] || { echo "Error: No such object: $id" >&2; exit 1; }
    rm -f "$dir/$id"
    printf '%s %s\n' "$kind" "$id" >> "$state/removed"
    printf '%s\n' "$id"
  done
}
case "$1 ${2-}" in
  "ps "*) shift; list "$state/c" "$@" ;;
  "inspect "*) shift; inspect "$state/c" "$@" ;;
  "rm "*) shift; remove container "$state/c" "$@" ;;
  "network ls") shift 2; list "$state/n" "$@" ;;
  "network inspect") shift 2; inspect "$state/n" "$@" ;;
  "network rm") shift 2; remove network "$state/n" "$@" ;;
  "volume ls") shift 2; list "$state/v" "$@" ;;
  "volume inspect") shift 2; inspect "$state/v" "$@" ;;
  "volume rm") shift 2; remove volume "$state/v" "$@" ;;
  "context inspect")
    name="${*: -1}"
    [ -f "$state/contexts/$name" ] || { echo "context \"$name\" does not exist" >&2; exit 1; }
    cat "$state/contexts/$name" ;;
  *) echo "fake docker: unsupported: $*" >&2; exit 64 ;;
esac
FAKE
  chmod 755 "$1/docker"
}

# add_object c|n|v ID [key=value...]; with no labels the object's labels are nil.
add_object() {
  local kind="$1" id="$2"
  shift 2
  if [ "$#" -eq 0 ]; then : > "$FAKE_DOCKER_STATE/$kind/$id"; return; fi
  printf '%s\n' "$@" > "$FAKE_DOCKER_STATE/$kind/$id"
}
