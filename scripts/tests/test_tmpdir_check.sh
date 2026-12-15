#!/usr/bin/env bash
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
check="$repo_root/scripts/tests/check_test_tmpdir.sh"
fixtures="$repo_root/scripts/tests/fixtures/test-tmpdir"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/test_tmpdir_check.XXXXXX")"
err_file="$work_tmp/stderr"
: > "$err_file"
out=""
err=""
status=0

trap 'rm -rf "$work_tmp"' EXIT

ok() {
  pass=$((pass + 1))
  printf 'PASS %s\n' "$1"
}

bad() {
  fail=$((fail + 1))
  printf 'FAIL %s: %s\n' "$1" "$2"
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
    *) bad "$1" "stdout missing: $2" ;;
  esac
}

expect_no_out() {
  case "$out" in
    *"$2"*) bad "$1" "stdout should not contain: $2" ;;
    *) ok "$1" ;;
  esac
}

run_check() {
  : > "$err_file"
  out="$(bash "$check" "$@" 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
}

printf '== fixtures ==\n'

run_check "$fixtures/bare-mktemp.sh"
expect_status "T1: bare mktemp fixture is rejected" 1
expect_out "T1: hit names the fixture line" "bare-mktemp.sh:3"
expect_out "T1: failure advises an explicit TMPDIR template" "\${TMPDIR:-/tmp}/<name>.XXXXXX"
expect_out "T1: all bare forms are counted" "1 files, 5 hits"

run_check "$fixtures/path-stubs.sh"
expect_status "T2: PATH-stub mentions pass" 0
expect_out "T2: PATH-stub fixture has zero hits" "1 files, 0 hits"
expect_no_out "T2: no mktemp hit is printed" "bare mktemp invocation"

run_check "$fixtures/compliant-mktemp.sh"
expect_status "T3: explicit templates pass" 0
expect_out "T3: compliant fixture has zero hits" "1 files, 0 hits"

printf '== scripts/tests ==\n'

run_check
expect_status "T4: repository tests have no bare mktemp" 0
expect_out "T4: repository scan has zero hits" "0 hits"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
