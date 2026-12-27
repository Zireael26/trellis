@test "flagged" {
  [ "$status" -eq 0 ] && [ -z "$output" ]
  [[ -n "$a" ]] && ! [ -e "$b" ] && [ -f "$c" ]   # why
  [ "$(cat "$a && $b")" = x ] && [ -n "$b" ]
  for f in a b; do
    [ -f "$f" ] && [ ! -L "$f" ]
  done
  true
}
@test "not flagged" {
  [ -n "$tmp" ] && [ -d "$tmp" ] && rm -rf "$tmp"
  [ -f "$1" ] && return 0
  [ -n "$a" ] && [ -n "$b" ] || false
  [ -n "$a" ] && [ -n "$b" ] || { echo "$a"; false; }
  [ "$status" -eq 2 ] && [ -z "$output" ] \
    || { echo "$output"; false; }
  if [ -f a ] && [ -f b ]; then :; fi
  [ -n "$a" ] | [ -n "$b" ] && [ -n "$c" ]
  [[ -n "$a" && -n "$b" ]] || false
  run bash -c '
    [ -n "$a" ] && [ -n "$b" ]
    true'
  [ -n "last statement" ] && [ -n "its status is the test's" ]
}
