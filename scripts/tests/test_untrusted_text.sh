#!/usr/bin/env bash
# Regression tests for untrusted PR text and hardened worktree Git calls.
# Compatible with macOS bash 3.2 and Linux bash 5.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd -P)"
untrusted_lib="$repo_root/scripts/lib/untrusted-text.sh"
worktree_lib="$repo_root/scripts/lib/worktree-git.sh"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/untrusted-text.XXXXXX")"
trap 'rm -rf "$work_tmp"' EXIT
export HOME="$work_tmp/home"
export GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME"

ok() { pass=$((pass + 1)); printf 'PASS %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
check() {
  local name="$1"
  shift
  if "$@"; then ok "$name"; else bad "$name" "condition failed: $*"; fi
}

# shellcheck source-path=SCRIPTDIR
# shellcheck source=../lib/untrusted-text.sh
. "$untrusted_lib"
# shellcheck source-path=SCRIPTDIR
# shellcheck source=../lib/worktree-git.sh
. "$worktree_lib"

printf '== untrusted text ==\n'
input="$work_tmp/input.md"
printf '%s\n' \
  'Issue title: ``` closes an outer fence' \
  'Agent notes follow:' \
  '  ```markdown' \
  '# injected heading' \
  '' \
  '   ~~~~' \
  'text after blank' >"$input"
printf 'final fence: ```' >>"$input"

expected="$work_tmp/expected.md"
printf '%s\n' \
  '    Issue title: ``` closes an outer fence' \
  '    Agent notes follow:' \
  '      ```markdown' \
  '    # injected heading' \
  '    ' \
  '       ~~~~' \
  '    text after blank' >"$expected"
printf '    final fence: ```\n' >>"$expected"

actual="$work_tmp/actual.md"
"$untrusted_lib" indent <"$input" >"$actual"
status=$?
check "indent executable exits 0" [ "$status" -eq 0 ]
check "indent prefixes all hostile lines" cmp -s "$expected" "$actual"
# shellcheck disable=SC2016
check "no line escapes the indented block" \
  awk 'substr($0, 1, 4) != "    " { exit 1 }' "$actual"

sourced="$work_tmp/sourced.md"
untrusted_text_indent <"$input" >"$sourced"
status=$?
check "sourced indent exits 0" [ "$status" -eq 0 ]
check "sourced and executable forms agree" cmp -s "$expected" "$sourced"

"$untrusted_lib" --help >"$work_tmp/text-help" 2>&1
status=$?
check "text helper supports help" [ "$status" -eq 0 ]
check "text help documents indent" grep -q 'untrusted_text_indent' "$work_tmp/text-help"
"$untrusted_lib" -h >/dev/null 2>&1
check "text helper supports short help" [ "$?" -eq 0 ]

printf '== NUL-delimited paths ==\n'
paths="$work_tmp/paths.z"
printf 'safe.txt\000dir/.env\000' >"$paths"
matches="$(worktree_forbidden_paths "$paths" '(^|/)\.env$')"
check "ordinary forbidden path still matches" [ "$matches" = 'dir/.env' ]

printf 'prefix\n.env\000' >"$paths"
matches="$(worktree_forbidden_paths "$paths" '(^|/)\.env$')"
check "newline cannot split a forbidden match" [ "$matches" = 'a path with a control character' ]

path_repo="$work_tmp/path-repo"
git init -q "$path_repo"
newline_path="$path_repo/prefix"$'\n'".env"
printf 'hostile path\n' >"$newline_path"
worktree_git "$path_repo" add -A
worktree_git "$path_repo" diff --cached --name-only -z --no-renames >"$work_tmp/staged.z"
matches="$(worktree_forbidden_paths "$work_tmp/staged.z" '(^|/)\.env$')"
check "staged newline path is refused" [ "$matches" = 'a path with a control character' ]

printf '== worktree Git hooks and external diff ==\n'
"$worktree_lib" --help >"$work_tmp/git-help" 2>&1
status=$?
check "worktree helper supports help" [ "$status" -eq 0 ]
check "worktree help documents path checks" grep -q 'worktree_forbidden_paths' "$work_tmp/git-help"

hook_repo="$work_tmp/hook-repo"
hooks="$work_tmp/hooks"
hook_marker="$work_tmp/post-commit-ran"
diff_marker="$work_tmp/external-diff-ran"
git init -q "$hook_repo"
mkdir -p "$hooks"
printf 'base\n' >"$hook_repo/README.md"
cat >"$hooks/post-commit" <<EOF
#!/bin/sh
printf '%s\n' ran >"$hook_marker"
EOF
chmod +x "$hooks/post-commit"
git -C "$hook_repo" config core.hooksPath "$hooks"
worktree_git "$hook_repo" add README.md
worktree_git "$hook_repo" -c user.name=test -c user.email=test \
  commit -q --no-verify -m initial
status=$?
check "hardened commit succeeds" [ "$status" -eq 0 ]
check "worktree hook cannot run" [ ! -e "$hook_marker" ]

diff_program="$work_tmp/external-diff"
cat >"$diff_program" <<EOF
#!/bin/sh
printf '%s\n' ran >"$diff_marker"
EOF
chmod +x "$diff_program"
git -C "$hook_repo" config diff.external "$diff_program"
printf 'next\n' >>"$hook_repo/README.md"
worktree_git "$hook_repo" diff >"$work_tmp/diff.out"
status=$?
check "hardened diff succeeds" [ "$status" -eq 0 ]
check "external diff cannot run" [ ! -e "$diff_marker" ]
check "diff uses the built-in formatter" grep -q '^+next$' "$work_tmp/diff.out"

worktree_git "$hook_repo" -c core.pager=cat diff >"$work_tmp/diff-options.out" 2>&1
status=$?
check "hardened diff succeeds after Git options" [ "$status" -eq 0 ]
check "external diff cannot run after Git options" [ ! -e "$diff_marker" ]
check "Git options preserve the built-in formatter" grep -q '^+next$' "$work_tmp/diff-options.out"

worktree_git "$hook_repo" -C "$hook_repo" --no-pager diff >"$work_tmp/diff-separate-option.out" 2>&1
status=$?
check "hardened diff succeeds after separate option arguments" [ "$status" -eq 0 ]
check "external diff cannot run after separate option arguments" [ ! -e "$diff_marker" ]
check "separate option arguments preserve the built-in formatter" grep -q '^+next$' "$work_tmp/diff-separate-option.out"

mkdir -p "$hook_repo/diff"
worktree_git "$hook_repo" -c core.pager=diff -C diff --no-pager status --short >"$work_tmp/non-diff-options.out" 2>&1
status=$?
check "option values are not treated as the diff subcommand" [ "$status" -eq 0 ]

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
