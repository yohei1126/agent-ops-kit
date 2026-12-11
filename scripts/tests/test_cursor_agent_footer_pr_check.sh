#!/usr/bin/env bash
# Tests for scripts/cursor-agent-footer-pr-check.sh against throwaway repos.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
check="$here/../cursor-agent-footer-pr-check.sh"
work="$(mktemp -d "${TMPDIR:-/tmp}/footer-pr-check-test.XXXXXX")"
trap 'rm -rf "$work"' EXIT
pass=0
fail=0

expect_status() {
  local name="$1" want="$2" got="$3"
  if [ "$got" -eq "$want" ]; then
    pass=$((pass + 1))
  else
    fail=$((fail + 1))
    printf 'FAIL %s: want exit %s, got %s\n' "$name" "$want" "$got"
  fi
}

run_check() {
  local body="$1" base="$2" head="$3" rc=0
  (cd "$work/repo" && PR_BODY="$body" "$check" "$base" "$head" > "$work/out" 2>&1) || rc=$?
  return "$rc"
}

commit() {
  local file="$1" msg="$2" email="$3"
  printf '%s\n' "$file" >> "$work/repo/$file"
  git -C "$work/repo" add "$file"
  git -C "$work/repo" -c user.name=Tester -c "user.email=$email" commit -q -m "$msg"
}

mkdir "$work/repo"
git -C "$work/repo" init -q -b main
commit a "base" "dev@example.com"
base="$(git -C "$work/repo" rev-parse HEAD)"

clean_body="Closes #1."
marker_body="$(printf '<!-- CURSOR_AGENT_PR_BODY_BEGIN -->\ntext\n<!-- CURSOR_AGENT_PR_BODY_END -->')"
footer_body='<div><a href="https://cursor.com/agents/x?cursor_ref=pr_footer">Open</a></div>'

commit b "clean commit" "dev@example.com"
head_clean="$(git -C "$work/repo" rev-parse HEAD)"

rc=0; run_check "$clean_body" "$base" "$head_clean" || rc=$?
expect_status "clean body and commits pass" 0 "$rc"
rc=0; run_check "" "$base" "$head_clean" || rc=$?
expect_status "empty body passes" 0 "$rc"
rc=0; run_check "$marker_body" "$base" "$head_clean" || rc=$?
expect_status "body marker fails" 1 "$rc"
rc=0; run_check "$footer_body" "$base" "$head_clean" || rc=$?
expect_status "body footer fails" 1 "$rc"

commit c "$(printf 'self trailer\n\nCo-authored-by: Dev <dev@example.com>')" "dev@example.com"
head_self="$(git -C "$work/repo" rev-parse HEAD)"
rc=0; run_check "$clean_body" "$base" "$head_self" || rc=$?
expect_status "self Co-authored-by fails" 1 "$rc"
rc=0; grep -q "$head_self" "$work/out" || rc=$?
expect_status "output names the offending commit" 0 "$rc"

commit d "$(printf 'other trailer\n\nCo-authored-by: Other <other@example.com>')" "dev@example.com"
rc=0; run_check "$clean_body" "$head_self" "$(git -C "$work/repo" rev-parse HEAD)" || rc=$?
expect_status "Co-authored-by naming someone else passes" 0 "$rc"

# History merged in from the base branch is not judged again.
git -C "$work/repo" checkout -q -b topic "$head_clean"
git -C "$work/repo" checkout -q main
git -C "$work/repo" reset -q --hard "$head_self"
git -C "$work/repo" checkout -q topic
commit e "topic work" "dev@example.com"
git -C "$work/repo" -c user.name=Tester -c user.email=dev@example.com merge -q --no-edit main
rc=0; run_check "$clean_body" "$head_clean" "$(git -C "$work/repo" rev-parse HEAD)" || rc=$?
expect_status "merged-in base history is not judged" 0 "$rc"

# The body is data: shell syntax in it is never run.
rc=0
# shellcheck disable=SC2016
run_check '$(touch '"$work"'/pwned) `touch '"$work"'/pwned`' "$base" "$head_clean" || rc=$?
expect_status "shell syntax in body is inert" 0 "$rc"
rc=0; [ ! -e "$work/pwned" ] || rc=1
expect_status "body was not executed" 0 "$rc"

rc=0; run_check "$clean_body" "$base" "0000000000000000000000000000000000000000" || rc=$?
expect_status "unknown head is a usage error" 2 "$rc"
rc=0; (cd "$work/repo" && "$check" one > /dev/null 2>&1) || rc=$?
expect_status "wrong argument count is a usage error" 2 "$rc"

printf '%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
