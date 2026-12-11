#!/usr/bin/env bash
# exit-code-selfcmp named check for scripts/dev-loop-gate.sh.
# Sourced by the gate script, never run on its own. It expects row(), repo,
# and strict from the caller.
#
# Fails when a tracked test script asserts on an exit status by comparing a
# variable to itself. Such an assertion always passes and hides regressions.
# The scope is every tracked shell test script: test_*.sh, *_test.sh, or any
# .sh file under a tests/ or test/ directory, except under a fixtures/
# directory. Comment lines are skipped. Portable awk and bash 3.2 only.
set -u

repo="${repo:-}"
strict="${strict:-0}"

exit_code_selfcmp_hits=0

# exit_code_selfcmp_in_scope <path>
exit_code_selfcmp_in_scope() {
  case "$1" in
    *.sh) ;;
    *) return 1 ;;
  esac
  case "/$1" in
    */fixtures/*) return 1 ;;
    */tests/* | */test/* | */test_*.sh | */*_test.sh) return 0 ;;
  esac
  return 1
}

# exit_code_selfcmp_scan <file>
# Prints the line number of every line that holds a self-comparison.
exit_code_selfcmp_scan() {
  LC_ALL=C awk '
    function norm(t) {
      gsub(/["{}$]/, "", t)
      return t
    }
    function isvar(t) {
      return t ~ /^("\$[A-Za-z_][A-Za-z0-9_]*"|\$[A-Za-z_][A-Za-z0-9_]*|"\$\{[A-Za-z_][A-Za-z0-9_]*\}"|\$\{[A-Za-z_][A-Za-z0-9_]*\}|"\$[0-9?]"|\$[0-9?])$/
    }
    BEGIN {
      tok = "\"?\\$(\\{[A-Za-z_][A-Za-z0-9_]*\\}|[A-Za-z_][A-Za-z0-9_]*|[0-9?])\"?"
      ops = "(-eq|-ne|-lt|-le|-gt|-ge|==|=|!=)"
      re_test = "(\\[\\[?|test)[ \t]+" tok "[ \t]+" ops "[ \t]+" tok
      re_arith = "\\(\\([ \t]*\\$?[A-Za-z_][A-Za-z0-9_]*[ \t]*(==|!=|<=|>=|<|>)[ \t]*\\$?[A-Za-z_][A-Za-z0-9_]*"
      re_call = "^[ \t]*[A-Za-z_][A-Za-z0-9_]*(status|exit|rc|code)[A-Za-z0-9_]*[ \t]"
    }
    /^[ \t]*#/ { next }
    {
      hit = 0
      rest = $0
      while (match(rest, re_test)) {
        m = substr(rest, RSTART, RLENGTH)
        n = split(m, f, /[ \t]+/)
        if (norm(f[2]) == norm(f[4])) { hit = 1 }
        rest = substr(rest, RSTART + RLENGTH)
      }
      rest = $0
      while (match(rest, re_arith)) {
        m = substr(rest, RSTART, RLENGTH)
        rest = substr(rest, RSTART + RLENGTH)
        gsub(/[ \t(]/, "", m)
        gsub(/\$/, "", m)
        if (match(m, /(==|!=|<=|>=|<|>)/)) {
          left = substr(m, 1, RSTART - 1)
          right = substr(m, RSTART + RLENGTH)
          if (left == right) { hit = 1 }
        }
      }
      if (match($0, re_call)) {
        n = split(substr($0, RLENGTH + 1), f, /[ \t]+/)
        for (i = 1; i < n; i++) {
          if (isvar(f[i]) && f[i] == f[i + 1]) { hit = 1 }
        }
      }
      if (hit) { print NR }
    }
  ' "$1"
}

run_exit_code_selfcmp() {
  local checked=0
  local path lineno state action

  exit_code_selfcmp_hits=0

  row Gate Name Status Action
  row ---- ------------------------------ ------ ------

  while IFS= read -r -d '' path; do
    if ! exit_code_selfcmp_in_scope "$path"; then
      continue
    fi
    if [ ! -f "$repo/$path" ]; then
      continue
    fi
    checked=$((checked + 1))
    while IFS= read -r lineno; do
      [ -n "$lineno" ] || continue
      row EC "$path:$lineno" FAIL "exit-code assertion compares a variable to itself; compare the actual status to an expected constant"
      exit_code_selfcmp_hits=$((exit_code_selfcmp_hits + 1))
    done < <(exit_code_selfcmp_scan "$repo/$path")
  done < <(git -C "$repo" ls-files -z)

  if [ "$exit_code_selfcmp_hits" -gt 0 ]; then
    state=FAIL
  else
    state=PASS
  fi
  action="$checked files, $exit_code_selfcmp_hits hits"
  row EC exit-code-selfcmp "$state" "$action"

  if [ "$exit_code_selfcmp_hits" -gt 0 ] && [ "$strict" = 1 ]; then
    return 1
  fi
  return 0
}
