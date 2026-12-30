#!/usr/bin/env bash
# Reconcile a linked worktree from its clone's local Trellis registration and
# recorded immutable release.
#
# `git worktree add` does not recreate machine-local Trellis surfaces, so a new
# worktree starts without them. This script re-attaches it through the same
# transaction `trellis attach` uses, from the release its clone already records.
# An unregistered clone remains completely inert.
#
# The legacy mirror mode — copying direct links out of the primary checkout,
# spelled `--legacy-mirror` or `--root <dir>` — shipped for exactly one
# compatibility release and was REMOVED at v1.0.0-rc.25. Both spellings now
# refuse with exit 2. Migrate the clone instead:
#
#   trellis migrate --prepare <clone-path>
#   trellis attach --fleet NAME <clone-path>
#
# Usage: seed-inheritance-symlinks.sh [--target <dir>] [--quiet] [--verify-only]
#                                     [--help]
#
# Options:
#   --target <dir>   The worktree to reconcile. Default: $PWD.
#   --quiet          Suppress successful reconciliation output.
#   --verify-only    Check attachment state only; exit 1 when an opted-in
#                    worktree is missing its attachment.
#   --help           Print usage to stdout and exit 0.

set -euo pipefail

# This executable must source its own libraries even if its caller preloaded.
unset TRELLIS_LIBS_PRELOADED

# Never import a seal verdict from the invoking environment.
_TRELLIS_RELEASE_STORE_VERIFY_MEMO=""

# ---------------------------------------------------------------------------
# Usage
# ---------------------------------------------------------------------------
usage() {
  cat <<EOF
Usage: $(basename "$0") [--target <dir>] [--quiet] [--verify-only] [--help]

Reconcile a linked worktree from its clone's local Trellis registration and
recorded immutable release. Unregistered clones remain inert.

Options:
  --target <dir>   Worktree to reconcile. Default: \$PWD.
  --quiet          Suppress successful reconciliation output.
  --verify-only    Check attachment state only; exit 1 when an opted-in
                   worktree is missing its attachment.
  --help           Show this message and exit 0.

Removed in v1.0.0-rc.25: --legacy-mirror and --root (legacy direct-link
mirroring). Run \`trellis migrate --prepare\` then \`trellis attach\` instead.
EOF
}

legacy_mirror_removed() {
  printf 'error: legacy direct-link worktree mirroring was removed in v1.0.0-rc.25 (%s)\n' "$1" >&2
  printf 'error: migrate the clone, then attach it:\n' >&2
  printf 'error:   trellis migrate --prepare <clone-path>\n' >&2
  printf 'error:   trellis attach --fleet NAME <clone-path>\n' >&2
  exit 2
}

# ---------------------------------------------------------------------------
# Argument parsing
# ---------------------------------------------------------------------------
TARGET=""
QUIET=0
VERIFY_ONLY=0
PRE_ADD=0
POST_CHECKOUT=0

while [ $# -gt 0 ]; do
  case "$1" in
    --target)
      [ $# -ge 2 ] || { echo "error: --target requires an argument" >&2; usage >&2; exit 2; }
      TARGET="$2"; shift 2 ;;
    --root|--root=*|--legacy-mirror)
      legacy_mirror_removed "${1%%=*}" ;;
    --quiet)
      QUIET=1; shift ;;
    --verify-only)
      VERIFY_ONLY=1; shift ;;
    --pre-add)
      PRE_ADD=1; shift ;;
    --post-checkout)
      POST_CHECKOUT=1; shift ;;
    --help)
      usage; exit 0 ;;
    -*)
      echo "error: unknown flag: $1" >&2; usage >&2; exit 2 ;;
    *)
      echo "error: unexpected argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

# ---------------------------------------------------------------------------
# Step 1: Resolve TARGET
# ---------------------------------------------------------------------------
if [ -z "$TARGET" ]; then
  TARGET="$PWD"
fi

# Resolve to absolute real path (handles macOS /var vs /private/var)
if [ ! -d "$TARGET" ]; then
  echo "error: target is not a directory: $TARGET" >&2
  exit 1
fi
TARGET="$(cd "$TARGET" && pwd -P)"

# Must be inside a git repo
if ! git -C "$TARGET" rev-parse --git-dir >/dev/null 2>&1; then
  echo "error: target is not inside a git repo: $TARGET" >&2
  exit 1
fi

if [ "$PRE_ADD" -eq 1 ]; then
  TARGET="$(git -C "$TARGET" rev-parse --show-toplevel)"
  TARGET="$(cd "$TARGET" && pwd -P)"
fi

# Diagnose an exclude refusal using the invoking (newer) code. A recorded
# release's older attach payload can reject a stale plan without explaining it.
seed_exclude_diagnostic() (
  local script_dir="$1" source_owner="$2" payload="$3" harnesses_json="$4"
  local home="$5" checkout="$6" common="$7" release="$8" root="$9" schema_proven="${10:-}"
  local surfaces scratch
  set +e
  . "$script_dir/attach-project.sh"
  surfaces="$(attach_owner_surface_plan "$source_owner" "$payload" "$harnesses_json")" || return "$?"
  scratch="$(mktemp -d "${TMPDIR:-/tmp}/trellis.worktree-plan.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  trap 'rm -rf "$scratch"' EXIT
  # Pre-add: the donor's schema was judged by its complete verify a moment
  # ago; only those exact owner bytes skip the shared-exclude repeat.
  attach_exclude_preflight "$home" "$checkout" "$common" \
    "$scratch/before" "$scratch/after" "$surfaces" "$root" ${schema_proven:+"$schema_proven"} >/dev/null
)

# ---------------------------------------------------------------------------
# The only mode: reconcile from local attachment state. The direct-link
# mirroring path that used to sit below this point was removed at v1.0.0-rc.25;
# both flags that selected it now refuse above.
# ---------------------------------------------------------------------------
attachment_reconcile() {
  local script_dir home registry state identity checkout worktree common registration
  local fleet project_id release payload owner rc harness attachment_id harnesses_json verified_memo
  local donor_worktree donor_root donor_attachment donor_owner donor_identity donor_ok
  local donor_checkout donor_worktree_actual donor_root_actual donor_common donor_digest donor_candidates
  local -a attach_args=() expected_args=() donor_args=()

  script_dir="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)" || return 1
  # Do not create local state merely to inspect a clone: unregistered clones
  # must remain completely inert.
  # shellcheck source=lib/trellis-home.sh
  . "$script_dir/lib/trellis-home.sh"
  # shellcheck source=lib/local-registry.sh
  . "$script_dir/lib/local-registry.sh"
  # shellcheck source=lib/release-store.sh
  . "$script_dir/lib/release-store.sh"
  # shellcheck source=lib/attachment.sh
  . "$script_dir/lib/attachment.sh"
  # shellcheck source=lib/release-stamp.sh
  . "$script_dir/lib/release-stamp.sh"

  home="$(trellis_home_resolve "")" || return "$?"
  registry="$(local_registry_path "$home")" || return "$?"
  [ -e "$registry" ] || [ -L "$registry" ] || return 0

  state="$(mktemp "${TMPDIR:-/tmp}/trellis.worktree.registry.XXXXXX")" || return "$TRELLIS_EX_UNAVAILABLE"
  # Keep the registry reader's status intact. In particular, a corrupt or
  # unavailable local registry must not look like an unregistered clone. The
  # whole-file identity validator additionally aborted on the FIRST broken row
  # anywhere in the registry, which made one unrelated project's drift block
  # `git worktree add` seeding for every project on the machine. This call binds
  # exactly one row, so it validates exactly that row below — schema, private
  # state and permissions are still whole-file checks.
  local_registry_read_diagnostic_state "$home" > "$state" || {
    rc=$?
    rm -f "$state"
    return "$rc"
  }
  identity="$(local_registry_identity_for_root "$TARGET")" || {
    rc=$?
    rm -f "$state"
    return "$rc"
  }
  checkout="$(printf '%s\n' "$identity" | jq -r '.checkout_id')" || {
    rm -f "$state"
    return "$TRELLIS_EX_STATE"
  }
  worktree="$(printf '%s\n' "$identity" | jq -r '.worktree_id')" || {
    rm -f "$state"
    return "$TRELLIS_EX_STATE"
  }
  common="$(printf '%s\n' "$identity" | jq -r '.git_common_dir')" || {
    rm -f "$state"
    return "$TRELLIS_EX_STATE"
  }
  # The row this call is about to bind gets the SAME strict identity validation
  # `local_registry_validate_available_identities` would have applied to it, so
  # a broken row here is still a hard class-4 refusal to seed. An unregistered
  # clone has no such row and validates vacuously, staying inert below.
  local_registry_validate_bound_row_identity "$(jq -c . "$state")" "$checkout" "$worktree" || {
    rc=$?
    rm -f "$state"
    return "$rc"
  }
  registration="$(jq -c --arg checkout "$checkout" --arg worktree "$worktree" \
    --arg common "$common" --arg root "$TARGET" '
    [ .projects | to_entries[]
      | . as $project
      | select($project.value.status == "active")
      | select(($project.value.metadata.legacy.blacklisted // false) == false)
      | $project.value.checkouts[$checkout]? as $record
      | select($record != null and $record.git_common_dir == $common)
      | select(([ $record.worktrees[]? | select(.attachment_id? != null) ] | length) > 0)
      | {fleet:$project.value.fleet, project_id:$project.value.project_id,
         unavailable_roots:($project.value.unavailable_roots // []),
         release:$record.release, harnesses:$record.harnesses, checkout:$record,
         worktree:($record.worktrees[$worktree] // {root:$root})} ]
    | if length == 0 then null
      elif length == 1 then .[0]
      else error("checkout is registered by multiple Trellis projects")
      end
  ' "$state")" || {
    rm -f "$state"
    return "$TRELLIS_EX_STATE"
  }
  rm -f "$state"

  # A registry can exist for another project/fleet without opting this clone
  # in. It must not cause project mutation or an emitted warning.
  [ "$registration" != null ] || return 0
  if [ -d "$home/state/release-adoptions/$checkout" ]; then
    printf 'trellis worktree: pending group adoption for %s (%s); remedy: retry release adopt with the same selector to recover before sync/add\n' "$TARGET" "$checkout" >&2
    return "$TRELLIS_EX_CONFLICT"
  fi
  fleet="$(printf '%s\n' "$registration" | jq -r '.fleet')" || return "$TRELLIS_EX_STATE"
  project_id="$(printf '%s\n' "$registration" | jq -r '.project_id')" || return "$TRELLIS_EX_STATE"
  release="$(printf '%s\n' "$registration" | jq -r '.release // empty')" || return "$TRELLIS_EX_STATE"
  [ -n "$release" ] || return "$TRELLIS_EX_STATE"
  if printf '%s\n' "$registration" | jq -e --arg root "$TARGET" '
    (.unavailable_roots | index($root)) == null
  ' >/dev/null 2>&1; then
    :
  else
    return "$TRELLIS_EX_STATE"
  fi
  printf '%s\n' "$registration" | jq -e --arg root "$TARGET" '
    .worktree.root == $root
  ' >/dev/null 2>&1 || return "$TRELLIS_EX_STATE"
  harnesses_json="$(local_registry_normalize_harnesses "$(printf '%s\n' "$registration" | jq -c '.harnesses')")" || return "$?"
  [ "$harnesses_json" != '[]' ] || return "$TRELLIS_EX_STATE"
  # Spec 072 U5: worktree add runs this pre-add check and then the new
  # worktree's post-checkout reconcile, which verifies the release in full
  # before anything attaches. For the first of the two, a release stamp left
  # by a full verify and unchanged since stands in for the re-hash.
  if [ "$PRE_ADD" -eq 1 ] &&
     payload="$(TRELLIS_HOME="$home" release_store_release_path "$release" 2>/dev/null)" &&
     release_stamp_check "$home" "$payload"; then
    :
  else
    TRELLIS_HOME="$home" release_store_locate "$release" >/dev/null || return "$?"
  fi
  payload="$(TRELLIS_HOME="$home" release_store_release_path "$release")" || return "$?"
  payload="$payload/payload"
  [ -d "$payload" ] && [ ! -L "$payload" ] || return "$TRELLIS_EX_STATE"
  [ -x "$payload/scripts/attach-project.sh" ] || return "$TRELLIS_EX_STATE"
  owner="$home/state/attachments/$checkout/$worktree.json"
  attachment_id="$(printf '%s\n' "$registration" | jq -r '.worktree.attachment_id // empty')" || return "$TRELLIS_EX_STATE"
  expected_args=(
    "--expected-fleet" "$fleet"
    "--expected-project-id" "$project_id"
    "--expected-root" "$TARGET"
    "--expected-checkout-id" "$checkout"
    "--expected-worktree-id" "$worktree"
    "--expected-attachment-id" "$attachment_id"
    "--expected-release" "$release"
    "--expected-harnesses-json" "$harnesses_json"
  )
  if [ "$VERIFY_ONLY" -eq 1 ]; then
    if printf '%s\n' "$harnesses_json" | jq -e 'index("opencode") != null' >/dev/null 2>&1 &&
       { [ -e "$TARGET/.opencode/opencode.jsonc" ] || [ -L "$TARGET/.opencode/opencode.jsonc" ]; }; then
      printf 'verify: OpenCode sibling .opencode/opencode.jsonc conflicts with .opencode/opencode.json: %s\n' "$TARGET" >&2
      return 1
    fi
    # attachment_verify checks every owned artifact (including rendered files).
    # Bind that complete result to this exact registry worktree row and to the
    # immutable release anchor; scalar owner metadata alone is not enough.
    if [ -n "$attachment_id" ] &&
       [ -f "$owner" ] && [ ! -L "$owner" ] &&
       attachment_verify "$home" "$owner" >/dev/null 2>&1 &&
       jq -e --arg fleet "$fleet" --arg project_id "$project_id" --arg checkout "$checkout" \
         --arg worktree "$worktree" --arg attachment "$attachment_id" --arg release "$release" \
         --arg root "$TARGET" --arg payload "$payload" --argjson harnesses "$harnesses_json" '
           .status == "committed"
           and .fleet == $fleet and .project_id == $project_id
           and .checkout_id == $checkout and .worktree_id == $worktree
           and .attachment_id == $attachment
           and .project_root == $root and .worktree_root == $root
           and .release == $release
           and (if .schema_version == 2 then (.harnesses | unique | sort) == ($harnesses | unique | sort) else true end)
           and (if ($harnesses | (index("antigravity") != null or index("opencode") != null))
                then any(.artifacts[]; .path == ".agents/AGENTS.md" and .kind == "symlink")
                  and (any((.pre_existing // [])[]; .path == ".agents/AGENTS.md") | not)
                else true end)
           and ([.artifacts[]
                 | select(.path == ".trellis/runtime"
                          and .kind == "symlink"
                          and .target == $payload)] | length) == 1
         ' "$owner" >/dev/null 2>&1; then
      if [ "$QUIET" -eq 0 ]; then
        printf 'verify: attached worktree is current: %s\n' "$TARGET"
      fi
      return 0
    fi
    printf 'verify: opted-in worktree is missing its local Trellis attachment: %s\n' "$TARGET" >&2
    return 1
  fi
  # A new worktree created at, or a branch checkout moved onto, a commit that
  # predates Trellis has no .trellis.json at all: skip attach with one notice
  # and change nothing. If .trellis.json exists as a symlink (including
  # dangling) or non-regular file, fall through so attach still refuses it.
  if [ "$PRE_ADD" -eq 0 ] && { [ -z "$attachment_id" ] || [ "$POST_CHECKOUT" -eq 1 ]; } &&
     [ ! -e "$TARGET/.trellis.json" ] && [ ! -L "$TARGET/.trellis.json" ]; then
    printf 'trellis worktree: checkout has no .trellis.json manifest; skipping attach: %s\n' "$TARGET" >&2
    return 0
  fi
  if printf '%s\n' "$harnesses_json" | jq -e 'index("opencode") != null' >/dev/null 2>&1 &&
     { [ -e "$TARGET/.opencode/opencode.jsonc" ] || [ -L "$TARGET/.opencode/opencode.jsonc" ]; }; then
    printf 'trellis worktree: OpenCode sibling .opencode/opencode.jsonc conflicts with .opencode/opencode.json at %s\n' "$TARGET" >&2
    return "$TRELLIS_EX_CONFLICT"
  fi
  # A target row with an attachment ID is an explicit repair request. A new
  # worktree may inherit this checkout's attachment only from a fully verified
  # sibling, never from scalar registry metadata alone.
  # The donor fast path honours this proof only from this process (pid), for
  # the exact owner bytes judged here and this release. Never inherit one.
  _ATTACHMENT_DONOR_PROOF=""
  export -n _ATTACHMENT_DONOR_PROOF
  donor_candidates=""
  if [ -z "$attachment_id" ] && [ "$PRE_ADD" -eq 0 ] &&
     grep -q '^attach_donor_select_canonical()' "$payload/scripts/attach-project.sh" 2>/dev/null; then
    # Once per boundary: this payload's attach admits the donor itself, under
    # its transaction locks, from these registry-ordered candidates (and
    # falls back to this same selection on a fast miss). Verify none here.
    donor_candidates="$(printf '%s\n' "$registration" | jq -c '
      [ .checkout.worktrees | to_entries[]
        | select((.value.attachment_id? | type == "string"))
        | {worktree_id:.key, root:.value.root, attachment_id:.value.attachment_id} ]')" || return "$TRELLIS_EX_STATE"
    if [ "$donor_candidates" = '[]' ]; then
      printf 'trellis worktree: invalid donor ownership in %s/state/attachments/%s for %s; remedy: restore a verified committed sibling before sync/add\n' "$home" "$checkout" "$TARGET" >&2
      return "$TRELLIS_EX_STATE"
    fi
    # Only the conflict diagnostic below reads this; it verifies nothing.
    donor_owner="$home/state/attachments/$checkout/$(printf '%s\n' "$donor_candidates" | jq -r '.[0].worktree_id').json"
    donor_args=("--donor-candidates" "$donor_candidates")
  elif [ -z "$attachment_id" ] || [ "$PRE_ADD" -eq 1 ]; then
    donor_ok=0
    # Match attach_donor_select_canonical: finish an in-flight verification,
    # but start no new sibling after the 15-minute checkout lock budget.
    local deadline=$((SECONDS + 900))
    while IFS=$'\t' read -r donor_worktree donor_root donor_attachment; do
      [ -n "$donor_worktree" ] && [ -n "$donor_root" ] && [ -n "$donor_attachment" ] || continue
      if [ "$SECONDS" -ge "$deadline" ]; then
        if [ "$PRE_ADD" -eq 1 ]; then
          printf 'trellis worktree: no usable sibling to copy the attachment from after 15 minutes, stopped looking; no worktree created from %s; remedy: run trellis doctor and repair a sibling it names, then retry trellis worktree add\n' "$TARGET" >&2
        else
          printf 'trellis worktree: no usable sibling to copy the attachment from after 15 minutes, stopped looking; %s is not attached; remedy: run trellis doctor and repair a sibling it names, then trellis worktree sync %q\n' "$TARGET" "$TARGET" >&2
        fi
        return "$TRELLIS_EX_UNAVAILABLE"
      fi
      donor_owner="$home/state/attachments/$checkout/$donor_worktree.json"
      [ -f "$donor_owner" ] && [ ! -L "$donor_owner" ] || continue
      [ "$(_attachment_mode "$donor_owner")" = 600 ] || continue
      donor_identity="$(local_registry_identity_for_root "$donor_root" 2>/dev/null)" || continue
      donor_checkout="$(printf '%s\n' "$donor_identity" | jq -r '.checkout_id')" || continue
      donor_worktree_actual="$(printf '%s\n' "$donor_identity" | jq -r '.worktree_id')" || continue
      donor_root_actual="$(printf '%s\n' "$donor_identity" | jq -r '.root')" || continue
      donor_common="$(printf '%s\n' "$donor_identity" | jq -r '.git_common_dir')" || continue
      [ "$donor_checkout" = "$checkout" ] &&
        [ "$donor_common" = "$common" ] &&
        [ "$donor_worktree_actual" = "$donor_worktree" ] &&
        [ "$donor_root_actual" = "$donor_root" ] || continue
      donor_digest="$(attachment_verify_donor "$home" "$donor_owner" 2>/dev/null)" || continue
      jq -e --arg fleet "$fleet" --arg project_id "$project_id" --arg checkout "$checkout" \
        --arg worktree "$donor_worktree" --arg attachment "$donor_attachment" \
        --arg root "$donor_root" --arg release "$release" --arg payload "$payload" '
          .status == "committed"
          and .fleet == $fleet and .project_id == $project_id
          and .checkout_id == $checkout and .worktree_id == $worktree
          and .attachment_id == $attachment
          and .project_root == $root and .worktree_root == $root
          and .release == $release
          and ([.artifacts[]
                | select(.path == ".trellis/runtime"
                         and .kind == "symlink"
                         and .target == $payload)] | length) == 1
        ' "$donor_owner" >/dev/null 2>&1 || continue
      donor_ok=1
      _ATTACHMENT_DONOR_PROOF="$$"$'\t'"$donor_owner"$'\t'"$donor_digest"$'\t'"$release"
      donor_args=(
        "--expected-donor-root" "$donor_root"
        "--expected-donor-checkout-id" "$checkout"
        "--expected-donor-worktree-id" "$donor_worktree"
        "--expected-donor-attachment-id" "$donor_attachment"
        "--expected-donor-release" "$release"
        "--expected-donor-harnesses-json" "$harnesses_json"
      )
      break
    done < <(printf '%s\n' "$registration" | jq -r --arg worktree "$worktree" '
      .checkout.worktrees
      | to_entries[]
      | select((.value.attachment_id? | type == "string"))
      | [.key, .value.root, .value.attachment_id] | @tsv
    ')
    [ "$donor_ok" -eq 1 ] || {
      printf 'trellis worktree: invalid donor ownership in %s/state/attachments/%s for %s; remedy: restore a verified committed sibling before sync/add\n' "$home" "$checkout" "$TARGET" >&2
      return "$TRELLIS_EX_STATE"
    }
  fi
  while IFS= read -r harness; do
    [ -n "$harness" ] || continue
    attach_args+=("--harness" "$harness")
  done < <(printf '%s\n' "$harnesses_json" | jq -r '.[]')
  # Pre-add has no target yet: check the donor plan before creating a tree or
  # branch. An ordinary seed leaves the exclude preflight to the recorded
  # payload; only its refusal needs the newer invoking code's diagnosis.
  if [ "$PRE_ADD" -eq 1 ]; then
    # The record of a removed worktree would refuse that plan; retire it first.
    (
      set +e +o pipefail
      . "$script_dir/attach-project.sh" && attach_retire_missing_owners_unlocked "$home" "$identity"
    ) || :
    seed_exclude_diagnostic "$script_dir" "$donor_owner" "$payload" "$harnesses_json" \
      "$home" "$checkout" "$common" "$release" "$TARGET" "$donor_owner"$'\t'"$donor_digest" || return "$?"
    return 0
  fi
  if [ -n "$attachment_id" ]; then
    if attachment_verify "$home" "$owner"; then :; else
      rc=$?
      printf 'trellis worktree: owned-artifact refusal at %s for %s; remedy: restore exact recorded artifacts before sync\n' "$owner" "$TARGET" >&2
      return "$rc"
    fi
  fi
  # Load only the release just verified here, not an invoking checkout's attach.
  # Keep its memo in this fork tree: no exec or caller-supplied PID handoff.
  verified_memo="$_TRELLIS_RELEASE_STORE_VERIFY_MEMO"
  (
    set +e
    set +o pipefail
    . "$payload/scripts/attach-project.sh" || exit "$?"
    _TRELLIS_RELEASE_STORE_VERIFY_MEMO="$verified_memo"
    if [ "$QUIET" -eq 1 ]; then
      TRELLIS_HOME="$home" attach_cmd_attach --home "$home" \
        --fleet "$fleet" --release "$release" "${expected_args[@]}" "${donor_args[@]+"${donor_args[@]}"}" \
        "${attach_args[@]}" "$TARGET" >/dev/null
    else
      TRELLIS_HOME="$home" attach_cmd_attach --home "$home" \
        --fleet "$fleet" --release "$release" "${expected_args[@]}" "${donor_args[@]+"${donor_args[@]}"}" \
        "${attach_args[@]}" "$TARGET"
    fi
  ) || rc=$?
  rc="${rc:-0}"
  if [ "$rc" -eq "$TRELLIS_EX_CONFLICT" ]; then
    seed_exclude_diagnostic "$script_dir" "${donor_owner:-$owner}" "$payload" "$harnesses_json" \
      "$home" "$checkout" "$common" "$release" "$TARGET" || :
  fi
  return "$rc"
}

attachment_reconcile
exit $?
