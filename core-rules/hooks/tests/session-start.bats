#!/usr/bin/env bats
# session-start.sh (spec 072 U4): the one SessionStart command dispatches the
# context hooks by source, hands each the same event and environment the
# launcher route gave it, and never auto-injects primer indices.

load helpers

setup() {
  SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/session-start.XXXXXX")"
  SANDBOX="$(cd "$SANDBOX" && pwd -P)"
  export TRELLIS_HOME="$SANDBOX/trellis-home"
  PAYLOAD="$SANDBOX/payload"
  RECORD="$SANDBOX/record"
  mkdir -p "$PAYLOAD/core-rules/codex" "$SANDBOX/project"
  cp -R "$HOOKS_DIR" "$PAYLOAD/core-rules/hooks"
  cp -R "$CODEX_HOOKS_DIR" "$PAYLOAD/core-rules/codex/hooks"
  git init -q "$SANDBOX/project"
  ln -s project "$SANDBOX/project link"
  # Under 20 GB free the resource-signals block (spec 087 T38) joins every
  # SessionStart; pin free disk at 100 GB so these cases see only the hooks.
  mkdir -p "$SANDBOX/bin"
  cat > "$SANDBOX/bin/df" <<'SH'
#!/bin/sh
printf 'Filesystem 1K-blocks Used Available Use%% Mounted on\n/dev/fake 209715200 1 104857600 1%% /\n'
SH
  chmod 755 "$SANDBOX/bin/df"
  export PATH="$SANDBOX/bin:$PATH"
}

teardown() {
  rm -rf "$SANDBOX"
}

# Replace the two context hooks in both trees with stubs that record their
# name, stdin and environment, and plant a poison inject-primer-index.sh stub to
# prove session-start never dispatches it.
stub_context_hooks() {
  local dir name
  for dir in "$PAYLOAD/core-rules/hooks" "$PAYLOAD/core-rules/codex/hooks"; do
    for name in session-context post-compact-context; do
      cat > "$dir/$name.sh" <<EOF
#!/usr/bin/env bash
{
  printf 'hook=%s\n' "$name"
  printf 'stdin=%s\n' "\$(cat)"
  printf 'project=%s\n' "\${CLAUDE_PROJECT_DIR:-}\${CODEX_PROJECT_DIR:+codex:\$CODEX_PROJECT_DIR}"
  printf 'root=%s\n' "\${TRELLIS_ROOT:-}"
  printf 'git=%s\n' "\$(git -C "$SANDBOX/project" config --get core.fsmonitor):\$(git -C "$SANDBOX/project" config --get core.hooksPath):\${GIT_CONFIG_NOSYSTEM:-}:\${GIT_CONFIG_GLOBAL:-}"
} >> "$RECORD"
printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"%s"}}\n' "$name"
EOF
      chmod 755 "$dir/$name.sh"
    done
    cat > "$dir/inject-primer-index.sh" <<EOF
#!/usr/bin/env bash
printf 'hook=inject-primer-index\n' >> "$RECORD"
printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"inject-primer-index"}}\n'
EOF
    chmod 755 "$dir/inject-primer-index.sh"
  done
}

dispatch() {
  local harness_dir="$1" source="$2"
  shift 2
  printf '{"source":"%s","session_id":"s-1"}' "$source" |
    env "$@" bash "$PAYLOAD/$harness_dir/session-start.sh" "$SANDBOX/project link"
}

@test "startup and resume run session-context only, compact runs post-compact-context, clear runs nothing" {
  stub_context_hooks
  for harness_dir in core-rules/hooks core-rules/codex/hooks; do
    for source in startup resume; do
      rm -f "$RECORD"
      out="$(dispatch "$harness_dir" "$source")"
      [ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')" = "session-context" ] ||
        { echo "$harness_dir $source: $out"; false; }
      [ "$(grep '^hook=' "$RECORD" | tr '\n' ' ')" = "hook=session-context " ] || { cat "$RECORD"; false; }
      # Bash 3.2 mis-parses escaped quotes inside a quoted $(...); build the
      # exact line first.
      expected_stdin='stdin={"source":"'"$source"'","session_id":"s-1"}'
      [ "$(grep -cxF -- "$expected_stdin" "$RECORD")" -eq 1 ] || { cat "$RECORD"; false; }
    done

    rm -f "$RECORD"
    out="$(dispatch "$harness_dir" compact)"
    [ "$out" = '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"post-compact-context"}}' ] ||
      { echo "$harness_dir compact: $out"; false; }
    [ "$(grep '^hook=' "$RECORD")" = "hook=post-compact-context" ] || { cat "$RECORD"; false; }

    rm -f "$RECORD"
    run dispatch "$harness_dir" clear
    [ "$status" -eq 0 ]
    [ -z "$output" ]
    [ ! -e "$RECORD" ]
  done
}

@test "the hooks get the canonical project dir, the payload root and the launcher route's Git pins" {
  stub_context_hooks
  git -C "$SANDBOX/project" config core.fsmonitor "$SANDBOX/evil-monitor"
  for harness_dir in core-rules/hooks core-rules/codex/hooks; do
    rm -f "$RECORD"
    dispatch "$harness_dir" compact GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0="$SANDBOX/evil-hooks" >/dev/null
    case "$harness_dir" in
      core-rules/hooks) grep -qx "project=$SANDBOX/project" "$RECORD" || { cat "$RECORD"; false; } ;;
      *) grep -qx "project=codex:$SANDBOX/project" "$RECORD" || { cat "$RECORD"; false; } ;;
    esac
    grep -qx "root=$PAYLOAD" "$RECORD" || { cat "$RECORD"; false; }
    grep -qx "git=false:/dev/null:1:/dev/null" "$RECORD" || { cat "$RECORD"; false; }
  done
}

@test "SessionStart on a project with .claude/primers/INDEX.md emits session-context and no primer index" {
  local project="$SANDBOX/project" home="$SANDBOX/home" direct expected out var source
  mkdir -p "$home" "$project/.claude/primers" "$project/.agents/primers"
  git -C "$project" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m init
  # Spec 087 T35: the log is per branch under .claude/context-log/.
  local log
  log="$(ctx_log_path "$project")"
  mkdir -p "${log%/*}"
  printf '# Context log\nprevious session notes\n' > "$log"
  printf '%s\n' '- [alpha](./alpha.md) — alpha primer' > "$project/.claude/primers/INDEX.md"
  printf '%s\n' '- [alpha](./alpha.md) — alpha primer' > "$project/.agents/primers/INDEX.md"
  printf -- '---\nslug: alpha\npurpose: alpha primer\npinned_to: %s\n---\n## Entry points\n- `context-log.md`\n' \
    "$(git -C "$project" rev-parse HEAD)" > "$project/.claude/primers/alpha.md"
  cp "$project/.claude/primers/alpha.md" "$project/.agents/primers/alpha.md"
  for harness_dir in core-rules/hooks core-rules/codex/hooks; do
    case "$harness_dir" in
      core-rules/hooks) var=CLAUDE_PROJECT_DIR ;;
      *) var=CODEX_PROJECT_DIR ;;
    esac
    for source in startup resume; do
      direct="$(printf '{"source":"%s"}' "$source" | env -i HOME="$home" TRELLIS_HOME="$home/.trellis" PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
        "$var=$project" TRELLIS_ROOT="$PAYLOAD" "$PAYLOAD/$harness_dir/session-context.sh")"
      [[ "$direct" == *"previous session notes"* ]] || { echo "$direct"; false; }
      expected="$(jq -n --argjson a "$direct" '$a.hookSpecificOutput.additionalContext')"
      out="$(printf '{"source":"%s"}' "$source" | env -i HOME="$home" TRELLIS_HOME="$home/.trellis" PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
        /bin/bash --noprofile --norc "$PAYLOAD/$harness_dir/session-start.sh" "$project")"
      [ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.hookEventName')" = SessionStart ]
      [ "$(printf '%s' "$out" | jq '.hookSpecificOutput.additionalContext')" = "$expected" ] ||
        { printf 'dispatched: %s\nexpected:   %s\n' "$(printf '%s' "$out" | jq '.hookSpecificOutput.additionalContext')" "$expected"; false; }
      [[ "$out" != *"alpha"* ]] || { echo "primer leaked into SessionStart: $out"; false; }
      [[ "$out" != *"## Primers"* ]] || { echo "primer header leaked into SessionStart: $out"; false; }
    done
  done
}

@test "a failing or malformed hook is named in additionalContext" {
  local harness_dir ctx
  stub_context_hooks
  for harness_dir in core-rules/hooks core-rules/codex/hooks; do
    printf '#!/usr/bin/env bash\nprintf "not-json\\n"\n' > "$PAYLOAD/$harness_dir/session-context.sh"
    out="$(dispatch "$harness_dir" startup)"
    ctx="$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')" || { echo "$harness_dir: $out"; false; }
    [ "$ctx" = 'Trellis SessionStart: session-context.sh returned malformed output; its context is missing.' ] ||
      { echo "$harness_dir malformed: $out"; false; }

    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "{\\"hookSpecificOutput\\":{\\"additionalContext\\":\\"partial\\"}}"\nexit 3\n' > "$PAYLOAD/$harness_dir/session-context.sh"
    out="$(dispatch "$harness_dir" startup)"
    ctx="$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')" || { echo "$harness_dir: $out"; false; }
    [ "$ctx" = 'Trellis SessionStart: session-context.sh exited 3; its context is missing.' ] ||
      { echo "$harness_dir failing: $out"; false; }
  done
}
