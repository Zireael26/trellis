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

check_roster_envelope() {
  local harness_dir="$1" source="$2" roster="$3" out
  out="$(dispatch "$harness_dir" "$source" PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/sbin:/sbin")"
  jq -e --arg roster "$roster" '
    .hookSpecificOutput | .hookEventName == "SessionStart" and
    (.additionalContext |
      (split("\n\n") | any(startswith("--- Roster (Trellis ") and utf8bytelength < 700)) and
      (contains("Claude fallback") == ($roster == "")) and
      ([split("\n")[] | select(contains("model-roster.md") or startswith("Model roster"))] ==
       (if $roster == "" then [] else ["Model roster (updated 2031-04-07): " + $roster] end)))
  ' <<< "$out" >/dev/null || { echo "$harness_dir $source: $out"; return 1; }
}

check_dispatched_roster() {
  local harness_dir="$1" roster="$PAYLOAD/core-rules/references/model-roster.md"
  mkdir -p "${roster%/*}"
  printf '# Model roster\n\nUpdated: 2031-04-07 (fixture)\n' > "$roster"
  check_roster_envelope "$harness_dir" startup "$roster"
  check_roster_envelope "$harness_dir" resume "$roster"
  mv "$roster" "$SANDBOX/outside"
  check_roster_envelope "$harness_dir" startup ""
  ln -s "$SANDBOX/outside" "$roster"
  check_roster_envelope "$harness_dir" startup ""
  unlink "$roster"
  mv "${roster%/*}" "$SANDBOX/references"
  mv "$SANDBOX/outside" "$SANDBOX/references/model-roster.md"
  ln -s "$SANDBOX/references" "${roster%/*}"
  check_roster_envelope "$harness_dir" startup ""
}

@test "Claude SessionStart delivers one contained model roster pointer outside Herdr" {
  check_dispatched_roster core-rules/hooks
}

@test "Codex SessionStart delivers one contained model roster pointer outside Herdr" {
  check_dispatched_roster core-rules/codex/hooks
}

@test "SessionStart points out of temporary launcher snapshots and native lifecycle bundles" {
  local installed="$TRELLIS_HOME/releases/9.8.7/payload" rel=core-rules/references/model-roster.md
  local snapshot="$TRELLIS_HOME/releases/.tmp.9.8.7.exec.test" warm
  mkdir -p "$installed/core-rules/references" "$TRELLIS_HOME/state" "$snapshot"
  printf '9.8.7\n' > "$PAYLOAD/core-rules/VERSION"
  printf 'Updated: 2031-04-07\n' > "$installed/$rel"
  cp -R "$installed/core-rules/references" "$PAYLOAD/core-rules/"
  mv "$PAYLOAD" "$snapshot/"
  PAYLOAD="$snapshot/payload"
  check_roster_envelope core-rules/hooks startup "$installed/$rel"
  warm="$TRELLIS_HOME/releases/.exec/9.8.7-$(printf '%064d' 0)"
  mkdir -p "$warm"
  mv "$PAYLOAD" "$warm/"
  PAYLOAD="$warm/payload"
  check_roster_envelope core-rules/codex/hooks startup "$installed/$rel"

  # Pi and antigravity run the Codex twin with a private copy of the
  # verified header. Its temporary directory disappears on hook exit.
  mv "$PAYLOAD" "$TRELLIS_HOME/state/.native-pi-life-123-0"
  PAYLOAD="$TRELLIS_HOME/state/.native-pi-life-123-0"
  export TRELLIS_VERIFIED_PAYLOAD="$installed"
  check_roster_envelope core-rules/codex/hooks startup "$installed/$rel"
}

@test "trailing slashes in TRELLIS_HOME keep the roster on the installed release" {
  local installed="$TRELLIS_HOME/releases/9.8.7/payload" rel=core-rules/references/model-roster.md
  local bundle="$TRELLIS_HOME/state/.native-pi-life-999-0" snapshot="$TRELLIS_HOME/releases/.tmp.9.8.7.exec.test"
  mkdir -p "$installed/core-rules/references" "$TRELLIS_HOME/state" "$snapshot"
  printf '9.8.7\n' > "$PAYLOAD/core-rules/VERSION"
  printf 'Updated: 2031-04-07\n' > "$installed/$rel"
  cp -R "$installed/core-rules/references" "$PAYLOAD/core-rules/"
  mv "$PAYLOAD" "$bundle"
  PAYLOAD="$bundle"
  export TRELLIS_VERIFIED_PAYLOAD="$installed" TRELLIS_HOME="$TRELLIS_HOME/"
  check_roster_envelope core-rules/codex/hooks startup "$installed/$rel"
  unset TRELLIS_VERIFIED_PAYLOAD
  mv "$PAYLOAD" "$snapshot/payload"
  PAYLOAD="$snapshot/payload"
  export TRELLIS_HOME="$TRELLIS_HOME//"
  check_roster_envelope core-rules/hooks startup "$installed/$rel"
}

@test "a long payload path keeps the complete roster reference within the digest budget" {
  local long rel=core-rules/references/model-roster.md
  long="$SANDBOX/$(printf '%0220d' 0)/$(printf '%0220d' 0)"
  mkdir -p "${long%/*}"
  mv "$PAYLOAD" "$long"
  PAYLOAD="$long"
  mkdir -p "$PAYLOAD/core-rules/references"
  printf 'Updated: 2031-04-07\n' > "$PAYLOAD/$rel"
  check_roster_envelope core-rules/hooks startup "$rel"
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

@test "G8: fork dispatches session-context on both Claude and Codex launchers and adapters" {
  local harness_dir out ctx var direct
  stub_context_hooks
  for harness_dir in core-rules/hooks core-rules/codex/hooks; do
    rm -f "$RECORD"
    out="$(dispatch "$harness_dir" fork)"
    [ "$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext')" = "session-context" ] ||
      { echo "$harness_dir fork stub: $out"; false; }
    [ "$(grep '^hook=' "$RECORD" | tr '\n' ' ')" = "hook=session-context " ] || { cat "$RECORD"; false; }
  done
  # Real session-context.sh adapters must also accept source=fork, not drop it.
  cp -R "$HOOKS_DIR/session-context.sh" "$PAYLOAD/core-rules/hooks/session-context.sh"
  cp -R "$CODEX_HOOKS_DIR/session-context.sh" "$PAYLOAD/core-rules/codex/hooks/session-context.sh"
  for harness_dir in core-rules/hooks core-rules/codex/hooks; do
    case "$harness_dir" in
      core-rules/hooks) var=CLAUDE_PROJECT_DIR ;;
      *) var=CODEX_PROJECT_DIR ;;
    esac
    out="$(dispatch "$harness_dir" fork PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/sbin:/sbin")"
    ctx="$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext // ""')"
    [[ "$ctx" == *"Branch:"* ]] || { echo "$harness_dir fork real: $out"; false; }
    direct="$(printf '{"source":"fork"}' | env -i HOME="$SANDBOX" TRELLIS_HOME="$TRELLIS_HOME" PATH="$SANDBOX/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
      "$var=$SANDBOX/project" TRELLIS_ROOT="$PAYLOAD" "$PAYLOAD/$harness_dir/session-context.sh")"
    [[ "$direct" == *"Branch:"* ]] || { echo "$harness_dir fork direct: $direct"; false; }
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

@test "HC-17: a hook's systemMessage reaches the client beside the joined context" {
  local harness_dir out
  stub_context_hooks
  for harness_dir in core-rules/hooks core-rules/codex/hooks; do
    printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$OUT"\n' > "$PAYLOAD/$harness_dir/session-context.sh"
    out="$(dispatch "$harness_dir" startup OUT='{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"ctx"},"systemMessage":"pushes are \"ungated\""}')"
    [ "$out" = '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"ctx"},"systemMessage":"pushes are \"ungated\""}' ] ||
      { echo "$harness_dir: $out"; false; }
    # No message, a non-string one or a quoted one adds no key.
    for doc in '{"hookSpecificOutput":{"additionalContext":"ctx"}}' '{"hookSpecificOutput":{"additionalContext":"ctx"},"systemMessage":7}'; do
      out="$(dispatch "$harness_dir" startup OUT="$doc")"
      [ "$out" = '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"ctx"}}' ] || { echo "$harness_dir: $out"; false; }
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
