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
