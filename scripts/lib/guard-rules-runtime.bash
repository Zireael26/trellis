# shellcheck shell=bash
# shellcheck disable=SC2034  # GR_* and _gr_* outputs are read by the sourcing hooks
# Guard-rules runtime: the bash matcher and input helpers that
# scripts/gen-guard-rules.py copies into core-rules/hooks/lib/guard-rules.sh
# ahead of the rules it compiles from core-rules/hooks/rules/*.json. Edit this
# file, then regenerate; never edit the generated include.
#
# Matching follows the "semantics" of rules/destructive.json: per line, as grep
# reads a command, in the C locale so no host locale changes a decision, and
# with no process spawned. Bash 3.2 compatible.

# _gr_lines_of <text>
#   Sets _gr_text to <text> and _gr_lines to its lines. Empty lines are dropped:
#   the generator refuses any pattern that matches an empty line.
_gr_lines_of() {
  _gr_text=$1
  case $1 in
    *$'\n'*)
      local IFS=$'\n' noglob=''
      case $- in *f*) noglob=1 ;; esac
      set -f
      # shellcheck disable=SC2206  # splitting on newlines is the point
      _gr_lines=($1)
      [ -n "$noglob" ] || set +f
      ;;
    *) _gr_lines=("$1") ;;
  esac
}

# _gr_unquoted <text>
#   Sets _gr_unq to the plain text of <text>, for rules whose "input" is
#   "unquoted" (rules/destructive.json "semantics"): its ' and " characters
#   deleted, %HH escapes decoded (_gr_pct), and empty and . path segments
#   dropped (_gr_slashes). Each such rule's first pattern needs a gh in either
#   case (gen-guard-rules.py checks), so a text without a g or G leaves
#   _gr_unq empty instead. Bash 3.2 runs ${t//[x]/} in quadratic time, so
#   characters go by word splitting on them instead.
_gr_unquoted() {
  _gr_unq=''
  case $1 in *[Gg]*) ;; *) return 0 ;; esac
  _gr_split_join "$1" "'\"" ''
  _gr_pct "$_gr_joined"
  _gr_slashes "$_gr_joined"
  _gr_unq=$_gr_joined
}

# _gr_pct <text> — _gr_joined = <text> with each %HH (two hex digits) made the
#   character of that code when it is 1-127, and nothing otherwise.
_gr_pct() {
  _gr_joined=$1
  case $1 in *%[0-9A-Fa-f][0-9A-Fa-f]*) ;; *) return 0 ;; esac
  local IFS=% noglob='' i p v
  local -a parts
  case $- in *f*) noglob=1 ;; esac
  set -f
  # shellcheck disable=SC2206  # splitting on IFS is the point
  parts=($1)
  [ -n "$noglob" ] || set +f
  for ((i = 1; i < ${#parts[@]}; i++)); do
    p=${parts[i]}
    case $p in
      [0-9A-Fa-f][0-9A-Fa-f]*)
        v=$((16#${p:0:2}))
        p=${p:2}
        if [ "$v" -ge 1 ] && [ "$v" -le 127 ]; then
          printf -v v '%03o' "$v"
          printf -v v '%b' "\\0$v"
          p=$v$p
        fi
        ;;
      *) p=%$p ;;
    esac
    parts[i]=$p
  done
  IFS=''
  _gr_joined=${parts[*]+"${parts[*]}"}
  # A trailing % ends no piece: put it back.
  case $1 in *%) _gr_joined=$_gr_joined% ;; esac
}

# _gr_slashes <text> — _gr_joined = <text> split at every /, with the empty
#   and . pieces after the first dropped, joined with /.
_gr_slashes() {
  _gr_joined=$1
  case $1 in */*) ;; *) return 0 ;; esac
  local IFS=/ noglob='' p n=1 i
  local -a parts segs
  case $- in *f*) noglob=1 ;; esac
  set -f
  # shellcheck disable=SC2206  # splitting on IFS is the point
  parts=($1)
  [ -n "$noglob" ] || set +f
  segs[0]=${parts[0]-}
  # Bash 3.2 makes one word of "${parts[@]:1}" inside ${parts[@]+...}: index.
  for ((i = 1; i < ${#parts[@]}; i++)); do
    p=${parts[i]}
    case $p in ''|.) ;; *) segs[n]=$p; n=$((n + 1)) ;; esac
  done
  _gr_joined="${segs[*]}"
}

# _gr_split_join <text> <ifs> <glue>
#   Sets _gr_joined to <text> split on the <ifs> characters and joined with
#   <glue>: in linear time, where a pattern substitution is quadratic.
_gr_split_join() {
  local IFS=$2 noglob=''
  local -a parts
  case $- in *f*) noglob=1 ;; esac
  set -f
  # shellcheck disable=SC2206  # splitting on IFS is the point
  parts=($1)
  [ -n "$noglob" ] || set +f
  IFS=$3
  _gr_joined=${parts[*]+"${parts[*]}"}
}

# _gr_loose_of <text>
#   Sets _gr_loose, once per decision, to the loose text of <text> that a
#   rule's "loose" patterns read (rules/destructive.json "semantics"):
#   1. Split at every backslash. A piece after the first loses a leading
#      newline, or else a leading x and 1-2 hex digits, u and 1-4, U and 1-8,
#      or 1-3 octal digits, which become the character of that code when it is
#      1-127 and nothing otherwise. The pieces are joined.
#   1b. %HH escapes are decoded as in _gr_pct.
#   2. Split at every {. A piece after the first whose previous piece ends in
#      $ loses a leading # or !, then letters, digits and _, then one of
#      :- := :+ :? - = + ?. The pieces are joined.
#   3. Every ' " $ and } is deleted.
#   4. Spaces, tabs and newlines become single spaces, none at either end.
_gr_loose_of() {
  [ -z "$_gr_loose_done" ] || return 0
  # shellcheck disable=SC2141  # the backslash is the separator, not an escape
  local IFS=$'\\' noglob='' i p d v name
  local -a parts
  case $- in *f*) noglob=1 ;; esac
  set -f
  # shellcheck disable=SC2206  # splitting on IFS is the point
  parts=($1)
  # Only a backslash before a newline or an escape changes a piece.
  case $1 in *\\[$'\n'xuU0-7]*) i=1 ;; *) i=${#parts[@]} ;; esac
  for ((; i < ${#parts[@]}; i++)); do
    p=${parts[i]}
    if [ "${p:0:1}" = $'\n' ]; then
      parts[i]=${p:1}
    elif [[ ${p:0:9} =~ ^(x[0-9A-Fa-f]{1,2}|u[0-9A-Fa-f]{1,4}|U[0-9A-Fa-f]{1,8}|[0-7]{1,3}) ]]; then
      d=${BASH_REMATCH[1]}
      case $d in
        [xuU]*) v=$((16#${d:1})) ;;
        *) v=$((8#$d)) ;;
      esac
      p=${p:${#d}}
      if [ "$v" -ge 1 ] && [ "$v" -le 127 ]; then
        printf -v v '%03o' "$v"
        printf -v v '%b' "\\0$v"
        p=$v$p
      fi
      parts[i]=$p
    fi
  done
  IFS=''
  _gr_joined=${parts[*]+"${parts[*]}"}
  _gr_pct "$_gr_joined"
  IFS='{'
  # shellcheck disable=SC2206  # splitting on IFS is the point
  parts=($_gr_joined)
  [ -n "$noglob" ] || set +f
  for ((i = 1; i < ${#parts[@]}; i++)); do
    case ${parts[i - 1]} in *'$') ;; *) continue ;; esac
    p=${parts[i]#[#!]}
    name=${p%%[!A-Za-z0-9_]*}
    p=${p:${#name}}
    case $p in
      :[-=+?]*) p=${p:2} ;;
      [-=+?]*) p=${p:1} ;;
    esac
    parts[i]=$p
  done
  IFS=''
  _gr_split_join "${parts[*]+"${parts[*]}"}" "'\"\$}" ''
  _gr_split_join "$_gr_joined" $' \t\n' ' '
  _gr_loose=$_gr_joined _gr_loose_done=1
}

# _gr_loose_m <re> — succeeds when the loose text of the command being decided
# (_gr_cmd, set by the generated rule function) matches <re>.
_gr_loose_m() {
  _gr_loose_of "$_gr_cmd"
  [[ $_gr_loose =~ $1 ]]
}

# _gr_m <line-re> <text-re>
#   Succeeds when some line in _gr_lines matches <line-re>. <text-re> is the
#   same pattern with ^ and $ widened to line boundaries: one test against the
#   whole text rules out every line before the per-line loop runs.
_gr_m() {
  local line
  if [ "${#_gr_lines[@]}" -le 1 ]; then
    [[ ${_gr_lines[0]-} =~ $1 ]]
    return
  fi
  [[ $_gr_text =~ $2 ]] || return 1
  for line in "${_gr_lines[@]}"; do
    [[ $line =~ $1 ]] && return 0
  done
  return 1
}

# _gr_exempt <allowed> <prefixes> <boundaries> <identifier-re> <replacement> <refuse-short-flags>
#   A rule's `exempt` step (rules/destructive.json "semantics"): rewrites
#   _gr_lines in place. Each line is cut into simple commands at every
#   <boundaries> character. <allowed> lists, comma-separated, the word
#   sequences an exempt simple command starts with, optionally after one
#   <prefixes> word. Unless every non-empty simple command is exempt, nothing
#   is rewritten; nor if one has a <refuse-short-flags> word, or an identifier
#   attached by = to a flag or right after a --flag. Otherwise identifiers
#   (group 1 of <identifier-re> is the boundary character, group 2 the
#   identifier) are rewritten to group 1 plus <replacement>. Commands without
#   an <allowed> first word skip the walk.
_gr_exempt() {
  local allowed=$1 prefixes=" $2 " bounds=$3 re=$4 repl=$5 refuse_short=$6
  local n line out seg c i entry found=0 refused=0
  local -a saved
  local IFS=,
  for entry in $allowed; do
    case $_gr_text in *"${entry%% *}"*) found=1 ;; esac
  done
  IFS=$' \t\n'
  [ "$found" = 1 ] || return 0
  saved=(${_gr_lines[@]+"${_gr_lines[@]}"})
  for ((n = 0; n < ${#_gr_lines[@]}; n++)); do
    line=${_gr_lines[n]}
    out='' seg=''
    for ((i = 0; i < ${#line}; i++)); do
      c=${line:i:1}
      case $bounds in
        *"$c"*) _gr_exempt_segment; out=$out$seg$c; seg='' ;;
        *) seg=$seg$c ;;
      esac
      [ "$refused" = 0 ] || break
    done
    _gr_exempt_segment
    _gr_lines[n]=$out$seg
    [ "$refused" = 0 ] || break
  done
  [ "$refused" = 0 ] || _gr_lines=(${saved[@]+"${saved[@]}"})
  _gr_text=''
  for line in ${_gr_lines[@]+"${_gr_lines[@]}"}; do
    _gr_text=${_gr_text:+$_gr_text$'\n'}$line
  done
}

# For _gr_exempt: sets refused=1 unless $seg is empty or an <allowed> simple
# command without a refused flag, whose identifiers it rewrites.
_gr_exempt_segment() {
  local words kept='' m pre w f k=0 entry joined prev='' ok=0 noglob=''
  local IFS=$' \t\v\f\r'
  case $- in *f*) noglob=1 ;; esac
  set -f
  # shellcheck disable=SC2206  # word splitting on blanks is the point
  words=($seg)
  [ -n "$noglob" ] || set +f
  [ "${#words[@]}" -gt 0 ] || return 0
  case $prefixes in *" ${words[0]} "*) k=1 ;; esac
  joined=" ${words[*]:k} "
  IFS=,
  for entry in $allowed; do
    case $joined in " $entry "*) ok=1 ;; esac
  done
  IFS=$' \t\v\f\r'
  [ "$ok" = 1 ] || { refused=1; return 0; }
  for w in "${words[@]:k+1}"; do
    for f in $refuse_short; do
      # A refused short flag refuses alone or with its value attached.
      if [[ $w == "$f"* ]]; then refused=1; return 0; fi
    done
    # An identifier given to a flag, as --flag=ID, -x=ID or --flag ID, could
    # name a file the flag reads.
    if [[ $w == -*=* && " ${w#*=}" =~ $re ]]; then refused=1; return 0; fi
    if [[ $prev == --?* && $prev != *=* && " $w" =~ $re ]]; then refused=1; return 0; fi
    prev=$w
  done
  m=" $seg"
  while [[ $m =~ $re ]]; do
    pre=${m%%"${BASH_REMATCH[0]}"*}
    kept=$kept$pre${BASH_REMATCH[1]}$repl
    m=${m#*"${BASH_REMATCH[0]}"}
  done
  seg=$kept$m
  seg=${seg# }
}

# _gr_icase <0|1> — ASCII case folding for the patterns that follow.
_gr_icase() {
  if [ "$1" = 1 ]; then shopt -s nocasematch; else shopt -u nocasematch; fi
}

# _gr_with_rules <function> <args>...
#   Runs a generated rule function in the C locale, with its own line state,
#   and restores the caller's LC_ALL (set-vs-unset), nocasematch and noglob
#   settings afterwards. Avoids `local LC_ALL=C` and skips resetting LC_ALL to
#   unset/empty inside a forked subshell when LANG is also unset/empty (which
#   triggers macOS setlocale(LC_ALL, "") post-fork crashes in Bash 5.3).
_gr_with_rules() {
  local _gr_text='' _gr_cmd='' _gr_unq='' _gr_joined='' _gr_loose='' _gr_loose_done='' nocase=0 noglob=0 rc
  local _gr_lc_changed=0 _gr_lc_set=${LC_ALL+x} _gr_lc_old=${LC_ALL-}
  local -a _gr_lines
  case $- in *f*) noglob=1 ;; esac
  shopt -q nocasematch && nocase=1
  if [ "$_gr_lc_old" != C ] && [ "$_gr_lc_old" != POSIX ]; then
    LC_ALL=C
    _gr_lc_changed=1
  fi
  "$@"
  rc=$?
  _gr_icase "$nocase"
  if [ "$noglob" = 1 ]; then set -f; else set +f; fi
  if [ "$_gr_lc_changed" = 1 ]; then
    if [ -n "$_gr_lc_old" ]; then
      LC_ALL=$_gr_lc_old
    elif [ -n "${LANG-}" ] || [ "${BASH_SUBSHELL:-0}" -eq 0 ]; then
      if [ "$_gr_lc_set" = x ]; then LC_ALL=''; else unset LC_ALL; fi
    fi
  fi
  return "$rc"
}

# _gr_json_str <string>
#   Sets GR_JSON to <string> as a JSON string literal, escaped as jq escapes it,
#   so a decision document reads byte for byte as when jq printed it.
_gr_json_str() {
  local s=$1 out='' c i
  case $s in
    *\\*|*\"*)
      # Dense quote/backslash substitutions are quadratic in Bash 3.2: bound each
      # pass to 256-character slices, then join once without a here-string.
      if [ "${#s}" -gt 256 ]; then
        local chunk offset=0 len=${#s} count=0 IFS=''
        local -a pieces=()
        while [ "$offset" -lt "$len" ]; do
          chunk=${s:offset:256}
          chunk=${chunk//\\/\\\\}
          chunk=${chunk//\"/\\\"}
          pieces[count]=$chunk
          count=$((count + 1))
          offset=$((offset + 256))
        done
        s=${pieces[*]+"${pieces[*]}"}
      else
        s=${s//\\/\\\\}
        s=${s//\"/\\\"}
      fi ;;
  esac
  case $s in
    *[$'\001\002\003\004\005\006\007\010\011\012\013\014\015\016\017\020\021\022\023\024\025\026\027\030\031\032\033\034\035\036\037\177']*)
      for ((i = 0; i < ${#s}; i++)); do
        c=${s:i:1}
        case $c in
          $'\b') out="$out\\b" ;;
          $'\t') out="$out\\t" ;;
          $'\n') out="$out\\n" ;;
          $'\f') out="$out\\f" ;;
          $'\r') out="$out\\r" ;;
          [$'\001\002\003\004\005\006\007\010\011\012\013\014\015\016\017\020\021\022\023\024\025\026\027\030\031\032\033\034\035\036\037\177']) printf -v c '\\u%04x' "'$c"; out="$out$c" ;;
          *) out="$out$c" ;;
        esac
      done
      s=$out
      ;;
  esac
  GR_JSON="\"$s\""
}

# jq definitions that reproduce what `jq -r FILTER` prints: strings raw, other
# values as jq's indented JSON. action-normalize.sh carries the same helpers as
# ta_*; guard-rules-runtime.bats pins both copies to jq -r itself.
# shellcheck disable=SC2016  # jq source, not shell
_GR_JQ_LIB='
def gr_pp($i):
  if type == "array" then
    if length == 0 then "[]"
    else "[\n" + (map($i + "  " + gr_pp($i + "  ")) | join(",\n")) + "\n" + $i + "]" end
  elif type == "object" then
    if length == 0 then "{}"
    else "{\n" + (to_entries | map($i + "  " + (.key | tojson) + ": " + (.value | gr_pp($i + "  "))) | join(",\n")) + "\n" + $i + "}" end
  else tojson end;
def gr_out: if type == "string" then . else gr_pp("") end;
def gr_field(f): try ("V" + ([f | gr_out + "\n"] | add // "")) catch "E";
'

# _gr_jq_fields <json> <filter>...
#   One jq run in place of one `jq -r '<filter>'` call per filter. Sets
#   GR_FV[i] to what call i would have printed, less the trailing newlines
#   command substitution strips, and GR_FE[i] to 1 when call i would have
#   exited non-zero. jq reads documents one at a time: a filter error on one
#   document prints nothing for it and processing goes on, the exit status is
#   that of the last document, and invalid JSON stops the run with an error.
#   A multi-document or truncated stream reads here as it did there.
_gr_jq_fields() {
  local json=$1 prog='' tok rc=0 i=0 n
  shift
  n=$#
  for tok in "$@"; do prog="$prog${prog:+, }gr_field($tok)"; done
  GR_FV=() GR_FE=()
  while [ "$i" -lt "$n" ]; do
    GR_FV[i]=
    GR_FE[i]=0
    i=$((i + 1))
  done
  i=0
  while IFS= read -r -d '' tok; do
    case $tok in
      E) GR_FE[i]=1 ;;
      V*) GR_FE[i]=0; GR_FV[i]=${GR_FV[i]}${tok#V} ;;
      R*) rc=${tok#R}; break ;;
    esac
    i=$(( (i + 1) % n ))
  done < <(printf '%s' "$json" |
    jq -j "$_GR_JQ_LIB [$prog] | map(split(\"\\u0000\") | join(\"\") + \"\\u0000\") | add"
    printf '\0R%s\0' "$?")
  i=0
  while [ "$i" -lt "$n" ]; do
    [ "$rc" = 0 ] || GR_FE[i]=1
    while [[ ${GR_FV[i]} == *$'\n' ]]; do GR_FV[i]=${GR_FV[i]%$'\n'}; done
    i=$((i + 1))
  done
}

# _gr_now — GR_NOW = epoch seconds, without a date process where bash has them.
# Only bash 5 has the EPOCHSECONDS clock, which ignores assignment; before that
# it is an ordinary variable the environment can set, so it is never read.
_gr_now() {
  GR_NOW=''
  [ "${BASH_VERSINFO[0]}" -lt 5 ] || GR_NOW=${EPOCHSECONDS:-}
  case $GR_NOW in
    ''|*[!0-9]*) GR_NOW=$(date +%s 2>/dev/null) ;;
  esac
}

# Reread override records (decision 3, option c). `trellis reread override
# --session <id> --reason <why>` writes $TRELLIS_HOME/state/reread-overrides/<key>
# as one line "<expires>\t<created>\t<reason>"; <key> is _se_state_key of the
# session. The record is honoured only while unexpired and never for longer
# than GR_REREAD_OVERRIDE_TTL from now, so a hand-written far-future expiry
# buys nothing. The native evaluator (read_state.rs) applies the same reading.
GR_REREAD_OVERRIDE_TTL=600

# _gr_trellis_home — GR_TRELLIS_HOME = $TRELLIS_HOME, else $HOME/.trellis, else empty.
_gr_trellis_home() {
  GR_TRELLIS_HOME=${TRELLIS_HOME:-}
  [ -n "$GR_TRELLIS_HOME" ] || { [ -z "${HOME:-}" ] || GR_TRELLIS_HOME=${HOME%/}/.trellis; }
}

# _gr_reread_override_active <state-key> — succeeds when an unexpired override
# record exists for that key. The record must be exactly the CLI's one row:
# "<expires>\t<created>\t<reason>\n", decimal fields without leading zeros,
# expires = created + GR_REREAD_OVERRIDE_TTL, a nonempty reason of at most 2000
# bytes without control characters, and nothing after the row. Any doubt
# (missing, symlinked, malformed, extra data, expired, over-long) is "no
# override": the guard then runs as usual. read_state.rs applies the same rules.
_gr_reread_override_active() {
  local key=$1 file line extra="" expires created reason rest field byte_count byte_discard
  case $key in ''|*[!0123456789abcdef]*) return 1 ;; esac
  [ "${#key}" -eq 16 ] || return 1
  _gr_trellis_home
  [ -n "$GR_TRELLIS_HOME" ] || return 1
  file=$GR_TRELLIS_HOME/state/reread-overrides/$key
  [ -f "$file" ] && [ ! -L "$file" ] || return 1
  { IFS= read -r line && ! IFS= read -r extra; } < "$file" 2>/dev/null || return 1
  # printf's %n counts output bytes, even in a multibyte caller locale.
  printf -v byte_discard '%s%n' "$line" byte_count
  [ -z "$extra" ] && [ "$byte_count" -le 4095 ] || return 1
  case $line in *$'\t'*$'\t'*) ;; *) return 1 ;; esac
  expires=${line%%$'\t'*} rest=${line#*$'\t'}
  created=${rest%%$'\t'*} reason=${rest#*$'\t'}
  for field in "$expires" "$created"; do
    case $field in ''|0*|*[!0123456789]*) return 1 ;; esac
    [ "${#field}" -le 12 ] || return 1
  done
  case $reason in ''|*[$'\001\002\003\004\005\006\007\010\011\012\013\014\015\016\017\020\021\022\023\024\025\026\027\030\031\032\033\034\035\036\037\177']*) return 1 ;; esac
  printf -v byte_discard '%s%n' "$reason" byte_count
  [ "$byte_count" -le 2000 ] || return 1
  [ $((created + GR_REREAD_OVERRIDE_TTL)) -eq "$expires" ] || return 1
  _gr_now
  case $GR_NOW in ''|*[!0123456789]*) return 1 ;; esac
  [ "$expires" -gt "$GR_NOW" ] && [ $((expires - GR_NOW)) -le "$GR_REREAD_OVERRIDE_TTL" ]
}

# _gr_reread_override_path <normalized-path> — succeeds when the path is an
# override record or its directory: only the CLI writes overrides.
_gr_reread_override_path() {
  _gr_guarded_state_path "$1" reread-overrides
}

# _gr_gate_verdict_path <normalized-path> — succeeds when the path is in the
# process-gate verdict store ($TRELLIS_HOME/state/gate-verdicts): only the gate
# writes verdicts, their execution logs and the reuse kill switch.
_gr_gate_verdict_path() {
  _gr_guarded_state_path "$1" gate-verdicts
}

# _gr_resolve_for_write <absolute-path> — prints the path a write would reach:
# every symlink component resolved by its target text (relative to the link's
# directory), a dangling one included, and "." and ".." applied to the resolved
# prefix. Builtins only, so an ordinary path forks nothing (readlink runs once
# per link). Status 1 after 40 links (a loop) or when a link or a directory on
# the way cannot be read. Mirrors resolve_for_write in read_state.rs.
_gr_resolve_for_write() {
  local rest=${1#/} out='' comp link hops=0
  while [ -n "$rest" ]; do
    comp=${rest%%/*}
    if [ "$comp" = "$rest" ]; then rest=''; else rest=${rest#*/}; fi
    case $comp in
      ''|.) continue ;;
      ..) out=${out%/*}; continue ;;
    esac
    if [ -d "${out:-/}" ] && [ ! -x "${out:-/}" ]; then return 1; fi
    if [ -L "$out/$comp" ]; then
      hops=$((hops + 1))
      [ "$hops" -le 40 ] || return 1
      link=$(readlink -- "$out/$comp") && [ -n "$link" ] || return 1
      case $link in /*) out='' ;; esac
      link=${link#/}
      rest=$link${rest:+/$rest}
    else
      out=$out/$comp
    fi
  done
  printf '%s' "${out:-/}"
}

# _gr_guarded_state_path <normalized-path> <directory> — succeeds when the path
# names <directory> under a state directory, or a file in it, in any letter
# case (macOS volumes usually fold case); also as the path a write would reach
# (_gr_resolve_for_write), so a symlinked parent or a dangling symlink into the
# store reaches the same answer; and
# when it is another name — a hard link, or a symlink — for a file in
# $GR_TRELLIS_HOME/state/<directory>, whatever its spelling. Mirrors
# is_guarded_state_path and guarded_inode in read_state.rs and
# isGuardedStatePath and guardedInode in the Pi extension.
_gr_guarded_state_path() {
  local path=$1 dir=$2 real store file
  _gr_guarded_state_named "$path" "$dir" && return 0
  real=$(_gr_resolve_for_write "$path") && _gr_guarded_state_named "$real" "$dir" && return 0
  [ -f "$path" ] || return 1
  _gr_trellis_home
  store=$GR_TRELLIS_HOME/state/$dir
  [ -n "$GR_TRELLIS_HOME" ] && [ -d "$store" ] || return 1
  # Only a symlink or a file with more than one link can be another name, so an
  # ordinary edit never walks the store.
  if [ ! -L "$path" ]; then
    [ -n "$(find "$path" -prune -links +1 -print 2>/dev/null)" ] || return 1
  fi
  while IFS= read -r file; do
    [ "$path" -ef "$file" ] && return 0
  done < <(find "$store" -type f 2>/dev/null)
  return 1
}

_gr_guarded_state_named() {
  local folded=0 rc=1
  shopt -q nocasematch && folded=1 || shopt -s nocasematch
  case $1 in
    */state/"$2"|*/state/"$2"/*) rc=0 ;;
  esac
  [ "$folded" -eq 1 ] || shopt -u nocasematch
  return "$rc"
}
