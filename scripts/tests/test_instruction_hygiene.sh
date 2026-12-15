#!/usr/bin/env bash
# Tests for scripts/dev-loop-gate.sh --check instruction-hygiene.
# Local files only, no network.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
gate="$repo_root/scripts/dev-loop-gate.sh"
bash_bin="${BASH:-bash}"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/instruction-hygiene.XXXXXX")"
err_file="$work_tmp/stderr"
: > "$err_file"

out=""
err=""
status=0

trap 'chmod -R u+rwx "$work_tmp" 2>/dev/null || true; rm -rf "$work_tmp"' EXIT

ok() {
  pass=$((pass + 1))
  printf 'PASS %s\n' "$1"
}

bad() {
  fail=$((fail + 1))
  printf 'FAIL %s: %s\n' "$1" "$2"
}

# expect_status <name> <expected exit code>: compares the last run's exit code
# to the expected constant given by the caller.
expect_status() {
  if [ "$status" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "expected exit $2, got $status; stdout: $out; stderr: $err"
  fi
}

expect_out() {
  case "$out" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stdout missing: $2 (got: $out)" ;;
  esac
}

expect_no_out() {
  case "$out" in
    *"$2"*) bad "$1" "stdout should not contain: $2 (got: $out)" ;;
    *) ok "$1" ;;
  esac
}

expect_err() {
  case "$err" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stderr missing: $2 (got: $err)" ;;
  esac
}

run_gate() {
  : > "$err_file"
  out="$(cd "$repo_root" && "$bash_bin" "$gate" "$@" 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
}

l1='Instruction files and skills opened'
l2='Text ignored or in the way'
l3='Rules that could become a lint or a test'

# body_with <file> <value1> <value2> <value3>: a body with the three lines.
body_with() {
  {
    printf 'Closes #1\n\n## Why\n\nSome change.\n\n'
    printf '%s: %s\n' "$l1" "$2"
    printf '%s: %s\n' "$l2" "$3"
    printf '%s: %s\n' "$l3" "$4"
  } > "$1"
}

check_body() {
  run_gate --check instruction-hygiene --body-file "$1"
}

printf '== passing bodies ==\n'

f="$work_tmp/pass.md"
body_with "$f" 'AGENTS.md and the shell skill' 'none' 'exit-code self-compare in test helpers'
check_body "$f"
expect_status "1: three real lines pass" 0
expect_out "1: prints PASS" "PASS instruction-hygiene"

f="$work_tmp/pass-bullets.md"
{
  printf 'Closes #1\n\n'
  printf -- '- %s: AGENTS.md\n' "$l1"
  printf -- '* %s: nothing in the way\n' "$l2"
  printf -- '+ %s: a lint for X\n' "$l3"
} > "$f"
check_body "$f"
expect_status "2: list markers pass" 0

f="$work_tmp/pass-bold.md"
{
  printf -- '- **%s:** AGENTS.md\n' "$l1"
  printf -- '- **%s:** none\n' "$l2"
  printf -- '- **%s:** none\n' "$l3"
} > "$f"
check_body "$f"
expect_status "3: bold labels pass" 0

f="$work_tmp/pass-case.md"
{
  printf 'INSTRUCTION FILES AND SKILLS OPENED: AGENTS.md\n'
  printf 'text ignored or in the way: none\n'
  printf 'rules that could become a lint or a test: none\n'
} > "$f"
check_body "$f"
expect_status "4: label case is ignored" 0

f="$work_tmp/pass-crlf.md"
printf '%s: AGENTS.md\r\n%s: none\r\n%s: none\r\n' "$l1" "$l2" "$l3" > "$f"
check_body "$f"
expect_status "5: CRLF line endings pass" 0

f="$work_tmp/pass-fenced.md"
{
  printf '## Agent notes\n\n```text\n'
  printf -- '- %s: AGENTS.md\n' "$l1"
  printf -- '- %s: none\n' "$l2"
  printf -- '- %s: none\n' "$l3"
  printf '```\n'
} > "$f"
check_body "$f"
expect_status "6: lines inside a code block count (launcher notes)" 0

f="$work_tmp/pass-none-words.md"
body_with "$f" 'none' 'None' 'nothing to report'
check_body "$f"
expect_status "7: a real none answer is accepted" 0

printf '== missing lines ==\n'

f="$work_tmp/empty.md"
: > "$f"
check_body "$f"
expect_status "8: empty body fails" 1
expect_out "8: names first missing line" "missing line: $l1"
expect_out "8: names second missing line" "missing line: $l2"
expect_out "8: names third missing line" "missing line: $l3"
expect_out "8: shows expected format" "Expected three lines in the pull request body"
expect_out "8: shows a format line" "  $l2: <"

f="$work_tmp/miss1.md"
printf '%s: a\n%s: b\n' "$l2" "$l3" > "$f"
check_body "$f"
expect_status "9: missing first line fails" 1
expect_out "9: names the missing line" "missing line: $l1"
expect_no_out "9: does not blame the present line" "missing line: $l2"

f="$work_tmp/miss2.md"
printf '%s: a\n%s: b\n' "$l1" "$l3" > "$f"
check_body "$f"
expect_status "10: missing second line fails" 1
expect_out "10: names the missing line" "missing line: $l2"
expect_no_out "10: does not blame the present line" "missing line: $l1"

f="$work_tmp/miss3.md"
printf '%s: a\n%s: b\n' "$l1" "$l2" > "$f"
check_body "$f"
expect_status "11: missing third line fails" 1
expect_out "11: names the missing line" "missing line: $l3"
expect_no_out "11: does not blame the present line" "missing line: $l2"

f="$work_tmp/nocolon.md"
printf '%s a\n%s b\n%s c\n' "$l1" "$l2" "$l3" > "$f"
check_body "$f"
expect_status "12: labels without a colon fail" 1
expect_out "12: reports a missing line" "missing line: $l1"

f="$work_tmp/midline.md"
printf 'See the %s: a\n%s: b\n%s: c\n' "$l1" "$l2" "$l3" > "$f"
check_body "$f"
expect_status "13: a label in the middle of a sentence does not count" 1
expect_out "13: reports a missing line" "missing line: $l1"

printf '== placeholder text ==\n'

placeholder_case() {
  # <number> <value>: put the value on the first line, real text on the rest.
  local n="$1" value="$2"
  f="$work_tmp/ph-$n.md"
  body_with "$f" "$value" 'none' 'none'
  check_body "$f"
  expect_status "$n: placeholder fails" 1
  expect_out "$n: names the placeholder line" "placeholder text (line 7): $l1"
  expect_out "$n: shows expected format" "Expected three lines"
}

placeholder_case 14 ''
placeholder_case 15 '<list files>'
placeholder_case 16 'TODO'
placeholder_case 17 'TBD'
placeholder_case 18 'not reported'
placeholder_case 19 'N/A'
placeholder_case 20 '...'
placeholder_case 21 '[list here]'
placeholder_case 22 'TODO: fill in'
placeholder_case 23 'Not recorded.'
placeholder_case 24 '   '
placeholder_case 25 'fill in'

f="$work_tmp/ph-second.md"
body_with "$f" 'AGENTS.md' 'TBD' 'none'
check_body "$f"
expect_status "26: placeholder on the second line fails" 1
expect_out "26: names the second line" "placeholder text (line 8): $l2"
expect_no_out "26: does not blame the first line" "(line 7)"

f="$work_tmp/ph-third.md"
body_with "$f" 'AGENTS.md' 'none' '<which rules>'
check_body "$f"
expect_status "27: placeholder on the third line fails" 1
expect_out "27: names the third line" "placeholder text (line 9): $l3"

f="$work_tmp/ph-dup.md"
{
  body_with "$work_tmp/dup-base.md" 'AGENTS.md' 'none' 'none'
  cat "$work_tmp/dup-base.md"
  printf '%s: TODO\n' "$l1"
} > "$f"
check_body "$f"
expect_status "28: a left-over placeholder duplicate fails" 1
expect_out "28: names the placeholder" "placeholder"

f="$work_tmp/ph-all.md"
body_with "$f" '' '' ''
check_body "$f"
expect_status "29: all three empty fails" 1
expect_out "29: first named" "placeholder text (line 7): $l1"
expect_out "29: second named" "placeholder text (line 8): $l2"
expect_out "29: third named" "placeholder text (line 9): $l3"

printf '== usage ==\n'

run_gate --check instruction-hygiene
expect_status "30: no --body-file exits 2" 2
expect_err "30: explains the flag" "needs --body-file"

run_gate --check instruction-hygiene --body-file "$work_tmp/does-not-exist.md"
expect_status "31: missing file exits 2" 2
expect_err "31: names the file" "cannot read --body-file"

run_gate --check instruction-hygiene --body-file=
expect_status "32: empty path exits 2" 2

f="$work_tmp/pass.md"
run_gate --check line-cap --body-file "$f"
expect_status "33: --body-file with another check exits 2" 2
expect_err "33: explains the pairing" "--body-file needs --check instruction-hygiene"

run_gate --check instruction-hygiene --body-file="$f"
expect_status "34: --body-file=path form passes" 0

run_gate --help
expect_status "35: help exits 0" 0
expect_out "35: help lists the check" "instruction-hygiene"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
