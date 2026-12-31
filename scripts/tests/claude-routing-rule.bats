#!/usr/bin/env bats
# Claude-family routing rule (owner go-ahead 2026-12-07) and its SessionStart
# roster digest. roles.json claude_roles.routing is the single source;
# model-routing.md renders it and session-context-core.sh carries a generated
# digest of it.

bats_require_minimum_version 1.5.0

REPO_ROOT="$(git -C "$BATS_TEST_DIRNAME/../.." rev-parse --show-toplevel)"
ROLES="$REPO_ROOT/core-rules/skills/herdr-foreman/roles.json"
DIGEST="$REPO_ROOT/scripts/roster-digest.py"
CORE="$REPO_ROOT/core-rules/hooks/lib/session-context-core.sh"

setup() {
  export TRELLIS_HOME="$BATS_TEST_TMPDIR/trellis-home"
  PROJECT_DIR="$BATS_TEST_TMPDIR/project"
  mkdir -p "$PROJECT_DIR"
  git -C "$PROJECT_DIR" init -q
  git -C "$PROJECT_DIR" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
}

_session_ctx() {
  printf '%s' '{"source":"startup"}' | CLAUDE_PROJECT_DIR="$PROJECT_DIR" CODEX_PROJECT_DIR="$PROJECT_DIR" \
    TRELLIS_ROOT="$REPO_ROOT" bash "$1" | jq -r '.hookSpecificOutput.additionalContext // ""'
}

@test "routing rows are the owner rule: consequential Opus high, routine Opus medium, Haiku xhigh, Sonnet high" {
  run jq -r '.claude_roles.routing.rows[] | [.id, .model, .effort, (.escalate_to // "-"), (.max_context_tokens // "-" | tostring)] | join(" ")' "$ROLES"
  [ "$status" -eq 0 ]
  [ "$output" = "consequential opus high - -
routine opus medium high -
mechanical haiku xhigh max 100000
latency sonnet high - -" ] || { echo "$output"; false; }
}

@test "Opus and Fable are capped at high and no row or escalation exceeds the cap" {
  run jq -r '.claude_roles.routing.effort_cap | to_entries[] | "\(.key)=\(.value)"' "$ROLES"
  [ "$output" = "opus=high
fable=high" ] || { echo "$output"; false; }
  # No xhigh or max anywhere for a capped model (owner ruling L4: no xhigh).
  run jq -r '.claude_roles.routing as $r | $r.rows[] | select($r.effort_cap[.model]) | [.effort, (.escalate_to // empty)][] | select(. == "xhigh" or . == "max")' "$ROLES"
  [ "$status" -eq 0 ]
  [ -z "$output" ] || { echo "capped model above high: $output"; false; }
}

@test "the routing cap agrees with the resolver's EFFORT_CAPS for Opus and Fable" {
  # Import the resolver rather than grep it, so a reformatted or reordered
  # EFFORT_CAPS still has to allow exactly the levels up to each routing cap.
  # -I ignores PYTHONDONTWRITEBYTECODE, so -B is required to avoid leaving
  # __pycache__ in the source tree.
  run python3 -I -B - "$REPO_ROOT/core-rules/skills/herdr-foreman/scripts/resolve-roles.py" "$ROLES" <<'PY'
import importlib.util, json, os, sys
sys.path.insert(0, os.path.dirname(sys.argv[1]))
spec = importlib.util.spec_from_file_location("resolve_roles", sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
caps = dict(module.EFFORT_CAPS)
order = ["low", "medium", "high", "xhigh", "max"]
cap = json.load(open(sys.argv[2], encoding="utf-8"))["claude_roles"]["routing"]["effort_cap"]
for model, level in sorted(cap.items()):
    allowed = caps[f"claude-{model}-"]
    if allowed != set(order[:order.index(level) + 1]):
        sys.exit(f"{model}: resolver allows {sorted(allowed)}, routing caps at {level}")
print(" ".join(f"{m}={l}" for m, l in sorted(cap.items())))
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ "$output" = "fable=high opus=high" ] || { echo "$output"; false; }
  [ ! -e "$REPO_ROOT/core-rules/skills/herdr-foreman/scripts/__pycache__" ] || {
    echo "unexpected bytecode written under core-rules/skills/herdr-foreman/scripts/__pycache__"
    false
  }
}

@test "parent doctrine gives each Claude model the routing rule's effort" {
  run python3 -I - "$ROLES" "$REPO_ROOT/core-rules/references/model-prompting-deltas.md" "$REPO_ROOT/core-rules/AGENTS.md" "$REPO_ROOT/core-rules/references/root-detail.md" <<'PY'
import json, re, sys
routing = json.load(open(sys.argv[1], encoding="utf-8"))["claude_roles"]["routing"]
efforts = {row["model"]: row["effort"] for row in reversed(routing["rows"])}
cap = routing["effort_cap"]
cells = {}
for line in open(sys.argv[2], encoding="utf-8"):
    m = re.match(r"\| \*\*Claude (Opus|Fable|Sonnet|Haiku)\b", line)
    if m:
        cells[m.group(1).lower()] = line.split(" | ")[2]
bad = []
for model in ("opus", "fable"):
    sentences = re.split(r"(?<=[.;])\s+", cells[model])
    # The cap is stated, at the routing rule's level.
    if not any("cap" in s and f"`{cap[model]}`" in s for s in sentences):
        bad.append(f"{model}: no sentence states the {cap[model]} cap")
    # Above the cap only as a prohibition or as a comparison with older models.
    for sentence in sentences:
        if re.search(r"`(xhigh|max)`", sentence) and not re.search(r"never|does not run|exceed", sentence):
            bad.append(f"{model}: {sentence}")
for model in ("sonnet", "haiku"):
    first = re.search(r"`(low|medium|high|xhigh|max)`", cells[model]).group(1)
    if first != efforts[model]:
        bad.append(f"{model}: leads with {first}, routing says {efforts[model]}")
agents = open(sys.argv[3], encoding="utf-8").read()
detail = open(sys.argv[4], encoding="utf-8").read()
if "/effort xhigh" in agents + detail:
    bad.append("parent rules: /effort xhigh is back")
# The escalation rule moved to the on-demand detail in 1.7.0 (PROMPT-v2).
if "`high` for Opus and Fable" not in detail:
    bad.append("root-detail.md: the escalation rule does not cap Opus and Fable at high")
print("\n".join(bad) or "ok")
PY
  [ "$output" = "ok" ] || { echo "$output"; false; }
}

@test "Sonnet xhigh and max are never-for-cost and no row uses them" {
  run jq -r '.claude_roles.routing.never_for_cost[] | "\(.model) \(.effort)"' "$ROLES"
  [ "$output" = "sonnet xhigh
sonnet max" ] || { echo "$output"; false; }
  run jq -r '.claude_roles.routing as $r | $r.rows[] | . as $row | $r.never_for_cost[] | select(.model == $row.model and .effort == $row.effort) | .model' "$ROLES"
  [ -z "$output" ] || { echo "row uses a never-for-cost pair: $output"; false; }
}

@test "model-routing.md renders the routing rows row for row" {
  run python3 - "$ROLES" "$REPO_ROOT/core-rules/references/model-routing.md" <<'PY'
import json, sys
rows = json.load(open(sys.argv[1]))["claude_roles"]["routing"]["rows"]
doc = open(sys.argv[2], encoding="utf-8").read()
section = doc.split("## Claude-family routing rule", 1)[1].split("\n## ", 1)[0]
table = [l for l in section.splitlines() if l.startswith("| ") and not l.startswith("| Work ")]
got = [[c.strip() for c in l.strip("|").split("|")] for l in table]
want = [[r["work"], r["model"], r["effort"], r.get("escalate_to", "—"),
         str(r["max_context_tokens"]) if "max_context_tokens" in r else "—"] for r in rows]
if got != want:
    print("doc:", got); print("roles:", want); sys.exit(1)
PY
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "the generated digest block in session-context-core.sh is current" {
  run python3 "$DIGEST" --check
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "a roster change makes the digest stale until it is regenerated" {
  jq '.claude_roles.routing.rows[0].effort = "medium"' "$ROLES" > "$BATS_TEST_TMPDIR/roles.json"
  cp "$CORE" "$BATS_TEST_TMPDIR/core.sh"
  run python3 "$DIGEST" --check --roles "$BATS_TEST_TMPDIR/roles.json" --core "$BATS_TEST_TMPDIR/core.sh"
  [ "$status" -eq 1 ]
  [[ "$output" == *"stale"* ]] || false
  run python3 "$DIGEST" --write --roles "$BATS_TEST_TMPDIR/roles.json" --core "$BATS_TEST_TMPDIR/core.sh"
  [ "$status" -eq 0 ]
  grep -qF 'consequential opus medium' "$BATS_TEST_TMPDIR/core.sh"
  run python3 "$DIGEST" --check --roles "$BATS_TEST_TMPDIR/roles.json" --core "$BATS_TEST_TMPDIR/core.sh"
  [ "$status" -eq 0 ]
}

@test "the digest carries no pi heads line (owner ruling 4e, 2026-12-07)" {
  run python3 "$DIGEST"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" != *"pi heads"* ]] || { echo "$output"; false; }
  [[ "$output" == *"Claude: consequential opus high; routine opus medium, high if quality dips;"* ]] || { echo "$output"; false; }
}

@test "the generator refuses a digest over its byte cap" {
  jq '.claude_roles.routing.rows += [range(0; 12) | {"id": "padding_row_\(.)", "work": "x", "model": "opus", "effort": "medium"}]' "$ROLES" > "$BATS_TEST_TMPDIR/big.json"
  run python3 "$DIGEST" --roles "$BATS_TEST_TMPDIR/big.json"
  [ "$status" -eq 1 ]
  [[ "$output" == *"over the 700-byte cap"* ]] || { echo "$output"; false; }
}

@test "SessionStart uses a verified pointer and retains the caps without stale copies" {
  version="$(cat "$REPO_ROOT/core-rules/VERSION")"
  ctx="$(_session_ctx "$REPO_ROOT/core-rules/hooks/session-context.sh")"
  [[ "$ctx" == *"--- Roster (Trellis $version) ---"* ]] || { echo "$ctx"; false; }
  [[ "$ctx" != *"consequential opus high"* && "$ctx" != *"routine opus medium"* && "$ctx" == *"Caps: fable/opus never above high"* ]] || { echo "$ctx"; false; }
  [[ "$ctx" == *"/core-rules/references/model-roster.md"* ]] || { echo "$ctx"; false; }
  [[ "$ctx" != *"pi heads"* ]] || { echo "$ctx"; false; }
  section="$(printf '%s\n' "$ctx" | awk '/^--- Roster /{on=1} on&&/^$/{exit} on')"
  bytes="$(printf '%s\n' "$section" | LC_ALL=C wc -c | tr -d '[:space:]')"
  echo "roster digest bytes: $bytes"
  [ "$bytes" -le 700 ]
}

@test "Codex SessionStart (the pi and antigravity bundle twin) prints the same roster" {
  roster() { printf '%s\n' "$1" | awk '/^--- Roster /{on=1} on&&/^$/{exit} on'; }
  claude="$(roster "$(_session_ctx "$REPO_ROOT/core-rules/hooks/session-context.sh")")"
  codex="$(roster "$(_session_ctx "$REPO_ROOT/core-rules/codex/hooks/session-context.sh")")"
  [[ "$codex" == "--- Roster (Trellis $(cat "$REPO_ROOT/core-rules/VERSION")) ---"* ]] || { echo "$codex"; false; }
  [ "$codex" = "$claude" ] || { diff <(printf '%s\n' "$claude") <(printf '%s\n' "$codex"); false; }
}

@test "the digest states each cap level with its own models and refuses a malformed date" {
  # The latency row is dropped so the extra cap level fits the byte cap.
  jq '.claude_roles.routing.effort_cap = {opus: "high", sonnet: "medium"} | del(.claude_roles.routing.rows[3])' \
    "$ROLES" > "$BATS_TEST_TMPDIR/roles.json"
  run python3 "$DIGEST" --roles "$BATS_TEST_TMPDIR/roles.json"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"Caps: sonnet never above medium; opus never above high; never "* ]] || { echo "$output"; false; }
  jq '.claude_roles.routing.as_of = "2026-12-07%s"' "$ROLES" > "$BATS_TEST_TMPDIR/roles.json"
  run python3 "$DIGEST" --roles "$BATS_TEST_TMPDIR/roles.json"
  [ "$status" -ne 0 ] || { echo "accepted a malformed as_of: $output"; false; }
  [[ "$output" == *"as_of is not a YYYY-MM-DD date"* ]] || { echo "$output"; false; }
}

@test "the roster sits outside the 2000-byte cap: a long context-log keeps its full window" {
  # Legacy fallback requires the recorded branch to match this checkout.
  python3 -c 'import sys; print("# context log\n" + "x" * 5000 + "\n## Branch\n" + sys.argv[1])' "$(git -C "$PROJECT_DIR" rev-parse --abbrev-ref HEAD)" > "$PROJECT_DIR/context-log.md"
  for hook in core-rules/hooks/session-context.sh core-rules/codex/hooks/session-context.sh; do
    ctx="$(_session_ctx "$REPO_ROOT/$hook")"
    # The roster is the last block, after everything the cap governs.
    roster="$(printf '%s\n' "$ctx" | awk '/^--- Roster /{on=1} on&&/^$/{exit} on')"
    [ -n "$roster" ] || { echo "$ctx"; false; }
    [ "$(printf '%s\n' "$ctx" | awk 'NF{l=$0} END{print l}')" = "$(printf '%s\n' "$roster" | tail -n 1)" ] || { echo "$ctx"; false; }
    roster_bytes="$(printf '%s\n' "$roster" | LC_ALL=C wc -c | tr -d '[:space:]')"
    [ "$roster_bytes" -le 700 ] || { echo "roster=$roster_bytes"; false; }
    # The roster costs the capped context nothing, so the log window is whole.
    capped="$(printf '%s\n' "$ctx" | awk '/^--- Roster /{skip=1} skip{if (/^$/) skip=0; next} {print}' | LC_ALL=C wc -c | tr -d '[:space:]')"
    [ "$capped" -le 2001 ] || { echo "$hook capped=$capped"; false; }
    log="$(printf '%s\n' "$ctx" | awk '/^--- context-log\.md \(previous session\) ---$/{on=1; next} on&&(/^\.\.\.\[trimmed\]$/||/^--- /){exit} on' | tr -d '\n')"
    [ "${#log}" -ge 1199 ] || { echo "$hook log window=${#log}"; false; }
  done
}

@test "the version stamp is read only from a well-formed VERSION file" {
  mkdir -p "$BATS_TEST_TMPDIR/payload/core-rules" "$BATS_TEST_TMPDIR/payload/scripts/lib"
  printf '9.8.7\n' > "$BATS_TEST_TMPDIR/payload/core-rules/VERSION"
  run bash -c '. "$1"; _se_release_version "$2"' _ "$CORE" "$BATS_TEST_TMPDIR/payload/scripts/lib"
  [ "$output" = "9.8.7" ]
  printf '$(touch pwned)\n' > "$BATS_TEST_TMPDIR/payload/core-rules/VERSION"
  run bash -c '. "$1"; _se_release_version "$2"' _ "$CORE" "$BATS_TEST_TMPDIR/payload/scripts/lib"
  [ "$output" = "unknown" ]
  run bash -c '. "$1"; _se_release_version ""' _ "$CORE"
  [ "$output" = "unknown" ]
}

@test "the pi/antigravity native bundle carries core-rules/VERSION for the stamp" {
  rs="$REPO_ROOT/native/trellis-hooks/src/pi_lifecycle.rs"
  grep -qF '("core-rules/VERSION", include_bytes!("../../../core-rules/VERSION")),' "$rs"
  declared="$(sed -nE 's/^const LIBS: \[\(&str, &\[u8\]\); ([0-9]+)\] = \[$/\1/p' "$rs")"
  entries="$(awk '/^const LIBS:/{on=1; next} on&&/^\];/{exit} on&&/include_bytes!/{n++} END{print n}' "$rs")"
  [ -n "$declared" ] && [ "$declared" -eq "$entries" ] || { echo "declared=$declared entries=$entries"; false; }
}

@test "the pi/antigravity native bundle does not embed the orphan primer-index core" {
  rs="$REPO_ROOT/native/trellis-hooks/src/pi_lifecycle.rs"
  # Only the LIBS table embeds; the file's own unit test names the retired
  # core to assert it stays out.
  if awk '/^const LIBS:/{on=1; next} on&&/^\];/{exit} on' "$rs" | grep -qF 'inject-primer-index-core.sh'; then
    echo "pi_lifecycle.rs embeds inject-primer-index-core.sh, which no Pi/antigravity twin invokes"; false
  fi
  # 22 since 1.8.0 added resource-signals.sh (21 after spec 087 dropped spec-gate-core.sh and both autonomy.sh).
  declared="$(sed -nE 's/^const LIBS: \[\(&str, &\[u8\]\); ([0-9]+)\] = \[$/\1/p' "$rs")"
  [ "$declared" = "22" ] || { echo "declared=$declared (want 22)"; false; }
}

@test "SessionStart states the scratch rule: scratchpad or ~/scratch, never a new home directory" {
  ctx="$(_session_ctx "$REPO_ROOT/core-rules/hooks/session-context.sh")"
  [[ "$ctx" == *"Scratch: scratchpad or ~/scratch/<project>/<YYYYMMDD>-<topic>/, never a new ~/ dir."* ]] || { echo "$ctx"; false; }
}

@test "the scratch rule in gotchas-operational.md forbids new top-level home directories" {
  section="$(awk '/^## Scratch files and the home directory/{on=1; next} on&&/^## /{exit} on' "$REPO_ROOT/core-rules/references/gotchas-operational.md")"
  [[ "$section" == *'Never create a new top-level directory in the home folder'* ]] || { echo "$section"; false; }
  [[ "$section" == *'~/scratch/<project>/<YYYYMMDD>-<topic>/'* ]] || false
  [[ "$section" == *'session scratchpad'* ]] || false
  [[ "$section" == *'only the operator applies it'* ]] || false
}
