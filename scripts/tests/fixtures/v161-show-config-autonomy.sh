# shellcheck shell=bash disable=SC2034
# Pinned extract of v1.6.1 scripts/show-config.sh lines 221-300:
# show_config_valid_autonomy_level, show_config_preset_has_frontmatter,
# show_config_preset_frontmatter_value and show_config_validate_active_presets.
# Verbatim from `git show v1.6.1:scripts/show-config.sh`; do not edit by hand —
# re-extract from the tag if v1.6.1 ever changes (it will not).
show_config_valid_autonomy_level() {
  case "${1:-}" in
    1|2|3|4|5) return 0 ;;
    *) return 1 ;;
  esac
}

show_config_preset_has_frontmatter() {
  local file="$1"
  awk '
    NR == 1 {
      sub(/\r$/, "")
      if ($0 != "---") exit 1
      next
    }
    {
      sub(/\r$/, "")
    }
    $0 == "---" {
      valid = 1
      exit
    }
    END {
      exit(valid ? 0 : 1)
    }
  ' "$file" >/dev/null 2>&1
}

show_config_preset_frontmatter_value() {
  local file="$1" key="$2"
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

SHOW_CONFIG_PRESET_ERROR=""
show_config_validate_active_presets() {
  local manifest="$1" policy_root="$2" preset preset_file preset_default preset_ceiling
  SHOW_CONFIG_PRESET_ERROR=""
  while IFS= read -r preset; do
    [ -n "$preset" ] || continue
    preset_file="$policy_root/core-rules/presets/$preset.md"
    if [ -L "$preset_file" ] || [ ! -f "$preset_file" ]; then
      SHOW_CONFIG_PRESET_ERROR="active preset $preset is missing from the verified immutable payload"
      return 1
    fi
    if ! show_config_preset_has_frontmatter "$preset_file"; then
      SHOW_CONFIG_PRESET_ERROR="active preset $preset has malformed frontmatter in the verified immutable payload"
      return 1
    fi
    preset_default="$(show_config_preset_frontmatter_value "$preset_file" autonomy_default)"
    preset_ceiling="$(show_config_preset_frontmatter_value "$preset_file" autonomy_ceiling)"
    if [ -n "$preset_default" ] && ! show_config_valid_autonomy_level "$preset_default"; then
      SHOW_CONFIG_PRESET_ERROR="active preset $preset has an invalid autonomy_default in the verified immutable payload"
      return 1
    fi
    if [ -n "$preset_ceiling" ] && ! show_config_valid_autonomy_level "$preset_ceiling"; then
      SHOW_CONFIG_PRESET_ERROR="active preset $preset has an invalid autonomy_ceiling in the verified immutable payload"
      return 1
    fi
  done < <(jq -r '.presets[]? | strings' "$manifest" 2>/dev/null)
  return 0
}

