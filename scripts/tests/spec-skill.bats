#!/usr/bin/env bats
# shellcheck shell=bats
# Spec 087 W2 / T8: one-file spec skill, template sections, and new-feature.sh.

REPO_ROOT="$(CDPATH='' cd "$BATS_TEST_DIRNAME/../.." && pwd -P)"
SKILL_DIR="$REPO_ROOT/core-rules/skills/spec"
NEW_FEATURE="$SKILL_DIR/scripts/new-feature.sh"

setup() {
  ROOT="$BATS_TEST_TMPDIR/spec-skill"
  mkdir -p "$ROOT/repo"
  REPO="$ROOT/repo"
  export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
  git init -qb main "$REPO"
  git -C "$REPO" config user.name test
  git -C "$REPO" config user.email test@example.invalid
  git -C "$REPO" config commit.gpgsign false
  printf 'init\n' > "$REPO/README.md"
  git -C "$REPO" add README.md
  git -C "$REPO" commit -qm "chore: initial commit"
  cd "$REPO" || return 1
}

@test "spec SKILL.md passes skill-size check and carries valid YAML frontmatter" {
  run bash -c '. "$1/core-rules/hooks/lib/skill-size.sh" && skill_size_check_root "$2" && [ "$(skill_size__declared_name "$2")" = "spec" ]' \
    _ "$REPO_ROOT" "$SKILL_DIR"
  [ "$status" -eq 0 ] || { echo "$output"; false; }
}

@test "new-feature scaffolds one-file spec with all 13 required sections on dirty non-main branch without switching branch" {
  git checkout -qb feat/in-progress
  printf 'uncommitted\n' >> README.md
  printf 'untracked\n' > scratch.txt

  run bash "$NEW_FEATURE" webhook-replay
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [[ "$output" == *"created: specs/001-webhook-replay/spec.md"* ]] || { echo "$output"; false; }
  [ "$(git symbolic-ref --short HEAD)" = "feat/in-progress" ]
  [ -f "$REPO/specs/001-webhook-replay/spec.md" ]

  local spec="$REPO/specs/001-webhook-replay/spec.md"
  grep -Fq '# Spec 001 —' "$spec"
  grep -Fq '`webhook-replay`' "$spec"
  ! grep -Fq 'YYYY-MM-DD' "$spec"

  for section in \
    "## 1. Problem" \
    "## 2. Decisions" \
    "## 3. Success criteria" \
    "## 4. Non-goals" \
    "## 5. Constraints" \
    "## 6. Invariants" \
    "## 7. Hard-to-undo list" \
    "## 8. Design" \
    "## 9. Tasks" \
    "## 10. Verification" \
    "## 11. Rollout and rollback thresholds" \
    "## 12. Open questions" \
    "## 13. Deferred items"; do
    grep -Fq "$section" "$spec" || { echo "missing section: $section"; false; }
  done
}

@test "new-feature picks next number across working tree, local branches, remote refs, annotated tags, and detached HEAD" {
  # Local working tree has 008 (tests octal-like leading zero handling)
  mkdir -p "$REPO/specs/008-local-only"
  printf '# local\n' > "$REPO/specs/008-local-only/spec.md"

  # Another local branch has 014
  git checkout -qb feat/other
  mkdir -p "$REPO/specs/014-branch-spec"
  printf '# branch\n' > "$REPO/specs/014-branch-spec/spec.md"
  git add specs/014-branch-spec/spec.md
  git commit -qm "docs: spec 014"

  # A synthetic remote-tracking ref has 029
  git checkout -qb tmp-remote main
  mkdir -p "$REPO/specs/029-remote-spec"
  printf '# remote\n' > "$REPO/specs/029-remote-spec/spec.md"
  git add specs/029-remote-spec/spec.md
  git commit -qm "docs: spec 029"
  git update-ref refs/remotes/origin/feat/remote HEAD
  git checkout -q main
  git branch -Dq tmp-remote

  # An annotated tag (whose own branch was deleted) has 041
  git checkout -qb tmp-tag main
  mkdir -p "$REPO/specs/041-tagged-spec"
  printf '# tagged\n' > "$REPO/specs/041-tagged-spec/spec.md"
  git add specs/041-tagged-spec/spec.md
  git commit -qm "docs: spec 041"
  git tag -a v0.1.0 -m "annotated tag carrying 041"
  git checkout -q main
  git branch -Dq tmp-tag

  # Main working tree has NO committed specs (only untracked 008-local-only)
  run bash "$NEW_FEATURE" next-up
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$REPO/specs/042-next-up/spec.md" ]

  # Detached HEAD carrying 050 with no branch ref
  git checkout -q --detach HEAD
  mkdir -p "$REPO/specs/050-detached"
  printf '# detached\n' > "$REPO/specs/050-detached/spec.md"
  git add specs/050-detached/spec.md
  git commit -qm "docs: spec 050"
  rm -rf "$REPO/specs/050-detached"

  run bash "$NEW_FEATURE" after-detached
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$REPO/specs/051-after-detached/spec.md" ]
}

@test "new-feature works in an unborn-HEAD git repository and validates arguments" {
  local fresh="$ROOT/unborn"
  git init -qb main "$fresh"
  cd "$fresh" || return 1

  run bash "$NEW_FEATURE" first-spec
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$fresh/specs/001-first-spec/spec.md" ]

  run bash "$NEW_FEATURE" compat-flag --no-branch
  [ "$status" -eq 0 ] || { echo "$output"; false; }
  [ -f "$fresh/specs/002-compat-flag/spec.md" ]

  run bash "$NEW_FEATURE" Bad_Slug
  [ "$status" -eq 2 ]

  run bash "$NEW_FEATURE" -leading-dash
  [ "$status" -eq 2 ]

  run bash "$NEW_FEATURE" --from main
  [ "$status" -eq 2 ]
}

@test "live steering docs and architecture diagram name no spec-gate gate" {
  # Positive control first: the deterministic gates that remain are named.
  grep -Fq 'stop-verify' "$REPO_ROOT/docs/claude-steering.md"
  grep -Fq 'stop-verify' "$REPO_ROOT/docs/architecture.svg"
  if grep -Fq 'spec-gate' "$REPO_ROOT/docs/claude-steering.md" ||
    grep -Fq 'spec-gate' "$REPO_ROOT/docs/architecture.svg"; then
    echo "retired spec-gate still presented as a live gate" >&2
    false
  fi
}
