@test "a here-string is not a heredoc" {
  run cat <<<'n'
  [[ a == b ]]
  true
}
@test "an escaped quote in an ANSI-C string does not open one" {
  run echo $'don\'t'
  [[ a == b ]]
  true
}
@test "an operator inside quotes is not a heredoc" {
  run echo 'usage: x <<END'
  [[ a == b ]]
  true
}
@test "a quote the scanner cannot follow" {
  run echo "$(tr -d "'" <<<x)"
  true
}
@test "is forgotten at the next test" {
  [[ a == b ]]
  true
}
