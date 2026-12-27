#!/usr/bin/env bats

ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"

setup() {
  PROJECT="$BATS_TEST_TMPDIR/project"
  MESSAGE="$BATS_TEST_TMPDIR/message"
  mkdir -p "$PROJECT"
  git -C "$PROJECT" init -q -b main
  git -C "$PROJECT" config user.name Fixture
  git -C "$PROJECT" config user.email fixture@example.invalid
  git -C "$PROJECT" commit --allow-empty -qm 'fix: target subject'
  TARGET="$(git -C "$PROJECT" rev-parse HEAD)"
}

check_all() {
  local expected="$1" checker
  for checker in "$ROOT/scripts/check-commit-message.sh" \
    "$ROOT/core-rules/githooks/commit-msg" "$ROOT/core-rules/husky/commit-msg"; do
    run bash -c 'cd "$1" && "$2" "$3"' fixture "$PROJECT" "$checker" "$MESSAGE"
    # return, not false: a caller's "check_all 1 || ..." turns off errexit in
    # here, and a later passing checker would otherwise mask this one.
    [ "$status" -eq "$expected" ] || { echo "$checker returned $status: $output"; return 1; }
  done
}

@test "Merge exemption requires the active merge and its generated message" {
  printf 'Merge arbitrary authored subject\n' > "$MESSAGE"
  check_all 1
  git -C "$PROJECT" switch -qc feature
  git -C "$PROJECT" commit --allow-empty -qm 'feat: feature'
  git -C "$PROJECT" switch -q main
  git -C "$PROJECT" merge --no-commit --no-ff feature >/dev/null
  cp "$PROJECT/.git/MERGE_MSG" "$MESSAGE"
  check_all 0
  printf 'Merge unrelated authored subject\n' > "$MESSAGE"
  check_all 1
}

@test "Revert exemption requires a standard header and verified context" {
  printf 'Revert "fix: target subject"\n' > "$MESSAGE"
  check_all 1
  printf 'Revert "fix: target subject"\n\nThis reverts commit %s.\n' "$TARGET" > "$MESSAGE"
  check_all 0
  printf 'Revert "fix: target subject"\n\nThis reverts commit deadbeef.\n' > "$MESSAGE"
  check_all 1
  printf '%s\n' "$TARGET" > "$PROJECT/.git/REVERT_HEAD"
  printf 'Revert "fix: target subject"\n' > "$MESSAGE"
  check_all 0
}

check_autosquash() {
  local prefix="$1"
  printf '%s missing target\n' "$prefix" > "$MESSAGE"
  check_all 1
  printf '%s fix: target subject\n' "$prefix" > "$MESSAGE"
  check_all 0
}

@test "fixup exemption requires an existing target subject" {
  check_autosquash 'fixup!'
}

@test "squash exemption requires an existing target subject" {
  check_autosquash 'squash!'
}

@test "amend exemption requires an existing target subject" {
  check_autosquash 'amend!'
}

@test "Applying exemption requires an active git am operation" {
  printf 'Applying patch subject\n' > "$MESSAGE"
  check_all 1
  mkdir -p "$PROJECT/.git/rebase-apply"
  printf '1\n' > "$PROJECT/.git/rebase-apply/applying"
  check_all 0
}

@test "real Git merge revert and autosquash commits work through each hook" {
  local checker repo hook_dir target subject index=0
  for checker in "$ROOT/scripts/check-commit-message.sh" \
    "$ROOT/core-rules/githooks/commit-msg" "$ROOT/core-rules/husky/commit-msg"; do
    index=$((index + 1))
    repo="$BATS_TEST_TMPDIR/integration-$index"
    hook_dir="$repo/hooks"
    mkdir -p "$hook_dir"
    git -C "$repo" init -q -b main
    git -C "$repo" config user.name Fixture
    git -C "$repo" config user.email fixture@example.invalid
    cp "$checker" "$hook_dir/commit-msg"
    chmod +x "$hook_dir/commit-msg"
    git -C "$repo" config core.hooksPath "$hook_dir"
    git -C "$repo" commit --allow-empty -qm 'fix: base'
    git -C "$repo" switch -qc feature
    printf 'feature\n' > "$repo/feature.txt"
    git -C "$repo" add feature.txt
    git -C "$repo" commit -qm 'feat: feature'
    target="$(git -C "$repo" rev-parse HEAD)"
    git -C "$repo" switch -q main
    run git -C "$repo" merge --no-ff -qm 'Merge feature: genuine merge' feature
    [ "$status" -eq 0 ] || { echo "$checker merge failed: $output"; false; }
    run git -C "$repo" revert --no-edit "$target"
    [ "$status" -eq 0 ] || { echo "$checker revert failed: $output"; false; }
    run git -C "$repo" commit --allow-empty --fixup "$target" -q
    [ "$status" -eq 0 ] || { echo "$checker fixup failed: $output"; false; }
    subject="$(git -C "$repo" log -1 --format=%s)"
    [ "$subject" = 'fixup! feat: feature' ] || { echo "$subject"; false; }
  done
}

@test "installed commitlint cannot bypass special-header context checks" {
  mkdir -p "$PROJECT/node_modules/.bin"
  printf '#!/bin/sh\nprintf invoked > "%s"\nexit 0\n' "$BATS_TEST_TMPDIR/commitlint-ran" > "$PROJECT/node_modules/.bin/commitlint"
  chmod +x "$PROJECT/node_modules/.bin/commitlint"
  printf 'Merge invented subject\n' > "$MESSAGE"
  check_all 1
  [ ! -e "$BATS_TEST_TMPDIR/commitlint-ran" ]
  printf 'fix: normal subject\n' > "$MESSAGE"
  check_all 0
  [ -e "$BATS_TEST_TMPDIR/commitlint-ran" ]
}

@test "ordinary conventional subjects still pass outside Git" {
  PROJECT="$BATS_TEST_TMPDIR/outside"
  mkdir -p "$PROJECT"
  printf 'fix: a normal conventional subject\n' > "$MESSAGE"
  check_all 0
  printf 'Merge invented subject\n' > "$MESSAGE"
  check_all 1
}

@test "AI attribution footers are rejected, other trailers pass" {
  printf 'fix: tidy parser\n\nCo-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>\n' > "$MESSAGE"
  check_all 1
  printf 'fix: tidy parser\n\n🤖 Generated with [Claude Code](https://claude.com/claude-code)\n' > "$MESSAGE"
  check_all 1
  printf 'fix: tidy parser\n\nCo-authored-by: Alice <alice@example.invalid>\n' > "$MESSAGE"
  check_all 0
  # git commit -m keeps "#" lines, so a commented trailer is still checked.
  printf 'fix: tidy parser\n# Co-authored-by: Claude <noreply@anthropic.com>\n' > "$MESSAGE"
  check_all 1
  # Only Git's own verbose scissors block ends the message; a bare scissors
  # line written into a -m message does not.
  printf 'fix: tidy parser\n\n# ------------------------ >8 ------------------------\nCo-authored-by: Claude <noreply@anthropic.com>\n' > "$MESSAGE"
  check_all 1
  printf 'fix: tidy parser\n# ------------------------ >8 ------------------------\n# Do not modify or remove the line above.\n# Everything below it will be ignored.\ndiff --git a/x b/x\n+Generated with Claude Code\n' > "$MESSAGE"
  check_all 0
}

@test "a git commit -m message with a scissors line and AI trailers is refused" {
  local repo="$BATS_TEST_TMPDIR/m3" checker
  for checker in "$ROOT/scripts/check-commit-message.sh" \
    "$ROOT/core-rules/githooks/commit-msg" "$ROOT/core-rules/husky/commit-msg"; do
    rm -rf "$repo"
    git init -q -b main "$repo"
    git -C "$repo" config user.name Fixture
    git -C "$repo" config user.email fixture@example.invalid
    mkdir -p "$repo/hooks"
    cp "$checker" "$repo/hooks/commit-msg"
    chmod +x "$repo/hooks/commit-msg"
    git -C "$repo" config core.hooksPath "$repo/hooks"
    run git -C "$repo" commit --allow-empty -m $'feat: demo\n\n# ------------------------ >8 ------------------------\nCo-authored-by: Claude Opus <noreply@anthropic.com>'
    [ "$status" -ne 0 ] || { echo "$checker let it through: $output"; false; }
    [ -z "$(git -C "$repo" rev-list --all 2>/dev/null)" ]
    run git -C "$repo" commit --allow-empty -m 'feat: demo'
    [ "$status" -eq 0 ] || { echo "$checker: $output"; false; }
  done
}

@test "AI attribution footers are matched only where they open a line" {
  local footer
  for footer in 'Generated with Claude Code' '  Generated with [Claude Code](https://claude.com/claude-code)' \
    '- 🤖 Generated with [Claude Code]' '* Generated with Claude Code' '> 🤖 generated with claude code'; do
    printf 'fix: tidy parser\n\n%s\n' "$footer" > "$MESSAGE"
    check_all 1
    LC_ALL=C check_all 1
  done
  # Prose that names the rule, in the subject or the body, is not a footer.
  printf 'feat(commit-msg): reject Generated with Claude Code footers\n' > "$MESSAGE"
  check_all 0
  # The body of 23f6bb64b, which the unanchored pattern rejected.
  printf 'feat(commit-msg): reject AI attribution footers\n\nMechanizes the core-rules root rule against Co-authored-by: Claude and Generated with Claude Code footers in all three commit-msg variants.\n' > "$MESSAGE"
  check_all 0
  LC_ALL=C check_all 0
  # A wrapped line that opens with the footer text reads as the footer.
  printf 'docs: note\n\nThe rule bans the\nGenerated with Claude Code footer.\n' > "$MESSAGE"
  check_all 1
}

@test "AI and bot Co-authored-by trailers are rejected in every form" {
  local trailer
  for trailer in 'Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>' \
    'Co-authored-by: Someone <noreply@anthropic.com>' 'co-authored-by: Codex <codex@openai.com>' \
    'Co-authored-by: OpenAI <bot@example.invalid>' 'Co-authored-by: Gemini <gemini@example.invalid>' \
    'Co-authored-by: Google AI <x@example.invalid>' 'Co-authored-by: GitHub Copilot <copilot@github.com>' \
    'Co-authored-by: Cursor Agent <cursoragent@cursor.com>' 'Co-authored-by: Muse Ember <m@example.invalid>' \
    'Co-authored-by: Meta AI <m@example.invalid>' 'Co-authored-by: dependabot[bot] <49699333+dependabot[bot]@users.noreply.github.com>' \
    'Co-authored-by: Some AI Assistant <a@example.invalid>' '  - Co-authored-by: ChatGPT <c@example.invalid>'; do
    printf 'fix: tidy parser\n\n%s\n' "$trailer" > "$MESSAGE"
    check_all 1
    LC_ALL=C check_all 1
  done
}

@test "a human Co-authored-by still passes, including names that contain an AI word" {
  local trailer
  for trailer in 'Co-authored-by: Alice <alice@example.invalid>' \
    'Co-authored-by: Devin Smith <devin@example.invalid>' 'Co-authored-by: Bob Cursorman <bob@example.invalid>' \
    'Co-authored-by: Ai Tanaka <ai@example.invalid>' 'Co-authored-by: Jules Verne <12345+jules@users.noreply.github.com>'; do
    printf 'fix: tidy parser\n\n%s\n' "$trailer" > "$MESSAGE"
    check_all 0
    LC_ALL=C check_all 0
  done
}

@test "session lines, Generated or written by an AI, and robot-emoji footers are rejected" {
  local line
  for line in 'Claude-Session: https://claude.ai/code/session_01ABC' 'Codex-Session: 1234' \
    'Generated with Claude Code' 'Generated by Codex' 'generated using an AI agent' \
    'Written by an agent' 'Written by AI' 'Drafted with the help of Gemini' \
    '🤖 Shipped from the lab' '- 🤖 Generated with [Claude Code](https://claude.com/claude-code)'; do
    printf 'fix: tidy parser\n\n%s\n' "$line" > "$MESSAGE"
    check_all 1
    LC_ALL=C check_all 1
  done
}

@test "prose that names the attribution rule and non-AI generators passes" {
  local body
  for body in 'Generated by scripts/release.sh from the manifest.' \
    'The hook rejects Co-authored-by: Claude and Claude-Session: lines.' \
    'Written by the release owner after the incident review.' \
    'Adds the 🤖 glyph to the bot badge.'; do
    printf 'fix: tidy parser\n\n%s\n' "$body" > "$MESSAGE"
    check_all 0
  done
  printf 'feat(commit-msg): reject Claude-Session and Codex trailers\n' > "$MESSAGE"
  check_all 0
}

@test "headers longer than 72 characters warn on stderr and exit 0; non-conventional still fails" {
  local h72 h73 bad73 checker
  h72="fix: $(printf '%67s' '' | tr ' ' 'a')"
  h73="${h72}a"
  bad73="not conventional $(printf '%56s' '' | tr ' ' 'a')"
  [ "${#h72}" -eq 72 ] && [ "${#h73}" -eq 73 ] || false
  printf '%s\n' "$h72" > "$MESSAGE"
  check_all 0
  printf '%s\n' "$h73" > "$MESSAGE"
  check_all 0
  for checker in "$ROOT/scripts/check-commit-message.sh" \
    "$ROOT/core-rules/githooks/commit-msg" "$ROOT/core-rules/husky/commit-msg"; do
    run bash -c 'cd "$1" && "$2" "$3" 2>&1 1>/dev/null' fixture "$PROJECT" "$checker" "$MESSAGE"
    [ "$status" -eq 0 ] || { echo "$checker returned $status: $output"; false; }
    [[ "$output" == *"the limit is 72"* ]] || { echo "$checker stderr: $output"; false; }
  done
  printf '%s\n' "$bad73" > "$MESSAGE"
  check_all 1
}

@test "installed commitlint receives over-72 headers after stderr warning" {
  mkdir -p "$PROJECT/node_modules/.bin"
  printf '#!/bin/sh\nexit 0\n' > "$PROJECT/node_modules/.bin/commitlint"
  chmod +x "$PROJECT/node_modules/.bin/commitlint"
  printf 'fix: %s\n' "$(printf '%68s' '' | tr ' ' 'b')" > "$MESSAGE"
  check_all 0
}

@test "a generated merge header longer than 72 characters stays exempt" {
  local branch
  branch="feature/$(printf '%70s' '' | tr ' ' 'c')"
  git -C "$PROJECT" switch -qc "$branch"
  git -C "$PROJECT" commit --allow-empty -qm 'feat: feature'
  git -C "$PROJECT" switch -q main
  git -C "$PROJECT" merge --no-commit --no-ff "$branch" >/dev/null
  cp "$PROJECT/.git/MERGE_MSG" "$MESSAGE"
  [ "$(head -n 1 "$MESSAGE" | wc -c)" -gt 73 ]
  check_all 0
}

# Each bypass the cross-family review found; every line must be refused with
# python3 present. ASCII_ONLY lines are refused by the sed fallback as well.
BYPASSES=(
  'Generated with **Claude Code**'
  'Generated with `Claude Code`'
  'Generated with "Claude Code"'
  'Generated with [🤖 Claude Code](https://claude.com/claude-code)'
  '<sub>🤖 Generated with [Claude Code](https://claude.com/claude-code)</sub>'
  '<sub>Generated with Claude Code</sub>'
  'Generated with GitHub Copilot'
  'Written by GitHub Copilot'
  'Generated with Google Gemini'
  'Written by Google Gemini'
  "Generated with Anthropic's Claude"
  'Co-authored-by: ClaudeCode <dev@example.com>'
  'Co-authored-by: GPT4 <dev@example.com>'
  'Co-authored-by: Claude3.5 <dev@example.com>'
  'Co-authored-by: Gemini2 <dev@example.com>'
  'Co-authored-by: CursorBot <dev@example.com>'
  'Co-authored-by: AI  Agent <dev@example.com>'
  'Co-authored-by: AI_Agent <dev@example.com>'
  'Co-authored-by : Claude <noreply@anthropic.com>'
  'Claude_Session: abc'
  'Claude  Session: abc'
  'AI-Session: abc'
  'Agent-Session: abc'
)
UNICODE_BYPASSES=(
  'Co-authored-by: Ｃｌａｕｄｅ <dev@example.com>'
  'Co‑authored‑by: Claude <dev@example.com>'
  "Co-authored-by: Cl$(printf '\342\200\213')aude <dev@example.com>"
)

@test "Markdown, HTML, vendor, compound, spacing and Unicode attribution variants are refused" {
  local line
  for line in "${BYPASSES[@]}" "${UNICODE_BYPASSES[@]}"; do
    printf 'fix: tidy parser\n\n%s\n' "$line" > "$MESSAGE"
    check_all 1 || { echo "not refused: $line"; false; }
  done
}

@test "without python3 the sed fallback still refuses the ASCII variants" {
  local nopy="$BATS_TEST_TMPDIR/nopy" util p line
  mkdir -p "$nopy"
  for util in sh bash git awk sed grep tr head cat printf dirname; do
    p="$(type -P "$util" || true)"
    [ -z "$p" ] || ln -sf "$p" "$nopy/$util"
  done
  ! PATH="$nopy" command -v python3 >/dev/null 2>&1
  for line in "${BYPASSES[@]}"; do
    printf 'fix: tidy parser\n\n%s\n' "$line" > "$MESSAGE"
    PATH="$nopy" check_all 1 || { echo "fallback missed: $line"; false; }
  done
  printf 'fix: tidy parser\n\nCo-authored-by: Alice <alice@example.invalid>\n' > "$MESSAGE"
  PATH="$nopy" check_all 0
}

@test "human co-authors and non-AI generators still pass after normalisation" {
  local line
  for line in 'Co-authored-by: Alice <alice@example.invalid>' 'Co-authored-by: Devin Smith <devin@example.invalid>' \
    'Co-authored-by: Bob Cursorman <bob@example.invalid>' 'Co-authored-by: Ai Tanaka <ai@company.ai>' \
    'Co-authored-by: **Jules Verne** <jules@example.invalid>' '<sub>Generated by scripts/release.sh</sub>' \
    'Written by the release owner' 'Generated with the build script' 'Built with care by Alice'; do
    printf 'fix: tidy parser\n\n%s\n' "$line" > "$MESSAGE"
    check_all 0 || { echo "refused: $line"; false; }
  done
}
