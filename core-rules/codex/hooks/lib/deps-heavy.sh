#!/usr/bin/env bash
# Heavy shared helpers for Trellis hooks, split from lib/deps.sh so the hooks
# that never call them do not parse them. Loaded only by _se_load_heavy in
# lib/deps.sh (eagerly by the hooks that use these functions, lazily by its
# first-call stubs); never sourced directly.


# An inherited Claude project is only a fallback for Codex. If the Codex
# event names another Git worktree, do not silently verify the inherited tree.
# A subdirectory in the same worktree and an explicit CODEX_PROJECT_DIR retain
# the existing precedence. Missing event cwd is not inferred from process cwd.
_se_inherited_project_mismatch() {
  local input="$1" project="$2" cwd expected actual
  [ -z "${CODEX_PROJECT_DIR:-}" ] && [ -n "${CLAUDE_PROJECT_DIR:-}" ] || return 1
  cwd=$(printf '%s' "$input" | jq -r 'if (.cwd | type) == "string" then .cwd else empty end' 2>/dev/null) || cwd=""
  [ -n "$cwd" ] && [ -d "$cwd" ] || return 1
  expected=$(git -C "$project" rev-parse --show-toplevel 2>/dev/null) || return 1
  actual=$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null) || return 1
  expected=$(CDPATH='' cd -P -- "$expected" 2>/dev/null && pwd -P) || return 1
  actual=$(CDPATH='' cd -P -- "$actual" 2>/dev/null && pwd -P) || return 1
  [ "$expected" != "$actual" ]
}

# _se_fp_classify — NUL-separated root-relative paths on stdin; one record per
# path on stdout ("F" regular file, "L" symlink + hex of the raw target bytes,
# "X" absent). Fails on anything whose content it cannot cover: a directory
# (submodule or nested repo), a special file, or a path holding a newline or
# tab. The target is hex-encoded because $(readlink) would drop trailing
# newlines and make distinct targets collide.
_se_fp_classify() {
  local p target
  while IFS= read -r -d '' p; do
    case "$p" in *$'\n'*|*$'\t'*) return 1 ;; esac
    if [ -L "$p" ]; then
      target=$(readlink "$p" | od -An -tx1 | tr -d ' \n') || return 1
      [ -n "$target" ] || return 1
      printf 'L\t%s\t%s\n' "$p" "$target"
    elif [ -f "$p" ]; then
      printf 'F\t%s\n' "$p"
    elif [ -e "$p" ]; then
      return 1
    else
      printf 'X\t%s\n' "$p"
    fi
  done
}

# Restrict Git's view at the source, including tracked hook-state files and
# porcelain metadata (filtering only the content hash would still churn).
# .pi/subagent-schedules is pi's own session output (validate-project-pi.sh),
# which another agent in a shared checkout writes while this turn edits nothing.
# Both harnesses leave state in a shared checkout: exclude the same narrow
# state paths for either harness, while keeping real rules and nested paths.
__se_hook_state_pathspec=(':/'
  ':(exclude,top).claude/.fail-counter'
  ':(exclude,top).codex/.fail-counter'
  ':(exclude,top).codex/.reread-state'
  ':(exclude,top,glob).codex/.review-done-*'
  ':(exclude,top).claude/.reread-state'
  ':(exclude,top,glob).claude/.review-done-*'
  ':(exclude,top).claude/session-surgical'
  ':(exclude,top).pi/.fail-counter'
  ':(exclude,top).pi/.reread-state'
  ':(exclude,top).pi/subagent-schedules'
  ':(exclude,top).agents/.fail-counter'
  ':(exclude,top).agents/.reread-state'
  ':(exclude,top,glob).agents/.review-done-*')
_se_hook_state_git() {
  git "$@" -- "${__se_hook_state_pathspec[@]}"
}

# Filter Git's NUL-delimited index tags in one process. Only paths needing
# inspection reach the shell; sparse absences are filtered there too. If Perl
# is unavailable, retain the slower shell fallback instead of refusing a
# benign no-flags worktree.
_se_flagged_candidates() {
  local sparse="$1" mode="${2:-paths}" record="" tag path seen=0
  if command -v perl >/dev/null 2>&1; then
    /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB perl -0e '
      use strict; binmode STDIN; binmode STDOUT; my ($sparse, $mode) = @ARGV;
      my $seen = 0;
      while (1) {
        $! = 0;
        my $row = <STDIN>;
        if (!defined($row)) { exit 1 if $!; last }
        my ($tag, $path);
        if ($mode eq "cached") {
          if ($row eq "trellis-stop-flags-cache-v1\0") { exit 1 if $seen; $seen=1; next }
          exit 1 if $seen;
          $row =~ /\A([Ss]|[a-z]) (.+)\0\z/s or exit 1;
          ($tag, $path) = ($1, $2);
        } else {
          next unless $row =~ /\A([Ss]|[a-z]) (.*)\0\z/s;
          ($tag, $path) = ($1, $2);
        }
        if ($mode eq "tagged") { print $row or exit 1; next }
        next if $sparse eq "true" && ($tag eq "S" || $tag eq "s") && !-e $path && !-l $path;
        print $path, "\0" or exit 1;
      }
      exit 1 if $mode eq "cached" && !$seen;
      close(STDIN) or exit 1;
      close(STDOUT) or exit 1;
    ' "$sparse" "$mode"
  else
    while IFS= read -r -d '' record; do
      if [ "$mode" = cached ] && [ "$record" = trellis-stop-flags-cache-v1 ]; then
        [ "$seen" -eq 0 ] || return 1
        seen=1
        continue
      fi
      [ "$mode" != cached ] || [ "$seen" -eq 0 ] || return 1
      tag=${record:0:1}; path=${record:2}
      case "$record" in
        S\ *|s\ *|[abcdefghijklmnopqrstuvwxyz]\ *) ;;
        *) [ "$mode" != cached ] || return 1; continue ;;
      esac
      [ "$mode" != cached ] || [ -n "$path" ] || return 1
      if [ "$mode" = tagged ]; then
        printf '%s\0' "$record" || return 1
        continue
      fi
      case "$tag" in
        S|s) [ "$sparse" != true ] || [ -e "$path" ] || [ -L "$path" ] || continue ;;
      esac
      printf '%s\0' "$path" || return 1
    done
    if [ "$mode" = cached ]; then
      [ "$seen" -eq 1 ] && [ -z "$record" ] || return 1
    fi
  fi
}

# An old index's inode/size and high-resolution mtime/ctime let Stop recognize
# an unchanged index. Recent timestamps are never trusted (the same racy-time
# protection used by the content fingerprint cache).
_se_index_stamp() {
  local stamp
  case "${__se_stat_style:-auto}" in
    bsd) stamp=$(/usr/bin/stat -L -f '%d:%i:%z:%m:%c:%.9Fm:%.9Fc' "$1" 2>/dev/null) || return 1 ;;
    gnu) stamp=$(/usr/bin/stat -L -c '%d:%i:%s:%Y:%Z:%y:%z' "$1" 2>/dev/null) || return 1 ;;
    *) stamp=$(/usr/bin/stat -L -c '%d:%i:%s:%Y:%Z:%y:%z' "$1" 2>/dev/null) \
         || stamp=$(/usr/bin/stat -L -f '%d:%i:%z:%m:%c:%.9Fm:%.9Fc' "$1" 2>/dev/null) || return 1 ;;
  esac
  [[ "$stamp" =~ ^[0-9]+:[0-9]+:[0-9]+:[0-9]+:[0-9]+: ]] || return 1
  printf '%s' "$stamp"
}

# _se_unmasked_index <dir> [known-top] — print a private temporary directory
# holding an index with visibility flags cleared and a NUL-delimited list of
# those paths, or nothing when none need inspection. The caller removes it.
# Missing sparse-checkout paths are intentionally left masked. Internal callers
# that just resolved the Git root can pass known-top to avoid resolving it twice.
_se_unmasked_index() (
  set -o pipefail
  local top path complete=0 sparse real tmp names result index_id after keytmp recordtmp
  # This function runs in a subshell. Bash 3.2 drops local variables before
  # its EXIT trap, so keep the cleanup path in subshell scope instead.
  __se_unmask_work=""
  local cached_top="" cached_real="" cached_id="" cached_seal="" seal="" actual="" marker="" trailing=""
  local stamp="" after_stamp="" cutoff=0
  local -a flagged=()
  if [ "${2:-}" = known-top ]; then top="$1"; else top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) || exit 1; fi
  [ -n "$top" ] && cd "$top" || exit 1
  if [ -n "${__se_flag_cache:-}" ] && [ -d "$__se_flag_cache" ]; then
    # Cache candidate tags, not sparse-file existence. Recent or unstatable
    # indexes are hashed; an old stable index is identified by its metadata.
    # A normal worktree root has its index here; any explicit Git routing or
    # linked-worktree layout takes Git's authoritative resolver instead.
    if [ -d .git ] && [ -z "${GIT_INDEX_FILE+x}${GIT_DIR+x}${GIT_COMMON_DIR+x}${GIT_WORK_TREE+x}" ]; then
      real=.git/index
    else
      real=$(git rev-parse --git-path index 2>/dev/null) && [ -n "$real" ] || exit 1
    fi
    keytmp="$__se_flag_cache/key.$$"; recordtmp="$__se_flag_cache/records.$$"
    if [ -e "$__se_flag_cache/records" ] || [ -L "$__se_flag_cache/records" ]; then
      [ -f "$__se_flag_cache/records" ] && [ ! -L "$__se_flag_cache/records" ] \
        && [ -r "$__se_flag_cache/records" ] || exit 1
    fi
    if [ -f "$__se_flag_cache/key" ]; then
      { IFS= read -r -d '' cached_top && IFS= read -r -d '' cached_real && IFS= read -r -d '' cached_id \
        && IFS= read -r -d '' cached_seal; } < "$__se_flag_cache/key" || cached_id=""
    fi
    if [ "$cached_seal" != none ] && ! [[ "$cached_seal" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]]; then cached_id=""; fi
    if [ -f "$real" ]; then
      stamp=$(_se_index_stamp "$real") || stamp=""
      case "${__se_cache_epoch:-}" in ''|*[!0-9]*) ;; *) cutoff=$((__se_cache_epoch - 2)) ;; esac
      if [[ "$stamp" =~ ^[0-9]+:[0-9]+:[0-9]+:([0-9]+):([0-9]+): ]] \
         && [ "${BASH_REMATCH[1]}" -lt "$cutoff" ] && [ "${BASH_REMATCH[2]}" -lt "$cutoff" ]; then
        index_id="stamp:$stamp"
      else
        index_id=$(git hash-object --no-filters -- "$real" 2>/dev/null) && [ -n "$index_id" ] || exit 1
        after_stamp=$(_se_index_stamp "$real") || after_stamp=""
        [ -z "$stamp" ] || [ "$stamp" = "$after_stamp" ] || exit 1
      fi
    elif [ ! -e "$real" ] && [ ! -L "$real" ]; then
      index_id=missing
    else
      exit 1
    fi
    if [ "$cached_top" != "$top" ] || [ "$cached_real" != "$real" ] || [ "$cached_id" != "$index_id" ] \
       || [ ! -f "$__se_flag_cache/records" ]; then
      # Cache the on-disk visibility flags, not Git's transient clearing of
      # present sparse paths. A later config-only change must not hide them.
      ( umask 077 && _se_hook_state_git -c core.sparseCheckout=false ls-files -v -z 2>/dev/null \
        | _se_flagged_candidates false tagged > "$recordtmp" ) || exit 1
      # An explicit terminal record distinguishes a valid empty scan from a
      # truncated or erased file. Seal nonempty candidate sets so removing or
      # replacing otherwise well-formed rows cannot look like a valid cache.
      if [ -s "$recordtmp" ]; then seal=flagged; else seal=none; fi
      ( umask 077 && printf 'trellis-stop-flags-cache-v1\0' >> "$recordtmp" ) || exit 1
      if [ "$seal" = flagged ]; then
        seal=$(git hash-object --no-filters -- "$recordtmp" 2>/dev/null) || exit 1
        [[ "$seal" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || exit 1
      fi
      case "$index_id" in
        stamp:*)
          after_stamp=$(_se_index_stamp "$real") || exit 1
          [ "$after_stamp" = "$stamp" ] || exit 1 ;;
        *)
          if [ -f "$real" ]; then
            after=$(git hash-object --no-filters -- "$real" 2>/dev/null) || exit 1
          elif [ ! -e "$real" ] && [ ! -L "$real" ]; then
            after=missing
          else
            exit 1
          fi
          [ "$after" = "$index_id" ] || exit 1 ;;
      esac
      ( umask 077 && printf '%s\0' "$top" "$real" "$index_id" "$seal" > "$keytmp" ) || exit 1
      mv -f "$recordtmp" "$__se_flag_cache/records" && mv -f "$keytmp" "$__se_flag_cache/key" || exit 1
      cached_seal="$seal"
    fi
    [ -f "$__se_flag_cache/records" ] && [ ! -L "$__se_flag_cache/records" ] \
      && [ -r "$__se_flag_cache/records" ] || exit 1
    if [ "$cached_seal" = none ]; then
      # Validate the singleton marker without starting Perl in the common
      # unflagged case; trailing complete or partial rows are errors.
      { IFS= read -r -d '' marker && [ "$marker" = trellis-stop-flags-cache-v1 ] \
        && ! IFS= read -r -d '' trailing && [ -z "$trailing" ]; } < "$__se_flag_cache/records" || exit 1
      exit 0
    fi
    actual=$(git hash-object --no-filters -- "$__se_flag_cache/records" 2>/dev/null) || exit 1
    [ "$actual" = "$cached_seal" ] || exit 1
    sparse=$(git config --bool core.sparseCheckout 2>/dev/null || true)
    while IFS= read -r -d '' path; do
      if [ -z "$path" ]; then complete=1; continue; fi
      flagged+=("$path")
    done < <(if _se_flagged_candidates "$sparse" cached < "$__se_flag_cache/records"; then printf '\0'; fi)
  else
    sparse=$(git config --bool core.sparseCheckout 2>/dev/null || true)
    while IFS= read -r -d '' path; do
      if [ -z "$path" ]; then complete=1; continue; fi
      flagged+=("$path")
    done < <(if _se_hook_state_git ls-files -v -z 2>/dev/null | _se_flagged_candidates "$sparse"; then printf '\0'; fi)
  fi
  [ "$complete" -eq 1 ] || exit 1
  [ "${#flagged[@]}" -gt 0 ] || exit 0
  [ -n "${real:-}" ] || real=$(git rev-parse --git-path index 2>/dev/null) || exit 1
  [ -f "$real" ] || exit 1
  __se_unmask_work=$(umask 077; mktemp -d "${TMPDIR:-/tmp}/trellis-flags.XXXXXX") || exit 1
  trap '[ -z "$__se_unmask_work" ] || rm -rf "${__se_unmask_work:?}"' EXIT
  tmp="$__se_unmask_work/index"; names="$__se_unmask_work/paths"
  cp "$real" "$tmp" || exit 1
  printf '%s\0' "${flagged[@]}" > "$names" || exit 1
  # Reinsert the same mode, object ID and stage into the copied index. This
  # clears both flags AND cached stat data, forcing a content comparison even
  # for same-size edits inside Git's filesystem timestamp resolution.
  if ! GIT_INDEX_FILE="$tmp" git ls-files --stage -z 2>/dev/null \
    | /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB perl -0e '
        use strict; binmode STDIN; binmode STDOUT;
        open(my $f, "<", shift) or exit 1; binmode $f;
        my %wanted; while (defined(my $p = <$f>)) { chomp $p; $wanted{$p}=1 }
        close($f) or exit 1;
        while (defined(my $row = <STDIN>)) {
          $row =~ /\A[0-7]{6} [0-9a-f]{40,64} [0-3]\t(.*)\0\z/s or exit 1;
          print $row if $wanted{$1};
        }
      ' "$names" | GIT_INDEX_FILE="$tmp" git -c core.fsmonitor=false update-index -z --index-info 2>/dev/null; then
    exit 1
  fi
  result="$__se_unmask_work"; __se_unmask_work=""
  printf '%s' "$result"
)

# Print only changed paths hidden by visibility flags. Git compares against the
# private index; the real index and its flags remain untouched.
_se_flagged_changed_files() (
  set -o pipefail
  local top
  # Like the allocator, keep cleanup state in this subshell, not a local that
  # Bash 3.2 can discard on an errexit-triggered EXIT trap.
  __se_flagged_work=""
  top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) && [ -n "$top" ] && cd "$top" || exit 1
  __se_flagged_work=$(_se_unmasked_index "$top" known-top) || exit 1
  [ -n "$__se_flagged_work" ] || exit 0
  trap 'rm -rf "${__se_flagged_work:?}"' EXIT
  GIT_INDEX_FILE="$__se_flagged_work/index" _se_hook_state_git -c core.fsmonitor=false diff --no-renames --name-only -z 2>/dev/null \
    | /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB perl -0e '
        use strict; binmode STDIN; binmode STDOUT;
        open(my $f, "<", shift) or exit 1; binmode $f;
        my %wanted; while (defined(my $p = <$f>)) { chomp $p; $wanted{$p}=1 }
        close($f) or exit 1;
        while (defined(my $p = <STDIN>)) { chomp $p; print $p, "\0" if $wanted{$p} }
      ' "$__se_flagged_work/paths"
)

# A conservative line-oriented view for existing receipt/subtree consumers.
# Control-byte paths are encoded so they cannot forge rows or look like docs.
_se_flagged_changed_lines() (
  set -o pipefail
  _se_flagged_changed_files "$1" | while IFS= read -r -d '' path; do
    case "$path" in
      *$'\n'*|*$'\r'*|*$'\t'*) printf '.trellis-encoded-path-%s\n' "$(printf '%s' "$path" | od -An -tx1 | tr -d ' \n')" ;;
      *) printf '%s\n' "$path" ;;
    esac
  done
)

# The fingerprint's hashing half, run by perl so one process replaces awk,
# `git hash-object` and shasum. argv: <cache-file|""> <head> <git status argv>;
# stdin: the classified path records. It hashes the same byte stream the shell
# pipeline always hashed, so fingerprints are unchanged. With a cache file, a
# file whose lstat identity (device, inode, mode, size, mtime, ctime) matches
# its cached entry keeps its cached blob id and only the rest are hashed. An
# entry is cached only when its mtime and ctime are over two seconds older than
# the moment hashing began, so a later same-size write inside one timestamp
# tick can never reuse a stale id. The cache is read only when it is a regular
# file owned by this user with no group or other bits, and replaced atomically.
# shellcheck disable=SC2016  # perl source, expanded by perl
__se_fp_perl='use strict; use Fcntl; use Digest::SHA;
my ($cache, $head, @status) = @ARGV;
binmode STDIN; binmode STDOUT;
my $paths = do { local $/; <STDIN> };
$paths = "" unless defined $paths;
open(my $g, "-|", @status) or exit 1;
binmode $g;
my $st = do { local $/; <$g> };
close($g) or exit 1;
$st = "" unless defined $st;
my $hr = eval { require Time::HiRes; 1 };
my $t0 = time;
my @f = map { /^F\t(.*)$/ ? $1 : () } split /\n/, $paths;
my (%old, %id, %key, %fresh, @miss);
if (length $cache) {
  my @c = lstat $cache;
  if (@c && ($c[2] & 0170000) == 0100000 && $c[4] == $< && ($c[2] & 077) == 0 && open(my $in, "<", $cache)) {
    my $hdr = <$in>;
    if (defined $hdr && $hdr eq "trellis-fp-cache v1\n") {
      while (my $l = <$in>) {
        chomp $l;
        my ($k, $i, $p) = split /\t/, $l, 3;
        $old{$p} = [$k, $i] if defined $p && $i =~ /^(?:[0-9a-f]{40}|[0-9a-f]{64})$/;
      }
    }
    close $in;
  }
}
for my $p (@f) {
  my @s = $hr ? Time::HiRes::lstat($p) : lstat($p);
  exit 1 unless @s && ($s[2] & 0170000) == 0100000;
  $key{$p} = sprintf "%d %d %o %d %.9f %.9f", @s[0, 1, 2, 7, 9, 10];
  $fresh{$p} = $s[9] < $t0 - 2 && $s[10] < $t0 - 2;
  if ($old{$p} && $old{$p}[0] eq $key{$p}) { $id{$p} = $old{$p}[1] } else { push @miss, $p }
}
while (my @chunk = splice @miss, 0, 256) {
  open(my $h, "-|", "git", "hash-object", "--no-filters", "--", @chunk) or exit 1;
  my @ids = <$h>;
  close($h) or exit 1;
  exit 1 unless @ids == @chunk;
  for my $n (0 .. $#chunk) {
    chomp(my $i = $ids[$n]);
    exit 1 unless $i =~ /^(?:[0-9a-f]{40}|[0-9a-f]{64})$/;
    $id{$chunk[$n]} = $i;
  }
}
my $d = Digest::SHA->new(256);
$d->add("head\t$head\n", $st, "\n", $paths, map { "$id{$_}\n" } @f);
print $d->hexdigest, "\n";
if (length $cache) {
  my $tmp = "$cache.tmp.$$";
  if (sysopen(my $o, $tmp, O_WRONLY | O_CREAT | O_EXCL, 0600)) {
    print $o "trellis-fp-cache v1\n";
    print $o "$key{$_}\t$id{$_}\t$_\n" for grep { $fresh{$_} } @f;
    if (close $o) { rename($tmp, $cache) or unlink $tmp } else { unlink $tmp }
  }
}'

# _se_tree_fingerprint <dir> [cache-file]
#   - prints "<head|unborn> <sha256>" over HEAD, the full porcelain-v2 status
#     (HEAD and index object ids, modes, renames, untracked paths) and the
#     content of every non-ignored path that differs from the index or is
#     untracked. Any failed git call or uncoverable path → non-zero, never a
#     partial hash. Ignored files are out of scope, as for the dirty-tree check.
#   - With a cache file (in the Stop state directory), content that has not
#     changed since the last call is not re-read (see __se_fp_perl).
_se_tree_fingerprint() (
  set -o pipefail
  top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) && [ -n "$top" ] && cd "$top" || exit 1
  head=$(git rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null) || head=unborn
  visible_index=$(_se_unmasked_index "$top" known-top) || exit 1
  if [ -n "$visible_index" ]; then
    export GIT_INDEX_FILE="$visible_index/index"
    trap 'rm -rf "${visible_index:?}"' EXIT
  fi
  paths=$( { _se_hook_state_git -c core.fileMode=true diff --ignore-submodules=none --no-ext-diff --name-only -z && _se_hook_state_git ls-files --others --exclude-standard -z; } \
    | _se_fp_classify) || exit 1
  sum=$(printf '%s\n' "$paths" | /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB perl -e "$__se_fp_perl" "${2:-}" "$head" \
    git -c core.fileMode=true --no-optional-locks status --ignore-submodules=none --porcelain=v2 -z --untracked-files=all -- "${__se_hook_state_pathspec[@]}") || exit 1
  [ "${#sum}" -eq 64 ] || exit 1
  printf '%s %s\n' "$head" "$sum"
)

# _se_ui_presentation_fingerprint <dir> — presentation-only fingerprint for
# ui-verify advisory/pass deduplication. Uses the verification pathspec intact
# and filters out ONLY untracked generated screenshots (.claude/screenshots/
# ui-verify-*.png) so screenshot captures do not churn presentation markers
# while tracked files under .claude/screenshots/ stay fully visible.
_se_ui_presentation_fingerprint() (
  set -o pipefail
  top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) && [ -n "$top" ] && cd "$top" || exit 1
  head=$(git rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null) || head=unborn
  visible_index=$(_se_unmasked_index "$top" known-top) || exit 1
  if [ -n "$visible_index" ]; then
    export GIT_INDEX_FILE="$visible_index/index"
    trap 'rm -rf "${visible_index:?}"' EXIT
  fi
  paths=$( { _se_hook_state_git -c core.fileMode=true diff --ignore-submodules=none --no-ext-diff --name-only -z && \
      _se_hook_state_git ls-files --others --exclude-standard -z | /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB perl -0ne 'print unless /\A\.claude\/screenshots\/ui-verify-[^\/]+\.png\0\z/'; } \
    | _se_fp_classify) || exit 1
  sum=$(printf '%s\n' "$paths" | /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB perl -e '
    use strict; use Digest::SHA;
    my ($head, @status) = @ARGV;
    binmode STDIN; binmode STDOUT;
    my $paths = do { local $/; <STDIN> } // "";
    open(my $g, "-|", @status) or exit 1;
    binmode $g;
    my $st = do { local $/; <$g> } // "";
    close($g) or exit 1;
    $st = join("", grep { $_ !~ /\A\? \.claude\/screenshots\/ui-verify-[^\/]+\.png\0\z/ } split(/(?<=\0)/, $st));
    my @f = map { /^F\t(.*)$/ ? $1 : () } split /\n/, $paths;
    my %id;
    my @miss = @f;
    while (my @chunk = splice @miss, 0, 256) {
      open(my $h, "-|", "git", "hash-object", "--no-filters", "--", @chunk) or exit 1;
      my @ids = <$h>;
      close($h) or exit 1;
      exit 1 unless @ids == @chunk;
      for my $n (0 .. $#chunk) {
        chomp(my $i = $ids[$n]);
        exit 1 unless $i =~ /^(?:[0-9a-f]{40}|[0-9a-f]{64})$/;
        $id{$chunk[$n]} = $i;
      }
    }
    my $d = Digest::SHA->new(256);
    $d->add("head\t$head\n", $st, "\n", $paths, map { "$id{$_}\n" } @f);
    print $d->hexdigest, "\n";
  ' "$head" git -c core.fileMode=true --no-optional-locks status --ignore-submodules=none --porcelain=v2 -z --untracked-files=all -- "${__se_hook_state_pathspec[@]}") || exit 1
  [ "${#sum}" -eq 64 ] || exit 1
  printf '%s %s\n' "$head" "$sum"
)

# _se_lv_range_files <dir> <current-head> <recorded-head>
#   - prints the paths changed by commits since the last recorded Stop
#     decision (its last-verified.json HEAD). Fails when that range cannot be
#     trusted: the recorded HEAD is not an ancestor of the current one (a reset,
#     rebase or another branch), or Git cannot read it.
_se_lv_range_files() {
  local dir="$1" now="$2" from="$3"
  [ "$from" != "$now" ] || return 0
  [ "$now" != unborn ] || return 1
  if [ "$from" = unborn ]; then
    from=$(git -C "$dir" hash-object -t tree /dev/null) || return 1
  else
    git -C "$dir" merge-base --is-ancestor "$from" "$now" 2>/dev/null || return 1
  fi
  ( set -o pipefail
    git -C "$dir" diff --no-ext-diff --no-renames --name-only -z "$from" "$now" | _se_nul_lines )
}

# _se_nul_lines — NUL-delimited Git paths on stdin, one raw path per line on
# stdout. Git's default output C-quotes unusual names, which no consumer can
# open; a name a line cannot hold is encoded so it reads as an unusable code
# path, never as a doc or as an empty set.
_se_nul_lines() {
  local path
  while IFS= read -r -d '' path; do
    case "$path" in
      *$'\n'*|*$'\r'*|*$'\t'*) printf '.trellis-encoded-path-%s\n' "$(printf '%s' "$path" | od -An -tx1 | tr -d ' \n')" ;;
      *) printf '%s\n' "$path" ;;
    esac
  done
}

# --- Stop check reuse (spec 072 U8) -------------------------------------------
# stop-verify skips its typecheck/lint/test run when a pass receipt's key
# matches: the tree fingerprint plus every planned command, the identity of
# each tool, install state, exported environment, project policy and the hook
# files. A receipt is written only after every check exits 0 on a tree that did
# not change while they ran, so a failure is never reused. Receipts live in
# <TRELLIS_HOME|~/.trellis>/state/stop-receipts/ (dir 0700, files 0600) and are
# honoured only from a regular single-link file this user owns with no group or
# other bits, in a directory with the same properties, on an exact key match.
# Anything else is a miss and the checks run. Same-user forgery is the accepted
# residual (hooks.md § stop-verify): that user can already edit the hook, and
# the merge gate never reads a receipt.

# _se_stat_lines <l:path|s:path>...
#   - prints "<arg>\t<path> <dev> <ino> <mode> <uid> <nlink> <size> <mtime>
#     <ctime>" per argument, or "<arg>\t-" when it cannot be stat'ed. "l:" uses
#     lstat; "s:" follows symlinks and prints the resolved path. Times keep
#     sub-second digits when Time::HiRes loads.
_se_stat_lines() {
  /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB perl -MCwd=abs_path -e '
    my $hr = eval { require Time::HiRes; 1 };
    for my $a (@ARGV) {
      my ($m, $p) = $a =~ /^([ls]):(.*)$/s;
      my @s = !defined $m ? () : $hr ? ($m eq "l" ? Time::HiRes::lstat($p) : Time::HiRes::stat($p))
                                     : ($m eq "l" ? lstat($p) : stat($p));
      if (!@s) { print "$a\t-\n"; next }
      my $r = $m eq "s" ? (abs_path($p) // "?") : $p;
      printf "%s\t%s %d %d %o %d %d %d %.9f %.9f\n", $a, $r, @s[0, 1, 2, 4, 3, 7, 9, 10];
    }' "$@"
}

# _se_find_eslint_config <file> — find the nearest applicable config between
# the touched file and its worktree root. Return its directory, an absolute
# target and the nearest hoisted eslint executable via SE_ESLINT_* globals.
# Never walk outside the worktree (or project directory outside Git).
# shellcheck disable=SC2034 # SE_ESLINT_* are outputs consumed by hook callers.
_se_find_eslint_config() {
  local file="$1" dir root bin_dir parent
  SE_ESLINT_DIR="" SE_ESLINT_BIN="" SE_ESLINT_FILE=""
  case "$file" in /*) ;; *) file="$PWD/$file" ;; esac
  dir=$(unset CDPATH; cd -P -- "$(dirname -- "$file")" 2>/dev/null && pwd -P) || return 1
  SE_ESLINT_FILE="$dir/$(basename -- "$file")"
  root=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || root=$(_se_project_dir)
  root=$(unset CDPATH; cd -P -- "$root" 2>/dev/null && pwd -P) || return 1
  if [ "$root" != / ]; then
    case "$dir" in "$root"|"$root/"*) ;; *) return 1 ;; esac
  fi
  while :; do
    if [ -f "$dir/.eslintrc" ] || [ -f "$dir/.eslintrc.js" ] || [ -f "$dir/.eslintrc.cjs" ] \
       || [ -f "$dir/.eslintrc.json" ] || [ -f "$dir/.eslintrc.yml" ] || [ -f "$dir/.eslintrc.yaml" ] \
       || [ -f "$dir/eslint.config.js" ] || [ -f "$dir/eslint.config.mjs" ] || [ -f "$dir/eslint.config.cjs" ] \
       || [ -f "$dir/eslint.config.ts" ] || [ -f "$dir/eslint.config.mts" ] || [ -f "$dir/eslint.config.cts" ]; then
      SE_ESLINT_DIR="$dir"
      break
    fi
    [ "$dir" != "$root" ] && [ "$dir" != / ] || return 1
    parent=${dir%/*}; dir=${parent:-/}
  done
  bin_dir="$SE_ESLINT_DIR"
  while :; do
    if [ -f "$bin_dir/node_modules/.bin/eslint" ] && [ -x "$bin_dir/node_modules/.bin/eslint" ]; then
      SE_ESLINT_BIN="$bin_dir/node_modules/.bin/eslint"
      break
    fi
    [ "$bin_dir" != "$root" ] && [ "$bin_dir" != / ] || break
    parent=${bin_dir%/*}; bin_dir=${parent:-/}
  done
  return 0
}

# _se_node_bin <tool> <dir>
#   - prints <ancestor>/node_modules/.bin/<tool> for the nearest ancestor of
#     <dir>, up to its worktree root, holding an executable one: the copy
#     `npx --no-install <tool>` would run. Fails when there is none inside the
#     worktree, or when its path holds whitespace (argv-form checks split on
#     it); the caller then keeps the npx form.
_se_node_bin() {
  local top dir
  top=$(git -C "$2" rev-parse --show-toplevel 2>/dev/null) && [ -n "$top" ] \
    && top=$(CDPATH='' cd -P "$top" 2>/dev/null && pwd -P) \
    && dir=$(CDPATH='' cd -P "$2" 2>/dev/null && pwd -P) || return 1
  while :; do
    if [ -x "$dir/node_modules/.bin/$1" ] && [ ! -d "$dir/node_modules/.bin/$1" ]; then
      case "$dir" in *[[:space:]]*) return 1 ;; esac
      printf '%s' "$dir/node_modules/.bin/$1"
      return 0
    fi
    [ "$dir" != "$top" ] && [ "${dir#"$top"/}" != "$dir" ] || return 1
    dir=${dir%/*}
  done
}

# _se_stop_receipt_file <dir> <harness>
#   - prints <home>/state/stop-receipts/<worktree key>.<harness>, beside the
#     Stop state directory. Fails as _se_stop_state_dir does.
_se_stop_receipt_file() {
  local sdir
  sdir=$(_se_stop_state_dir "$1") || return 1
  printf '%s/stop-receipts/%s.%s' "${sdir%/stop-verify/*}" "${sdir##*/}" "$2"
}

# _se_stop_receipt_match <file> <key>
#   - succeeds only when <file> passes the checks above and its first line is
#     the pass line for <key>.
_se_stop_receipt_match() {
  /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB perl -MFcntl -e '
    my ($f, $k) = @ARGV;
    (my $d = $f) =~ s{/[^/]*$}{};
    my @d = lstat $d;
    exit 1 unless @d && ($d[2] & 0170000) == 0040000 && $d[4] == $< && ($d[2] & 077) == 0;
    sysopen(my $h, $f, O_RDONLY | O_NOFOLLOW) or exit 1;
    my @s = stat $h;
    exit 1 unless @s && ($s[2] & 0170000) == 0100000 && $s[4] == $< && ($s[2] & 077) == 0 && $s[3] == 1;
    my $l = <$h>;
    exit(defined $l && $l eq "trellis-stop-pass v1 $k\n" ? 0 : 1);' "$1" "$2"
}

# _se_stop_receipt_write <file> <key> <body>
#   - publishes the pass receipt atomically. Creates its directory 0700 but
#     never repairs an existing one; a receipt in a directory that fails the
#     read checks is simply never honoured. Best effort: a failed write only
#     costs the next Stop a full run.
_se_stop_receipt_write() {
  local dir="${1%/*}" tmp
  ( umask 077 && mkdir -p "$dir" ) 2>/dev/null || return 0
  tmp=$(mktemp "$dir/.tmp.XXXXXX" 2>/dev/null) || return 0
  if printf 'trellis-stop-pass v1 %s\n%s\n' "$2" "$3" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$1"; then
    return 0
  fi
  rm -f "$tmp"
  return 0
}

# _se_kill_tree <pid>...
#   - sends TERM to each pid and all its descendants. Each layer is stopped
#     before the table is read again, so a check that forks between the read
#     and the signal is still found; the whole tree is then sent TERM and
#     CONT. Records the signalled pids and their start times for
#     _se_kill_wait. Fails, signalling nothing, when the table is unreadable.
__SE_KILL_VICTIMS=""; __SE_KILL_STARTS=""
_se_kill_tree() {
  local table new victims="" round=0
  __SE_KILL_VICTIMS=""; __SE_KILL_STARTS=""
  while [ "$round" -lt 16 ]; do
    round=$((round + 1))
    table=$(ps -A -o pid= -o ppid= 2>/dev/null) || {
      [ -n "$victims" ] && break
      return 1
    }
    new=$(printf '%s\n' "$table" | awk -v roots="$* $victims" -v known=" $victims " '
      { kids[$2] = kids[$2] " " $1 }
      END {
        n = split(roots, q, " ")
        for (i = 1; i <= n; i++) {
          if (q[i] in seen) continue
          seen[q[i]] = 1
          if (index(known, " " q[i] " ") == 0) print q[i]
          m = split(kids[q[i]], c, " ")
          for (j = 1; j <= m; j++) q[++n] = c[j]
        }
      }')
    [ -n "$new" ] || break
    # shellcheck disable=SC2086  # one pid per word
    kill -STOP $new 2>/dev/null
    victims="$victims $(printf '%s ' $new)"
  done
  __SE_KILL_STARTS=$(_se_kill_identities "$victims")
  # shellcheck disable=SC2086  # one pid per word
  kill -TERM $victims 2>/dev/null
  # shellcheck disable=SC2086
  kill -CONT $victims 2>/dev/null
  __SE_KILL_VICTIMS=$victims
  return 0
}

# _se_kill_identities <pid>... : "pid start-time" per live pid, whitespace
# normalized (ps pads pids to the widest in each call).
_se_kill_identities() {
  local list
  # shellcheck disable=SC2048,SC2086  # pids split on whitespace by design
  list=$(printf '%s\n' $* | awk 'NF { printf "%s%s", sep, $1; sep = "," }')
  [ -n "$list" ] || return 0
  ps -o pid= -o lstart= -p "$list" 2>/dev/null | awk 'NF { $1 = $1; print }'
  return 0
}

# _se_kill_wait [grace-seconds]
#   - after _se_kill_tree, waits until none of the processes it signalled is
#     still alive (same pid and start time), at most <grace> seconds (default
#     5), then sends KILL to any survivor and waits up to one more second.
#     Returns 1 when a signalled process still survives.
_se_kill_survivors() {
  local now
  now=$(_se_kill_identities "$(printf '%s\n' "$__SE_KILL_STARTS" | awk '{ print $1 }')")
  { printf '%s\n' "$now" | sed 's/^/N /'; printf '%s\n' "$__SE_KILL_STARTS" | sed 's/^/S /'; } | awk '
    { tag = $1; sub(/^[NS] /, "") }
    tag == "N" && NF { live[$0] = 1; next }
    tag == "S" && NF && ($0 in live) { printf "%s ", $1 }'
}
_se_kill_wait() {
  local grace="${1:-5}" deadline alive
  [ -n "$__SE_KILL_STARTS" ] || return 0
  deadline=$((SECONDS + grace))
  while :; do
    alive=$(_se_kill_survivors)
    [ -n "$alive" ] || return 0
    [ "$SECONDS" -lt "$deadline" ] || break
    sleep 0.05
  done
  # shellcheck disable=SC2086  # one pid per word
  kill -KILL $alive 2>/dev/null
  deadline=$((SECONDS + 1))
  while :; do
    alive=$(_se_kill_survivors)
    [ -n "$alive" ] || return 0
    [ "$SECONDS" -lt "$deadline" ] || return 1
    sleep 0.05
  done
}

# _se_stop_fast_config <dir> [uid]
#   - prints projects.<canonical root>.stop_checks.fast from the machine config
#     <TRELLIS_HOME|~/.trellis>/config.json: a one-line string of 1–1024
#     printable characters naming a faster suite. Stop never runs it: it is
#     named among the suites deferred to the push gate. The key is the physical path of <dir>'s main checkout, so every
#     linked worktree of a project shares one entry. Nothing in the checkout
#     can set it: a repo-side value is writable by any same-user agent.
#   - honoured only when config.json is a regular file owned by the effective
#     uid (perl $>, not the inheritable $EUID) with mode 0600 or stricter, in
#     a directory with no group or other write bit. [uid] replaces $> for
#     tests only; production passes one argument, so perl supplies $>.
#   - prints nothing (status 0) when there is no config or no value for this
#     project; status 1 when the config cannot be read or the value is
#     malformed; status 2 when a value is set but the file fails the checks
#     above. Callers report a non-zero status.
_se_stop_fast_config() {
  local cfg out root want
  if [ -n "${TRELLIS_HOME:-}" ]; then
    cfg="$TRELLIS_HOME/config.json"
  elif [ -n "${HOME:-}" ]; then
    cfg="$HOME/.trellis/config.json"
  else
    return 0
  fi
  [ -e "$cfg" ] || [ -L "$cfg" ] || return 0
  # One open: the trust verdict and the bytes parsed come from the same file.
  # Prints "trusted" or "refused", then the content; nothing when the content
  # never mentions stop_checks, so most Stops skip jq and git entirely.
  out=$(perl -MFcntl -e '
    my ($f, $uid) = (@ARGV, $>);
    my @l = lstat $f or exit 1;
    sysopen(my $h, $f, O_RDONLY | O_NONBLOCK) or exit 1;
    my @s = stat $h;
    exit 1 unless @s && ($s[2] & 0170000) == 0100000;
    local $/;
    my $c = <$h> // "";
    exit 0 if index($c, "stop_checks") < 0;
    (my $d = $f) =~ s{/[^/]*$}{};
    my @d = stat $d;
    my $ok = ($l[2] & 0170000) == 0100000 && $l[0] == $s[0] && $l[1] == $s[1]
      && $s[4] == $uid && ($s[2] & 07177) == 0
      && @d && ($d[2] & 022) == 0;
    print $ok ? "trusted\n" : "refused\n", $c;' "$cfg" ${2:+"$2"} 2>/dev/null) || return 1
  [ -n "$out" ] || return 0
  root=$(_se_repo_root "$1")
  root=$(CDPATH='' cd -P "$root" 2>/dev/null && pwd -P) || return 1
  want=$(printf '%s' "${out#*$'\n'}" | jq -er --arg r "$root" '
    def safe: type == "string" and length >= 1 and length <= 1024
      and all(explode[]; . >= 32 and (. < 127 or . > 159));
    def obj_or_null: type == "object" or type == "null";
    if (.projects | obj_or_null) and (.projects[$r] | obj_or_null)
       and (.projects[$r].stop_checks | obj_or_null)
       and ((.projects[$r].stop_checks.fast == null) or (.projects[$r].stop_checks.fast | safe))
    then .projects[$r].stop_checks.fast // ""
    else error("malformed stop_checks") end' 2>/dev/null) || return 1
  [ -n "$want" ] || return 0
  [ "${out%%$'\n'*}" = trusted ] || return 2
  printf '%s' "$want"
}

# _se_ignored_digest <dir>
#   - prints a sha256 over every git-ignored and untracked input of <dir>'s
#     worktree and every tracked symlink, so a link that leaves the worktree
#     is caught wherever it sits.
#     `git status --ignored=matching` lists ignored files and the top of each
#     ignored directory (not descended, so it stays cheap); each is then walked
#     here, symlinks not followed, and every entry's lstat identity (device,
#     inode, mode, size, mtime, ctime) is hashed, so an in-place edit at any
#     depth of node_modules, .venv or build output changes the digest.
#   - Nothing is skipped by name: caches (__pycache__, .mypy_cache,
#     .ruff_cache) are inputs like any other entry, so a run that rewrites
#     them earns no receipt until they settle. .pytest_cache, which pytest
#     rewrites with the same bytes on every run, is bound by content.
#     vitest's results cache (.vite/vitest/<hash>/results.json), rewritten
#     with new durations on every run, is bound by its version, sorted file
#     list and each file's failed flag, written as canonical JSON so no file
#     name can pass for a record separator: durations only order files. A
#     file that does not parse to exactly that shape (a string version, each
#     name a string holding : or /, as vitest writes them) refuses reuse.
#   - A symlink is bound by its target text and the physical path its whole
#     chain resolves to (realpath, never a lexical reading of the text). That
#     path must be inside the worktree (outside .git/, so the fingerprint or
#     this walk covers it), inside one Trellis release payload
#     (<TRELLIS_HOME|~/.trellis>/releases/<version>/payload, where
#     .trellis/runtime points; the hooks themselves run from there), which
#     also binds that release's version and the sha256 of its release.json,
#     or a native Mach-O/ELF executable such as a .venv's python, whose
#     identity is then bound too. Anything else under TRELLIS_HOME, another
#     part of a release, a release without a release.json, or hook state the
#     fingerprint leaves out (__se_hook_state_pathspec) is refused.
#   - fails, so the caller refuses reuse, when git fails, an entry cannot be
#     read, a path or link holds a tab or newline, a symlink dangles or
#     resolves anywhere else, or the walk passes 300000 entries: an
#     incomplete walk never stands in for a complete one.
_se_ignored_digest() (
  set -o pipefail
  top=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null) && [ -n "$top" ] \
    && top=$(CDPATH='' cd -P "$top" 2>/dev/null && pwd -P) && cd "$top" || exit 1
  releases="${TRELLIS_HOME:-${HOME:-/nonexistent}/.trellis}/releases"
  releases=$(CDPATH='' cd -P "$releases" 2>/dev/null && pwd -P) || releases=/nonexistent
  { git --no-optional-locks status --ignore-submodules=none --porcelain=v2 -z --ignored=matching --untracked-files=normal \
      && printf 'LS\0' && git --no-optional-locks ls-files -s -z; } 2>/dev/null \
    | /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB perl -MDigest::SHA -MFcntl=:mode -MCwd=abs_path -MJSON::PP -MB -e '
        my ($top, $rel, @state) = @ARGV;
        my ($max, $n) = (300000, 0);
        sub tree { my $a = "$_[0]/"; index($a, "$top/") == 0 && index($a, "$top/.git/") != 0 }
        # The hook state the fingerprint leaves out (:(exclude,top[,glob])x).
        # A literal path covers what lies beneath it, as in git; a glob
        # matches one whole path, and a directory it matches refuses reuse
        # (what git would leave out beneath it is not modelled). A symlink
        # among hook state refuses too: hooks write plain files there.
        my (@skip, @glob);
        for (@state) {
          next unless m{^:\(exclude,top(,glob)?\)(.+)$};
          my ($g, $x) = ($1, $2);
          if ($g) { push @glob, "^" . join("", map { $_ eq "*" ? "[^/]*" : quotemeta } split /(\*)/, $x) . "\$" }
          else { push @skip, "^" . quotemeta($x) . "(?:/|\$)" }
        }
        sub hookstate {
          my $r = length($_[0]) > length($top) ? substr($_[0], length($top) + 1) : "";
          for (@glob) { next unless $r =~ $_; exit 3 if -d $_[0] || -l $_[0]; return 1 }
          return 0 unless grep { $r =~ $_ } @skip;
          exit 3 if -l $_[0];
          return 1;
        }
        my %relid;
        sub release {
          my ($v) = "$_[0]/" =~ m{^\Q$rel\E/([^/]+)/payload/} or return undef;
          return $relid{$v} //= do {
            my $j = "$rel/$v/release.json";
            my @j = lstat $j;
            my $fh;
            (@j && S_ISREG($j[2]) && open($fh, "<", $j))
              ? do { binmode $fh; "$v " . Digest::SHA->new(256)->addfile($fh)->hexdigest } : "";
          };
        }
        sub native {
          open(my $fh, "<", $_[0]) or return 0;
          binmode $fh;
          my $m = "";
          read($fh, $m, 4);
          return $m =~ /^(\x7fELF|\xfe\xed\xfa[\xce\xcf]|[\xce\xcf]\xfa\xed\xfe|\xca\xfe\xba[\xbe\xbf])$/;
        }
        # A JSON string, never a number that reads the same.
        sub str { defined $_[0] && !ref $_[0]
          && (B::svref_2object(\$_[0])->FLAGS & (B::SVp_POK | B::SVp_IOK | B::SVp_NOK)) == B::SVp_POK }
        my $hr = eval { require Time::HiRes; 1 };
        my $d = Digest::SHA->new(256);
        sub walk {
          # $nodir: an untracked walk, where a directory comes and goes with
          # the hook state inside it; only its entries are bound.
          my ($p, $content, $nodir) = @_;
          my ($base) = $p =~ m{([^/]+)$};
          $content ||= $base eq ".pytest_cache";
          exit 3 if ++$n > $max || $p =~ /[\t\n]/;
          # Hook state is written by the hooks themselves, never an input.
          return if hookstate("$top/$p");
          my @s = $hr ? Time::HiRes::lstat($p) : lstat($p);
          exit 3 unless @s;
          if (S_ISLNK($s[2])) {
            my $t = readlink $p;
            my $real = abs_path("$top/$p");
            exit 3 unless defined $t && defined $real && -e $real && "$t$real" !~ /[\t\n]/;
            $d->add("L\t$p\t$t\t$real\n");
            if (tree($real)) { exit 3 if hookstate($real); return }
            my $r = release($real);
            if (defined $r) {
              exit 3 unless length $r;
              $d->add("R\t$r\n");
              return;
            }
            my @r = $hr ? Time::HiRes::stat($real) : stat($real);
            exit 3 unless @r && S_ISREG($r[2]) && native($real);
            $d->add(sprintf "T\t%s\t%d %d %o %d %.9f %.9f\n", $real, @r[0, 1, 2, 7, 9, 10]);
            return;
          }
          if (S_ISDIR($s[2])) {
            $d->add(sprintf "D\t%s\t%o\n", $p, $s[2]) unless $nodir;
            opendir(my $dh, $p) or exit 3;
            my @c = sort grep { $_ ne "." && $_ ne ".." } readdir $dh;
            closedir $dh;
            walk("$p/$_", $content, $nodir) for @c;
            return;
          }
          if (S_ISREG($s[2]) && $p =~ m{(?:^|/)\.vite/vitest/[^/]+/results\.json$}) {
            open(my $fh, "<", $p) or exit 3;
            my $j = eval { local $/; JSON::PP->new->decode(<$fh> // "") };
            close $fh;
            exit 3 unless ref $j eq "HASH" && str($j->{version}) && ref $j->{results} eq "ARRAY";
            my @r;
            for my $e (@{$j->{results}}) {
              exit 3 unless ref $e eq "ARRAY" && @$e == 2 && str($e->[0]) && $e->[0] =~ m{[:/]}
                && ref $e->[1] eq "HASH" && JSON::PP::is_bool($e->[1]{failed})
                && !grep { $_ ne "duration" && $_ ne "failed" } keys %{$e->[1]};
              push @r, [$e->[0], $e->[1]{failed} ? 1 : 0];
            }
            @r = sort { $a->[0] cmp $b->[0] || $a->[1] <=> $b->[1] } @r;
            $d->add("V\t$p\t", JSON::PP->new->canonical->encode([$j->{version}, \@r]), "\n");
            return;
          }
          if ($content && S_ISREG($s[2])) {
            open(my $fh, "<", $p) or exit 3;
            binmode $fh;
            my $h = Digest::SHA->new(256)->addfile($fh)->hexdigest;
            close $fh;
            $d->add(sprintf "C\t%s\t%o %d %s\n", $p, $s[2], $s[7], $h);
            return;
          }
          $d->add(sprintf "F\t%s\t%d %d %o %d %.9f %.9f\n", $p, @s[0, 1, 2, 7, 9, 10]);
        }
        local $/ = "\0";
        my ($ls, $orig) = (0, 0);
        while (my $r = <STDIN>) {
          chomp $r;
          if ($orig) { $orig = 0; next }
          if ($r eq "LS") { $ls = 1; next }
          # A merge conflict or changed gitlink is never a verified state.
          # The walk cannot bind the submodule worktree or ignored inputs.
          exit 3 if !$ls && ($r =~ /^u / || $r =~ /^[12] \S+ S\S{3} /);
          # Every tracked symlink, so one that leaves the worktree is seen.
          if ($ls) { walk($1, 0) if $r =~ /^120000 [0-9a-f]+ [0-3]\t(.+)$/s; next }
          # A tracked file replaced by a symlink and not staged: the index
          # still calls it a file. Refused rather than modelled.
          exit 3 if $r =~ /^[12] \S+ \S+ \d+ (\d+) (\d+) / && $2 eq "120000" && $1 ne "120000";
          if ($r =~ /^2 /) { $orig = 1; next }
          next unless $r =~ s/^([!?]) //;
          my $untracked = $1 eq "?";
          $r =~ s{/$}{};
          walk($r, 0, $untracked);
        }
        print $d->hexdigest, "\n";' "$top" "$releases" "${__se_hook_state_pathspec[@]}"
)

# _se_tool_closure <top> <path>...
#   - prints "<kind>\t<path>\t<real path>\t<identity>\t<interpreter>" per
#     planned program. Reuse needs every program's code to be bound, so kind
#     is "tree" when its physical path is inside the worktree <top> (the
#     fingerprint and ignored digest cover it) and "native" for a Mach-O or
#     ELF binary elsewhere, recognised by its magic number. A native binary,
#     in the tree or not, is admitted only as a listed interpreter (its
#     physical name node, nodejs, python* or perl*), whose scripts are bound
#     in the tree; any other (cargo, go, ruff, a compiled tool) reads code
#     or configuration the key cannot see and is kind "unlisted".
#     A tree script is bound only as a pnpm node_modules/.bin shim matching
#     the templates pnpm 8 to 11 write byte for byte (shim, below), or by a
#     #! line naming node, nodejs, python* or perl*, directly or through
#     env with no other word, that is native (a script by that name is not). No shell script is
#     parsed: any other #! (a shell included) or text with no #! is kind
#     "interpreter". Anything else outside the
#     tree is "foreign": a script, text without a #! (bash runs it anyway),
#     or a file that cannot be read. "missing" when it does not resolve. Fails only when perl
#     cannot run.
_se_tool_closure() {
  /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB perl -MCwd=abs_path -MJSON::PP -e '
    my ($top, @p) = @ARGV;
    my $hr = eval { require Time::HiRes; 1 };
    sub id { my @s = $hr ? Time::HiRes::stat($_[0]) : stat($_[0]); return "-" unless @s;
             sprintf "%d %d %o %d %.9f %.9f", @s[0, 1, 2, 7, 9, 10] }
    sub which { for my $d (split /:/, $ENV{PATH} // "") { return "$d/$_[0]" if length $d && -x "$d/$_[0]" && !-d _ } return undef }
    sub head { open(my $fh, "<", $_[0]) or return undef; binmode $fh; my $m = ""; read($fh, $m, 256); return $m }
    sub native { my $m = head($_[0]); defined $m && $m =~ /^(\x7fELF|\xfe\xed\xfa[\xce\xcf]|[\xce\xcf]\xfa\xed\xfe|\xca\xfe\xba[\xbe\xbf])/ }
    sub tree { index("$_[0]/", "$top/") == 0 && index("$_[0]/", "$top/.git/") != 0 }
    # The first line of a file, read whole within 4096 bytes, else undef.
    sub line1 { open(my $fh, "<", $_[0]) or return undef; binmode $fh; my $b = ""; read($fh, $b, 4096); $b =~ /\A([^\n]*)\n/ ? $1 : undef }
    # bound <path>: its identity when it is a native binary, "absent" when
    # nothing is there, else undef (a script here would run unseen code).
    sub bound {
      return "absent" unless -e $_[0] || -l $_[0];
      my $r = abs_path($_[0]);
      return defined $r && -f $r && native($r) ? "$r " . id($r) : undef;
    }
    # The physical path a not-yet-existing absolute path would land on.
    sub land {
      my ($x, $rest) = ($_[0], "");
      return undef if $x !~ m{^/} || grep { $_ eq ".." } split m{/}, $x;
      until (!length $x || -e $x || -l $x) {
        $x =~ s{/([^/]*)$}{} or return undef;
        $rest = "/$1$rest";
      }
      my $r = abs_path(length $x ? $x : "/");
      return defined $r ? "$r$rest" : undef;
    }
    # shim <path> <real path>: the bound closure of a pnpm node_modules/.bin
    # shim, matched byte for byte against the templates pnpm 8 to 11 write
    # (only its NODE_PATH and target vary), else undef. Its $basedir is the
    # directory of <path>, which must be absolute and physically the
    # directory of <real path>, each path in plain bytes
    # ([A-Za-z0-9_@%+=:,./-]). The target must be a file in the tree, each
    # NODE_PATH entry must land in the tree, and every program it can start
    # (/bin/sh, $basedir/node, then node, dirname, sed and uname on PATH)
    # must be native or absent.
    sub shim {
      my ($p, $a) = @_;
      open(my $fh, "<", $a) or return undef;
      binmode $fh;
      my $body = "";
      my $got = read($fh, $body, 65537);
      close $fh;
      return undef unless defined $got && $got <= 65536;
      my $head = "#!/bin/sh\nbasedir=\$(dirname \"\$(echo \"\$0\" | sed -e \x27s,\\\\,/,g\x27)\")\n\n";
      my @cyg = ("case `uname` in\n    *CYGWIN*) basedir=`cygpath -w \"\$basedir\"`;;\nesac\n\n",
        "case `uname` in\n    *CYGWIN*|*MINGW*|*MSYS*)\n        if command -v cygpath > /dev/null 2>&1; then\n"
        . "            basedir=`cygpath -w \"\$basedir\"`\n        fi\n    ;;\nesac\n\n");
      return undef unless substr($body, 0, length $head, "") eq $head;
      return undef unless grep { substr($body, 0, length $_) eq $_ && substr($body, 0, length $_, "") } @cyg;
      $body =~ m{\A(?:if \[ -z "\$NODE_PATH" \]; then\n  export NODE_PATH="([^"\$`\\\n]*)"\nelse\n  export NODE_PATH="\1:\$NODE_PATH"\nfi\n)?if \[ -x "\$basedir/node" \]; then\n  exec "\$basedir/node"  "\$basedir/([^"\$`\\\n]+)" "\$\@"\nelse\n  exec node  "\$basedir/\2" "\$\@"\nfi\n(?:\# cmd-shim-target=[^\n]*\n)?\z}
        or return undef;
      my ($np, $t) = ($1 // "", $2);
      (my $dir = $a) =~ s{/[^/]*$}{};
      (my $pd = $p) =~ s{/[^/]*$}{};
      # The shell and this code must read every path alike: plain bytes only.
      return undef if grep { !m{^[A-Za-z0-9_\@%+=:,./-]+$} } $p, $a, $t, split /:/, $np;
      return undef unless $p =~ m{^/[^/]} && length $pd;
      my $pr = abs_path($pd);
      return undef unless defined $pr && $pr eq $dir;
      my $ta = abs_path("$dir/$t");
      return undef unless defined $ta && -f $ta && tree($ta);
      my @out = ("shim $ta");
      for my $e (grep { length } split /:/, $np) {
        my $l = land($e);
        return undef unless defined $l && tree($l);
        push @out, "path $l";
      }
      for my $x (["sh", "/bin/sh"], ["basedir/node", "$dir/node"], map { [$_, which($_)] } qw(node dirname sed uname)) {
        my $b = defined $x->[1] ? bound($x->[1]) : "absent";
        return undef unless defined $b;
        push @out, "$x->[0] $b";
      }
      return join " | ", @out;
    }
    for my $p (@p) {
      my $a = abs_path($p);
      if (!defined $a || !-f $a) { print "missing\t$p\t-\t-\t-\n"; next }
      my $kind = tree($a) ? "tree" : native($a) ? "native" : "foreign";
      my $interp = "-";
      # A native program reads code and configuration only its maker knows:
      # only the listed interpreters, whose scripts the tree holds, pass.
      $kind = "unlisted" if native($a) && $a !~ m{/(?:node|nodejs|python[0-9.]*|perl[0-9.]*)$};
      my $m = head($a) // "";
      # A script runs code its interpreter reads: only a pnpm shim (bound
      # whole, above), or a first line (whole within 4096 bytes) that is
      # #!<interpreter> or #!<path>/env <name> and nothing more, naming
      # node, nodejs, python* or perl* that is itself native.
      # Any other #! (a shell included, whatever it runs), or text with no
      # #! (sh runs it), is unbound.
      if ($kind ne "foreign" && !native($a)) {
        my $s = $kind eq "tree" ? shim($p, $a) : undef;
        if (defined $s) { $interp = $s }
        else {
          my $l = line1($a);
          my ($i, $w) = defined $l && $l =~ /\A#![ \t]*(\S+)(?:[ \t]+(\S+))?[ \t]*\z/ ? ($1, $2) : ();
          my $env = "";
          if (defined $i && defined $w) {
            if ($i =~ m{(^|/)env$} && $w =~ /^[A-Za-z][A-Za-z0-9._+-]*$/) {
              my $eb = bound($i);
              $env = defined $eb && $eb ne "absent" ? "env $eb | " : undef;
              $i = which($w);
            }
            else { $i = undef }
          }
          my $ia = defined $i && defined $env ? abs_path($i) : undef;
          if (defined $ia && -f $ia && native($ia) && $ia =~ m{/(?:node|nodejs|python[0-9.]*|perl[0-9.]*)$}) {
            $interp = "$env$ia " . id($ia);
          }
          else { $kind = "interpreter"; $interp = "unbound " . ($i // "-") }
        }
      }
      print join("\t", $kind, $p, $a, id($a), $interp), "\n";
    }' "$@"
}

# _se_env_moves_code <top>
#   - succeeds (so the caller refuses reuse) when the environment selects
#     code or configuration the key cannot bind: the key hashes each
#     variable's text, never the files a path or option in it names. Within
#     each tool family every variable refuses unless it is on a short list
#     that selects nothing:
#       set at all, even empty: XDG_CONFIG_HOME, XDG_CACHE_HOME (tools fall
#         back differently on ""), LOCALAPPDATA, APPDATA; COREPACK_HOME
#         unless an absolute path
#       NODE_*: but NODE_ENV, NODE_NO_WARNINGS, and NODE_OPTIONS made only
#         of memory and warning flags (--max-old-space-size=N,
#         --max-semi-space-size=N, --stack-trace-limit=N, --no-warnings,
#         --no-deprecation, --enable-source-maps, --trace-warnings,
#         --trace-uncaught, --trace-deprecation, --throw-deprecation)
#       PYTHON*: but PYTHONUNBUFFERED, PYTHONDONTWRITEBYTECODE,
#         PYTHONIOENCODING, PYTHONHASHSEED, PYTHONUTF8, PYTHONNOUSERSITE,
#         PYTHONFAULTHANDLER; VIRTUAL_ENV only inside the worktree <top>
#       PYTEST_*, MYPY*, PERL*, RUBY*, GEM_*, TS_NODE_*, JAVA_*, _JAVA_*,
#         JDK_*, LD_*, DYLD_*: every one
#       COREPACK_*: but COREPACK_ENABLE_AUTO_PIN,
#         COREPACK_ENABLE_DOWNLOAD_PROMPT and an absolute COREPACK_HOME
#       CARGO_*, *RUSTFLAGS, RUSTDOCFLAGS, RUSTC*, GO*, GIT_*: but
#         CARGO_TERM_*, CARGO_INCREMENTAL, GOOS, GOARCH, GOAMD64, GOARM,
#         GOARM64, GO111MODULE, GOPROXY, GOOGLE_* (not Go settings) and
#         GIT_EDITOR set to true or :, and GIT_OPTIONAL_LOCKS=0 (every hook
#         entry exports it; it disables optional index writes, selects no code)
#       CLASSPATH, BASH_ENV, ENV, ZDOTDIR: every one
#     npm and pnpm settings select nothing a planned check runs (Stop plans no
#     npm or pnpm check). Read raw (%ENV), so a name
#     bash would not list counts too; LD_* and DYLD_* are also read from
#     bash, which sees what a protected perl is not given.
#   - a false alarm costs a full run, never a wrong reuse; so does a perl
#     that does not run.
_se_env_moves_code() {
  local n
  for n in $(compgen -e); do
    case "$n" in (LD_*|DYLD_*) [ -z "${!n}" ] || return 0 ;; esac
  done
  /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB perl -MCwd=abs_path -e '
    my $top = shift;
    my %safe = map { $_ => 1 } qw(NODE_ENV NODE_NO_WARNINGS PYTHONUNBUFFERED PYTHONDONTWRITEBYTECODE
      PYTHONIOENCODING PYTHONHASHSEED PYTHONUTF8 PYTHONNOUSERSITE PYTHONFAULTHANDLER
      COREPACK_ENABLE_AUTO_PIN COREPACK_ENABLE_DOWNLOAD_PROMPT CARGO_INCREMENTAL
      GOOS GOARCH GOAMD64 GOARM GOARM64 GO111MODULE GOPROXY);
    for my $n (keys %ENV) {
      my $v = $ENV{$n};
      exit 0 if $n =~ /^(?:XDG_CONFIG_HOME|XDG_CACHE_HOME|LOCALAPPDATA|APPDATA)$/;
      exit 0 if $n eq "COREPACK_HOME" && $v !~ m{^/};
      next unless length $v;
      next if $safe{$n} || $n =~ /^(?:CARGO_TERM_|GOOGLE_)/ || $n eq "COREPACK_HOME";
      if ($n eq "GIT_EDITOR") { exit 0 unless $v eq "true" || $v eq ":"; next }
      if ($n eq "GIT_OPTIONAL_LOCKS") { exit 0 unless $v eq "0"; next }
      if ($n eq "VIRTUAL_ENV") {
        my $r = abs_path($v);
        exit 0 unless defined $r && index("$r/", "$top/") == 0;
        next;
      }
      if ($n eq "NODE_OPTIONS") {
        for (split " ", $v) {
          exit 0 unless /^--(?:max[-_]old[-_]space[-_]size|max[-_]semi[-_]space[-_]size|stack-trace-limit)=[0-9]+$/
            || /^--(?:no-warnings|no-deprecation|enable-source-maps|trace-warnings|trace-uncaught|trace-deprecation|throw-deprecation)$/;
        }
        next;
      }
      exit 0 if $n =~ /^(?:NODE_|PYTHON|PYTEST_|MYPY|PERL|RUBY|GEM_|TS_NODE_|JAVA_|_JAVA_|JDK_|LD_|DYLD_|COREPACK_|CARGO_|RUSTC|GO|GIT_)/
        || $n =~ /RUSTFLAGS$/ || $n =~ /^(?:RUSTDOCFLAGS|CLASSPATH|BASH_ENV|ENV|ZDOTDIR)$/;
    }
    exit 1;' "$1"
  [ "$?" -ne 1 ]
}

# _se_find_js_linter <file> — find the nearest oxlint, biome, or eslint config
# between <file> and its worktree root (P45: oxlint -> biome -> eslint).
# Populates SE_LINTER_KIND, SE_LINTER_DIR, SE_LINTER_BIN, SE_LINTER_FILE (and
# SE_ESLINT_* when eslint wins).
# shellcheck disable=SC2034 # SE_LINTER_* are outputs consumed by hook callers.
_se_find_js_linter() {
  local file="$1" dir root bin_dir parent kind=""
  SE_LINTER_KIND="" SE_LINTER_DIR="" SE_LINTER_BIN="" SE_LINTER_FILE=""
  case "$file" in /*) ;; *) file="$PWD/$file" ;; esac
  dir=$(CDPATH='' cd -P -- "$(dirname -- "$file")" 2>/dev/null && pwd -P) || return 1
  SE_LINTER_FILE="$dir/$(basename -- "$file")"
  root=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || root=$(_se_project_dir)
  root=$(CDPATH='' cd -P -- "$root" 2>/dev/null && pwd -P) || return 1
  if [ "$root" != / ]; then
    case "$dir" in "$root"|"$root/"*) ;; *) return 1 ;; esac
  fi
  while :; do
    if [ -f "$dir/oxlint.config.ts" ] || [ -f "$dir/oxlint.config.mts" ] || [ -f "$dir/oxlint.config.cts" ] \
       || [ -f "$dir/oxlint.config.js" ] || [ -f "$dir/oxlint.config.mjs" ] || [ -f "$dir/oxlint.config.cjs" ] \
       || [ -f "$dir/oxlint.config.json" ] || [ -f "$dir/.oxlintrc.json" ]; then
      kind="oxlint"; SE_LINTER_DIR="$dir"; break
    fi
    if [ -f "$dir/biome.json" ] || [ -f "$dir/biome.jsonc" ]; then
      kind="biome"; SE_LINTER_DIR="$dir"; break
    fi
    if [ -f "$dir/.eslintrc" ] || [ -f "$dir/.eslintrc.js" ] || [ -f "$dir/.eslintrc.cjs" ] \
       || [ -f "$dir/.eslintrc.json" ] || [ -f "$dir/.eslintrc.yml" ] || [ -f "$dir/.eslintrc.yaml" ] \
       || [ -f "$dir/eslint.config.js" ] || [ -f "$dir/eslint.config.mjs" ] || [ -f "$dir/eslint.config.cjs" ] \
       || [ -f "$dir/eslint.config.ts" ] || [ -f "$dir/eslint.config.mts" ] || [ -f "$dir/eslint.config.cts" ]; then
      kind="eslint"; break
    fi
    [ "$dir" != "$root" ] && [ "$dir" != / ] || return 1
    parent=${dir%/*}; dir=${parent:-/}
  done
  if [ "$kind" = "eslint" ]; then
    _se_find_eslint_config "$file" || return 1
    SE_LINTER_KIND="eslint"
    SE_LINTER_DIR="$SE_ESLINT_DIR"
    SE_LINTER_BIN="$SE_ESLINT_BIN"
    SE_LINTER_FILE="$SE_ESLINT_FILE"
    return 0
  fi
  SE_LINTER_KIND="$kind"
  bin_dir="$SE_LINTER_DIR"
  while :; do
    if [ -f "$bin_dir/node_modules/.bin/$kind" ] && [ -x "$bin_dir/node_modules/.bin/$kind" ]; then
      SE_LINTER_BIN="$bin_dir/node_modules/.bin/$kind"
      break
    fi
    [ "$bin_dir" != "$root" ] && [ "$bin_dir" != / ] || break
    parent=${bin_dir%/*}; bin_dir=${parent:-/}
  done
  if [ -z "$SE_LINTER_BIN" ] && command -v "$kind" >/dev/null 2>&1; then
    SE_LINTER_BIN=$(command -v "$kind")
  fi
  return 0
}

# _se_prepare_toolchain_shims <dir>
#   - Resolves the project's pinned Node (.nvmrc / .node-version / engines.node)
#     and Python (>=3.10 / .python-version), plus validated owner.json
#     toolchain_path entries, into a deterministic private directory
#     <TRELLIS_HOME>/state/toolchain-shims/<worktree-key> outside the worktree.
#   - Preserves R1 PATH ruling (/usr/bin:/bin system binaries remain first for
#     git/curl/sh/perl/jq) and spec 072 U8 Stop pass-reuse (deterministic PATH).
_se_prepare_toolchain_shims() {
  local dir="${1:-$PWD}" home top plan tag a b shim_dir="" existing
  [ "${__se_toolchain_shims_ready:-}" != "$dir" ] || return 0
  __se_toolchain_shims_ready="$dir"
  [ -x /usr/bin/perl ] || return 0
  if [ -n "${TRELLIS_HOME:-}" ]; then
    home="$TRELLIS_HOME"
  elif [ -n "${HOME:-}" ]; then
    home="$HOME/.trellis"
  else
    return 0
  fi
  top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || top="$dir"
  top=$(unset CDPATH; cd -P -- "$top" 2>/dev/null && pwd -P) || return 0
  plan=$(/usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB /usr/bin/perl -MDigest::SHA=sha256_hex -MJSON::PP -MCwd=abs_path -e '
    use strict;
    my ($home, $top) = @ARGV;
    my $u = $ENV{HOME} // "";
    sub safe_dir {
      my ($d) = @_;
      return 0 unless defined $d && $d =~ m{^/[A-Za-z0-9_\@%+=,./-]+$} && $d ne "/";
      return 0 if $d =~ m{//} || $d =~ m{(?:^|/)\.\.?(?:/|$)} || $d =~ m{/$};
      return -d $d ? 1 : 0;
    }
    sub trim_first_line {
      my ($f) = @_;
      open(my $fh, "<", $f) or return "";
      while (my $l = <$fh>) {
        $l =~ s/^\s+|\s+$//g;
        next if $l eq "" || $l =~ /^#/;
        close $fh;
        return $l;
      }
      close $fh;
      return "";
    }
    sub parse_ver {
      my ($v) = @_;
      $v =~ s/^v//i;
      my ($maj, $min, $pat) = $v =~ /^(\d+)(?:\.(\d+))?(?:\.(\d+))?/;
      return defined $maj ? ($maj + 0, ($min // 0) + 0, ($pat // 0) + 0) : ();
    }
    sub cmp_ver {
      my ($a, $b) = @_;
      return ($a->[0] <=> $b->[0]) || ($a->[1] <=> $b->[1]) || ($a->[2] <=> $b->[2]);
    }
    sub clause_ok {
      my ($v, $c) = @_;
      $c =~ s/^\s+|\s+$//g;
      return 1 if $c eq "" || $c eq "*" || lc($c) eq "x" || lc($c) eq "node" || lc($c) eq "stable" || lc($c) eq "current";
      if (lc($c) =~ /^lts\/(\*|[a-z0-9_-]+)$/) {
        my %lts = ("*" => 26, "lithium" => 26, "jod" => 24, "iron" => 20, "hydrogen" => 18);
        return exists($lts{lc($1)}) ? ($v->[0] == $lts{lc($1)}) : 0;
      }
      if ($c =~ /^(>=|<=|>|<|=)\s*v?(\d+)(?:\.(\d+|x|\*))?(?:\.(\d+|x|\*))?(?:[-+].*)?$/i) {
        my ($op, $rM, $rm, $rp) = ($1, int($2), $3, $4);
        my $hm = defined($rm) && $rm =~ /^\d+$/;
        my $hp = defined($rp) && $rp =~ /^\d+$/;
        my $m = $hm ? int($rm) : 0;
        my $p = $hp ? int($rp) : 0;
        return ($v->[0] == $rM && (!$hm || $v->[1] == $m) && (!$hp || $v->[2] == $p)) if $op eq "=";
        return ($op eq "<=" ? ($v->[0] <= $rM) : ($v->[0] > $rM)) if !$hm && ($op eq "<=" || $op eq ">");
        return ($op eq "<=" ? (cmp_ver($v, [$rM, $m + 1, 0]) < 0) : (cmp_ver($v, [$rM, $m + 1, 0]) >= 0)) if $hm && !$hp && ($op eq "<=" || $op eq ">");
        my $c2 = cmp_ver($v, [$rM, $m, $p]);
        return $c2 >= 0 if $op eq ">=";
        return $c2 <= 0 if $op eq "<=";
        return $c2 > 0  if $op eq ">";
        return $c2 < 0  if $op eq "<";
      }
      if ($c =~ /^\^\s*v?(\d+)(?:\.(\d+|x|\*))?(?:\.(\d+|x|\*))?(?:[-+].*)?$/i) {
        my ($M, $rm, $rp) = (int($1), $2, $3);
        my $hm = defined($rm) && $rm =~ /^\d+$/;
        my $hp = defined($rp) && $rp =~ /^\d+$/;
        my $m = $hm ? int($rm) : 0;
        my $p = $hp ? int($rp) : 0;
        my $lo = [$M, $m, $p];
        my $hi = $M > 0 ? [$M + 1, 0, 0] : ($hm && $m > 0 ? [0, $m + 1, 0] : ($hp ? [0, 0, $p + 1] : [1, 0, 0]));
        return cmp_ver($v, $lo) >= 0 && cmp_ver($v, $hi) < 0;
      }
      if ($c =~ /^~\s*v?(\d+)(?:\.(\d+|x|\*))?(?:\.(\d+|x|\*))?(?:[-+].*)?$/i) {
        my ($M, $rm, $rp) = (int($1), $2, $3);
        my $hm = defined($rm) && $rm =~ /^\d+$/;
        my $p = (defined($rp) && $rp =~ /^\d+$/) ? int($rp) : 0;
        my $lo = [$M, $hm ? int($rm) : 0, $p];
        my $hi = $hm ? [$M, int($rm) + 1, 0] : [$M + 1, 0, 0];
        return cmp_ver($v, $lo) >= 0 && cmp_ver($v, $hi) < 0;
      }
      if ($c =~ /^v?(\d+)(?:\.(\d+|x|\*))?(?:\.(\d+|x|\*))?(?:[-+].*)?$/i) {
        my ($M, $rm, $rp) = (int($1), $2, $3);
        my $hm = defined($rm) && $rm =~ /^\d+$/;
        my $hp = defined($rp) && $rp =~ /^\d+$/;
        return $v->[0] == $M && (!$hm || $v->[1] == int($rm)) && (!$hp || $v->[2] == int($rp));
      }
      return 0;
    }
    sub constraint_ok {
      my ($ver_str, $want) = @_;
      my @v = parse_ver($ver_str);
      return 0 unless @v;
      for my $alt (split /\|\|/, $want) {
        $alt =~ s/,/ /g;
        $alt =~ s/v?(\d+(?:\.\d+){0,2})\s+-\s+v?(\d+(?:\.\d+){0,2})/>=$1 <=$2/ig;
        $alt =~ s/([><=~^])\s+/$1/g;
        my @parts = grep { length } split /\s+/, $alt;
        next unless @parts;
        my $ok = 1;
        for my $p (@parts) { $ok = 0 unless clause_ok(\@v, $p); }
        return 1 if $ok;
      }
      return 0;
    }
    sub cmd_out {
      my @argv = @_;
      open(my $fh, "-|", @argv) or return "";
      my $out = do { local $/; <$fh> } // "";
      close $fh or return "";
      $out =~ s/^\s+|\s+$//g;
      return $out;
    }
    sub which_in {
      my ($name, $dirs) = @_;
      for my $d (@$dirs) {
        next unless length $d;
        my $p = "$d/$name";
        return $p if -f $p && -x $p && !-d _;
      }
      return "";
    }
    sub outside_tree {
      my ($p) = @_;
      my $r = abs_path($p) // return 0;
      return index("$r/", "$top/") != 0;
    }

    my $wt_short = substr(sha256_hex($top), 0, 16);
    my $sdir = "$home/state/toolchain-shims/$wt_short";
    my @cur_path = grep { length && $_ ne $sdir && index($_, "$home/state/toolchain-shims/") != 0 } split /:/, ($ENV{PATH} // "");
    my %in_path = map { $_ => 1 } @cur_path;
    my @owner_dirs;
    my $owner_ok = 0;

    my $common = cmd_out("/usr/bin/git", "-C", $top, "rev-parse", "--git-common-dir");
    if (length $common) {
      $common = "$top/$common" unless $common =~ m{^/};
      my $common_real = abs_path($common);
      if (defined $common_real && -d $common_real) {
        my $co = sha256_hex($common_real);
        my $wt = sha256_hex($top);
        my $owner_file = "$home/state/attachments/$co/$wt.json";
        my @st = lstat($owner_file);
        if (@st && ($st[2] & 0170000) == 0100000 && $st[4] == $< && ($st[2] & 07777) == 0600) {
          if (open(my $fh, "<", $owner_file)) {
            my $raw = do { local $/; <$fh> } // "";
            close $fh;
            my $doc = eval { decode_json($raw) };
            if (ref $doc eq "HASH" && ($doc->{status} // "") eq "committed" && ref $doc->{toolchain_path} eq "ARRAY") {
              $owner_ok = 1;
              for my $d (@{$doc->{toolchain_path}}) {
                push @owner_dirs, $d if !ref($d) && safe_dir($d);
              }
            }
          }
        }
      }
    }

    my @append;
    for my $d (@owner_dirs) {
      next if $in_path{$d}++;
      push @cur_path, $d;
      push @append, $d;
    }

    # --- Node pin resolution ---
    my $want_node = "";
    if (-f "$top/.nvmrc" && !-l "$top/.nvmrc") {
      $want_node = trim_first_line("$top/.nvmrc");
    } elsif (-f "$top/.node-version" && !-l "$top/.node-version") {
      $want_node = trim_first_line("$top/.node-version");
    } elsif (-f "$top/package.json") {
      if (open(my $fh, "<", "$top/package.json")) {
        my $j = eval { local $/; decode_json(<$fh> // "") };
        close $fh;
        if (ref $j eq "HASH" && ref $j->{engines} eq "HASH" && defined $j->{engines}{node} && !ref $j->{engines}{node}) {
          $want_node = $j->{engines}{node};
          $want_node =~ s/^\s+|\s+$//g;
        }
      }
    }
    $want_node = "26" if $want_node =~ m{^lts/(?:\*|lithium)$}i;
    if ($want_node eq "" && $owner_ok && length($u) && -f "$u/.nvm/alias/default") {
      my $def = trim_first_line("$u/.nvm/alias/default");
      $def = "26" if $def =~ m{^lts/(?:\*|lithium)$}i;
      $want_node = $def if $def =~ /^v?\d+/;
    }

    my %shims;
    if (length $want_node) {
      my $cur_node = which_in("node", \@cur_path);
      my $cur_ver = length($cur_node) && outside_tree($cur_node) ? cmd_out($cur_node, "-p", "process.versions.node") : "";
      if (!length($cur_ver) || !constraint_ok($cur_ver, $want_node)) {
        my @cand_dirs;
        my $nvm = $ENV{NVM_DIR} // (length($u) ? "$u/.nvm" : "");
        if (length $nvm && -d "$nvm/versions/node") {
          my @vers = glob("$nvm/versions/node/*/bin");
          @vers = map { $_->[0] } sort { cmp_ver($b->[1], $a->[1]) }
                  map { my ($v) = m{/versions/node/([^/]+)/bin$}; [$_, [parse_ver($v // "0")]] } @vers;
          push @cand_dirs, grep { safe_dir($_) } @vers;
        }
        if (length $u) {
          for my $pat ("$u/.volta/tools/image/node/*/bin", "$u/.fnm/node-versions/*/installation/bin") {
            push @cand_dirs, grep { safe_dir($_) } reverse sort glob($pat);
          }
        }
        push @cand_dirs, grep { safe_dir($_) } ("/opt/homebrew/bin", glob("/opt/homebrew/opt/node\@*/bin"), "/usr/local/bin", @owner_dirs);
        my $picked = "";
        for my $d (@cand_dirs) {
          next unless -f "$d/node" && -x "$d/node" && outside_tree("$d/node");
          my $v = cmd_out("$d/node", "-p", "process.versions.node");
          if (length($v) && constraint_ok($v, $want_node)) { $picked = $d; last; }
        }
        # Fallback: if exact minor/patch pin is not installed locally, accept same major >= pin.
        if (!length($picked) && $want_node =~ /^v?(\d+)\.(\d+)/) {
          my ($maj, $min) = ($1 + 0, $2 + 0);
          my $relaxed = ">=$maj.$min.0 <" . ($maj + 1) . ".0.0";
          for my $d (@cand_dirs) {
            next unless -f "$d/node" && -x "$d/node" && outside_tree("$d/node");
            my $v = cmd_out("$d/node", "-p", "process.versions.node");
            if (length($v) && constraint_ok($v, $relaxed)) { $picked = $d; last; }
          }
        }
        if (length $picked) {
          for my $tool (qw(node npm npx corepack)) {
            $shims{$tool} = "$picked/$tool" if -f "$picked/$tool" && -x "$picked/$tool" && outside_tree("$picked/$tool");
          }
          if (-f "$picked/pnpm" && -x "$picked/pnpm" && outside_tree("$picked/pnpm")) {
            $shims{pnpm} = "$picked/pnpm";
          } else {
            my $p = which_in("pnpm", [@cur_path, "/opt/homebrew/bin", "/usr/local/bin"]);
            $shims{pnpm} = $p if length($p) && outside_tree($p);
          }
        }
      }
    }

    # --- Python >=3.10 / .python-version resolution ---
    my $want_py = (-f "$top/.python-version" && !-l "$top/.python-version") ? trim_first_line("$top/.python-version") : "";
    my $cur_py = which_in("python3", \@cur_path);
    my $cur_py_ver = (length($cur_py) && outside_tree($cur_py))
      ? cmd_out($cur_py, "-I", "-c", "import sys; print(\"%d.%d.%d\" % sys.version_info[:3])")
      : "";
    my $need_py = 0;
    if (length $want_py) {
      $need_py = (!length($cur_py_ver) || !constraint_ok($cur_py_ver, $want_py)) ? 1 : 0;
    } elsif (!length($cur_py) || $cur_py eq "/usr/bin/python3") {
      $need_py = (!length($cur_py_ver) || !constraint_ok($cur_py_ver, ">=3.10.0")) ? 1 : 0;
    }
    if ($need_py) {
      my $target_constraint = length($want_py) ? $want_py : ">=3.10.0";
      my @py_dirs = grep { $_ ne "/usr/bin" && $_ ne "/bin" } @cur_path;
      if (length($u) && -d "$u/.pyenv/versions") {
        my @pv = glob("$u/.pyenv/versions/*/bin");
        @pv = map { $_->[0] } sort { cmp_ver($b->[1], $a->[1]) }
              map { my ($v) = m{/versions/([^/]+)/bin$}; [$_, [parse_ver($v // "0")]] } @pv;
        push @py_dirs, grep { safe_dir($_) } @pv;
      }
      if ($owner_ok || length($want_py) || length($want_node)) {
        push @py_dirs, grep { safe_dir($_) } ("/opt/homebrew/bin", "/usr/local/bin");
      }
      for my $d (@py_dirs) {
        next unless -f "$d/python3" && -x "$d/python3" && outside_tree("$d/python3");
        my $v = cmd_out("$d/python3", "-I", "-c", "import sys; print(\"%d.%d.%d\" % sys.version_info[:3])");
        if (length($v) && constraint_ok($v, $target_constraint)) {
          $shims{python3} = "$d/python3";
          $shims{python} = (-f "$d/python" && -x "$d/python" && outside_tree("$d/python")) ? "$d/python" : "$d/python3";
          last;
        }
      }
    }

    print "APPEND\t$_\n" for @append;
    if (keys %shims) {
      if ($sdir =~ m{^/[A-Za-z0-9_\@%+=,./-]+$} && $sdir !~ m{//} && $sdir !~ m{(?:^|/)\.\.?(?:/|$)}) {
        print "SHIMDIR\t$sdir\n";
        for my $k (sort keys %shims) { print "SHIM\t$k\t$shims{$k}\n"; }
      }
    }
  ' "$home" "$top" 2>/dev/null) || return 0

  [ -n "$plan" ] || return 0
  local -a wanted_names=()
  while IFS=$'\t' read -r tag a b; do
    case "$tag" in
      APPEND)
        case ":${PATH:-}:" in
          *":$a:"*) ;;
          *) PATH="${PATH:+$PATH:}$a"; export PATH ;;
        esac
        ;;
      SHIMDIR)
        shim_dir="$a"
        ( umask 077 && mkdir -p "$shim_dir" ) 2>/dev/null || { shim_dir=""; break; }
        chmod 700 "$shim_dir" 2>/dev/null || true
        ;;
      SHIM)
        [ -n "$shim_dir" ] || continue
        wanted_names[${#wanted_names[@]}]="$a"
        if [ "$(readlink "$shim_dir/$a" 2>/dev/null || true)" != "$b" ]; then
          ln -snf "$b" "$shim_dir/$a" 2>/dev/null || true
        fi
        ;;
    esac
  done <<< "$plan"

  if [ -n "$shim_dir" ] && [ "${#wanted_names[@]}" -gt 0 ]; then
    for existing in "$shim_dir"/*; do
      [ -e "$existing" ] || [ -L "$existing" ] || continue
      local base="${existing##*/}" keep=0 w
      for w in "${wanted_names[@]}"; do
        [ "$w" = "$base" ] && { keep=1; break; }
      done
      [ "$keep" -eq 1 ] || rm -f "$existing" 2>/dev/null || true
    done
    case ":${PATH:-}:" in
      *":$shim_dir:"*) ;;
      *) PATH="$shim_dir${PATH:+:$PATH}"; export PATH ;;
    esac
  fi
  return 0
}

# --- Hook-written structural verification state (P37) -------------------------
# <git-dir>/trellis-local/last-verified.json (mode 0600 in 0700 dir) records
# authoritative check execution by stop-verify. Four shapes, all schema 1:
#   verified    checks_run > 0, no "unverified" and no "deferred" key;
#   no checks   checks_run 0, "unverified": "no checks configured";
#   deferred    checks_run 0, "unverified": "deferred to the push gate",
#               "deferred": [names, non-empty], "tree_clean": true|false,
#               "head" equal to the fingerprint's first word;
#   escaped     checks_run 0, "unverified": "escaped after 2 blocks",
#               "block_reason": non-empty, "tree_clean": true|false,
#               "head" equal to the fingerprint's first word.
# Only a verified record ever matches (_se_last_verified_match). The pre-push
# Tests gate reads a deferred record for the pushed head and refuses that push
# until it has run what was deferred, and refuses outright a pushed head an
# escaped record speaks for (process-gate check-tests.sh). The
# native T30 coordinator validates a staged record with the same rules
# (native/trellis-hooks/src/stop/verify.rs, lv_record_ok).
_se_last_verified_file() {
  local gdir
  gdir=$(git -C "$1" rev-parse --git-dir 2>/dev/null) && [ -n "$gdir" ] || return 1
  case "$gdir" in /*) ;; *) gdir="$1/$gdir" ;; esac
  gdir=$(unset CDPATH; cd -P -- "$gdir" 2>/dev/null && pwd -P) || return 1
  printf '%s/trellis-local/last-verified.json' "$gdir"
}

_se_last_verified_match() {
  local lv_file fp="$2" sk="${3:-}"
  [ -n "$fp" ] || return 1
  lv_file=$(_se_last_verified_file "$1") || return 1
  /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB /usr/bin/perl -MFcntl -MJSON::PP -e '
    my ($f, $fp, $sk) = @ARGV;
    (my $d = $f) =~ s{/[^/]*$}{};
    my @d = lstat $d;
    exit 1 unless @d && ($d[2] & 0170000) == 0040000 && $d[4] == $< && ($d[2] & 07777) == 0700;
    sysopen(my $h, $f, O_RDONLY | O_NOFOLLOW) or exit 1;
    my @s = stat $h;
    exit 1 unless @s && ($s[2] & 0170000) == 0100000 && $s[4] == $< && ($s[2] & 07777) == 0600 && $s[3] == 1;
    my $raw = do { local $/; <$h> } // "";
    close $h;
    my $doc = eval { decode_json($raw) };
    # An unverified record (no checks, or deferred to the push gate) is never
    # a pass, whatever its checks_run says.
    exit 1 unless ref $doc eq "HASH"
      && ($doc->{schema_version} // 0) == 1
      && ($doc->{checks_run} // 0) > 0
      && !exists $doc->{unverified} && !exists $doc->{deferred}
      && ($doc->{tree_fingerprint} // "") eq $fp
      && (!length($sk) || ($doc->{stop_key} // "") eq $sk);
    exit 0;
  ' "$lv_file" "$fp" "$sk" 2>/dev/null
}

# _se_last_verified_read <project> — the last recorded Stop decision, read with
# the checks _se_last_verified_match applies: the tree fingerprint, the
# unverified reason (empty for a verified record) and the block reason of an
# escape, one line each with control characters made spaces, then a "." line
# that keeps empty reasons through command substitution. Status 2 only
# when the record does not exist (no trellis-local directory, or no file
# there, a dangling link included as present); status 1 for a record that
# exists but cannot be trusted (symlinked, wrong owner or mode, oversized,
# malformed), which Stop must never read as absent.
_se_last_verified_read() {
  local lv_file
  lv_file=$(_se_last_verified_file "$1") || return 1
  /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB /usr/bin/perl -MFcntl -MJSON::PP -e '
    my ($f) = @ARGV;
    (my $d = $f) =~ s{/[^/]*$}{};
    my @d = lstat $d;
    unless (@d) { exit($!{ENOENT} ? 2 : 1) }
    exit 1 unless ($d[2] & 0170000) == 0040000 && $d[4] == $< && ($d[2] & 07777) == 0700;
    my @l = lstat $f;
    unless (@l) { exit($!{ENOENT} ? 2 : 1) }
    sysopen(my $h, $f, O_RDONLY | O_NOFOLLOW) or exit 1;
    my @s = stat $h;
    exit 1 unless @s && ($s[2] & 0170000) == 0100000 && $s[4] == $< && ($s[2] & 07777) == 0600 && $s[3] == 1 && $s[7] <= 1048576;
    my $raw = do { local $/; <$h> } // "";
    close $h;
    my $doc = eval { decode_json($raw) };
    my $is_uint = sub {
      my ($v) = @_;
      defined $v && !ref $v && !JSON::PP::is_bool($v) && encode_json([$v]) =~ /\A\[(?:0|[1-9][0-9]*)\]\z/;
    };
    my $is_str = sub {
      my ($v) = @_;
      defined $v && !ref $v && !JSON::PP::is_bool($v) && encode_json([$v]) =~ /\A\["/;
    };
    my $is_bool = sub {
      my ($v) = @_;
      defined $v && JSON::PP::is_bool($v);
    };
    exit 1 unless ref $doc eq "HASH" && $is_uint->($doc->{schema_version}) && $doc->{schema_version} == 1;
    exit 1 unless $is_str->($doc->{tree_fingerprint});
    my $fp = $doc->{tree_fingerprint};
    exit 1 unless $fp =~ /\A(unborn|[0-9a-f]{40}|[0-9a-f]{64}) [0-9a-f]{64}\z/;
    my $fp_head = $1;
    exit 1 unless $is_uint->($doc->{checks_run});
    my ($why, $block, $clean, $deferred, $committed) = ("", "", "", "", "");
    if ($doc->{checks_run} > 0) {
      exit 1 if exists $doc->{unverified} || exists $doc->{deferred} || exists $doc->{tree_clean} || exists $doc->{committed_code};
      exit 1 if exists $doc->{head} && (!$is_str->($doc->{head}) || $doc->{head} ne $fp_head);
    } else {
      exit 1 unless $is_str->($doc->{unverified}) && length $doc->{unverified};
      $why = $doc->{unverified};
      if ($why eq "deferred to the push gate") {
        exit 1 unless $is_str->($doc->{head}) && $doc->{head} eq $fp_head;
        exit 1 unless ref($doc->{commands}) eq "ARRAY" && @{$doc->{commands}} == 0;
        exit 1 unless $is_bool->($doc->{tree_clean});
        exit 1 if exists $doc->{block_reason};
        if (exists $doc->{committed_code}) {
          exit 1 unless $is_bool->($doc->{committed_code});
          $committed = "true" if $doc->{committed_code};
        }
        exit 1 unless ref($doc->{deferred}) eq "ARRAY" && @{$doc->{deferred}} > 0;
        my @names;
        for my $n (@{$doc->{deferred}}) {
          exit 1 unless $is_str->($n) && length $n && $n !~ /[\x00-\x1f\x7f]/;
          push @names, $n;
        }
        $clean = $doc->{tree_clean} ? "true" : "false";
        $deferred = join(", ", @names);
      } elsif ($why eq "escaped after 2 blocks") {
        exit 1 unless $is_str->($doc->{head}) && $doc->{head} eq $fp_head;
        exit 1 unless ref($doc->{commands}) eq "ARRAY" && @{$doc->{commands}} == 0;
        exit 1 unless $is_bool->($doc->{tree_clean});
        exit 1 unless $is_str->($doc->{block_reason}) && length $doc->{block_reason};
        exit 1 if exists $doc->{deferred};
        if (exists $doc->{committed_code}) {
          exit 1 unless $is_bool->($doc->{committed_code});
          $committed = "true" if $doc->{committed_code};
        }
        $clean = $doc->{tree_clean} ? "true" : "false";
        $block = $doc->{block_reason};
      } else {
        exit 1 if exists $doc->{deferred} || exists $doc->{tree_clean} || exists $doc->{block_reason} || exists $doc->{committed_code};
        exit 1 if exists $doc->{head} && (!$is_str->($doc->{head}) || $doc->{head} ne $fp_head);
      }
    }
    s/[\x00-\x1f\x7f]/ /g for $why, $block;
    print "$fp\n$why\n$block\n$clean\n$deferred\n$committed\n.\n";
  ' "$lv_file" 2>/dev/null
}

# _se_reconcile_lv_head_obligation <project> [defer_dir] [exempt_head] —
# inspect any existing last-verified.json; if it carries a valid head-bound
# deferral (clean or committed_code) or clean escape for a head other than
# <exempt_head>, ensure the corresponding per-head file under deferred-heads/
# or escaped-heads/ exists and is consistent. Repairs directly (when defer_dir
# is empty) or stages a required repair file into defer_dir. Status 1 on repair
# failure so the caller refuses rather than losing or reusing an unbacked record.
_se_reconcile_lv_head_obligation() {
  local project="$1" defer_dir="${2:-}" exempt_head="${3:-}" lv_file out rc=0 rec_head rec_payload tmp
  lv_file=$(_se_last_verified_file "$project") || return 1
  out=$(/usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB /usr/bin/perl -MFcntl -MJSON::PP -e '
    my ($f, $exempt) = @ARGV;
    (my $d = $f) =~ s{/[^/]*$}{};
    my @d = lstat $d;
    unless (@d) { exit($!{ENOENT} ? 0 : 1) }
    exit 0 unless ($d[2] & 0170000) == 0040000 && $d[4] == $< && ($d[2] & 07777) == 0700;
    my @l = lstat $f;
    unless (@l) { exit($!{ENOENT} ? 0 : 1) }
    sysopen(my $h, $f, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or exit 0;
    my @s = stat $h;
    exit 0 unless @s && ($s[2] & 0170000) == 0100000 && $s[4] == $< && ($s[2] & 07777) == 0600 && $s[3] == 1 && $s[7] <= 1048576;
    my $raw = do { local $/; <$h> } // "";
    close $h;
    my $doc = eval { decode_json($raw) };
    exit 0 unless ref $doc eq "HASH";
    my $is_uint = sub { my ($v) = @_; defined $v && !ref $v && !JSON::PP::is_bool($v) && encode_json([$v]) =~ /\A\[(?:0|[1-9][0-9]*)\]\z/; };
    my $is_str  = sub { my ($v) = @_; defined $v && !ref $v && !JSON::PP::is_bool($v) && encode_json([$v]) =~ /\A\["/; };
    my $is_bool = sub { my ($v) = @_; defined $v && JSON::PP::is_bool($v); };
    exit 0 unless $is_uint->($doc->{schema_version}) && $doc->{schema_version} == 1;
    exit 0 unless $is_uint->($doc->{checks_run}) && $doc->{checks_run} == 0;
    exit 0 unless $is_str->($doc->{tree_fingerprint}) && $doc->{tree_fingerprint} =~ /\A([0-9a-f]{40}|[0-9a-f]{64}) [0-9a-f]{64}\z/;
    my $head = $1;
    exit 0 unless $is_str->($doc->{head}) && $doc->{head} eq $head;
    exit 0 unless ref($doc->{commands}) eq "ARRAY" && @{$doc->{commands}} == 0;
    exit 0 unless $is_bool->($doc->{tree_clean});
    exit 0 unless $is_str->($doc->{unverified});
    exit 0 if defined $exempt && length($exempt) && $head eq $exempt;

    my $why = $doc->{unverified};
    my ($subdir, $kind);
    if ($why eq "deferred to the push gate") {
      exit 0 if exists $doc->{block_reason};
      my $committed = 0;
      if (exists $doc->{committed_code}) {
        exit 0 unless $is_bool->($doc->{committed_code});
        $committed = $doc->{committed_code} ? 1 : 0;
      }
      exit 0 unless $doc->{tree_clean} || $committed;
      exit 0 unless ref($doc->{deferred}) eq "ARRAY" && @{$doc->{deferred}} > 0;
      for my $n (@{$doc->{deferred}}) {
        exit 0 unless $is_str->($n) && length $n && $n !~ /[\x00-\x1f\x7f]/;
      }
      $subdir = "deferred-heads";
      $kind = 10;
    } elsif ($why eq "escaped after 2 blocks") {
      exit 0 if exists $doc->{deferred};
      my $committed = 0;
      if (exists $doc->{committed_code}) {
        exit 0 unless $is_bool->($doc->{committed_code});
        $committed = $doc->{committed_code} ? 1 : 0;
      }
      exit 0 unless $doc->{tree_clean} || $committed;
      exit 0 unless $is_str->($doc->{block_reason}) && length $doc->{block_reason};
      $subdir = "escaped-heads";
      $kind = 11;
    } else {
      exit 0;
    }

    my $check_consistent = sub {
      my $pdir = "$d/$subdir";
      my @pd = lstat $pdir;
      return 0 unless @pd && ($pd[2] & 0170000) == 0040000 && $pd[4] == $< && ($pd[2] & 07777) == 0700;
      my $pf = "$pdir/$head.json";
      sysopen(my $ph, $pf, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or return 0;
      my @ps = stat $ph;
      unless (@ps && ($ps[2] & 0170000) == 0100000 && $ps[4] == $< && ($ps[2] & 07777) == 0600 && $ps[3] == 1 && $ps[7] <= 1048576) {
        close $ph;
        return 0;
      }
      my $praw = do { local $/; <$ph> } // "";
      close $ph;
      my $pdoc = eval { decode_json($praw) };
      return 0 unless ref $pdoc eq "HASH";
      return 0 unless $is_uint->($pdoc->{schema_version}) && $pdoc->{schema_version} == 1;
      return 0 unless $is_uint->($pdoc->{checks_run}) && $pdoc->{checks_run} == 0;
      return 0 unless $is_str->($pdoc->{head}) && $pdoc->{head} eq $head;
      return 0 unless $is_str->($pdoc->{tree_fingerprint}) && $pdoc->{tree_fingerprint} =~ /\A\Q$head\E [0-9a-f]{64}\z/;
      return 0 unless ref($pdoc->{commands}) eq "ARRAY" && @{$pdoc->{commands}} == 0;
      return 0 unless $is_bool->($pdoc->{tree_clean});
      return 0 unless $is_str->($pdoc->{unverified}) && $pdoc->{unverified} eq $why;
      if ($kind == 10) {
        return 0 if exists $pdoc->{block_reason};
        my $pcom = 0;
        if (exists $pdoc->{committed_code}) {
          return 0 unless $is_bool->($pdoc->{committed_code});
          $pcom = $pdoc->{committed_code} ? 1 : 0;
        }
        return 0 unless $pdoc->{tree_clean} || $pcom;
        return 0 unless ref($pdoc->{deferred}) eq "ARRAY" && @{$pdoc->{deferred}} > 0;
        my %have;
        for my $n (@{$pdoc->{deferred}}) {
          return 0 unless $is_str->($n) && length $n && $n !~ /[\x00-\x1f\x7f]/;
          $have{$n} = 1;
        }
        for my $req (@{$doc->{deferred}}) {
          return 0 unless $have{$req};
        }
        return 1;
      } else {
        return 0 if exists $pdoc->{deferred};
        my $pcom = 0;
        if (exists $pdoc->{committed_code}) {
          return 0 unless $is_bool->($pdoc->{committed_code});
          $pcom = $pdoc->{committed_code} ? 1 : 0;
        }
        return 0 unless $pdoc->{tree_clean} || $pcom;
        return 0 unless $is_str->($pdoc->{block_reason}) && $pdoc->{block_reason} eq $doc->{block_reason};
        return 1;
      }
    };

    exit 0 if $check_consistent->();
    $raw =~ s/\n+\z//;
    print "$head\n$raw\n";
    exit $kind;
  ' "$lv_file" "$exempt_head" 2>/dev/null) || rc=$?
  case "$rc" in
    0) return 0 ;;
    10|11)
      rec_head="${out%%$'\n'*}"
      rec_payload="${out#*$'\n'}"
      [ -n "$rec_head" ] && [ -n "$rec_payload" ] || return 1
      if [ -n "$defer_dir" ]; then
        local stage_name="deferred-head.json"
        [ "$rc" -eq 10 ] || stage_name="escaped-head.json"
        [ -d "$defer_dir" ] && [ ! -L "$defer_dir" ] || return 1
        tmp=$(umask 077; mktemp "$defer_dir/.rh.XXXXXX" 2>/dev/null) || return 1
        if [ ! -L "$tmp" ] && printf '%s\n' "$rec_payload" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$defer_dir/$stage_name"; then
          return 0
        fi
        rm -f "$tmp" 2>/dev/null || true
        return 1
      fi
      if [ "$rc" -eq 10 ]; then
        _se_deferred_head_put "$project" "$rec_head" "$rec_payload" || return 1
      else
        _se_escaped_head_put "$project" "$rec_head" "$rec_payload" || return 1
      fi
      return 0 ;;
    *) return 1 ;;
  esac
}

# _se_last_verified_put <project> <defer_dir> <payload> [exempt_clean_head] —
# write one record, staged in <defer_dir> for the native coordinator when one
# is given. In direct mode, reconciles any prior clean deferral/escape before
# replacing last-verified.json. Status 1 when the record could not be written.
_se_last_verified_put() {
  local project="$1" defer_dir="$2" payload="$3" exempt_head="${4:-}" target dir tmp
  if [ -n "$defer_dir" ]; then
    target="$defer_dir/last-verified.json"
  else
    _se_reconcile_lv_head_obligation "$project" "" "$exempt_head" || return 1
    target=$(_se_last_verified_file "$project") || return 1
  fi
  dir="${target%/*}"
  [ ! -L "$dir" ] || return 1
  ( umask 077 && mkdir -p "$dir" ) 2>/dev/null || return 1
  [ -d "$dir" ] && [ ! -L "$dir" ] || return 1
  chmod 700 "$dir" 2>/dev/null || return 1
  [ ! -L "$target" ] && [ ! -d "$target" ] || return 1
  tmp=$(umask 077; mktemp "$dir/.lv.XXXXXX" 2>/dev/null) || return 1
  if [ ! -L "$tmp" ] && [ ! -L "$target" ] && [ ! -d "$target" ] && printf '%s\n' "$payload" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$target"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

_se_last_verified_write() {
  local project="$1" fp="$2" harness="$3" checks_run="$4" defer_dir="${5:-}" stop_key="${6:-}" head ts payload exempt_head=""
  shift 6
  [ -n "$fp" ] || return 1
  head="${fp%% *}"
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || ts=""
  payload=$({ [ "$#" -eq 0 ] || printf '%s\0' "$@"; } | jq -Rsc --arg head "$head" --arg fp "$fp" --arg sk "$stop_key" --arg h "$harness" --arg ts "$ts" --argjson n "$checks_run" '
    (split("\u0000") | if length > 0 and .[-1] == "" then .[:-1] else . end) as $cmds |
    {schema_version: 1, head: $head, tree_fingerprint: $fp, stop_key: $sk, checks_run: $n, commands: $cmds, harness: $h, verified_at: $ts}
    + (if $n == 0 then {unverified: "no checks configured"} else {} end)
  ' 2>/dev/null) || return 1
  if [ -n "${SE_EXEMPT_CLEAN_HEAD:-}" ] && [ "$SE_EXEMPT_CLEAN_HEAD" = "$head" ] && [ "$checks_run" -gt 0 ] 2>/dev/null; then
    exempt_head="$head"
  fi
  _se_last_verified_put "$project" "$defer_dir" "$payload" "$exempt_head"
}

# _se_deferred_head_file <project> <head> — path to a head-commit deferral
# obligation stored independently of last-verified.json so later dirty Stops
# cannot erase an outstanding head push obligation.
_se_deferred_head_file() {
  local project="$1" head="$2" lv_file
  case "$head" in
    *[!0-9a-f]*) return 1 ;;
  esac
  [ "${#head}" -eq 40 ] || [ "${#head}" -eq 64 ] || return 1
  lv_file=$(_se_last_verified_file "$project") || return 1
  printf '%s/deferred-heads/%s.json' "${lv_file%/*}" "$head"
}

_se_deferred_head_put() {
  local project="$1" head="$2" payload="$3" target dir parent tmp
  target=$(_se_deferred_head_file "$project" "$head") || return 1
  dir="${target%/*}"
  parent="${dir%/*}"
  [ ! -L "$parent" ] && [ ! -L "$dir" ] || return 1
  ( umask 077 && mkdir -p "$dir" ) 2>/dev/null || return 1
  [ -d "$parent" ] && [ ! -L "$parent" ] && [ -d "$dir" ] && [ ! -L "$dir" ] || return 1
  chmod 700 "$parent" "$dir" 2>/dev/null || return 1
  [ ! -L "$target" ] && [ ! -d "$target" ] || return 1
  tmp=$(umask 077; mktemp "$dir/.dh.XXXXXX" 2>/dev/null) || return 1
  if [ ! -L "$tmp" ] && [ ! -L "$target" ] && [ ! -d "$target" ] && printf '%s\n' "$payload" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$target"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

# _se_escaped_head_file <project> <head> — path to a clean-head escape
# obligation stored independently of last-verified.json so later dirty Stops
# and ordinary deferrals cannot erase the stronger push refusal.
_se_escaped_head_file() {
  local project="$1" head="$2" lv_file
  case "$head" in
    *[!0-9a-f]*) return 1 ;;
  esac
  [ "${#head}" -eq 40 ] || [ "${#head}" -eq 64 ] || return 1
  lv_file=$(_se_last_verified_file "$project") || return 1
  printf '%s/escaped-heads/%s.json' "${lv_file%/*}" "$head"
}

_se_escaped_head_put() {
  local project="$1" head="$2" payload="$3" target dir parent tmp
  target=$(_se_escaped_head_file "$project" "$head") || return 1
  dir="${target%/*}"
  parent="${dir%/*}"
  [ ! -L "$parent" ] && [ ! -L "$dir" ] || return 1
  ( umask 077 && mkdir -p "$dir" ) 2>/dev/null || return 1
  [ -d "$parent" ] && [ ! -L "$parent" ] && [ -d "$dir" ] && [ ! -L "$dir" ] || return 1
  chmod 700 "$parent" "$dir" 2>/dev/null || return 1
  [ ! -L "$target" ] && [ ! -d "$target" ] || return 1
  tmp=$(umask 077; mktemp "$dir/.eh.XXXXXX" 2>/dev/null) || return 1
  if [ ! -L "$tmp" ] && [ ! -L "$target" ] && [ ! -d "$target" ] && printf '%s\n' "$payload" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$target"; then
    return 0
  fi
  rm -f "$tmp"
  return 1
}

_se_deferred_head_clear() {
  local project="$1" head="$2" defer_dir="${3:-}" target dir parent
  case "$head" in
    *[!0-9a-f]*) return 0 ;;
  esac
  [ "${#head}" -eq 40 ] || [ "${#head}" -eq 64 ] || return 0
  if [ -n "$defer_dir" ]; then
    local tmp
    tmp=$(umask 077; mktemp "$defer_dir/.cdh.XXXXXX" 2>/dev/null) || return 0
    if [ ! -L "$tmp" ] && printf '%s\n' "$head" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$defer_dir/clear-deferred-head"; then
      return 0
    fi
    rm -f "$tmp" 2>/dev/null || true
    return 0
  fi
  target=$(_se_deferred_head_file "$project" "$head") || target=""
  if [ -n "$target" ]; then
    dir="${target%/*}"
    parent="${dir%/*}"
    if [ -d "$parent" ] && [ ! -L "$parent" ] && [ -d "$dir" ] && [ ! -L "$dir" ] && [ -f "$target" ] && [ ! -L "$target" ]; then
      rm -f "$target" 2>/dev/null || true
    fi
  fi
  target=$(_se_escaped_head_file "$project" "$head") || return 0
  dir="${target%/*}"
  parent="${dir%/*}"
  [ -d "$parent" ] && [ ! -L "$parent" ] && [ -d "$dir" ] && [ ! -L "$dir" ] && [ -f "$target" ] && [ ! -L "$target" ] || return 0
  rm -f "$target" 2>/dev/null || true
}

# _se_last_verified_write_deferred <project> <fp> <harness> <defer_dir>
#   <tree_clean: true|false> <deferred name>... — the unverified record of a
# Stop whose only gap was a by-design deferral. It shares the no-checks shape
# (checks_run 0, no commands, no stop key), so no reader, old or new, can take
# it for a pass. tree_clean says the Stop saw no uncommitted change; when
# tree_clean is true or SE_DEFERRED_COMMITTED=true (committed code contributed
# to the deferral alongside dirty files), the head obligation is persisted
# FIRST under deferred-heads/<head>.json before replacing last-verified.json.
# Status 1 when nothing was written, so the caller keeps blocking instead of
# dropping the push-gate requirement.
_se_last_verified_write_deferred() {
  local project="$1" fp="$2" harness="$3" defer_dir="${4:-}" clean="${5:-false}" committed="${SE_DEFERRED_COMMITTED:-false}" head ts payload
  shift 5
  [ -n "$fp" ] && [ "$#" -gt 0 ] || return 1
  case "$clean" in true|false) ;; *) return 1 ;; esac
  case "$committed" in true|false) ;; *) return 1 ;; esac
  head="${fp%% *}"
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || ts=""
  payload=$(printf '%s\0' "$@" | jq -Rsc --arg head "$head" --arg fp "$fp" --arg h "$harness" --arg ts "$ts" --argjson clean "$clean" --argjson committed "$committed" '
    (split("\u0000") | if length > 0 and .[-1] == "" then .[:-1] else . end) as $names |
    if ($names | length) == 0 or ($names | any(. == "" or test("[\u0000-\u001f\u007f]"))) then error("bad deferred name") else . end |
    {schema_version: 1, head: $head, tree_fingerprint: $fp, stop_key: "", checks_run: 0, commands: [], harness: $h, verified_at: $ts,
     unverified: "deferred to the push gate", deferred: $names, tree_clean: $clean}
    + (if $committed then {committed_code: true} else {} end)
  ' 2>/dev/null) || return 1
  if [ -z "$defer_dir" ] && [ "$head" != "unborn" ] && { [ "$clean" = "true" ] || [ "$committed" = "true" ]; }; then
    _se_deferred_head_put "$project" "$head" "$payload" || return 1
  fi
  _se_last_verified_put "$project" "$defer_dir" "$payload" || return 1
  return 0
}

# _se_last_verified_write_escaped <project> <fp> <harness> <defer_dir>
#   <tree_clean: true|false> <block reason> — the unverified record of a Stop
# let through on its second consecutive block of the same file set (B-ESC).
# The no-checks shape again, so no reader takes it for a pass; head-bound
# escapes (tree_clean is true or SE_ESCAPED_COMMITTED=true when committed code
# contributed alongside dirty files) persist FIRST under escaped-heads/<head>.json
# so later dirty Stops or ordinary deferrals cannot erase the stronger refusal.
# Status 1 when nothing was written, so the caller keeps blocking instead of
# escaping unrecorded.
_se_last_verified_write_escaped() {
  local project="$1" fp="$2" harness="$3" defer_dir="$4" clean="$5" reason="$6" committed="${SE_ESCAPED_COMMITTED:-false}" head ts payload
  [ -n "$fp" ] && [ -n "$reason" ] || return 1
  case "$clean" in true|false) ;; *) return 1 ;; esac
  case "$committed" in true|false) ;; *) return 1 ;; esac
  head="${fp%% *}"
  ts=$(date -u +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) || ts=""
  payload=$(jq -nc --arg head "$head" --arg fp "$fp" --arg h "$harness" --arg ts "$ts" --arg why "$reason" --argjson clean "$clean" --argjson committed "$committed" '
    {schema_version: 1, head: $head, tree_fingerprint: $fp, stop_key: "", checks_run: 0, commands: [], harness: $h, verified_at: $ts,
     unverified: "escaped after 2 blocks", block_reason: $why[:4000], tree_clean: $clean}
    + (if $committed then {committed_code: true} else {} end)
  ' 2>/dev/null) || return 1
  if [ -z "$defer_dir" ] && [ "$head" != "unborn" ] && { [ "$clean" = "true" ] || [ "$committed" = "true" ]; }; then
    _se_escaped_head_put "$project" "$head" "$payload" || return 1
  fi
  _se_last_verified_put "$project" "$defer_dir" "$payload" || return 1
  return 0
}

# _se_advised_{file,digest,match,write,clear} — owner-only presentation
# deduplication markers beside last-verified.json, scoped by check
# (unverified|reuse|ui), harness, session key, tree fingerprint and result.
# Suppresses only duplicate presentation of unchanged observations while
# preserving the first notice, actual checks, receipts, blocks and push gates.
_se_advised_file() {
  local project="$1" check="$2" harness="$3" session_key="$4" lv_file
  case "$check" in unverified|reuse|ui) ;; *) return 1 ;; esac
  case "$harness" in claude|codex|pi|antigravity) ;; *) return 1 ;; esac
  case "$session_key" in
    default) ;;
    *[!0-9a-f]*) return 1 ;;
    *) [ "${#session_key}" -eq 16 ] || return 1 ;;
  esac
  lv_file=$(_se_last_verified_file "$project") || return 1
  printf '%s/%s-advised.%s.%s' "${lv_file%/*}" "$check" "$harness" "$session_key"
}

_se_advised_digest() {
  local check="$1" harness="$2" session_key="$3" tree_fp="$4" result="$5"
  [ -n "$tree_fp" ] && [ -n "$result" ] || return 1
  _se_stop_sha256_text "${check}"$'\n'"${harness}"$'\n'"${session_key}"$'\n'"${tree_fp}"$'\n'"${result}"
}

_se_advised_match() {
  local project="$1" check="$2" harness="$3" session_key="$4" tree_fp="$5" result="$6" marker digest
  marker=$(_se_advised_file "$project" "$check" "$harness" "$session_key") || return 1
  digest=$(_se_advised_digest "$check" "$harness" "$session_key" "$tree_fp" "$result") || return 1
  /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB /usr/bin/perl -MFcntl -e '
    my ($f, $d) = @ARGV;
    (my $dir = $f) =~ s{/[^/]*$}{};
    my @d = lstat $dir;
    exit 1 unless @d && ($d[2] & 0170000) == 0040000 && $d[4] == $< && ($d[2] & 07777) == 0700;
    # A FIFO with no writer would otherwise block before the descriptor check.
    sysopen(my $h, $f, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) or exit 1;
    my @s = stat $h;
    exit 1 unless @s && ($s[2] & 0170000) == 0100000 && $s[4] == $< && ($s[2] & 07777) == 0600 && $s[3] == 1 && $s[7] <= 4096;
    my $raw = do { local $/; <$h> } // "";
    close $h;
    exit($raw eq "trellis-advised v1 $d\n" ? 0 : 1);
  ' "$marker" "$digest" 2>/dev/null
}

_se_advised_write() {
  local project="$1" check="$2" harness="$3" session_key="$4" tree_fp="$5" result="$6" defer_dir="${7:-}" target dir tmp digest base
  target=$(_se_advised_file "$project" "$check" "$harness" "$session_key") || return 0
  digest=$(_se_advised_digest "$check" "$harness" "$session_key" "$tree_fp" "$result") || return 0
  if [ -n "$defer_dir" ]; then
    [ -d "$defer_dir" ] && [ ! -L "$defer_dir" ] || return 0
    base="${target##*/}"
    tmp=$(umask 077; mktemp "$defer_dir/.ad.XXXXXX" 2>/dev/null) || return 0
    if [ ! -L "$tmp" ] && printf '%s\ntrellis-advised v1 %s\n' "$base" "$digest" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$defer_dir/advised-$check"; then
      return 0
    fi
    rm -f "$tmp" 2>/dev/null || true
    return 0
  fi
  dir="${target%/*}"
  [ ! -L "$dir" ] || return 0
  ( umask 077 && mkdir -p "$dir" ) 2>/dev/null || return 0
  [ -d "$dir" ] && [ ! -L "$dir" ] || return 0
  chmod 700 "$dir" 2>/dev/null || return 0
  [ ! -L "$target" ] && [ ! -d "$target" ] || return 0
  tmp=$(umask 077; mktemp "$dir/.ad.XXXXXX" 2>/dev/null) || return 0
  if [ ! -L "$tmp" ] && [ ! -L "$target" ] && [ ! -d "$target" ] && printf 'trellis-advised v1 %s\n' "$digest" > "$tmp" && chmod 600 "$tmp" && mv -f "$tmp" "$target"; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 0
}

_se_advised_clear() {
  local project="$1" check="$2" harness="$3" session_key="$4" target dir
  target=$(_se_advised_file "$project" "$check" "$harness" "$session_key") || return 0
  dir="${target%/*}"
  [ -d "$dir" ] && [ ! -L "$dir" ] && [ -f "$target" ] && [ ! -L "$target" ] || return 0
  rm -f "$target" 2>/dev/null || true
}

__se_heavy_loaded=1
