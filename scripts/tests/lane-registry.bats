#!/usr/bin/env bats
# Lane registry: owner orders on lanes and report-first, own-lanes-only reaping.

REPO_ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
REGISTRY="$REPO_ROOT/scripts/lane-registry.py"

setup() {
  SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/lane-registry.XXXXXX")"
  SANDBOX="$(CDPATH='' cd "$SANDBOX" && pwd -P)"
  export TRELLIS_HOME="$SANDBOX/trellis" FAKE="$SANDBOX/hc"
  export TRELLIS_HC_BIN="$FAKE/hc" TRELLIS_LANE_NOW=1800000000
  unset HC_TERMINAL_ID
  mkdir -p "$TRELLIS_HOME" "$FAKE/get"
  : > "$FAKE/calls.log"
  # A stand-in for hc: ls and get serve fixture JSON, every mutation is logged.
  # A terminal listed in $FAKE/wakes reports "working" from its second get on.
  # From the second ls on, $FAKE/ls2.json (when present) replaces the listing.
  # rm drops a terminal; kill finishes it and, as hc does for die_with_parent
  # children, every terminal below it.
  cat > "$FAKE/hc" <<'SH'
#!/usr/bin/env bash
set -eu
[ -e "$FAKE/fail" ] && { echo "hc server unreachable" >&2; exit 1; }
cmd="$1"; shift
case "$cmd" in
  ls)
    n=$(( $(cat "$FAKE/ls.count" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FAKE/ls.count"
    if [ "$n" -gt 1 ] && [ -e "$FAKE/ls2.json" ]; then mv "$FAKE/ls2.json" "$FAKE/ls.json"; fi
    cat "$FAKE/ls.json" ;;
  get)
    f="$FAKE/get/$(printf '%s' "$1" | tr / _).json"
    n="$FAKE/get/$(printf '%s' "$1" | tr / _).count"
    echo $(( $(cat "$n" 2>/dev/null || echo 0) + 1 )) > "$n"
    if grep -qx "$1" "$FAKE/wakes" 2>/dev/null && [ "$(cat "$n")" -gt 1 ]; then
      python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); d["status"]={"state":"working"}; print(json.dumps(d))' "$f"
    else
      cat "$f"
    fi ;;
  *)
    # Log the mutation without the trailing --json the registry always passes.
    line="$cmd"
    for a in "$@"; do [ "$a" = --json ] || line="$line $a"; done
    echo "$line" >> "$FAKE/calls.log"
    case "$cmd" in rm|kill)
      python3 - "$FAKE" "$cmd" "$1" "$TRELLIS_LANE_NOW" <<'PY'
import json, os, sys
fake, cmd, addr, now = sys.argv[1:]
path = lambda a: f"{fake}/get/{a.replace('/', '_')}.json"
ls = json.load(open(f"{fake}/ls.json"))
if cmd == "rm":
    ls["terminals"] = [t for t in ls["terminals"] if t["address"] != addr]
    os.remove(path(addr))
else:
    terms = {t["address"]: json.load(open(path(t["address"]))) for t in ls["terminals"]}
    ended, grew = {addr}, True
    while grew:
        more = {a for a, t in terms.items() if t.get("parent") in ended} - ended
        ended |= more
        grew = bool(more)
    for a in ended:
        t = terms[a]
        t.update(state="finished", status=None, finished_ms=int(now) * 1000)
        open(path(a), "w").write(json.dumps(t))
    for t in ls["terminals"]:
        if t["address"] in ended:
            t["state"] = "finished"
open(f"{fake}/ls.json", "w").write(json.dumps(ls))
PY
    esac
    echo '{}' ;;
esac
SH
  chmod +x "$FAKE/hc"
}

teardown() {
  if [ -n "${SANDBOX:-}" ] && [ -d "$SANDBOX" ]; then rm -rf "$SANDBOX"; fi
}

# terminals ADDR:PARENT:STATE:STATUS:QUIET_MINUTES[:APEX_LABEL[:ORDER]] ...
# STATUS "-" means the program never reported one; QUIET is minutes since the
# status (or the exit, for a finished terminal) last changed.
terminals() {
  rm -f "$FAKE"/get/*.count "$FAKE/ls.count"
  python3 - "$FAKE" "$TRELLIS_LANE_NOW" "$@" <<'PY'
import json, sys
fake, now, specs = sys.argv[1], int(sys.argv[2]), sys.argv[3:]
listing = []
for spec in specs:
    addr, parent, state, status, quiet, *rest = spec.split(":")
    labels = {"where": "x / 1"}
    if rest and rest[0]:
        labels["trellis.apex"] = rest[0]
    if len(rest) > 1:
        labels["trellis.order"] = rest[1]
    at = (now - int(quiet) * 60) * 1000
    t = {"address": addr, "parent": parent or None, "state": state, "labels": labels,
         "status": None if status == "-" or state == "finished" else {"app": "x", "state": status},
         "status_ms": None if status == "-" else at, "finished_ms": at if state == "finished" else None}
    listing.append({"address": addr, "state": state})
    open(f"{fake}/get/{addr.replace('/', '_')}.json", "w").write(json.dumps(t))
open(f"{fake}/ls.json", "w").write(json.dumps({"terminals": listing}))
PY
}

lanes() {
  run python3 -I -B "$REGISTRY" "$@"
}

plan_of() {
  printf '%s' "$output" | jq -r '.plan | join(" ")'
}

action_of() {
  printf '%s' "$output" | jq -r --arg l "$1" '.lanes[] | select(.lane == $l) | .action'
}

@test "dry run plans only the apex's idle and finished lanes and changes nothing" {
  terminals t1:t0:live:working:90 \
    t2:t1:live:done:45:t1:order-8 \
    t3:t1:finished:-:5:t1:order-8 \
    t4:t1:live:done:45:apex-b:order-9 \
    t5:t1:live:blocked:300:t1:order-8 \
    t6:t1:live:done:10:t1:order-8 \
    t7:t1:live:-:600 \
    t8:t1:live:working:600:t1:order-8 \
    lap/t9:t1:live:idle:120
  lanes reap --apex t1 --json
  [ "$status" -eq 0 ]
  [ "$(plan_of)" = "lap/t9 t2 t3" ]
  [ ! -s "$FAKE/calls.log" ]
  [ "$(action_of t4)" = "none (other apex)" ]
  [ "$(action_of t5)" = keep ]
  [ "$(action_of t6)" = keep ]
  [ "$(action_of t7)" = keep ]
  [ "$(action_of t8)" = keep ]
  printf '%s' "$output" | jq -e '.lanes[] | select(.lane == "t1") | .mine == false' >/dev/null
  printf '%s' "$output" | jq -e '.applied == false and .reaped == []' >/dev/null
}

@test "apply kills then removes idle own lanes, removes finished ones, and leaves every other lane alone" {
  terminals t1:t0:live:working:90 \
    t2:t1:live:done:45:t1:order-8 \
    t3:t1:finished:-:5:t1:order-8 \
    t4:t1:live:done:45:apex-b:order-9 \
    t5:t1:live:blocked:300:t1:order-8 \
    t6:t1:live:done:10:t1:order-8 \
    t7:t1:live:-:600 \
    t8:t1:live:working:600:t1:order-8
  lanes reap --apex t1 --apply
  [ "$status" -eq 0 ]
  [ "$(cat "$FAKE/calls.log")" = "$(printf 'kill t2\nrm t2\nrm t3')" ]
  [[ "$output" == *"reaped: t2, t3"* ]] || false
}

@test "another apex's lanes are never reaped, even when this apex is their hc parent" {
  terminals t1:t0:live:working:0 t4:t1:live:done:600:apex-b:order-9 t5:t1:finished:-:600:apex-b:order-9
  lanes reap --apex t1 --apply --json
  [ "$status" -eq 0 ]
  [ ! -s "$FAKE/calls.log" ]
  lanes reap --apex apex-b --apply --json
  [ "$status" -eq 0 ]
  [ "$(cat "$FAKE/calls.log")" = "$(printf 'kill t4\nrm t4\nrm t5')" ]
}

@test "an unlabelled lane belongs to its hc parent and the apex never reaps itself" {
  terminals t0:-:live:working:0 t1:t0:live:done:600 t2:t1:live:done:600
  lanes reap --apex t1 --apply --json
  [ "$status" -eq 0 ]
  [ "$(cat "$FAKE/calls.log")" = "$(printf 'kill t2\nrm t2')" ]
  printf '%s' "$output" | jq -e '.lanes[] | select(.lane == "t1") | .mine == false' >/dev/null
  printf '%s' "$output" | jq -e '.lanes[] | select(.lane == "t0") | .mine == false' >/dev/null
}

@test "an idle lane with a working descendant is kept" {
  terminals t1:t0:live:working:0 t2:t1:live:done:600:t1:order-8 t3:t2:live:working:0:t2:order-8
  lanes reap --apex t1 --apply --json
  [ "$status" -eq 0 ]
  [ "$(action_of t2)" = keep ]
  printf '%s' "$output" | jq -e '.lanes[] | select(.lane == "t2") | .activity == "idle-parent"' >/dev/null
  [ ! -s "$FAKE/calls.log" ]
}

@test "the idle threshold is the boundary between settling and idle" {
  terminals t1:t0:live:working:0 t2:t1:live:done:29:t1:o t3:t1:live:done:30:t1:o
  lanes reap --apex t1 --idle-minutes 30 --json
  [ "$(plan_of)" = t3 ]
  lanes reap --apex t1 --idle-minutes 20 --json
  [ "$(plan_of)" = "t2 t3" ]
}

@test "a lane that wakes between plan and apply is left alone" {
  terminals t1:t0:live:working:0 t2:t1:live:done:600:t1:o t3:t1:live:done:600:t1:o
  echo t2 > "$FAKE/wakes"
  lanes reap --apex t1 --apply
  [ "$status" -eq 0 ]
  [ "$(cat "$FAKE/calls.log")" = "$(printf 'kill t3\nrm t3')" ]
  [[ "$output" == *"not reaped t2: changed since the plan"* ]] || false
}

@test "an unreachable hc fails closed with no action" {
  terminals t1:t0:live:working:0 t2:t1:live:done:600:t1:o
  touch "$FAKE/fail"
  lanes reap --apex t1 --apply
  [ "$status" -eq 2 ]
  [[ "$output" == *"hc server unreachable"* ]] || false
  [ ! -s "$FAKE/calls.log" ]
}

@test "lanes without an order are flagged unsanctioned" {
  terminals t0:-:live:working:0 t1:t0:live:working:0 t2:t1:live:working:0 t3:t1:live:working:0:t1:order-8
  lanes report --apex t1 --json
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '[.lanes[] | select(.unsanctioned) | .lane] == ["t0", "t1", "t2"]' >/dev/null
  lanes report --apex t1
  [[ "$output" == *"t2 "*"UNSANCTIONED"* ]] || false
  [[ "$output" != *"t3 "*"UNSANCTIONED"* ]] || false
}

@test "register labels an hc lane with its order and apex" {
  lanes register --kind hc --lane t9 --order order-8 --apex t1
  [ "$status" -eq 0 ]
  [ "$(cat "$FAKE/calls.log")" = "label t9 trellis.order=order-8 trellis.apex=t1" ]
  lanes register --kind hc --lane t9 --order "  " --apex t1
  [ "$status" -eq 2 ]
}

@test "registry lanes go stale, are reported for TaskStop, and reap never changes them" {
  terminals t1:t0:live:working:0
  lanes register --kind subagent --lane reviewer-a --order order-8 --apex t1
  [ "$status" -eq 0 ]
  lanes register --kind workflow --lane sweep-b --order order-9 --apex apex-b
  [ "$(stat -c %a "$TRELLIS_HOME/state/lane-registry.jsonl" 2>/dev/null || stat -f %Lp "$TRELLIS_HOME/state/lane-registry.jsonl")" = 600 ]
  lanes report --apex t1 --json
  printf '%s' "$output" | jq -e '.lanes[] | select(.lane == "reviewer-a") | .activity == "open" and .action == "keep" and .order == "order-8"' >/dev/null
  export TRELLIS_LANE_NOW=$((TRELLIS_LANE_NOW + 31 * 60))
  before="$(cat "$TRELLIS_HOME/state/lane-registry.jsonl")"
  lanes reap --apex t1 --apply --json
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.lanes[] | select(.lane == "reviewer-a") | .activity == "stale" and (.action | startswith("TaskStop"))' >/dev/null
  printf '%s' "$output" | jq -e '.lanes[] | select(.lane == "sweep-b") | .action == "none (other apex)"' >/dev/null
  [ "$(cat "$TRELLIS_HOME/state/lane-registry.jsonl")" = "$before" ]
  [ ! -s "$FAKE/calls.log" ]
  # Registering again refreshes last-seen.
  lanes register --kind subagent --lane reviewer-a --order order-8 --apex t1
  lanes report --apex t1 --json
  printf '%s' "$output" | jq -e '.lanes[] | select(.lane == "reviewer-a") | .activity == "open"' >/dev/null
}

@test "end closes only the caller's own open registry lane" {
  terminals t1:t0:live:working:0
  lanes register --kind subagent --lane reviewer-a --order order-8 --apex t1
  lanes end --lane reviewer-a --apex apex-b
  [ "$status" -eq 2 ]
  lanes end --lane reviewer-a --apex t1
  [ "$status" -eq 0 ]
  lanes report --apex t1 --json
  printf '%s' "$output" | jq -e '[.lanes[] | select(.lane == "reviewer-a")] == []' >/dev/null
  lanes end --lane reviewer-a --apex t1
  [ "$status" -eq 2 ]
}

@test "the apex defaults to HC_TERMINAL_ID and is required without it" {
  terminals t1:t0:live:working:0 t2:t1:finished:-:5:t1:o
  lanes reap --json
  [ "$status" -eq 2 ]
  HC_TERMINAL_ID=t1 run python3 -I -B "$REGISTRY" reap --json
  [ "$status" -eq 0 ]
  [ "$(plan_of)" = t2 ]
}

@test "an idle lane whose live child belongs to another apex is kept" {
  terminals t1:t0:live:working:0 t2:t1:live:done:600:t1:o t3:t2:live:done:600:apex-b:o
  lanes reap --apex t1 --apply --json
  [ "$status" -eq 0 ]
  [ "$(action_of t2)" = keep ]
  [ "$(action_of t3)" = "none (other apex)" ]
  printf '%s' "$output" | jq -e '.lanes[] | select(.lane == "t2") | .activity == "idle-parent"' >/dev/null
  [ ! -s "$FAKE/calls.log" ]
}

@test "apply reaps a child before its parent even when the child sorts first" {
  terminals t1:t0:live:working:0 t9:t1:live:done:600:t1:o t10:t9:finished:-:5:t1:o
  lanes reap --apex t1 --apply --json
  [ "$status" -eq 0 ]
  [ "$(plan_of)" = "t10 t9" ]
  [ "$(cat "$FAKE/calls.log")" = "$(printf 'rm t10\nkill t9\nrm t9')" ]
  printf '%s' "$output" | jq -e '.reaped == ["t10", "t9"] and .failed == []' >/dev/null
}

@test "apply reaps an idle child before killing its idle parent would end it" {
  terminals t1:t0:live:working:0 t2:t1:live:done:600:t1:o t3:t2:live:done:600:t1:o
  lanes reap --apex t1 --apply --json
  [ "$status" -eq 0 ]
  [ "$(cat "$FAKE/calls.log")" = "$(printf 'kill t3\nrm t3\nkill t2\nrm t2')" ]
  printf '%s' "$output" | jq -e '.reaped == ["t3", "t2"] and .failed == []' >/dev/null
}

@test "a working child spawned between plan and apply keeps its parent" {
  terminals t1:t0:live:working:0 t2:t1:live:done:600:t1:o t5:t2:live:working:0:t1:o
  cp "$FAKE/ls.json" "$FAKE/ls2.json"
  printf '{"terminals": [{"address": "t1", "state": "live"}, {"address": "t2", "state": "live"}]}' > "$FAKE/ls.json"
  lanes reap --apex t1 --apply --json
  [ "$status" -eq 0 ]
  [ "$(plan_of)" = t2 ]
  [ ! -s "$FAKE/calls.log" ]
  printf '%s' "$output" | jq -e '.reaped == [] and .failed[0].lane == "t2"' >/dev/null
}

@test "an errored lane needs attention and is kept" {
  terminals t1:t0:live:working:0 t2:t1:live:error:600:t1:o
  lanes reap --apex t1 --apply --json
  [ "$status" -eq 0 ]
  printf '%s' "$output" | jq -e '.lanes[] | select(.lane == "t2") | .activity == "attention" and .action == "keep"' >/dev/null
  [ ! -s "$FAKE/calls.log" ]
}

@test "a negative --idle-minutes is a usage error" {
  terminals t1:t0:live:working:0 t2:t1:live:done:0:t1:o
  lanes reap --apex t1 --idle-minutes -1 --apply
  [ "$status" -eq 2 ]
  [[ "$output" == *"--idle-minutes must not be negative"* ]] || false
  [ ! -s "$FAKE/calls.log" ]
}

@test "a corrupt registry line fails closed with exit 2, not a traceback" {
  terminals t1:t0:live:working:0
  lanes register --kind subagent --lane reviewer-a --order order-8 --apex t1
  printf '{not json\n' >> "$TRELLIS_HOME/state/lane-registry.jsonl"
  lanes report --apex t1
  [ "$status" -eq 2 ]
  [[ "$output" == *"corrupt registry line"* ]] || false
  [[ "$output" != *"Traceback"* ]] || false
  printf '{"event": "register"}\n' > "$TRELLIS_HOME/state/lane-registry.jsonl"
  lanes end --lane reviewer-a --apex t1
  [ "$status" -eq 2 ]
  [[ "$output" == *"corrupt registry line"* ]] || false
}
