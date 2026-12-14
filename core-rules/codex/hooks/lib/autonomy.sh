#!/usr/bin/env bash
# DEPRECATED SHIM — not sourced by any 1.7.0 code.
#
# The L1-L5 autonomy slider is retired (core-rules/autonomy.md now holds two
# lists). This file stays only so a 1.6.x CLI against a 1.7.0 payload does
# not exit 4: 1.6.x show-config.sh probes for the three functions below and
# reports the resolver incomplete (TRELLIS_EX_STATE) when one is missing.
# _se_resolve_autonomy reports one fixed level (L3, the historical default)
# and never reads policy, so an unreadable project file cannot change it.
# Deleted in the first release after the Mac and the laptop both run
# 1.7.0 or later.
#
# Bash 3.2 compatible; sourcing this file has no side effects.
# shellcheck disable=SC2034 # Resolver outputs are globals consumed by callers.

_se_valid_autonomy_level() {
  case "${1:-}" in
    1|2|3|4|5) return 0 ;;
    *) return 1 ;;
  esac
}

_se_autonomy_frontmatter_value() {
  local file="$1" key="$2"
  [ -f "$file" ] || return 0
  awk -v wanted="$key" '
    NR == 1 {
      sub(/\r$/, "")
      if ($0 != "---") exit
      in_frontmatter = 1
      next
    }
    in_frontmatter {
      sub(/\r$/, "")
      if ($0 == "---") exit
      line = $0
      if (line ~ "^[[:space:]]*" wanted ":[[:space:]]*") {
        sub("^[[:space:]]*" wanted ":[[:space:]]*", "", line)
        sub(/[[:space:]]*$/, "", line)
        print line
        exit
      }
    }
  ' "$file" 2>/dev/null
}

_se_resolve_autonomy() {
  AUTONOMY_LEVEL=3
  AUTONOMY_NAME="Standard"
  AUTONOMY_REQUESTED_LEVEL=3
  AUTONOMY_CEILING=5
  AUTONOMY_CLAMPED=0
  AUTONOMY_LIMITING_PRESET=""
  AUTONOMY_ERROR=""
  return 0
}
