#!/usr/bin/env bash
# guard-rules.sh — GENERATED from core-rules/hooks/rules/*.json and
# scripts/lib/guard-rules-runtime.bash by scripts/gen-guard-rules.py.
# Do not edit. Change the JSON or the runtime, then run
#   python3 -I scripts/gen-guard-rules.py --write
# and commit the result; --check (guard-rules.bats) fails on drift.
#
# Sourced by block-destructive.sh, reread-guard.sh and track-read.sh in both
# hook trees. Sourcing defines functions and constants only.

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

# Build the gh-* view only. Scan shell headers, never the contents of a
# literal here-document. Queue redirects in order and require exact end lines.
# On unsupported syntax keep the original text for the conservative rules.
_gr_gh_heredocs() {
  local token=$'^([^<\'"\\\\#`]+|\'[^\']*\'|"([^"\\\\]|\\\\.)*"|\\\\.|<<<|"\\$\\()'
  local redirect=$'^<<(-?)[ \t]*(([A-Za-z0-9_.-]|\'[^\']*\'|"[^"\\\\]*"|\\\\.)+)([ \t;&|()<>]|$)'
  local line rest part word end q compare result='' head=0 count=0 i last
  local -a ends tabs literal
  # Once the last redirect is consumed, copy trailing shell syntax verbatim
  # (it can, for instance, close a quoted command substitution).
  for ((last = ${#_gr_lines[@]} - 1; last >= 0; last--)); do
    if [[ ${_gr_lines[last]} == *'<<'* ]]; then break; fi
  done
  for ((i = 0; i < ${#_gr_lines[@]}; i++)); do
    line=${_gr_lines[i]}
    if [ "$head" -lt "$count" ]; then
      # Quoting in an expanding body cannot hide command substitutions.
      if [ "${literal[head]}" = 0 ]; then
        case $line in *'$('*|*'`'*|*\\) return 1 ;; esac
      fi
      compare=$line
      if [ "${tabs[head]}" = - ]; then compare=${line#"${line%%[!$'\t']*}"}; fi
      if [ "$compare" = "${ends[head]}" ]; then
        head=$((head + 1))
        # Preserve the command boundary even after loose whitespace folding.
        result+=$';\n'
      fi
      continue
    fi
    rest=$line
    while [ "$i" -le "$last" ] && [ -n "$rest" ]; do
      if [[ $rest =~ $token ]]; then
        part=${BASH_REMATCH[0]}
        case $part in *'(('*|*'[['*) return 1 ;; esac
      elif [[ $rest == '<<'* ]]; then
        [[ $rest =~ $redirect ]] || return 1
        part=${BASH_REMATCH[0]} word=${BASH_REMATCH[2]}
        tabs[count]=${BASH_REMATCH[1]}
        part=${part%"${BASH_REMATCH[4]}"}
        # Quote removal for single, double, escaped and mixed delimiters.
        end=''
        while [ -n "$word" ]; do
          case $word in
            [\'\"]*) q=${word:0:1}; word=${word:1}; end+=${word%%"$q"*}; word=${word#*"$q"} ;;
            *) if [[ $word == \\* ]]; then word=${word:1}; fi
               end+=${word:0:1}; word=${word:1} ;;
          esac
        done
        # _gr_lines omits empty lines, so an empty terminator is ambiguous.
        [ -n "$end" ] || return 1
        literal[count]=1
        if [ "$end" = "${BASH_REMATCH[2]}" ]; then literal[count]=0; fi
        ends[count]=$end
        count=$((count + 1))
        rest=${rest:${#part}}
        result+='<<_'
        continue
      elif [[ $rest == '<'* ]]; then
        part='<'
      elif [[ $rest == '#'* ]]; then
        break
      else
        # Unclosed quotes or continuations can move the start of the body.
        return 1
      fi
      result+=$part
      rest=${rest:${#part}}
    done
    result+=$rest$'\n'
  done
  [ "$head" -eq "$count" ] || return 1
  _gr_cmd=${result%$'\n'}
}

# Classify a wrapper option using known arities. Any unknown option or
# uncertain syntax falls back to the raw original command (`mode=raw`).
_gr_gh_wrapper_opt() {
  local decoded=$1 flags0='' flags1='' k ch
  if [ "$decoded" = '--' ]; then
    segment+=$word
    if [ "$wrap_pos" -gt 0 ]; then
      mode=wrapper_pos
    elif [ "$wrap" = env ] || [ "$wrap" = sudo ]; then
      mode=wrapper_assign
    else
      mode='head'
      wrap=''
    fi
    return 0
  fi
  if [ "$decoded" = '-' ]; then
    if [ "$wrap" = env ]; then
      segment+=$word
    else
      mode=raw
    fi
    return 0
  fi
  case $decoded in
    --*)
      case $wrap:$decoded in
        env:--ignore-environment|env:--null|env:--debug|env:--list-signal-handling|\
        env:--default-signal|env:--ignore-signal|env:--block-signal|\
        env:--default-signal=*|env:--ignore-signal=*|env:--block-signal=*|\
        env:--unset=*|env:--chdir=*|env:--argv0=*|\
        sudo:--askpass|sudo:--background|sudo:--preserve-env|sudo:--preserve-env=*|\
        sudo:--set-home|sudo:--non-interactive|sudo:--preserve-groups|\
        sudo:--close-from=*|sudo:--chdir=*|sudo:--group=*|sudo:--host=*|\
        sudo:--prompt=*|sudo:--chroot=*|sudo:--role=*|sudo:--command-timeout=*|\
        sudo:--type=*|sudo:--other-user=*|sudo:--user=*|\
        xargs:--null|xargs:--interactive|xargs:--no-run-if-empty|xargs:--verbose|\
        xargs:--exit|xargs:--open-tty|xargs:--arg-file=*|xargs:--delimiter=*|\
        xargs:--eof=*|xargs:--replace=*|xargs:--max-lines=*|xargs:--max-args=*|\
        xargs:--max-procs=*|xargs:--max-chars=*|xargs:--process-slot-var=*|\
        timeout:--foreground|timeout:--preserve-status|timeout:--verbose|\
        timeout:--kill-after=*|timeout:--signal=*|\
        nice:--adjustment=*|\
        stdbuf:--input=*|stdbuf:--output=*|stdbuf:--error=*|\
        setsid:--ctty|setsid:--fork|setsid:--wait|\
        ionice:--ignore|ionice:--class=*|ionice:--classdata=*|ionice:--pid=*|\
        ionice:--pgid=*|ionice:--uid=*|\
        chrt:--all-tasks|chrt:--batch|chrt:--deadline|chrt:--fifo|chrt:--idle|\
        chrt:--other|chrt:--rr|chrt:--reset-on-fork|chrt:--sched-runtime=*|\
        chrt:--sched-period=*|chrt:--sched-deadline=*)
          segment+=$word
          return 0 ;;
        env:--unset|env:--chdir|env:--argv0|\
        sudo:--close-from|sudo:--chdir|sudo:--group|sudo:--host|sudo:--prompt|\
        sudo:--chroot|sudo:--role|sudo:--command-timeout|sudo:--type|\
        sudo:--other-user|sudo:--user|\
        xargs:--arg-file|xargs:--delimiter|xargs:--max-args|xargs:--max-procs|\
        xargs:--max-chars|xargs:--process-slot-var|\
        timeout:--kill-after|timeout:--signal|\
        nice:--adjustment|\
        stdbuf:--input|stdbuf:--output|stdbuf:--error|\
        ionice:--class|ionice:--classdata|ionice:--pid|ionice:--pgid|ionice:--uid|\
        chrt:--sched-runtime|chrt:--sched-period|chrt:--sched-deadline)
          segment+=$word
          mode=wrapper_arg
          return 0 ;;
        nice:--*)
          case ${decoded#--} in
            ''|*[!0-9]*) mode=raw ;;
            *) segment+=$word ;;
          esac
          return 0 ;;
        *)
          mode=raw
          return 0 ;;
      esac ;;
  esac
  if [ "$wrap" = nice ]; then
    case ${decoded#-} in
      ''|*[!0-9]*) ;;
      *) segment+=$word; return 0 ;;
    esac
  fi
  case $wrap in
    env) flags0=i0v flags1=uCPa ;;
    sudo) flags0=AbEHKknPv flags1=CDghpRrTtUu ;;
    command) flags0=pvV flags1='' ;;
    exec) flags0=cl flags1=a ;;
    nohup) flags0='' flags1='' ;;
    time) flags0=plhavq flags1=fo ;;
    nice) flags0='' flags1=n ;;
    builtin) flags0='' flags1='' ;;
    xargs) flags0=0oprtx flags1=adEIJLnPRSs ;;
    timeout) flags0=fv flags1=ks ;;
    stdbuf) flags0='' flags1=ioe ;;
    setsid) flags0=cfw flags1='' ;;
    ionice) flags0=t flags1=cnpPu ;;
    chrt) flags0=abdfiorR flags1=TPD ;;
    *) mode=raw; return 0 ;;
  esac
  for ((k = 1; k < ${#decoded}; k++)); do
    ch=${decoded:k:1}
    case $flags0 in
      *"$ch"*) continue ;;
    esac
    case $flags1 in
      *"$ch"*)
        segment+=$word
        if [ $((k + 1)) -eq "${#decoded}" ]; then
          mode=wrapper_arg
        fi
        return 0 ;;
    esac
    mode=raw
    return 0
  done
  segment+=$word
}

# Classify a word only while looking for the executable. Keep prefixes that
# the policy checks (e.g. GH_EDITOR= and xargs), without treating assignment
# values, wrapper operands or ordinary arguments as additional commands. Any
# shell, meta-executor or uncertain wrapper syntax falls back to the raw
# original command (`mode=raw`).
_gr_gh_word() {
  local raw_word decoded name redirect='^([0-9]*[<>]|&>)' assignment='^[A-Za-z_][A-Za-z0-9_]*='
  if [ "$in_find" = 1 ] && [ "$mode" != find ] && [ "$mode" != redir_op ]; then
    decoded=$word
    case $decoded in
      *[\'\"\\\$]*) _gr_loose_done=''; _gr_loose_of "$decoded"; decoded=$_gr_loose ;;
    esac
    if [ "$decoded" = ';' ] || [ "$decoded" = '+' ]; then
      if [ "$wrap_xargs" = 2 ]; then
        mode=raw
        return 0
      fi
      if [ "$mode" = gh ] || [ "$mode" = gh_raw ]; then
        segment+=$word
        result+=$segment
      fi
      segment=''
      mode=find wrap='' wrap_pos=0 wrap_xargs=0 find_prev_opt=0
      return 0
    fi
  fi
  case $mode in
    skip) return 0 ;;
    gh) segment+=${word//[Gg][Hh]/__}; return 0 ;;
    gh_raw) segment+=$word; return 0 ;;
    redir_op) mode=$prev_mode; return 0 ;;
    find)
      decoded=$word
      case $decoded in
        *[\'\"\\\$]*) _gr_loose_done=''; _gr_loose_of "$decoded"; decoded=$_gr_loose ;;
      esac
      case $decoded in
        -exec|-execdir|-ok|-okdir)
          if [ "$find_prev_opt" = 1 ]; then
            mode=raw
          else
            mode=head wrap='' wrap_pos=0 find_prev_opt=0
          fi ;;
        -a|-and|-o|-or|-not|-print|-print0|-ls|-delete|-prune|-depth|-d|-xdev|-mount|\
        -empty|-true|-false|-quit|-daystart|-follow|-warn|-nowarn|\
        -ignore_readdir_race|-noignore_readdir_race|-H|-L|-P|-E|-X|-s|-x)
          find_prev_opt=0 ;;
        -*)
          find_prev_opt=1 ;;
        *)
          find_prev_opt=0 ;;
      esac
      return 0 ;;
  esac
  if [[ $word =~ $redirect ]]; then
    segment+='>_'
    case $word in *[\<\>\&\|]) prev_mode=$mode; mode=redir_op ;; esac
    return 0
  fi
  if [ "$mode" = wrapper_arg ]; then
    segment+=$word
    mode=wrapper
    return 0
  fi
  if [ "$mode" = wrapper_pos ]; then
    segment+=$word
    wrap_pos=$((wrap_pos - 1))
    if [ "$wrap_pos" -le 0 ]; then
      mode=head wrap='' wrap_pos=0
    fi
    return 0
  fi
  if [ "$mode" = head ] && [[ $word =~ $assignment ]]; then
    segment+=${word%%=*}=_
    return 0
  fi
  raw_word=${word%%[<>]*}
  if [ "$mode" = wrapper ] || [ "$mode" = wrapper_assign ]; then
    case $raw_word in *'$'*) mode=raw; return 0 ;; esac
  fi
  decoded=$raw_word
  case $decoded in
    *[\'\"\\\$]*) _gr_loose_done=''; _gr_loose_of "$decoded"; decoded=$_gr_loose ;;
  esac
  if [ -z "$decoded" ]; then
    mode=raw
    return 0
  fi
  if [ "$mode" = wrapper ]; then
    case $decoded in
      -*) _gr_gh_wrapper_opt "$decoded"; return 0 ;;
    esac
    if [ "$wrap" = env ] || [ "$wrap" = sudo ]; then
      if [[ $decoded =~ $assignment ]]; then
        segment+=${decoded%%=*}=_
        return 0
      fi
      case $decoded in
        *=*) mode=raw; return 0 ;;
      esac
    fi
    if [ "$wrap_pos" -gt 0 ]; then
      segment+=$word
      wrap_pos=$((wrap_pos - 1))
      if [ "$wrap_pos" -le 0 ]; then
        mode=head wrap='' wrap_pos=0
      fi
      return 0
    fi
    mode=head wrap=''
  elif [ "$mode" = wrapper_assign ]; then
    if [[ $decoded =~ $assignment ]]; then
      segment+=${decoded%%=*}=_
      return 0
    fi
    case $decoded in
      *=*) mode=raw; return 0 ;;
    esac
    mode=head wrap=''
  fi
  if [ "$in_find" = 1 ]; then
    case $decoded in
      -exec|-execdir|-ok|-okdir) mode=raw; return 0 ;;
    esac
  fi
  name=${decoded##*/}
  if [ -z "$name" ]; then
    mode=raw
    return 0
  fi
  case $name in
    '{'|if|then|elif|else|while|until|do|'!')
      mode=head wrap='' wrap_pos=0 wrap_xargs=0; segment+=$word ;;
    find)
      if [ "$wrap_xargs" -ge 1 ]; then
        mode=raw
      else
        mode=find wrap='' wrap_pos=0 in_find=1 find_prev_opt=0
      fi ;;
    sh|bash|zsh|dash|ksh|ash|csh|tcsh|fish|mksh|pdksh|posh|eval|source|'.'|alias|function|trap|parallel|coproc)
      mode=raw ;;
    [Gg][Hh])
      mode=gh wrap='' wrap_pos=0 wrap_xargs=0; segment+=$word ;;
    *[\*\?\[\{]*)
      if [ "$wrap_xargs" -ge 1 ]; then
        mode=raw
      else
        mode=gh_raw wrap='' wrap_pos=0 wrap_xargs=0; segment+=$word
      fi ;;
    xargs)
      if [ "$had_heredoc" = 1 ]; then
        mode=raw
      else
        if [ "$wrap_xargs" -ge 1 ]; then wrap_xargs=2; else wrap_xargs=1; fi
        mode=wrapper wrap=xargs wrap_pos=0; segment+=$word
      fi ;;
    timeout|chrt)
      if [ "$wrap_xargs" -ge 1 ]; then wrap_xargs=2; fi
      mode=wrapper wrap=$name wrap_pos=1; segment+=$word ;;
    env|sudo|command|exec|nohup|time|nice|builtin|stdbuf|setsid|ionice)
      if [ "$wrap_xargs" -ge 1 ]; then wrap_xargs=2; fi
      mode=wrapper wrap=$name wrap_pos=0; segment+=$word ;;
    *)
      case $raw_word in
        *'$'*) mode=raw ;;
        *) mode=skip wrap='' wrap_pos=0 wrap_xargs=0 ;;
      esac ;;
  esac
}

# Project only executable gh commands, retaining operators so compound writes
# still fail the one-command rule. Quoted separators are ordinary word data.
_gr_gh_input() {
  local plain=$'^([<>]&[0-9-]*|&>>?|>\\||([^\'"\\\\`$;&|()<># \t\n]+|\'[^\'$]*\'|"[^"\\\\`$]*")+|[<>]|\'[^\']*\'|\\\\.|[ \t]+)'
  local quoted=$'^([^"\\\\`$]+|\\\\.)'
  local orig=$_gr_cmd had_heredoc=0
  local rest token re word='' segment='' result='' mode=head prev_mode=head
  local wrap='' wrap_pos=0 wrap_xargs=0 in_find=0 find_prev_opt=0
  local dq=0 stack='' op frame kind _gr_loose_done='' _gr_loose=''
  if [[ $_gr_cmd == *'<<'*$'\n'* ]]; then
    _gr_gh_heredocs || { _gr_cmd=$orig; _gr_lines_of "$_gr_cmd"; return 0; }
    had_heredoc=1
  fi
  rest=$_gr_cmd
  while :; do
    re=$plain
    if [ "$dq" = 1 ]; then re=$quoted; fi
    if [[ $rest =~ $re ]]; then
      token=${BASH_REMATCH[0]}
    else
      token=${rest:0:1}
    fi
    rest=${rest:${#token}}
    op=''
    case $token in
      '"') dq=$((1 - dq)) ;;
      # A single-quoted token includes both quotes. Inside double quotes,
      # the closing quote is still in rest. Keep opening $' and $" intact.
      \'*'$'\') token=${token%??}"_'" ;;
      '$') if [[ $rest == '('* ]]; then op='$('; rest=${rest:1}
           elif [[ $dq == 1 && $rest == '"'* ]]; then token=_
           fi ;;
      '`') op=$token ;;
      '') op=end ;;
      *) if [ "$dq" = 0 ]; then
           case $token in
             '#') if [ -z "$word" ]; then rest=${rest#"${rest%%$'\n'*}"}; op='#'; fi ;;
             [\;\&\|\(\)]|$'\n'|[[:blank:]]*) op=$token ;;
             \') _gr_cmd=$orig; _gr_lines_of "$_gr_cmd"; return 0 ;;
           esac
         fi ;;
    esac
    if [ -z "$op" ]; then word+=$token; continue; fi

    if [ -n "$word" ]; then
      _gr_gh_word
      word=''
      if [ "$mode" = raw ]; then
        _gr_cmd=$orig
        _gr_lines_of "$_gr_cmd"
        return 0
      fi
    fi
    case $op in
      [[:blank:]]*) if [ "$mode" != skip ] && [ "$mode" != find ]; then segment+=$op; fi; continue ;;
    esac
    if { [ "$op" = '$(' ] || { [ "$op" = '`' ] && [[ $stack != b* ]]; }; } &&
       { [ "$mode" = wrapper ] || [ "$mode" = wrapper_arg ] || [ "$mode" = wrapper_pos ] || [ "$mode" = wrapper_assign ]; }; then
      _gr_cmd=$orig
      _gr_lines_of "$_gr_cmd"
      return 0
    fi
    if [ "$wrap_xargs" = 2 ]; then
      _gr_cmd=$orig
      _gr_lines_of "$_gr_cmd"
      return 0
    fi
    if [ "$in_find" = 1 ] &&
       { [ "$mode" = head ] || [ "$mode" = wrapper ] || [ "$mode" = wrapper_arg ] || [ "$mode" = wrapper_pos ] || [ "$mode" = wrapper_assign ]; }; then
      _gr_cmd=$orig
      _gr_lines_of "$_gr_cmd"
      return 0
    fi
    if [ "$mode" = gh ] || [ "$mode" = gh_raw ]; then result+=$segment; fi
    segment=''
    # On return from a substitution resume the containing command's arguments;
    # closing a bare (...) group (such as f() { ...; }) resets to command head.
    case $op in
      end)
        if [ "$dq" = 1 ]; then
          _gr_cmd=$orig
          _gr_lines_of "$_gr_cmd"
          return 0
        fi
        break ;;
      '$(')
        stack="s$dq$mode,$prev_mode,$wrap,$wrap_pos,$wrap_xargs,$in_find,$find_prev_opt;$stack"
        dq=0 mode=head prev_mode=head wrap='' wrap_pos=0 wrap_xargs=0 in_find=0 find_prev_opt=0 ;;
      '(')
        stack="g$dq$mode,$prev_mode,$wrap,$wrap_pos,$wrap_xargs,$in_find,$find_prev_opt;$stack"
        dq=0 mode=head prev_mode=head wrap='' wrap_pos=0 wrap_xargs=0 in_find=0 find_prev_opt=0 ;;
      '`'|')')
        if [[ $op == '`' && $stack != b* ]]; then
          stack="b$dq$mode,$prev_mode,$wrap,$wrap_pos,$wrap_xargs,$in_find,$find_prev_opt;$stack"
          dq=0 mode=head prev_mode=head wrap='' wrap_pos=0 wrap_xargs=0 in_find=0 find_prev_opt=0
        elif [ -n "$stack" ]; then
          frame=${stack%%;*}; stack=${stack#*;}
          kind=${frame:0:1}; dq=${frame:1:1}; frame=${frame:2}
          if [ "$kind" = g ]; then
            mode=head prev_mode=head wrap='' wrap_pos=0 wrap_xargs=0 in_find=0 find_prev_opt=0
          else
            mode=${frame%%,*}; frame=${frame#*,}
            prev_mode=${frame%%,*}; frame=${frame#*,}
            wrap=${frame%%,*}; frame=${frame#*,}
            wrap_pos=${frame%%,*}; frame=${frame#*,}
            wrap_xargs=${frame%%,*}; frame=${frame#*,}
            in_find=${frame%%,*}; find_prev_opt=${frame#*,}
          fi
        else
          mode=head prev_mode=head wrap='' wrap_pos=0 wrap_xargs=0 in_find=0 find_prev_opt=0
        fi ;;
      *) mode=head prev_mode=head wrap='' wrap_pos=0 wrap_xargs=0 in_find=0 find_prev_opt=0
         if [ "$op" = $'\n' ] && [ -n "$rest" ]; then result+=';'; fi ;;
    esac
    result+=$op
  done
  _gr_cmd=$result
  _gr_lines_of "$_gr_cmd"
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

# _gr_exempt <allowed> <prefixes> <boundaries> <identifier-re> <replacement> <refuse-short-flags> [compound]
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
  local compound=${7-} quote before simple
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
    out='' seg='' before='' quote='' simple=0
    if [ -n "$compound" ] && [[ $line != *'$('* && $line != *'`'* && $line != *\\[\'\"]* ]]; then simple=1; fi
    for ((i = 0; i < ${#line}; i++)); do
      c=${line:i:1}
      # A literal regexp alternation is not a pipeline. With active shell
      # constructs retain the conservative split and check every nested tool.
      if [ "$simple" = 1 ]; then
        if [ -n "$quote" ]; then
          if [ "$c" = "$quote" ]; then quote=''; fi
          seg+=$c
          continue
        fi
        case $c in \'|\") quote=$c ;; esac
      fi
      case $bounds in
        *"$c"*) _gr_exempt_segment; out=$out$seg$c; seg='' before=$c ;;
        *) seg=$seg$c ;;
      esac
      [ "$refused" = 0 ] || break
    done
    if [ -n "$quote" ]; then refused=1; fi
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

# For _gr_exempt_segment (read_only_compound): shell-decode words for git and
# rg segments so quoted, escaped, clustered or abbreviated unsafe options and
# uncertain shell syntax (expansions, unclosed quotes, trailing backslash)
# cancel the exemption.
_gr_exempt_check_decoded() {
  local s=$1 is_git_grep=$2 i=0 len=${#1} c q='' w='' in_word=0 opt prev_dw=''
  local -a dwords=()
  while [ "$i" -lt "$len" ]; do
    c=${s:i:1}
    if [ -n "$q" ]; then
      if [ "$q" = "'" ]; then
        if [ "$c" = "'" ]; then
          q=''
        else
          w+=$c
        fi
      else
        if [ "$c" = '"' ]; then
          q=''
        elif [ "$c" = '$' ] || [ "$c" = '`' ]; then
          refused=1; return 0
        elif [ "$c" = $'\\' ]; then
          i=$((i + 1))
          if [ "$i" -ge "$len" ]; then refused=1; return 0; fi
          c=${s:i:1}
          case $c in
            '"'|$'\\'|'$'|'`') w+=$c ;;
            *) w+=$'\\'$c ;;
          esac
        else
          w+=$c
        fi
      fi
    else
      case $c in
        ' '|$'\t'|$'\v'|$'\f'|$'\r')
          if [ "$in_word" = 1 ]; then
            dwords+=("$w")
            w='' in_word=0
          fi ;;
        "'")
          q="'" in_word=1 ;;
        '"')
          q='"' in_word=1 ;;
        '$'|'`'|'{'|'}')
          refused=1; return 0 ;;
        '*'|'?'|'[')
          if [ -z "$w" ] || [[ $w == -* ]]; then refused=1; return 0; fi
          w+=$c in_word=1 ;;
        $'\\')
          i=$((i + 1))
          if [ "$i" -ge "$len" ]; then refused=1; return 0; fi
          w+=${s:i:1} in_word=1 ;;
        *)
          w+=$c in_word=1 ;;
      esac
    fi
    i=$((i + 1))
  done
  if [ -n "$q" ]; then refused=1; return 0; fi
  if [ "$in_word" = 1 ]; then dwords+=("$w"); fi
  local start=$((k + 1)) idx dw rest ch
  case ${words[k]} in [Gg][Ii][Tt]) start=$((k + 2)) ;; esac
  for ((idx = start; idx < ${#dwords[@]}; idx++)); do
    dw=${dwords[idx]}
    case $dw in
      --*)
        opt=${dw%%=*}
        case $opt in
          --[Oo][Uu]*|--[Ee][Xx][Tt]*|--[Tt][Ee][Xx][Tt][Cc]*|--[Oo][Pp]*|\
          --[Pp][Rr][Ee]|--[Pp][Rr][Ee]-[Gg][Ll][Oo][Bb]|\
          --[Hh][Oo][Ss][Tt][Nn][Aa][Mm][Ee]-[Bb][Ii][Nn])
            refused=1; return 0 ;;
        esac ;;
      -*)
        if [ "$is_git_grep" = 1 ]; then
          rest=${dw#-}
          while [ -n "$rest" ]; do
            ch=${rest:0:1}
            case $ch in
              [Oo]) refused=1; return 0 ;;
              [A-Za-z0-9]) rest=${rest:1} ;;
              *) break ;;
            esac
          done
        fi ;;
    esac
    if [[ $dw == -*=* && " ${dw#*=}" =~ $re ]]; then refused=1; return 0; fi
    if [[ $prev_dw == --?* && $prev_dw != *=* && " $dw" =~ $re ]]; then refused=1; return 0; fi
    prev_dw=$dw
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
  if [ -n "$compound" ] && [ "$ok" = 0 ]; then
    # Exact hc help only: `hc --help` or `hc <single-subcommand> --help`
    # (no paths, flags or extra arguments).
    if [ "${words[0]}" = hc ]; then
      if [ "${#words[@]}" -eq 2 ] && [ "${words[1]}" = --help ]; then
        ok=1
      elif [ "${#words[@]}" -eq 3 ] && [ "${words[2]}" = --help ]; then
        case ${words[1]} in
          [a-z]*) case ${words[1]} in *[!a-z0-9-]*) ;; *) ok=1 ;; esac ;;
        esac
      fi
    fi
    # The text after a checked substitution in a quoted filename is a
    # suffix, not a command (e.g. cat "$(git config --get key)/file").
    if [ "$ok" = 0 ] && [ "$before" = ')' ] && ! [[ " $seg" =~ $re ]] &&
        [[ $seg =~ ^/[a-zA-Z0-9_./-]+\"[[:blank:]]*$ ]]; then
      return 0
    fi
  fi
  [ "$ok" = 1 ] || { refused=1; return 0; }
  if [ -n "$compound" ]; then
    case ${words[k]} in
      [Gg][Ii][Tt])
        local is_git_grep=0
        case ${words[k + 1]-} in [Gg][Rr][Ee][Pp]) is_git_grep=1 ;; esac
        _gr_exempt_check_decoded "$seg" "$is_git_grep"
        [ "$refused" = 0 ] || return 0 ;;
      [Rr][Gg])
        _gr_exempt_check_decoded "$seg" 0
        [ "$refused" = 0 ] || return 0 ;;
    esac
  fi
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

# --- rules/destructive.json --------------------------------------------------

# _gr_destructive <claude|codex> <command>
#   Applies rules/destructive.json. Prints each firing warn rule's message to
#   stderr. Succeeds when a deny rule fires, with GR_DENY_ID, GR_DENY_REASON and
#   GR_DENY_JSON (the reason as a JSON string literal) set.
_gr_destructive() {
  GR_DENY_ID='' GR_DENY_REASON='' GR_DENY_JSON=''
  _gr_with_rules _gr_destructive_rules "$@"
}

_gr_destructive_rules() {
  _gr_cmd=$2
  _gr_lines_of "$2"
  # rm-outside-cwd
  if _gr_m $'(^|[^A-Za-z0-9_])g?rm[ \t\n\v\f\r]+([^;&|<>]*[ \t\n\v\f\r])?[\'"]?\\\\*((/|~|\\$HOME|\\$\\{HOME[}])[^ \t\n\v\f\r]*|(\\./)*\\.\\.(/[^ \t\n\v\f\r]*)?)([ \t\n\v\f\r;&|)`}<>"\']|$)' $'((^|\n)|[^A-Za-z0-9_])g?rm[ \t\n\v\f\r]+([^;&|<>]*[ \t\n\v\f\r])?[\'"]?\\\\*((/|~|\\$HOME|\\$\\{HOME[}])[^ \t\n\v\f\r]*|(\\./)*\\.\\.(/[^ \t\n\v\f\r]*)?)([ \t\n\v\f\r;&|)`}<>"\']|(\n|$))'; then
    GR_DENY_ID=rm-outside-cwd
    GR_DENY_REASON=$'Blocked destructive rm targeting absolute path, ~, $HOME, or .. — run manually if intentional.'
    GR_DENY_JSON=$'"Blocked destructive rm targeting absolute path, ~, $HOME, or .. — run manually if intentional."'
    return 0
  fi
  # git-force-push
  if _gr_m $'--force|-[a-zA-Z46]*f|\\+[^ \t\n\v\f\r]' $'--force|-[a-zA-Z46]*f|\\+[^ \t\n\v\f\r]' && _gr_m $'git(["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*|([ \t\n\v\f\r]+-C[ \t\n\v\f\r]+[^ \t\n\v\f\r]+)+)[ \t\n\v\f\r]+["\']?push["\']?(([ \t\n\v\f\r][^\n;&|]*)?[ \t\n\v\f\r]["\']*\\\\["\']["\'\\\\]*((--force(-w[a-z-]*)?(=[^ \t\n\v\f\r]+)?|-[a-zA-Z46]*f[a-zA-Z46]*)["\'\\\\]*([ \t\n\v\f\r;&|)`}<>]|$)|\\+[^ \t\n\v\f\r])|[ \t\n\v\f\r]([^\\\\\n;&|]|\\\\+[^"\'\\\\\n;&|])*\\\\+["\'][^\n;&|]*[ \t\n\v\f\r]["\'\\\\]*((--force(-w[a-z-]*)?(=[^ \t\n\v\f\r]+)?|-[a-zA-Z46]*f[a-zA-Z46]*)["\'\\\\]*([ \t\n\v\f\r;&|)`}<>]|$)|\\+[^ \t\n\v\f\r])|[ \t\n\v\f\r]([^\'\n;&|]|\'+("\'\'+)*([^\'"\n;&|]|"[^\'\n;&|]|"\'[^\'"\n;&|]|"\'"[^\'\n;&|]))*\'+("\'\'+)*"\'"\'[^\n;&|]*[ \t\n\v\f\r]["\']?((--force(-w[a-z-]*)?(=[^ \t\n\v\f\r]+)?|-[a-zA-Z46]*f[a-zA-Z46]*)["\']*([ \t\n\v\f\r;&|)`}<>]|$)|\\+[^ \t\n\v\f\r])|([ \t\n\v\f\r]+[^ \t\n\v\f\r;&|]+)*[ \t\n\v\f\r]+(--force(-w[a-z-]*)?(=[^ \t\n\v\f\r]+)?|-[a-zA-Z46]*f[a-zA-Z46]*|\\+[^ \t\n\v\f\r]+)([ \t\n\v\f\r;&|)`}<>]|$)|([ \t\n\v\f\r]+([^"\'\\\\ \t\n\v\f\r;&|]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+["\']?(--force(-w[a-z-]*)?(=[^ \t\n\v\f\r]+)?|-[a-zA-Z46]*f[a-zA-Z46]*)["\']*([ \t\n\v\f\r;&|)`}<>]|$)|(([ \t\n\v\f\r]+([^"\'\\\\ \t\n\v\f\r;&|]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+(([^-"\'\\\\ \t\n\v\f\r;&|]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')([^"\'\\\\ \t\n\v\f\r;&|]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')*|--([^p"\'\\\\ \t\n\v\f\r;&|]([^"\'\\\\ \t\n\v\f\r;&|]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')*)?|--p([^u"\'\\\\ \t\n\v\f\r;&|]([^"\'\\\\ \t\n\v\f\r;&|]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')*)?|--pu[^="\'\\\\ \t\n\v\f\r;&|]*=([^"\'\\\\ \t\n\v\f\r;&|]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')*|-[^-o"\'\\\\ \t\n\v\f\r;&|][^o"\'\\\\ \t\n\v\f\r;&|]*|-([^-o"\'\\\\ \t\n\v\f\r;&|][^o"\'\\\\ \t\n\v\f\r;&|]*)?o([^"\'\\\\ \t\n\v\f\r;&|]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')+))?[ \t\n\v\f\r]+["\']?\\+[^ \t\n\v\f\r]|([ \t\n\v\f\r]+([^"\'\\\\ \t\n\v\f\r;&|]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+(--force(-w[a-z-]*)?(=[^ \t\n\v\f\r]+)?|-[a-zA-Z46]*f[a-zA-Z46]*)["\']+([ \t\n\v\f\r;&|)`}<>]|$))' $'git(["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*|([ \t\n\v\f\r]+-C[ \t\n\v\f\r]+[^ \t\n\v\f\r]+)+)[ \t\n\v\f\r]+["\']?push["\']?(([ \t\n\v\f\r][^\n;&|]*)?[ \t\n\v\f\r]["\']*\\\\["\']["\'\\\\]*((--force(-w[a-z-]*)?(=[^ \t\n\v\f\r]+)?|-[a-zA-Z46]*f[a-zA-Z46]*)["\'\\\\]*([ \t\n\v\f\r;&|)`}<>]|(\n|$))|\\+[^ \t\n\v\f\r])|[ \t\n\v\f\r]([^\\\\\n;&|]|\\\\+[^"\'\\\\\n;&|])*\\\\+["\'][^\n;&|]*[ \t\n\v\f\r]["\'\\\\]*((--force(-w[a-z-]*)?(=[^ \t\n\v\f\r]+)?|-[a-zA-Z46]*f[a-zA-Z46]*)["\'\\\\]*([ \t\n\v\f\r;&|)`}<>]|(\n|$))|\\+[^ \t\n\v\f\r])|[ \t\n\v\f\r]([^\'\n;&|]|\'+("\'\'+)*([^\'"\n;&|]|"[^\'\n;&|]|"\'[^\'"\n;&|]|"\'"[^\'\n;&|]))*\'+("\'\'+)*"\'"\'[^\n;&|]*[ \t\n\v\f\r]["\']?((--force(-w[a-z-]*)?(=[^ \t\n\v\f\r]+)?|-[a-zA-Z46]*f[a-zA-Z46]*)["\']*([ \t\n\v\f\r;&|)`}<>]|(\n|$))|\\+[^ \t\n\v\f\r])|([ \t\n\v\f\r]+[^ \t\n\v\f\r;&|]+)*[ \t\n\v\f\r]+(--force(-w[a-z-]*)?(=[^ \t\n\v\f\r]+)?|-[a-zA-Z46]*f[a-zA-Z46]*|\\+[^ \t\n\v\f\r]+)([ \t\n\v\f\r;&|)`}<>]|(\n|$))|([ \t\n\v\f\r]+([^"\'\\\\ \t\n\v\f\r;&|]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+["\']?(--force(-w[a-z-]*)?(=[^ \t\n\v\f\r]+)?|-[a-zA-Z46]*f[a-zA-Z46]*)["\']*([ \t\n\v\f\r;&|)`}<>]|(\n|$))|(([ \t\n\v\f\r]+([^"\'\\\\ \t\n\v\f\r;&|]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+(([^-"\'\\\\ \t\n\v\f\r;&|]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')([^"\'\\\\ \t\n\v\f\r;&|]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')*|--([^p"\'\\\\ \t\n\v\f\r;&|]([^"\'\\\\ \t\n\v\f\r;&|]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')*)?|--p([^u"\'\\\\ \t\n\v\f\r;&|]([^"\'\\\\ \t\n\v\f\r;&|]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')*)?|--pu[^="\'\\\\ \t\n\v\f\r;&|]*=([^"\'\\\\ \t\n\v\f\r;&|]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')*|-[^-o"\'\\\\ \t\n\v\f\r;&|][^o"\'\\\\ \t\n\v\f\r;&|]*|-([^-o"\'\\\\ \t\n\v\f\r;&|][^o"\'\\\\ \t\n\v\f\r;&|]*)?o([^"\'\\\\ \t\n\v\f\r;&|]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')+))?[ \t\n\v\f\r]+["\']?\\+[^ \t\n\v\f\r]|([ \t\n\v\f\r]+([^"\'\\\\ \t\n\v\f\r;&|]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+(--force(-w[a-z-]*)?(=[^ \t\n\v\f\r]+)?|-[a-zA-Z46]*f[a-zA-Z46]*)["\']+([ \t\n\v\f\r;&|)`}<>]|(\n|$)))'; then
    GR_DENY_ID=git-force-push
    GR_DENY_REASON=$'Blocked force push — run manually if intentional.'
    GR_DENY_JSON=$'"Blocked force push — run manually if intentional."'
    return 0
  fi
  # git-reset-hard
  if _gr_m $'git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?reset["\']?(([ \t\n\v\f\r]+["\']?-[^ \t\n\v\f\r;&|]*)*[ \t\n\v\f\r]+["\']?((HEAD|@)(\\\\?[~^][0-9]*|\\\\?[@^]\\\\?\\{[^"\'\n;&|}]*[}])*|@\\\\?\\{[^"\'\n;&|}]*[}](\\\\?[~^][0-9]*|\\\\?[@^]\\\\?\\{[^"\'\n;&|}]*[}])*|((refs/)?remotes/)?origin/[^ \t\n\v\f\r;&|]+)["\']*([ \t\n\v\f\r]+["\']?-[^ \t\n\v\f\r;&|]*)*[ \t\n\v\f\r]+["\']?--h(a(rd?)?)?["\']*([ \t\n\v\f\r;&|)`}<>]|$)|([ \t\n\v\f\r]+["\']?-[^ \t\n\v\f\r;&|]*)*[ \t\n\v\f\r]+["\']?--h(a(rd?)?)?["\']?([ \t\n\v\f\r]+["\']?-[^ \t\n\v\f\r;&|]*)*([ \t\n\v\f\r]+["\']?((HEAD|@)(\\\\?[~^][0-9]*|\\\\?[@^]\\\\?\\{[^"\'\n;&|}]*[}])*|@\\\\?\\{[^"\'\n;&|}]*[}](\\\\?[~^][0-9]*|\\\\?[@^]\\\\?\\{[^"\'\n;&|}]*[}])*|((refs/)?remotes/)?origin/[^ \t\n\v\f\r;&|]+)["\']*([ \t\n\v\f\r;&|)`}<>]|$)|[ \t\n\v\f\r]*["\']*([0-9]?[0-9]?(>|<([<>&]|[ \t\n\v\f\r]*/[^ \t\n\v\f\r<>&/]*/|[ \t\n\v\f\r]*[^ \t\n\v\f\r<>&]+([ \t\n\v\f\r;&|)`}<]|>[a-zA-Z0-9_/~$&>]|$)))|[;&|)`}]|$)|[ \t\n\v\f\r]+#))' $'git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?reset["\']?(([ \t\n\v\f\r]+["\']?-[^ \t\n\v\f\r;&|]*)*[ \t\n\v\f\r]+["\']?((HEAD|@)(\\\\?[~^][0-9]*|\\\\?[@^]\\\\?\\{[^"\'\n;&|}]*[}])*|@\\\\?\\{[^"\'\n;&|}]*[}](\\\\?[~^][0-9]*|\\\\?[@^]\\\\?\\{[^"\'\n;&|}]*[}])*|((refs/)?remotes/)?origin/[^ \t\n\v\f\r;&|]+)["\']*([ \t\n\v\f\r]+["\']?-[^ \t\n\v\f\r;&|]*)*[ \t\n\v\f\r]+["\']?--h(a(rd?)?)?["\']*([ \t\n\v\f\r;&|)`}<>]|(\n|$))|([ \t\n\v\f\r]+["\']?-[^ \t\n\v\f\r;&|]*)*[ \t\n\v\f\r]+["\']?--h(a(rd?)?)?["\']?([ \t\n\v\f\r]+["\']?-[^ \t\n\v\f\r;&|]*)*([ \t\n\v\f\r]+["\']?((HEAD|@)(\\\\?[~^][0-9]*|\\\\?[@^]\\\\?\\{[^"\'\n;&|}]*[}])*|@\\\\?\\{[^"\'\n;&|}]*[}](\\\\?[~^][0-9]*|\\\\?[@^]\\\\?\\{[^"\'\n;&|}]*[}])*|((refs/)?remotes/)?origin/[^ \t\n\v\f\r;&|]+)["\']*([ \t\n\v\f\r;&|)`}<>]|(\n|$))|[ \t\n\v\f\r]*["\']*([0-9]?[0-9]?(>|<([<>&]|[ \t\n\v\f\r]*/[^ \t\n\v\f\r<>&/]*/|[ \t\n\v\f\r]*[^ \t\n\v\f\r<>&]+([ \t\n\v\f\r;&|)`}<]|>[a-zA-Z0-9_/~$&>]|(\n|$))))|[;&|)`}]|(\n|$))|[ \t\n\v\f\r]+#))'; then
    GR_DENY_ID=git-reset-hard
    GR_DENY_REASON=$'Blocked git reset --hard without a target or on HEAD/HEAD~N/origin/* — run manually if intentional.'
    GR_DENY_JSON=$'"Blocked git reset --hard without a target or on HEAD/HEAD~N/origin/* — run manually if intentional."'
    return 0
  fi
  # codex-sandboxless-max-effort
  if _gr_m $'codex[ \t\n\v\f\r]([^|;&]*)?(--dangerously-bypass-approvals-and-sandbox|(-s|--sandbox)[ \t\n\v\f\r]*=?[ \t\n\v\f\r]*danger-full-access|sandbox_mode[ \t\n\v\f\r]*=[ \t\n\v\f\r]*danger-full-access)' $'codex[ \t\n\v\f\r]([^|;&]*)?(--dangerously-bypass-approvals-and-sandbox|(-s|--sandbox)[ \t\n\v\f\r]*=?[ \t\n\v\f\r]*danger-full-access|sandbox_mode[ \t\n\v\f\r]*=[ \t\n\v\f\r]*danger-full-access)' && _gr_m $'model_reasoning_effort["\'= \t\n\v\f\r]*(max|ultra)' $'model_reasoning_effort["\'= \t\n\v\f\r]*(max|ultra)'; then
    GR_DENY_ID=codex-sandboxless-max-effort
    GR_DENY_REASON=$'Blocked max/ultra effort on the sandboxless codex hatch — forbidden compound (docs/codex-routing.md §3); run at xhigh or restore the sandbox.'
    GR_DENY_JSON=$'"Blocked max/ultra effort on the sandboxless codex hatch — forbidden compound (docs/codex-routing.md §3); run at xhigh or restore the sandbox."'
    return 0
  fi
  # sql-drop
  _gr_icase 1
  if _gr_m $'DROP[ \t\n\v\f\r]+(TABLE|DATABASE)' $'DROP[ \t\n\v\f\r]+(TABLE|DATABASE)'; then
    GR_DENY_ID=sql-drop
    GR_DENY_REASON=$'Blocked destructive SQL DROP (TABLE/DATABASE) — run manually if intentional.'
    GR_DENY_JSON=$'"Blocked destructive SQL DROP (TABLE/DATABASE) — run manually if intentional."'
    return 0
  fi
  # sql-truncate
  if _gr_m $'((psql|mysql|sqlite3|duckdb|clickhouse)[ \t\n\v\f\r][^;&|]*(-c|--command|-e|--execute|--query|<<)|[^|][|][ \t\n\v\f\r]*([^ \t\n\v\f\r|;&]*/)?(psql|mysql|sqlite3|duckdb|clickhouse)([ \t\n\v\f\r]|$))' $'((psql|mysql|sqlite3|duckdb|clickhouse)[ \t\n\v\f\r][^;&|]*(-c|--command|-e|--execute|--query|<<)|[^|][|][ \t\n\v\f\r]*([^ \t\n\v\f\r|;&]*/)?(psql|mysql|sqlite3|duckdb|clickhouse)([ \t\n\v\f\r]|(\n|$)))' && _gr_m $'TRUNCATE[ \t\n\v\f\r]+(TABLE[ \t\n\v\f\r]+)?\\\\?["`]?[a-zA-Z_]' $'TRUNCATE[ \t\n\v\f\r]+(TABLE[ \t\n\v\f\r]+)?\\\\?["`]?[a-zA-Z_]'; then
    GR_DENY_ID=sql-truncate
    GR_DENY_REASON=$'Blocked destructive SQL TRUNCATE in a client invocation — run manually if intentional.'
    GR_DENY_JSON=$'"Blocked destructive SQL TRUNCATE in a client invocation — run manually if intentional."'
    return 0
  fi
  # sql-delete-without-where
  if _gr_m $'DELETE[ \t\n\v\f\r]+FROM[ \t\n\v\f\r]+["`]?[a-zA-Z_][a-zA-Z0-9_."`]*' $'DELETE[ \t\n\v\f\r]+FROM[ \t\n\v\f\r]+["`]?[a-zA-Z_][a-zA-Z0-9_."`]*' && ! _gr_m $'DELETE[ \t\n\v\f\r]+FROM[ \t\n\v\f\r]+["`]?[a-zA-Z_][a-zA-Z0-9_."`]*[^;]*[ \t\n\v\f\r]WHERE[ \t\n\v\f\r]' $'DELETE[ \t\n\v\f\r]+FROM[ \t\n\v\f\r]+["`]?[a-zA-Z_][a-zA-Z0-9_."`]*[^;]*[ \t\n\v\f\r]WHERE[ \t\n\v\f\r]'; then
    GR_DENY_ID=sql-delete-without-where
    GR_DENY_REASON=$'Blocked DELETE FROM without WHERE — unbounded delete, run manually if intentional.'
    GR_DENY_JSON=$'"Blocked DELETE FROM without WHERE — unbounded delete, run manually if intentional."'
    return 0
  fi
  # env-read
  _gr_icase 0
  if _gr_m $'(^|[ \t\n\v\f\r|;&(])(cat|less|head|tail|more|source|\\.|grep|sed|awk|bat)[ \t\n\v\f\r]+[^|;&]*\\.env([^A-Za-z0-9/]|$)' $'((^|\n)|[ \t\n\v\f\r|;&(])(cat|less|head|tail|more|source|\\.|grep|sed|awk|bat)[ \t\n\v\f\r]+[^|;&]*\\.env([^A-Za-z0-9/]|(\n|$))'; then
    if [ "$1" = claude ]; then
      printf '%s\n' $'block-destructive: .env read allowed (warn-only). Contents are now in this session\'s context and Anthropic-side transcript. Don\'t commit session logs or memory files that capture this run.' >&2
    else
      printf '%s\n' $'block-destructive: .env read allowed (warn-only). Contents are now in this session\'s context and provider-side transcript. Don\'t commit session logs or memory files that capture this run.' >&2
    fi
  fi
  # exfil-pipe
  if _gr_m $'(cat|less|head|tail|more|source|grep|sed|awk|bat)[ \t\n\v\f\r]+([^|]*\\.env([^A-Za-z0-9/]|$)|(([^|]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|$)))[^\n]*[|][ \t\n\v\f\r]*(curl|wget|nc|netcat|ncat|xargs|ssh|scp|rsync|base64|openssl|sh|bash)([ \t\n\v\f\r;&|)`}<>"\']|$)' $'(cat|less|head|tail|more|source|grep|sed|awk|bat)[ \t\n\v\f\r]+([^|]*\\.env([^A-Za-z0-9/]|(\n|$))|(([^|]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|(\n|$))))[^\n]*[|][ \t\n\v\f\r]*(curl|wget|nc|netcat|ncat|xargs|ssh|scp|rsync|base64|openssl|sh|bash)([ \t\n\v\f\r;&|)`}<>"\']|(\n|$))'; then
    GR_DENY_ID=exfil-pipe
    GR_DENY_REASON=$'Blocked piping sensitive file (.env or /secrets/) into network tool — prompt-injection exfil vector.'
    GR_DENY_JSON=$'"Blocked piping sensitive file (.env or /secrets/) into network tool — prompt-injection exfil vector."'
    return 0
  fi
  # exfil-upload
  if _gr_m '\.env([^A-Za-z0-9/]|$)|secrets/' $'\\.env([^A-Za-z0-9/]|(\n|$))|secrets/' && _gr_m $'(curl|wget)([ \t\n\v\f\r][^;&|]*(--data|--data-raw|--data-binary|--data-urlencode|--data-ascii|--form|-[A-Za-z]*F([ \t\n\v\f\r=/]|@|$)|-[A-Za-z]*d([ \t\n\v\f\r=/]|@|$)|--post-file|--body-file|--upload-file|-[A-Za-z]*T([ \t\n\v\f\r=/]|@|$))[ \t\n\v\f\r=]*@?([^ \t\n\v\f\r]*\\.env([^A-Za-z0-9/]|$)|(([^ \t\n\v\f\r]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|$)))|([ \t\n\v\f\r]([^;&|]*|([^;&|"\'\\\\]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')*|([^;&|"\']|\\\\[;&|]|"[^"\n]*"|\'[^\'\n]*\')*))?[ \t\n\v\f\r"\']((--data(-binary|-ascii)?|-[A-Za-z0-9#]*d)[ \t\n\v\f\r=]*[\\\\"\'$]*@([^ \t\n\v\f\r]*\\.env([^A-Za-z0-9/]|$)|(([^ \t\n\v\f\r]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|$)))|(--json|--header|--proxy-header|-[A-Za-z0-9#]*H)[ \t\n\v\f\r=]*(""|\'\')*(\\\\+["\']?|\'\\\\+\'\'|\'"\'"\'|\\$?["\'])?@([^ \t\n\v\f\r]*\\.env([^A-Za-z0-9/]|$)|(([^ \t\n\v\f\r]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|$)))|(--form|-[A-Za-z0-9#]*F)[ \t\n\v\f\r=]*[^ \t\n\v\f\r@<=]*=[\\\\"\'$]*[@<]([^ \t\n\v\f\r]*\\.env([^A-Za-z0-9/]|$)|(([^ \t\n\v\f\r]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|$)))|--(data-urlencode|url-query|variable)[ \t\n\v\f\r=]*[^ \t\n\v\f\r@=]*@([^ \t\n\v\f\r]*\\.env([^A-Za-z0-9/]|$)|(([^ \t\n\v\f\r]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|$)))|(--post-file|--body-file|--upload-file|-[A-Za-z0-9#]*T)[ \t\n\v\f\r=]*([^ \t\n\v\f\r]*\\.env([^A-Za-z0-9/]|$)|(([^ \t\n\v\f\r]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|$))))|[ \t\n\v\f\r](([^\'\n;&|]|\'+("\'\'+)*([^\'"\n;&|]|"[^\'\n;&|]|"\'[^\'"\n;&|]|"\'"[^\'\n;&|]))*\'+("\'\'+)*"\'"\'[^;&|]*|([^;&|"\'\\\\]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')*|([^;&|"\']|\\\\[;&|]|"[^"\n]*"|\'[^\'\n]*\')*|(([ \t\n\v\f\r=:,({<])("[< \t\n\v\f\r]([^"\\\\\n]|\\\\[^\n])*")?|[^;&|"\'\\\\ \t\n\v\f\r=:,({<]|\\\\[^\n]|\'[^\'\n]*\'|"(([^"\\\\\n< \t\n\v\f\r]|\\\\[^\n])([^"\\\\\n]|\\\\[^\n])*)?")*([^;&|"\'\\\\ \t\n\v\f\r=:,({<]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')"([ \t\n\v\f\r]([^;&|"\'\\\\]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')*)?|(([ \t\n\v\f\r=:,({<])(\'[< \t\n\v\f\r][^\'\n]*\')?|[^;&|"\'\\\\ \t\n\v\f\r=:,({<]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'([^\'\n< \t\n\v\f\r][^\'\n]*)?\')*([^;&|"\'\\\\ \t\n\v\f\r=:,({<]|\\\\[^\n]|\'[^\'\n]*\'|"([^"\\\\\n]|\\\\[^\n])*")\'([ \t\n\v\f\r]([^;&|"\'\\\\]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')*)?|(([ \t\n\v\f\r=:,({<]|\\\\)("[< \t\n\v\f\r][^"\n]*")?|[^;&|"\'\\\\ \t\n\v\f\r=:,({<]|\\\\[;&|]|\'[^\'\n]*\'|"([^"\n< \t\n\v\f\r][^"\n]*)?")*([^;&|"\'\\\\ \t\n\v\f\r=:,({<]|\\\\[;&|]|"[^"\n]*"|\'[^\'\n]*\')"([ \t\n\v\f\r]([^;&|"\']|\\\\[;&|]|"[^"\n]*"|\'[^\'\n]*\')*)?|(([ \t\n\v\f\r=:,({<]|\\\\)(\'[< \t\n\v\f\r][^\'\n]*\')?|[^;&|"\'\\\\ \t\n\v\f\r=:,({<]|\\\\[;&|]|"[^"\n]*"|\'([^\'\n< \t\n\v\f\r][^\'\n]*)?\')*([^;&|"\'\\\\ \t\n\v\f\r=:,({<]|\\\\[;&|]|\'[^\'\n]*\'|"[^"\n]*")\'([ \t\n\v\f\r]([^;&|"\']|\\\\[;&|]|"[^"\n]*"|\'[^\'\n]*\')*)?)<[ \t\n\v\f\r]*([^ \t\n\v\f\r]*\\.env([^A-Za-z0-9/]|$)|(([^ \t\n\v\f\r]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|$))))' $'(curl|wget)([ \t\n\v\f\r][^;&|]*(--data|--data-raw|--data-binary|--data-urlencode|--data-ascii|--form|-[A-Za-z]*F([ \t\n\v\f\r=/]|@|(\n|$))|-[A-Za-z]*d([ \t\n\v\f\r=/]|@|(\n|$))|--post-file|--body-file|--upload-file|-[A-Za-z]*T([ \t\n\v\f\r=/]|@|(\n|$)))[ \t\n\v\f\r=]*@?([^ \t\n\v\f\r]*\\.env([^A-Za-z0-9/]|(\n|$))|(([^ \t\n\v\f\r]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|(\n|$))))|([ \t\n\v\f\r]([^;&|]*|([^;&|"\'\\\\]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')*|([^;&|"\']|\\\\[;&|]|"[^"\n]*"|\'[^\'\n]*\')*))?[ \t\n\v\f\r"\']((--data(-binary|-ascii)?|-[A-Za-z0-9#]*d)[ \t\n\v\f\r=]*[\\\\"\'$]*@([^ \t\n\v\f\r]*\\.env([^A-Za-z0-9/]|(\n|$))|(([^ \t\n\v\f\r]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|(\n|$))))|(--json|--header|--proxy-header|-[A-Za-z0-9#]*H)[ \t\n\v\f\r=]*(""|\'\')*(\\\\+["\']?|\'\\\\+\'\'|\'"\'"\'|\\$?["\'])?@([^ \t\n\v\f\r]*\\.env([^A-Za-z0-9/]|(\n|$))|(([^ \t\n\v\f\r]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|(\n|$))))|(--form|-[A-Za-z0-9#]*F)[ \t\n\v\f\r=]*[^ \t\n\v\f\r@<=]*=[\\\\"\'$]*[@<]([^ \t\n\v\f\r]*\\.env([^A-Za-z0-9/]|(\n|$))|(([^ \t\n\v\f\r]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|(\n|$))))|--(data-urlencode|url-query|variable)[ \t\n\v\f\r=]*[^ \t\n\v\f\r@=]*@([^ \t\n\v\f\r]*\\.env([^A-Za-z0-9/]|(\n|$))|(([^ \t\n\v\f\r]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|(\n|$))))|(--post-file|--body-file|--upload-file|-[A-Za-z0-9#]*T)[ \t\n\v\f\r=]*([^ \t\n\v\f\r]*\\.env([^A-Za-z0-9/]|(\n|$))|(([^ \t\n\v\f\r]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|(\n|$)))))|[ \t\n\v\f\r](([^\'\n;&|]|\'+("\'\'+)*([^\'"\n;&|]|"[^\'\n;&|]|"\'[^\'"\n;&|]|"\'"[^\'\n;&|]))*\'+("\'\'+)*"\'"\'[^;&|]*|([^;&|"\'\\\\]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')*|([^;&|"\']|\\\\[;&|]|"[^"\n]*"|\'[^\'\n]*\')*|(([ \t\n\v\f\r=:,({<])("[< \t\n\v\f\r]([^"\\\\\n]|\\\\[^\n])*")?|[^;&|"\'\\\\ \t\n\v\f\r=:,({<]|\\\\[^\n]|\'[^\'\n]*\'|"(([^"\\\\\n< \t\n\v\f\r]|\\\\[^\n])([^"\\\\\n]|\\\\[^\n])*)?")*([^;&|"\'\\\\ \t\n\v\f\r=:,({<]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')"([ \t\n\v\f\r]([^;&|"\'\\\\]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')*)?|(([ \t\n\v\f\r=:,({<])(\'[< \t\n\v\f\r][^\'\n]*\')?|[^;&|"\'\\\\ \t\n\v\f\r=:,({<]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'([^\'\n< \t\n\v\f\r][^\'\n]*)?\')*([^;&|"\'\\\\ \t\n\v\f\r=:,({<]|\\\\[^\n]|\'[^\'\n]*\'|"([^"\\\\\n]|\\\\[^\n])*")\'([ \t\n\v\f\r]([^;&|"\'\\\\]|\\\\[^\n]|"([^"\\\\\n]|\\\\[^\n])*"|\'[^\'\n]*\')*)?|(([ \t\n\v\f\r=:,({<]|\\\\)("[< \t\n\v\f\r][^"\n]*")?|[^;&|"\'\\\\ \t\n\v\f\r=:,({<]|\\\\[;&|]|\'[^\'\n]*\'|"([^"\n< \t\n\v\f\r][^"\n]*)?")*([^;&|"\'\\\\ \t\n\v\f\r=:,({<]|\\\\[;&|]|"[^"\n]*"|\'[^\'\n]*\')"([ \t\n\v\f\r]([^;&|"\']|\\\\[;&|]|"[^"\n]*"|\'[^\'\n]*\')*)?|(([ \t\n\v\f\r=:,({<]|\\\\)(\'[< \t\n\v\f\r][^\'\n]*\')?|[^;&|"\'\\\\ \t\n\v\f\r=:,({<]|\\\\[;&|]|"[^"\n]*"|\'([^\'\n< \t\n\v\f\r][^\'\n]*)?\')*([^;&|"\'\\\\ \t\n\v\f\r=:,({<]|\\\\[;&|]|\'[^\'\n]*\'|"[^"\n]*")\'([ \t\n\v\f\r]([^;&|"\']|\\\\[;&|]|"[^"\n]*"|\'[^\'\n]*\')*)?)<[ \t\n\v\f\r]*([^ \t\n\v\f\r]*\\.env([^A-Za-z0-9/]|(\n|$))|(([^ \t\n\v\f\r]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|(\n|$)))))'; then
    GR_DENY_ID=exfil-upload
    GR_DENY_REASON=$'Blocked curl/wget uploading sensitive file (.env or /secrets/) as body — prompt-injection exfil vector.'
    GR_DENY_JSON=$'"Blocked curl/wget uploading sensitive file (.env or /secrets/) as body — prompt-injection exfil vector."'
    return 0
  fi
  # exfil-command-substitution
  if _gr_m $'(curl|wget)[ \t\n\v\f\r][^;&|]*([$]\\(|`)[ \t\n\v\f\r]*(cat|less|head|tail|more|grep|sed|awk|bat)[ \t\n\v\f\r]+[^)`]*((([^)`]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|$))|\\.env)' $'(curl|wget)[ \t\n\v\f\r][^;&|]*([$]\\(|`)[ \t\n\v\f\r]*(cat|less|head|tail|more|grep|sed|awk|bat)[ \t\n\v\f\r]+[^)`]*((([^)`]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|(\n|$)))|\\.env)'; then
    GR_DENY_ID=exfil-command-substitution
    GR_DENY_REASON=$'Blocked curl/wget with command-substituted sensitive file in body — prompt-injection exfil vector.'
    GR_DENY_JSON=$'"Blocked curl/wget with command-substituted sensitive file in body — prompt-injection exfil vector."'
    return 0
  fi
  # secrets-read
  if [ "$1" = claude ] && _gr_m $'(^|[ \t\n\v\f\r|;&(`])([^ \t\n\v\f\r|;&(`]*/)?(cat|less|head|tail|more|source|\\.|grep|sed|awk|bat)([ \t\n\v\f\r]+|<[ \t\n\v\f\r]*)(([^|;&]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|[ \t\n\v\f\r]*([|;&)`<>#]|[0-9]+[<>]|$)))' $'((^|\n)|[ \t\n\v\f\r|;&(`])([^ \t\n\v\f\r|;&(`]*/)?(cat|less|head|tail|more|source|\\.|grep|sed|awk|bat)([ \t\n\v\f\r]+|<[ \t\n\v\f\r]*)(([^|;&]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|[ \t\n\v\f\r]*([|;&)`<>#]|[0-9]+[<>]|(\n|$))))' && ! _gr_m $'\'' $'\'' && ! _gr_m '"' '"' && ! _gr_m $'\\\\' $'\\\\' && ! _gr_m '#' '#' && ! _gr_m '<' '<' && ! _gr_m '>' '>'; then
    _gr_exempt 'gcloud secrets list,gcloud secrets describe,gcloud secrets versions list,gcloud secrets versions describe,gcloud secrets versions access,kubectl get,kubectl describe' 'sudo' \
      ';&|()`' '([^A-Za-z0-9_./~-])((projects|namespaces)/[A-Za-z0-9_-][A-Za-z0-9_.-]*/secrets/)' '<exempt-identifier>' \
      '-f'
  fi
  if _gr_m $'(^|[ \t\n\v\f\r|;&(`])([^ \t\n\v\f\r|;&(`]*/)?(cat|less|head|tail|more|source|\\.|grep|sed|awk|bat)([ \t\n\v\f\r]+|<[ \t\n\v\f\r]*)(([^|;&]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|[ \t\n\v\f\r]*([|;&)`<>#]|[0-9]+[<>]|$)))' $'((^|\n)|[ \t\n\v\f\r|;&(`])([^ \t\n\v\f\r|;&(`]*/)?(cat|less|head|tail|more|source|\\.|grep|sed|awk|bat)([ \t\n\v\f\r]+|<[ \t\n\v\f\r]*)(([^|;&]*[ /"\'`<@=])?secrets/([^ \t\n\v\f\r|;&]|[ \t\n\v\f\r]*([|;&)`<>#]|[0-9]+[<>]|(\n|$))))'; then
    GR_DENY_ID=secrets-read
    GR_DENY_REASON=$'Blocked read under **/secrets/** — credentials must not be exposed to the agent.'
    GR_DENY_JSON=$'"Blocked read under **/secrets/** — credentials must not be exposed to the agent."'
    return 0
  fi
  _gr_lines_of "$2"
  # reread-override-direct-write
  _gr_icase 1
  if _gr_m 'state/reread-overrides' 'state/reread-overrides' && _gr_m $'(^|[^0-9])>|[0-9]>>?[|]?[ \t]*([^&/ \t>|]|&[^0-9-]|/([^d]|d([^e]|e([^v]|v([^/]|/([^n]|n([^u]|u([^l]|l([^l]|l[^ \t\n;&|)])))))))))|(^|[ \t\n\v\f\r|;&(`])(tee|cp|mv|ln|install|touch|dd|rsync|mkdir|chmod|truncate|perl|python[0-9]*|ruby|node|osascript)([ \t\n\v\f\r]|$)|sed[^|;&]*[ \t\n\v\f\r]-i' $'((^|\n)|[^0-9])>|[0-9]>>?[|]?[ \t]*([^&/ \t>|]|&[^0-9-]|/([^d]|d([^e]|e([^v]|v([^/]|/([^n]|n([^u]|u([^l]|l([^l]|l[^ \t\n;&|)])))))))))|((^|\n)|[ \t\n\v\f\r|;&(`])(tee|cp|mv|ln|install|touch|dd|rsync|mkdir|chmod|truncate|perl|python[0-9]*|ruby|node|osascript)([ \t\n\v\f\r]|(\n|$))|sed[^|;&]*[ \t\n\v\f\r]-i'; then
    GR_DENY_ID=reread-override-direct-write
    GR_DENY_REASON=$'Blocked direct write to a reread override record — only `trellis reread override --session <id> --reason <why>` writes these, with a logged breadcrumb.'
    GR_DENY_JSON=$'"Blocked direct write to a reread override record — only `trellis reread override --session <id> --reason <why>` writes these, with a logged breadcrumb."'
    return 0
  fi
  # gate-verdict-direct-write
  if case $1 in claude|codex) true ;; *) false ;; esac && _gr_m '(^|[^A-Za-z0-9_.-])gate-verdicts([^A-Za-z0-9_.-]|$)' $'((^|\n)|[^A-Za-z0-9_.-])gate-verdicts([^A-Za-z0-9_.-]|(\n|$))' && ! _gr_m $'(^|[^0-9])>|[0-9]>>?[|]?[ \t]*([^&/ \t>|]|&[^0-9-]|/([^d]|d([^e]|e([^v]|v([^/]|/([^n]|n([^u]|u([^l]|l([^l]|l[^ \t\n;&|)])))))))))' $'((^|\n)|[^0-9])>|[0-9]>>?[|]?[ \t]*([^&/ \t>|]|&[^0-9-]|/([^d]|d([^e]|e([^v]|v([^/]|/([^n]|n([^u]|u([^l]|l([^l]|l[^ \t\n;&|)])))))))))'; then
    _gr_exempt 'cat,head,tail,ls,stat,wc,jq,sha256sum,shasum,test,grep,cd,echo,printf,0,1,2,3,4,5,6,7,8,9' '' \
      ';&|()`' '([^A-Za-z0-9_.-])(gate-verdicts)' '<exempt-identifier>' \
      ''
  fi
  if _gr_m '(^|[^A-Za-z0-9_.-])gate-verdicts([^A-Za-z0-9_.-]|$)' $'((^|\n)|[^A-Za-z0-9_.-])gate-verdicts([^A-Za-z0-9_.-]|(\n|$))'; then
    GR_DENY_ID=gate-verdict-direct-write
    GR_DENY_REASON=$'Blocked a command that names the process-gate verdict store — only read-only tools (cat, head, tail, ls, stat, wc, jq, sha256sum, shasum, test, grep, cd, echo, printf) may name it; only the gate writes or removes verdicts, their execution logs and the reuse kill switch, and an operator changes them outside the agent.'
    GR_DENY_JSON=$'"Blocked a command that names the process-gate verdict store — only read-only tools (cat, head, tail, ls, stat, wc, jq, sha256sum, shasum, test, grep, cd, echo, printf) may name it; only the gate writes or removes verdicts, their execution logs and the reuse kill switch, and an operator changes them outside the agent."'
    return 0
  fi
  _gr_lines_of "$2"
  # gate-verdict-ancestor-write
  if case $1 in claude|codex) true ;; *) false ;; esac && _gr_m $'(((^|[ \t"\'=/])\\.trellis|\\$\\{?TRELLIS_HOME[}]?)(/+\\.)*/*(["\' \t\n\v\f\r;&|)<>]|$)|((^|[ \t"\'=/])\\.trellis|\\$\\{?TRELLIS_HOME[}]?)(/+\\.)*/+state(/|["\' \t\n\v\f\r;&|)<>]|$)|((^|[ \t"\'=/])\\.trellis|\\$\\{?TRELLIS_HOME[}]?)/([^ \t\n\v\f\r;&|"\'<>]*/)?\\.\\.([/"\' \t\n\v\f\r;&|)<>]|$)|(^|[ \t;&|(])cd[ \t]+["\']?[^ \t;&|"\']*((^|[ \t"\'=/])\\.trellis|\\$\\{?TRELLIS_HOME[}]?)[^ \t;&|"\']*["\']?[ \t]*(&&|;)[^\n]*[ \t"\'=](\\./)*(\\.\\./)*(state|\\.\\.)(/|["\' \t\n\v\f\r;&|)<>]|$))' $'((((^|\n)|[ \t"\'=/])\\.trellis|\\$\\{?TRELLIS_HOME[}]?)(/+\\.)*/*(["\' \t\n\v\f\r;&|)<>]|(\n|$))|(((^|\n)|[ \t"\'=/])\\.trellis|\\$\\{?TRELLIS_HOME[}]?)(/+\\.)*/+state(/|["\' \t\n\v\f\r;&|)<>]|(\n|$))|(((^|\n)|[ \t"\'=/])\\.trellis|\\$\\{?TRELLIS_HOME[}]?)/([^ \t\n\v\f\r;&|"\'<>]*/)?\\.\\.([/"\' \t\n\v\f\r;&|)<>]|(\n|$))|((^|\n)|[ \t;&|(])cd[ \t]+["\']?[^ \t;&|"\']*(((^|\n)|[ \t"\'=/])\\.trellis|\\$\\{?TRELLIS_HOME[}]?)[^ \t;&|"\']*["\']?[ \t]*(&&|;)[^\n]*[ \t"\'=](\\./)*(\\.\\./)*(state|\\.\\.)(/|["\' \t\n\v\f\r;&|)<>]|(\n|$)))' && ! _gr_m $'(^|[ \t;&|()\'"])--(ou[a-z-]*|ext[a-z-]*|textc[a-z-]*|op[a-z-]*|pre(-glob)?|hostname-bin)([= \t;&|()\'"]|$)|(^|[ \t;&|(])git[ \t]+grep[ \t]([^\n]*[ \t])?-[a-zA-Z0-9]*[Oo]' $'((^|\n)|[ \t;&|()\'"])--(ou[a-z-]*|ext[a-z-]*|textc[a-z-]*|op[a-z-]*|pre(-glob)?|hostname-bin)([= \t;&|()\'"]|(\n|$))|((^|\n)|[ \t;&|(])git[ \t]+grep[ \t]([^\n]*[ \t])?-[a-zA-Z0-9]*[Oo]' && ! _gr_m $'(^|[^0-9])>|[0-9]>>?[|]?[ \t]*([^&/ \t>|]|&[^0-9-]|/([^d]|d([^e]|e([^v]|v([^/]|/([^n]|n([^u]|u([^l]|l([^l]|l[^ \t\n;&|)])))))))))' $'((^|\n)|[^0-9])>|[0-9]>>?[|]?[ \t]*([^&/ \t>|]|&[^0-9-]|/([^d]|d([^e]|e([^v]|v([^/]|/([^n]|n([^u]|u([^l]|l([^l]|l[^ \t\n;&|)])))))))))'; then
    _gr_exempt 'cat,head,tail,ls,stat,wc,jq,sha256sum,shasum,test,grep,rg,git ls-tree,git grep,git show,git log,git cat-file -p,git config --get,hc ls,cd,echo,printf,pwd,uname,whoami,basename,dirname,true,false,0,1,2,3,4,5,6,7,8,9' '' \
      ';&|()`' '([^A-Za-z0-9_.-])(\.trellis|\$\{?TRELLIS_HOME[}]?)' '<exempt-identifier>' \
      '' 1
  fi
  if _gr_m $'(((^|[ \t"\'=/])\\.trellis|\\$\\{?TRELLIS_HOME[}]?)(/+\\.)*/*(["\' \t\n\v\f\r;&|)<>]|$)|((^|[ \t"\'=/])\\.trellis|\\$\\{?TRELLIS_HOME[}]?)(/+\\.)*/+state(/|["\' \t\n\v\f\r;&|)<>]|$)|((^|[ \t"\'=/])\\.trellis|\\$\\{?TRELLIS_HOME[}]?)/([^ \t\n\v\f\r;&|"\'<>]*/)?\\.\\.([/"\' \t\n\v\f\r;&|)<>]|$)|(^|[ \t;&|(])cd[ \t]+["\']?[^ \t;&|"\']*((^|[ \t"\'=/])\\.trellis|\\$\\{?TRELLIS_HOME[}]?)[^ \t;&|"\']*["\']?[ \t]*(&&|;)[^\n]*[ \t"\'=](\\./)*(\\.\\./)*(state|\\.\\.)(/|["\' \t\n\v\f\r;&|)<>]|$))' $'((((^|\n)|[ \t"\'=/])\\.trellis|\\$\\{?TRELLIS_HOME[}]?)(/+\\.)*/*(["\' \t\n\v\f\r;&|)<>]|(\n|$))|(((^|\n)|[ \t"\'=/])\\.trellis|\\$\\{?TRELLIS_HOME[}]?)(/+\\.)*/+state(/|["\' \t\n\v\f\r;&|)<>]|(\n|$))|(((^|\n)|[ \t"\'=/])\\.trellis|\\$\\{?TRELLIS_HOME[}]?)/([^ \t\n\v\f\r;&|"\'<>]*/)?\\.\\.([/"\' \t\n\v\f\r;&|)<>]|(\n|$))|((^|\n)|[ \t;&|(])cd[ \t]+["\']?[^ \t;&|"\']*(((^|\n)|[ \t"\'=/])\\.trellis|\\$\\{?TRELLIS_HOME[}]?)[^ \t;&|"\']*["\']?[ \t]*(&&|;)[^\n]*[ \t"\'=](\\./)*(\\.\\./)*(state|\\.\\.)(/|["\' \t\n\v\f\r;&|)<>]|(\n|$)))'; then
    GR_DENY_ID=gate-verdict-ancestor-write
    GR_DENY_REASON=$'Blocked a command that names the Trellis home, its state directory or a path under it, which holds the process-gate verdict store — only read-only tools may name them; an operator moves, removes or replaces them outside the agent.'
    GR_DENY_JSON=$'"Blocked a command that names the Trellis home, its state directory or a path under it, which holds the process-gate verdict store — only read-only tools may name them; an operator moves, removes or replaces them outside the agent."'
    return 0
  fi
  _gr_lines_of "$2"
  # gh-write-not-simple
  _gr_icase 0
  _gr_loose_done=''
  _gr_gh_input
  if { [ "${#_gr_lines[@]}" -gt 1 ] || { _gr_m $'\\\\|[$`]|^([^\'";&|()<>#{}*?]|\'[^\']*\'|"[^"]*")*([;&|()<>#{}*?]|\\[)|^([^\'"]|\'[^\']*\'|"[^"]*")*(\'[^\']*|"[^"]*)$' $'\\\\|[$`]|(^|\n)([^\'";&|()<>#{}*?]|\'[^\']*\'|"[^"]*")*([;&|()<>#{}*?]|\\[)|(^|\n)([^\'"]|\'[^\']*\'|"[^"]*")*(\'[^\']*|"[^"]*)(\n|$)'; }; } && _gr_loose_m '(^|[^A-Za-z0-9_.-])[Gg][Hh]([^A-Za-z0-9_.-]|$)' && _gr_loose_m $'(((^|[^A-Za-z0-9_])([Pp][Rr]|[Ii][Ss][Ss][Uu][Ee])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Mm][Ee][Rr][Gg][Ee]|[Cc][Oo][Mm][Mm][Ee][Nn][Tt]|[Rr][Ee][Vv][Ii][Ee][Ww]|[Ee][Dd][Ii][Tt]|[Cc][Ll][Oo][Ss][Ee]|[Rr][Ee][Oo][Pp][Ee][Nn]|[Rr][Ee][Aa][Dd][Yy])([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])([Mm][Ee][Rr][Gg][Ee]|[Cc][Oo][Mm][Mm][Ee][Nn][Tt]|[Rr][Ee][Vv][Ii][Ee][Ww]|[Ee][Dd][Ii][Tt]|[Cc][Ll][Oo][Ss][Ee]|[Rr][Ee][Oo][Pp][Ee][Nn]|[Rr][Ee][Aa][Dd][Yy])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Pp][Rr]|[Ii][Ss][Ss][Uu][Ee])([^A-Za-z0-9_]|$))|((^|[^A-Za-z0-9_])([Aa][Pp][Ii])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Gg][Rr][Aa][Pp][Hh][Qq][Ll]|[Mm][Uu][Tt][Aa][Tt][Ii][Oo][Nn])([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])([Gg][Rr][Aa][Pp][Hh][Qq][Ll]|[Mm][Uu][Tt][Aa][Tt][Ii][Oo][Nn])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Aa][Pp][Ii])([^A-Za-z0-9_]|$))|(^|[^A-Za-z0-9_])([Xx][Aa][Rr][Gg][Ss])([^A-Za-z0-9_]|$)|(((^|[^A-Za-z0-9_])([Aa][Ll][Ii][Aa][Ss])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Ss][Ee][Tt]|[Ii][Mm][Pp][Oo][Rr][Tt]|[Dd][Ee][Ll][Ee][Tt][Ee])([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])([Ss][Ee][Tt]|[Ii][Mm][Pp][Oo][Rr][Tt]|[Dd][Ee][Ll][Ee][Tt][Ee])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Aa][Ll][Ii][Aa][Ss])([^A-Za-z0-9_]|$))|((^|[^A-Za-z0-9_])([Cc][Oo][Nn][Ff][Ii][Gg])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Ss][Ee][Tt])([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])([Ss][Ee][Tt])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Cc][Oo][Nn][Ff][Ii][Gg])([^A-Za-z0-9_]|$))|(^|[^A-Za-z0-9_])([Gg][Hh]_[Ee][Dd][Ii][Tt][Oo][Rr]|[Gg][Ii][Tt]_[Ee][Dd][Ii][Tt][Oo][Rr]|[Ee][Dd][Ii][Tt][Oo][Rr]|[Vv][Ii][Ss][Uu][Aa][Ll]|[Gg][Hh]_[Cc][Oo][Nn][Ff][Ii][Gg]_[Dd][Ii][Rr]|[Xx][Dd][Gg]_[Cc][Oo][Nn][Ff][Ii][Gg]_[Hh][Oo][Mm][Ee]|[Gg][Hh]_[Hh][Oo][Ss][Tt]|[Gg][Hh]_[Rr][Ee][Pp][Oo])=)|(^|[^A-Za-z0-9_-])(-[A-Za-z0-9]*[FfXx]|--[Ff][Ii][Ee][Ll][Dd]|--[Rr][Aa][Ww]-[Ff][Ii][Ee][Ll][Dd]|--[Ii][Nn][Pp][Uu][Tt]|--[Mm][Ee][Tt][Hh][Oo][Dd]|--[Bb][Oo][Dd][Yy]-[Ff][Ii][Ll][Ee]|--[Ee][Dd][Ii][Tt][Oo][Rr]))'; then
    GR_DENY_ID=gh-write-not-simple
    GR_DENY_REASON=$'Blocked a gh write (merge, comment, review, edit, close, reopen, ready, a gh api field, input or method flag, GraphQL, or xargs) that is not one plain command — write it on one line with no backslash, $ (except immediately before a closing quote), backquote, comment, here-document, glob or brace, or ; & | ( ) < >, and quote values only with whole \'...\' or "..." pairs, so the merge and owner-approval rules can read it.'
    GR_DENY_JSON=$'"Blocked a gh write (merge, comment, review, edit, close, reopen, ready, a gh api field, input or method flag, GraphQL, or xargs) that is not one plain command — write it on one line with no backslash, $ (except immediately before a closing quote), backquote, comment, here-document, glob or brace, or ; & | ( ) < >, and quote values only with whole \'...\' or \\"...\\" pairs, so the merge and owner-approval rules can read it."'
    return 0
  fi
  # gh-write-config
  if _gr_m $'[^ \t\n\v\f\r]' $'[^ \t\n\v\f\r]' && _gr_loose_m '(^|[^A-Za-z0-9_.-])[Gg][Hh]([^A-Za-z0-9_.-]|$)' && _gr_loose_m $'(((^|[^A-Za-z0-9_])([Aa][Ll][Ii][Aa][Ss])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Ss][Ee][Tt]|[Ii][Mm][Pp][Oo][Rr][Tt]|[Dd][Ee][Ll][Ee][Tt][Ee])([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])([Ss][Ee][Tt]|[Ii][Mm][Pp][Oo][Rr][Tt]|[Dd][Ee][Ll][Ee][Tt][Ee])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Aa][Ll][Ii][Aa][Ss])([^A-Za-z0-9_]|$))|((^|[^A-Za-z0-9_])([Cc][Oo][Nn][Ff][Ii][Gg])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Ss][Ee][Tt])([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])([Ss][Ee][Tt])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Cc][Oo][Nn][Ff][Ii][Gg])([^A-Za-z0-9_]|$))|(^|[^A-Za-z0-9_])([Gg][Hh]_[Ee][Dd][Ii][Tt][Oo][Rr]|[Gg][Ii][Tt]_[Ee][Dd][Ii][Tt][Oo][Rr]|[Ee][Dd][Ii][Tt][Oo][Rr]|[Vv][Ii][Ss][Uu][Aa][Ll]|[Gg][Hh]_[Cc][Oo][Nn][Ff][Ii][Gg]_[Dd][Ii][Rr]|[Xx][Dd][Gg]_[Cc][Oo][Nn][Ff][Ii][Gg]_[Hh][Oo][Mm][Ee]|[Gg][Hh]_[Hh][Oo][Ss][Tt]|[Gg][Hh]_[Rr][Ee][Pp][Oo])=)'; then
    GR_DENY_ID=gh-write-config
    GR_DENY_REASON=$'Blocked gh alias set, import or delete, gh config set, or a GH_EDITOR, GIT_EDITOR, EDITOR, VISUAL, GH_CONFIG_DIR, XDG_CONFIG_HOME, GH_HOST or GH_REPO assignment beside gh — each can turn a plain-looking gh command into a merge or an owner approval; change gh settings by hand.'
    GR_DENY_JSON=$'"Blocked gh alias set, import or delete, gh config set, or a GH_EDITOR, GIT_EDITOR, EDITOR, VISUAL, GH_CONFIG_DIR, XDG_CONFIG_HOME, GH_HOST or GH_REPO assignment beside gh — each can turn a plain-looking gh command into a merge or an owner approval; change gh settings by hand."'
    return 0
  fi
  # gh-editor-body
  if _gr_m $'[^ \t\n\v\f\r]' $'[^ \t\n\v\f\r]' && _gr_loose_m '(^|[^A-Za-z0-9_.-])[Gg][Hh]([^A-Za-z0-9_.-]|$)' && _gr_loose_m $'((^|[^A-Za-z0-9_])([Pp][Rr]|[Ii][Ss][Ss][Uu][Ee])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Cc][Oo][Mm][Mm][Ee][Nn][Tt]|[Rr][Ee][Vv][Ii][Ee][Ww]|[Ee][Dd][Ii][Tt])([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])([Cc][Oo][Mm][Mm][Ee][Nn][Tt]|[Rr][Ee][Vv][Ii][Ee][Ww]|[Ee][Dd][Ii][Tt])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Pp][Rr]|[Ii][Ss][Ss][Uu][Ee])([^A-Za-z0-9_]|$))' && _gr_loose_m '(^|[^A-Za-z0-9_-])(-[A-Za-z]*[Ee][A-Za-z]*|--[Ee][Dd][Ii][Tt][Oo][Rr])([^A-Za-z0-9_.-]|$)'; then
    GR_DENY_ID=gh-editor-body
    GR_DENY_REASON=$'Blocked a gh pr or gh issue comment, review or edit that takes its text from an editor (--editor or -e) — the text cannot be checked for owner approval lines; pass it inline with --body.'
    GR_DENY_JSON=$'"Blocked a gh pr or gh issue comment, review or edit that takes its text from an editor (--editor or -e) — the text cannot be checked for owner approval lines; pass it inline with --body."'
    return 0
  fi
  # gh-unknown-command
  if _gr_m $'[^ \t\n\v\f\r]' $'[^ \t\n\v\f\r]' && _gr_loose_m '(^|[;&|(!] ?|/|[A-Za-z0-9_]=[^ ]* |(^|[^A-Za-z0-9_])([Ee][Nn][Vv]|[Ss][Uu][Dd][Oo]|[Cc][Oo][Mm][Mm][Aa][Nn][Dd]|[Ee][Xx][Ee][Cc]|[Nn][Oo][Hh][Uu][Pp]|[Tt][Ii][Mm][Ee]|[Tt][Hh][Ee][Nn]|[Dd][Oo]|[Ee][Ll][Ss][Ee]|[Xx][Aa][Rr][Gg][Ss])( -[^ ]*)* )[Gg][Hh] ([^ abcdefghilmoprstvw-][^ ]*|a([^ cglptu][^ ]*|c([^ ct][^ ]*|c([^ e][^ ]*|e([^ s][^ ]*|s([^ s][^ ]*|s([^ i][^ ]*|i([^ b][^ ]*|b([^ i][^ ]*|i([^ l][^ ]*|l([^ i][^ ]*|i([^ t][^ ]*|t([^ y][^ ]*|y([^ ][^ ]*))?)?)?)?)?)?)?)?)?)?|t([^ i][^ ]*|i([^ o][^ ]*|o([^ n][^ ]*|n([^ s][^ ]*|s([^ ][^ ]*))?)?)?)?)?|g([^ e][^ ]*|e([^ n][^ ]*|n([^ t][^ ]*|t([^ -][^ ]*|-([^ t][^ ]*|t([^ a][^ ]*|a([^ s][^ ]*|s([^ k][^ ]*|k([^ ][^ ]*))?)?)?)?)?)?)?)?|l([^ i][^ ]*|i([^ a][^ ]*|a([^ s][^ ]*|s([^ ][^ ]*))?)?)?|p([^ i][^ ]*|i([^ ][^ ]*))?|t([^ t][^ ]*|t([^ e][^ ]*|e([^ s][^ ]*|s([^ t][^ ]*|t([^ a][^ ]*|a([^ t][^ ]*|t([^ i][^ ]*|i([^ o][^ ]*|o([^ n][^ ]*|n([^ ][^ ]*))?)?)?)?)?)?)?)?)?|u([^ t][^ ]*|t([^ h][^ ]*|h([^ ][^ ]*))?)?)?|b([^ r][^ ]*|r([^ o][^ ]*|o([^ w][^ ]*|w([^ s][^ ]*|s([^ e][^ ]*|e([^ ][^ ]*))?)?)?)?)?|c([^ aos][^ ]*|a([^ c][^ ]*|c([^ h][^ ]*|h([^ e][^ ]*|e([^ ][^ ]*))?)?)?|o([^ dmnp][^ ]*|d([^ e][^ ]*|e([^ s][^ ]*|s([^ p][^ ]*|p([^ a][^ ]*|a([^ c][^ ]*|c([^ e][^ ]*|e([^ ][^ ]*))?)?)?)?)?)?|m([^ p][^ ]*|p([^ l][^ ]*|l([^ e][^ ]*|e([^ t][^ ]*|t([^ i][^ ]*|i([^ o][^ ]*|o([^ n][^ ]*|n([^ ][^ ]*))?)?)?)?)?)?)?|n([^ f][^ ]*|f([^ i][^ ]*|i([^ g][^ ]*|g([^ ][^ ]*))?)?)?|p([^ i][^ ]*|i([^ l][^ ]*|l([^ o][^ ]*|o([^ t][^ ]*|t([^ ][^ ]*))?)?)?)?)?|s([^ ][^ ]*))?|d([^ i][^ ]*|i([^ s][^ ]*|s([^ c][^ ]*|c([^ u][^ ]*|u([^ s][^ ]*|s([^ s][^ ]*|s([^ i][^ ]*|i([^ o][^ ]*|o([^ n][^ ]*|n([^ ][^ ]*))?)?)?)?)?)?)?)?)?|e([^ nvx][^ ]*|v([^ e][^ ]*|e([^ n][^ ]*|n([^ t][^ ]*|t([^ ][^ ]*))?)?)?|n([^ v][^ ]*|v([^ i][^ ]*|i([^ r][^ ]*|r([^ o][^ ]*|o([^ n][^ ]*|n([^ m][^ ]*|m([^ e][^ ]*|e([^ n][^ ]*|n([^ t][^ ]*|t([^ ][^ ]*))?)?)?)?)?)?)?)?)?|x([^ it][^ ]*|i([^ t][^ ]*|t([^ -][^ ]*|-([^ c][^ ]*|c([^ o][^ ]*|o([^ d][^ ]*|d([^ e][^ ]*|e([^ s][^ ]*|s([^ ][^ ]*))?)?)?)?)?)?)?|t([^ e][^ ]*|e([^ n][^ ]*|n([^ s][^ ]*|s([^ i][^ ]*|i([^ o][^ ]*|o([^ n][^ ]*|n([^ s][^ ]*|s([^ ][^ ]*)))?)?)?)?)?))?)?|f([^ o][^ ]*|o([^ r][^ ]*|r([^ m][^ ]*|m([^ a][^ ]*|a([^ t][^ ]*|t([^ t][^ ]*|t([^ i][^ ]*|i([^ n][^ ]*|n([^ g][^ ]*|g([^ ][^ ]*))?)?)?)?)?)?)?)?)?|g([^ ip][^ ]*|i([^ s][^ ]*|s([^ t][^ ]*|t([^ ][^ ]*))?)?|p([^ g][^ ]*|g([^ -][^ ]*|-([^ k][^ ]*|k([^ e][^ ]*|e([^ y][^ ]*|y([^ ][^ ]*))?)?)?)?)?)?|h([^ e][^ ]*|e([^ l][^ ]*|l([^ p][^ ]*|p([^ ][^ ]*))?)?)?|i([^ s][^ ]*|s([^ s][^ ]*|s([^ u][^ ]*|u([^ e][^ ]*|e([^ ][^ ]*))?)?)?)?|l([^ ai][^ ]*|a([^ b][^ ]*|b([^ e][^ ]*|e([^ l][^ ]*|l([^ ][^ ]*))?)?)?|i([^ c][^ ]*|c([^ e][^ ]*|e([^ n][^ ]*|n([^ s][^ ]*|s([^ e][^ ]*|e([^ s][^ ]*|s([^ ][^ ]*))?)?)?)?)?)?)?|m([^ i][^ ]*|i([^ n][^ ]*|n([^ t][^ ]*|t([^ t][^ ]*|t([^ y][^ ]*|y([^ ][^ ]*))?)?)?)?)?|o([^ r][^ ]*|r([^ g][^ ]*|g([^ ][^ ]*))?)?|p([^ r][^ ]*|r([^ eo][^ ]*|e([^ v][^ ]*|v([^ i][^ ]*|i([^ e][^ ]*|e([^ w][^ ]*|w([^ ][^ ]*))?)?)?)?|o([^ j][^ ]*|j([^ e][^ ]*|e([^ c][^ ]*|c([^ t][^ ]*|t([^ ][^ ]*))?)?)?)?))?|r([^ esu][^ ]*|e([^ flp][^ ]*|f([^ e][^ ]*|e([^ r][^ ]*|r([^ e][^ ]*|e([^ n][^ ]*|n([^ c][^ ]*|c([^ e][^ ]*|e([^ ][^ ]*))?)?)?)?)?)?|l([^ e][^ ]*|e([^ a][^ ]*|a([^ s][^ ]*|s([^ e][^ ]*|e([^ ][^ ]*))?)?)?)?|p([^ o][^ ]*|o([^ ][^ ]*))?)?|s([^ ][^ ]*)|u([^ ln][^ ]*|l([^ e][^ ]*|e([^ s][^ ]*|s([^ e][^ ]*|e([^ t][^ ]*|t([^ ][^ ]*))?)?)?)?|n([^ ][^ ]*))?)?|s([^ ekst][^ ]*|e([^ ac][^ ]*|a([^ r][^ ]*|r([^ c][^ ]*|c([^ h][^ ]*|h([^ ][^ ]*))?)?)?|c([^ r][^ ]*|r([^ e][^ ]*|e([^ t][^ ]*|t([^ ][^ ]*))?)?)?)?|k([^ i][^ ]*|i([^ l][^ ]*|l([^ l][^ ]*|l([^ ][^ ]*))?)?)?|s([^ h][^ ]*|h([^ -][^ ]*|-([^ k][^ ]*|k([^ e][^ ]*|e([^ y][^ ]*|y([^ ][^ ]*))?)?)?)?)?|t([^ a][^ ]*|a([^ t][^ ]*|t([^ u][^ ]*|u([^ s][^ ]*|s([^ ][^ ]*))?)?)?)?)?|t([^ e][^ ]*|e([^ l][^ ]*|l([^ e][^ ]*|e([^ m][^ ]*|m([^ e][^ ]*|e([^ t][^ ]*|t([^ r][^ ]*|r([^ y][^ ]*|y([^ ][^ ]*))?)?)?)?)?)?)?)?|v([^ ae][^ ]*|a([^ r][^ ]*|r([^ i][^ ]*|i([^ a][^ ]*|a([^ b][^ ]*|b([^ l][^ ]*|l([^ e][^ ]*|e([^ ][^ ]*))?)?)?)?)?)?|e([^ r][^ ]*|r([^ s][^ ]*|s([^ i][^ ]*|i([^ o][^ ]*|o([^ n][^ ]*|n([^ ][^ ]*))?)?)?)?)?)?|w([^ o][^ ]*|o([^ r][^ ]*|r([^ k][^ ]*|k([^ f][^ ]*|f([^ l][^ ]*|l([^ o][^ ]*|o([^ w][^ ]*|w([^ ][^ ]*))?)?)?)?)?)?)?)( |$)'; then
    GR_DENY_ID=gh-unknown-command
    GR_DENY_REASON=$'Blocked gh with a first word that is not a gh command — it may be an alias or an extension, which can merge or post approvals; use the gh command itself.'
    GR_DENY_JSON=$'"Blocked gh with a first word that is not a gh command — it may be an alias or an extension, which can merge or post approvals; use the gh command itself."'
    return 0
  fi
  # gh-escaped-word
  if _gr_m $'[$]\'([^\']|\\\\\')*(\\\\(x|u|U|c|[0-7])|$)|[$]\\\\$' $'[$]\'([^\']|\\\\\')*(\\\\(x|u|U|c|[0-7])|(\n|$))|[$]\\\\(\n|$)' && _gr_loose_m '(^|[^A-Za-z0-9_.-])([Gg][Hh]|[Gg][?*]+|[?*]+[Hh]|[?*][?*]+|\*)([^A-Za-z0-9_.-]|$)|\[|,|\.\.' && _gr_loose_m $'(^|[^A-Za-z0-9_.-])[Gg][Hh]([^A-Za-z0-9_.-]|$)|(((^|[^A-Za-z0-9_])([Pp][Rr]|[Ii][Ss][Ss][Uu][Ee])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Mm][Ee][Rr][Gg][Ee]|[Cc][Oo][Mm][Mm][Ee][Nn][Tt]|[Rr][Ee][Vv][Ii][Ee][Ww]|[Ee][Dd][Ii][Tt]|[Cc][Ll][Oo][Ss][Ee]|[Rr][Ee][Oo][Pp][Ee][Nn]|[Rr][Ee][Aa][Dd][Yy])([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])([Mm][Ee][Rr][Gg][Ee]|[Cc][Oo][Mm][Mm][Ee][Nn][Tt]|[Rr][Ee][Vv][Ii][Ee][Ww]|[Ee][Dd][Ii][Tt]|[Cc][Ll][Oo][Ss][Ee]|[Rr][Ee][Oo][Pp][Ee][Nn]|[Rr][Ee][Aa][Dd][Yy])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Pp][Rr]|[Ii][Ss][Ss][Uu][Ee])([^A-Za-z0-9_]|$))|((^|[^A-Za-z0-9_])([Aa][Pp][Ii])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Gg][Rr][Aa][Pp][Hh][Qq][Ll]|[Mm][Uu][Tt][Aa][Tt][Ii][Oo][Nn])([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])([Gg][Rr][Aa][Pp][Hh][Qq][Ll]|[Mm][Uu][Tt][Aa][Tt][Ii][Oo][Nn])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Aa][Pp][Ii])([^A-Za-z0-9_]|$))|(^|[^A-Za-z0-9_])([Xx][Aa][Rr][Gg][Ss])([^A-Za-z0-9_]|$)|(((^|[^A-Za-z0-9_])([Aa][Ll][Ii][Aa][Ss])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Ss][Ee][Tt]|[Ii][Mm][Pp][Oo][Rr][Tt]|[Dd][Ee][Ll][Ee][Tt][Ee])([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])([Ss][Ee][Tt]|[Ii][Mm][Pp][Oo][Rr][Tt]|[Dd][Ee][Ll][Ee][Tt][Ee])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Aa][Ll][Ii][Aa][Ss])([^A-Za-z0-9_]|$))|((^|[^A-Za-z0-9_])([Cc][Oo][Nn][Ff][Ii][Gg])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Ss][Ee][Tt])([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])([Ss][Ee][Tt])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Cc][Oo][Nn][Ff][Ii][Gg])([^A-Za-z0-9_]|$))|(^|[^A-Za-z0-9_])([Gg][Hh]_[Ee][Dd][Ii][Tt][Oo][Rr]|[Gg][Ii][Tt]_[Ee][Dd][Ii][Tt][Oo][Rr]|[Ee][Dd][Ii][Tt][Oo][Rr]|[Vv][Ii][Ss][Uu][Aa][Ll]|[Gg][Hh]_[Cc][Oo][Nn][Ff][Ii][Gg]_[Dd][Ii][Rr]|[Xx][Dd][Gg]_[Cc][Oo][Nn][Ff][Ii][Gg]_[Hh][Oo][Mm][Ee]|[Gg][Hh]_[Hh][Oo][Ss][Tt]|[Gg][Hh]_[Rr][Ee][Pp][Oo])=)|(^|[^A-Za-z0-9_-])(-[A-Za-z0-9]*[FfXx]|--[Ff][Ii][Ee][Ll][Dd]|--[Rr][Aa][Ww]-[Ff][Ii][Ee][Ll][Dd]|--[Ii][Nn][Pp][Uu][Tt]|--[Mm][Ee][Tt][Hh][Oo][Dd]|--[Bb][Oo][Dd][Yy]-[Ff][Ii][Ll][Ee]|--[Ee][Dd][Ii][Tt][Oo][Rr]))'; then
    GR_DENY_ID=gh-escaped-word
    GR_DENY_REASON=$'Blocked a gh command or write next to a $\'...\' string with a character escape (\\x, \\u, \\U, \\c or octal), which can spell gh or its subcommand — spell the command plainly.'
    GR_DENY_JSON=$'"Blocked a gh command or write next to a $\'...\' string with a character escape (\\\\x, \\\\u, \\\\U, \\\\c or octal), which can spell gh or its subcommand — spell the command plainly."'
    return 0
  fi
  # gh-brace-word
  if _gr_m $'^([^\'"{*?]|\'[^\']*\'|"[^"]*")*([{*?]|\\[)' $'(^|\n)([^\'"{*?]|\'[^\']*\'|"[^"]*")*([{*?]|\\[)' && _gr_m $'(^|[^A-Za-z0-9_.-])[Gg][\'"]*[Hh]([^A-Za-z0-9_.-]|$)|(^|[^A-Za-z0-9_.-])([Gg][?*]+|[?*]+[Hh]|[?*][?*]+)([^A-Za-z0-9_.-]|$)|(^|[;&|(!] ?|/bin/|\\./)\\*([^A-Za-z0-9_./-]|$)|\\[[^ \t\n]+[Hh]|[Gg]\\[[^ \t\n]+|\\[[^ \t\n]+\\[|\\{[^ \t\n{}]*(,|\\.\\.)[^ \t\n{}]*[}][Hh]|[Gg]\\{[^ \t\n{}]*(,|\\.\\.)[^ \t\n{}]*[}]|\\{[^ \t\n{}]*(,|\\.\\.)[^ \t\n{}]*[}]\\{[^ \t\n{}]*(,|\\.\\.)[^ \t\n{}]*[}]|(^|[^A-Za-z0-9_.-])\\{[^ \t\n{}]*[Gg][Hh][^ \t\n{}]*[}]' $'((^|\n)|[^A-Za-z0-9_.-])[Gg][\'"]*[Hh]([^A-Za-z0-9_.-]|(\n|$))|((^|\n)|[^A-Za-z0-9_.-])([Gg][?*]+|[?*]+[Hh]|[?*][?*]+)([^A-Za-z0-9_.-]|(\n|$))|((^|\n)|[;&|(!] ?|/bin/|\\./)\\*([^A-Za-z0-9_./-]|(\n|$))|\\[[^ \t\n]+[Hh]|[Gg]\\[[^ \t\n]+|\\[[^ \t\n]+\\[|\\{[^ \t\n{}]*(,|\\.\\.)[^ \t\n{}]*[}][Hh]|[Gg]\\{[^ \t\n{}]*(,|\\.\\.)[^ \t\n{}]*[}]|\\{[^ \t\n{}]*(,|\\.\\.)[^ \t\n{}]*[}]\\{[^ \t\n{}]*(,|\\.\\.)[^ \t\n{}]*[}]|((^|\n)|[^A-Za-z0-9_.-])\\{[^ \t\n{}]*[Gg][Hh][^ \t\n{}]*[}]' && _gr_loose_m $'(^|[^A-Za-z0-9_.-])[Gg][Hh]([^A-Za-z0-9_.-]|$)|(((^|[^A-Za-z0-9_])([Pp][Rr]|[Ii][Ss][Ss][Uu][Ee])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Mm][Ee][Rr][Gg][Ee]|[Cc][Oo][Mm][Mm][Ee][Nn][Tt]|[Rr][Ee][Vv][Ii][Ee][Ww]|[Ee][Dd][Ii][Tt]|[Cc][Ll][Oo][Ss][Ee]|[Rr][Ee][Oo][Pp][Ee][Nn]|[Rr][Ee][Aa][Dd][Yy])([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])([Mm][Ee][Rr][Gg][Ee]|[Cc][Oo][Mm][Mm][Ee][Nn][Tt]|[Rr][Ee][Vv][Ii][Ee][Ww]|[Ee][Dd][Ii][Tt]|[Cc][Ll][Oo][Ss][Ee]|[Rr][Ee][Oo][Pp][Ee][Nn]|[Rr][Ee][Aa][Dd][Yy])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Pp][Rr]|[Ii][Ss][Ss][Uu][Ee])([^A-Za-z0-9_]|$))|((^|[^A-Za-z0-9_])([Aa][Pp][Ii])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Gg][Rr][Aa][Pp][Hh][Qq][Ll]|[Mm][Uu][Tt][Aa][Tt][Ii][Oo][Nn])([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])([Gg][Rr][Aa][Pp][Hh][Qq][Ll]|[Mm][Uu][Tt][Aa][Tt][Ii][Oo][Nn])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Aa][Pp][Ii])([^A-Za-z0-9_]|$))|(^|[^A-Za-z0-9_])([Xx][Aa][Rr][Gg][Ss])([^A-Za-z0-9_]|$)|(((^|[^A-Za-z0-9_])([Aa][Ll][Ii][Aa][Ss])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Ss][Ee][Tt]|[Ii][Mm][Pp][Oo][Rr][Tt]|[Dd][Ee][Ll][Ee][Tt][Ee])([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])([Ss][Ee][Tt]|[Ii][Mm][Pp][Oo][Rr][Tt]|[Dd][Ee][Ll][Ee][Tt][Ee])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Aa][Ll][Ii][Aa][Ss])([^A-Za-z0-9_]|$))|((^|[^A-Za-z0-9_])([Cc][Oo][Nn][Ff][Ii][Gg])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Ss][Ee][Tt])([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])([Ss][Ee][Tt])([^A-Za-z0-9_][^\n]*)?[^A-Za-z0-9_]([Cc][Oo][Nn][Ff][Ii][Gg])([^A-Za-z0-9_]|$))|(^|[^A-Za-z0-9_])([Gg][Hh]_[Ee][Dd][Ii][Tt][Oo][Rr]|[Gg][Ii][Tt]_[Ee][Dd][Ii][Tt][Oo][Rr]|[Ee][Dd][Ii][Tt][Oo][Rr]|[Vv][Ii][Ss][Uu][Aa][Ll]|[Gg][Hh]_[Cc][Oo][Nn][Ff][Ii][Gg]_[Dd][Ii][Rr]|[Xx][Dd][Gg]_[Cc][Oo][Nn][Ff][Ii][Gg]_[Hh][Oo][Mm][Ee]|[Gg][Hh]_[Hh][Oo][Ss][Tt]|[Gg][Hh]_[Rr][Ee][Pp][Oo])=)|(^|[^A-Za-z0-9_-])(-[A-Za-z0-9]*[FfXx]|--[Ff][Ii][Ee][Ll][Dd]|--[Rr][Aa][Ww]-[Ff][Ii][Ee][Ll][Dd]|--[Ii][Nn][Pp][Uu][Tt]|--[Mm][Ee][Tt][Hh][Oo][Dd]|--[Bb][Oo][Dd][Yy]-[Ff][Ii][Ll][Ee]|--[Ee][Dd][Ii][Tt][Oo][Rr]))'; then
    GR_DENY_ID=gh-brace-word
    GR_DENY_REASON=$'Blocked a gh command or write with an unquoted { * ? or [ — brace expansion and globs can spell gh, a subcommand or a flag the guard cannot read; write the words out, or quote them.'
    GR_DENY_JSON=$'"Blocked a gh command or write with an unquoted { * ? or [ — brace expansion and globs can spell gh, a subcommand or a flag the guard cannot read; write the words out, or quote them."'
    return 0
  fi
  # gh-pr-merge
  _gr_unquoted "$_gr_cmd"; _gr_lines_of "$_gr_unq"
  if _gr_m $'(^|[^A-Za-z0-9_.-])[Gg][Hh]([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+pr([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+merge([ \t\n\v\f\r]|[;&|)]|$)' $'((^|\n)|[^A-Za-z0-9_.-])[Gg][Hh]([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+pr([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+merge([ \t\n\v\f\r]|[;&|)]|(\n|$))'; then
    GR_DENY_ID=gh-pr-merge
    GR_DENY_REASON=$'Blocked gh pr merge — agents merge only through `trellis merge <pr>`, which queues the PR for the laptop merge queue or runs the full gate (Spec 087 W15).'
    GR_DENY_JSON=$'"Blocked gh pr merge — agents merge only through `trellis merge <pr>`, which queues the PR for the laptop merge queue or runs the full gate (Spec 087 W15)."'
    return 0
  fi
  # gh-api-merge-endpoint
  if _gr_m $'(^|[^A-Za-z0-9_.-])[Gg][Hh]([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+api([^A-Za-z0-9_-]|$)' $'((^|\n)|[^A-Za-z0-9_.-])[Gg][Hh]([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+api([^A-Za-z0-9_-]|(\n|$))' && _gr_m $'(pulls/[^/ \t]+/merge([^A-Za-z0-9_-]|$)|/merges([^A-Za-z0-9_-]|$)|/merge-upstream([^A-Za-z0-9_-]|$)|git/refs|statuses/|check-runs)' $'(pulls/[^/ \t]+/merge([^A-Za-z0-9_-]|(\n|$))|/merges([^A-Za-z0-9_-]|(\n|$))|/merge-upstream([^A-Za-z0-9_-]|(\n|$))|git/refs|statuses/|check-runs)'; then
    GR_DENY_ID=gh-api-merge-endpoint
    GR_DENY_REASON=$'Blocked gh api on a pull-request merge, branch merge, git ref, commit status or check-run endpoint, whatever the method — agents merge only through `trellis merge <pr>`, and only the laptop merge check posts statuses; read a PR\'s state with gh pr view and statuses with commits/<sha>/statuses (Spec 087 W15).'
    GR_DENY_JSON=$'"Blocked gh api on a pull-request merge, branch merge, git ref, commit status or check-run endpoint, whatever the method — agents merge only through `trellis merge <pr>`, and only the laptop merge check posts statuses; read a PR\'s state with gh pr view and statuses with commits/<sha>/statuses (Spec 087 W15)."'
    return 0
  fi
  # gh-api-graphql-mutation
  if _gr_m $'(^|[^A-Za-z0-9_.-])[Gg][Hh]([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+api([^A-Za-z0-9_-]|$)' $'((^|\n)|[^A-Za-z0-9_.-])[Gg][Hh]([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+api([^A-Za-z0-9_-]|(\n|$))' && _gr_m $'[ \t/]graphql([^A-Za-z0-9_]|$)' $'[ \t/]graphql([^A-Za-z0-9_]|(\n|$))' && _gr_m '(^|[^A-Za-z0-9_])[Mm][Uu][Tt][Aa][Tt][Ii][Oo][Nn]([^A-Za-z0-9_]|$)' $'((^|\n)|[^A-Za-z0-9_])[Mm][Uu][Tt][Aa][Tt][Ii][Oo][Nn]([^A-Za-z0-9_]|(\n|$))'; then
    GR_DENY_ID=gh-api-graphql-mutation
    GR_DENY_REASON=$'Blocked a GraphQL mutation through gh api — mutations can merge, move refs, post statuses or write comments; agents merge only through `trellis merge <pr>` and comment with gh pr comment (Spec 087 W15).'
    GR_DENY_JSON=$'"Blocked a GraphQL mutation through gh api — mutations can merge, move refs, post statuses or write comments; agents merge only through `trellis merge <pr>` and comment with gh pr comment (Spec 087 W15)."'
    return 0
  fi
  # gh-api-graphql-opaque
  if _gr_m $'(^|[^A-Za-z0-9_.-])[Gg][Hh]([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+api([^A-Za-z0-9_-]|$)' $'((^|\n)|[^A-Za-z0-9_.-])[Gg][Hh]([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+api([^A-Za-z0-9_-]|(\n|$))' && _gr_m $'[ \t/]graphql([^A-Za-z0-9_]|$)' $'[ \t/]graphql([^A-Za-z0-9_]|(\n|$))' && _gr_m $'((^|[ \t\n\v\f\r])(-[A-Za-z]*F|--field|--input)|[$]|`)' $'(((^|\n)|[ \t\n\v\f\r])(-[A-Za-z]*F|--field|--input)|[$]|`)'; then
    GR_DENY_ID=gh-api-graphql-opaque
    GR_DENY_REASON=$'Blocked a GraphQL call whose query comes from a file, --input, a variable or a command substitution — its mutations cannot be checked; pass the query inline.'
    GR_DENY_JSON=$'"Blocked a GraphQL call whose query comes from a file, --input, a variable or a command substitution — its mutations cannot be checked; pass the query inline."'
    return 0
  fi
  # gh-pr-owner-approval
  if _gr_m $'(^|[^A-Za-z0-9_.-])[Gg][Hh]([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+(pr|issue)([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+(comment|review|edit)([ \t\n\v\f\r]|[;&|)]|$)' $'((^|\n)|[^A-Za-z0-9_.-])[Gg][Hh]([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+(pr|issue)([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+(comment|review|edit)([ \t\n\v\f\r]|[;&|)]|(\n|$))' && _gr_m '(gate-config-approved:|owner-approved:)' '(gate-config-approved:|owner-approved:)'; then
    GR_DENY_ID=gh-pr-owner-approval
    GR_DENY_REASON=$'Blocked a gh pr or gh issue comment, review or edit carrying an owner approval — only the owner writes gate-config-approved: or owner-approved: lines.'
    GR_DENY_JSON=$'"Blocked a gh pr or gh issue comment, review or edit carrying an owner approval — only the owner writes gate-config-approved: or owner-approved: lines."'
    return 0
  fi
  # gh-comment-opaque-body
  if _gr_m $'(^|[^A-Za-z0-9_.-])[Gg][Hh]([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+(pr|issue)([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+(comment|review|edit)([ \t\n\v\f\r]|[;&|)]|$)' $'((^|\n)|[^A-Za-z0-9_.-])[Gg][Hh]([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+(pr|issue)([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+(comment|review|edit)([ \t\n\v\f\r]|[;&|)]|(\n|$))' && _gr_m $'((^|[ \t\n\v\f\r])(--body-file|-[A-Za-z]*F)|[$]|`)' $'(((^|\n)|[ \t\n\v\f\r])(--body-file|-[A-Za-z]*F)|[$]|`)'; then
    GR_DENY_ID=gh-comment-opaque-body
    GR_DENY_REASON=$'Blocked a gh pr or gh issue comment, review or edit whose text comes from a file, a variable or a command substitution — it cannot be checked for owner approval lines; pass the text inline with --body, and leave out backquotes and $ unless the $ immediately precedes a closing quote.'
    GR_DENY_JSON=$'"Blocked a gh pr or gh issue comment, review or edit whose text comes from a file, a variable or a command substitution — it cannot be checked for owner approval lines; pass the text inline with --body, and leave out backquotes and $ unless the $ immediately precedes a closing quote."'
    return 0
  fi
  # gh-api-owner-approval
  if _gr_m $'(^|[^A-Za-z0-9_.-])[Gg][Hh]([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+api([^A-Za-z0-9_-]|$)' $'((^|\n)|[^A-Za-z0-9_.-])[Gg][Hh]([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+api([^A-Za-z0-9_-]|(\n|$))' && _gr_m $'(issues/[^/ \t]+/comments|issues/comments|pulls/[^/ \t]+/(reviews|comments)|pulls/comments)' $'(issues/[^/ \t]+/comments|issues/comments|pulls/[^/ \t]+/(reviews|comments)|pulls/comments)' && _gr_m $'(^|[ \t\n\v\f\r])(-[A-Za-z]*X[ \t]*=?[ \t]*([Pp][Oo][Ss][Tt]|[Pp][Uu][Tt]|[Pp][Aa][Tt][Cc][Hh]|[Dd][Ee][Ll][Ee][Tt][Ee])|--method([ \t]+|=)([Pp][Oo][Ss][Tt]|[Pp][Uu][Tt]|[Pp][Aa][Tt][Cc][Hh]|[Dd][Ee][Ll][Ee][Tt][Ee])|-[A-Za-z]*[fF]|--field|--raw-field|--input)' $'((^|\n)|[ \t\n\v\f\r])(-[A-Za-z]*X[ \t]*=?[ \t]*([Pp][Oo][Ss][Tt]|[Pp][Uu][Tt]|[Pp][Aa][Tt][Cc][Hh]|[Dd][Ee][Ll][Ee][Tt][Ee])|--method([ \t]+|=)([Pp][Oo][Ss][Tt]|[Pp][Uu][Tt]|[Pp][Aa][Tt][Cc][Hh]|[Dd][Ee][Ll][Ee][Tt][Ee])|-[A-Za-z]*[fF]|--field|--raw-field|--input)' && _gr_m '(gate-config-approved:|owner-approved:)' '(gate-config-approved:|owner-approved:)'; then
    GR_DENY_ID=gh-api-owner-approval
    GR_DENY_REASON=$'Blocked a gh api comment or review write carrying an owner approval — only the owner writes gate-config-approved: or owner-approved: lines.'
    GR_DENY_JSON=$'"Blocked a gh api comment or review write carrying an owner approval — only the owner writes gate-config-approved: or owner-approved: lines."'
    return 0
  fi
  # gh-api-comment-opaque
  if _gr_m $'(^|[^A-Za-z0-9_.-])[Gg][Hh]([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+api([^A-Za-z0-9_-]|$)' $'((^|\n)|[^A-Za-z0-9_.-])[Gg][Hh]([ \t\n\v\f\r]+-[^ \t\n\v\f\r]*([ \t\n\v\f\r]+[^- \t\n\v\f\r][^ \t\n\v\f\r]*)?)*[ \t\n\v\f\r]+api([^A-Za-z0-9_-]|(\n|$))' && _gr_m $'(issues/[^/ \t]+/comments|issues/comments|pulls/[^/ \t]+/(reviews|comments)|pulls/comments)' $'(issues/[^/ \t]+/comments|issues/comments|pulls/[^/ \t]+/(reviews|comments)|pulls/comments)' && _gr_m $'(^|[ \t\n\v\f\r])(-[A-Za-z]*X[ \t]*=?[ \t]*([Pp][Oo][Ss][Tt]|[Pp][Uu][Tt]|[Pp][Aa][Tt][Cc][Hh]|[Dd][Ee][Ll][Ee][Tt][Ee])|--method([ \t]+|=)([Pp][Oo][Ss][Tt]|[Pp][Uu][Tt]|[Pp][Aa][Tt][Cc][Hh]|[Dd][Ee][Ll][Ee][Tt][Ee])|-[A-Za-z]*[fF]|--field|--raw-field|--input)' $'((^|\n)|[ \t\n\v\f\r])(-[A-Za-z]*X[ \t]*=?[ \t]*([Pp][Oo][Ss][Tt]|[Pp][Uu][Tt]|[Pp][Aa][Tt][Cc][Hh]|[Dd][Ee][Ll][Ee][Tt][Ee])|--method([ \t]+|=)([Pp][Oo][Ss][Tt]|[Pp][Uu][Tt]|[Pp][Aa][Tt][Cc][Hh]|[Dd][Ee][Ll][Ee][Tt][Ee])|-[A-Za-z]*[fF]|--field|--raw-field|--input)' && _gr_m $'((^|[ \t\n\v\f\r])(-[A-Za-z]*F|--field|--input)|[$]|`)' $'(((^|\n)|[ \t\n\v\f\r])(-[A-Za-z]*F|--field|--input)|[$]|`)'; then
    GR_DENY_ID=gh-api-comment-opaque
    GR_DENY_REASON=$'Blocked a gh api comment or review write whose body comes from a file, --input, a variable or a command substitution — it cannot be checked for owner approval lines; pass the body inline with -f and leave out backquotes and $ unless the $ immediately precedes a closing quote.'
    GR_DENY_JSON=$'"Blocked a gh api comment or review write whose body comes from a file, --input, a variable or a command substitution — it cannot be checked for owner approval lines; pass the body inline with -f and leave out backquotes and $ unless the $ immediately precedes a closing quote."'
    return 0
  fi
  # git-clean-force
  _gr_loose_done=''
  _gr_cmd=$2; _gr_lines_of "$2"
  if _gr_m $'(^|[ \t\n\v\f\r;&|(`{])([^ \t\n\v\f\r;&|(`{]*/)?["\']?git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(clean)["\']?([ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+["\']?(--f(o(r(c(e)?)?)?)?|-[a-zA-Z]*f[a-zA-Z]*)["\']?([ \t\n\v\f\r;&|)`}<>]|$)' $'((^|\n)|[ \t\n\v\f\r;&|(`{])([^ \t\n\v\f\r;&|(`{]*/)?["\']?git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(clean)["\']?([ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+["\']?(--f(o(r(c(e)?)?)?)?|-[a-zA-Z]*f[a-zA-Z]*)["\']?([ \t\n\v\f\r;&|)`}<>]|(\n|$))'; then
    GR_DENY_ID=git-clean-force
    GR_DENY_REASON=$'Blocked git clean with force — it deletes untracked files, including another session\'s in a shared worktree. Run manually if intentional; dry runs (git clean -n) stay allowed.'
    GR_DENY_JSON=$'"Blocked git clean with force — it deletes untracked files, including another session\'s in a shared worktree. Run manually if intentional; dry runs (git clean -n) stay allowed."'
    return 0
  fi
  # git-checkout-dot
  if _gr_m $'(^|[ \t\n\v\f\r;&|(`{])([^ \t\n\v\f\r;&|(`{]*/)?["\']?git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(checkout)["\']?([ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+["\']?([.](/+[.])*/*|:/+|:[(]top[)]/*)["\']?([ \t\n\v\f\r;&|)`}<>]|$)' $'((^|\n)|[ \t\n\v\f\r;&|(`{])([^ \t\n\v\f\r;&|(`{]*/)?["\']?git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(checkout)["\']?([ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+["\']?([.](/+[.])*/*|:/+|:[(]top[)]/*)["\']?([ \t\n\v\f\r;&|)`}<>]|(\n|$))'; then
    GR_DENY_ID=git-checkout-dot
    GR_DENY_REASON=$'Blocked git checkout of the whole tree (., ./, :/ or :(top)) — it discards every uncommitted change, including another session\'s in a shared worktree. Run manually if intentional.'
    GR_DENY_JSON=$'"Blocked git checkout of the whole tree (., ./, :/ or :(top)) — it discards every uncommitted change, including another session\'s in a shared worktree. Run manually if intentional."'
    return 0
  fi
  # git-restore-worktree-dot
  if _gr_m $'(^|[ \t\n\v\f\r;&|(`{])([^ \t\n\v\f\r;&|(`{]*/)?["\']?git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(restore)["\']?([ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+(["\']?(--w(o(r(k(t(r(e(e)?)?)?)?)?)?)?|--so(u(r(c(e)?)?)?)?(=([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|-[a-zA-Z]*[Ws][a-zA-Z]*)["\']?([ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+["\']?([.](/+[.])*/*|:/+|:[(]top[)]/*)|["\']?([.](/+[.])*/*|:/+|:[(]top[)]/*)["\']?([ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+["\']?(--w(o(r(k(t(r(e(e)?)?)?)?)?)?)?|--so(u(r(c(e)?)?)?)?(=([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|-[a-zA-Z]*[Ws][a-zA-Z]*)["\']?)["\']?([ \t\n\v\f\r;&|)`}<>]|$)' $'((^|\n)|[ \t\n\v\f\r;&|(`{])([^ \t\n\v\f\r;&|(`{]*/)?["\']?git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(restore)["\']?([ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+(["\']?(--w(o(r(k(t(r(e(e)?)?)?)?)?)?)?|--so(u(r(c(e)?)?)?)?(=([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|-[a-zA-Z]*[Ws][a-zA-Z]*)["\']?([ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+["\']?([.](/+[.])*/*|:/+|:[(]top[)]/*)|["\']?([.](/+[.])*/*|:/+|:[(]top[)]/*)["\']?([ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+["\']?(--w(o(r(k(t(r(e(e)?)?)?)?)?)?)?|--so(u(r(c(e)?)?)?)?(=([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|-[a-zA-Z]*[Ws][a-zA-Z]*)["\']?)["\']?([ \t\n\v\f\r;&|)`}<>]|(\n|$))'; then
    GR_DENY_ID=git-restore-worktree-dot
    GR_DENY_REASON=$'Blocked git restore --worktree or --source of the whole tree (., ./, :/ or :(top)), before or after the path — it discards every uncommitted change, including another session\'s in a shared worktree, even beside --staged. Run manually if intentional.'
    GR_DENY_JSON=$'"Blocked git restore --worktree or --source of the whole tree (., ./, :/ or :(top)), before or after the path — it discards every uncommitted change, including another session\'s in a shared worktree, even beside --staged. Run manually if intentional."'
    return 0
  fi
  # git-restore-dot
  if _gr_m $'(^|[ \t\n\v\f\r;&|(`{])([^ \t\n\v\f\r;&|(`{]*/)?["\']?git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(restore)["\']?([ \t\n\v\f\r]+([^-"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|"[^-"\n][^"\n]*"(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|\'[^-\'\n][^\'\n]*\'(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|""|\'\'|-|-[a-zA-RT-Z]+|--|--[^s"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--s|--s[^t"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--st[^a"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--sta[^g"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--stag[^e"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--stage[^d"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--staged[^"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|"-"|\'-\'|"-[a-zA-RT-Z]+"|\'-[a-zA-RT-Z]+\'|"--"|"--[^s"\n][^"\n]*"|"--s"|"--s[^t"\n][^"\n]*"|"--st[^a"\n][^"\n]*"|"--sta[^g"\n][^"\n]*"|"--stag[^e"\n][^"\n]*"|"--stage[^d"\n][^"\n]*"|"--staged[^"\n][^"\n]*"|\'--\'|\'--[^s\'\n][^\'\n]*\'|\'--s\'|\'--s[^t\'\n][^\'\n]*\'|\'--st[^a\'\n][^\'\n]*\'|\'--sta[^g\'\n][^\'\n]*\'|\'--stag[^e\'\n][^\'\n]*\'|\'--stage[^d\'\n][^\'\n]*\'|\'--staged[^\'\n][^\'\n]*\'))*[ \t\n\v\f\r]+["\']?([.](/+[.])*/*|:/+|:[(]top[)]/*)["\']?([<>][&|]?[ \t\n\v\f\r]*([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+("\'?|\'"?)([ \t\n\v\f\r;&|)`}<>]|$)|("\'|\'")([ \t\n\v\f\r;&|)`}<>]|$)|([<>][&|]?[ \t\n\v\f\r]*([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?([ \t\n\v\f\r]+([^-"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|"[^-"\n][^"\n]*"(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|\'[^-\'\n][^\'\n]*\'(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|""|\'\'|-|-[a-zA-RT-Z]+([<>][&|]?[ \t\n\v\f\r]*([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--|--[^s"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--s|--s[^t"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--st[^a"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--sta[^g"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--stag[^e"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--stage[^d"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--staged[^"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|"-"|\'-\'|"-[a-zA-RT-Z]+"|\'-[a-zA-RT-Z]+\'|"--"|"--[^s"\n][^"\n]*"|"--s"|"--s[^t"\n][^"\n]*"|"--st[^a"\n][^"\n]*"|"--sta[^g"\n][^"\n]*"|"--stag[^e"\n][^"\n]*"|"--stage[^d"\n][^"\n]*"|"--staged[^"\n][^"\n]*"|\'--\'|\'--[^s\'\n][^\'\n]*\'|\'--s\'|\'--s[^t\'\n][^\'\n]*\'|\'--st[^a\'\n][^\'\n]*\'|\'--sta[^g\'\n][^\'\n]*\'|\'--stag[^e\'\n][^\'\n]*\'|\'--stage[^d\'\n][^\'\n]*\'|\'--staged[^\'\n][^\'\n]*\'))*([ \t\n\v\f\r]*([;&|)`}]|$)|[ \t\n\v\f\r]+#|[ \t\n\v\f\r]+([^-"\' \t\n\v\f\r;&|]([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')*|"[^-"\n][^"\n]*"([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')*|\'[^-\'\n][^\'\n]*\'([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')*|-[a-zA-RT-Z]+([<>][&|]?[ \t\n\v\f\r]*([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--(s[^t"\' \t\n\v\f\r;&|]|[^s"\' \t\n\v\f\r;&|])([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')*)("\'?|\'"?)([ \t\n\v\f\r;&|)`}<>]|$)))' $'((^|\n)|[ \t\n\v\f\r;&|(`{])([^ \t\n\v\f\r;&|(`{]*/)?["\']?git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(restore)["\']?([ \t\n\v\f\r]+([^-"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|"[^-"\n][^"\n]*"(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|\'[^-\'\n][^\'\n]*\'(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|""|\'\'|-|-[a-zA-RT-Z]+|--|--[^s"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--s|--s[^t"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--st[^a"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--sta[^g"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--stag[^e"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--stage[^d"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--staged[^"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|"-"|\'-\'|"-[a-zA-RT-Z]+"|\'-[a-zA-RT-Z]+\'|"--"|"--[^s"\n][^"\n]*"|"--s"|"--s[^t"\n][^"\n]*"|"--st[^a"\n][^"\n]*"|"--sta[^g"\n][^"\n]*"|"--stag[^e"\n][^"\n]*"|"--stage[^d"\n][^"\n]*"|"--staged[^"\n][^"\n]*"|\'--\'|\'--[^s\'\n][^\'\n]*\'|\'--s\'|\'--s[^t\'\n][^\'\n]*\'|\'--st[^a\'\n][^\'\n]*\'|\'--sta[^g\'\n][^\'\n]*\'|\'--stag[^e\'\n][^\'\n]*\'|\'--stage[^d\'\n][^\'\n]*\'|\'--staged[^\'\n][^\'\n]*\'))*[ \t\n\v\f\r]+["\']?([.](/+[.])*/*|:/+|:[(]top[)]/*)["\']?([<>][&|]?[ \t\n\v\f\r]*([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+("\'?|\'"?)([ \t\n\v\f\r;&|)`}<>]|(\n|$))|("\'|\'")([ \t\n\v\f\r;&|)`}<>]|(\n|$))|([<>][&|]?[ \t\n\v\f\r]*([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?([ \t\n\v\f\r]+([^-"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|"[^-"\n][^"\n]*"(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|\'[^-\'\n][^\'\n]*\'(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|""|\'\'|-|-[a-zA-RT-Z]+([<>][&|]?[ \t\n\v\f\r]*([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--|--[^s"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--s|--s[^t"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--st[^a"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--sta[^g"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--stag[^e"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--stage[^d"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--staged[^"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|"-"|\'-\'|"-[a-zA-RT-Z]+"|\'-[a-zA-RT-Z]+\'|"--"|"--[^s"\n][^"\n]*"|"--s"|"--s[^t"\n][^"\n]*"|"--st[^a"\n][^"\n]*"|"--sta[^g"\n][^"\n]*"|"--stag[^e"\n][^"\n]*"|"--stage[^d"\n][^"\n]*"|"--staged[^"\n][^"\n]*"|\'--\'|\'--[^s\'\n][^\'\n]*\'|\'--s\'|\'--s[^t\'\n][^\'\n]*\'|\'--st[^a\'\n][^\'\n]*\'|\'--sta[^g\'\n][^\'\n]*\'|\'--stag[^e\'\n][^\'\n]*\'|\'--stage[^d\'\n][^\'\n]*\'|\'--staged[^\'\n][^\'\n]*\'))*([ \t\n\v\f\r]*([;&|)`}]|(\n|$))|[ \t\n\v\f\r]+#|[ \t\n\v\f\r]+([^-"\' \t\n\v\f\r;&|]([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')*|"[^-"\n][^"\n]*"([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')*|\'[^-\'\n][^\'\n]*\'([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')*|-[a-zA-RT-Z]+([<>][&|]?[ \t\n\v\f\r]*([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--(s[^t"\' \t\n\v\f\r;&|]|[^s"\' \t\n\v\f\r;&|])([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')*)("\'?|\'"?)([ \t\n\v\f\r;&|)`}<>]|(\n|$))))'; then
    GR_DENY_ID=git-restore-dot
    GR_DENY_REASON=$'Blocked git restore of the whole worktree (., ./, :/ or :(top)) — without --staged it discards every uncommitted change, including another session\'s in a shared worktree. git restore --staged . stays allowed; run manually if intentional.'
    GR_DENY_JSON=$'"Blocked git restore of the whole worktree (., ./, :/ or :(top)) — without --staged it discards every uncommitted change, including another session\'s in a shared worktree. git restore --staged . stays allowed; run manually if intentional."'
    return 0
  fi
  # git-commit-amend
  if _gr_m $'(^|[ \t\n\v\f\r;&|(`{])([^ \t\n\v\f\r;&|(`{]*/)?["\']?git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(commit)["\']?([ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+["\']?--am(e(n(d)?)?)?["\']?([ \t\n\v\f\r;&|)`}<>]|$)' $'((^|\n)|[ \t\n\v\f\r;&|(`{])([^ \t\n\v\f\r;&|(`{]*/)?["\']?git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(commit)["\']?([ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+["\']?--am(e(n(d)?)?)?["\']?([ \t\n\v\f\r;&|)`}<>]|(\n|$))'; then
    GR_DENY_ID=git-commit-amend
    GR_DENY_REASON=$'Blocked git commit --amend — it rewrites a commit another checkout or reviewer may already hold. Make a new commit; run manually if intentional.'
    GR_DENY_JSON=$'"Blocked git commit --amend — it rewrites a commit another checkout or reviewer may already hold. Make a new commit; run manually if intentional."'
    return 0
  fi
  # git-hook-bypass
  if _gr_m $'((^|[ \t\n\v\f\r;&|(`{])([^ \t\n\v\f\r;&|(`{]*/)?["\']?git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(commit["\']?([ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+["\']?(--no-veri(f(y)?)?|-[apsveqoiz]*n[apsveqoiz]*([mFCct]([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')*)?)|(push|merge|rebase|am|pull|cherry-pick|revert)["\']?([ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+["\']?--no-ver(i(f(y)?)?)?)["\']?([ \t\n\v\f\r;&|)`}<>]|$))|((^|[ \t\n\v\f\r;&|(`{])([^ \t\n\v\f\r;&|(`{]*/)?["\']?git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(-c|--config-env)["\']?([ \t\n\v\f\r]+|=)["\']?[cC][oO][rR][eE][.][hH][oO][oO][kK][sS][pP][aA][tT][hH]=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(commit|push|merge|rebase|am|pull|cherry-pick|revert)["\']?([ \t\n\v\f\r;&|)`}<>]|$))' $'(((^|\n)|[ \t\n\v\f\r;&|(`{])([^ \t\n\v\f\r;&|(`{]*/)?["\']?git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(commit["\']?([ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+["\']?(--no-veri(f(y)?)?|-[apsveqoiz]*n[apsveqoiz]*([mFCct]([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')*)?)|(push|merge|rebase|am|pull|cherry-pick|revert)["\']?([ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*[ \t\n\v\f\r]+["\']?--no-ver(i(f(y)?)?)?)["\']?([ \t\n\v\f\r;&|)`}<>]|(\n|$)))|(((^|\n)|[ \t\n\v\f\r;&|(`{])([^ \t\n\v\f\r;&|(`{]*/)?["\']?git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(-c|--config-env)["\']?([ \t\n\v\f\r]+|=)["\']?[cC][oO][rR][eE][.][hH][oO][oO][kK][sS][pP][aA][tT][hH]=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(commit|push|merge|rebase|am|pull|cherry-pick|revert)["\']?([ \t\n\v\f\r;&|)`}<>]|(\n|$)))'; then
    GR_DENY_ID=git-hook-bypass
    GR_DENY_REASON=$'Blocked a Git hook bypass (--no-verify, -n on git commit, or -c core.hooksPath= on a hook-running command) — hooks are the gate; fix what they report instead.'
    GR_DENY_JSON=$'"Blocked a Git hook bypass (--no-verify, -n on git commit, or -c core.hooksPath= on a hook-running command) — hooks are the gate; fix what they report instead."'
    return 0
  fi
  # git-checkout-discard
  if _gr_m $'(^|[ \t\n\v\f\r;&|(`{])([^ \t\n\v\f\r;&|(`{]*/)?["\']?git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(checkout)["\']?([ \t\n\v\f\r]+([^-"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|"[^-"\n][^"\n]*"(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|\'[^-\'\n][^\'\n]*\'(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|""|\'\'|-|-[^-"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--|--[^ot"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--o|--o[^u"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--ou[^r"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--our[^s"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--ours[^"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--t|--t[^h"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--th[^e"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--the[^i"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--thei[^r"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--their[^s"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--theirs[^"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?))*[ \t\n\v\f\r]+["\']?--["\']?([ \t\n\v\f\r]+([^-"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|"[^-"\n][^"\n]*"(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|\'[^-\'\n][^\'\n]*\'(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|""|\'\'|-|-[^-"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--|--[^ot"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--o|--o[^u"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--ou[^r"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--our[^s"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--ours[^"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--t|--t[^h"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--th[^e"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--the[^i"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--thei[^r"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--their[^s"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--theirs[^"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?))+([ \t\n\v\f\r]*([;&|)`}]|$)|[ \t\n\v\f\r]+#|[ \t\n\v\f\r]*[^"\'\\\\ \t\n\v\f\r;&|]["\']+([ \t\n\v\f\r;&|)`}<>]|$))' $'((^|\n)|[ \t\n\v\f\r;&|(`{])([^ \t\n\v\f\r;&|(`{]*/)?["\']?git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(checkout)["\']?([ \t\n\v\f\r]+([^-"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|"[^-"\n][^"\n]*"(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|\'[^-\'\n][^\'\n]*\'(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|""|\'\'|-|-[^-"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--|--[^ot"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--o|--o[^u"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--ou[^r"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--our[^s"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--ours[^"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--t|--t[^h"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--th[^e"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--the[^i"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--thei[^r"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--their[^s"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--theirs[^"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?))*[ \t\n\v\f\r]+["\']?--["\']?([ \t\n\v\f\r]+([^-"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|"[^-"\n][^"\n]*"(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|\'[^-\'\n][^\'\n]*\'(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|""|\'\'|-|-[^-"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--|--[^ot"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--o|--o[^u"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--ou[^r"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--our[^s"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--ours[^"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--t|--t[^h"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--th[^e"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--the[^i"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--thei[^r"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--their[^s"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?|--theirs[^"\' \t\n\v\f\r;&|](([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?))+([ \t\n\v\f\r]*([;&|)`}]|(\n|$))|[ \t\n\v\f\r]+#|[ \t\n\v\f\r]*[^"\'\\\\ \t\n\v\f\r;&|]["\']+([ \t\n\v\f\r;&|)`}<>]|(\n|$)))'; then
    printf '%s\n' 'block-destructive: git checkout -- <path> discards uncommitted changes to those paths. Make sure this is your own worktree and the changes are yours; a session sharing it loses its work.' >&2
  fi
  # git-stash-untracked
  if _gr_m $'(^|[ \t\n\v\f\r;&|(`{])([^ \t\n\v\f\r;&|(`{]*/)?["\']?git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(stash)["\']?(([ \t\n\v\f\r]+["\']?(push|save)["\']?([ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*)|([ \t\n\v\f\r]+["\']?-([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*)[ \t\n\v\f\r]+["\']?(--include-untracked|--all|-[a-zA-Z]*[ua][a-zA-Z]*)["\']?([ \t\n\v\f\r;&|)`}<>]|$)' $'((^|\n)|[ \t\n\v\f\r;&|(`{])([^ \t\n\v\f\r;&|(`{]*/)?["\']?git["\']?([ \t\n\v\f\r]+(["\']?(-C|-c|--git-dir|--work-tree|--namespace|--super-prefix|--config-env|--attr-source)["\']?[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+|["\']?--[a-z][a-z-]*=(([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)?["\']?|["\']?(-([abd-zABD-Z]|[a-zA-Z][a-zA-Z]+)|--([bd-fh-mo-rt-vx-z][a-z-]*|glob-pathspecs|no[a-z-]*))["\']?))*[ \t\n\v\f\r]+["\']?(stash)["\']?(([ \t\n\v\f\r]+["\']?(push|save)["\']?([ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*)|([ \t\n\v\f\r]+["\']?-([^"\' \t\n\v\f\r;&|]|"[^"\n]*"|\'[^\'\n]*\')+)*)[ \t\n\v\f\r]+["\']?(--include-untracked|--all|-[a-zA-Z]*[ua][a-zA-Z]*)["\']?([ \t\n\v\f\r;&|)`}<>]|(\n|$))'; then
    printf '%s\n' $'block-destructive: git stash with untracked files moves them out of the worktree. In a shared or live worktree that takes another session\'s new files; prefer a commit on your own branch.' >&2
  fi
  # hc-run-noninteractive-agent
  if _gr_m $'^(([^"\'#\n]|[^"\'# \t\n\v\f\r;&|(`{]#+|"([ \t\v\f\r!#$%&\'()*+,./0-9:;<=>?@A-Z^_`a-z{|}~-]|\\[|\\\\[^\n])*"#*|\'[^\'\n]*\'#*)*[;&|(`{])?[ \t\n\v\f\r]*(([A-Za-z_][A-Za-z0-9_]*=(([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*))?|(env|command|nohup|time|"(env|command|nohup|time)"|\'(env|command|nohup|time)\'))[ \t\n\v\f\r]+)*([^ \t\n\v\f\r;&|(`{"\'=]*/)?(hc|"(hc)"|\'(hc)\')[ \t\n\v\f\r]+(run|"(run)"|\'(run)\')([ \t\n\v\f\r]+((--name|--cwd|--on|--label|--parent|--timeout|"(--name|--cwd|--on|--label|--parent|--timeout)"|\'(--name|--cwd|--on|--label|--parent|--timeout)\')[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|)`}#]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|(--json|--no-parent|--no-notify|--outlive-parent|--rm|--keep|--bg|-h|--help|"(--json|--no-parent|--no-notify|--outlive-parent|--rm|--keep|--bg|-h|--help)"|\'(--json|--no-parent|--no-notify|--outlive-parent|--rm|--keep|--bg|-h|--help)\')|--[a-z][a-z-]*=([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|"--[a-z][a-z-]*=[^"\n]*"|\'--[a-z][a-z-]*=[^\'\n]*\'))*([ \t\n\v\f\r]+(--|"(--)"|\'(--)\'))?([ \t\n\v\f\r]+(([^ \t\n\v\f\r;&|(`{"\'=]*/)?(env|"(env)"|\'(env)\')([ \t\n\v\f\r]+((-u|-C|--unset|--chdir|"(-u|-C|--unset|--chdir)"|\'(-u|-C|--unset|--chdir)\')[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|)`}#]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|(-[uC])([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|(-i|-0|--ignore-environment|--null|--|"(-i|-0|--ignore-environment|--null|--)"|\'(-i|-0|--ignore-environment|--null|--)\')|--[a-z][a-z-]*=([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|[A-Za-z_][A-Za-z0-9_]*=(([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*))?|"[A-Za-z_][A-Za-z0-9_]*=[^"\n]*"|\'[A-Za-z_][A-Za-z0-9_]*=[^\'\n]*\'))*|(command|nohup|time|"(command|nohup|time)"|\'(command|nohup|time)\')))*[ \t\n\v\f\r]+([^ \t\n\v\f\r;&|(`{"\'=]*/)?((pi|"(pi)"|\'(pi)\')([ \t\n\v\f\r]+((""|"-"|"[^-"\n][^"\n]*"|"-[^-"\n][^"\n]*"|"--[^"\n]+"|\'\'|\'-\'|\'[^-\'\n][^\'\n]*\'|\'-[^-\'\n][^\'\n]*\'|\'--[^\'\n]+\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|--[^="\' \t\n\v\f\r;&|)`}]+(=([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*))?|-[^- \t\n\v\f\r;&|)`}][^"\' \t\n\v\f\r;&|)`}]*(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|[^-"\'# \t\n\v\f\r;&|)`}][^"\' \t\n\v\f\r;&|)`}]*(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*))*[ \t\n\v\f\r]+((-p|--print|"(-p|--print)"|\'(-p|--print)\')|(--mode|"(--mode)"|\'(--mode)\')[ \t\n\v\f\r]+(json|rpc|"(json|rpc)"|\'(json|rpc)\')|--mode=(json|rpc|"(json|rpc)"|\'(json|rpc)\')|"--mode=(json|rpc)"|\'--mode=(json|rpc)\')([ \t\n\v\f\r;&|)`}=]|$)|(codex|"(codex)"|\'(codex)\')([ \t\n\v\f\r]+((-c|--config|--enable|--disable|--remote|--remote-auth-token-env|--env|-i|--image|-m|--model|--local-provider|-p|--profile|-s|--sandbox|-C|--cd|--add-dir|-a|--ask-for-approval|"(-c|--config|--enable|--disable|--remote|--remote-auth-token-env|--env|-i|--image|-m|--model|--local-provider|-p|--profile|-s|--sandbox|-C|--cd|--add-dir|-a|--ask-for-approval)"|\'(-c|--config|--enable|--disable|--remote|--remote-auth-token-env|--env|-i|--image|-m|--model|--local-provider|-p|--profile|-s|--sandbox|-C|--cd|--add-dir|-a|--ask-for-approval)\')[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|)`}#]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|(-[cimpsCa])([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|--[a-zA-Z0-9][a-zA-Z0-9_-]*=([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|(--strict-config|--cloud|--oss|--approve-for-me|--dangerously-bypass-approvals-and-sandbox|--dangerously-bypass-hook-trust|--worktree|--search|--no-alt-screen|--no-daemon|--full-auto|--yolo|"(--strict-config|--cloud|--oss|--approve-for-me|--dangerously-bypass-approvals-and-sandbox|--dangerously-bypass-hook-trust|--worktree|--search|--no-alt-screen|--no-daemon|--full-auto|--yolo)"|\'(--strict-config|--cloud|--oss|--approve-for-me|--dangerously-bypass-approvals-and-sandbox|--dangerously-bypass-hook-trust|--worktree|--search|--no-alt-screen|--no-daemon|--full-auto|--yolo)\')))*[ \t\n\v\f\r]+(exec|e|review|"(exec|e|review)"|\'(exec|e|review)\')([ \t\n\v\f\r;&|)`}]|$)|(claude|"(claude)"|\'(claude)\')([ \t\n\v\f\r]+((""|"-"|"[^-"\n][^"\n]*"|"-[^-"\n][^"\n]*"|"--[^"\n]+"|\'\'|\'-\'|\'[^-\'\n][^\'\n]*\'|\'-[^-\'\n][^\'\n]*\'|\'--[^\'\n]+\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|--[^="\' \t\n\v\f\r;&|)`}]+(=([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*))?|-[^- \t\n\v\f\r;&|)`}][^"\' \t\n\v\f\r;&|)`}]*(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|[^-"\'# \t\n\v\f\r;&|)`}][^"\' \t\n\v\f\r;&|)`}]*(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*))*[ \t\n\v\f\r]+(-p|--print|"(-p|--print)"|\'(-p|--print)\')([ \t\n\v\f\r;&|)`}=]|$)|(opencode|"(opencode)"|\'(opencode)\')([ \t\n\v\f\r]+((-s|--session|-p|--prompt|--server|--log-level|--completions|-m|--model|--agent|--port|--hostname|"(-s|--session|-p|--prompt|--server|--log-level|--completions|-m|--model|--agent|--port|--hostname)"|\'(-s|--session|-p|--prompt|--server|--log-level|--completions|-m|--model|--agent|--port|--hostname)\')[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|)`}#]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|(-[spm])([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|--[a-zA-Z0-9][a-zA-Z0-9_-]*=([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|(--standalone|--auto|-c|--continue|--print-logs|--wizard|"(--standalone|--auto|-c|--continue|--print-logs|--wizard)"|\'(--standalone|--auto|-c|--continue|--print-logs|--wizard)\')))*[ \t\n\v\f\r]+(run|serve|web|"(run|serve|web)"|\'(run|serve|web)\')([ \t\n\v\f\r;&|)`}]|$)|(agy|"(agy)"|\'(agy)\')([ \t\n\v\f\r]+((""|"-"|"[^-"\n][^"\n]*"|"-[^-"\n][^"\n]*"|"--[^"\n]+"|\'\'|\'-\'|\'[^-\'\n][^\'\n]*\'|\'-[^-\'\n][^\'\n]*\'|\'--[^\'\n]+\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|--[^="\' \t\n\v\f\r;&|)`}]+(=([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*))?|-[^- \t\n\v\f\r;&|)`}][^"\' \t\n\v\f\r;&|)`}]*(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|[^-"\'# \t\n\v\f\r;&|)`}][^"\' \t\n\v\f\r;&|)`}]*(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*))*[ \t\n\v\f\r]+(-p|--print|--prompt|--hub|"(-p|--print|--prompt|--hub)"|\'(-p|--print|--prompt|--hub)\')([ \t\n\v\f\r;&|)`}=]|$))' $'(^|\n)(([^"\'#\n]|[^"\'# \t\n\v\f\r;&|(`{]#+|"([ \t\v\f\r!#$%&\'()*+,./0-9:;<=>?@A-Z^_`a-z{|}~-]|\\[|\\\\[^\n])*"#*|\'[^\'\n]*\'#*)*[;&|(`{])?[ \t\n\v\f\r]*(([A-Za-z_][A-Za-z0-9_]*=(([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*))?|(env|command|nohup|time|"(env|command|nohup|time)"|\'(env|command|nohup|time)\'))[ \t\n\v\f\r]+)*([^ \t\n\v\f\r;&|(`{"\'=]*/)?(hc|"(hc)"|\'(hc)\')[ \t\n\v\f\r]+(run|"(run)"|\'(run)\')([ \t\n\v\f\r]+((--name|--cwd|--on|--label|--parent|--timeout|"(--name|--cwd|--on|--label|--parent|--timeout)"|\'(--name|--cwd|--on|--label|--parent|--timeout)\')[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|)`}#]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|(--json|--no-parent|--no-notify|--outlive-parent|--rm|--keep|--bg|-h|--help|"(--json|--no-parent|--no-notify|--outlive-parent|--rm|--keep|--bg|-h|--help)"|\'(--json|--no-parent|--no-notify|--outlive-parent|--rm|--keep|--bg|-h|--help)\')|--[a-z][a-z-]*=([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|"--[a-z][a-z-]*=[^"\n]*"|\'--[a-z][a-z-]*=[^\'\n]*\'))*([ \t\n\v\f\r]+(--|"(--)"|\'(--)\'))?([ \t\n\v\f\r]+(([^ \t\n\v\f\r;&|(`{"\'=]*/)?(env|"(env)"|\'(env)\')([ \t\n\v\f\r]+((-u|-C|--unset|--chdir|"(-u|-C|--unset|--chdir)"|\'(-u|-C|--unset|--chdir)\')[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|)`}#]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|(-[uC])([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|(-i|-0|--ignore-environment|--null|--|"(-i|-0|--ignore-environment|--null|--)"|\'(-i|-0|--ignore-environment|--null|--)\')|--[a-z][a-z-]*=([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|[A-Za-z_][A-Za-z0-9_]*=(([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*))?|"[A-Za-z_][A-Za-z0-9_]*=[^"\n]*"|\'[A-Za-z_][A-Za-z0-9_]*=[^\'\n]*\'))*|(command|nohup|time|"(command|nohup|time)"|\'(command|nohup|time)\')))*[ \t\n\v\f\r]+([^ \t\n\v\f\r;&|(`{"\'=]*/)?((pi|"(pi)"|\'(pi)\')([ \t\n\v\f\r]+((""|"-"|"[^-"\n][^"\n]*"|"-[^-"\n][^"\n]*"|"--[^"\n]+"|\'\'|\'-\'|\'[^-\'\n][^\'\n]*\'|\'-[^-\'\n][^\'\n]*\'|\'--[^\'\n]+\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|--[^="\' \t\n\v\f\r;&|)`}]+(=([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*))?|-[^- \t\n\v\f\r;&|)`}][^"\' \t\n\v\f\r;&|)`}]*(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|[^-"\'# \t\n\v\f\r;&|)`}][^"\' \t\n\v\f\r;&|)`}]*(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*))*[ \t\n\v\f\r]+((-p|--print|"(-p|--print)"|\'(-p|--print)\')|(--mode|"(--mode)"|\'(--mode)\')[ \t\n\v\f\r]+(json|rpc|"(json|rpc)"|\'(json|rpc)\')|--mode=(json|rpc|"(json|rpc)"|\'(json|rpc)\')|"--mode=(json|rpc)"|\'--mode=(json|rpc)\')([ \t\n\v\f\r;&|)`}=]|(\n|$))|(codex|"(codex)"|\'(codex)\')([ \t\n\v\f\r]+((-c|--config|--enable|--disable|--remote|--remote-auth-token-env|--env|-i|--image|-m|--model|--local-provider|-p|--profile|-s|--sandbox|-C|--cd|--add-dir|-a|--ask-for-approval|"(-c|--config|--enable|--disable|--remote|--remote-auth-token-env|--env|-i|--image|-m|--model|--local-provider|-p|--profile|-s|--sandbox|-C|--cd|--add-dir|-a|--ask-for-approval)"|\'(-c|--config|--enable|--disable|--remote|--remote-auth-token-env|--env|-i|--image|-m|--model|--local-provider|-p|--profile|-s|--sandbox|-C|--cd|--add-dir|-a|--ask-for-approval)\')[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|)`}#]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|(-[cimpsCa])([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|--[a-zA-Z0-9][a-zA-Z0-9_-]*=([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|(--strict-config|--cloud|--oss|--approve-for-me|--dangerously-bypass-approvals-and-sandbox|--dangerously-bypass-hook-trust|--worktree|--search|--no-alt-screen|--no-daemon|--full-auto|--yolo|"(--strict-config|--cloud|--oss|--approve-for-me|--dangerously-bypass-approvals-and-sandbox|--dangerously-bypass-hook-trust|--worktree|--search|--no-alt-screen|--no-daemon|--full-auto|--yolo)"|\'(--strict-config|--cloud|--oss|--approve-for-me|--dangerously-bypass-approvals-and-sandbox|--dangerously-bypass-hook-trust|--worktree|--search|--no-alt-screen|--no-daemon|--full-auto|--yolo)\')))*[ \t\n\v\f\r]+(exec|e|review|"(exec|e|review)"|\'(exec|e|review)\')([ \t\n\v\f\r;&|)`}]|(\n|$))|(claude|"(claude)"|\'(claude)\')([ \t\n\v\f\r]+((""|"-"|"[^-"\n][^"\n]*"|"-[^-"\n][^"\n]*"|"--[^"\n]+"|\'\'|\'-\'|\'[^-\'\n][^\'\n]*\'|\'-[^-\'\n][^\'\n]*\'|\'--[^\'\n]+\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|--[^="\' \t\n\v\f\r;&|)`}]+(=([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*))?|-[^- \t\n\v\f\r;&|)`}][^"\' \t\n\v\f\r;&|)`}]*(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|[^-"\'# \t\n\v\f\r;&|)`}][^"\' \t\n\v\f\r;&|)`}]*(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*))*[ \t\n\v\f\r]+(-p|--print|"(-p|--print)"|\'(-p|--print)\')([ \t\n\v\f\r;&|)`}=]|(\n|$))|(opencode|"(opencode)"|\'(opencode)\')([ \t\n\v\f\r]+((-s|--session|-p|--prompt|--server|--log-level|--completions|-m|--model|--agent|--port|--hostname|"(-s|--session|-p|--prompt|--server|--log-level|--completions|-m|--model|--agent|--port|--hostname)"|\'(-s|--session|-p|--prompt|--server|--log-level|--completions|-m|--model|--agent|--port|--hostname)\')[ \t\n\v\f\r]+([^"\' \t\n\v\f\r;&|)`}#]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|(-[spm])([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|--[a-zA-Z0-9][a-zA-Z0-9_-]*=([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*)|(--standalone|--auto|-c|--continue|--print-logs|--wizard|"(--standalone|--auto|-c|--continue|--print-logs|--wizard)"|\'(--standalone|--auto|-c|--continue|--print-logs|--wizard)\')))*[ \t\n\v\f\r]+(run|serve|web|"(run|serve|web)"|\'(run|serve|web)\')([ \t\n\v\f\r;&|)`}]|(\n|$))|(agy|"(agy)"|\'(agy)\')([ \t\n\v\f\r]+((""|"-"|"[^-"\n][^"\n]*"|"-[^-"\n][^"\n]*"|"--[^"\n]+"|\'\'|\'-\'|\'[^-\'\n][^\'\n]*\'|\'-[^-\'\n][^\'\n]*\'|\'--[^\'\n]+\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|--[^="\' \t\n\v\f\r;&|)`}]+(=([^"\' \t\n\v\f\r;&|)`}]+(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*))?|-[^- \t\n\v\f\r;&|)`}][^"\' \t\n\v\f\r;&|)`}]*(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*|[^-"\'# \t\n\v\f\r;&|)`}][^"\' \t\n\v\f\r;&|)`}]*(("[^"\n]*"|\'[^\'\n]*\')([^"\' \t\n\v\f\r;&|)`}]+)?)*))*[ \t\n\v\f\r]+(-p|--print|--prompt|--hub|"(-p|--print|--prompt|--hub)"|\'(-p|--print|--prompt|--hub)\')([ \t\n\v\f\r;&|)`}=]|(\n|$)))'; then
    GR_DENY_ID=hc-run-noninteractive-agent
    GR_DENY_REASON=$'Blocked non-interactive agent print/batch mode inside hc run — launch interactive TUI harnesses (pi, codex, claude, opencode, agy) so workers stay watchable and steerable in Herdr (core-rules/references/herdr-foreman.md). Keep default sandbox/permission protections unless explicitly authorized. Direct one-shot hooks/evals outside hc run remain allowed.'
    GR_DENY_JSON=$'"Blocked non-interactive agent print/batch mode inside hc run — launch interactive TUI harnesses (pi, codex, claude, opencode, agy) so workers stay watchable and steerable in Herdr (core-rules/references/herdr-foreman.md). Keep default sandbox/permission protections unless explicitly authorized. Direct one-shot hooks/evals outside hc run remain allowed."'
    return 0
  fi
  return 1
}

# --- rules/reread.json -------------------------------------------------------

# _gr_reread_budget — GR_BUDGET = warns allowed before a block (flat).
_gr_reread_budget() {
  GR_BUDGET=2
}

# _gr_reread_warn_msg <path> <count> <budget> — GR_MSG = the warn advisory.
_gr_reread_warn_msg() {
  GR_MSG='reread-guard: about to edit '"$1"' not Read this turn (warn '"$2"'/'"$3"'). Read it with a structured Read tool first (shell commands like cat do not earn read credit), or have the operator run trellis reread override --session <id> --reason <why> (legacy shell hooks also accept TRELLIS_REREAD_OVERRIDE=1). Repeated FAILED stale edits will BLOCK.'
}

# _gr_reread_block_msg <path> — GR_MSG = the block reason.
_gr_reread_block_msg() {
  GR_MSG='reread-guard: BLOCKED edit of '"$1"$' — it was not Read this turn and the re-read warn budget is exhausted. Read it with a structured Read tool first (shell commands like cat do not earn read credit), or have the operator run trellis reread override --session <id> --reason <why> (legacy shell hooks also accept TRELLIS_REREAD_OVERRIDE=1).'
}

# Edit-family error-string markers. The Codex guards hand these to jq's
# test(GR_EDIT_FAILURE_RE; GR_EDIT_FAILURE_FLAGS); _gr_edit_failed tests them here.
GR_EDIT_FAILURE_RE='does not match|String to replace|no changes|Error:|tool_use_error|ENOENT|not found|has not been read'
GR_EDIT_FAILURE_FLAGS=i

# _gr_edit_failed <response> — the response carries an edit-failure marker.
_gr_edit_failed() {
  _gr_with_rules _gr_edit_failed_rules "$1"
}

_gr_edit_failed_rules() {
  _gr_lines_of "$1"
  _gr_icase 1
  _gr_m 'does not match|String to replace|no changes|Error:|tool_use_error|ENOENT|not found|has not been read' 'does not match|String to replace|no changes|Error:|tool_use_error|ENOENT|not found|has not been read'
}
