#!/usr/bin/env bash
# ui-verify-core.sh — factored UI-verification DECISION CORE.
# Source: Trellis / core-rules / hooks (lib).
#
# Sourced (not executed) by both:
#   - core-rules/hooks/ui-verify.sh and the Codex twin (Stop hooks)
#   - the Phase-4 execute body
#   - the Phase-2b/test layer (bats) which unit-tests the functions below.
# The Stop wrappers source it in an isolated capture subshell with executable-
# mode flags; the function's verdict and screenshot side effects stay the same.
#
# This is a PURE DECISION FUNCTION. It does not emit Claude-Code control blocks
# and it does not own the exit code: it prints ONE JSON line describing a
# verdict and the caller decides what to do (verdict "block" → caller's
# block response). It always exits 0 when invoked as a script; the verdict lives
# in the JSON payload, never in the process exit status.
#
# OUTPUT CONTRACT (single line on stdout):
#   {"verdict":"skip|advisory|block|pass","reason":"...","artifacts":["..."]}
#
#   skip      — turn touched no UI files; not applicable.
#   advisory  — UI changed but verification could not be performed
#               (no visual tool, dev server unreachable, probe/timeout error).
#               Surface a note; do NOT block. This is the fail-open verdict.
#   block     — UI changed, a visual tool IS present, but it produced nothing
#               (empty/missing screenshot artifact). The real gate.
#   pass      — UI changed, tool present, screenshot produced.
#
# DESIGN NOTES
#   - bash 3.2 compatible: no namerefs, no mapfile, no associative arrays.
#   - No `set` flags at source time (would leak -e/pipefail into the caller —
#     mirror lib/deps.sh and lib/pm.sh, which set nothing). Flags are enabled
#     only inside the run-as-main guard at the bottom.
#   - No top-level stdin read (`cat`) — that would hang at source time. The core
#     decides from git state + env, not from the hook JSON envelope. (stdin is
#     ignored.)
#   - jq is OPTIONAL here: callers (ui-verify.sh) already enforce jq before
#     sourcing. If jq is missing we still emit a hand-built JSON line so the
#     test layer and the Phase-4 body get a parseable verdict and we fail open.
#   - PORTABLE TIMEOUT: GNU `timeout` is absent on macOS. We use a perl-alarm
#     shim. If Perl is absent, the core emits an advisory without starting any
#     external visual probe. Never use bare `timeout`.
#   - npx probe uses `--no-install` so it can never trigger a network install.
#   - The screenshot command is env-overridable (UI_SHOT_CMD) — mirrors the
#     CODE_REVIEWER_CMD pattern in code-reviewer.sh — so the test layer
#     can exercise the pass/block branches without a real browser.
#
# ENV (reused names so this core drops into ui-verify.sh without a rename):
#   UI_REGEX    — case-insensitive POSIX ERE of UI extensions. Default below.
#   UI_PORT     — dev-server port override (else .trellis.json ui_verify.port, default 3000).
#   UI_PATH     — dev-server path override (else .trellis.json ui_verify.path, default "/").
#   UI_STATIC   — static file:// mode override (true|false|auto; else .trellis.json ui_verify.static, default auto).
#   UI_SHOT_CMD — override the screenshot command. Receives "<url> <out>" args.
#                 Default: `npx --no-install playwright screenshot --full-page`.
#   UI_VERIFY_TIMEOUT — wall-clock seconds for bounded probes (default 20).

# --- Defaults (only set if caller hasn't) ----------------------------------
: "${UI_REGEX:=\.(tsx|jsx|vue|svelte|html|css)$}"
: "${UI_VERIFY_TIMEOUT:=20}"
_UVC_EXCLUDES=()

# run_with_timeout <secs> <cmd...>
#   Bounded execution via a perl alarm shim (GNU timeout is absent on macOS).
#   Runs the command in its OWN process group (setsid) and, on timeout, kills
#   the WHOLE group — a bare SIGALRM reaches only the direct child, so a
#   grandchild (Playwright node driver + headless Chromium) would otherwise
#   survive a timed-out UI turn. Returns the command's exit status; a fired
#   alarm surfaces as 142. If Perl is absent, returns 125 without starting
#   the external command. A non-numeric or non-positive ceiling falls back to
#   the 20 s default so the probe always runs bounded.
run_with_timeout() {
  local secs="$1"; shift
  case "$secs" in ''|*[!0-9]*) secs=20 ;; esac
  [ "$secs" -gt 0 ] 2>/dev/null || secs=20
  command -v perl >/dev/null 2>&1 || return 125
  perl -e '
    use POSIX ();
    my $secs = shift @ARGV;
    my $pid = fork();
    if (!defined $pid) { print STDERR "ui-verify: timeout fork failed\n"; exit(125); }
    if ($pid == 0) { POSIX::setsid(); exec @ARGV or POSIX::_exit(127); }
    $SIG{ALRM} = sub {
      kill("TERM", -$pid);
      select(undef, undef, undef, 0.3);
      kill("KILL", -$pid); waitpid($pid, 0); exit(142);
    };
    # SAFETY: $secs is the configured external-probe ceiling (20 s default, core-rules/hooks.md § ui-verify decision core); status 142 emits an advisory.
    alarm $secs;
    waitpid($pid, 0);
    my $st = $?;
    exit($st & 127 ? 128 + ($st & 127) : $st >> 8);
  ' "$secs" "$@"
}

# Stream changed names as NUL records. A failing Git command must fail the
# pipeline even if an earlier command already produced useful-looking names.
_uvc_git_changed_paths() {
  local base
  git diff HEAD --name-only -z || return 1
  git ls-files --others --exclude-standard -z || return 1
  if [ "${UI_TURN_STATUS:-unarmed}" = known ]; then
    # The wrapper has validated these space/newline-separated object IDs.
    # shellcheck disable=SC2086
    for base in ${UI_TURN_HEADS:-}; do
      if [ "$base" = unborn ]; then
        base=$(git hash-object -t tree /dev/null) || return 1
      else
        case "$base" in (''|*[!0-9a-f]*) return 1 ;; esac
        [ "${#base}" -eq 40 ] || [ "${#base}" -eq 64 ] || return 1
      fi
      git diff --no-renames --name-only -z "$base" HEAD -- || return 1
    done
  fi
}

# Hooks are deployed without scripts/lib. Keep this jq predicate identical to
# local_registry_manifest_project_id in scripts/lib/local-registry.sh.
_uvc_manifest_settings() {
  jq -rs '
    def valid_manifest:
      def safe: type == "string" and all(explode[]; . >= 32 and (. < 127 or . > 159));
      def project: safe and test("^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$");
      def preset: type == "string" and test("^[a-z0-9][a-z0-9-]*[a-z0-9]$") and length >= 2 and length <= 64;
      def loop: type == "object" and ((keys_unsorted - ["max_iterations", "no_progress_iterations", "budget_ceiling_usd", "usd_per_mtok", "codex_usd_per_mtok"]) | length == 0)
        and ((has("max_iterations") | not) or (.max_iterations | type == "number" and floor == . and . >= 1))
        and ((has("no_progress_iterations") | not) or (.no_progress_iterations | type == "number" and floor == . and . >= 1))
        and ((has("budget_ceiling_usd") | not) or (.budget_ceiling_usd | type == "number" and . >= 0))
        and ((has("usd_per_mtok") | not) or (.usd_per_mtok | type == "number" and . > 0))
        and ((has("codex_usd_per_mtok") | not) or (.codex_usd_per_mtok | type == "number" and . > 0));
      # Legacy mandatory_pipeline: accepted-and-ignored since 1.7.0 (no spec gate).
      def pipeline: type == "object" and ((keys_unsorted - ["enabled", "spec_required_diff_lines", "surgical_max_diff_lines"]) | length == 0)
        and ((has("enabled") | not) or (.enabled | type == "boolean"))
        and ((has("spec_required_diff_lines") | not) or (.spec_required_diff_lines | type == "number" and floor == . and . >= 1))
        and ((has("surgical_max_diff_lines") | not) or (.surgical_max_diff_lines | type == "number" and floor == . and . >= 1));
      def env_name:
        type == "string" and test("^[A-Za-z_][A-Za-z0-9_]*$")
        and (ascii_upcase as $name
          | ($name | test("TOKEN|SECRET|KEY|PASSWORD") | not)
          and (["PATH", "HOME", "BASH_ENV", "ENV", "SHELLOPTS", "BASHOPTS", "IFS", "CDPATH", "NODE_OPTIONS", "DOCKER_HOST", "DOCKER_CONTEXT", "POSIXLY_CORRECT", "ZDOTDIR", "RUBYOPT", "PERL5OPT", "JAVA_TOOL_OPTIONS", "JDK_JAVA_OPTIONS", "PWD", "OLDPWD", "SHLVL", "_", "LANG", "LANGUAGE", "TZ", "NODE_PATH", "NODE_REPL_EXTERNAL_MODULE", "NODE_EXTRA_CA_CERTS", "NODE_ICU_DATA", "NODE_V8_COVERAGE", "RANDOM", "SRANDOM", "SECONDS", "LINENO", "OPTIND", "OPTARG", "PPID", "UID", "EUID", "GROUPS", "DIRSTACK", "FUNCNAME", "PIPESTATUS", "SHELL", "PS1", "PS2", "PS3", "PS4"] | index($name) == null)
          and ($name | test("^(XDG_|TMP|TEMP|GIT_|TRELLIS_|PROCESS_GATE_|SECURITY_GATE_|PYTHON|BASH|LD_|DYLD_|CALLER_|LC_|DOCKER_|COREPACK_|PERL|RUBY|GEM_|GH_)") | not));
      def gate:
        type == "object" and ((keys_unsorted - ["env_passthrough", "verdict_reuse", "docs_only_tests"]) | length == 0)
        and ((has("verdict_reuse") | not) or (.verdict_reuse | type == "boolean"))
        and ((has("docs_only_tests") | not) or (.docs_only_tests | type == "boolean"))
        and ((has("env_passthrough") | not) or (.env_passthrough | type == "array" and all(.[]; env_name) and ((unique | length) == length)));
      def security_gate:
        type == "object" and ((keys_unsorted - ["semgrep_timeout"]) | length == 0)
        and ((has("semgrep_timeout") | not) or (.semgrep_timeout | type == "number" and floor == . and . >= 1 and . <= 600));
      def post_edit:
        type == "object" and ((keys_unsorted - ["format_on_save"]) | length == 0)
        and ((has("format_on_save") | not) or (.format_on_save | type == "boolean"));
      def ui_verify:
        type == "object" and ((keys_unsorted - ["port", "path", "static", "exclude"]) | length == 0)
        and ((has("port") | not) or (.port | type == "number" and floor == . and . >= 1 and . <= 65535))
        and ((has("path") | not) or (.path | safe and test("^/[^\\s]*$")))
        and ((has("static") | not) or (.static == true or .static == false or .static == "auto"))
        and ((has("exclude") | not) or (.exclude | type == "array" and all(.[]; safe and length >= 1) and ((unique | length) == length)));
      (if length == 1 then .[0] else null end) |
      type == "object"
      and ((keys_unsorted - ["$schema", "schema_version", "project_id", "presets", "autonomy", "package_manager", "loop_safety", "mandatory_pipeline", "gate", "security_gate", "post_edit", "ui_verify", "gate_profiles"]) | length == 0)
      and .schema_version == 1 and (.project_id | project)
      and ((has("$schema") | not) or (."$schema" | safe))
      and ((has("presets") | not) or (.presets | type == "array" and all(.[]; preset) and ((unique | length) == length)))
      # Legacy autonomy: accepted-and-ignored since 1.7.0 (valid 1-5 for 1.6.x compat).
      and ((has("autonomy") | not) or (.autonomy | type == "number" and floor == . and . >= 1 and . <= 5))
      and ((has("package_manager") | not) or (.package_manager == "auto" or .package_manager == "pnpm" or .package_manager == "npm" or .package_manager == "bun" or .package_manager == "yarn"))
      and ((has("loop_safety") | not) or (.loop_safety | loop))
      and ((has("mandatory_pipeline") | not) or (.mandatory_pipeline | pipeline))
      and ((has("gate") | not) or (.gate | gate))
      and ((has("security_gate") | not) or (.security_gate | security_gate))
      and ((has("post_edit") | not) or (.post_edit | post_edit))
      and ((has("ui_verify") | not) or (.ui_verify | ui_verify))
      and ((has("gate_profiles") | not) or (.gate_profiles | type == "object" and all(.[]; type == "object")));
    if (valid_manifest | not) then error("invalid project manifest")
    elif (.[0] | has("ui_verify") | not) then "ABSENT"
    else
      .[0].ui_verify as $u |
      "OK",
      (if ($u | has("port")) then "PORT\t\($u.port | floor)" else empty end),
      (if ($u | has("path")) then "PATH\t\($u.path)" else empty end),
      (if ($u | has("static")) then "STATIC\t\($u.static)" else empty end),
      ($u.exclude[]? | "EXCLUDE\t\(.)")
    end
  '
}

# Use this checkout only. The common Git directory can belong to another HEAD.
_uvc_load_config() {
  local dir="$1" top cand entry blob parsed tag val
  _UVC_CFG_PORT=3000
  _UVC_CFG_PATH="/"
  _UVC_CFG_STATIC="auto"
  _UVC_EXCLUDES=()
  _UVC_CFG_ERROR=""
  _UVC_CFG_FILE=""

  top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || top=""
  local -a dirs=("$dir")
  if [ -n "$top" ] && [ "$top" != "$dir" ]; then dirs+=("$top"); fi
  for dir in "${dirs[@]}"; do
    cand="$dir/.trellis.json"
    entry=$(git -C "$dir" ls-tree HEAD -- .trellis.json 2>/dev/null) || entry=""
    [ -n "$entry" ] || [ -e "$cand" ] || [ -L "$cand" ] || continue
    _UVC_CFG_FILE="$cand"

    # Compare bytes too: diff can hide assume-unchanged / skip-worktree edits.
    # Parse the immutable checked blob, never reopen the worktree file as policy.
    blob=""
    case "$entry" in
      "100644 blob "*|"100755 blob "*) blob=${entry#* blob }; blob=${blob%%$'\t'*} ;;
    esac
    if [ -z "$blob" ] || [ -L "$cand" ] || [ ! -f "$cand" ] ||
       ! git -C "$dir" diff --quiet --no-ext-diff HEAD -- .trellis.json 2>/dev/null ||
       [ "$(git hash-object --no-filters -- "$cand" 2>/dev/null)" != "$blob" ]; then
      _UVC_CFG_ERROR="ignored ui_verify settings from .trellis.json (requires an unchanged regular file tracked at HEAD)"
      return 0
    fi
    if ! command -v jq >/dev/null 2>&1; then
      _UVC_CFG_ERROR="ignored ui_verify settings from .trellis.json (jq unavailable for validation)"
      return 0
    fi
    if ! parsed=$(set -o pipefail; git -C "$dir" cat-file blob "$blob" | _uvc_manifest_settings 2>/dev/null); then
      _UVC_CFG_ERROR="ignored ui_verify settings from .trellis.json (expected one valid project manifest with unique exclusions)"
      return 0
    fi
    [ "$parsed" != "ABSENT" ] || continue
    while IFS=$'\t' read -r tag val; do
      case "$tag" in
        PORT) _UVC_CFG_PORT="$val" ;;
        PATH) _UVC_CFG_PATH="$val" ;;
        STATIC) _UVC_CFG_STATIC="$val" ;;
        EXCLUDE) _UVC_EXCLUDES+=("$val") ;;
      esac
    done <<< "$parsed"
    return 0
  done
  return 0
}

# _uvc_filter_excludes
#   Filter NUL-delimited paths on stdin against _UVC_EXCLUDES globs.
#   Supports ** (any depth), * (single segment), ? (single non-/ char), and
#   trailing / (directory prefix).
_uvc_filter_excludes() {
  if [ "${#_UVC_EXCLUDES[@]}" -eq 0 ]; then
    /bin/cat
    return $?
  fi
  if command -v perl >/dev/null 2>&1; then
    /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB perl -0e '
      use strict;
      my @res;
      for my $pat (@ARGV) {
        $pat =~ s{\A\./}{};
        $pat .= "**" if $pat =~ m{/\z};
        $pat =~ s{\*{2,}}{**}g;
        $pat =~ s{(?:\*\*/)+}{**/}g;
        my $re = "";
        my $i = 0;
        my $len = length($pat);
        while ($i < $len) {
          if (substr($pat, $i, 3) eq "**/") {
            $re .= "(?:.*/)?";
            $i += 3;
          } elsif (substr($pat, $i, 2) eq "**") {
            $re .= ".*";
            $i += 2;
          } else {
            my $ch = substr($pat, $i, 1);
            if ($ch eq "*") { $re .= "[^/]*"; }
            elsif ($ch eq "?") { $re .= "[^/]"; }
            else { $re .= quotemeta($ch); }
            $i += 1;
          }
        }
        push @res, qr/\A$re\z/s;
      }
      while (my $line = <STDIN>) {
        chomp $line;
        my $skip = 0;
        for my $r (@res) {
          if ($line =~ $r) { $skip = 1; last; }
        }
        print "$line\0" unless $skip;
      }
    ' -- "${_UVC_EXCLUDES[@]}"
    return $?
  fi
  local line pat skip
  while IFS= read -r -d '' line; do
    skip=0
    for pat in "${_UVC_EXCLUDES[@]}"; do
      pat="${pat#./}"
      case "$pat" in */) pat="${pat}*" ;; esac
      # shellcheck disable=SC2254
      case "$line" in
        $pat) skip=1; break ;;
      esac
    done
    [ "$skip" -eq 1 ] || printf '%s\0' "$line"
  done
}

# Return tagged display records. Raw names stay NUL-delimited until after
# sorting, filtering, filesystem lookup and bytewise file:// encoding.
_uvc_describe_paths() {
  local project_dir="$1" static="$2"
  if ! command -v perl >/dev/null 2>&1; then
    # A matching path is enough to reach the missing-Perl advisory.
    local path displayed=0
    while IFS= read -r -d '' path; do
      [ "$displayed" -lt 50 ] || continue
      displayed=$((displayed + 1))
      path=${path//\\/\\\\}
      path=${path//$'\n'/\\n}
      path=${path//$'\r'/\\r}
      path=${path//$'\t'/\\t}
      printf 'UI\t%s\n' "$path"
    done
    return 0
  fi
  /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB perl -0 -MCwd=abs_path -e '
    use strict;
    sub display {
      my ($name) = @_;
      $name =~ s/\\/\\\\/g;
      $name =~ s/\n/\\n/g;
      $name =~ s/\r/\\r/g;
      $name =~ s/\t/\\t/g;
      $name =~ s/([\x00-\x1f\x7f])/sprintf("\\x%02X", ord($1))/ge;
      return $name;
    }
    my ($root, $static) = @ARGV;
    my $prefix = $root eq "/" ? "/" : "$root/";
    my ($seen, $eligible, $escaped) = (0, 0, 0);
    while (defined(my $rel = <STDIN>)) {
      chomp $rel;
      print "UI\t", display($rel), "\n" if ++$seen <= 50;
      next if $static eq "false" || $rel !~ /\.html\z/i;
      my $full = "$prefix$rel";
      next unless lstat($full);
      my $real = abs_path($full);
      if (!defined $real || index($real, $prefix) != 0 || index("$real/", "$prefix.git/") == 0) {
        print "ESCAPE\t", display($rel), "\n" if ++$escaped <= 50;
        next;
      }
      next unless -f $real;
      next if ++$eligible > 3;
      $real =~ s/([^A-Za-z0-9\/._~-])/sprintf("%%%02X", ord($1))/ge;
      print "OK\t", display($rel), "\tfile://$real\n";
    }
    print "TOTAL\t$eligible\n" if $eligible;
    close STDOUT or exit 2;
  ' "$project_dir" "$static"
}

# Match an ERE against each complete Git record. BSD grep can match an
# embedded newline as an end-of-line even with -z. Never fork per path.
_uvc_match_paths() {
  local path=""
  shopt -s nocasematch
  while IFS= read -r -d '' path; do
    [ -n "$path" ] || return 2
    if [[ "$path" =~ $UI_REGEX ]]; then
      printf '%s\0' "$path" || return 2
    fi
  done
  [ -z "$path" ]
}

ui_changed_files() (
  set -o pipefail
  command -v git >/dev/null 2>&1 || return 2
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 2
  [[ "" =~ $UI_REGEX ]] || [ "$?" -eq 1 ] || return 3
  _uvc_git_changed_paths | _uvc_match_paths | _uvc_filter_excludes |
    LC_ALL=C sort -zu | _uvc_describe_paths "$1" "$2" || return 2
)

# detect_visual_tool
#   Echo the name of an available visual/screenshot tool, or nothing.
#   - If UI_SHOT_CMD is set, the operator/test has supplied a tool → echo "custom".
#   - Else probe `npx playwright --version`, bounded by the perl-alarm shim and
#     `--no-install` so it cannot trigger a network install. Echo "playwright"
#     on success, nothing otherwise. Fail-open: any probe error → nothing
#     (caller maps "no tool" → advisory, never block).
detect_visual_tool() {
  if [ -n "${UI_SHOT_CMD:-}" ]; then
    printf 'custom'
    return 0
  fi
  command -v npx >/dev/null 2>&1 || return 0
  if run_with_timeout "$UI_VERIFY_TIMEOUT" \
       npx --no-install playwright --version >/dev/null 2>&1; then
    printf 'playwright'
    return 0
  fi
  return 0
}

# server_up <url>
#   Best-effort dev-server reachability probe. Returns 0 iff reachable.
#   Absence of curl → treat as "could not probe" (return non-zero); the caller
#   maps that to advisory (fail-open), not block.
server_up() {
  local url="$1"
  command -v curl >/dev/null 2>&1 || return 1
  run_with_timeout "$UI_VERIFY_TIMEOUT" \
    curl -sf -o /dev/null --max-time 2 "$url" >/dev/null 2>&1
}

# Inspect rejected worktree data only for a diagnostic. Never apply its values
# or follow a symlink, and don't wait on a FIFO substituted for the file.
_uvc_has_ui_settings() {
  perl -MFcntl -MJSON::PP -e '
    sysopen(my $fh, $ARGV[0], O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or exit 1;
    -f $fh or exit 1;
    my $limit = 1024 * 1024;  # Native preflight CONFIG_LIMIT.
    my $n = read($fh, my $raw, $limit + 1);
    exit 1 unless defined $n && $n <= $limit;
    my @docs = JSON::PP->new->utf8->incr_parse($raw);
    for my $doc (@docs) {
      exit 0 if ref($doc) eq "HASH" && exists $doc->{ui_verify};
    }
    exit 1;
  ' "$1" 2>/dev/null
}

# _uvc_emit <verdict> <reason> [artifact-path...]
#   Print the single-line JSON verdict. Prefers jq; falls back to a hand-built
#   line (with minimal escaping) when jq is absent, so the core stays usable in
#   jq-less environments and the test layer always gets parseable output.
_uvc_emit() {
  local verdict="$1" reason="$2"
  # Ignored policy must never bypass a capture or suppress a block.
  if [ "$verdict" != skip ] && [ -n "${_UVC_CFG_ERROR:-}" ] && _uvc_has_ui_settings "$_UVC_CFG_FILE"; then
    reason="$reason The hook ${_UVC_CFG_ERROR}."
  fi
  shift 2
  local -a arts=()
  local a
  for a in "$@"; do
    [ -n "$a" ] && arts+=("$a")
  done
  if command -v jq >/dev/null 2>&1; then
    if [ "${#arts[@]}" -eq 0 ]; then
      jq -nc --arg v "$verdict" --arg r "$reason" '{verdict: $v, reason: $r, artifacts: []}'
    else
      printf '%s\0' "${arts[@]}" | jq -Rsc --arg v "$verdict" --arg r "$reason" \
        '(split("\u0000") | if length > 0 and .[-1] == "" then .[:-1] else . end) as $a | {verdict: $v, reason: $r, artifacts: $a}'
    fi
    return 0
  fi
  # jq-less fallback: escape backslash, double-quote, and newlines.
  local er es joined=""
  er=$(printf '%s' "$reason" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' | tr '\n' ' ')
  for a in ${arts[@]+"${arts[@]}"}; do
    es=$(printf '%s' "$a" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g')
    joined="${joined:+${joined},}\"${es}\""
  done
  printf '{"verdict":"%s","reason":"%s","artifacts":[%s]}\n' "$verdict" "$er" "$joined"
}

# Resolve each parent before creating anything beneath it. Reserve a fresh
# file so an existing symlink or stale screenshot cannot supply the result.
_uvc_new_shot() {
  /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB perl -MCwd=getcwd -MFile::Temp=tempfile -e '
    use strict;
    my $root = shift;
    my $prefix = $root eq "/" ? "/" : "$root/";
    chdir $root or exit 1;
    for my $part (qw(.claude screenshots)) {
      mkdir $part, 0700 unless -e $part || -l $part;
      chdir $part or exit 1;
      my $dir = getcwd();
      exit 1 unless defined $dir && index($dir, $prefix) == 0 && index("$dir/", "$prefix.git/") != 0;
    }
    my ($fh, $name) = tempfile("ui-verify-XXXXXXXX", SUFFIX => ".png", DIR => ".");
    close $fh or exit 1;
    $name =~ s{^\./}{};
    print getcwd(), "/", $name;
  ' "$1" 2>/dev/null
}

# Recheck the canonical path after the tool runs, including parent changes.
_uvc_valid_shot() {
  /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB perl -MCwd=abs_path -e '
    use strict;
    my ($root, $path) = @ARGV;
    my $prefix = $root eq "/" ? "/" : "$root/";
    my $real = abs_path($path);
    exit 1 unless defined $real && $real eq $path && index($real, $prefix) == 0;
    my @s = lstat $path;
    exit 1 unless @s && -f _ && $s[3] == 1;
    exit 0 if $s[7] > 0;
    unlink $path;
    exit 1;
  ' "$1" "$2"
}

# _uvc_run_shot <url> <out_path>
#   Run the configured screenshot command under the perl-alarm timeout ceiling.
_uvc_run_shot() {
  local target_url="$1" out_path="$2"
  if [ -n "${UI_SHOT_CMD:-}" ]; then
    # Operator/test-supplied command. Word-split intentionally so a multi-word
    # command works; receives "<url> <out>".
    # shellcheck disable=SC2086
    run_with_timeout "$UI_VERIFY_TIMEOUT" $UI_SHOT_CMD "$target_url" "$out_path" >/dev/null 2>&1
  else
    run_with_timeout "$UI_VERIFY_TIMEOUT" \
      npx --no-install playwright screenshot --full-page "$target_url" "$out_path" >/dev/null 2>&1
  fi
}

# ui_verify_decision [project_dir]
#   The decision core. Prints one JSON verdict line to stdout, returns 0.
#   project_dir defaults to CODEX_PROJECT_DIR / CLAUDE_PROJECT_DIR / $PWD.
#
#   The entire body runs inside a subshell `( ... )`. This contains the `cd`
#   below so that sourcing this file and calling the function IN-PROCESS (the
#   Phase-4 execute body does exactly this) does NOT mutate the caller's cwd.
#   stdout and the exit status still propagate; `return N` exits the subshell
#   with status N, which the function returns. Callers read the verdict from
#   stdout, not the status.
ui_verify_decision() (
  local project_dir="${1:-${CODEX_PROJECT_DIR:-${CLAUDE_PROJECT_DIR:-$PWD}}}"
  cd "$project_dir" 2>/dev/null || {
    _uvc_emit advisory "ui-verify: could not enter project dir ${project_dir}; skipping verification." ""
    return 0
  }

  # --- Load portable project ui_verify settings from .trellis.json (as data). ---
  project_dir="$(pwd -P)"
  _uvc_load_config "$project_dir"

  local eff_port="${UI_PORT:-$_UVC_CFG_PORT}"
  local eff_path="${UI_PATH:-$_UVC_CFG_PATH}"
  local eff_static="${UI_STATIC:-$_UVC_CFG_STATIC}"
  case "$eff_static" in
    true|false|auto) ;;
    *)
      _uvc_emit advisory \
        "ui-verify: invalid ui_verify.static value '${eff_static}' (expected true, false, or auto); skipping visual verification." \
        ""
      return 0
      ;;
  esac

  # --- PRESENCE GATE: no UI files changed → not applicable. ---
  local touched touched_status
  if touched="$(ui_changed_files "$project_dir" "$eff_static")"; then
    :
  else
    touched_status=$?
    if [ "$touched_status" -eq 3 ]; then
      _uvc_emit advisory \
        "ui-verify: UI_REGEX is invalid; changed-file detection could not run, so visual verification was skipped." \
        ""
    else
      _uvc_emit advisory \
        "ui-verify: git changed-file inspection failed in ${project_dir}; visual verification was skipped." \
        ""
    fi
    return 0
  fi
  if [ -z "$touched" ]; then
    if [ "${UI_TURN_STATUS:-unarmed}" = unknown ]; then
      _uvc_emit advisory "ui-verify: the commits since the last recorded Stop are unknown, so committed UI changes cannot be determined and visual verification may be required." ""
    else
      _uvc_emit skip "ui-verify: no UI files changed this turn." ""
    fi
    return 0
  fi
  local touched_line="" kind rel target_url total_html=0
  local -a static_rels=() static_urls=() escaped_rels=()
  while IFS=$'\t' read -r kind rel target_url; do
    case "$kind" in
      UI) touched_line="${touched_line:+${touched_line},}${rel}" ;;
      OK) static_rels+=("$rel"); static_urls+=("$target_url") ;;
      TOTAL) total_html="$rel" ;;
      ESCAPE) escaped_rels+=("$rel") ;;
    esac
  done <<< "$touched"

  if ! command -v perl >/dev/null 2>&1; then
    _uvc_emit advisory \
      "ui-verify: UI files changed (${touched_line}), but bounded visual verification is unavailable (Perl not found). No external visual probe was started; re-verify manually." \
      ""
    return 0
  fi

  # --- Probe for a visual tool. ---
  local tool
  tool="$(detect_visual_tool)"
  if [ -z "$tool" ]; then
    _uvc_emit advisory \
      "ui-verify: UI files changed (${touched_line}) but no screenshot tool is available (npx playwright not found). Cannot verify visually — note this in your response. Install Playwright or set UI_SHOT_CMD to enable the gate." \
      ""
    return 0
  fi

  local shot_path unsafe_output="ui-verify: could not create a safe screenshot file inside the project root under .claude/screenshots. Check directory permissions and symlinks."
  local url="http://localhost:${eff_port}${eff_path}"

  # --- Dev server path (unless static mode is forced true). ---
  if [ "$eff_static" != "true" ] && server_up "$url"; then
    if ! shot_path=$(_uvc_new_shot "$project_dir"); then
      _uvc_emit advisory "$unsafe_output"
      return 0
    fi

    # Capture status with `&& rc=0 || rc=$?` on the same logical line so a caller
    # running `set -e` cannot abort the function between the call and the capture
    # (a perl-alarm timeout returns 142 — a non-zero we must observe, not crash on).
    local rc=0
    _uvc_run_shot "$url" "$shot_path" && rc=0 || rc=$?

    if [ "$rc" -eq 142 ]; then
      _uvc_valid_shot "$project_dir" "$shot_path" || true
      # Timeout fired → infra/fail-open, not a real failure to verify.
      _uvc_emit advisory \
        "ui-verify: UI files changed (${touched_line}); screenshot via ${tool} timed out after ${UI_VERIFY_TIMEOUT}s. Treating as unverified (fail-open) — re-verify manually." \
        ""
      return 0
    fi

    if _uvc_valid_shot "$project_dir" "$shot_path"; then
      # Tool ran and produced a non-empty artifact → PASS.
      _uvc_emit pass \
        "ui-verify: screenshot captured via ${tool} for ${url} (UI files: ${touched_line})." \
        "$shot_path"
      return 0
    fi

    # Tool present, server up, command ran (rc!=142), yet produced nothing → the
    # real gate. This is the only path that yields "block".
    _uvc_emit block \
      "ui-verify: a visual tool (${tool}) is present and the dev server is up at ${url}, but the screenshot produced no artifact we could verify inside the project root (UI files: ${touched_line}). Capture a screenshot of the changed UI and attach it before finishing." \
      ""
    return 0
  fi

  # --- Static HTML fallback (auto when server unreachable, or static=true). ---
  if [ "$eff_static" != "false" ]; then
    if [ "${#static_rels[@]}" -gt 0 ]; then
      local idx=0 rc=0
      local -a captured_shots=() captured_pages=()
      while [ "$idx" -lt "${#static_rels[@]}" ]; do
        rel="${static_rels[$idx]}"
        target_url="${static_urls[$idx]}"
        if ! shot_path=$(_uvc_new_shot "$project_dir"); then
          _uvc_emit advisory "$unsafe_output"
          return 0
        fi
        _uvc_run_shot "$target_url" "$shot_path" && rc=0 || rc=$?
        if [ "$rc" -eq 142 ]; then
          _uvc_valid_shot "$project_dir" "$shot_path" || true
          _uvc_emit advisory \
            "ui-verify: UI files changed (${touched_line}); static screenshot via ${tool} for ${rel} timed out after ${UI_VERIFY_TIMEOUT}s. Treating as unverified (fail-open) — re-verify manually." \
            ""
          return 0
        fi
        if ! _uvc_valid_shot "$project_dir" "$shot_path"; then
          _uvc_emit block \
            "ui-verify: a visual tool (${tool}) is present and static page ${rel} (${target_url}) was attempted, but the screenshot produced no artifact we could verify inside the project root (UI files: ${touched_line}). Capture a screenshot of the changed UI and attach it before finishing." \
            ""
          return 0
        fi
        captured_shots+=("$shot_path")
        captured_pages+=("$rel")
        idx=$((idx + 1))
      done

      local pages_line="" p
      for p in "${captured_pages[@]}"; do
        pages_line="${pages_line:+${pages_line}, }${p}"
      done
      local summary
      if [ "$total_html" -gt "${#captured_pages[@]}" ]; then
        summary="ui-verify: static screenshots captured via ${tool} for ${pages_line} (${#captured_pages[@]} of ${total_html} changed HTML pages; UI files: ${touched_line})."
      elif [ "${#captured_pages[@]}" -gt 1 ]; then
        summary="ui-verify: static screenshots captured via ${tool} for ${pages_line} (UI files: ${touched_line})."
      else
        summary="ui-verify: static screenshot captured via ${tool} for ${pages_line} (UI files: ${touched_line})."
      fi
      _uvc_emit pass "$summary" "${captured_shots[@]}"
      return 0
    fi

    if [ "${#escaped_rels[@]}" -gt 0 ]; then
      local escaped_line="" e
      for e in "${escaped_rels[@]}"; do
        escaped_line="${escaped_line:+${escaped_line}, }${e}"
      done
      _uvc_emit advisory \
        "ui-verify: UI files changed (${touched_line}); static verification refused symlink escape outside project root (${escaped_line}). Start a dev server or keep HTML targets inside the project root (configure ui_verify in .trellis.json)." \
        ""
      return 0
    fi

    if [ "$eff_static" = "true" ]; then
      _uvc_emit advisory \
        "ui-verify: UI files changed (${touched_line}); ui_verify.static is true so no dev server was probed, and no changed .html files exist in the worktree to capture. Re-verify manually or adjust ui_verify in .trellis.json." \
        ""
      return 0
    fi
  fi

  # Server-down (or CSS-only / non-HTML static fallback miss) sits between
  # fail-open and the real gate. Under the contract we treat "could not attempt"
  # as ADVISORY. The gate only blocks when the tool RAN and produced nothing.
  _uvc_emit advisory \
    "ui-verify: UI files changed (${touched_line}); a visual tool (${tool}) is available but the dev server is not reachable at ${url}. Start it (e.g. \`npm run dev\`) and re-verify, or configure ui_verify (port, path, static, exclude) in .trellis.json." \
    ""
  return 0
)

# --- Run-as-main guard ------------------------------------------------------
# When this file is sourced, only the function definitions above take effect —
# no flags, no stdin read, no exits leak into the caller. When executed
# directly (or from a test that runs it as a script), enable strict flags and
# print a verdict. The core itself always exits 0; the verdict is in the JSON.
if [ "${BASH_SOURCE[0]:-}" = "${0:-}" ]; then
  export GIT_OPTIONAL_LOCKS=0
  set -euo pipefail
  ui_verify_decision "$@"
  exit 0
fi
