#!/usr/bin/env bash
# Tests for scripts/lane-tally.sh.
# Uses fixture files and a fake gh on PATH. No network. Bash 3.2 compatible.
set -u

# mktemp must land under /tmp for every run.
export TMPDIR=/tmp

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tally="$repo_root/scripts/lane-tally.sh"
fixtures="$repo_root/scripts/tests/fixtures/lane-tally"
records="$fixtures/records.ndjson"
events="$fixtures/events.ndjson"
aliases="$fixtures/aliases.tsv"

# The script emits no events; an inherited emitter setting must not matter.
unset EVENT_STREAM_EMIT EVENT_STREAM_SINK

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR%/}/lane-tally-test.XXXXXX")" || exit 1
trap 'rm -rf "$work_tmp"' EXIT

out=""
err=""
status=0
err_file="$work_tmp/stderr"
argv_file="$work_tmp/gh-argv"
fake_bin="$work_tmp/bin"
gh_path="$fake_bin:$PATH"

mkdir -p "$fake_bin"
: > "$argv_file"
: > "$err_file"

ok() {
  pass=$((pass + 1))
  printf 'PASS %s\n' "$1"
}

bad() {
  fail=$((fail + 1))
  printf 'FAIL %s: %s\n' "$1" "$2"
}

run_tally() {
  : > "$err_file"
  out="$("$@" 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
}

expect_status() {
  if [ "$status" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "expected exit $2, got $status; stderr: $err"
  fi
}

expect_out() {
  case "$out" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stdout missing '$2'; got:\n$out" ;;
  esac
}

expect_no_out() {
  case "$out" in
    *"$2"*) bad "$1" "stdout must not contain '$2'" ;;
    *) ok "$1" ;;
  esac
}

expect_empty_out() {
  if [ -z "$out" ]; then
    ok "$1"
  else
    bad "$1" "stdout must be empty; got:\n$out"
  fi
}

expect_err() {
  case "$err" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stderr missing '$2'; got: $err" ;;
  esac
}

expect_no_err() {
  case "$err" in
    *"$2"*) bad "$1" "stderr must not contain '$2'; got: $err" ;;
    *) ok "$1" ;;
  esac
}

expect_empty_err() {
  if [ -z "$err" ]; then
    ok "$1"
  else
    bad "$1" "stderr must be empty; got: $err"
  fi
}

# expect_eq LABEL ACTUAL EXPECTED: two different values, never a variable
# compared with itself.
expect_eq() {
  if [ "$2" = "$3" ]; then
    ok "$1"
  else
    bad "$1" "expected:\n$3\ngot:\n$2"
  fi
}

expect_out_eq() {
  expect_eq "$1" "$out" "$2"
}

expect_file_eq() {
  expect_eq "$1" "$(cat "$2")" "$3"
}

# trow FIELDS...: one tally row, fields joined by a tab.
trow() {
  local first=1
  local field
  for field in "$@"; do
    if [ "$first" -eq 1 ]; then
      printf '%s' "$field"
      first=0
    else
      printf '\t%s' "$field"
    fi
  done
  printf '\n'
}

# nth_line N: the Nth line of stdout.
nth_line() {
  printf '%s\n' "$out" | sed -n "${1}p"
}

# last_line: the last line of stdout.
last_line() {
  printf '%s\n' "$out" | tail -n 1
}

# The fake gh records each argument on its own line and answers from fixtures.
# LT_GH_FAIL=1 fails every call; LT_GH_FAIL=issue fails only the Issue read.
# LT_GH_GARBAGE=1 answers the list with text that is not JSON.
cat > "$fake_bin/gh" <<'EOF'
#!/usr/bin/env bash
set -u
printf '%s\n' "$@" >> "${LT_GH_ARGV:-/dev/null}"
if [ "${LT_GH_FAIL:-0}" = 1 ]; then
  printf 'gh: STUB-PRIVATE-NOISE not logged in\n' >&2
  exit 1
fi
case "$1" in
  pr)
    if [ "${LT_GH_GARBAGE:-0}" = 1 ]; then
      printf 'not a json list\n'
      exit 0
    fi
    cat "${LT_PR_LIST:?}"
    ;;
  issue)
    if [ "${LT_GH_FAIL:-0}" = issue ]; then
      printf 'gh: STUB-PRIVATE-NOISE cannot read the Issue\n' >&2
      exit 1
    fi
    cat "${LT_FIXTURES:?}/issue-${3:-none}.json" 2>/dev/null || exit 1
    ;;
  *)
    printf 'fake gh: unexpected command\n' >&2
    exit 1
    ;;
esac
EOF
chmod +x "$fake_bin/gh"

# make_tool_path DIR TOOL...: a PATH directory holding links to the named
# tools only.
make_tool_path() {
  local dir="$1"
  shift
  local tool found
  mkdir -p "$dir"
  for tool in "$@"; do
    found="$(command -v "$tool" 2>/dev/null || true)"
    if [ -n "$found" ]; then
      ln -s "$found" "$dir/$tool"
    fi
  done
}

# run_collect ARGS...: collect with the fake gh on PATH. The caller sets
# LT_GH_FAIL, LT_GH_GARBAGE, or LT_PR_LIST to change what the fake gh does.
run_collect() {
  : > "$err_file"
  : > "$argv_file"
  out="$(LT_GH_FAIL="${LT_GH_FAIL:-0}" LT_GH_GARBAGE="${LT_GH_GARBAGE:-0}" \
    LT_GH_ARGV="$argv_file" LT_FIXTURES="$fixtures" \
    LT_PR_LIST="${LT_PR_LIST:-$fixtures/pr-list.json}" \
    PATH="$gh_path" /bin/bash "$tally" collect "$@" 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
}

# argv_count PATTERN: how many recorded gh arguments match the whole-line
# basic regular expression PATTERN.
argv_count() {
  grep -c -x -e "$1" "$argv_file"
}

main_args=(--input "$records" --events "$events" --aliases "$aliases")

expected_main="$(trow example-owner/example-repo 7 coding-lane-a coding-lane-a ok match machine-gate
trow example-owner/example-repo 8 coding-lane-b none unknown no-actual decision-model
trow example-owner/example-repo 9 unmapped docs-lane stopped unmapped missing
trow example-owner/example-repo 10 none docs-lane unknown no-recommendation missing
trow example-owner/example-repo 11 none none unknown no-recommendation missing
trow example-owner/example-repo 12 docs-lane docs-lane unknown match machine-gate
trow example-owner/example-repo 13 docs-lane coding-lane-a failed mismatch decision-model
trow example-owner/example-repo 14 review-lane none unknown no-actual missing
trow example-owner/example-repo 15 unmapped none unknown unmapped decision-model
printf '%s\n' 'total 9' 'match 2' 'mismatch 1' 'unmapped 2' \
  'no-recommendation 2' 'no-actual 2' 'match-rate 67%' 'mismatches:' \
  '  example-owner/example-repo#13 docs-lane -> coding-lane-a (failed)' \
  'chooser machine-gate 2 match 2 mismatch 0 match-rate 100%' \
  'chooser decision-model 3 match 0 mismatch 1 match-rate 0%' \
  'chooser missing 4 match 0 mismatch 0 match-rate n/a')"

row7="$(trow example-owner/example-repo 7 coding-lane-a coding-lane-a ok match machine-gate)"
row8="$(trow example-owner/example-repo 8 coding-lane-b none unknown no-actual decision-model)"
row8_no_alias="$(trow example-owner/example-repo 8 unmapped none unknown unmapped decision-model)"
row9="$(trow example-owner/example-repo 9 unmapped docs-lane stopped unmapped missing)"
row10="$(trow example-owner/example-repo 10 none docs-lane unknown no-recommendation missing)"
row11="$(trow example-owner/example-repo 11 none none unknown no-recommendation missing)"
row12="$(trow example-owner/example-repo 12 docs-lane docs-lane unknown match machine-gate)"
row13="$(trow example-owner/example-repo 13 docs-lane coding-lane-a failed mismatch decision-model)"
row14="$(trow example-owner/example-repo 14 review-lane none unknown no-actual missing)"
row15="$(trow example-owner/example-repo 15 unmapped none unknown unmapped decision-model)"

printf '== help, commands, and xtrace ==\n'

run_tally /bin/bash "$tally" --help
expect_status "1: help exits 0" 0
expect_out "1: help documents collect" "collect"
expect_out "1: help documents tally" "tally"
expect_out "1: help documents exit codes" "Exit codes:"

run_tally /bin/bash "$tally"
expect_status "2: no command exits 2" 2
expect_empty_out "2: no command prints nothing on stdout"

run_tally /bin/bash "$tally" bogus
expect_status "3: unknown command exits 2" 2
expect_err "3: the unknown command is named" "unknown command"

run_tally /bin/bash "$tally" tally "${main_args[@]+"${main_args[@]}"}"
expect_status "4: tally on the main fixture exits 0" 0
expect_out_eq "5: tsv prints the sorted rows and then the summary" "$expected_main"
expect_empty_err "5: a clean tally prints nothing on stderr"

expect_eq "6: match: text after Lane: up to the first semicolon, trimmed and lowercased" \
  "$(nth_line 1)" "$row7"
expect_eq "7: the first Lane line of the section wins" "$(nth_line 1 | cut -f3)" "coding-lane-a"
expect_eq "8: result comes from the latest job.finished" "$(nth_line 1 | cut -f5)" "ok"
expect_eq "9: alias hit maps the recommended phrase to a lane id" "$(nth_line 2)" "$row8"
expect_eq "10: a section without a Lane line is unmapped and a later heading's Lane line is not read" \
  "$(nth_line 3 | cut -f3)" "unmapped"
expect_eq "11: actual comes from an event matched by the closing Issue" "$(nth_line 3 | cut -f4)" "docs-lane"
expect_eq "12: result comes from an event matched by the closing Issue" "$(nth_line 3 | cut -f5)" "stopped"
expect_eq "13: a phrase with no alias and no lane id is unmapped" "$(nth_line 3)" "$row9"
expect_eq "14: no closing Issue gives no-recommendation and keeps the actual lane" \
  "$(nth_line 4)" "$row10"
expect_eq "15: an Issue without the section gives none" "$(nth_line 5)" "$row11"
expect_eq "16: actual falls back to the last Lane line of the pull request body" \
  "$(nth_line 6)" "$row12"
expect_eq "17: an event of another repository is ignored" "$(nth_line 6 | cut -f4)" "docs-lane"
expect_eq "18: the latest event with a lane wins over an earlier one" "$(nth_line 7)" "$row13"
expect_eq "19: a heading inside a code fence is not a section" "$(nth_line 7 | cut -f3)" "docs-lane"
expect_eq "20: result comes from job.stopped" "$(nth_line 7 | cut -f5)" "failed"
expect_eq "21: a real recommendation without an actual lane is no-actual" "$(nth_line 8)" "$row14"
expect_eq "22: no terminal event gives an unknown result" "$(nth_line 8 | cut -f5)" "unknown"
expect_eq "23: an event lane outranks the Lane line of the pull request body" "$(nth_line 3)" "$row9"
expect_eq "24: an event lane prints in lowercase" "$(nth_line 1 | cut -f4)" "coding-lane-a"
expect_eq "25: a Lane line of the body is read without regard to letter case" "$(nth_line 6 | cut -f4)" "docs-lane"
expect_eq "26: a lane id longer than 64 characters is unmapped" "$(nth_line 9)" "$row15"
expect_eq "27: a terminal event without an outcome gives an unknown result" "$(nth_line 2 | cut -f5)" "unknown"
expect_eq "28: a terminal event with an unknown outcome word gives an unknown result" "$(nth_line 9 | cut -f5)" "unknown"

printf '== chooser column and summary ==\n'

expect_eq "chooser 1: a list marker is allowed around the Chooser line" \
  "$(nth_line 1 | cut -f7)" "machine-gate"
expect_eq "chooser 2: a decision-model Chooser line reaches the last column" \
  "$(nth_line 2 | cut -f7)" "decision-model"
expect_eq "chooser 3: an invalid chooser value is missing" \
  "$(nth_line 3 | cut -f7)" "missing"
expect_eq "chooser 4: no closing Issue is missing" \
  "$(nth_line 4 | cut -f7)" "missing"
expect_eq "chooser 5: no Recommended lane section is missing" \
  "$(nth_line 5 | cut -f7)" "missing"
expect_eq "chooser 6: a second machine-gate row keeps its chooser" \
  "$(nth_line 6 | cut -f7)" "machine-gate"
expect_eq "chooser 7: an empty Chooser line is missing" \
  "$(nth_line 8 | cut -f7)" "missing"
expect_eq "chooser 8: surrounding whitespace is allowed" \
  "$(nth_line 9 | cut -f7)" "decision-model"
expect_out "chooser 9: the machine-gate summary line is printed" \
  "chooser machine-gate 2 match 2 mismatch 0 match-rate 100%"
expect_out "chooser 10: the decision-model summary line is printed" \
  "chooser decision-model 3 match 0 mismatch 1 match-rate 0%"
expect_out "chooser 11: the missing summary line is printed" \
  "chooser missing 4 match 0 mismatch 0 match-rate n/a"

before_ck="$(cksum "$records" "$events" "$aliases")"
run_tally /bin/bash "$tally" tally "${main_args[@]+"${main_args[@]}"}"
after_ck="$(cksum "$records" "$events" "$aliases")"
expect_eq "29: tally never modifies its input files" "$before_ck" "$after_ck"

run_tally /bin/bash "$tally" tally --input "$records" --events "$events"
expect_status "30: tally without --aliases exits 0" 0
expect_eq "31: without the alias table the phrase is unmapped" "$(nth_line 2)" "$row8_no_alias"

expected_block="$(printf '%s\n' 'total 9' 'match 2' 'mismatch 1' 'unmapped 2' \
  'no-recommendation 2' 'no-actual 2' 'match-rate 67%' 'mismatches:' \
  '  example-owner/example-repo#13 docs-lane -> coding-lane-a (failed)' \
  'chooser machine-gate 2 match 2 mismatch 0 match-rate 100%' \
  'chooser decision-model 3 match 0 mismatch 1 match-rate 0%' \
  'chooser missing 4 match 0 mismatch 0 match-rate n/a')"

run_tally /bin/bash "$tally" tally "${main_args[@]+"${main_args[@]}"}" --format summary
expect_status "32: summary format exits 0" 0
expect_out_eq "33: summary prints only the summary block" "$expected_block"
expect_no_out "34: summary prints no row" "$row7"

run_tally /bin/bash "$tally" tally "${main_args[@]+"${main_args[@]}"}" --format=tsv
expect_status "35: --format=tsv is accepted" 0
expect_out_eq "36: --format=tsv equals the default" "$expected_main"

run_tally /bin/bash -x "$tally" tally "${main_args[@]+"${main_args[@]}"}"
expect_status "37: bash -x on tally exits 2" 2
expect_err "37: bash -x names xtrace" "xtrace"
expect_empty_out "37: bash -x prints no rows"

printf '== ordering, determinism, and blank lines ==\n'

order="$fixtures/order.ndjson"
expected_order="$(trow example-owner/example-repo 2 none none unknown no-recommendation missing
trow example-owner/example-repo 10 none none unknown no-recommendation missing
trow example-owner/other-repo 1 none none unknown no-recommendation missing
trow example-owner/other-repo 10 none none unknown no-recommendation missing
printf '%s\n' 'total 4' 'match 0' 'mismatch 0' 'unmapped 0' \
  'no-recommendation 4' 'no-actual 0' 'match-rate n/a' 'mismatches:' \
  'chooser machine-gate 0 match 0 mismatch 0 match-rate n/a' \
  'chooser decision-model 0 match 0 mismatch 0 match-rate n/a' \
  'chooser missing 4 match 0 mismatch 0 match-rate n/a')"

run_tally /bin/bash "$tally" tally --input "$order"
first_run="$out"
expect_status "38: ordering fixture exits 0" 0
expect_out_eq "39: rows sort by repository, then by numeric pull request" "$expected_order"
expect_out "40: zero match plus zero mismatch gives n/a" "match-rate n/a"

run_tally /bin/bash "$tally" tally --input "$order"
expect_eq "41: two runs print the same output" "$out" "$first_run"

# The same records with blank lines and no final newline.
blank="$work_tmp/blank.ndjson"
{
  sed -n '1p' "$order"
  printf '\n   \n'
  sed -n '2,3p' "$order"
  printf '\n'
  sed -n '4p' "$order"
} > "$blank"
run_tally /bin/bash "$tally" tally --input "$blank"
expect_status "42: blank lines and a missing final newline exit 0" 0
expect_out_eq "43: blank lines change nothing" "$out" "$expected_order"

# The same events split over two --events files.
awk 'NR % 2 == 1' "$events" > "$work_tmp/events-a.ndjson"
awk 'NR % 2 == 0' "$events" > "$work_tmp/events-b.ndjson"
run_tally /bin/bash "$tally" tally --input "$records" \
  --events "$work_tmp/events-a.ndjson" --events "$work_tmp/events-b.ndjson" \
  --aliases "$aliases"
expect_status "44: two --events files exit 0" 0
expect_out_eq "45: events split over two files give the same tally" "$out" "$expected_main"

# Only the other repository's event: nothing may match, so the body lane stays.
other_repo_events="$work_tmp/other-repo.ndjson"
grep '"example-owner/other-repo"' "$events" > "$other_repo_events"
run_tally /bin/bash "$tally" tally --input "$records" --events "$other_repo_events"
expect_status "46: events of another repository exit 0" 0
expect_eq "47: another repository's event alone leaves the actual lane alone" \
  "$(nth_line 6)" "$row12"

printf '== summary math ==\n'

two="$work_tmp/two.ndjson"
sed -n '1p;7p' "$records" > "$two"
expected_two="$(trow example-owner/example-repo 7 coding-lane-a coding-lane-a ok match machine-gate
trow example-owner/example-repo 13 docs-lane coding-lane-a failed mismatch decision-model
printf '%s\n' 'total 2' 'match 1' 'mismatch 1' 'unmapped 0' \
  'no-recommendation 0' 'no-actual 0' 'match-rate 50%' 'mismatches:' \
  '  example-owner/example-repo#13 docs-lane -> coding-lane-a (failed)' \
  'chooser machine-gate 1 match 1 mismatch 0 match-rate 100%' \
  'chooser decision-model 1 match 0 mismatch 1 match-rate 0%' \
  'chooser missing 0 match 0 mismatch 0 match-rate n/a')"

run_tally /bin/bash "$tally" tally --input "$two" --events "$events"
expect_status "48: one match and one mismatch exit 0" 0
expect_out_eq "49: one of two matches is 50 percent" "$expected_two"

sed -n '1p' "$records" > "$work_tmp/one.ndjson"
expected_one="$(trow example-owner/example-repo 7 coding-lane-a coding-lane-a ok match machine-gate
printf '%s\n' 'total 1' 'match 1' 'mismatch 0' 'unmapped 0' \
  'no-recommendation 0' 'no-actual 0' 'match-rate 100%' 'mismatches:' \
  'chooser machine-gate 1 match 1 mismatch 0 match-rate 100%' \
  'chooser decision-model 0 match 0 mismatch 0 match-rate n/a' \
  'chooser missing 0 match 0 mismatch 0 match-rate n/a')"

run_tally /bin/bash "$tally" tally --input "$work_tmp/one.ndjson" --events "$events"
expect_status "50: one match exits 0" 0
expect_out_eq "51: one of one matches is 100 percent and lists no mismatch" "$expected_one"
expect_eq "52: with no mismatch the chooser summary follows the mismatches heading" \
  "$(last_line)" "chooser missing 0 match 0 mismatch 0 match-rate n/a"

sed -n '7p' "$records" > "$work_tmp/one-mismatch.ndjson"
expected_zero="$(trow example-owner/example-repo 13 docs-lane coding-lane-a failed mismatch decision-model
printf '%s\n' 'total 1' 'match 0' 'mismatch 1' 'unmapped 0' \
  'no-recommendation 0' 'no-actual 0' 'match-rate 0%' 'mismatches:' \
  '  example-owner/example-repo#13 docs-lane -> coding-lane-a (failed)' \
  'chooser machine-gate 0 match 0 mismatch 0 match-rate n/a' \
  'chooser decision-model 1 match 0 mismatch 1 match-rate 0%' \
  'chooser missing 0 match 0 mismatch 0 match-rate n/a')"

run_tally /bin/bash "$tally" tally --input "$work_tmp/one-mismatch.ndjson" --events "$events"
expect_status "53: one mismatch exits 0" 0
expect_out_eq "54: zero of one matches is 0 percent" "$expected_zero"

: > "$work_tmp/empty.ndjson"
run_tally /bin/bash "$tally" tally --input "$work_tmp/empty.ndjson"
expect_status "55: an empty input exits 0" 0
expect_out_eq "56: an empty input tallies to zero" "$(printf '%s\n' 'total 0' 'match 0' \
  'mismatch 0' 'unmapped 0' 'no-recommendation 0' 'no-actual 0' 'match-rate n/a' \
  'mismatches:' \
  'chooser machine-gate 0 match 0 mismatch 0 match-rate n/a' \
  'chooser decision-model 0 match 0 mismatch 0 match-rate n/a' \
  'chooser missing 0 match 0 mismatch 0 match-rate n/a')"

printf '== malformed input and aliases ==\n'

run_tally /bin/bash "$tally" tally --input "$fixtures/malformed.ndjson"
expect_status "57: a malformed input line exits 2" 2
expect_err "57: the error names the line number" "malformed input line 3"
expect_no_err "57: the error does not echo the line" "UNPRINTED-BODY-TEXT"
expect_empty_out "57: a malformed input prints no rows"

# malformed_case LABEL FILE LINE-TEXT: the file holds a malformed line that
# carries UNPRINTED-BODY-TEXT; the error must name the line and never echo it.
malformed_case() {
  run_tally /bin/bash "$tally" tally --input "$2"
  expect_status "$1 exits 2" 2
  expect_err "$1 names the line" "$3"
  expect_no_err "$1 does not echo the line" "UNPRINTED-BODY-TEXT"
  expect_empty_out "$1 prints no rows"
}

good_line="$(sed -n '1p' "$records")"
bad_pr='{"repo":"example-owner/example-repo","pr":"UNPRINTED-BODY-TEXT","merged_at":null,"pr_body":"","issue":null,"issue_body":""}'
bad_pr_zero='{"repo":"example-owner/example-repo","pr":0,"merged_at":"UNPRINTED-BODY-TEXT","pr_body":"","issue":null,"issue_body":""}'
bad_repo='{"repo":"UNPRINTED-BODY-TEXT","pr":1,"merged_at":null,"pr_body":"","issue":null,"issue_body":""}'
bad_issue='{"repo":"example-owner/example-repo","pr":1,"merged_at":null,"pr_body":"","issue":0,"issue_body":"UNPRINTED-BODY-TEXT"}'
bad_missing='{"repo":"example-owner/example-repo","pr":1,"merged_at":null,"pr_body":"UNPRINTED-BODY-TEXT","issue":null}'
bad_body='{"repo":"example-owner/example-repo","pr":1,"merged_at":null,"pr_body":["UNPRINTED-BODY-TEXT"],"issue":null,"issue_body":""}'

printf '%s\nUNPRINTED-BODY-TEXT is not json\n' "$good_line" > "$work_tmp/m-not-json.ndjson"
malformed_case "58: a line that is not JSON" "$work_tmp/m-not-json.ndjson" "line 2"

printf '%s\n' "$bad_pr" > "$work_tmp/m-pr-text.ndjson"
malformed_case "59: a text pull request number" "$work_tmp/m-pr-text.ndjson" "line 1"

printf '%s\n' "$bad_pr_zero" > "$work_tmp/m-pr-zero.ndjson"
malformed_case "60: pull request number zero" "$work_tmp/m-pr-zero.ndjson" "line 1"

printf '%s\n' "$bad_repo" > "$work_tmp/m-repo.ndjson"
malformed_case "61: a repository without an owner" "$work_tmp/m-repo.ndjson" "line 1"

printf '%s\n' "$bad_issue" > "$work_tmp/m-issue-zero.ndjson"
malformed_case "62: closing Issue number zero" "$work_tmp/m-issue-zero.ndjson" "line 1"

printf '%s\n' "$bad_missing" > "$work_tmp/m-missing-key.ndjson"
malformed_case "63: a missing issue_body key" "$work_tmp/m-missing-key.ndjson" "line 1"

printf '%s\n' "$bad_body" > "$work_tmp/m-body-list.ndjson"
malformed_case "64: a pull request body that is not a string" "$work_tmp/m-body-list.ndjson" "line 1"

printf '%s\n%s\n' "$good_line" "$good_line" > "$work_tmp/m-duplicate.ndjson"
malformed_case "65: the same pull request twice" "$work_tmp/m-duplicate.ndjson" "line 2"
expect_err "65: a duplicate record is named as one" "duplicate"

run_tally /bin/bash "$tally" tally --input "$order" --aliases "$fixtures/bad-aliases.tsv"
expect_status "66: a malformed aliases line exits 2" 2
expect_err "66: the aliases error names the line" "aliases line 2"
expect_no_err "66: the aliases error does not echo the line" "has spaces in the lane id"
expect_empty_out "66: a malformed aliases file prints no rows"

crlf_aliases="$work_tmp/crlf-aliases.tsv"
printf '# comment with a carriage return\r\n\r\nlow-cost coding lane\tcoding-lane-b\r\n' > "$crlf_aliases"
run_tally /bin/bash "$tally" tally --input "$records" --events "$events" --aliases "$crlf_aliases"
expect_status "67: an aliases file with CRLF line endings exits 0" 0
expect_eq "68: a CRLF alias line still hits" "$(nth_line 2)" "$row8"

dup_aliases="$work_tmp/dup-aliases.tsv"
printf 'low-cost coding lane\tcoding-lane-b\nlow-cost coding lane\tdocs-lane\n' > "$dup_aliases"
run_tally /bin/bash "$tally" tally --input "$records" --aliases "$dup_aliases"
expect_status "69: a duplicate aliases phrase exits 2" 2
expect_err "69: the duplicate aliases line is named" "aliases line 2"
expect_empty_out "69: a duplicate aliases phrase prints no rows"

printf '== bad flags and missing tools ==\n'

run_tally /bin/bash "$tally" tally
expect_status "70: tally without --input exits 2" 2

run_tally /bin/bash "$tally" tally --input
expect_status "71: --input without a value exits 2" 2

run_tally /bin/bash "$tally" tally "${main_args[@]+"${main_args[@]}"}" --bogus
expect_status "72: an unknown option exits 2" 2
expect_empty_out "72: a usage error prints nothing on stdout"

run_tally /bin/bash "$tally" tally "${main_args[@]+"${main_args[@]}"}" --format xml
expect_status "73: an unknown format exits 2" 2

run_tally /bin/bash "$tally" tally "${main_args[@]+"${main_args[@]}"}" extra
expect_status "74: a positional argument exits 2" 2

run_tally /bin/bash "$tally" tally --input "$records" --input "$order"
expect_status "75: --input given twice exits 2" 2

run_tally /bin/bash "$tally" tally --input "$work_tmp/missing.ndjson"
expect_status "76: a missing input file exits 2" 2
expect_err "76: the missing input file is named an input error" "cannot read the input file"

run_tally /bin/bash "$tally" tally --input "$records" --events "$work_tmp/missing.ndjson"
expect_status "77: a missing events file exits 2" 2

run_tally /bin/bash "$tally" tally --input "$records" --aliases "$work_tmp/missing.tsv"
expect_status "78: a missing aliases file exits 2" 2

run_tally /bin/bash "$tally" tally --input "$records" --format
expect_status "79: --format without a value exits 2" 2

run_tally env PATH=/nonexistent /bin/bash "$tally" tally --input "$records"
expect_status "80: missing jq exits 2 for tally" 2
expect_err "80: missing jq is named" "jq is required"

run_tally env PATH=/nonexistent /bin/bash "$tally" collect --repo example-owner/example-repo \
  --since 2026-02-01 --out "$work_tmp/none.ndjson"
expect_status "81: missing jq exits 2 for collect" 2
expect_err "81: missing jq is named for collect" "jq is required"

printf '== collect with a fake gh ==\n'

collect_out="$work_tmp/collected.ndjson"
printf 'OLD CONTENT\n' > "$collect_out"

expected_records="$(printf '%s\n' \
  '{"repo":"example-owner/example-repo","pr":9,"merged_at":"2026-02-02T10:00:00Z","pr_body":"","issue":null,"issue_ref":"none","issue_body":""}' \
  '{"repo":"example-owner/example-repo","pr":12,"merged_at":"2026-02-09T10:00:00Z","pr_body":"## Summary\n\nLane: coding-lane-a\n","issue":5,"issue_ref":"closing","issue_body":"## Recommended lane\n\nLane: coding-lane-a\nChooser: machine-gate\n"}')"

expected_argv="$(printf '%s\n' pr list --repo example-owner/example-repo --state merged \
  --search 'merged:>=2026-02-01 merged:<=2026-02-28' --limit 1000 \
  --json number,title,body,mergedAt,closingIssuesReferences \
  issue view 5 --repo example-owner/example-repo --json number,body)"

run_collect --repo example-owner/example-repo --since 2026-02-01 --until 2026-02-28 \
  --out "$collect_out"
expect_status "82: collect exits 0" 0
expect_empty_out "82: collect prints nothing on stdout"
expect_empty_err "82: collect prints nothing on stderr"
expect_file_eq "83: collect writes one record per merged pull request in number order" \
  "$collect_out" "$expected_records"
expect_file_eq "84: gh receives the merged-window query and reads the lowest closing Issue" \
  "$argv_file" "$expected_argv"

collect_again="$work_tmp/collected-again.ndjson"
run_collect --repo example-owner/example-repo --since 2026-02-01 --out "$collect_again"
expect_status "85: collect without --until exits 0" 0
expect_eq "86: without --until the search argument is the lower bound only" \
  "$(sed -n '8p' "$argv_file")" "merged:>=2026-02-01"
expect_eq "87: without --until no upper bound reaches gh" "$(argv_count 'merged:<=.*')" "0"
expect_file_eq "88: without --until the records are the same" "$collect_again" "$expected_records"
expect_eq "89: collect makes one list call and one Issue call" "$(argv_count 'pr')" "1"
expect_eq "90: the Issue read count is one" "$(argv_count 'issue')" "1"

run_collect --repo example-owner/example-repo --since 2026-03-01 --out "$collect_out"
expect_status "91: a window with no merge exits 0" 0
expect_file_eq "92: a window with no merge writes an empty file" "$collect_out" ""
expect_eq "93: a window with no merge reads no Issue" "$(argv_count 'issue')" "0"

printf 'OLD CONTENT\n' > "$collect_out"
run_collect --repo example-owner/example-repo --since 2026-02-01 --out "$collect_out"
expect_status "94: collect replaces an existing output file" 0
expect_file_eq "95: the replaced output holds the records" "$collect_out" "$expected_records"

printf 'KEEP THIS CONTENT\n' > "$collect_out"

LT_GH_FAIL=1
run_collect --repo example-owner/example-repo --since 2026-02-01 --out "$collect_out"
LT_GH_FAIL=0
expect_status "96: a failed pull request list exits 3" 3
expect_err "96: the failure names the list step" "gh failed to list the merged pull requests"
expect_no_err "96: gh error text is not echoed" "STUB-PRIVATE-NOISE"
expect_empty_out "96: a failed collect prints nothing on stdout"
expect_file_eq "96: a failed collect leaves the output file untouched" \
  "$collect_out" "KEEP THIS CONTENT"
expect_eq "96: no Issue is read after the list fails" "$(argv_count 'issue')" "0"

LT_GH_FAIL=issue
run_collect --repo example-owner/example-repo --since 2026-02-01 --out "$collect_out"
LT_GH_FAIL=0
expect_status "97: a failed Issue read exits 3" 3
expect_err "97: the failure names the Issue" "gh failed to read Issue 5"
expect_no_err "97: the Issue failure does not echo gh error text" "STUB-PRIVATE-NOISE"
expect_file_eq "97: a failed Issue read leaves the output file untouched" \
  "$collect_out" "KEEP THIS CONTENT"

LT_GH_GARBAGE=1
run_collect --repo example-owner/example-repo --since 2026-02-01 --out "$collect_out"
LT_GH_GARBAGE=0
expect_status "98: list text that is not JSON exits 3" 3
expect_err "98: unusable gh data is named" "unusable"
expect_file_eq "98: unusable list text leaves the output file untouched" \
  "$collect_out" "KEEP THIS CONTENT"

# A list whose pull request number is not an integer is unusable too.
garbage_list="$work_tmp/garbage-list.json"
printf '%s\n' '[{"number":"12","body":"","mergedAt":"2026-02-09T10:00:00Z","closingIssuesReferences":[]}]' \
  > "$garbage_list"
LT_PR_LIST="$garbage_list"
run_collect --repo example-owner/example-repo --since 2026-02-01 --out "$collect_out"
LT_PR_LIST=""
expect_status "99: a non-integer pull request number exits 3" 3
expect_file_eq "99: an unusable number leaves the output file untouched" \
  "$collect_out" "KEEP THIS CONTENT"

no_gh="$work_tmp/no-gh"
make_tool_path "$no_gh" bash jq mktemp dirname cat rm
run_tally env PATH="$no_gh" /bin/bash "$tally" collect --repo example-owner/example-repo \
  --since 2026-02-01 --out "$collect_out"
expect_status "100: a missing gh exits 3" 3
expect_err "100: the missing gh is named" "gh is required"

# collect_case LABEL EXPECTED-STDERR-TEXT ARGS...: a usage error that must
# be raised before gh is called.
collect_case() {
  run_collect "${@:3}"
  expect_status "$1 exits 2" 2
  expect_err "$1 is named" "$2"
  expect_eq "$1 never calls gh" "$(cat "$argv_file")" ""
}

collect_case "101: a missing --repo" "--repo is required" \
  --since 2026-02-01 --out "$collect_out"
collect_case "102: a missing --since" "--since is required" \
  --repo example-owner/example-repo --out "$collect_out"
collect_case "103: a missing --out" "--out is required" \
  --repo example-owner/example-repo --since 2026-02-01
collect_case "104: a repository without an owner" "--repo must be owner/repo" \
  --repo example-owner --since 2026-02-01 --out "$collect_out"
collect_case "105: a repository with an option character" "--repo must be owner/repo" \
  --repo 'example-owner/Example;Repo' --since 2026-02-01 --out "$collect_out"
collect_case "106: a date that is not a calendar date" "real date" \
  --repo example-owner/example-repo --since 2026-02-30 --out "$collect_out"
collect_case "107: a date without leading zeros" "YYYY-MM-DD" \
  --repo example-owner/example-repo --since 2026-2-1 --out "$collect_out"
collect_case "108: an --until before --since" "--until must not be before --since" \
  --repo example-owner/example-repo --since 2026-02-05 --until 2026-02-01 --out "$collect_out"
collect_case "109: an unknown flag" "unknown option" \
  --repo example-owner/example-repo --since 2026-02-01 --out "$collect_out" --bogus
collect_case "110: a positional argument" "unexpected argument" \
  --repo example-owner/example-repo --since 2026-02-01 --out "$collect_out" extra

run_collect --repo example-owner/example-repo --since 2026-02-01 --out "$work_tmp"
expect_status "111: --out on a directory exits 2" 2

run_tally env PATH="$gh_path" LT_GH_ARGV="$argv_file" LT_FIXTURES="$fixtures" \
  LT_PR_LIST="$fixtures/pr-list.json" /bin/bash -x "$tally" collect \
  --repo example-owner/example-repo --since 2026-02-01 --out "$collect_out"
expect_status "112: bash -x on collect exits 2" 2
expect_err "112: bash -x on collect names xtrace" "xtrace"
expect_file_eq "112: bash -x never calls gh" "$argv_file" ""
expect_file_eq "112: bash -x leaves the output file untouched" "$collect_out" "KEEP THIS CONTENT"

printf '== collect output feeds tally ==\n'

run_collect --repo example-owner/example-repo --since 2026-02-01 --until 2026-02-28 \
  --out "$collect_out"
expect_status "113: collect for the round trip exits 0" 0

expected_round_trip="$(trow example-owner/example-repo 9 none none unknown no-recommendation missing
trow example-owner/example-repo 12 coding-lane-a coding-lane-a unknown match machine-gate
printf '%s\n' 'total 2' 'match 1' 'mismatch 0' 'unmapped 0' \
  'no-recommendation 1' 'no-actual 0' 'match-rate 100%' 'mismatches:' \
  'chooser machine-gate 1 match 1 mismatch 0 match-rate 100%' \
  'chooser decision-model 0 match 0 mismatch 0 match-rate n/a' \
  'chooser missing 1 match 0 mismatch 0 match-rate n/a')"

run_tally /bin/bash "$tally" tally --input "$collect_out"
expect_status "114: tally reads the collect output" 0
expect_out_eq "115: the collected records tally to their expected rows" "$expected_round_trip"

printf '== collect links title and body references ==\n'

refs_out="$work_tmp/collected-refs.ndjson"
LT_PR_LIST="$fixtures/pr-list-refs.json"
run_collect --repo example-owner/example-repo --since 2026-02-01 --out "$refs_out"
LT_PR_LIST=""
expect_status "116: collect over the reference fixtures exits 0" 0
expect_empty_err "116: collect over the reference fixtures prints nothing on stderr"

# link_of PR: "ISSUE KIND" of one collected record, or "null none".
link_of() {
  jq -r --argjson pr "$1" 'select(.pr == $pr) | "\(.issue) \(.issue_ref)"' "$refs_out"
}

expect_link() {
  expect_eq "$1" "$(link_of "$2")" "$3"
}

expect_link "117: body 'Part of #N' links with kind body" 101 "201 body"
expect_link "118: body 'Implements #N' links with kind body" 102 "202 body"
expect_link "119: body 'Refs #N' links with kind body" 103 "203 body"
expect_link "120: title '(part of #N)' links with kind title" 104 "204 title"
expect_link "121: title '(#N)' links with kind title" 105 "205 title"
expect_link "122: a closing reference wins over a body reference" 106 "206 closing"
expect_link "123: a body reference wins over a title reference" 107 "207 body"
expect_link "124: several body references choose the lowest number" 108 "208 body"
expect_link "125: several title references choose the lowest number" 109 "210 title"
expect_link "126: owner/repo#N is not a link" 110 "null none"
expect_link "127: a URL to another repository is not a link" 111 "null none"
expect_link "128: an inline code span is not a link" 112 "null none"
expect_link "129: a backtick-fenced code block is not a link" 113 "null none"
expect_link "130: a quoted line is not a link" 114 "null none"
expect_link "131: an HTML anchor to another repository is not a link" 115 "null none"
expect_link "132: 'PR #N' and 'pull request #N' are not links" 116 "null none"
expect_link "133: no reference gives issue null and kind none" 117 "null none"
expect_link "134: a tilde-fenced code block is not a link" 118 "null none"
expect_link "135: a double-backtick code span is not a link" 119 "null none"
expect_link "136: an indented quoted line is not a link" 120 "null none"
expect_link "137: a Markdown link to owner/repo#N is not a link" 121 "null none"
expect_link "138: a closing reference in the gh repository shape links with kind closing" \
  122 "205 closing"
expect_link "139: a closing reference in another repository is not a link" 123 "null none"
expect_link "140: title 'Refs #N' links with kind title" 124 "207 title"

expect_eq "141: every collected record carries issue_ref" \
  "$(jq -r 'select((.issue_ref | IN("closing", "body", "title", "none")) | not) | .pr' "$refs_out" | wc -l | tr -d ' ')" "0"
expect_eq "142: the linked Issue body is read for a body reference" \
  "$(jq -r 'select(.pr == 101) | .issue_body' "$refs_out")" "$(jq -r .body "$fixtures/issue-201.json")"

run_tally /bin/bash "$tally" tally --input "$refs_out" --format summary
expect_status "143: tally reads records linked by title and body" 0
expect_out "144: body and title links give recommendations" "total 24"
expect_no_out "145: linked records are not all no-recommendation" "no-recommendation 24"

run_tally /bin/bash "$tally" tally --input "$refs_out"
expect_status "146: tally rows keep their seven columns" 0
expect_out "146: a body-linked pull request gets the recommended lane of its Issue" \
  "$(trow example-owner/example-repo 101 refs-lane refs-lane unknown match machine-gate)"

old_records="$work_tmp/old-records.ndjson"
jq -c 'del(.issue_ref)' "$refs_out" > "$old_records"
run_tally /bin/bash "$tally" tally --input "$refs_out"
new_rows="$out"
run_tally /bin/bash "$tally" tally --input "$old_records"
expect_status "147: tally accepts older records without issue_ref" 0
expect_out_eq "148: older records without issue_ref tally to the same rows" "$new_rows"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
