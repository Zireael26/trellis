#!/usr/bin/env bats
# check-review.sh (spec 087 W4, W8; SC-5, SC-6). The tier comes from changed
# paths alone; verdicts and owner approvals must name the exact head. gh is a
# stub serving raw JSON and applying the caller's --jq, so the script's own
# filters decide. Each rule has a control that passes when the rule's trigger
# is absent, so inverting a rule fails a test.

setup() {
  REAL_SCRIPTS="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/scripts"
  SKILL="$BATS_TEST_TMPDIR/skill"
  mkdir -p "$SKILL/scripts"
  cp -R "$REAL_SCRIPTS/lib" "$SKILL/scripts/lib"
  rm -f "$SKILL/scripts/lib/default-branch.sh"
  cp "$REAL_SCRIPTS/check-review.sh" "$SKILL/scripts/check-review.sh"
  SCRIPT="$SKILL/scripts/check-review.sh"

  PROJECT_DIR="$BATS_TEST_TMPDIR/project"
  git init -q -b main "$PROJECT_DIR"
  git -C "$PROJECT_DIR" config user.email test@example.com
  git -C "$PROJECT_DIR" config user.name test
  put README.md 'base'
  put db/migrations/001_init.sql 'create table t (id int);'
  put src/auth/session.ts 'export {}'
  commit 'chore: base'
  BASE="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  git -C "$PROJECT_DIR" switch -qc feature
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR"
  unset CODEX_PROJECT_DIR PG_MODE PROCESS_GATE_HIGH_RISK_PATHS

  BIN="$BATS_TEST_TMPDIR/bin"
  GH="$BATS_TEST_TMPDIR/gh"
  mkdir -p "$BIN" "$GH"
  printf '{"owner":{"login":"repo-owner","type":"User"},"nameWithOwner":"repo-owner/repo"}\n' > "$GH/repo.json"
  # Agents commit and post under the owner's login unless a test says otherwise.
  printf '{"author":{"login":"repo-owner"},"committer":{"login":"web-flow"}}\n' > "$GH/author.json"
  cat > "$BIN/gh" <<'SH'
#!/usr/bin/env bash
filter="" limit=30 args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  case "${args[i]}" in
    --jq|-q) filter="${args[i + 1]}" ;;
    --limit|-L) limit="${args[i + 1]}" ;;
  esac
done
case "$1 $2" in
  "repo view") json="$(cat "$GH/repo.json")" ;;
  "pr list") json="$(jq --argjson n "$limit" '.[:$n]' "$GH/prs.json")" ;;
  "pr view") json="$(cat "$GH/pr-$3.json")" || exit 1 ;;
  "api "repos/*/commits/*)
    sha="${2##*/}"
    if [ -f "$GH/author-$sha.json" ]; then json="$(cat "$GH/author-$sha.json")"; else json="$(cat "$GH/author.json")"; fi || exit 1 ;;
  "api "repos/*/collaborators/*/permission)
    login="${2%/permission}"; login="${login##*/}"
    if [ -f "$GH/perm-$login.json" ]; then json="$(cat "$GH/perm-$login.json")"
    elif [ "$login" = repo-owner ]; then json='{"permission":"admin"}'
    else json='{"permission":"write"}'; fi ;;
  "api "repos/*) json="$(cat "$GH/repo.json")" ;;
  *) exit 1 ;;
esac
if [ -n "$filter" ]; then printf '%s\n' "$json" | jq -r "$filter"; else printf '%s\n' "$json"; fi
SH
  chmod +x "$BIN/gh"
  export PATH="$BIN:$PATH" GH
}

put() {
  mkdir -p "$(dirname "$PROJECT_DIR/$1")"
  printf '%s\n' "$2" > "$PROJECT_DIR/$1"
}

commit() {
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" commit -qm "$1"
}

head_sha() {
  git -C "$PROJECT_DIR" rev-parse HEAD
}

# pr <verdict lines> [risk text] [title] [head]: the one open PR at the head.
# Each verdict line is posted as its own comment by repo-owner (agents post
# under the owner's login); the body carries no verdict.
pr() {
  local head="${4:-$(head_sha)}" body line
  body="$(printf '## Why\nNeeded.\n\n## Testing\nbats, exit 0\n\n## Risk\n%s\n\n## How to revert\ngit revert -m 1 <merge>\n' "${2:-tier: ordinary}")"
  jq -n --arg h "$head" --arg b "$body" --arg t "${3:-feat: change}" \
    '[{number: 9, headRefOid: $h, state: "OPEN", title: $t, body: $b}]' > "$GH/prs.json"
  jq -n --arg h "$head" --arg a "${PR_AUTHOR:-repo-owner}" '{state: "OPEN", headRefOid: $h, author: {login: $a}, comments: [], reviews: []}' > "$GH/pr-9.json"
  while IFS= read -r line; do
    [ -z "$line" ] || say repo-owner "$line"
  done <<< "$1"
}

# say <login> <text>: one more comment on PR #9.
say() {
  local tmp="$GH/pr-9.tmp"
  jq --arg a "$1" --arg b "$2" '.comments += [{author: {login: $a}, body: $b}]' "$GH/pr-9.json" > "$tmp"
  mv "$tmp" "$GH/pr-9.json"
}

# owner <text>: drop the owner's earlier comments that are not verdicts, then
# post <text> as the owner (or post nothing for an empty text).
owner() {
  local tmp="$GH/pr-9.tmp"
  jq '.comments |= map(select(.body | startswith("review:")))' "$GH/pr-9.json" > "$tmp"
  mv "$tmp" "$GH/pr-9.json"
  [ -z "$1" ] || say repo-owner "$1"
}

gate() {
  run "$SCRIPT" --range="$BASE..$(head_sha)"
}

v() {
  printf 'review: %s %s %s %s' "$1" "$2" "$3" "${4:-$(head_sha)}"
}

@test "ordinary: one fresh-context verdict for the head passes; none blocks" {
  put docs/guide.md 'words'
  commit 'docs: guide'
  pr "$(v ordinary claude/opus-5.5 APPROVE)"
  gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"tier=ordinary"* ]] || { echo "$output"; false; }

  pr ''
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"has no fresh-context verdict for head"* ]] || { echo "$output"; false; }
}

@test "PR text claiming ordinary cannot lower a high-risk path" {
  put src/auth/session.ts 'export const x = 1'
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" commit -qm 'chore: ordinary tweak' -m 'tier: ordinary'
  pr "$(v ordinary gemini/neon APPROVE)" 'tier: ordinary' 'chore: ordinary tweak'
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"tier=high"* ]] || { echo "$output"; false; }
  [[ "$output" == *"high-risk path: src/auth/session.ts (**/auth/**)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"states tier ordinary, but the changed paths make it high"* ]] || { echo "$output"; false; }

  # Control: the same PR text on an ordinary path passes.
  git -C "$PROJECT_DIR" reset -q --hard "$BASE"
  put docs/guide.md 'words'
  commit 'chore: ordinary tweak'
  pr "$(v ordinary gemini/neon APPROVE)" 'tier: ordinary' 'chore: ordinary tweak'
  gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "a submodule at a high-risk path is high even when marked ignore = all" {
  printf '[submodule "s"]\n\tpath = src/auth/s\n\turl = https://example.invalid/s\n\tignore = all\n' > "$PROJECT_DIR/.gitmodules"
  commit 'chore: submodule settings'
  git -C "$PROJECT_DIR" update-index --add --cacheinfo "160000,$BASE,src/auth/s"
  git -C "$PROJECT_DIR" commit -qm 'chore: ordinary tweak'
  pr "$(v ordinary gemini/neon APPROVE)"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"high-risk path: src/auth/s (**/auth/**)"* ]] || { echo "$output"; false; }
}

@test "a deleted migration, a case variant, a rename and a non-ASCII path are high" {
  git -C "$PROJECT_DIR" rm -q db/migrations/001_init.sql
  commit 'chore: drop migration'
  pr "$(v ordinary gemini/neon APPROVE)"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"high-risk path: db/migrations/001_init.sql (**/migrations/**)"* ]] || { echo "$output"; false; }

  git -C "$PROJECT_DIR" reset -q --hard "$BASE"
  put Auth/login.ts 'x'
  commit 'feat: login'
  pr "$(v ordinary gemini/neon APPROVE)"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"high-risk path: Auth/login.ts (**/auth/**)"* ]] || { echo "$output"; false; }

  git -C "$PROJECT_DIR" reset -q --hard "$BASE"
  git -C "$PROJECT_DIR" mv src/auth/session.ts src/plain.ts
  commit 'refactor: move session'
  pr "$(v ordinary gemini/neon APPROVE)"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"high-risk path: src/auth/session.ts"* ]] || { echo "$output"; false; }

  git -C "$PROJECT_DIR" reset -q --hard "$BASE"
  put "docs/r$(printf '\303\251')sum$(printf '\303\251').md" 'x'
  commit 'docs: cv'
  pr "$(v ordinary gemini/neon APPROVE)"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"(non-ASCII path)"* ]] || { echo "$output"; false; }
}

@test "high: a cross-family APPROVE and the owner's approval for the head pass" {
  put src/auth/session.ts 'export const x = 2'
  commit 'fix: session'
  pr "$(v high gemini/neon APPROVE)" 'tier: high'
  owner "owner-approved: $(head_sha)"
  gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *'owner approval on PR #9 by repo-owner (owner permission)'* ]] || { echo "$output"; false; }

  # gate-config-approved from the owner is an owner approval too.
  owner "gate-config-approved: $(head_sha)"
  gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # No owner approval: blocked.
  owner ''
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"PR #9 carries no approval line"* ]] || { echo "$output"; false; }
}

@test "high: an owner line from another login or for another SHA is ignored" {
  put src/auth/session.ts 'export const x = 3'
  commit 'fix: session'
  pr "$(v high gemini/neon APPROVE)" 'tier: high'
  owner ''
  say some-agent "owner-approved: $(head_sha)"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"some-agent (not the repo owner repo-owner)"* ]] || { echo "$output"; false; }

  owner "owner-approved: $BASE"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"repo-owner for another SHA"* ]] || { echo "$output"; false; }
}

@test "high: DEGRADED or an ordinary-tier verdict is not cross-family; DEGRADED counts on ordinary" {
  put src/auth/session.ts 'export const x = 4'
  commit 'fix: session'
  pr "$(v high claude/opus-5.5 DEGRADED)" 'tier: high'
  owner "owner-approved: $(head_sha)"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"DEGRADED does not satisfy the cross-family requirement"* ]] || { echo "$output"; false; }
  [[ "$output" == *"no cross-family APPROVE at tier high"* ]] || { echo "$output"; false; }

  pr "$(v ordinary gemini/neon APPROVE)" 'tier: high'
  owner "owner-approved: $(head_sha)"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"recorded at tier ordinary does not count on high tier"* ]] || { echo "$output"; false; }

  git -C "$PROJECT_DIR" reset -q --hard "$BASE"
  put docs/guide.md 'words'
  commit 'docs: guide'
  pr "$(v ordinary claude/opus-5.5 DEGRADED)"
  gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "a stated high tier is honoured on an ordinary path; CHANGES blocks; malformed lines warn" {
  put docs/guide.md 'words'
  commit 'docs: guide'
  pr "$(v ordinary gemini/neon APPROVE)" 'Computed tier: **high**'
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"states tier high; honoured"* ]] || { echo "$output"; false; }

  pr "$(v ordinary gemini/neon APPROVE)"$'\n'"$(v ordinary claude/opus-5.5 CHANGES)"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"changes requested: review: ordinary claude/opus-5.5 CHANGES"* ]] || { echo "$output"; false; }

  pr "$(v ordinary gemini/neon APPROVE)"$'\n'"review: ordinary gemini APPROVE $(head_sha)"
  gate
  [ "$status" -eq 2 ] || { echo "$output"; false; }
  [[ "$output" == *"malformed verdict line"* ]] || { echo "$output"; false; }
}

@test "a verdict written only in the PR body does not count" {
  put docs/guide.md 'words'
  commit 'docs: guide'
  local body
  body="$(printf '## Testing\nx\n## Risk\ny\n## How to revert\nz\n## Review\n%s\n' "$(v ordinary gemini/neon APPROVE)")"
  pr ''
  jq -n --arg h "$(head_sha)" --arg b "$body" \
    '[{number: 9, headRefOid: $h, state: "OPEN", title: "docs: guide", body: $b}]' > "$GH/prs.json"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"body holds a verdict line, which does not count"* ]] || { echo "$output"; false; }

  # Control: the same verdict posted as a comment counts.
  say repo-owner "$(v ordinary gemini/neon APPROVE)"
  gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "a verdict posted by the head commit's author login is refused when it is not the owner's" {
  # Inverted: if author verdicts counted, alice's APPROVE alone would pass.
  put docs/guide.md 'words'
  commit 'docs: guide'
  printf '{"author":{"login":"alice"}}\n' > "$GH/author.json"
  pr ''
  say alice "$(v ordinary gemini/neon APPROVE)"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"verdicts do not count from alice, who wrote the change"* ]] || { echo "$output"; false; }

  # Control: another login's verdict counts.
  say bob "$(v ordinary gemini/neon APPROVE)"
  gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "approvals lapse on a new push: a verdict for the old head does not count" {
  put docs/guide.md 'words'
  commit 'docs: guide'
  local old
  old="$(head_sha)"
  put docs/guide.md 'more words'
  commit 'docs: more'
  pr "$(v ordinary gemini/neon APPROVE "$old")"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"no fresh-context verdict for head $(head_sha)"* ]] || { echo "$output"; false; }
}

# carry_fixture: A is reviewed; main gains a commit; B merges main into A.
carry_fixture() {
  put docs/guide.md 'words'
  commit 'docs: guide'
  A="$(head_sha)"
  git -C "$PROJECT_DIR" switch -q main
  put CHANGELOG.md 'entry'
  commit 'docs: changelog'
  TIP="$(head_sha)"
  git -C "$PROJECT_DIR" switch -q feature
  git -C "$PROJECT_DIR" merge -q --no-ff --no-edit main
  # The stub helper names main's tip as the live default tip.
  cat > "$SKILL/scripts/lib/default-branch.sh" <<EOF
pg_resolve_default_branch() { PG_DEFAULT_BRANCH=main; PG_DEFAULT_TIP=$TIP; }
EOF
}

@test "carry: a clean merge of the default branch keeps the fresh-context verdict" {
  carry_fixture
  pr "$(v ordinary gemini/neon APPROVE "$A")"
  gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"verdicts for $A carry to $(head_sha)"* ]] || { echo "$output"; false; }

  # Without the default-branch helper nothing carries.
  rm "$SKILL/scripts/lib/default-branch.sh"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"do not carry: no default-branch helper"* ]] || { echo "$output"; false; }
}

@test "carry: one extra line beyond the clean merge blocks" {
  put docs/guide.md 'words'
  commit 'docs: guide'
  A="$(head_sha)"
  git -C "$PROJECT_DIR" switch -q main
  put CHANGELOG.md 'entry'
  commit 'docs: changelog'
  TIP="$(head_sha)"
  git -C "$PROJECT_DIR" switch -q feature
  git -C "$PROJECT_DIR" merge -q --no-ff --no-commit main
  printf 'extra\n' >> "$PROJECT_DIR/docs/guide.md"
  git -C "$PROJECT_DIR" add -A
  git -C "$PROJECT_DIR" commit -q --no-edit
  printf 'pg_resolve_default_branch() { PG_DEFAULT_TIP=%s; }\n' "$TIP" > "$SKILL/scripts/lib/default-branch.sh"
  pr "$(v ordinary gemini/neon APPROVE "$A")"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"is not a clean merge"* ]] || { echo "$output"; false; }
}

@test "carry: an unmerged side branch as the second parent blocks" {
  put docs/guide.md 'words'
  commit 'docs: guide'
  A="$(head_sha)"
  git -C "$PROJECT_DIR" switch -qc side "$BASE"
  put docs/side.md 'unreviewed'
  commit 'docs: side'
  git -C "$PROJECT_DIR" switch -q feature
  git -C "$PROJECT_DIR" merge -q --no-ff --no-edit side
  printf 'pg_resolve_default_branch() { PG_DEFAULT_TIP=%s; }\n' "$BASE" > "$SKILL/scripts/lib/default-branch.sh"
  pr "$(v ordinary gemini/neon APPROVE "$A")"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"second parent is not on the default branch"* ]] || { echo "$output"; false; }
}

@test "carry never extends to the owner approval" {
  put src/auth/session.ts 'export const x = 5'
  commit 'fix: session'
  A="$(head_sha)"
  git -C "$PROJECT_DIR" switch -q main
  put CHANGELOG.md 'entry'
  commit 'docs: changelog'
  TIP="$(head_sha)"
  git -C "$PROJECT_DIR" switch -q feature
  git -C "$PROJECT_DIR" merge -q --no-ff --no-edit main
  printf 'pg_resolve_default_branch() { PG_DEFAULT_TIP=%s; }\n' "$TIP" > "$SKILL/scripts/lib/default-branch.sh"
  pr "$(v high gemini/neon APPROVE "$A")" 'tier: high'
  owner "owner-approved: $A"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"repo-owner for another SHA"* ]] || { echo "$output"; false; }

  owner "owner-approved: $(head_sha)"
  gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "the project map from the range base adds paths, and the branch cannot drop them" {
  git -C "$PROJECT_DIR" switch -q main
  put .claude/skills/process-gate-local/local.config.sh 'PROCESS_GATE_HIGH_RISK_PATHS=( "infra/**" )'
  commit 'chore: high-risk infra'
  BASE="$(head_sha)"
  git -C "$PROJECT_DIR" switch -q feature
  git -C "$PROJECT_DIR" reset -q --hard "$BASE"
  put infra/main.tf 'resource "x" "y" {}'
  commit 'feat: infra'
  pr "$(v ordinary gemini/neon APPROVE)"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"high-risk path: infra/main.tf (infra/**)"* ]] || { echo "$output"; false; }

  # The branch drops the entry from its own copy: the base still decides.
  put .claude/skills/process-gate-local/local.config.sh '# nothing is high'
  commit 'chore: lower infra'
  pr "$(v ordinary gemini/neon APPROVE)"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"high-risk path: infra/main.tf (infra/**)"* ]] || { echo "$output"; false; }

  # Control: without the base entry the same path is ordinary.
  git -C "$PROJECT_DIR" switch -q main
  git -C "$PROJECT_DIR" reset -q --hard HEAD~1
  BASE="$(head_sha)"
  git -C "$PROJECT_DIR" switch -q feature
  git -C "$PROJECT_DIR" reset -q --hard "$BASE"
  put infra/main.tf 'resource "x" "y" {}'
  commit 'feat: infra'
  pr "$(v ordinary gemini/neon APPROVE)"
  gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "no PR, two PRs or no gh fails closed" {
  put docs/guide.md 'words'
  commit 'docs: guide'
  printf '[]\n' > "$GH/prs.json"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"no open PR has head"* ]] || { echo "$output"; false; }

  jq -n --arg h "$(head_sha)" '[{number: 9, headRefOid: $h, state: "OPEN", title: "a", body: ""}, {number: 10, headRefOid: $h, state: "OPEN", title: "b", body: ""}]' > "$GH/prs.json"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"2 open PRs have head"* ]] || { echo "$output"; false; }

  rm "$BIN/gh"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "H3: on an Organization repo an admin's own verdict counts and a non-admin author's does not" {
  printf '{"owner":{"login":"my-org","type":"Organization"},"nameWithOwner":"my-org/repo"}\n' > "$GH/repo.json"
  put docs/guide.md 'words'
  commit 'docs: guide'
  printf '{"author":{"login":"zireael"},"committer":{"login":"zireael"}}\n' > "$GH/author.json"
  printf '{"permission":"admin"}\n' > "$GH/perm-zireael.json"
  PR_AUTHOR=zireael pr ''
  say zireael "$(v ordinary google/gemini-4-neon APPROVE)"
  gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # A non-admin contributor approving their own change is refused.
  printf '{"author":{"login":"carol"},"committer":{"login":"carol"}}\n' > "$GH/author.json"
  PR_AUTHOR=carol pr ''
  say carol "$(v ordinary google/gemini-4-neon APPROVE)"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"verdicts do not count from carol, who wrote the change"* ]] || { echo "$output"; false; }

  # A failed permission lookup refuses (fail closed).
  printf 'not json' > "$GH/perm-dave.json"
  say dave "$(v ordinary google/gemini-4-neon APPROVE)"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"verdicts do not count from dave (permission lookup failed)"* ]] || { echo "$output"; false; }
}

@test "H4: drive-by, deleted, PR-author and carried-commit-author verdicts do not count" {
  put docs/guide.md 'words'
  commit 'docs: guide'
  pr ''
  printf '{"permission":"read"}\n' > "$GH/perm-stranger.json"
  say stranger "$(v ordinary google/gemini-4-neon APPROVE)"
  say '(deleted)' "$(v ordinary google/gemini-4-neon APPROVE)"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"verdicts do not count from stranger (permission read, need write)"* ]] || { echo "$output"; false; }
  [[ "$output" == *"verdicts do not count from a deleted account"* ]] || { echo "$output"; false; }
  # Control: a collaborator with write permission counts.
  say bob "$(v ordinary google/gemini-4-neon APPROVE)"
  gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }

  # The PR author cannot approve even when the head commit is someone else's,
  # nor when the head commit's email maps to no login.
  printf '{"author":null,"committer":{"login":"web-flow"}}\n' > "$GH/author.json"
  PR_AUTHOR=alice pr ''
  say alice "$(v ordinary google/gemini-4-neon APPROVE)"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"verdicts do not count from alice, who wrote the change"* ]] || { echo "$output"; false; }
}

@test "H4: a self-verdict on A does not carry through a merge someone else made" {
  put docs/guide.md 'words'
  commit 'docs: guide'
  A="$(head_sha)"
  git -C "$PROJECT_DIR" switch -q main
  put CHANGELOG.md 'entry'
  commit 'docs: changelog'
  TIP="$(head_sha)"
  git -C "$PROJECT_DIR" switch -q feature
  git -C "$PROJECT_DIR" merge -q --no-ff --no-edit main
  printf 'pg_resolve_default_branch() { PG_DEFAULT_TIP=%s; }\n' "$TIP" > "$SKILL/scripts/lib/default-branch.sh"
  printf '{"author":{"login":"alice"},"committer":{"login":"alice"}}\n' > "$GH/author-$A.json"
  printf '{"author":{"login":"bob"},"committer":{"login":"web-flow"}}\n' > "$GH/author.json"
  PR_AUTHOR=bob pr ''
  say alice "$(v ordinary google/gemini-4-neon APPROVE "$A")"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"verdicts do not count from alice, who wrote the change"* ]] || { echo "$output"; false; }
  # Control: carol's verdict on A carries.
  say carol "$(v ordinary google/gemini-4-neon APPROVE "$A")"
  gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "M4: chat lines starting review:, fenced and quoted verdicts neither warn nor count" {
  put docs/guide.md 'words'
  commit 'docs: guide'
  pr ''
  say bob 'review: looks clean, one nit'
  say bob "$(printf '\x60\x60\x60text\n%s\n\x60\x60\x60' "$(v ordinary google/gemini-4-neon APPROVE)")"
  say bob "> $(v ordinary google/gemini-4-neon APPROVE)"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" != *"malformed"* ]] || { echo "$output"; false; }
  say carol "$(v ordinary google/gemini-4-neon APPROVE)"
  gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "L2: a DEGRADED verdict on the merge head does not stop a carried cross-family APPROVE" {
  put src/auth/session.ts 'export const y = 1'
  commit 'fix: session'
  A="$(head_sha)"
  git -C "$PROJECT_DIR" switch -q main
  put CHANGELOG.md 'entry'
  commit 'docs: changelog'
  TIP="$(head_sha)"
  git -C "$PROJECT_DIR" switch -q feature
  git -C "$PROJECT_DIR" merge -q --no-ff --no-edit main
  printf 'pg_resolve_default_branch() { PG_DEFAULT_TIP=%s; }\n' "$TIP" > "$SKILL/scripts/lib/default-branch.sh"
  pr "$(v high google/gemini-4-neon APPROVE "$A")"$'\n'"$(v high claude/opus-5.5 DEGRADED)" 'tier: high'
  owner "owner-approved: $(head_sha)"
  gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  # Control: without the carried APPROVE the DEGRADED verdict alone blocks.
  pr "$(v high claude/opus-5.5 DEGRADED)" 'tier: high'
  owner "owner-approved: $(head_sha)"
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "L3: a later tier: ordinary does not undo an earlier tier: high; a fenced comment does not end Risk" {
  put docs/guide.md 'words'
  commit 'docs: guide'
  pr "$(v ordinary google/gemini-4-neon APPROVE)" $'Tier: high\ntier: ordinary'
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"states tier high; honoured"* ]] || { echo "$output"; false; }
  pr "$(v ordinary google/gemini-4-neon APPROVE)" $'\x60\x60\x60sh\n# a shell comment\n\x60\x60\x60\ntier: high'
  gate
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"states tier high; honoured"* ]] || { echo "$output"; false; }
  # Control: plain tier: ordinary stays ordinary.
  pr "$(v ordinary google/gemini-4-neon APPROVE)" 'tier: ordinary'
  gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "L1: release-store and hook-generation scripts are high" {
  local p
  for p in scripts/lib/release-store.sh scripts/gen-guard-rules.py scripts/sync-hooks.sh \
    scripts/sync-codex-hooks.sh scripts/sync-to-template.sh; do
    git -C "$PROJECT_DIR" reset -q --hard "$BASE"
    put "$p" 'x'
    commit 'chore: touch'
    pr "$(v ordinary google/gemini-4-neon APPROVE)"
    gate
    [ "$status" -eq 1 ] || { echo "$p: $output"; false; }
    [[ "$output" == *"high-risk path: $p"* ]] || { echo "$output"; false; }
  done
  # Control: a sibling script is ordinary.
  git -C "$PROJECT_DIR" reset -q --hard "$BASE"
  put scripts/lib/format.sh 'x'
  commit 'chore: touch'
  pr "$(v ordinary google/gemini-4-neon APPROVE)"
  gate
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}
