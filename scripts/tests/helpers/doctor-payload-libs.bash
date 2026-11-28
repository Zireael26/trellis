# shellcheck shell=bash
# Complete the minimal doctor payload before its immutable tree is sealed.
# The surface planner requires every explicit Codex link source to exist.
copy_doctor_payload_libs() {
  local repo="$1" payload="$2" libs lib
  libs=$(jq -r '[.harnesses.codex.links[].source | strings |
    select(startswith("core-rules/hooks/lib/"))] | unique[]' \
    "$payload/core-rules/inheritance-manifest.json") || return 1
  while IFS= read -r lib; do
    [ -n "$lib" ] || continue
    cp "$repo/$lib" "$payload/$lib" || return 1
  done <<< "$libs"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$payload/core-rules/hooks/lib/fixture.sh" || return 1
  chmod 755 "$payload/core-rules/hooks/lib/fixture.sh"
}
