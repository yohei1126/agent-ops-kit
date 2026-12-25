#!/usr/bin/env bash
# Tests for the prompt-no-repo-cmds development loop check.
# Local temp git repos only, no network. Bash 3.2 compatible.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
gate="$repo_root"/scripts/dev-loop-gate.sh
fixtures="$repo_root/scripts/tests/fixtures/prompt-no-repo-cmds"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/test_prompt_no_repo_cmds.XXXXXX")"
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

# expect_status <name> <expected constant>. The actual status is in $status.
expect_status() {
  if [ "$status" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "expected exit $2, got $status; stderr: $err"
  fi
}

expect_contains() {
  case "$out" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stdout missing [$2]: $out" ;;
  esac
}

expect_not_contains() {
  case "$out" in
    *"$2"*) bad "$1" "stdout should not contain [$2]: $out" ;;
    *) ok "$1" ;;
  esac
}

expect_regex() {
  if printf '%s\n' "$out" | grep -Eq "$2"; then
    ok "$1"
  else
    bad "$1" "stdout missing line matching: $2"
  fi
}

make_repo() {
  local dir
  dir="$(mktemp -d "$work_tmp/repo.XXXXXX")/repo"
  mkdir -p "$dir/prompts"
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

printf '== hardcoded commands fail ==\n'

bad_repo="$(make_repo)"
cp "$fixtures/prompts/fail.md" "$bad_repo/prompts/fail.md"
git -C "$bad_repo" add prompts/fail.md

run_gate "$repo_root" bash "$gate" --repo "$bad_repo" --check prompt-no-repo-cmds --strict
expect_status "F1: hardcoded commands fail under strict" 1
expect_contains "F1: repo-local path names file and line" "prompts/fail.md:3"
expect_contains "F1: verification command names its line" "prompts/fail.md:4"
expect_contains "F1: unmarked fence is scanned" "prompts/fail.md:7"
expect_contains "F1: action points to AGENTS.md" "AGENTS.md"
expect_contains "F1: action says to move commands" "move repo-specific commands"
expect_not_contains "F1: URL path is ignored" "prompts/fail.md:10"
expect_regex "F1: summary counts three lines" "^PC +prompt-no-repo-cmds +FAIL +1 files, 3 hits$"

run_gate "$repo_root" bash "$gate" --repo "$bad_repo" --check prompt-no-repo-cmds
expect_status "F2: hardcoded commands are advisory without strict" 0
expect_contains "F2: advisory output still shows FAIL" "FAIL"

printf '== delegation and neutral examples pass ==\n'

good_repo="$(make_repo)"
cp "$fixtures/prompts/pass-delegate.md" "$good_repo/prompts/delegate.md"
cp "$fixtures/prompts/pass-neutral-fence.md" "$good_repo/prompts/neutral-fence.md"
cp "$fixtures/prompts/pass-comment-region.md" "$good_repo/prompts/comment-region.md"
git -C "$good_repo" add -A

run_gate "$repo_root" bash "$gate" --repo "$good_repo" --check prompt-no-repo-cmds --strict
expect_status "P1: delegation and neutral examples pass under strict" 0
expect_regex "P1: all passing fixtures are counted" "^PC +prompt-no-repo-cmds +PASS +3 files, 0 hits$"
expect_not_contains "P1: no failure rows are printed" "FAIL"

printf '== scope ==\n'

scope_repo="$(make_repo)"
mkdir -p "$scope_repo/docs" "$scope_repo/prompts/fixtures" "$scope_repo/fixtures/prompts"
cp "$fixtures/prompts/fail.md" "$scope_repo/docs/guide.md"
cp "$fixtures/prompts/fail.md" "$scope_repo/AGENTS.md"
cp "$fixtures/prompts/fail.md" "$scope_repo/prompts/AGENTS.md"
cp "$fixtures/prompts/fail.md" "$scope_repo/prompts/fixtures/ignored.md"
cp "$fixtures/prompts/fail.md" "$scope_repo/fixtures/prompts/ignored.md"
git -C "$scope_repo" add -A

run_gate "$repo_root" bash "$gate" --repo "$scope_repo" --check prompt-no-repo-cmds --strict
expect_status "C1: out-of-scope files are ignored" 0
expect_regex "C1: no out-of-scope files are counted" "^PC +prompt-no-repo-cmds +PASS +0 files, 0 hits$"
expect_not_contains "C1: ordinary docs are not scanned" "docs/guide.md"
expect_not_contains "C1: AGENTS.md is not scanned" "prompts/AGENTS.md"
expect_not_contains "C1: fixture directories are not scanned" "fixtures/ignored.md"

untracked_repo="$(make_repo)"
cp "$fixtures/prompts/fail.md" "$untracked_repo/prompts/untracked.md"
run_gate "$repo_root" bash "$gate" --repo "$untracked_repo" --check prompt-no-repo-cmds --strict
expect_status "C2: untracked prompt files are ignored" 0
expect_regex "C2: no untracked files are counted" "^PC +prompt-no-repo-cmds +PASS +0 files, 0 hits$"

missing_repo="$(make_repo)"
cp "$fixtures/prompts/fail.md" "$missing_repo/prompts/missing.md"
git -C "$missing_repo" add prompts/missing.md
rm "$missing_repo/prompts/missing.md"
run_gate "$repo_root" bash "$gate" --repo "$missing_repo" --check prompt-no-repo-cmds --strict
expect_status "C3: tracked paths missing from the work tree are ignored" 0
expect_regex "C3: missing work-tree files are not counted" "^PC +prompt-no-repo-cmds +PASS +0 files, 0 hits$"

printf '== non-template files are out of scope ==\n'

source_repo="$(make_repo)"
mkdir -p "$source_repo/scripts/lib" "$source_repo/prompts"
printf '%s\n' 'npm test' > "$source_repo/scripts/prompt.sh"
printf '%s\n' 'npm test' > "$source_repo/scripts/lib/prompt-no-repo-cmds.sh"
printf '%s\n' 'npm test' > "$source_repo/prompts/data.json"
git -C "$source_repo" add -A
run_gate "$repo_root" bash "$gate" --repo "$source_repo" --check prompt-no-repo-cmds --strict
expect_status "I1: non-template files pass under strict" 0
expect_regex "I1: non-template files are not counted" "^PC +prompt-no-repo-cmds +PASS +0 files, 0 hits$"

printf '== text and prompt templates ==\n'

template_repo="$(make_repo)"
mkdir -p "$template_repo/automation"
cp "$fixtures/prompts/pass-delegate.md" "$template_repo/prompts/notes.txt"
cp "$fixtures/prompts/pass-delegate.md" "$template_repo/automation/run.prompt"
git -C "$template_repo" add -A
run_gate "$repo_root" bash "$gate" --repo "$template_repo" --check prompt-no-repo-cmds --strict
expect_status "I2: text and prompt templates pass under strict" 0
expect_regex "I2: text and prompt templates are counted" "^PC +prompt-no-repo-cmds +PASS +2 files, 0 hits$"

printf '== this repository ==\n'

run_gate "$repo_root" bash "$gate" --check prompt-no-repo-cmds --strict
expect_status "R1: kit prompt templates delegate verification" 0
expect_regex "R1: repository scan reports zero hits" "^PC +prompt-no-repo-cmds +PASS +[0-9]+ files, 0 hits$"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
