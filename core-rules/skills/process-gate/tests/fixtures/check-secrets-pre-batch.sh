#!/usr/bin/env bash
# Gate 2: Secrets scan over the diff range.
# Usage: check-secrets.sh [--range=<gitspec>]

set -euo pipefail

SKILL_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=../../scripts/lib/common.sh
. "$SKILL_DIR/scripts/lib/common.sh"

# Skip rules are authority only when declared in the range-base config, not
# supplied by the caller's environment.
unset PROCESS_GATE_SECRETS_SKIP_PATHS
pg_load_config "$@" || exit 1
RANGE="$(pg_parse_range "$@")"
PROJECT_DIR="$(pg_project_dir)"
cd "$PROJECT_DIR"
# The allowlist is gate config: read it at the range BASE (pg_load_config), so
# a range cannot allowlist the secret it adds.
GATED_BASE="$PG_CONFIG_BASE"

# Patterns: name|regex (regex evaluated with grep -E on the diff added-lines stream)
PATTERNS=(
  "AWS access key|AKIA[0-9A-Z]{16}"
  "AWS secret|aws_secret_access_key[[:space:]]*=[[:space:]]*['\"]?[A-Za-z0-9/+=]{40}"
  "Generic API key|(api[_-]?key|secret[_-]?key|access[_-]?token)[[:space:]]*[:=][[:space:]]*['\"][A-Za-z0-9_-]{20,}['\"]"
  "Private key block|-----BEGIN [A-Z ]*PRIVATE KEY-----"
  "GitHub token (ghp)|ghp_[A-Za-z0-9]{36}"
  "GitHub PAT|github_pat_[A-Za-z0-9_]{82}"
  "Slack token|xox[baprs]-[A-Za-z0-9-]{10,}"
  "Stripe live key|sk_live_[A-Za-z0-9]{24,}"
  "Anthropic key|sk-ant-[A-Za-z0-9_-]{40,}"
  "OpenAI key|sk-[A-Za-z0-9]{48}"
  "Signed storage URL|X-(Goog|Amz)-Signature(=|%3[Dd])[0-9A-Fa-f]{64,}"
  "Azure signed URL|([?&;]|u0026|%26|%3[Ff])sig(=|%3[Dd])([A-Za-z0-9+/]|%(25)?2[BbFf]){43}(=|%(25)?3[Dd])"
  "Signed CDN URL|([?&;]|u0026|%26|%3[Ff])Signature(=|%3[Dd])([A-Za-z0-9~_+/=-]|%(25)?(2[BbFf]|3[Dd]|7[Ee])){64,}"
  "DB connection w/ password|(postgres|postgresql|mysql|mongodb|redis)://[^:@/]+:[^@/]+@"
)
_CS_COMBINED_RE=""
for _cs_pat in "${PATTERNS[@]}"; do
  _CS_COMBINED_RE="${_CS_COMBINED_RE:+$_CS_COMBINED_RE|}(${_cs_pat#*|})"
done
unset _cs_pat

# Allowlist (optional): project-owned overlay first, legacy fallback read-only.
# Resolved the way run-all.sh resolves local validators (CODEX_PROJECT_DIR
# prefers .agents, CLAUDE_PROJECT_DIR prefers .claude, else .agents first).
# `.claude/skills/process-gate` is linked read-only to the release runtime at
# attach time, so a project allowlist there refuses attach with exit 3; the
# overlay `process-gate-local` is project-owned and never linked.
OVERLAY_CANDIDATES=()
LEGACY_CANDIDATES=()
if [ -n "${CODEX_PROJECT_DIR:-}" ]; then
  OVERLAY_CANDIDATES=(
    "$PROJECT_DIR/.agents/skills/process-gate-local/secrets-allowlist.txt"
    "$PROJECT_DIR/.claude/skills/process-gate-local/secrets-allowlist.txt"
  )
  LEGACY_CANDIDATES=(
    "$PROJECT_DIR/.agents/skills/process-gate/secrets-allowlist.txt"
    "$PROJECT_DIR/.claude/skills/process-gate/secrets-allowlist.txt"
  )
elif [ -n "${CLAUDE_PROJECT_DIR:-}" ]; then
  OVERLAY_CANDIDATES=(
    "$PROJECT_DIR/.claude/skills/process-gate-local/secrets-allowlist.txt"
    "$PROJECT_DIR/.agents/skills/process-gate-local/secrets-allowlist.txt"
  )
  LEGACY_CANDIDATES=(
    "$PROJECT_DIR/.claude/skills/process-gate/secrets-allowlist.txt"
    "$PROJECT_DIR/.agents/skills/process-gate/secrets-allowlist.txt"
  )
else
  OVERLAY_CANDIDATES=(
    "$PROJECT_DIR/.agents/skills/process-gate-local/secrets-allowlist.txt"
    "$PROJECT_DIR/.claude/skills/process-gate-local/secrets-allowlist.txt"
  )
  LEGACY_CANDIDATES=(
    "$PROJECT_DIR/.agents/skills/process-gate/secrets-allowlist.txt"
    "$PROJECT_DIR/.claude/skills/process-gate/secrets-allowlist.txt"
  )
fi
# Only regular-file blobs at the range base are authority; a rejected path
# that exists locally (untracked, excluded, symlinked or new in the range) warns
# once. An allowlist present at the base but not a regular file, or reached
# through a symlinked ancestor (symlink, tree, failed lookup), refuses the scan
# rather than falling back.
committed_allowlist() {
  local candidate rel rc
  for candidate in "$@"; do
    rel="${candidate#"$PROJECT_DIR/"}"
    rc=0
    pg_base_path "$PROJECT_DIR" "$GATED_BASE" "$rel" || rc=$?
    case "$rc" in
      0) printf '%s' "$candidate"; return ;;
      1) ;;
      *)
        printf 'check-secrets: allowlist %s at the range base is not a regular file, or is reached through a symlink; refusing scan\n' "$rel" >&2
        return 1
        ;;
    esac
    if [ -e "$candidate" ] || [ -L "$candidate" ]; then
      printf 'check-secrets: ignored allowlist %s (not a blob at the range base)\n' "$rel" >&2
    fi
  done
}
OVERLAY_ALLOWLIST="$(committed_allowlist "${OVERLAY_CANDIDATES[@]}")"
LEGACY_ALLOWLIST="$(committed_allowlist "${LEGACY_CANDIDATES[@]}")"
ALLOW_ENTRIES=()
_cs_allow_source=""
if [ -n "$OVERLAY_ALLOWLIST" ]; then
  _cs_allow_source="$OVERLAY_ALLOWLIST"
elif [ -n "$LEGACY_ALLOWLIST" ]; then
  _cs_allow_source="$LEGACY_ALLOWLIST"
fi
if [ -n "$_cs_allow_source" ]; then
  _cs_rel="${_cs_allow_source#"$PROJECT_DIR/"}"
  _cs_content="$(git show "$GATED_BASE:$_cs_rel")" || exit 1
  while IFS= read -r line; do
    line="${line%%#*}"
    line="$(printf "%s" "$line" | awk '{$1=$1};1')"
    [ -z "$line" ] && continue
    ALLOW_ENTRIES+=("$line")
  done <<< "$_cs_content"
fi
# Legacy fallback is read-only and deprecated: name both paths once on stderr.
# When the overlay wins the legacy file is ignored but still noticed.
if [ -n "$LEGACY_ALLOWLIST" ]; then
  _cs_new_path="$OVERLAY_ALLOWLIST"
  if [ -z "$_cs_new_path" ]; then
    _cs_new_path="${OVERLAY_CANDIDATES[0]}"
  fi
  printf 'check-secrets: deprecated allowlist %s; move it to %s\n' "$LEGACY_ALLOWLIST" "$_cs_new_path" >&2
fi
unset _cs_rel _cs_content _cs_allow_source _cs_new_path

path_glob_matches() {
  local path="$1" pattern="$2" part="${1%%/*}" glob="${2%%/*}"
  if [ "$glob" = '**' ]; then
    [ "$pattern" != '**' ] || return 0
    path_glob_matches "$path" "${pattern#*/}" && return 0
    case "$path" in */*) path_glob_matches "${path#*/}" "$pattern" && return 0 ;; esac
    return 1
  fi
  # Match one segment only; '*' and '?' cannot consume a slash.
  # shellcheck disable=SC2053 # $glob is deliberately an unquoted pattern
  [[ "$part" == $glob ]] || return 1
  case "$pattern" in
    */*) case "$path" in */*) path_glob_matches "${path#*/}" "${pattern#*/}" ;; *) return 1 ;; esac ;;
    *) [[ "$path" != */* ]] ;;
  esac
}

is_skipped() {
  local pat
  for pat in ${PROCESS_GATE_SECRETS_SKIP_PATHS[@]+"${PROCESS_GATE_SECRETS_SKIP_PATHS[@]}"}; do
    [ -n "$pat" ] && path_glob_matches "$1" "$pat" && return 0
  done
  return 1
}

is_allowed() {
  local file="$1" hit="$2"
  local entry pat
  # Iterate via the `${arr[@]+...}` expansion so bash 3.2 (macOS default)
  # does not trip its empty-array + set -u bug. Without this guard, a project
  # with no allowlist file crashes here before any finding can be emitted.
  for entry in ${ALLOW_ENTRIES[@]+"${ALLOW_ENTRIES[@]}"}; do
    pat="${entry#*:}"
    epath="${entry%%:*}"
    if [[ "$entry" == *:* ]] && [ -n "$epath" ] && [ -n "$pat" ] &&
       [ "$file" = "$epath" ] && printf "%s" "$hit" | grep -qE "$pat"; then
      return 0
    fi
  done
  return 1
}

worst="pass"
findings=()

# Paths/status come only from Git's NUL-delimited list, never text diff headers.
# Normal paths batch into chunked literal-path diffs keyed by exact expected
# `diff --git a/<path> b/<path>` headers and hunk line counts, so an added line
# resembling `+++ b/...` or `diff --git ...` inside a hunk can never redirect
# attribution. Paths with control characters, quotes or backslashes use their
# own single-file literal-path diff.
_cs_work="$(mktemp -d "${TMPDIR:-/tmp}/check-secrets.XXXXXX")"
LOOKUP="$_cs_work/lookup"
_cs_paths="$_cs_work/paths"
umask 077
# shellcheck disable=SC2154  # assigned inside the trap
trap 'rc=$?; rm -rf "${_cs_work:?}"; exit "$rc"' EXIT

# Binary diffs have no added-line hunks. Read the new Git blob, not the
# working tree, and scan its bytes with the same patterns and allowlist.
scan_binary_blob() {
  local file="$1" expected="$2" rec count=0 meta="" raw_path=""
  local old_mode new_mode old_oid new_oid status pattern name regex grep_rc hit
  if ! git diff --raw --no-renames --no-abbrev -z "$RANGE" -- ":(top,literal)$file" > "$_cs_work/raw"; then
    pg_log fail "Secrets (range=$RANGE): scan incomplete; cannot identify binary blob: $file"
    return 1
  fi
  while IFS= read -r -d '' rec; do
    count=$((count + 1))
    case "$count" in 1) meta="$rec" ;; 2) raw_path="$rec" ;; esac
  done < "$_cs_work/raw"
  if [ "$count" -ne 2 ] || [ "$raw_path" != "$file" ]; then
    pg_log fail "Secrets (range=$RANGE): scan incomplete; cannot identify binary blob: $file"
    return 1
  fi
  IFS=' ' read -r old_mode new_mode old_oid new_oid status <<< "$meta"
  if [[ ! "$old_mode" =~ ^:(000000|100644|100755|120000|160000)$ ]] ||
     [[ ! "$new_mode" =~ ^(100644|100755|120000)$ ]] ||
     [[ ! "$old_oid" =~ ^[a-f0-9]{40}([a-f0-9]{24})?$ ]] ||
     [[ ! "$new_oid" =~ ^[a-f0-9]{40}([a-f0-9]{24})?$ ]] || [ "$status" != "$expected" ] ||
     ! git cat-file blob "$new_oid" > "$_cs_work/blob"; then
    pg_log fail "Secrets (range=$RANGE): scan incomplete; cannot read binary blob: $file"
    return 1
  fi
  for pattern in "${PATTERNS[@]}"; do
    name="${pattern%%|*}"; regex="${pattern#*|}"
    grep_rc=0
    LC_ALL=C grep -aoE -- "$regex" "$_cs_work/blob" > "$_cs_work/hits" || grep_rc=$?
    case "$grep_rc" in
      0|1) ;;
      *) pg_log fail "Secrets (range=$RANGE): scan incomplete; cannot scan binary blob: $file"; return 1 ;;
    esac
    while IFS= read -r hit; do
      [ -n "$hit" ] || continue
      is_allowed "$file" "$hit" && continue
      findings+=("$file:binary — $name")
      worst=fail
      break
    done < "$_cs_work/hits"
  done
}

# Invariant: diff failure must never be reported as an empty clean scan; unresolvable
# range or misrouted repository aborts with a preflight failure. Capture exit status before lookup.
_cs_diff_err="$_cs_work/err"
# `if !` rather than a bare call: under `set -e` a failing git aborts the script
# before the diagnostic below can run, which fails closed but says nothing.
# `|| _cs_diff_rc=$?` rather than `if ! ...; then _cs_diff_rc=$?`: inside the
# then-branch of `if !`, `$?` is the negation's status (0), not git's.
_cs_diff_rc=0
git diff --no-color --unified=0 "$RANGE" 2>"$_cs_diff_err" > /dev/null || _cs_diff_rc=$?
if [ "$_cs_diff_rc" -ne 0 ]; then
  printf 'check-secrets: could not resolve the diff for range %s (git exit %s) — refusing to report a verdict\n' \
    "$RANGE" "$_cs_diff_rc" >&2
  sed 's/^/check-secrets: git: /' "$_cs_diff_err" >&2
  rm -f "$_cs_diff_err"
  pg_log fail "Secrets (range=$RANGE): diff unresolvable; scan did not run"
  exit 1
fi
rm -f "$_cs_diff_err"

if ! git diff --no-renames --name-status -z "$RANGE" > "$_cs_paths"; then
  pg_log fail "Secrets (range=$RANGE): changed paths unavailable; scan did not run"
  exit 1
fi

if ! git diff --no-renames --numstat -z "$RANGE" > "$_cs_work/numstat"; then
  pg_log fail "Secrets (range=$RANGE): scan incomplete; cannot classify changed paths"
  exit 1
fi
_CS_BINARY_FILES=()
while IFS= read -r -d '' _cs_numstat; do
  case "$_cs_numstat" in
    $'-\t-\t'*) _CS_BINARY_FILES+=("${_cs_numstat#$'-\t-\t'}") ;;
  esac
done < "$_cs_work/numstat"

_cs_is_binary() {
  [ "${#_CS_BINARY_FILES[@]}" -gt 0 ] || return 1
  local bf
  for bf in "${_CS_BINARY_FILES[@]}"; do
    [ "$bf" = "$1" ] && return 0
  done
  return 1
}

_CS_FILES=()
_CS_STATUS=()
_CS_KIND=()
_CS_PATH_FINDING=()
_CS_BATCH_IDXS=()
_CS_SINGLE_IDXS=()
_cs_n=0
_cs_has_text=false

while IFS= read -r -d '' _cs_change; do
  if ! IFS= read -r -d '' file; then
    pg_log fail "Secrets (range=$RANGE): scan incomplete; malformed changed-path record"
    exit 1
  fi
  case "$_cs_change" in
    A|M|D|T|U|X|B) ;;
    *) pg_log fail "Secrets (range=$RANGE): scan incomplete; unknown changed-path status"; exit 1 ;;
  esac
  is_skipped "$file" && continue
  _cs_pf=""
  case "$file" in
    .env|.env.*|*.pem|*.key|*.keystore|*.p12|*.pfx|*/secrets/*)
      if [ "$file" != .env.example ] && ! [[ "$file" == *.example ]] && ! [[ "$file" == *.sample ]] && ! [[ "$file" == *.template ]]; then
        _cs_pf="$file: secret-bearing path committed"
      fi
      ;;
  esac
  _cs_kind="batch"
  case "$_cs_change" in
    A|M|T)
      if _cs_is_binary "$file"; then
        _cs_kind="binary"
      fi
      ;;
  esac
  if [ "$_cs_kind" != "binary" ]; then
    _cs_has_text=true
    case "$file" in
      *[[:cntrl:]\"\\]*) _cs_kind="single"; _CS_SINGLE_IDXS+=("$_cs_n") ;;
      *) _CS_BATCH_IDXS+=("$_cs_n") ;;
    esac
  fi
  _CS_FILES[_cs_n]="$file"
  _CS_STATUS[_cs_n]="$_cs_change"
  _CS_KIND[_cs_n]="$_cs_kind"
  _CS_PATH_FINDING[_cs_n]="$_cs_pf"
  _cs_n=$((_cs_n + 1))
done < "$_cs_paths"

: > "$LOOKUP"

# Batched diff + hunk-counted added-line lookup across normal text paths.
_cs_batch_total="${#_CS_BATCH_IDXS[@]}"
_cs_batch_off=0
while [ "$_cs_batch_off" -lt "$_cs_batch_total" ]; do
  _cs_chunk_specs=()
  : > "$_cs_work/map"
  _cs_chunk_end=$((_cs_batch_off + 400))
  [ "$_cs_chunk_end" -le "$_cs_batch_total" ] || _cs_chunk_end="$_cs_batch_total"
  _cs_j="$_cs_batch_off"
  while [ "$_cs_j" -lt "$_cs_chunk_end" ]; do
    _cs_idx="${_CS_BATCH_IDXS[_cs_j]}"
    _cs_f="${_CS_FILES[_cs_idx]}"
    _cs_st="${_CS_STATUS[_cs_idx]}"
    _cs_req=0
    case "$_cs_st" in A|M|T) _cs_req=1 ;; esac
    printf '%s\t%s\t%s\n' "$_cs_idx" "$_cs_req" "$_cs_f" >> "$_cs_work/map"
    _cs_chunk_specs+=(":(top,literal)$_cs_f")
    _cs_j=$((_cs_j + 1))
  done
  _cs_batch_off="$_cs_chunk_end"

  _cs_lookup_pipeline_rc=0
  git -c core.quotePath=false diff --no-renames --no-ext-diff --no-textconv \
    --inter-hunk-context=0 --submodule=short \
    --src-prefix=a/ --dst-prefix=b/ --no-color --unified=0 "$RANGE" \
    -- "${_cs_chunk_specs[@]}" > "$_cs_work/diff" || _cs_lookup_pipeline_rc=$?
  rm -f "$_cs_work/missing"
  if [ "$_cs_lookup_pipeline_rc" -eq 0 ]; then
    awk -v dir="$_cs_work" '
      NR == FNR {
        t1 = index($0, "\t")
        idx = substr($0, 1, t1 - 1)
        rest = substr($0, t1 + 1)
        t2 = index(rest, "\t")
        req = substr(rest, 1, t2 - 1) + 0
        p = substr(rest, t2 + 1)
        hdr["diff --git a/" p " b/" p] = idx
        order[++n_map] = idx
        need[idx] = req
        path_of[idx] = p
        next
      }
      old_rem > 0 || new_rem > 0 {
        if ($0 ~ /^\+/ && new_rem > 0) {
          printf "%s:%d\t%s\n", cur, line, substr($0, 2)
          line++
          new_rem--
          next
        }
        if ($0 ~ /^-/ && old_rem > 0) {
          old_rem--
          next
        }
        if ($0 ~ /^\\/) next
      }
      ($0 in hdr) {
        cur = hdr[$0]
        seen[cur] = 1
        old_rem = 0
        new_rem = 0
        next
      }
      cur != "" && /^@@ -/ {
        old_spec = $2; new_spec = $3
        c1 = index(old_spec, ",")
        old_rem = (c1 > 0) ? substr(old_spec, c1 + 1) + 0 : 1
        c2 = index(new_spec, ",")
        if (c2 > 0) {
          line = substr(new_spec, 2, c2 - 2) + 0
          new_rem = substr(new_spec, c2 + 1) + 0
        } else {
          line = substr(new_spec, 2) + 0
          new_rem = 1
        }
        next
      }
      END {
        for (i = 1; i <= n_map; i++) {
          k = order[i]
          if (need[k] && !(k in seen)) {
            missing_file = dir "/missing"
            printf "%s\n", path_of[k] > missing_file
            close(missing_file)
            exit 91
          }
        }
      }
    ' "$_cs_work/map" "$_cs_work/diff" > "$_cs_work/chunk_lookup" || _cs_lookup_pipeline_rc=$?
    if [ "$_cs_lookup_pipeline_rc" -eq 91 ]; then
      _cs_missing=""
      if [ -f "$_cs_work/missing" ]; then
        IFS= read -r _cs_missing < "$_cs_work/missing" || [ -n "$_cs_missing" ] || _cs_missing=""
      fi
      pg_log fail "Secrets (range=$RANGE): scan incomplete; added/modified path has no diff: $_cs_missing"
      exit 1
    fi
    if [ "$_cs_lookup_pipeline_rc" -eq 0 ]; then
      cat "$_cs_work/chunk_lookup" >> "$LOOKUP" || _cs_lookup_pipeline_rc=$?
    fi
  fi
  if [ "$_cs_lookup_pipeline_rc" -ne 0 ]; then
    printf 'check-secrets: could not build the added-line lookup for range %s (pipeline exit %s) — refusing to report a verdict\n' \
      "$RANGE" "$_cs_lookup_pipeline_rc" >&2
    pg_log fail "Secrets (range=$RANGE): lookup failed; scan did not run"
    exit 1
  fi
done

# Single-file fallback for paths containing control chars, quotes or backslashes.
for _cs_idx in ${_CS_SINGLE_IDXS[@]+"${_CS_SINGLE_IDXS[@]}"}; do
  file="${_CS_FILES[_cs_idx]}"
  _cs_change="${_CS_STATUS[_cs_idx]}"
  _cs_lookup_pipeline_rc=0
  git diff --no-ext-diff --no-textconv --inter-hunk-context=0 --submodule=short \
    --no-color --unified=0 "$RANGE" -- ":(top,literal)$file" \
    > "$_cs_work/diff" || _cs_lookup_pipeline_rc=$?
  if [ "$_cs_lookup_pipeline_rc" -eq 0 ]; then
    case "$_cs_change" in
      A|M|T)
        if [ ! -s "$_cs_work/diff" ]; then
          pg_log fail "Secrets (range=$RANGE): scan incomplete; added/modified path has no diff: $file"
          exit 1
        fi
        ;;
    esac
    awk -v idx="$_cs_idx" 'BEGIN{line=0; hunk=0}
        /^@@ / {match($0, /\+[0-9]+/); line=substr($0,RSTART+1,RLENGTH-1)+0; hunk=1; next}
        hunk && /^\+/ {printf "%s:%d\t%s\n", idx, line, substr($0,2); line++}' \
      "$_cs_work/diff" >> "$LOOKUP" || _cs_lookup_pipeline_rc=$?
  fi
  if [ "$_cs_lookup_pipeline_rc" -ne 0 ]; then
    printf 'check-secrets: could not build the added-line lookup for range %s (pipeline exit %s) — refusing to report a verdict\n' \
      "$RANGE" "$_cs_lookup_pipeline_rc" >&2
    pg_log fail "Secrets (range=$RANGE): lookup failed; scan did not run"
    exit 1
  fi
done

_cs_any_text_hit=false
if [ "$_cs_has_text" = true ]; then
  _cs_lookup_parse_rc=0
  awk '{sub(/^[^\t]*\t/, ""); print "+"$0}' "$LOOKUP" > "$_cs_work/added" || _cs_lookup_parse_rc=$?
  if [ "$_cs_lookup_parse_rc" -ne 0 ]; then
    printf 'check-secrets: could not parse the added-line lookup for range %s (awk exit %s) — refusing to report a verdict\n' \
      "$RANGE" "$_cs_lookup_parse_rc" >&2
    pg_log fail "Secrets (range=$RANGE): lookup parse failed; scan did not run"
    exit 1
  fi
  if [ -s "$_cs_work/added" ]; then
    _cs_grep_rc=0
    grep -qE -- "$_CS_COMBINED_RE" "$_cs_work/added" || _cs_grep_rc=$?
    case "$_cs_grep_rc" in
      0)
        _cs_any_text_hit=true
        awk -v dir="$_cs_work" '{
          c = index($0, ":")
          idx = substr($0, 1, c - 1)
          out = dir "/lk." idx
          if (prev_out != "" && out != prev_out) close(prev_out)
          print substr($0, c + 1) >> out
          prev_out = out
        }
        END { if (prev_out != "") close(prev_out) }' "$LOOKUP"
        ;;
      1) ;;
      *)
        pg_log fail "Secrets (range=$RANGE): scan incomplete; pattern prefilter failed (grep exit $_cs_grep_rc)"
        exit 1
        ;;
    esac
  fi
fi

for ((_cs_i = 0; _cs_i < _cs_n; _cs_i++)); do
  file="${_CS_FILES[_cs_i]}"
  _cs_change="${_CS_STATUS[_cs_i]}"
  if [ -n "${_CS_PATH_FINDING[_cs_i]}" ]; then
    findings+=("${_CS_PATH_FINDING[_cs_i]}")
    worst=fail
  fi
  if [ "${_CS_KIND[_cs_i]}" = "binary" ]; then
    scan_binary_blob "$file" "$_cs_change" || exit 1
    continue
  fi
  if [ "$_cs_any_text_hit" = true ] && [ -s "$_cs_work/lk.$_cs_i" ]; then
    added_lines="$(awk '{sub(/^[^\t]*\t/, ""); print "+"$0}' "$_cs_work/lk.$_cs_i")"
    if [ -n "$added_lines" ]; then
      _cs_grep_rc=0
      grep -qE -- "$_CS_COMBINED_RE" <<< "$added_lines" || _cs_grep_rc=$?
      case "$_cs_grep_rc" in
        0)
          for _cs_pat in "${PATTERNS[@]}"; do
            name="${_cs_pat%%|*}"; regex="${_cs_pat#*|}"
            while IFS= read -r hit; do
              [ -z "$hit" ] && continue
              lineno="$(awk -F'\t' -v h="$hit" 'index(substr($0,index($0,"\t")+1), h) {print $1; exit}' "$_cs_work/lk.$_cs_i")"
              if is_allowed "$file" "$hit"; then
                continue
              fi
              findings+=("${file:-?}:${lineno:-?} — $name")
              worst="fail"
            done < <(printf "%s" "$added_lines" | grep -oE -- "$regex" | sort -u)
          done
          ;;
        1) ;;
        *)
          pg_log fail "Secrets (range=$RANGE): scan incomplete; pattern prefilter failed (grep exit $_cs_grep_rc)"
          exit 1
          ;;
      esac
    fi
  fi
done

case "$worst" in
  pass) pg_log pass "Secrets (range=$RANGE)" ;;
  warn) pg_log warn "Secrets (range=$RANGE)"; for f in "${findings[@]}"; do pg_finding "$f"; done ;;
  fail) pg_log fail "Secrets (range=$RANGE)"; for f in "${findings[@]}"; do pg_finding "$f"; done ;;
esac

pg_exit_code "$worst"
