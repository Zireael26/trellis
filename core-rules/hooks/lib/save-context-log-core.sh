#!/usr/bin/env bash
# Shared context-log writer. Inputs: harness-local deps path and claude|codex.
# Resolve the canonical checkout even from a worktree. Atomically replace the
# log with branch, changed files, open todos, and recent transcript excerpts.
# Codex Stop uses the transcript/output memo; Claude PreCompact always writes.

INPUT=$(cat 2>/dev/null || true)

# Source the adapter's harness-local dependency library, then require jq.
__se_lib="$1"
[ -f "$__se_lib" ] || { echo "save-context-log: missing sibling lib at $__se_lib — re-run sync-hooks" >&2; exit 1; }
# shellcheck source=lib/deps.sh disable=SC1090
. "$__se_lib"
if [ "$2" = codex ]; then
  _se_load_heavy || { echo "save-context-log: missing sibling lib deps-heavy.sh beside $__se_lib — re-run sync-hooks" >&2; exit 1; }
fi
_se_require_jq "save-context-log"

# --- Envelope validation: PROJECT_DIR must be a directory; transcript_path,
# if present, must exist. A malformed envelope errors loudly to stderr instead
# of silently writing a meaningless context-log.
PROJECT_DIR="${CODEX_PROJECT_DIR:-${CLAUDE_PROJECT_DIR:-$PWD}}"
if [ -z "$PROJECT_DIR" ] || [ ! -d "$PROJECT_DIR" ]; then
  echo "save-context-log: PROJECT_DIR not a directory ('$PROJECT_DIR') — malformed envelope; skipping" >&2
  exit 1
fi
# Malformed JSON envelope must return 1 before any write.
TRANSCRIPT=""
if [ -n "$INPUT" ]; then
  case "$INPUT" in
    *[![:space:]]*)
      # One parse (T61) for both former checks: `jq -e .` (the last document
      # is neither null nor false) and `.transcript_path // empty` (every
      # document is an object or null).
      if ! TRANSCRIPT=$(printf '%s' "$INPUT" | jq -rs '
        if (.[-1] == null or .[-1] == false) then ("" | halt_error(1))
        else (.[] | .transcript_path // .transcriptPath // empty) end'); then
        echo "save-context-log: malformed envelope JSON — parse error; skipping" >&2
        exit 1
      fi
      ;;
  esac
fi
if [ -n "$TRANSCRIPT" ] && [ ! -f "$TRANSCRIPT" ]; then
  echo "save-context-log: transcript_path '$TRANSCRIPT' does not exist — malformed envelope; skipping" >&2
  exit 1
fi

# Resolve to the canonical repo root — survives worktree cleanup. Falls back
# to PROJECT_DIR outside a git repo (no worktree concern there).
REPO_ROOT=$(_se_repo_root "$PROJECT_DIR")

# Per-branch log under the canonical root (spec 087 W10): concurrent
# worktrees keep their own log, and removing a worktree cannot delete it.
_SCL_RAW_NAME=$(_se_context_log_raw_name "$PROJECT_DIR")
_SCL_HASH8=$(_se_context_log_hash8 "$_SCL_RAW_NAME" || printf '00000000')
OUT="${REPO_ROOT}/.claude/context-log/$(_se_context_log_filename "$_SCL_RAW_NAME")"
# Never write through a link: a symlinked .claude or .claude/context-log
# would send the log (and its temp directory) outside the repository.
_scl_unsafe_dir() {
  local d
  for d in "${REPO_ROOT}/.claude" "${OUT%/*}"; do
    if [ -L "$d" ] || { [ -e "$d" ] && [ ! -d "$d" ]; }; then
      printf '%s' "$d"
      return 0
    fi
  done
  return 1
}
if _scl_bad=$(_scl_unsafe_dir); then
  echo "save-context-log: $_scl_bad is a symlink or not a directory; context log not saved" >&2
  exit 0
fi
mkdir -p "${OUT%/*}" 2>/dev/null || {
  echo "save-context-log: failed to create context-log directory for $OUT" >&2
  exit 0
}
if _scl_bad=$(_scl_unsafe_dir); then
  echo "save-context-log: $_scl_bad is a symlink or not a directory; context log not saved" >&2
  exit 0
fi

# Stop fires on every turn, and the log only changes when the transcript grew
# (spec 072 U8). Skip the rewrite when the transcript and this branch's log
# are exactly as this hook's last write left them; no transcript, no state,
# or any stat failure writes as before. The stop-skip state key gains the
# branch hash, so one branch's skip never suppresses another's write.
SCL_STATE=""
if [ "$2" = codex ] && [ -n "$TRANSCRIPT" ] && SCL_STATE=$(_se_stop_state_dir "$PROJECT_DIR"); then
  SCL_STATE="${SCL_STATE%/stop-verify/*}/context-log/${SCL_STATE##*/}-${_SCL_HASH8}"
  if [ -f "$OUT" ] && SCL_KEY=$(_se_stat_lines "s:$TRANSCRIPT" "l:$OUT") \
     && [ "$(cat "$SCL_STATE" 2>/dev/null)" = "$SCL_KEY" ]; then
    exit 0
  fi
else
  SCL_STATE=""
fi

TMPDIR=""
_TMPDIR_MK=$(mktemp -d "${OUT}.tmp.XXXXXX" 2>&1)
_TMPDIR_STATUS=$?
if [ $_TMPDIR_STATUS -ne 0 ] || [ -z "$_TMPDIR_MK" ]; then
  echo "save-context-log: failed to create temp directory for $OUT — $_TMPDIR_MK" >&2
  exit 0
fi
TMPDIR="$_TMPDIR_MK"
trap 'rm -rf "${TMPDIR:?}"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
TMP_OUT="${TMPDIR}/context-log.tmp"
_porcelain_tmp="${TMPDIR}/porcelain.tmp"
_todos_out="${TMPDIR}/todos_out.tmp"
_todos_err="${TMPDIR}/todos_err.tmp"
_user_out="${TMPDIR}/user_out.tmp"
_user_err="${TMPDIR}/user_err.tmp"
_assist_out="${TMPDIR}/assist_out.tmp"
_assist_err="${TMPDIR}/assist_err.tmp"

_WRITE_FAILED=0
{
  printf '# Context log\n' || _WRITE_FAILED=1
  printf '_Saved: %s_\n\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" || _WRITE_FAILED=1

  # --- Branch ---
  IN_WORK_TREE=0
  if command -v git >/dev/null 2>&1 && git -C "$PROJECT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    IN_WORK_TREE=1
  fi
  if [ "$IN_WORK_TREE" = 1 ]; then
    BRANCH=$(git -C "$PROJECT_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "?")
    printf '## Branch\n%s\n\n' "$BRANCH" || _WRITE_FAILED=1
  fi

  # --- Files touched this session ---
  # Best-effort: list files edited vs HEAD plus untracked, NUL-delimited to preserve spaces and renames.
  if [ "$IN_WORK_TREE" = 1 ]; then
    git -C "$PROJECT_DIR" status --porcelain -z >"$_porcelain_tmp" 2>&1
    _git_status=$?
    if [ $_git_status -eq 0 ]; then
      _touched_entries=""
      _count=0
      _prev_status=""
      _prev_path=""
      while IFS= read -r -d '' _entry; do
        if [ -z "$_entry" ]; then
          continue
        fi
        # Porcelain paths are repo-relative ("?? .claude/context-log/…"),
        # so match the path part too, not only a leading-slash spelling.
        # A bare collapsed "?? .claude/" (no tracked file under .claude/)
        # is skipped only when context-log is its only untracked content;
        # any other untracked file under .claude/ must still be listed.
        case "$_entry" in
          *" .claude/")
            if [ -d "$PROJECT_DIR/.claude/context-log" ] \
               && [ -z "$(find "$PROJECT_DIR/.claude" \( -type f -o -type l \) ! -path "*/context-log/*" 2>/dev/null | head -n 1)" ]; then
              continue
            fi
            ;;
        esac
        case "$_entry" in
          .claude/context-log/*|*context-log.md.tmp.*|*" .claude/context-log/"*|*"/.claude/context-log/"*) continue ;;
        esac
        case "$_prev_status" in
          R*|C*)
            # Porcelain -z lists the new path first and the old path second.
            _old="$_entry"
            _new="$_prev_path"
            _touched_entries="${_touched_entries}${_old} -> ${_new}
"
            _count=$((_count + 1))
            _prev_status=""
            _prev_path=""
            ;;
          *)
            _status="${_entry:0:2}"
            _path="${_entry:3}"
            case "$_status" in
              R*|C*)
                _prev_status="$_status"
                _prev_path="$_path"
                ;;
              *)
                _touched_entries="${_touched_entries}${_path}
"
                _count=$((_count + 1))
                ;;
            esac
            ;;
        esac
        if [ $_count -ge 40 ]; then
          break
        fi
      done < "$_porcelain_tmp"
      # If the second path of a rename is missing, emit the path we did read.
      if [ -n "$_prev_status" ] && [ -n "$_prev_path" ]; then
        _touched_entries="${_touched_entries}${_prev_path}
"
      fi
      TOUCHED=$(printf '%s' "$_touched_entries" | head -40)
      if [ -n "$TOUCHED" ]; then
        printf '## Files touched\n```\n%s\n```\n\n' "$TOUCHED" || _WRITE_FAILED=1
      fi
    fi
    rm -f "$_porcelain_tmp"
  fi

  # --- Open todos ---
  todos="${PROJECT_DIR}/.claude/todos.json"
  if [ "$2" = codex ]; then
    if [ -n "${TODOS_FILE:-}" ]; then
      todos="$TODOS_FILE"
    elif [ -f "${PROJECT_DIR}/.codex/todos.json" ]; then
      todos="${PROJECT_DIR}/.codex/todos.json"
    fi
  fi
  if [ -f "$todos" ]; then
    if jq -r '
      def redact:
        gsub("AKIA[0-9A-Z]{16}"; "[REDACTED]")
        | gsub("sk-ant-[A-Za-z0-9_-]{20,}"; "[REDACTED]")
        | gsub("sk-[A-Za-z0-9_-]{20,}"; "[REDACTED]")
        | gsub("gh[pousr]_[A-Za-z0-9]{20,}"; "[REDACTED]")
        | gsub("github_pat_[A-Za-z0-9_]{20,}"; "[REDACTED]")
        | gsub("xox[baprs]-[A-Za-z0-9-]{10,}"; "[REDACTED]")
        | gsub("Bearer [A-Za-z0-9._~+/=-]{20,}"; "Bearer [REDACTED]")
        | gsub("-----BEGIN [A-Z ]*PRIVATE KEY-----"; "[REDACTED PRIVATE KEY]");
      (.. | objects | select(.status? == "in_progress" or .status? == "pending"))
      | ("- [\(.status)] \(.content // .task // "?")" | redact)
    ' "$todos" >"$_todos_out" 2>"$_todos_err"; then
      OPEN=$(head -20 "$_todos_out")
      if [ -n "$OPEN" ]; then
        printf '## Open todos\n%s\n\n' "$OPEN" || _WRITE_FAILED=1
      fi
    else
      _todos_err_msg=$(head -n1 "$_todos_err")
      case "$_todos_err_msg" in *'File too large'*|*'No space'*|*'Disk quota'*|*'write error'*|*'cannot write'*) _WRITE_FAILED=1 ;; esac
      printf '## Open todos\n_todos.json malformed — %s_\n\n' "$_todos_err_msg" || _WRITE_FAILED=1
      echo "save-context-log: todos.json malformed — $_todos_err_msg" >&2
    fi
    rm -f "$_todos_out" "$_todos_err"
  fi

  # --- Last two user asks and assistant decisions from the transcript ---
  # Real user prompts have .message.content as a string. Tool-result wrappers
  # have .type == "user" but .message.content is an array of objects whose
  # .type is "tool_result" — those must NOT be treated as user input.
  # Real assistant decisions have .message.content as an array of text blocks;
  # extract .text from blocks where .type == "text".
  if [ -n "$TRANSCRIPT" ] && [ -f "$TRANSCRIPT" ]; then
    # One parse (T61) for both sections. A per-run token line separates
    # them; any jq failure re-runs the two original filters so the
    # malformed-transcript output and write-failure classing are unchanged.
    _scl_tok="__trellis_scl_${TMPDIR##*.}_$$__"
    if jq -s -r --arg tok "$_scl_tok" '
      def redact:
        gsub("AKIA[0-9A-Z]{16}"; "[REDACTED]")
        | gsub("sk-ant-[A-Za-z0-9_-]{20,}"; "[REDACTED]")
        | gsub("sk-[A-Za-z0-9_-]{20,}"; "[REDACTED]")
        | gsub("gh[pousr]_[A-Za-z0-9]{20,}"; "[REDACTED]")
        | gsub("github_pat_[A-Za-z0-9_]{20,}"; "[REDACTED]")
        | gsub("xox[baprs]-[A-Za-z0-9-]{10,}"; "[REDACTED]")
        | gsub("Bearer [A-Za-z0-9._~+/=-]{20,}"; "Bearer [REDACTED]")
        | gsub("-----BEGIN [A-Z ]*PRIVATE KEY-----"; "[REDACTED PRIVATE KEY]");
      def dedup_consec:
        reduce .[] as $x ([]; if length > 0 and .[-1] == $x then . else . + [$x] end);
      def rollout_text($kinds):
        if type == "string" then select(length > 0)
        elif type == "array" then
          (map(select(type == "object" and (.type as $t | $kinds | index($t) != null) and (.text | type) == "string") | .text) | join("\n"))
          | select(length > 0)
        else empty end;
      def user_msg:
        if .type == "user" and (.message.content | type) == "string" then .message.content | redact
        elif .type == "USER_INPUT" and (.content | type) == "string" then .content | redact
        elif .type == "event_msg" and (.payload | type) == "object" and .payload.type == "user_message" and (.payload.message | type) == "string" and (.payload.message | length) > 0 then .payload.message | redact
        elif .type == "response_item" and (.payload | type) == "object" and .payload.type == "message" and .payload.role == "user" then .payload.content | rollout_text(["input_text", "text"]) | redact
        else empty end;
      def asst_msg:
        if .type == "assistant" and (.message.content | type) == "array" then (.message.content | map(select(.type == "text") | .text) | join("\n") | redact)
        elif .type == "PLANNER_RESPONSE" and (.content | type) == "string" and (.content | length) > 0 then .content | redact
        elif .type == "event_msg" and (.payload | type) == "object" and .payload.type == "agent_message" and (.payload.message | type) == "string" and (.payload.message | length) > 0 then .payload.message | redact
        elif .type == "response_item" and (.payload | type) == "object" and .payload.type == "message" and .payload.role == "assistant" then .payload.content | rollout_text(["output_text", "text"]) | redact
        else empty end;
      ([ .[] | user_msg ] | dedup_consec | .[-2:][]),
      $tok,
      ([ .[] | asst_msg ] | dedup_consec | .[-2:][])
    ' "$TRANSCRIPT" >"$_user_out" 2>/dev/null; then
      _scl_both=$(cat "$_user_out")
      USER_MSGS="${_scl_both%%"$_scl_tok"*}"
      while [ "${USER_MSGS%$'\n'}" != "$USER_MSGS" ]; do USER_MSGS="${USER_MSGS%$'\n'}"; done
      ASSISTANT_MSGS="${_scl_both#*"$_scl_tok"}"
      ASSISTANT_MSGS="${ASSISTANT_MSGS#$'\n'}"
      if [ -n "$USER_MSGS" ]; then
        printf '## Last user asks\n%s\n\n' "$USER_MSGS" || _WRITE_FAILED=1
      fi
      if [ -n "$ASSISTANT_MSGS" ]; then
        printf '## Last assistant decisions\n%s\n\n' "$ASSISTANT_MSGS" || _WRITE_FAILED=1
      fi
    else
      if jq -s -r '
        def redact:
          gsub("AKIA[0-9A-Z]{16}"; "[REDACTED]")
          | gsub("sk-ant-[A-Za-z0-9_-]{20,}"; "[REDACTED]")
          | gsub("sk-[A-Za-z0-9_-]{20,}"; "[REDACTED]")
          | gsub("gh[pousr]_[A-Za-z0-9]{20,}"; "[REDACTED]")
          | gsub("github_pat_[A-Za-z0-9_]{20,}"; "[REDACTED]")
          | gsub("xox[baprs]-[A-Za-z0-9-]{10,}"; "[REDACTED]")
          | gsub("Bearer [A-Za-z0-9._~+/=-]{20,}"; "Bearer [REDACTED]")
          | gsub("-----BEGIN [A-Z ]*PRIVATE KEY-----"; "[REDACTED PRIVATE KEY]");
        def dedup_consec:
          reduce .[] as $x ([]; if length > 0 and .[-1] == $x then . else . + [$x] end);
        def rollout_text($kinds):
          if type == "string" then select(length > 0)
          elif type == "array" then
            (map(select(type == "object" and (.type as $t | $kinds | index($t) != null) and (.text | type) == "string") | .text) | join("\n"))
            | select(length > 0)
          else empty end;
        [ .[] | if .type == "user" and (.message.content | type) == "string" then .message.content | redact elif .type == "USER_INPUT" and (.content | type) == "string" then .content | redact elif .type == "event_msg" and (.payload | type) == "object" and .payload.type == "user_message" and (.payload.message | type) == "string" and (.payload.message | length) > 0 then .payload.message | redact elif .type == "response_item" and (.payload | type) == "object" and .payload.type == "message" and .payload.role == "user" then .payload.content | rollout_text(["input_text", "text"]) | redact else empty end ] | dedup_consec | .[-2:][]' "$TRANSCRIPT" >"$_user_out" 2>"$_user_err"; then
        USER_MSGS=$(cat "$_user_out")
        if [ -n "$USER_MSGS" ]; then
          printf '## Last user asks\n%s\n\n' "$USER_MSGS" || _WRITE_FAILED=1
        fi
      else
        _user_err_msg=$(head -n1 "$_user_err")
        case "$_user_err_msg" in *'File too large'*|*'No space'*|*'Disk quota'*|*'write error'*|*'cannot write'*) _WRITE_FAILED=1 ;; esac
        printf '## Last user asks\n_transcript malformed — %s_\n\n' "$_user_err_msg" || _WRITE_FAILED=1
        echo "save-context-log: transcript malformed — $_user_err_msg" >&2
      fi
      rm -f "$_user_out" "$_user_err"
      if jq -s -r '
        def redact:
          gsub("AKIA[0-9A-Z]{16}"; "[REDACTED]")
          | gsub("sk-ant-[A-Za-z0-9_-]{20,}"; "[REDACTED]")
          | gsub("sk-[A-Za-z0-9_-]{20,}"; "[REDACTED]")
          | gsub("gh[pousr]_[A-Za-z0-9]{20,}"; "[REDACTED]")
          | gsub("github_pat_[A-Za-z0-9_]{20,}"; "[REDACTED]")
          | gsub("xox[baprs]-[A-Za-z0-9-]{10,}"; "[REDACTED]")
          | gsub("Bearer [A-Za-z0-9._~+/=-]{20,}"; "Bearer [REDACTED]")
          | gsub("-----BEGIN [A-Z ]*PRIVATE KEY-----"; "[REDACTED PRIVATE KEY]");
        def dedup_consec:
          reduce .[] as $x ([]; if length > 0 and .[-1] == $x then . else . + [$x] end);
        def rollout_text($kinds):
          if type == "string" then select(length > 0)
          elif type == "array" then
            (map(select(type == "object" and (.type as $t | $kinds | index($t) != null) and (.text | type) == "string") | .text) | join("\n"))
            | select(length > 0)
          else empty end;
        [ .[] | if .type == "assistant" and (.message.content | type) == "array" then (.message.content | map(select(.type == "text") | .text) | join("\n") | redact) elif .type == "PLANNER_RESPONSE" and (.content | type) == "string" and (.content | length) > 0 then .content | redact elif .type == "event_msg" and (.payload | type) == "object" and .payload.type == "agent_message" and (.payload.message | type) == "string" and (.payload.message | length) > 0 then .payload.message | redact elif .type == "response_item" and (.payload | type) == "object" and .payload.type == "message" and .payload.role == "assistant" then .payload.content | rollout_text(["output_text", "text"]) | redact else empty end ] | dedup_consec | .[-2:][]' "$TRANSCRIPT" >"$_assist_out" 2>"$_assist_err"; then
        ASSISTANT_MSGS=$(cat "$_assist_out")
        if [ -n "$ASSISTANT_MSGS" ]; then
          printf '## Last assistant decisions\n%s\n\n' "$ASSISTANT_MSGS" || _WRITE_FAILED=1
        fi
      else
        _assist_err_msg=$(head -n1 "$_assist_err")
        case "$_assist_err_msg" in *'File too large'*|*'No space'*|*'Disk quota'*|*'write error'*|*'cannot write'*) _WRITE_FAILED=1 ;; esac
        printf '## Last assistant decisions\n_transcript malformed — %s_\n\n' "$_assist_err_msg" || _WRITE_FAILED=1
        echo "save-context-log: transcript malformed — $_assist_err_msg" >&2
      fi
      rm -f "$_assist_out" "$_assist_err"
    fi
  fi
  [ "$_WRITE_FAILED" -eq 0 ]
} > "$TMP_OUT"
_WRITE_STATUS=$?
if [ $_WRITE_STATUS -ne 0 ]; then
  echo "save-context-log: failed to write temp file $TMP_OUT — write error $_WRITE_STATUS" >&2
  exit 0
fi

_MV_OUT=$(mv "$TMP_OUT" "$OUT" 2>&1)
_MV_STATUS=$?
if [ $_MV_STATUS -ne 0 ]; then
  echo "save-context-log: failed to rename temp file to $OUT — $_MV_OUT" >&2
  exit 0
fi
if [ -n "$SCL_STATE" ] && SCL_KEY=$(_se_stat_lines "s:$TRANSCRIPT" "l:$OUT"); then
  ( umask 077 && mkdir -p "${SCL_STATE%/*}" && printf '%s\n' "$SCL_KEY" > "$SCL_STATE" ) 2>/dev/null
fi

exit 0
