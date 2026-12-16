# shellcheck shell=sh
# Sealed native guard adapter; inline registration program (I-A3).
r=127
i=""
if [ "$2" = antigravity ] && [ "$3" = Stop ]; then
  i=$(cat; printf x)
  i=${i%x}
fi
if [ "${1#*=}" = "$1" ] && [ -f "$1" ] && [ ! -L "$1" ] && [ -x "$1" ]; then
  if [ "$2" = antigravity ] && [ "$3" = Stop ]; then
    o=$(printf "%s" "$i" | /usr/bin/env -i "HOME=${HOME-}" "TRELLIS_HOME=${TRELLIS_HOME:-${HOME%/}/.trellis}" PATH=/usr/bin:/bin:/usr/sbin:/sbin "TRELLIS_CALLER_PATH=${PATH-}" "TRELLIS_REVIEW_IN_PROGRESS=${TRELLIS_REVIEW_IN_PROGRESS-}" "PROCESS_GATE_FORCE_ROOT=${PROCESS_GATE_FORCE_ROOT-}" "PROCESS_GATE_NO_RECEIPTS=${PROCESS_GATE_NO_RECEIPTS-}" "TODOS_FILE=${TODOS_FILE-}" "TRELLIS_NO_JQ_DEGRADE=${TRELLIS_NO_JQ_DEGRADE-}" "RUSTUP_HOME=${RUSTUP_HOME-}" "SLOP_TRIPWIRE=${SLOP_TRIPWIRE-}" "$1" event "$2" "$3" "$4")
  else
    o=$(/usr/bin/env -i "HOME=${HOME-}" "TRELLIS_HOME=${TRELLIS_HOME:-${HOME%/}/.trellis}" PATH=/usr/bin:/bin:/usr/sbin:/sbin "TRELLIS_CALLER_PATH=${PATH-}" "TRELLIS_REVIEW_IN_PROGRESS=${TRELLIS_REVIEW_IN_PROGRESS-}" "PROCESS_GATE_FORCE_ROOT=${PROCESS_GATE_FORCE_ROOT-}" "PROCESS_GATE_NO_RECEIPTS=${PROCESS_GATE_NO_RECEIPTS-}" "TODOS_FILE=${TODOS_FILE-}" "TRELLIS_NO_JQ_DEGRADE=${TRELLIS_NO_JQ_DEGRADE-}" "RUSTUP_HOME=${RUSTUP_HOME-}" "SLOP_TRIPWIRE=${SLOP_TRIPWIRE-}" "$1" event "$2" "$3" "$4")
  fi
  r=$?
fi
cr=""
case $r in
  10) if [ "$2" = antigravity ]; then if [ "$3" = PreToolUse ]; then printf "%s\n" "{\"decision\":\"allow\"}"; else printf "%s\n" "{}"; fi; fi; exit 0 ;;
  11)
    if [ "$2" = antigravity ] && [ "$3" = Stop ]; then
      ic=1
      if [ -n "$o" ] && [ -x /usr/bin/perl ]; then
        cr=$(printf "%s" "$o" | /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB /usr/bin/perl -MJSON::PP -0777 -e "my \$d=eval{decode_json(<STDIN>)}; exit 1 if \$@ || ref(\$d) ne q(HASH); exit 1 unless defined(\$d->{decision}) && !ref(\$d->{decision}) && \$d->{decision} eq q(continue); my \$r=\$d->{reason}; print((defined(\$r) && !ref(\$r) && length(\$r)) ? \$r : q(trellis-hooks: native Stop requested continuation; refusing)); exit 0" 2>/dev/null)
        ic=$?
      else
        case "$o" in *\"decision\"*\"continue\"*) ic=0; cr="trellis-hooks: native Stop requested continuation; refusing" ;; esac
      fi
      if [ "$ic" != 0 ]; then
        printf "%s\n" "$o"; exit 0
      fi
    else
      printf "%s\n" "$o"; exit 0
    fi ;;
  12) if [ "$2" != antigravity ]; then printf "%s\n" "$o"; exit 2; fi ;;
esac
w="trellis-hooks: native entry failed (status $r); refusing"
if [ "$2" = claude ]; then
  if [ "$3" = PreToolUse ]; then
    printf "%s\n" "{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"$w\"}}"
  elif [ "$3" = UserPromptSubmit ]; then
    printf "%s\n" "{\"hookSpecificOutput\":{\"hookEventName\":\"UserPromptSubmit\",\"additionalContext\":\"$w\"}}"
  else
    printf "%s\n" "{\"decision\":\"block\",\"reason\":\"$w\"}"
  fi
  exit 0
elif [ "$2" = antigravity ]; then
  a=0
  if [ "$3" = Stop ]; then
    if [ -n "$i" ] && [ -x /usr/bin/perl ]; then
      if printf "%s" "$i" | /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB /usr/bin/perl -MJSON::PP -0777 -e "my \$d=eval{decode_json(<STDIN>)}; exit 1 if \$@ || ref(\$d) ne q(HASH); my \$c=\$d->{stop_hook_active}; \$c=\$d->{continuationActive} if !defined(\$c); exit 0 if defined(\$c) && JSON::PP::is_bool(\$c) && \$c; my \$t=\$d->{terminationReason}; exit 0 if defined(\$t) && !ref(\$t) && grep {\$_ eq \$t} qw(ERROR USER_CANCELED MAX_INVOCATIONS MAX_FORCED_INVOCATIONS MAX_TOKEN_BUDGET_EXCEEDED TERMINAL_CUSTOM_HOOK TERMINAL_STEP_TYPE INJECTED_RESPONSE); exit 1" 2>/dev/null; then
        a=1
      fi
    elif [ "$i" = "{\"continuationActive\":true}" ] || [ "$i" = "{\"stop_hook_active\":true}" ]; then
      a=1
    fi
    if [ "$r" = 11 ] && [ "$a" = 0 ]; then
      printf "%s\n" "$o"
      exit 0
    fi
  fi
  if [ "$r" = 11 ]; then
    re="$cr"
  else
    re="$w; restart the session after adopting the current release or running trellis doctor"
  fi
  th="${TRELLIS_HOME:-${HOME%/}/.trellis}"
  if [ -n "$4" ] && [ -x /usr/bin/perl ] && [ -d "$th/state" ] && [ ! -L "$th/state" ]; then
    /usr/bin/env -u PERL5OPT -u PERL5LIB -u PERLLIB -u PERL5DB /usr/bin/perl -MCwd -MDigest::SHA -MFcntl -e "my (\$th,\$root,\$msg)=@ARGV; my \$st=qq(\$th/state); my @s=lstat(\$st); exit 0 unless @s && (\$s[2]&0170000)==0040000 && \$s[4]==\$< && (\$s[2]&07777)==0700; my \$c=Cwd::realpath(\$root)//\$root; my \$h=Digest::SHA::sha256_hex(\$c); for my \$d (qq(\$st/antigravity-notices),qq(\$st/antigravity-notices/\$h)) { if (!-e \$d) { mkdir(\$d,0700) or exit 0; chmod(0700,\$d); } my @ds=lstat(\$d); exit 0 unless @ds && (\$ds[2]&0170000)==0040000 && \$ds[4]==\$< && (\$ds[2]&07777)==0700; } my \$f=qq(\$st/antigravity-notices/\$h/adapter-failure.txt); sysopen(my \$fh,\$f,O_WRONLY|O_CREAT|O_TRUNC|O_NOFOLLOW,0600) or exit 0; chmod(0600,\$fh); print \$fh substr(\$msg,0,512), qq(\n); close(\$fh);" "$th" "$4" "$re" 2>/dev/null || true
  fi
  case "$3" in
    PreToolUse) printf "%s\n" "{\"decision\":\"deny\",\"reason\":\"$re\"}" ;;
    Stop)
      if [ "$a" = 1 ]; then
        printf "%s\n" "{\"decision\":\"allow\"}"
        printf "%s\n" "$re (Stop verification did not run on reentry/terminal stop)" >&2
      else
        printf "%s\n" "{\"decision\":\"continue\",\"reason\":\"$re\"}"
      fi
      ;;
    PreInvocation) printf "%s\n" "{\"injectSteps\":[{\"errorMessage\":{\"userMessage\":\"$re\"}}],\"systemMessage\":\"$re\"}" ;;
    *) printf "%s\n" "{}"; printf "%s\n" "$re" >&2 ;;
  esac
  exit 0
elif [ "$3" = UserPromptSubmit ]; then
  printf "%s\n" "{\"hookSpecificOutput\":{\"hookEventName\":\"UserPromptSubmit\",\"additionalContext\":\"$w\"}}"
  exit 0
fi
printf "%s\n" "{\"decision\":\"block\",\"reason\":\"$w\"}"
printf "%s\n" "$w" >&2
exit 2
