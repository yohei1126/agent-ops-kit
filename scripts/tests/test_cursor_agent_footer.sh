#!/usr/bin/env bash
# Tests for scripts/cursor-agent-footer.sh.
# Uses a fake gh on PATH for pull request mode, a recording git wrapper for
# the hook mode, and real temporary files. No network.
set -u

# Land the fixtures somewhere writable: honor TMPDIR when it names a usable
# directory, else fall back to /tmp so mktemp -d always has a home.
if [ -z "${TMPDIR:-}" ] || [ ! -d "${TMPDIR:-}" ] || [ ! -w "${TMPDIR:-}" ]; then
  TMPDIR=/tmp
fi
export TMPDIR

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
check="$repo_root/scripts/cursor-agent-footer.sh"
fixtures="$repo_root/scripts/tests/fixtures/cursor-agent-footer"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR%/}/test_cursor_agent_footer.XXXXXX")"
fake_bin="$work_tmp/bin"
out_file="$work_tmp/stdout"
err_file="$work_tmp/stderr"
expected_file="$work_tmp/expected"
argv_file="$work_tmp/gh-argv"
argv_all="$work_tmp/gh-argv-all"
git_log="$work_tmp/git-log"
git_log_all="$work_tmp/git-log-all"
git_bad="$work_tmp/git-bad"
git_bad_all="$work_tmp/git-bad-all"
view_count="$work_tmp/view-count"
edit_dir="$work_tmp/edit-dir"
hook_repo="$work_tmp/hook-repo"

mkdir -p "$fake_bin" "$edit_dir"
: > "$argv_all"
: > "$git_log_all"
: > "$git_bad_all"

trap 'rm -rf "$work_tmp"' EXIT

ok() {
  pass=$((pass + 1))
  printf 'PASS %s\n' "$1"
}

bad() {
  fail=$((fail + 1))
  printf 'FAIL %s: %s\n' "$1" "$2"
}

# A real git repository for the hook form; the script reads the author
# identity from it. Its commits are never created or changed by the tests.
git init -q "$hook_repo"
git -C "$hook_repo" symbolic-ref HEAD refs/heads/main
git -C "$hook_repo" config user.name "Kit Tests"
git -C "$hook_repo" config user.email "12345+cloud-agent@example.com"

real_git="$(command -v git)"

# The fake gh answers pr view from a fixture file and records pr edit. It
# can serve a different body on the second read, so the refusal path is
# testable, and it copies the body file it is handed for byte comparison.
cat > "$fake_bin/gh" <<'EOF'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "${CAF_GH_ARGV:-/dev/null}"
printf '%s\n' "$*" >> "${CAF_GH_ALL:-/dev/null}"
if [ "${CAF_FAIL_VIEW:-0}" = 1 ] && [ "${1:-}" = "pr" ] && [ "${2:-}" = "view" ]; then
  printf 'fake gh: view failed\n' >&2
  exit 1
fi
if [ "${CAF_FAIL_EDIT:-0}" = 1 ] && [ "${1:-}" = "pr" ] && [ "${2:-}" = "edit" ]; then
  printf 'fake gh: edit failed\n' >&2
  exit 1
fi
case "${1:-} ${2:-}" in
  'pr view')
    count_file="${CAF_VIEW_COUNT:?CAF_VIEW_COUNT is unset}"
    n="$(cat "$count_file" 2>/dev/null)"
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
    n=$((n + 1))
    printf '%s\n' "$n" > "$count_file"
    body="${CAF_VIEW_BODY:-}"
    if [ -n "${CAF_VIEW_BODY2:-}" ] && [ "$n" -ge 2 ]; then
      body="$CAF_VIEW_BODY2"
    fi
    if [ -z "$body" ] || [ ! -r "$body" ]; then
      printf 'fake gh: no body fixture\n' >&2
      exit 1
    fi
    jq -Rs '{body: .}' "$body"
    exit 0
    ;;
  'pr edit')
    prev=""
    bf=""
    for arg in "$@"; do
      if [ "$prev" = "--body-file" ]; then bf="$arg"; fi
      prev="$arg"
    done
    if [ -n "$bf" ] && [ -r "$bf" ]; then
      cp "$bf" "${CAF_EDIT_COPY_DIR:?CAF_EDIT_COPY_DIR is unset}/last-body.txt"
    fi
    printf 'https://github.example/example-org/example-repo/pull/7\n'
    exit 0
    ;;
esac
printf 'fake gh: unexpected command: %s\n' "$*" >&2
exit 1
EOF
chmod +x "$fake_bin/gh"

# The git wrapper records every call, fails on a history-rewriting or
# otherwise mutating verb, and forwards the rest to the real git.
cat > "$fake_bin/git" <<'EOF'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "${CAF_GIT_LOG:-/dev/null}"
printf '%s\n' "$*" >> "${CAF_GIT_LOG_ALL:-/dev/null}"
for arg in "$@"; do
  case "$arg" in
    push|pull|fetch|clone|merge|rebase|amend|reset|checkout|switch|restore|clean|stash|tag|branch|worktree|apply|filter-branch|gc|reflog|commit|add)
      printf 'git wrapper: mutating call: %s\n' "$*" >> "${CAF_GIT_BAD:-/dev/null}"
      printf 'git wrapper: mutating call: %s\n' "$*" >> "${CAF_GIT_BAD_ALL:-/dev/null}"
      exit 99
      ;;
  esac
done
exec "${CAF_REAL_GIT:?CAF_REAL_GIT is unset}" "$@"
EOF
chmod +x "$fake_bin/git"

reset_env() {
  CAF_FAIL_VIEW=0
  CAF_FAIL_EDIT=0
  CAF_VIEW_BODY=""
  CAF_VIEW_BODY2=""
  tool_path="$fake_bin:$PATH"
}
reset_env

run_script() {
  env \
    PATH="$tool_path" \
    CAF_GH_ARGV="$argv_file" \
    CAF_GH_ALL="$argv_all" \
    CAF_VIEW_COUNT="$view_count" \
    CAF_EDIT_COPY_DIR="$edit_dir" \
    CAF_FAIL_VIEW="${CAF_FAIL_VIEW:-0}" \
    CAF_FAIL_EDIT="${CAF_FAIL_EDIT:-0}" \
    CAF_VIEW_BODY="${CAF_VIEW_BODY:-}" \
    CAF_VIEW_BODY2="${CAF_VIEW_BODY2:-}" \
    CAF_GIT_LOG="$git_log" \
    CAF_GIT_LOG_ALL="$git_log_all" \
    CAF_GIT_BAD="$git_bad" \
    CAF_GIT_BAD_ALL="$git_bad_all" \
    CAF_REAL_GIT="$real_git" \
    bash "$check" "$@" > "$out_file" 2>"$err_file"
  status=$?
  out="$(cat "$out_file")"
  err="$(cat "$err_file")"
}

reset_logs() {
  : > "$argv_file"
  : > "$git_log"
  : > "$git_bad"
  : > "$view_count"
  : > "$out_file"
  : > "$err_file"
}

run_check() {
  reset_logs
  run_script "$@"
}

run_hook() {
  reset_logs
  (
    cd "$hook_repo" || exit 1
    env \
      PATH="$tool_path" \
      CAF_GH_ARGV="$argv_file" \
      CAF_GH_ALL="$argv_all" \
      CAF_VIEW_COUNT="$view_count" \
      CAF_EDIT_COPY_DIR="$edit_dir" \
      CAF_FAIL_VIEW="${CAF_FAIL_VIEW:-0}" \
      CAF_FAIL_EDIT="${CAF_FAIL_EDIT:-0}" \
      CAF_VIEW_BODY="${CAF_VIEW_BODY:-}" \
      CAF_VIEW_BODY2="${CAF_VIEW_BODY2:-}" \
      CAF_GIT_LOG="$git_log" \
      CAF_GIT_LOG_ALL="$git_log_all" \
      CAF_GIT_BAD="$git_bad" \
      CAF_GIT_BAD_ALL="$git_bad_all" \
      CAF_REAL_GIT="$real_git" \
      bash "$check" "$@" > "$out_file" 2>"$err_file"
  )
  status=$?
  out="$(cat "$out_file")"
  err="$(cat "$err_file")"
}

expect_status() {
  if [ "$status" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "expected exit $2, got $status; stderr: $err"
  fi
}

expect_err() {
  case "$err" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stderr missing: $2" ;;
  esac
}

expect_no_err() {
  if [ -z "$err" ]; then
    ok "$1"
  else
    bad "$1" "stderr should be empty: $err"
  fi
}

expect_out_has() {
  case "$out" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stdout missing: $2" ;;
  esac
}

expect_out_line() {
  if printf '%s\n' "$out" | grep -Fxq -- "$2"; then
    ok "$1"
  else
    bad "$1" "stdout missing exact line: $2"
  fi
}

expect_out_empty() {
  if [ ! -s "$out_file" ]; then
    ok "$1"
  else
    bad "$1" "stdout should be empty, got: $out"
  fi
}

expect_out_file_eq() {
  if cmp -s "$out_file" "$2"; then
    ok "$1"
  else
    bad "$1" "stdout bytes differ from $2"
  fi
}

expect_files_eq() {
  if cmp -s "$2" "$3"; then
    ok "$1"
  else
    bad "$1" "$2 and $3 differ"
  fi
}

expect_out_file_is() {
  cat > "$expected_file"
  if cmp -s "$out_file" "$expected_file"; then
    ok "$1"
  else
    bad "$1" "$(diff "$expected_file" "$out_file" | head -6)"
  fi
}

# Compare one file on disk (a cleaned commit message, say) with the
# expected bytes given on stdin.
expect_file_is() {
  local path="$2"
  cat > "$expected_file"
  if cmp -s "$path" "$expected_file"; then
    ok "$1"
  else
    bad "$1" "$(diff "$expected_file" "$path" | head -6)"
  fi
}

expect_gh_calls() {
  local actual
  actual="$(wc -l < "$argv_file" | tr -d ' ')"
  if [ "$actual" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "gh was called $actual times, expected $2"
  fi
}

expect_gh_line() {
  if grep -Fxq -- "$2" "$argv_file"; then
    ok "$1"
  else
    bad "$1" "gh argv missing exact line: $2"
  fi
}

expect_gh_has() {
  if grep -Fq -- "$2" "$argv_file"; then
    ok "$1"
  else
    bad "$1" "gh argv missing: $2"
  fi
}

expect_gh_never() {
  if grep -Fq -- "$2" "$argv_file"; then
    bad "$1" "gh argv should not contain: $2"
  else
    ok "$1"
  fi
}

expect_git_calls() {
  local actual
  actual="$(wc -l < "$git_log" | tr -d ' ')"
  if [ "$actual" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "git was called $actual times, expected $2"
  fi
}

# Link only the named commands into a fresh directory, so one tool can be
# hidden from the script without inheriting the real PATH.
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

body_fixture="$fixtures/pr-body.txt"
body_clean_fixture="$fixtures/pr-body-clean.txt"
plain_body="$work_tmp/plain-body.txt"
plain_no_nl_body="$work_tmp/plain-no-newline.txt"
crlf_body="$work_tmp/crlf-body.txt"
crlf_marked_body="$work_tmp/crlf-marked.txt"
crlf_clean_body="$work_tmp/crlf-clean.txt"
changed_body="$work_tmp/changed-body.txt"
in_file="$work_tmp/input.txt"
in_keep="$work_tmp/input-keep.txt"
msg_file="$work_tmp/msg.txt"
msg_keep="$work_tmp/msg-keep.txt"
repo_slug="example-org/example-repo"

printf 'Just a normal body.\n\nCloses #12.\n' > "$plain_body"
printf 'Just a normal body with no trailing newline' > "$plain_no_nl_body"
printf 'A CRLF body.\r\nSecond line.\r\n' > "$crlf_body"
printf '<!-- CURSOR_AGENT_PR_BODY_BEGIN -->\r\nHello.\r\n<!-- CURSOR_AGENT_PR_BODY_END -->\r\n' > "$crlf_marked_body"
printf 'Hello.\r\n' > "$crlf_clean_body"
printf 'Someone edited this body in between.\n\nCloses #13.\n' > "$changed_body"

printf '== help ==\n'

run_check --help
expect_status "help: exits 0" 0
expect_out_has "help: names the script" "Usage: scripts/cursor-agent-footer.sh"
expect_out_has "help: names the hook form" "--commit-msg MSGFILE"
expect_out_has "help: states no history rewriting" "never rewrites commit history"
expect_out_has "help: states hook install is manual" "Install the hook by hand"
expect_out_has "help: names core.hooksPath" "core.hooksPath"
expect_out_has "help: names the write gate" "only flag that writes to GitHub"
expect_out_has "help: warns a bare positional file is edited in place" \
  "Warning: a bare positional MSGFILE is edited in"
expect_out_has "help: points at --file for a read-only clean" \
  "without modifying it, use --file PATH"
expect_gh_calls "help: never calls gh" 0
expect_git_calls "help: never calls git" 0

printf '== usage errors ==\n'

run_check --file
expect_status "usage: --file without a value exits 2" 2
run_check --commit-msg
expect_status "usage: --commit-msg without a value exits 2" 2
run_check --pr
expect_status "usage: --pr without a value exits 2" 2
run_check --pr 7
expect_status "usage: --pr without --repo exits 2" 2
expect_err "usage: --pr needs a repo" "--pr needs --repo OWNER/REPO"
run_check --repo "$repo_slug"
expect_status "usage: --repo without --pr exits 2" 2
run_check --apply
expect_status "usage: --apply without --pr exits 2" 2
run_check --pr 7 --repo "$repo_slug" --apply --check
expect_status "usage: --apply with --check exits 2" 2
run_check --pr 7 --repo "$repo_slug" --file "$in_file"
expect_status "usage: --pr with --file exits 2" 2
run_check --pr 7 --repo "$repo_slug" --commit-msg "$msg_file"
expect_status "usage: --pr with --commit-msg exits 2" 2
printf 'x\n' > "$in_file"
run_check --file "$in_file" --commit-msg "$msg_file"
expect_status "usage: --file with a message file exits 2" 2
run_check --pr abc --repo "$repo_slug"
expect_status "usage: a non-numeric --pr exits 2" 2
run_check --pr 0 --repo "$repo_slug"
expect_status "usage: --pr zero exits 2" 2
run_check --pr 7 --repo not-a-slug
expect_status "usage: a bad repo shape exits 2" 2
run_check --pr 7 --repo "$repo_slug" --author-email "not an email"
expect_status "usage: a bad author email exits 2" 2
run_check --file "$work_tmp/no-such-file.txt"
expect_status "usage: a missing input file exits 2" 2
run_check --commit-msg "$work_tmp/no-such-file.txt"
expect_status "usage: a missing message file exits 2" 2
run_check --bogus
expect_status "usage: an unknown argument exits 2" 2
run_check --file "$in_file" extra-msg.txt
expect_status "usage: two message files exit 2" 2
expect_gh_calls "usage: no gh call so far" 0
expect_git_calls "usage: no git call in the last run" 0
if [ -s "$argv_all" ]; then
  bad "usage: gh was never called" "$(cat "$argv_all")"
else
  ok "usage: gh was never called"
fi

printf '== text mode: markers and footer ==\n'

run_check --file "$body_fixture"
expect_status "body: a marked body exits 0" 0
expect_out_file_eq "body: markers and footer are cleaned" "$body_clean_fixture"
expect_gh_calls "body: never calls gh" 0
expect_git_calls "body: never calls git" 0
expect_no_err "body: a clean run prints no stderr"

cp "$body_fixture" "$in_file"
run_check --file "$in_file"
expect_status "file form: a marked input exits 0" 0
expect_files_eq "file form: the input file itself is never modified" \
  "$in_file" "$body_fixture"

run_check < "$body_fixture"
expect_status "stdin: a marked body on stdin exits 0" 0
expect_out_file_eq "stdin: stdin output matches the file run" "$body_clean_fixture"

printf 'Just a normal body.\n\nCloses #12.\nno trailing newline' > "$in_file"
cp "$in_file" "$in_keep"
run_check --file "$in_file"
expect_status "plain: a body without artifacts exits 0" 0
expect_files_eq "plain: byte-for-byte unchanged, even without a trailing newline" \
  "$out_file" "$in_keep"

printf 'x\n<!-- CURSOR_AGENT_PR_BODY_BEGIN -->\n\nHello.\n' > "$in_file"
cp "$in_file" "$in_keep"
run_check --file "$in_file"
expect_status "unbalanced BEGIN: exits 0" 0
expect_out_file_is "unbalanced BEGIN: only the marker line is lost" <<'EOF'
x

Hello.
EOF

footer_line="$(awk 'NR==12' "$body_fixture")"
printf 'Hello.\n<!-- CURSOR_AGENT_PR_BODY_END -->\n\n%s\n\n' "$footer_line" > "$in_file"
run_check --file "$in_file"
expect_status "unbalanced END: exits 0" 0
expect_out_file_is "unbalanced END: the marker, the footer, and leftovers go" <<'EOF'
Hello.
EOF

printf 'Hello.\n\n%s\n' "$footer_line" > "$in_file"
run_check --file "$in_file"
expect_status "footer without markers: exits 0" 0
expect_out_file_is "footer without markers: the footer line still goes" <<'EOF'
Hello.
EOF

cat > "$in_file" <<EOF
A body with unrelated markup.

<div>an unrelated html line about https://cursor.com/agents/ with no footer token</div>
<div>a div with cursor_ref=pr_footer but no cursor.com host</div>
Prose that mentions https://cursor.com/background-agent in a sentence.
<!-- a normal html comment -->
Closes #12.
EOF
cp "$in_file" "$in_keep"
run_check --file "$in_file"
expect_status "conservative: unrelated markup exits 0" 0
expect_files_eq "conservative: unrelated markup and prose stay byte-for-byte" \
  "$out_file" "$in_keep"

printf '<!-- CURSOR_AGENT_PR_BODY_BEGIN -->\r\nHello.\r\n<!-- CURSOR_AGENT_PR_BODY_END -->\r\n' > "$in_file"
run_check --file "$in_file"
expect_status "crlf: a CRLF body exits 0" 0
printf 'Hello.\r\n' > "$expected_file"
if cmp -s "$out_file" "$expected_file"; then
  ok "crlf: markers go and CR endings stay"
else
  bad "crlf: markers go and CR endings stay" "$(diff "$expected_file" "$out_file" | head -4)"
fi

printf '== text mode: the co-authored-by trailer ==\n'

printf 'Fix a thing.\n\nCo-authored-by: Example Person <12345+Cloud-Agent@Users.Noreply.GitHub.com>\n' > "$in_file"
run_check --file "$in_file" --author-email "cloud-agent@users.noreply.github.com"
expect_status "author trailer: exits 0" 0
expect_out_file_is "author trailer: removed ignoring case and the numeric prefix" <<'EOF'
Fix a thing.
EOF

printf 'Fix a thing.\n\nCo-authored-by: Someone Else <other@example.com>\nCo-authored-by: Example Person <cloud-agent@example.com>\n' > "$in_file"
run_check --file "$in_file" --author-email "12345+cloud-agent@example.com"
expect_status "other trailer: exits 0" 0
expect_out_file_is "other trailer: kept, the author trailer removed" <<'EOF'
Fix a thing.

Co-authored-by: Someone Else <other@example.com>
EOF

printf 'Fix a thing.\n\nCo-authored-by: Example Person <cloud-agent@example.com>\n' > "$in_file"
cp "$in_file" "$in_keep"
run_check --file "$in_file"
expect_status "no author email: exits 0" 0
expect_files_eq "no author email: the trailer is kept" "$out_file" "$in_keep"
expect_err "no author email: the trailer is reported" "no author email to compare"

printf 'Co-authored-by: Example Person <cloud-agent@example.com>\n\nText after the trailer.\n' > "$in_file"
cp "$in_file" "$in_keep"
run_check --file "$in_file" --author-email "cloud-agent@example.com"
expect_status "mid-body trailer: exits 0" 0
expect_files_eq "mid-body trailer: kept as body text outside the last paragraph" \
  "$out_file" "$in_keep"

printf 'Fixes a bug.\nCloses #12.\nCo-authored-by: Example Person <12345+cloud-agent@example.com>\n' > "$in_file"
run_check --file "$in_file" --author-email "Cloud-Agent@Example.com"
expect_status "same-paragraph trailer: exits 0" 0
expect_out_file_is "same-paragraph trailer: only the trailer line goes" <<'EOF'
Fixes a bug.
Closes #12.
EOF

printf '== check mode ==\n'

run_check --check --file "$body_fixture"
expect_status "check: a marked body exits 1" 1
expect_out_line "check: the BEGIN marker is reported" \
  "line 1: cloud-agent body marker (BEGIN)"
expect_out_line "check: the END marker is reported" \
  "line 10: cloud-agent body marker (END)"
expect_out_line "check: the footer is reported" \
  "line 12: cloud-agent footer block (cursor.com links with cursor_ref=pr_footer)"
expect_gh_calls "check: never calls gh" 0

run_check --check --file "$plain_body"
expect_status "check: a plain body exits 0" 0
expect_out_empty "check: a plain body prints no findings"

printf 'Fix a thing.\n\nCo-authored-by: Example Person <cloud-agent@example.com>\n' > "$in_file"
run_check --check --file "$in_file" --author-email "cloud-agent@example.com"
expect_status "check: a redundant trailer exits 1" 1
expect_out_line "check: the redundant trailer is reported" \
  "line 3: co-authored-by trailer names the author"

run_check --check --file "$in_file"
expect_status "check: a trailer without an author email exits 0" 0
expect_out_empty "check: a trailer without an author email is not a finding"
expect_err "check: a trailer without an author email is noted on stderr" \
  "no author email to compare"

run_check --check < "$body_fixture"
expect_status "check: stdin works" 1
expect_out_line "check: stdin reports the footer" \
  "line 12: cloud-agent footer block (cursor.com links with cursor_ref=pr_footer)"

printf '== hook mode: the commit message file ==\n'

printf 'Add the footer cleaner.\n\nCo-authored-by: Example Person <Cloud-Agent@example.com>\n' > "$msg_file"
run_hook --commit-msg "$msg_file"
expect_status "hook: a redundant trailer exits 0" 0
expect_file_is "hook: the trailer is dropped before the commit exists" "$msg_file" <<'EOF'
Add the footer cleaner.
EOF
expect_err "hook: the clean is reported" "cleaned the commit message"
case "$err" in
  *"bare positional"*)
    bad "hook explicit: no bare-positional warning for --commit-msg" "$err" ;;
  *) ok "hook explicit: no bare-positional warning for --commit-msg" ;;
esac
expect_git_calls "hook: git is asked only for the author identity" 1
expect_gh_calls "hook: never calls gh" 0

printf 'Add the footer cleaner.\n\nCo-authored-by: Example Person <cloud-agent@example.com>\n' > "$msg_file"
run_hook "$msg_file"
expect_status "hook positional: the bare file argument exits 0" 0
expect_file_is "hook positional: same clean as --commit-msg" "$msg_file" <<'EOF'
Add the footer cleaner.
EOF
expect_err "hook positional: editing in place is warned about" \
  "bare positional argument, treated as a commit-msg hook message file and edited in place"
expect_err "hook positional: the warning names the read-only form" \
  "use --file PATH to clean a file to stdout without modifying it"

printf 'Add the footer cleaner.\n\nCo-authored-by: Someone Else <other@example.com>\nCo-authored-by: Example Person <cloud-agent@example.com>\n' > "$msg_file"
run_hook --commit-msg "$msg_file"
expect_status "hook other trailer: exits 0" 0
expect_file_is "hook other trailer: a different co-author is kept" "$msg_file" <<'EOF'
Add the footer cleaner.

Co-authored-by: Someone Else <other@example.com>
EOF

cat > "$msg_file" <<'EOF'
Add the footer cleaner.

Co-authored-by: Example Person <cloud-agent@example.com>
# Please enter the commit message for your changes. Lines starting
# with '#' will be ignored, and an empty message aborts the commit.
#
# On branch feat/example
# Changes to be committed:
#	modified:   README.md
EOF
run_hook --commit-msg "$msg_file"
expect_status "hook comments: exits 0" 0
expect_file_is "hook comments: comment lines stay, the leftover blank goes" "$msg_file" <<'EOF'
Add the footer cleaner.
# Please enter the commit message for your changes. Lines starting
# with '#' will be ignored, and an empty message aborts the commit.
#
# On branch feat/example
# Changes to be committed:
#	modified:   README.md
EOF

cat > "$msg_file" <<'EOF'
Add the footer cleaner.

Co-authored-by: Example Person <cloud-agent@example.com>
# ------------------------ >8 ------------------------
# Everything below the scissors line is dropped by git itself.
EOF
run_hook --commit-msg "$msg_file"
expect_status "hook scissors: exits 0" 0
expect_file_is "hook scissors: the scissors line and what follows stay intact" "$msg_file" <<'EOF'
Add the footer cleaner.
# ------------------------ >8 ------------------------
# Everything below the scissors line is dropped by git itself.
EOF

printf 'A message with no artifacts.\n' > "$msg_file"
cp "$msg_file" "$msg_keep"
run_hook --commit-msg "$msg_file"
expect_status "hook clean message: exits 0" 0
expect_files_eq "hook clean message: the file is not rewritten" "$msg_file" "$msg_keep"
case "$err" in
  *cleaned*) bad "hook clean message: no clean is reported" "$err" ;;
  *) ok "hook clean message: no clean is reported" ;;
esac
expect_git_calls "hook clean message: git is still asked for the identity" 1

printf 'Add the footer cleaner.\n\nCo-authored-by: Example Person <cloud-agent@example.com>\n' > "$msg_file"
run_hook --commit-msg "$msg_file" --author-email "OTHER@example.com"
expect_status "hook email override: exits 0" 0
expect_file_is "hook email override: the flag replaces the git identity" "$msg_file" <<'EOF'
Add the footer cleaner.

Co-authored-by: Example Person <cloud-agent@example.com>
EOF

printf 'Add the footer cleaner.\n\nCo-authored-by: Example Person <cloud-agent@example.com>\n' > "$msg_file"
cp "$msg_file" "$msg_keep"
run_hook --check --commit-msg "$msg_file"
expect_status "hook check: a redundant trailer exits 1" 1
expect_files_eq "hook check: the message file is not rewritten" "$msg_file" "$msg_keep"
expect_out_line "hook check: the trailer is reported" \
  "line 3: co-authored-by trailer names the author"

printf 'Add the footer cleaner.\n\n<!-- CURSOR_AGENT_PR_BODY_END -->\n%s\n' "$footer_line" > "$msg_file"
run_hook --commit-msg "$msg_file"
expect_status "hook markers: exits 0" 0
expect_file_is "hook markers: the marker and the footer go from the message too" "$msg_file" <<'EOF'
Add the footer cleaner.
EOF

printf '== missing tools ==\n'

make_tool_path "$work_tmp/no-awk" bash sh cat sed grep cmp mktemp mv rm
tool_path="$work_tmp/no-awk"
printf 'Hello.\n' > "$in_file"
run_check < "$in_file"
expect_status "no awk: exits 2" 2
expect_err "no awk: awk is named" "awk is required"

make_tool_path "$work_tmp/no-gh" bash sh cat awk sed grep cmp mktemp mv rm
tool_path="$work_tmp/no-gh"
CAF_VIEW_BODY="$body_fixture"
run_check --pr 7 --repo "$repo_slug"
expect_status "no gh: exits 3" 3
expect_err "no gh: gh is named" "gh is required"
CAF_VIEW_BODY=""
reset_env

make_tool_path "$work_tmp/no-jq" bash sh cat awk sed grep cmp mktemp mv rm
ln -s "$fake_bin/gh" "$work_tmp/no-jq/gh"
tool_path="$work_tmp/no-jq"
CAF_VIEW_BODY="$body_fixture"
run_check --pr 7 --repo "$repo_slug"
expect_status "no jq: exits 2" 2
expect_err "no jq: jq is named" "jq is required"
CAF_VIEW_BODY=""
reset_env

make_tool_path "$work_tmp/no-git-tools" bash sh cat awk sed grep cmp mktemp mv rm
ln -s "$fake_bin/gh" "$work_tmp/no-git-tools/gh"
tool_path="$work_tmp/no-git-tools"
printf 'Add the thing.\n\nCo-authored-by: Example Person <cloud-agent@example.com>\n' > "$msg_file"
cp "$msg_file" "$msg_keep"
run_hook --commit-msg "$msg_file"
expect_status "no git: the hook still exits 0" 0
expect_err "no git: the identity gap is named" "cannot read the author identity"
expect_files_eq "no git: the trailer is kept" "$msg_file" "$msg_keep"
reset_env

printf '== pull request mode ==\n'

reset_env
CAF_VIEW_BODY="$body_fixture"
run_check --pr 7 --repo "$repo_slug"
expect_status "pr dry run: exits 0" 0
expect_out_file_eq "pr dry run: prints the cleaned body" "$body_clean_fixture"
expect_err "pr dry run: says nothing was written" "dry run, nothing written"
expect_gh_calls "pr dry run: one read only" 1
expect_gh_line "pr dry run: the exact read-only argv" \
  "pr view 7 --repo example-org/example-repo --json body"
expect_gh_never "pr dry run: no write call" "pr edit"

CAF_VIEW_BODY="$plain_body"
run_check --pr 7 --repo "$repo_slug"
expect_status "pr dry run plain: exits 0" 0
expect_err "pr dry run plain: nothing to clean is named" "nothing to clean"
expect_gh_calls "pr dry run plain: one read only" 1
expect_gh_never "pr dry run plain: no write call" "pr edit"
CAF_VIEW_BODY=""

CAF_VIEW_BODY="$body_fixture"
run_check --pr 7 --repo "$repo_slug" --check
expect_status "pr check: a marked body exits 1" 1
expect_out_line "pr check: the footer is reported" \
  "line 12: cloud-agent footer block (cursor.com links with cursor_ref=pr_footer)"
expect_gh_calls "pr check: one read only" 1
expect_gh_never "pr check: no write call" "pr edit"

CAF_VIEW_BODY="$body_fixture"
run_check --pr 7 --repo "$repo_slug" --apply
expect_status "pr apply: exits 0" 0
expect_out_has "pr apply: the update is reported" \
  "pull request 7 body updated (3 finding(s) removed)"
expect_gh_calls "pr apply: two reads and one write" 3
expect_gh_has "pr apply: the write goes through a body file" \
  "pr edit 7 --repo example-org/example-repo --body-file "
expect_files_eq "pr apply: the body file holds the cleaned fixture" \
  "$edit_dir/last-body.txt" "$body_clean_fixture"

CAF_VIEW_BODY="$plain_body"
run_check --pr 7 --repo "$repo_slug" --apply
expect_status "pr apply plain: exits 0" 0
expect_err "pr apply plain: nothing to clean is named" "nothing to clean"
expect_gh_calls "pr apply plain: one read only" 1
expect_gh_never "pr apply plain: no write call" "pr edit"
CAF_VIEW_BODY=""

CAF_VIEW_BODY="$plain_no_nl_body"
run_check --pr 7 --repo "$repo_slug"
expect_status "pr byte-exact dry run: exits 0" 0
expect_out_file_eq "pr byte-exact dry run: no newline is added to a clean body" \
  "$plain_no_nl_body"
expect_gh_calls "pr byte-exact dry run: one read only" 1
expect_gh_never "pr byte-exact dry run: no write call" "pr edit"

CAF_VIEW_BODY="$plain_no_nl_body"
run_check --pr 7 --repo "$repo_slug" --apply
expect_status "pr byte-exact apply: exits 0" 0
expect_out_file_eq "pr byte-exact apply: a clean body comes back byte-for-byte" \
  "$plain_no_nl_body"
expect_err "pr byte-exact apply: nothing to clean is named" "nothing to clean"
expect_gh_calls "pr byte-exact apply: one read, nothing written" 1
expect_gh_never "pr byte-exact apply: no write call" "pr edit"
CAF_VIEW_BODY=""

CAF_VIEW_BODY="$crlf_body"
run_check --pr 7 --repo "$repo_slug" --apply
expect_status "pr crlf apply: exits 0" 0
expect_out_file_eq "pr crlf apply: a clean CRLF body comes back byte-for-byte" \
  "$crlf_body"
expect_gh_calls "pr crlf apply: one read, nothing written" 1
expect_gh_never "pr crlf apply: no write call" "pr edit"
CAF_VIEW_BODY=""

CAF_VIEW_BODY="$crlf_marked_body"
run_check --pr 7 --repo "$repo_slug"
expect_status "pr crlf dry run: exits 0" 0
expect_out_file_eq "pr crlf dry run: markers go and CR endings stay" \
  "$crlf_clean_body"
expect_gh_never "pr crlf dry run: no write call" "pr edit"
CAF_VIEW_BODY=""

CAF_VIEW_BODY="$body_fixture"
CAF_VIEW_BODY2="$changed_body"
run_check --pr 7 --repo "$repo_slug" --apply
expect_status "pr refusal: exits 1 when the body changed" 1
expect_err "pr refusal: the change is named" "changed while it was being read"
expect_gh_calls "pr refusal: two reads, no write" 2
expect_gh_never "pr refusal: no write call" "pr edit"
CAF_VIEW_BODY=""
CAF_VIEW_BODY2=""

reset_env
CAF_VIEW_BODY="$body_fixture"
CAF_FAIL_VIEW=1
run_check --pr 7 --repo "$repo_slug" --apply
expect_status "pr view failure: exits 3" 3
expect_err "pr view failure: named on stderr" "gh failed to read pull request 7"
expect_gh_never "pr view failure: no write call" "pr edit"
CAF_FAIL_VIEW=0
CAF_VIEW_BODY=""

reset_env
CAF_VIEW_BODY="$body_fixture"
CAF_FAIL_EDIT=1
run_check --pr 7 --repo "$repo_slug" --apply
expect_status "pr edit failure: exits 3" 3
expect_err "pr edit failure: named on stderr" "gh failed to update pull request 7"
expect_gh_has "pr edit failure: the write was attempted through a body file" \
  "pr edit 7 --repo example-org/example-repo --body-file "
CAF_FAIL_EDIT=0
CAF_VIEW_BODY=""
reset_env

printf '== the script source stays read-only outside the two write paths ==\n'

patterns=(
  'git[[:space:]]+(push|pull|fetch|clone|merge|rebase|amend|reset|checkout|switch|restore|clean|stash|tag|branch|worktree|apply|filter-branch|gc|reflog|commit|add)'
  '--amend'
  '--force'
  'filter-branch'
)
for pattern in "${patterns[@]+"${patterns[@]}"}"; do
  if grep -Eq -- "$pattern" "$check"; then
    bad "source: forbidden form absent: $pattern" "matched in the script"
  else
    ok "source: forbidden form absent: $pattern"
  fi
done

if grep -oE 'git[[:space:]]+[a-z-]+' "$check" | sort -u | grep -qvxF 'git var'; then
  bad "source: git is only asked for the author identity" \
    "$(grep -oE 'git[[:space:]]+[a-z-]+' "$check" | sort -u | tr '\n' ' ')"
else
  ok "source: git is only asked for the author identity"
fi

if grep -oE 'gh[[:space:]]+pr[[:space:]]+[a-z]+' "$check" |
   sort -u | grep -qvxF -e 'gh pr view' -e 'gh pr edit'; then
  bad "source: gh only views and edits a pull request" \
    "$(grep -oE 'gh[[:space:]]+pr[[:space:]]+[a-z]+' "$check" | sort -u | tr '\n' ' ')"
else
  ok "source: gh only views and edits a pull request"
fi

if [ -s "$git_bad_all" ]; then
  bad "runtime: no history-rewriting call was attempted" "$(cat "$git_bad_all")"
else
  ok "runtime: no history-rewriting call was attempted"
fi

if grep -qvxF 'var GIT_AUTHOR_IDENT' "$git_log_all"; then
  bad "runtime: git only ever answers the identity question" \
    "$(grep -vxF 'var GIT_AUTHOR_IDENT' "$git_log_all" | head -3 | tr '\n' ' ')"
else
  ok "runtime: git only ever answers the identity question"
fi

if grep -Eqv '^(pr view |pr edit )' "$argv_all"; then
  bad "runtime: gh argv only ever reads or edits the one pull request" \
    "$(grep -Ev '^(pr view |pr edit )' "$argv_all" | head -3 | tr '\n' ' ')"
else
  ok "runtime: gh argv only ever reads or edits the one pull request"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
