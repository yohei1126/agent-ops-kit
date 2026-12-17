#!/usr/bin/env bash
# Tests for scripts/weakening-guard.sh and scripts/lib/forbidden-paths.sh.
# Builds temporary git repositories locally; no network. Compatible with
# macOS bash 3.2 and Linux bash 5.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd -P)"
guard="$repo_root/scripts/weakening-guard.sh"
forbidden_lib="$repo_root/scripts/lib/forbidden-paths.sh"
fixture_dir="$repo_root/scripts/tests/fixtures/weakening-guard"
bash_bin="${BASH:-bash}"

pass=0
fail=0
case_no=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/test_weakening_guard.XXXXXX")"
trap 'chmod -R u+rwx "$work_tmp" 2>/dev/null || true; rm -rf "$work_tmp"' EXIT

err_file="$work_tmp/stderr"
: >"$err_file"
out=""
err=""
status=0
case_repo=""
base_rev=""

ok() { pass=$((pass + 1)); printf 'PASS %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
check() {
  local name="$1"
  shift
  if "$@"; then ok "$name"; else bad "$name" "condition failed: $*"; fi
}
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

init_case() {
  case_no=$((case_no + 1))
  case_repo="$work_tmp/repo$case_no"
  mkdir -p "$case_repo"
  git init -q "$case_repo"
  git -C "$case_repo" config user.name test
  git -C "$case_repo" config user.email test@example.invalid
}

commit_all() {
  git -C "$case_repo" add -A
  git -C "$case_repo" commit -q -m "$1"
}

commit_base() {
  commit_all base
  base_rev="$(git -C "$case_repo" rev-parse HEAD)"
}

commit_head() {
  commit_all head
}

run_guard() {
  # [override labels]: run against base_rev and the current HEAD of case_repo.
  local labels="${1:-}"
  : >"$err_file"
  out="$(WEAKENING_GUARD_OVERRIDE_LABELS="$labels" "$bash_bin" "$guard" --base "$base_rev" --repo "$case_repo" 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
}

run_raw() {
  : >"$err_file"
  out="$("$bash_bin" "$guard" "$@" 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
}

printf '== forbidden-paths library ==\n'

# shellcheck source-path=SCRIPTDIR
# shellcheck source=../lib/forbidden-paths.sh
. "$forbidden_lib"
zlist="$work_tmp/paths.z"
printf 'safe.txt\000.github/workflows/x.yml\000dir/.env\000' >"$zlist"
matched="$(forbidden_paths_matching_ere "$zlist" '(^|/)\.github/workflows/')"
check "library matches a NUL-listed workflow path" [ "$matched" = ".github/workflows/x.yml" ]
matched="$(forbidden_paths_matching_ere "$zlist" '(^|/)\.env')"
check "library matches a second forbidden path" [ "$matched" = "dir/.env" ]
printf 'newline\npath\000' >"$zlist"
check "library detects a control character" forbidden_paths_have_control_chars "$zlist"
printf 'plain\000other\000' >"$zlist"
if forbidden_paths_have_control_chars "$zlist"; then
  bad "library accepts ordinary paths" "control character reported for ordinary paths"
else
  ok "library accepts ordinary paths"
fi

printf '== test-count signals ==\n'

for lang in rust python go js shell; do
  init_case
  case "$lang" in
    rust) target="sample_test.rs" ;;
    python) target="test_sample.py" ;;
    go) target="sample_test.go" ;;
    js) target="sample.test.js" ;;
    shell) target="test_sample.sh" ;;
  esac
  cp "$fixture_dir/$lang-tests-base"* "$case_repo/$target"
  commit_base
  cp "$fixture_dir/$lang-tests-fewer"* "$case_repo/$target"
  commit_head
  run_guard
  expect_status "lower $lang test count exits 1" 1
  expect_out "lower $lang test count reports the signal" "test-count"
  expect_out "lower $lang test count prints a summary" "SUMMARY result=FAIL"
done

printf '== suppression signals ==\n'

for fixture in "$fixture_dir"/suppression-*; do
  leaf="${fixture##*/}"
  init_case
  : >"$case_repo/target.inc"
  commit_base
  cp "$fixture" "$case_repo/target.inc"
  commit_head
  run_guard
  expect_status "$leaf exits 1" 1
  expect_out "$leaf reports suppression" "suppression target.inc"
done

printf '== configuration and threshold signals ==\n'

init_case
printf 'seed\n' >"$case_repo/README.md"
commit_base
mkdir -p "$case_repo/.github/workflows"
cp "$fixture_dir/workflow-change.yml" "$case_repo/.github/workflows/change.yml"
commit_head
run_guard
expect_status "workflow change exits 1" 1
expect_out "workflow change reports the path" "workflow .github/workflows/change.yml"

init_case
cp "$fixture_dir/deny-base.toml" "$case_repo/deny.toml"
commit_base
cp "$fixture_dir/deny-ignore-added.toml" "$case_repo/deny.toml"
commit_head
run_guard
expect_status "deny ignore addition exits 1" 1
expect_out "deny ignore addition reports deny-exception" "deny-exception deny.toml"

init_case
cp "$fixture_dir/deny-base.toml" "$case_repo/deny.toml"
commit_base
cp "$fixture_dir/deny-exception-added.toml" "$case_repo/deny.toml"
commit_head
run_guard
expect_status "deny exception addition exits 1" 1
expect_out "deny exception addition reports deny-exception" "deny-exception deny.toml"

init_case
cp "$fixture_dir/deny-base.toml" "$case_repo/deny.toml"
commit_base
cp "$fixture_dir/deny-ignore-replaced.toml" "$case_repo/deny.toml"
commit_head
run_guard
expect_status "deny replacement with unchanged count exits 1" 1
expect_out "deny replacement reports the new entry" "new entry"

init_case
cp "$fixture_dir/markdownlint-base.json" "$case_repo/.markdownlint.json"
commit_base
cp "$fixture_dir/markdownlint-changed.json" "$case_repo/.markdownlint.json"
commit_head
run_guard
expect_status "lint config change exits 1" 1
expect_out "lint config change reports lint-config" "lint-config .markdownlint.json"

init_case
cp "$fixture_dir/pyproject-base.toml" "$case_repo/pyproject.toml"
commit_base
cp "$fixture_dir/pyproject-tool-changed.toml" "$case_repo/pyproject.toml"
commit_head
run_guard
expect_status "pyproject tool section change exits 1" 1
expect_out "pyproject tool section reports lint-config" "lint-config pyproject.toml"

init_case
cp "$fixture_dir/coverage-base.ini" "$case_repo/.coveragerc"
commit_base
cp "$fixture_dir/coverage-lowered.ini" "$case_repo/.coveragerc"
commit_head
run_guard
expect_status "lowered coverage threshold exits 1" 1
expect_out "lowered coverage threshold reports threshold" "threshold .coveragerc"
expect_out "lowered coverage threshold names the key" "fail_under lowered from 80 to 70"

printf '== allowed changes ==\n'

init_case
cp "$fixture_dir/rust-tests-base.rs" "$case_repo/sample_test.rs"
commit_base
cp "$fixture_dir/rust-tests-added.rs" "$case_repo/sample_test.rs"
commit_head
run_guard
expect_status "added tests pass" 0
expect_out "added tests print PASS summary" "SUMMARY result=PASS"

init_case
cp "$fixture_dir/rust-tests-base.rs" "$case_repo/sample_test.rs"
commit_base
cp "$fixture_dir/rust-tests-edited.rs" "$case_repo/sample_test.rs"
commit_head
run_guard
expect_status "edited test bodies pass" 0

init_case
mkdir -p "$case_repo/tests"
cp "$fixture_dir/rust-tests-base.rs" "$case_repo/tests/old_name.rs"
commit_base
mv "$case_repo/tests/old_name.rs" "$case_repo/tests/new_name.rs"
commit_head
run_guard
expect_status "moved or renamed tests pass" 0

init_case
cp "$fixture_dir/suppression-pytest-skip.inc" "$case_repo/target.inc"
commit_base
printf 'unrelated\n' >"$case_repo/other.txt"
commit_head
run_guard
expect_status "unchanged mixed quoting passes" 0

init_case
cp "$fixture_dir/pyproject-base.toml" "$case_repo/pyproject.toml"
commit_base
cp "$fixture_dir/pyproject-unrelated-changed.toml" "$case_repo/pyproject.toml"
commit_head
run_guard
expect_status "pyproject unrelated section change passes" 0

init_case
printf 'one\n' >"$case_repo/source.txt"
commit_base
printf 'two\n' >>"$case_repo/source.txt"
commit_head
run_guard
expect_status "unrelated source change passes" 0

init_case
cp "$fixture_dir/rust-tests-base.rs" "$case_repo/sample_test.rs"
commit_base
cp "$fixture_dir/rust-tests-fewer.rs" "$case_repo/sample_test.rs"
commit_head
head_rev="$(git -C "$case_repo" rev-parse HEAD)"
git -C "$case_repo" checkout -q -b base-branch "$base_rev"
printf 'base branch only\n' >"$case_repo/base-only.txt"
commit_all "base branch change"
base_input="$(git -C "$case_repo" rev-parse HEAD)"
run_raw --base "$base_input" --head "$head_rev" --repo "$case_repo"
expect_status "explicit head compares from the merge base" 1
expect_out "merge-base comparison reports test-count" "test-count"

printf '== maintainer override ==\n'

init_case
printf 'seed\n' >"$case_repo/README.md"
commit_base
mkdir -p "$case_repo/.github/workflows"
cp "$fixture_dir/workflow-change.yml" "$case_repo/.github/workflows/change.yml"
commit_head
run_guard "other,weakening-override"
expect_status "override label exits 0" 0
expect_out "override label reports OVERRIDDEN" "weakening-guard: OVERRIDDEN workflow"
expect_out "override label summarizes OVERRIDDEN" "SUMMARY result=OVERRIDDEN"

init_case
printf 'seed\n' >"$case_repo/README.md"
commit_base
mkdir -p "$case_repo/.github/workflows"
cp "$fixture_dir/workflow-change.yml" "$case_repo/.github/workflows/change.yml"
printf '%s\n' 'weakening-override' >"$case_repo/label-text.txt"
commit_head
run_guard
expect_status "committed override text does not override" 1
expect_no_out "committed override text is not reported as overridden" "OVERRIDDEN"

printf '== usage and tool errors ==\n'

run_raw
expect_status "missing --base exits 2" 2
expect_err "missing --base explains the error" "--base is required"

init_case
printf 'seed\n' >"$case_repo/README.md"
commit_base
run_raw --base does-not-exist --repo "$case_repo"
expect_status "unknown base revision exits 2" 2
expect_err "unknown base revision is a tool error" "unknown base revision"

printf '== control characters in paths ==\n'

init_case
printf 'seed\n' >"$case_repo/README.md"
commit_base
newline_name=$'bad\npath.txt'
printf 'x\n' >"$case_repo/$newline_name"
commit_head
run_guard
expect_status "newline path is handled as a failure" 1
expect_out "newline path is escaped" 'unsafe-path bad\npath.txt'
line_count="$(printf '%s\n' "$out" | wc -l | tr -d ' ')"
check "newline path does not inject extra output lines" [ "$line_count" = 2 ]

printf '== removed threshold and mixed quoting ==\n'

init_case
cp "$fixture_dir/coverage-base.ini" "$case_repo/.coveragerc"
commit_base
printf '[report]\n' >"$case_repo/.coveragerc"
commit_head
run_guard
expect_status "removed coverage threshold exits 1" 1
expect_out "removed coverage threshold reports threshold" "threshold .coveragerc"

init_case
cp "$fixture_dir/coverage-base.ini" "$case_repo/.coveragerc"
commit_base
mkdir -p "$case_repo/config"
mv "$case_repo/.coveragerc" "$case_repo/config/.coveragerc"
commit_head
run_guard
expect_status "moved coverage config keeps its threshold" 0

init_case
printf 'x = 1\n' >"$case_repo/mod.py"
commit_base
printf 'x = 1  # no''qa\ny = 2  #no''qa\n' >>"$case_repo/mod.py"
commit_head
run_guard
expect_status "mixed quoting noqa exits 1" 1
expect_out "mixed quoting noqa reports suppression" "suppression mod.py"

init_case
printf 'fn a() {}\n' >"$case_repo/lib.rs"
commit_base
printf '#[allow''(dead_code)]\n# [allow''(unused)]\nfn a() {}\n' >"$case_repo/lib.rs"
commit_head
run_guard
expect_status "mixed spacing allow exits 1" 1
expect_out "mixed spacing allow reports suppression" "rust_allow"

printf 'SUMMARY pass=%s fail=%s\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
