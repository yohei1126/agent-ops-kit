#!/usr/bin/env bash
# loop-intake named check for scripts/dev-loop-gate.sh.
# Sourced by the gate script, never run on its own. It expects
# issue_file_arg and have_issue_file_flag from the caller.
set -u

issue_file_arg="${issue_file_arg:-}"
have_issue_file_flag="${have_issue_file_flag:-0}"

run_loop_intake() {
  if [ "$have_issue_file_flag" != 1 ] || [ -z "$issue_file_arg" ]; then
    printf 'dev-loop-gate: --check loop-intake needs --issue-file <path>\n' >&2
    return 2
  fi
  if [ ! -f "$issue_file_arg" ] || [ ! -r "$issue_file_arg" ]; then
    printf 'dev-loop-gate: cannot read --issue-file: %s\n' "$issue_file_arg" >&2
    return 2
  fi

  LC_ALL=C awk '
    function fence_run(s, ch,   i, n) {
      n = length(s)
      i = 1
      while (i <= n && substr(s, i, 1) == ch) {
        i++
      }
      return i - 1
    }

    function is_forbidden_how(h) {
      return (h == "how" ||
        h == "how to solve" ||
        h == "how to implement" ||
        h == "steps" ||
        h == "implementation" ||
        h == "implementation plan" ||
        h == "approach" ||
        h == "proposed approach" ||
        h == "solution" ||
        h == "proposed solution" ||
        h == "plan")
    }

    BEGIN {
      in_fence = 0
      fence_ch = ""
      fence_len = 0
      section = ""
      has_why = 0
      why_content = 0
      has_done_when = 0
      done_bullets = 0
      findings = 0
    }

    {
      line = $0
      sub(/\r$/, "", line)
      trimmed = line
      sub(/^[ \t]+/, "", trimmed)
      sub(/[ \t]+$/, "", trimmed)

      if (!in_fence) {
        first = substr(trimmed, 1, 1)
        if (first == "`" || first == "~") {
          flen = fence_run(trimmed, first)
          if (flen >= 3) {
            rest = substr(trimmed, flen + 1)
            if (first == "~" || index(rest, "`") == 0) {
              in_fence = 1
              fence_ch = first
              fence_len = flen
              next
            }
          }
        }
      } else {
        first = substr(trimmed, 1, 1)
        if (first == fence_ch) {
          flen = fence_run(trimmed, fence_ch)
          rest = substr(trimmed, flen + 1)
          if (flen >= fence_len && rest == "") {
            in_fence = 0
            fence_ch = ""
            fence_len = 0
            next
          }
        }
        next
      }

      if (substr(line, 1, 3) == "## ") {
        heading = substr(line, 4)
        sub(/^[ \t]+/, "", heading)
        sub(/[ \t]+$/, "", heading)
        lower = tolower(heading)
        if (lower == "why" || lower == "why it must be solved") {
          has_why = 1
          section = "why"
        } else if (lower == "done when") {
          has_done_when = 1
          section = "done-when"
        } else {
          section = "other"
          if (is_forbidden_how(lower)) {
            findings++
            printf "FAIL prescribes-how: line %d: ## %s\n", NR, heading
          }
        }
        next
      }

      if (substr(line, 1, 2) == "# ") {
        section = ""
        next
      }

      if (section == "why" && trimmed != "") {
        why_content = 1
      } else if (section == "done-when") {
        if (line ~ /^[ \t]*[-*] [ \t]*[^ \t]/) {
          done_bullets = 1
        }
      }
    }

    END {
      if (!has_why) {
        findings++
        printf "FAIL missing-why: missing ## Why heading\n"
      } else if (!why_content) {
        findings++
        printf "FAIL empty-why: ## Why section has no content\n"
      }

      if (!has_done_when) {
        findings++
        printf "FAIL missing-done-when: missing ## Done when heading\n"
      } else if (!done_bullets) {
        findings++
        printf "FAIL empty-done-when: ## Done when section has no bullet items\n"
      }

      if (findings > 0) {
        printf "FAIL loop-intake: %d finding(s)\n", findings
        exit 1
      }
      printf "PASS loop-intake\n"
      exit 0
    }
  ' < "$issue_file_arg"
}
