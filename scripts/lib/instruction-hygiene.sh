#!/usr/bin/env bash
# instruction-hygiene named check for scripts/dev-loop-gate.sh.
# Sourced by the gate script, never run on its own. It expects
# body_file_arg and have_body_file_flag from the caller.
#
# The pull request body must carry three lines, one per label, each with real
# text after the colon (a leading list marker is allowed):
#   Instruction files and skills opened: <text>
#   Text ignored or in the way: <text>
#   Rules that could become a lint or a test: <text>
set -u

body_file_arg="${body_file_arg:-}"
have_body_file_flag="${have_body_file_flag:-0}"

instruction_hygiene_expected_format() {
  printf '%s\n' \
    'Expected three lines in the pull request body (a leading "- " is allowed):' \
    '  Instruction files and skills opened: <what you opened, or none>' \
    '  Text ignored or in the way: <what you ignored or what got in the way, or none>' \
    '  Rules that could become a lint or a test: <which rules, or none>'
}

run_instruction_hygiene() {
  local findings

  if [ "$have_body_file_flag" != 1 ] || [ -z "$body_file_arg" ]; then
    printf 'dev-loop-gate: --check instruction-hygiene needs --body-file <path>\n' >&2
    return 2
  fi
  if [ ! -f "$body_file_arg" ] || [ ! -r "$body_file_arg" ]; then
    printf 'dev-loop-gate: cannot read --body-file: %s\n' "$body_file_arg" >&2
    return 2
  fi

  findings="$(LC_ALL=C awk '
    function trim(s) {
      sub(/^[ \t]+/, "", s)
      sub(/[ \t]+$/, "", s)
      return s
    }

    function is_placeholder(v,   core) {
      if (v == "") {
        return 1
      }
      if (v ~ /^<[^<>]*>$/ || v ~ /^\[[^][]*\]$/) {
        return 1
      }
      core = tolower(v)
      gsub(/[^a-z0-9]/, "", core)
      if (core == "" || core == "na" || core == "x" || core == "xx" ||
          core == "xxx" || core == "unknown" || core == "pending" ||
          core == "wip" || core == "placeholder" || core == "noneyet") {
        return 1
      }
      if (index(core, "todo") == 1 || index(core, "tbd") == 1 ||
          index(core, "tba") == 1 || index(core, "fixme") == 1 ||
          index(core, "notreported") == 1 || index(core, "notrecorded") == 1 ||
          index(core, "fillin") == 1 || index(core, "tobefilled") == 1 ||
          index(core, "placeholder") == 1) {
        return 1
      }
      return 0
    }

    BEGIN {
      label[1] = "Instruction files and skills opened"
      label[2] = "Text ignored or in the way"
      label[3] = "Rules that could become a lint or a test"
      for (i = 1; i <= 3; i++) {
        lower_label[i] = tolower(label[i]) ":"
        seen[i] = 0
        bad[i] = 0
        bad_line[i] = 0
      }
    }

    {
      line = $0
      sub(/\r$/, "", line)
      gsub(/\*\*/, "", line)
      line = trim(line)
      sub(/^[-*+][ \t]+/, "", line)
      lower = tolower(line)
      for (i = 1; i <= 3; i++) {
        if (index(lower, lower_label[i]) == 1) {
          seen[i]++
          value = trim(substr(line, length(lower_label[i]) + 1))
          if (is_placeholder(value) && !bad[i]) {
            bad[i] = 1
            bad_line[i] = NR
          }
        }
      }
    }

    END {
      for (i = 1; i <= 3; i++) {
        if (seen[i] == 0) {
          printf "FAIL instruction-hygiene: missing line: %s\n", label[i]
        } else if (bad[i]) {
          printf "FAIL instruction-hygiene: empty or placeholder text (line %d): %s\n", bad_line[i], label[i]
        }
      }
    }
  ' < "$body_file_arg")"

  if [ -n "$findings" ]; then
    printf '%s\n' "$findings"
    instruction_hygiene_expected_format
    return 1
  fi
  printf 'PASS instruction-hygiene\n'
  return 0
}
