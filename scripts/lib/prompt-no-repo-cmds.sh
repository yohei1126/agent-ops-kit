#!/usr/bin/env bash
# prompt-no-repo-cmds named check for the development loop gate.
# Sourced by the gate script, never run on its own. It expects row(), repo,
# and strict from the caller.
#
# Prompt, automation, and routine templates delegate repository-specific
# verification to the target repository's AGENTS.md. Only .md, .markdown, .txt,
# and .prompt template files (case-insensitive) are scanned; shell scripts,
# JSON, YAML, and other code/config files are excluded. Explicit neutral
# examples are exempt; ordinary fenced code is scanned. Portable awk and bash
# 3.2 only.
set -u

repo="${repo:-}"
strict="${strict:-0}"

prompt_no_repo_cmds_hits=0

# prompt_no_repo_cmds_in_scope <path>
prompt_no_repo_cmds_in_scope() {
  local lower

  if [ "${1##*/}" = "AGENTS.md" ]; then
    return 1
  fi
  lower="$(printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
  case "/$lower/" in
    */fixtures/*) return 1 ;;
  esac
  case "$lower" in
    *.md | *.markdown | *.txt | *.prompt) ;;
    *) return 1 ;;
  esac
  case "/$lower/" in
    *prompt*/* | *automation*/* | *routine*/*) return 0 ;;
  esac
  return 1
}

# prompt_no_repo_cmds_scan <file>
# Prints the line number of every non-exempt line containing a matching path
# or verification command.
prompt_no_repo_cmds_scan() {
  LC_ALL=C awk '
    function parse_fence(s,   ch, n) {
      sub(/^[ \t]*/, "", s)
      ch = substr(s, 1, 1)
      parsed = 0
      if (ch != "`" && ch != "~") return
      n = 0
      while (substr(s, n + 1, 1) == ch) n++
      if (n < 3) return
      parsed = 1
      parsed_ch = ch
      parsed_len = n
      parsed_rest = substr(s, n + 1)
    }
    function command_match(s, re,   after) {
      if (!match(s, re)) return 0
      after = substr(s, RSTART + RLENGTH, 1)
      return after == "" || after ~ /[^A-Za-z0-9_-]/
    }
    function relative_path_match(s,   after) {
      if (!match(s, re_relative_path)) return 0
      after = substr(s, RSTART + RLENGTH, 1)
      return after == "" || after ~ /[^A-Za-z0-9_.\/-]/
    }
    function command_hit(s) {
      return command_match(s, re_npm_test) || command_match(s, re_npm_run) ||
        command_match(s, re_runner) || command_match(s, re_npx) ||
        command_match(s, re_make) || command_match(s, re_cargo) ||
        command_match(s, re_go) || command_match(s, re_bash_n) ||
        command_match(s, re_standalone) || command_match(s, re_jvm) ||
        command_match(s, re_gradlew)
    }
    BEGIN {
      b = "(^|[^A-Za-z0-9_.-])"
      p = "(^|[^A-Za-z0-9_.\/-])"
      target = "(test|lint|check|build|verify)"
      target_tail = "([:/._-][A-Za-z0-9_.:/-]*)?"

      npm = "n" "pm"
      pnpm = "p" "npm"
      npx = "n" "px"
      py_test = "py" "test"
      shell_check = "shell" "check"
      action_lint = "action" "lint"
      markdown_lint = "mark" "downlint"
      es_lint = "es" "lint"
      ts_c = "t" "sc"
      ru_ff = "r" "uff"
      my_py = "my" "py"
      gradle_w = "gradle" "w"

      re_npm_test = b npm "[ \t]+test"
      re_npm_run = b npm "[ \t]+run[ \t]+" target target_tail
      re_runner = b "(" pnpm "|yarn)[ \t]+(run[ \t]+)?" target target_tail
      re_npx = b npx "[ \t]+(vitest|jest|" es_lint "|" ts_c "|" markdown_lint "(-cli2?)?|" ru_ff "|" my_py ")"
      re_make = b "make[ \t]+(test|check|lint|verify|ci)" target_tail
      re_cargo = b "cargo[ \t]+(test|clippy|fmt)"
      re_go = b "go[ \t]+(test|vet)"
      re_bash_n = b "bash[ \t]+-n"
      re_standalone = b "(" py_test "|" shell_check "|" action_lint "|" ts_c "|" ru_ff "|" my_py "|" es_lint "|" markdown_lint "(-cli2?)?)"
      re_jvm = b "(mvn|gradle)[ \t]+test"
      re_gradlew = b "(\\./)?" gradle_w "[ \t]+test"

      scripts_dir = "scr" "ipts"
      tools_dir = "to" "ols"
      bin_dir = "b" "in"
      github_dir = ".git" "hub"
      path_token = "[^ \t]+"
      re_named_path = p "((\\./)?(" scripts_dir "|" tools_dir "|" bin_dir ")/|" github_dir "/" scripts_dir "/)" path_token
      name = "[A-Za-z0-9_.-]+"
      re_relative_path = p "(\\./|\\.\\./)*" name "(/" name ")*\\.(sh|py|bash|mjs|js|ts)"
    }
    {
      line = $0
      is_start = line ~ /<!--[ \t]*prompt-no-repo-cmds:example[ \t]*-->/
      is_end = line ~ /<!--[ \t]*prompt-no-repo-cmds:end[ \t]*-->/
      if (is_start || is_end) {
        if (is_start) html_example = 1
        if (is_end) html_example = 0
        next
      }
      if (html_example) next

      parse_fence(line)
      if (in_fence) {
        if (parsed && parsed_ch == fence_ch && parsed_len >= fence_len && parsed_rest ~ /^[ \t]*$/) {
          in_fence = 0
          neutral_fence = 0
          next
        }
        if (neutral_fence) next
      } else if (parsed) {
        in_fence = 1
        fence_ch = parsed_ch
        fence_len = parsed_len
        info = tolower(parsed_rest)
        neutral_fence = info ~ /(^|[^a-z0-9_])(example|neutral)([^a-z0-9_]|$)/
        next
      }

      scan = line
      gsub(/https?:\/\/[^ \t]+/, " ", scan)
      if (scan ~ re_named_path || relative_path_match(scan) || command_hit(scan)) {
        print NR
      }
    }
  ' "$1"
}

run_prompt_no_repo_cmds() {
  local checked=0
  local path lineno state action

  prompt_no_repo_cmds_hits=0

  row Gate Name Status Action
  row ---- ------------------------------ ------ ------

  while IFS= read -r -d '' path; do
    if ! prompt_no_repo_cmds_in_scope "$path"; then
      continue
    fi
    if [ ! -f "$repo/$path" ]; then
      continue
    fi
    checked=$((checked + 1))
    while IFS= read -r lineno; do
      [ -n "$lineno" ] || continue
      row PC "$path:$lineno" FAIL "hardcoded repo-specific command or script path in a prompt template; move repo-specific commands to the target repo's AGENTS.md"
      prompt_no_repo_cmds_hits=$((prompt_no_repo_cmds_hits + 1))
    done < <(prompt_no_repo_cmds_scan "$repo/$path")
  done < <(git -C "$repo" ls-files -z)

  if [ "$prompt_no_repo_cmds_hits" -gt 0 ]; then
    state=FAIL
  else
    state=PASS
  fi
  action="$checked files, $prompt_no_repo_cmds_hits hits"
  row PC prompt-no-repo-cmds "$state" "$action"

  if [ "$prompt_no_repo_cmds_hits" -gt 0 ] && [ "$strict" = 1 ]; then
    return 1
  fi
  return 0
}
