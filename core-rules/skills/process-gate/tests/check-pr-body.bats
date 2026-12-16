#!/usr/bin/env bats
# check-pr.sh PR-text step (spec 087 W7 and the no-AI-attribution rule). In
# merge mode the gate reads the one open PR whose head is the gated head
# through gh and fails closed without it. The body needs Testing, Risk and How
# to revert sections (missing fails, empty warns); AI attribution in the title
# or body fails at merge. Push mode makes no gh call; AI attribution in a
# title it is given or in any commit message of the range fails there too.

setup() {
  SCRIPT="$(cd "$(dirname "$BATS_TEST_FILENAME")/.." && pwd)/scripts/check-pr.sh"
  PROJECT_DIR="$BATS_TEST_TMPDIR/project"
  git init -q -b main "$PROJECT_DIR"
  git -C "$PROJECT_DIR" config user.email test@example.com
  git -C "$PROJECT_DIR" config user.name test
  git -C "$PROJECT_DIR" commit --allow-empty -qm init
  git -C "$PROJECT_DIR" commit --allow-empty -qm 'feat(gate): add the thing'
  git -C "$PROJECT_DIR" remote add origin https://github.com/example/repo.git
  HEAD_SHA="$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  export CLAUDE_PROJECT_DIR="$PROJECT_DIR"
  unset CODEX_PROJECT_DIR PG_MODE GH_HOST

  BIN="$BATS_TEST_TMPDIR/bin"
  GH_LOG="$BATS_TEST_TMPDIR/gh.log"
  PRS_JSON="$BATS_TEST_TMPDIR/prs.json"
  mkdir -p "$BIN"
  cat > "$BIN/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$GH_LOG"
filter=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --jq|-q) filter="$2"; shift 2 ;;
    *) shift ;;
  esac
done
jq -r "$filter" "$PRS_JSON"
SH
  chmod +x "$BIN/gh"
  export PATH="$BIN:$PATH" GH_LOG PRS_JSON
  GOOD_BODY=$'## Why\nNeeded.\n\n## Testing\nbats check-pr-body.bats, exit 0\n\n## Risk\nordinary tier; nothing else changes\n\n## How to revert\ngit revert -m 1 <merge>\n'
}

# pr <body> [title] [number] [head]: one open PR.
pr() {
  jq -n --arg b "$1" --arg t "${2:-feat(gate): add the thing}" --argjson n "${3:-7}" --arg h "${4:-$HEAD_SHA}" \
    '[{number: $n, headRefOid: $h, state: "OPEN", title: $t, body: $b}]' > "$PRS_JSON"
}

gate() {
  run "$SCRIPT" --range=HEAD~1..HEAD "$@"
}

@test "a body with Testing, Risk and How to revert passes at merge" {
  pr "$GOOD_BODY"
  gate --mode=merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fq -- "--search $HEAD_SHA" "$GH_LOG"
}

@test "each missing required section emits a notice at merge (exit 0)" {
  local section body
  for section in Testing Risk 'How to revert'; do
    body="${GOOD_BODY/\#\# $section/## Notes}"
    pr "$body"
    gate --mode=merge
    [ "$status" -eq 0 ] || { echo "$section: $output"; false; }
    grep -Fq 'notice PR hygiene' <<<"$output" || { echo "$section: $output"; false; }
    [[ "$output" == *"pr-body: PR #7 has no \"$section\" section"* ]] || { echo "$output"; false; }
  done
}

@test "an empty section emits a notice (exit 0), and comment-only or heading-adjacent sections are empty" {
  pr $'## Testing\n<!-- what ran -->\n\n## Risk\nlow\n## How to revert\nrevert it\n'
  gate --mode=merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fq 'notice PR hygiene' <<<"$output" || { echo "$output"; false; }
  [[ "$output" == *'pr-body: PR #7 has an empty "Testing" section'* ]] || { echo "$output"; false; }

  pr $'## Testing\n<!--\nfill this in\n-->\n## Risk\n## How to revert\nrevert it\n'
  gate --mode=merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fq 'notice PR hygiene' <<<"$output" || { echo "$output"; false; }
  [[ "$output" == *'empty "Testing" section'* ]] || { echo "$output"; false; }
  [[ "$output" == *'empty "Risk" section'* ]] || { echo "$output"; false; }
}

@test "headings match at any level and case, with a colon; subsections count as content" {
  pr $'# TESTING:\n### Unit\nbats, exit 0\n### Risk ###\nhigh tier\n#### how to revert\ngit revert -m 1 <merge>\n'
  gate --mode=merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fq 'pass PR hygiene' <<<"$output" || { echo "$output"; false; }

  # A heading that only starts with the name is a different section.
  pr $'## Testing notes\nran things\n## Risk\nlow\n## How to revert\nrevert it\n'
  gate --mode=merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fq 'notice PR hygiene' <<<"$output" || { echo "$output"; false; }
  [[ "$output" == *'has no "Testing" section'* ]] || { echo "$output"; false; }
}

@test "CRLF bodies from the web editor parse" {
  pr "${GOOD_BODY//$'\n'/$'\r\n'}"
  gate --mode=merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "merge fails closed without gh, with no PR, and with two PRs at the head" {
  local no_gh util p
  no_gh="$BATS_TEST_TMPDIR/no-gh"
  mkdir -p "$no_gh"
  for util in bash dirname git env tr grep sed awk head cat; do
    p="$(type -P "$util" || true)"
    [ -z "$p" ] || ln -sf "$p" "$no_gh/$util"
  done
  run env PATH="$no_gh" "$SCRIPT" --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"gh not found on PATH"* ]] || { echo "$output"; false; }

  printf '[]\n' > "$PRS_JSON"
  gate --mode=merge
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"pr: no open PR has head $HEAD_SHA"* ]] || { echo "$output"; false; }

  jq -n --arg h "$HEAD_SHA" --arg b "$GOOD_BODY" \
    '[{number: 7, headRefOid: $h, state: "OPEN", title: "feat: a", body: $b}, {number: 8, headRefOid: $h, state: "OPEN", title: "feat: b", body: $b}]' > "$PRS_JSON"
  gate --mode=merge
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"pr: 2 open PRs have head $HEAD_SHA"* ]] || { echo "$output"; false; }

  # A PR at another head is not this PR.
  pr "$GOOD_BODY" 'feat(gate): add the thing' 7 0000000000000000000000000000000000000007
  gate --mode=merge
  [ "$status" -eq 1 ] || { echo "$output"; false; }
}

@test "push mode makes no gh call and does not check the body" {
  pr 'no sections at all'
  gate --mode=push
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e "$GH_LOG" ]
}

@test "a non-GitHub origin has no PR to read and skips the step" {
  git -C "$PROJECT_DIR" config remote.origin.url https://gitlab.example.com/team/repo.git
  gate --mode=merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ ! -e "$GH_LOG" ]
}

@test "AI attribution in the PR body or title fails at merge; a human co-author passes" {
  pr "${GOOD_BODY}"$'\n🤖 Generated with [Claude Code](https://claude.com/claude-code)\n'
  gate --mode=merge
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"ai-attribution: PR #7 body: 🤖 Generated with [Claude Code]"* ]] || { echo "$output"; false; }

  pr "${GOOD_BODY}"$'\nClaude-Session: https://claude.ai/code/session_01X\n'
  gate --mode=merge
  [ "$status" -eq 1 ] || { echo "$output"; false; }

  pr "${GOOD_BODY}"$'\nCo-authored-by: Codex <codex@openai.com>\n'
  gate --mode=merge
  [ "$status" -eq 1 ] || { echo "$output"; false; }

  pr "${GOOD_BODY}"$'\nCo-authored-by: Alice <alice@example.invalid>\nThe gate rejects Generated with Claude Code footers.\n'
  gate --mode=merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "push mode fails on AI attribution in an explicit title or in the range's commits" {
  gate --mode=push '--pr-title=feat: x'
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  gate --mode=push '--pr-title=🤖 Generated with Claude Code'
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"ai-attribution: PR title: 🤖 Generated with Claude Code"* ]] || { echo "$output"; false; }

  # The fixture repo has no commit-msg hook, as when one was skipped: such a
  # commit still cannot be pushed, whether the attribution is a trailer or a
  # body line anywhere in the range.
  git -C "$PROJECT_DIR" commit --allow-empty -q -m 'fix: thing' -m 'Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>'
  run "$SCRIPT" --range=HEAD~1..HEAD --mode=push
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"ai-attribution: commit "*": Co-Authored-By: Claude Opus 5.5"* ]] || { echo "$output"; false; }
  [ ! -e "$GH_LOG" ]
  git -C "$PROJECT_DIR" commit --allow-empty -q -m 'fix: other' -m $'Body text.\n\nGenerated with Claude Code'
  run "$SCRIPT" --range=HEAD~2..HEAD --mode=push
  [ "$status" -eq 1 ] || { echo "$output"; false; }
  [[ "$output" == *"ai-attribution: commit "*": Generated with Claude Code"* ]] || { echo "$output"; false; }
  git -C "$PROJECT_DIR" reset -q --hard HEAD~1

  # Merge does not re-read commits (reviewed history is never rewritten).
  pr "$GOOD_BODY" 'fix: thing' 7 "$(git -C "$PROJECT_DIR" rev-parse HEAD)"
  run "$SCRIPT" --range=HEAD~1..HEAD --mode=merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "a heading inside a code fence or an HTML comment is not a section" {
  pr $'## Why\n\x60\x60\x60sh\n# Testing\nmake test\n\x60\x60\x60\n## Risk\nlow\n## How to revert\nrevert it\n'
  gate --mode=merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fq 'notice PR hygiene' <<<"$output" || { echo "$output"; false; }
  [[ "$output" == *'has no "Testing" section'* ]] || { echo "$output"; false; }

  pr $'## Why\nx\n<!--\n## Testing\nexample\n-->\n## Risk\nlow\n## How to revert\nrevert it\n'
  gate --mode=merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fq 'notice PR hygiene' <<<"$output" || { echo "$output"; false; }
  [[ "$output" == *'has no "Testing" section'* ]] || { echo "$output"; false; }

  # Control: a fenced block inside a real Testing section is its content.
  pr $'## Testing\n\x60\x60\x60sh\n# ran\nbats x.bats\n\x60\x60\x60\n## Risk\nlow\n## How to revert\nrevert it\n'
  gate --mode=merge
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  grep -Fq 'pass PR hygiene' <<<"$output" || { echo "$output"; false; }
}
