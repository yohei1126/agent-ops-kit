#!/usr/bin/env bash
# Tests for scripts/dev-loop-gate.sh --check exit-code-selfcmp.
# Local temp git repos only, no network.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
gate="$repo_root/scripts/dev-loop-gate.sh"
fixtures="$repo_root/scripts/tests/fixtures/exit-code-selfcmp"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/test_exit_code_selfcmp.XXXXXX")"
err_file="$work_tmp/stderr"
: > "$err_file"

out=""
err=""
status=0

trap 'rm -rf "$work_tmp"' EXIT

unset DEV_LOOP_BRANCH DEV_LOOP_ALIAS DEV_LOOP_REQUIRED_PATH \
  DEV_LOOP_SOFT_DENY_COUNT DEV_LOOP_MODEL_LANE DEV_LOOP_DIFF_KIND \
  DEV_LOOP_PR_STATE DEV_LOOP_OPERATOR_READY DEV_LOOP_VULN_SILENT \
  DEV_LOOP_RETRO_MARKER DEV_LOOP_OPEN_JOBS DEV_LOOP_OPEN_PRS

ok() {
  pass=$((pass + 1))
  printf 'PASS %s\n' "$1"
}

bad() {
  fail=$((fail + 1))
  printf 'FAIL %s: %s\n' "$1" "$2"
}

# expect_status <name> <expected constant>. Compares the actual status in
# $status to the expected constant passed as the second argument.
expect_status() {
  if [ "$status" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "expected exit $2, got $status; stderr: $err"
  fi
}

expect_regex() {
  if printf '%s\n' "$out" | grep -Eq "$2"; then
    ok "$1"
  else
    bad "$1" "stdout missing line matching: $2"
  fi
}

expect_no_regex() {
  if printf '%s\n' "$out" | grep -Eq "$2"; then
    bad "$1" "stdout should not match: $2"
  else
    ok "$1"
  fi
}

make_repo() {
  local dir
  dir="$(mktemp -d "$work_tmp/repo.XXXXXX")/repo"
  mkdir -p "$dir/scripts/tests"
  git -C "$dir" init -q
  printf '%s\n' "$dir"
}

run_gate() {
  local dir="$1"
  shift
  : > "$err_file"
  out="$(cd "$dir" && "$@" 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
}

printf '== self comparison fails ==\n'

bad_repo="$(make_repo)"
cp "$fixtures/self-compare.sh" "$bad_repo/scripts/tests/test_bad.sh"
git -C "$bad_repo" add scripts/tests/test_bad.sh

run_gate "$repo_root" bash "$gate" --repo "$bad_repo" --check exit-code-selfcmp
expect_status "S1: hits are advisory without strict" 0
expect_regex "S1: single-bracket test is reported" "^EC +scripts/tests/test_bad\.sh:6 +FAIL +exit-code assertion compares a variable to itself; compare the actual status to an expected constant$"
expect_regex "S1: double-bracket test is reported" "^EC +scripts/tests/test_bad\.sh:7 +FAIL "
expect_regex "S1: test builtin with braces is reported" "^EC +scripts/tests/test_bad\.sh:8 +FAIL "
expect_regex "S1: arithmetic test is reported" "^EC +scripts/tests/test_bad\.sh:9 +FAIL "
expect_regex "S1: helper call with a repeated variable is reported" "^EC +scripts/tests/test_bad\.sh:10 +FAIL "
expect_regex "S1: summary counts five hits" "^EC +exit-code-selfcmp +FAIL +1 files, 5 hits$"

run_gate "$repo_root" bash "$gate" --repo "$bad_repo" --check exit-code-selfcmp --strict
expect_status "S2: hits fail under strict" 1

printf '== constant comparison passes ==\n'

good_repo="$(make_repo)"
cp "$fixtures/constant-compare.sh" "$good_repo/scripts/tests/test_good.sh"
git -C "$good_repo" add scripts/tests/test_good.sh

run_gate "$repo_root" bash "$gate" --repo "$good_repo" --check exit-code-selfcmp --strict
expect_status "G1: constants and distinct variables pass under strict" 0
expect_regex "G1: summary counts zero hits" "^EC +exit-code-selfcmp +PASS +1 files, 0 hits$"
expect_no_regex "G1: no row is reported" "FAIL"

printf '== scope ==\n'

scope_repo="$(make_repo)"
mkdir -p "$scope_repo/scripts/tests/fixtures" "$scope_repo/tools"
cp "$fixtures/self-compare.sh" "$scope_repo/scripts/tests/fixtures/test_bad.sh"
cp "$fixtures/self-compare.sh" "$scope_repo/tools/not-a-test.sh"
cp "$fixtures/self-compare.sh" "$scope_repo/tools/runner_test.sh"
cp "$fixtures/self-compare.sh" "$scope_repo/scripts/tests/notes.txt"
git -C "$scope_repo" add -A

run_gate "$repo_root" bash "$gate" --repo "$scope_repo" --check exit-code-selfcmp --strict
expect_status "C1: only the *_test.sh file is a hit" 1
expect_regex "C1: *_test.sh outside tests/ is in scope" "^EC +tools/runner_test\.sh:6 +FAIL "
expect_no_regex "C1: fixtures dir is skipped" "fixtures/test_bad"
expect_no_regex "C1: non-test script is skipped" "not-a-test"
expect_no_regex "C1: non-shell file is skipped" "notes\.txt"
expect_regex "C1: one file is counted" "^EC +exit-code-selfcmp +FAIL +1 files, 5 hits$"

untracked_repo="$(make_repo)"
cp "$fixtures/self-compare.sh" "$untracked_repo/scripts/tests/test_bad.sh"
run_gate "$repo_root" bash "$gate" --repo "$untracked_repo" --check exit-code-selfcmp --strict
expect_status "C2: untracked files are ignored" 0
expect_regex "C2: no files are counted" "^EC +exit-code-selfcmp +PASS +0 files, 0 hits$"

printf '== this repository ==\n'

run_gate "$repo_root" bash "$gate" --check exit-code-selfcmp --strict
expect_status "R1: kit test scripts have no self comparison" 0
expect_regex "R1: summary reports zero hits" "^EC +exit-code-selfcmp +PASS +[0-9]+ files, 0 hits$"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
