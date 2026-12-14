#!/usr/bin/env bash
# Differential check of the fork-free path and byte helpers against the real
# tools they replace. Usage: builtin-differential.bash <repo-root>
# Runs every corpus entry through the helper and through dirname, basename,
# grep in the C locale and in a UTF-8 locale, printing each
# mismatch; exits 1 on any. Run it under every Bash you support.
#
# GNU dirname/basename take --help, --version and their prefixes as options
# that succeed; no Trellis path starts with those, and the helpers fail every
# non-`--` operand that starts with `-`, so the corpus leaves them out.
set -u
root=$1
. "$root/scripts/lib/trellis-home.sh"
. "$root/scripts/lib/attachment.sh"

# attachment.sh carries its own copies of the helpers (it is sourced alone);
# they must stay byte-identical. Sourced last, its copies are the ones run.
for fn in trellis_dirname_to trellis_basename_to trellis_is_sha256_hex trellis_read_nul_fields; do
  body() { sed -n "/^$fn() {/,/^}/p" "$1"; }
  [ -n "$(body "$root/scripts/lib/trellis-home.sh")" ] &&
    [ "$(body "$root/scripts/lib/trellis-home.sh")" = "$(body "$root/scripts/lib/attachment.sh")" ] || {
      printf 'MISMATCH %s differs between trellis-home.sh and attachment.sh\n' "$fn"
      exit 1
    }
done

corpus=()
# shellcheck disable=SC2088  # a literal leading tilde is one of the inputs
for s in '' / // /// //// . .. ./ ../ .// a a/ a// /a //a ///a/ a//b a/b// /a/b/ a/./b a/../b \
  /a/b/c /a/b/c/ - -- -n -a/b --x/y -/ /- a/-b -/- ' ' ' /' '/ ' 'a b/c d' $'a\tb/c' \
  $'a\nb/c' $'a/b\n' $'\n/x' $'a\n' $'\n' $'\n\n' $'/\n' $'\n/' $'a/\n/' $'x/\n\n' $'a/b\n/' \
  $'/\n\n/' $'\001/a' $'a/\177' $'\377/\376' $'\303\251/\303\250' $'\342\200\250/x' $'a/\302\205' \
  $'\302\200' $'\377\001' '*/?' '[a]/b' 'a\/b' '~/x' '$HOME/x' 'a/b c/' "'/\"" '!/!'; do
  corpus+=("$s")
done
i=1
while [ "$i" -le 255 ]; do
  printf -v b "\\$(printf '%03o' "$i")"
  corpus+=("a$b/c$b/" "$b" $'\377'"$b")
  i=$((i + 1))
done

h=0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef
for s in "$h" "${h%?}" "${h}0" "$(printf '%s' "$h" | tr a-f A-F)" "$h"$'\n' $'x\n'"$h" "$h"$'\nx' \
  $'\n'"$h"$'\n' "$h"$'\r' "$h " " $h" "$h"$'\n'"$h" "${h%?}g" "${h%?}"$'\377' "$h$h"; do
  corpus+=("$s")
done

utf8=''
for candidate in C.UTF-8 en_US.UTF-8 C.utf8 en_US.utf8; do
  if locale -a 2>/dev/null | grep -qx "$candidate"; then utf8=$candidate; break; fi
done

bad=0
miss() {
  bad=$((bad + 1))
  printf 'MISMATCH bash=%s locale=%s %s input=%q real=%q(%s) helper=%q(%s)\n' \
    "$BASH_VERSION" "${LC_ALL:-}" "$1" "$2" "$3" "$4" "$5" "$6"
}

got=''  # written by the trellis_*_to helpers through their nameref
for loc in C $utf8; do
  export LC_ALL=$loc
  for s in "${corpus[@]}"; do
    for tool in dirname basename; do
      real=$("$tool" "$s" 2>/dev/null); rs=$?
      "trellis_${tool}_to" got "$s"; hs=$?
      [ "$real" = "$got" ] && [ "$rs" = "$hs" ] || miss "$tool" "$s" "$real" "$rs" "$got" "$hs"
      real=$("$tool" -- "$s" 2>/dev/null); rs=$?
      "trellis_${tool}_to" got -- "$s"; hs=$?
      [ "$real" = "$got" ] && [ "$rs" = "$hs" ] || miss "$tool --" "$s" "$real" "$rs" "$got" "$hs"
    done
    # The control-byte check is pinned to the C locale, the locale every
    # production caller (launcher env -i, managed hooks LC_ALL=C) runs in.
    LC_ALL=C printf '%s' "$s" | LC_ALL=C grep '[[:cntrl:]]' >/dev/null 2>&1; rs=$?
    _attachment_has_controls "$s"; hs=$?
    [ "$rs" = "$hs" ] || miss _attachment_has_controls "$s" '' "$rs" '' "$hs"
    printf '%s' "$s" | LC_ALL=C grep -Eq '^[a-f0-9]{64}$'; rs=$?
    trellis_is_sha256_hex "$s"; hs=$?
    [ "$rs" = "$hs" ] || miss trellis_is_sha256_hex "$s" '' "$rs" '' "$hs"
  done
done

printf 'checked %s inputs, locales C %s, bash %s: %s mismatches\n' "${#corpus[@]}" "${utf8:-<none>}" "$BASH_VERSION" "$bad"
[ "$bad" -eq 0 ]
