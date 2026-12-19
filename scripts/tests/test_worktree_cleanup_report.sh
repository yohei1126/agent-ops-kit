#!/usr/bin/env bash
# Tests for scripts/worktree-cleanup-report.sh.
# Uses a fake gh on PATH and real temporary git repositories and worktrees.
# No network.
set -u

# Land the fixtures somewhere writable: honor TMPDIR when it names a usable
# directory, else fall back to /tmp so mktemp -d always has a home.
if [ -z "${TMPDIR:-}" ] || [ ! -d "${TMPDIR:-}" ] || [ ! -w "${TMPDIR:-}" ]; then
  TMPDIR=/tmp
fi
export TMPDIR

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
check="$repo_root/scripts/worktree-cleanup-report.sh"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR%/}/test_worktree_cleanup_report.XXXXXX")"
# macOS keeps /tmp behind a symlink and git reports physical paths, so expect
# physical paths everywhere.
work_tmp="$(cd "$work_tmp" && pwd -P)"
fake_bin="$work_tmp/bin"
pr_dir="$work_tmp/pr"
root="$work_tmp/root"
clone="$root/clone"
bare="$work_tmp/origin-bare.git"
gh_argv_file="$work_tmp/gh-argv"
git_log="$work_tmp/git-log"
git_bad="$work_tmp/git-bad"
cargo_log="$work_tmp/cargo-log"
rm_log="$work_tmp/rm-log"
err_file="$work_tmp/stderr"
eval_log="$work_tmp/eval-log"

mkdir -p "$fake_bin" "$pr_dir" "$root"
: > "$err_file"
: > "$eval_log"

trap 'rm -rf "$work_tmp"' EXIT

unset WTC_GH_FAIL WTC_PR_DIR WTC_GH_ARGV WTC_GIT_LOG WTC_GIT_BAD \
  WTC_CARGO_LOG WTC_RM_LOG WTC_REAL_GIT

ok() {
  pass=$((pass + 1))
  printf 'PASS %s\n' "$1"
}

bad() {
  fail=$((fail + 1))
  printf 'FAIL %s: %s\n' "$1" "$2"
}

# Real temporary git repositories, linked worktrees, and a real bare remote.
git_init() {
  git init -q "$1"
  git -C "$1" symbolic-ref HEAD refs/heads/main
  git -C "$1" config user.name "Kit Tests"
  git -C "$1" config user.email "kit-tests@example.com"
}

commit_file() {
  mkdir -p "$(dirname "$1/$2")"
  printf '%s\n' "$3" > "$1/$2"
  git -C "$1" add -- "$2"
  git -C "$1" commit -q -m "add $2"
}

git_init "$clone"
commit_file "$clone" "README.md" "fixture clone"
commit_file "$clone" ".gitignore" "/target/"
git -C "$clone" remote add origin "https://github.com/example-org/example-repo.git"
git init -q --bare "$bare"
git -C "$clone" remote add backup "$bare"

make_worktree() {
  git -C "$clone" worktree add -b "$2" "$1" >/dev/null 2>&1
}

# merged: clean, pushed, merged pull request, and a 1 MiB target directory.
make_worktree "$root/wt-merged" branch-merged
commit_file "$root/wt-merged" "src/lib.rs" "pub fn a() {}"
git -C "$clone" push -q backup "refs/heads/branch-merged:refs/heads/branch-merged"
mkdir -p "$root/wt-merged/target"
dd if=/dev/zero of="$root/wt-merged/target/build.o" bs=1024 count=1024 2>/dev/null

# closed: clean, pushed, closed pull request, no target directory.
make_worktree "$root/wt-closed" branch-closed
commit_file "$root/wt-closed" "src/lib.rs" "pub fn b() {}"
git -C "$clone" push -q backup "refs/heads/branch-closed:refs/heads/branch-closed"

make_worktree "$root/wt-open" branch-open
commit_file "$root/wt-open" "src/lib.rs" "pub fn c() {}"
git -C "$clone" push -q backup "refs/heads/branch-open:refs/heads/branch-open"

make_worktree "$root/wt-draft" branch-draft
commit_file "$root/wt-draft" "src/lib.rs" "pub fn d() {}"
git -C "$clone" push -q backup "refs/heads/branch-draft:refs/heads/branch-draft"

make_worktree "$root/wt-nopr" branch-nopr
commit_file "$root/wt-nopr" "src/lib.rs" "pub fn e() {}"
git -C "$clone" push -q backup "refs/heads/branch-nopr:refs/heads/branch-nopr"

# dirty: an uncommitted change on top of a merged branch.
make_worktree "$root/wt-dirty" branch-dirty
commit_file "$root/wt-dirty" "src/lib.rs" "pub fn f() {}"
git -C "$clone" push -q backup "refs/heads/branch-dirty:refs/heads/branch-dirty"
printf 'pub fn f2() {}\n' >> "$root/wt-dirty/src/lib.rs"

# unpushed: one commit that sits on no remote-tracking ref.
make_worktree "$root/wt-unpushed" branch-unpushed
commit_file "$root/wt-unpushed" "src/lib.rs" "pub fn g() {}"

git -C "$clone" worktree add --detach "$root/wt-detached" >/dev/null 2>&1

# a path with a space and a single quote
quote_wt="$root/wt space 'quote"
make_worktree "$quote_wt" branch-quote
commit_file "$quote_wt" "src/lib.rs" "pub fn h() {}"
git -C "$clone" push -q backup "refs/heads/branch-quote:refs/heads/branch-quote"

# clone3 has no origin remote at all; its branch is on the backup remote.
clone3="$work_tmp/clone3"
noorigin_wt="$work_tmp/wt-no-origin"
git_init "$clone3"
commit_file "$clone3" "README.md" "fixture clone without origin"
git -C "$clone3" remote add backup "$bare"
git -C "$clone3" worktree add -b branch-solo "$noorigin_wt" >/dev/null 2>&1
commit_file "$noorigin_wt" "src/lib.rs" "pub fn s() {}"
git -C "$clone3" push -q backup "refs/heads/branch-solo:refs/heads/branch-solo"

# clone4 has an origin URL that holds no owner/repo pair.
clone4="$work_tmp/clone4"
badorigin_wt="$work_tmp/wt-bad-origin"
git_init "$clone4"
commit_file "$clone4" "README.md" "fixture clone with a non-slug origin"
git -C "$clone4" remote add origin "git@example.com:solo"
git -C "$clone4" worktree add -b branch-bad "$badorigin_wt" >/dev/null 2>&1

# Pull request fixtures, one file per branch name.
cat > "$pr_dir/branch-merged.json" <<EOF
[{"number":42,"state":"MERGED","isDraft":false,"url":"https://example.com/pulls/42","headRefOid":"$(git -C "$root/wt-merged" rev-parse HEAD)"}]
EOF
cat > "$pr_dir/branch-closed.json" <<EOF
[{"number":43,"state":"CLOSED","isDraft":false,"url":"https://example.com/pulls/43","headRefOid":"$(git -C "$root/wt-closed" rev-parse HEAD)"}]
EOF
cat > "$pr_dir/branch-open.json" <<'EOF'
[{"number":7,"state":"OPEN","isDraft":false,"url":"https://example.com/pulls/7"}]
EOF
cat > "$pr_dir/branch-draft.json" <<'EOF'
[{"number":8,"state":"OPEN","isDraft":true,"url":"https://example.com/pulls/8"}]
EOF
cat > "$pr_dir/branch-nopr.json" <<'EOF'
[]
EOF
cat > "$pr_dir/branch-unpushed.json" <<EOF
[{"number":46,"state":"MERGED","isDraft":false,"url":"https://example.com/pulls/46","headRefOid":"$(git -C "$root/wt-unpushed" rev-parse HEAD~1)"}]
EOF
cat > "$pr_dir/branch-quote.json" <<EOF
[{"number":45,"state":"MERGED","isDraft":false,"url":"https://example.com/pulls/45","headRefOid":"$(git -C "$quote_wt" rev-parse HEAD)"}]
EOF
cat > "$pr_dir/branch-solo.json" <<EOF
[{"number":50,"state":"MERGED","isDraft":false,"url":"https://example.com/pulls/50","headRefOid":"$(git -C "$noorigin_wt" rev-parse HEAD)"}]
EOF

real_git="$(command -v git)"
gh_fail=0
check_path="$fake_bin:$PATH"

# The fake gh answers `pr list` from a per-branch fixture and records argv.
cat > "$fake_bin/gh" <<'EOF'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "${WTC_GH_ARGV:-/dev/null}"
if [ "${WTC_GH_FAIL:-0}" = 1 ]; then
  printf 'gh: boom, not logged in\n' >&2
  exit 1
fi
head=""
prev=""
for arg in "$@"; do
  if [ "$prev" = "--head" ]; then
    head="$arg"
  fi
  prev="$arg"
done
if [ -z "$head" ] || [ ! -r "${WTC_PR_DIR}/${head}.json" ]; then
  printf 'fake gh: no fixture for head <%s>\n' "$head" >&2
  exit 1
fi
cat "${WTC_PR_DIR}/${head}.json"
EOF
chmod +x "$fake_bin/gh"

# The git wrapper records every call and fails the run on a mutating verb.
cat > "$fake_bin/git" <<'EOF'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "${WTC_GIT_LOG:-/dev/null}"
for arg in "$@"; do
  case "$arg" in
    remove|prune|clean|checkout|reset|add|commit|push|fetch|pull|merge|rebase|stash|update-ref|tag|reflog|gc|init|clone|apply|am|restore|switch|config)
      printf 'git wrapper: mutating call: %s\n' "$*" >> "${WTC_GIT_BAD:-/dev/null}"
      exit 99
      ;;
  esac
done
exec "${WTC_REAL_GIT:?WTC_REAL_GIT is unset}" "$@"
EOF
chmod +x "$fake_bin/git"

# If the script ever ran cargo or rm, the log catches it and nothing is lost.
cat > "$fake_bin/cargo" <<'EOF'
#!/usr/bin/env bash
printf 'cargo %s\n' "$*" >> "${WTC_CARGO_LOG:-/dev/null}"
exit 1
EOF
chmod +x "$fake_bin/cargo"

cat > "$fake_bin/rm" <<'EOF'
#!/usr/bin/env bash
printf 'rm %s\n' "$*" >> "${WTC_RM_LOG:-/dev/null}"
exit 0
EOF
chmod +x "$fake_bin/rm"

run_check() {
  : > "$gh_argv_file"
  : > "$git_log"
  : > "$git_bad"
  : > "$cargo_log"
  : > "$rm_log"
  : > "$err_file"
  out="$(env \
    PATH="$check_path" \
    WTC_GH_FAIL="$gh_fail" \
    WTC_PR_DIR="$pr_dir" \
    WTC_GH_ARGV="$gh_argv_file" \
    WTC_GIT_LOG="$git_log" \
    WTC_GIT_BAD="$git_bad" \
    WTC_CARGO_LOG="$cargo_log" \
    WTC_RM_LOG="$rm_log" \
    WTC_REAL_GIT="$real_git" \
    bash "$check" "$@" 2>"$err_file")"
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

expect_line() {
  if printf '%s\n' "$out" | grep -Fxq -- "$2"; then
    ok "$1"
  else
    bad "$1" "stdout missing exact line: $2"
  fi
}

expect_no_line() {
  if printf '%s\n' "$out" | grep -Fq -- "$2"; then
    bad "$1" "stdout should not contain: $2"
  else
    ok "$1"
  fi
}

expect_contains() {
  case "$out" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stdout missing: $2" ;;
  esac
}

expect_out_regex() {
  if printf '%s\n' "$out" | grep -Eq -- "$2"; then
    ok "$1"
  else
    bad "$1" "stdout missing line matching: $2"
  fi
}

expect_line_count() {
  local actual
  actual="$(printf '%s\n' "$out" | wc -l | tr -d ' ')"
  if [ "$actual" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "stdout has $actual lines, expected $2"
  fi
}

expect_err() {
  case "$err" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stderr missing: $2" ;;
  esac
}

expect_empty_err() {
  if [ -z "$err" ]; then
    ok "$1"
  else
    bad "$1" "stderr should be empty: $err"
  fi
}

expect_gh_calls() {
  local actual
  actual="$(wc -l < "$gh_argv_file" | tr -d ' ')"
  if [ "$actual" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "gh was called $actual times, expected $2"
  fi
}

expect_gh_line() {
  if grep -Fxq -- "$2" "$gh_argv_file"; then
    ok "$1"
  else
    bad "$1" "gh argv missing exact line: $2"
  fi
}

expect_gh_has() {
  if grep -Fq -- "$2" "$gh_argv_file"; then
    ok "$1"
  else
    bad "$1" "gh argv missing: $2"
  fi
}

expect_gh_never() {
  if grep -Fq -- "$2" "$gh_argv_file"; then
    bad "$1" "gh argv should not contain: $2"
  else
    ok "$1"
  fi
}

expect_gh_readonly() {
  local line
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    case "$line" in
      "pr list "*) ;;
      *)
        bad "$1" "gh argv is not a read-only pr list: $line"
        return
        ;;
    esac
  done < "$gh_argv_file"
  ok "$1"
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

# PRINT-ONLY proof: the whole fixture tree, file list with sizes plus the
# parent clone's worktree list, must stay byte-identical across a mode.
snapshot_dir() {
  (
    cd "$1" || exit 1
    find . -type f -print | LC_ALL=C sort |
    while IFS= read -r f; do
      printf '%s %s\n' "$(cksum < "$f")" "$f"
    done
  )
}

snapshot_tree() {
  snapshot_dir "$root"
  printf 'clone worktree list:\n'
  git --no-optional-locks -C "$clone" worktree list
  snapshot_dir "$clone3"
  printf 'clone3 worktree list:\n'
  git --no-optional-locks -C "$clone3" worktree list
  snapshot_dir "$clone4"
  snapshot_dir "$bare"
  snapshot_dir "$noorigin_wt"
  snapshot_dir "$badorigin_wt"
  for extra_wt in "$work_tmp"/wt-* "$work_tmp"/worktrees/*; do
    [ -d "$extra_wt" ] || continue
    snapshot_dir "$extra_wt"
  done
}

run_frozen() {
  local label="$1"
  local before after
  shift
  before="$(snapshot_tree)"
  run_check "$@"
  after="$(snapshot_tree)"
  if [ "$before" = "$after" ]; then
    ok "$label: the fixture tree stays byte-identical"
  else
    bad "$label: the fixture tree changed" "file list, sizes, or worktree list differ"
  fi
  if [ -s "$cargo_log" ]; then
    bad "$label: cargo was invoked" "$(cat "$cargo_log")"
  else
    ok "$label: cargo is never invoked"
  fi
  if [ -s "$rm_log" ]; then
    bad "$label: rm was invoked" "$(cat "$rm_log")"
  else
    ok "$label: rm is never invoked"
  fi
  if [ -s "$git_bad" ]; then
    bad "$label: a mutating git call was attempted" "$(cat "$git_bad")"
  else
    ok "$label: git receives no mutating call"
  fi
}

# Run one printed command line with cargo and git replaced by recorders, to
# prove the quoting evaluates back to the exact paths.
eval_command() {
  (
    # shellcheck disable=SC2317,SC2329  # called through eval below
    cargo() { printf 'cargo %s\n' "$*" >> "$eval_log"; }
    # shellcheck disable=SC2317,SC2329  # called through eval below
    git() { printf 'git %s\n' "$*" >> "$eval_log"; }
    eval "$1"
  )
}

assert_eval_line() {
  local actual
  actual="$(sed -n "$2p" "$eval_log")"
  if [ "$actual" = "$3" ]; then
    ok "$1"
  else
    bad "$1" "eval log line $2 is '$actual', expected '$3'"
  fi
}

tsv_field() {
  printf '%s\n' "$out" | awk -F'\t' -v p="$1" -v i="$2" '$1 == p { print $i; exit }'
}

expect_tsv_field() {
  local actual
  actual="$(tsv_field "$2" "$3")"
  if [ "$actual" = "$4" ]; then
    ok "$1"
  else
    bad "$1" "tsv field $3 for $2 is '$actual', expected '$4'"
  fi
}

expect_tsv_kb_between() {
  local actual
  actual="$(tsv_field "$2" 7)"
  case "$actual" in
    ''|*[!0-9]*) bad "$1" "target_kb is not a number: $actual"; return ;;
  esac
  if [ "$actual" -ge "$3" ] && [ "$actual" -le "$4" ]; then
    ok "$1"
  else
    bad "$1" "target_kb is $actual, expected between $3 and $4"
  fi
}

# Link only the named commands into a fresh directory, following
# scripts/tests/test_dependabot_red_prs.sh, so one tool can be hidden.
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

printf '== single mode: merged pull request ==\n'

run_frozen "merged" --worktree "$root/wt-merged"
expect_status "merged: exits 0" 0
expect_line "merged: header line" "worktree: $root/wt-merged"
expect_line "merged: branch" "  branch:        branch-merged"
expect_line "merged: repo from the origin remote" "  repo:          example-org/example-repo"
expect_line "merged: pull request row" "  pull request:  #42 MERGED https://example.com/pulls/42"
expect_out_regex "merged: target size is human readable" '^  target size:   1\.[0-9] MB$'
expect_line "merged: ready state" "  state:         ready for cleanup"
expect_line "merged: cargo command inside the worktree" "    ( cd '$root/wt-merged' && cargo clean )"
expect_line "merged: remove command from the parent clone" "    git -C '$root/clone' worktree remove '$root/wt-merged'"
expect_no_line "merged: no not-ready line" "not ready"
expect_empty_err "merged: clean run prints no stderr"
expect_gh_calls "merged: one gh call" 1
expect_gh_readonly "merged: gh only lists pull requests"
expect_gh_line "merged: gh receives the exact read-only argv" \
  "pr list --repo example-org/example-repo --head branch-merged --state all --limit 100 --json number,state,isDraft,url,headRefOid"

: > "$eval_log"
eval_command "$(printf '%s\n' "$out" | grep -F "( cd " | sed 's/^ *//')"
eval_command "$(printf '%s\n' "$out" | grep -F "worktree remove" | sed 's/^ *//')"
assert_eval_line "merged: the printed cargo line evaluates as printed" 1 "cargo clean"
assert_eval_line "merged: the printed remove line evaluates to the exact paths" \
  2 "git -C $root/clone worktree remove $root/wt-merged"

run_check --worktree "$root/wt-merged" --format tsv
expect_status "merged tsv: exits 0" 0
expect_line_count "merged tsv: one row and no total line" 1
expect_tsv_field "merged tsv: path" "$root/wt-merged" 1 "$root/wt-merged"
expect_tsv_field "merged tsv: branch" "$root/wt-merged" 2 "branch-merged"
expect_tsv_field "merged tsv: repo" "$root/wt-merged" 3 "example-org/example-repo"
expect_tsv_field "merged tsv: pull request" "$root/wt-merged" 4 "#42 MERGED https://example.com/pulls/42"
expect_tsv_field "merged tsv: ready state" "$root/wt-merged" 5 "ready"
expect_tsv_field "merged tsv: reason is a dash" "$root/wt-merged" 6 "-"
expect_tsv_kb_between "merged tsv: target kb is about one mebibyte" "$root/wt-merged" 1024 2047
expect_tsv_field "merged tsv: cargo command" "$root/wt-merged" 8 "( cd '$root/wt-merged' && cargo clean )"
expect_tsv_field "merged tsv: remove command" "$root/wt-merged" 9 "git -C '$root/clone' worktree remove '$root/wt-merged'"

printf '== single mode: closed pull request ==\n'

run_frozen "closed" --worktree "$root/wt-closed"
expect_status "closed: exits 0" 0
expect_line "closed: pull request row" "  pull request:  #43 CLOSED https://example.com/pulls/43"
expect_line "closed: ready state" "  state:         ready for cleanup"
expect_line "closed: target size is none" "  target size:   none"
expect_line "closed: remove command" "    git -C '$root/clone' worktree remove '$root/wt-closed'"
expect_no_line "closed: no not-ready line" "not ready"
expect_gh_calls "closed: one gh call" 1

printf '== single mode: the parent clone itself ==\n'

run_frozen "single main tree" --worktree "$root/clone"
expect_status "single main tree: exits 0" 0
expect_line "single main tree: branch is reported" "  branch:        main"
expect_line "single main tree: reason" "  state:         not ready: main working tree"
expect_no_line "single main tree: no commands" "( cd "
expect_gh_calls "single main tree: no gh call" 0

printf '== single mode: not ready reasons ==\n'

run_frozen "open pr" --worktree "$root/wt-open"
expect_status "open: exits 0" 0
expect_line "open: pull request row" "  pull request:  #7 OPEN https://example.com/pulls/7"
expect_line "open: reason" "  state:         not ready: open pull request"
expect_no_line "open: no cargo command" "( cd "
expect_no_line "open: no remove command" "worktree remove"
expect_gh_calls "open: one gh call" 1

run_frozen "draft pr" --worktree "$root/wt-draft"
expect_status "draft: exits 0" 0
expect_line "draft: pull request row" "  pull request:  #8 OPEN https://example.com/pulls/8"
expect_line "draft: reason" "  state:         not ready: draft pull request"
expect_no_line "draft: no cargo command" "( cd "

run_frozen "no pr" --worktree "$root/wt-nopr"
expect_status "nopr: exits 0" 0
expect_line "nopr: reason" "  state:         not ready: no pull request"
expect_no_line "nopr: no pull request row" "pull request:"
expect_no_line "nopr: no cargo command" "( cd "
expect_gh_calls "nopr: one gh call" 1

run_frozen "dirty tree" --worktree "$root/wt-dirty"
expect_status "dirty: exits 0" 0
expect_line "dirty: reason" "  state:         not ready: dirty tree"
expect_no_line "dirty: no cargo command" "( cd "
expect_no_line "dirty: no remove command" "worktree remove"
expect_gh_calls "dirty: no gh call" 0

run_frozen "head differs from pull request" --worktree "$root/wt-unpushed"
expect_status "unpushed: exits 0" 0
expect_line "unpushed: pull request row" "  pull request:  #46 MERGED https://example.com/pulls/46"
expect_line "unpushed: reason" "  state:         not ready: head differs from pull request"
expect_no_line "unpushed: no cargo command" "( cd "
expect_gh_calls "unpushed: one gh call" 1

# squashed: the branch was merged and deleted on the remote, so its commit sits
# on no remote-tracking ref, but HEAD is exactly the head the pull request
# recorded. That is pushed work, so the worktree is ready. A second commit on
# top of that head is not.
squashed_wt="$work_tmp/wt-squashed"
git -C "$clone3" worktree add -b branch-squashed "$squashed_wt" >/dev/null 2>&1
commit_file "$squashed_wt" "src/lib.rs" "pub fn q() {}"
squashed_head="$(git -C "$squashed_wt" rev-parse HEAD)"
cat > "$pr_dir/branch-squashed.json" <<EOT
[{"number":51,"state":"MERGED","isDraft":false,"url":"https://example.com/pulls/51","headRefOid":"$squashed_head"}]
EOT
run_frozen "squashed and deleted" --worktree "$squashed_wt" --repo example-org/example-repo
expect_status "squashed: exits 0" 0
expect_line "squashed: ready when HEAD is the recorded pull request head" "  state:         ready for cleanup"
expect_line "squashed: remove command" "    git -C '$clone3' worktree remove '$squashed_wt'"
commit_file "$squashed_wt" "src/lib.rs" "pub fn q2() {}"
run_frozen "squashed plus a new commit" --worktree "$squashed_wt" --repo example-org/example-repo
expect_status "squashed extra: exits 0" 0
expect_line "squashed extra: not ready" "  state:         not ready: head differs from pull request"
expect_no_line "squashed extra: no cargo command" "( cd "

# multi: an open pull request and an older merged one share a branch name.
multi_wt="$work_tmp/wt-multi"
git -C "$clone3" worktree add -b branch-multi "$multi_wt" >/dev/null 2>&1
commit_file "$multi_wt" "src/lib.rs" "pub fn m() {}"
multi_head="$(git -C "$multi_wt" rev-parse HEAD)"
cat > "$pr_dir/branch-multi.json" <<EOT
[{"number":60,"state":"MERGED","isDraft":false,"url":"https://example.com/pulls/60","headRefOid":"$multi_head"},{"number":61,"state":"OPEN","isDraft":false,"url":"https://example.com/pulls/61","headRefOid":"$multi_head"}]
EOT
run_frozen "open and merged pull requests" --worktree "$multi_wt" --repo example-org/example-repo
expect_status "multi: exits 0" 0
expect_line "multi: the open pull request wins" "  state:         not ready: open pull request"
expect_no_line "multi: no cargo command" "( cd "

# reused: a merged pull request recorded an older head; the branch moved on and
# the new commit is pushed.
reused_wt="$work_tmp/wt-reused"
git -C "$clone3" worktree add -b branch-reused "$reused_wt" >/dev/null 2>&1
commit_file "$reused_wt" "src/lib.rs" "pub fn r1() {}"
reused_old="$(git -C "$reused_wt" rev-parse HEAD)"
commit_file "$reused_wt" "src/lib.rs" "pub fn r2() {}"
git -C "$clone3" push -q backup "refs/heads/branch-reused:refs/heads/branch-reused"
cat > "$pr_dir/branch-reused.json" <<EOT
[{"number":62,"state":"MERGED","isDraft":false,"url":"https://example.com/pulls/62","headRefOid":"$reused_old"}]
EOT
run_frozen "reused branch name" --worktree "$reused_wt" --repo example-org/example-repo
expect_status "reused: exits 0" 0
expect_line "reused: not ready" "  state:         not ready: head differs from pull request"
expect_no_line "reused: no cargo command" "( cd "

# newest: an older terminal pull request matches HEAD but a newer one does not.
newest_wt="$work_tmp/wt-newest"
git -C "$clone3" worktree add -b branch-newest "$newest_wt" >/dev/null 2>&1
commit_file "$newest_wt" "src/lib.rs" "pub fn n() {}"
newest_head="$(git -C "$newest_wt" rev-parse HEAD)"
cat > "$pr_dir/branch-newest.json" <<EOT
[{"number":71,"state":"CLOSED","isDraft":false,"url":"https://example.com/pulls/71","headRefOid":"0000000000000000000000000000000000000071"},{"number":70,"state":"MERGED","isDraft":false,"url":"https://example.com/pulls/70","headRefOid":"$newest_head"}]
EOT
run_frozen "newest terminal pull request mismatches" --worktree "$newest_wt" --repo example-org/example-repo
expect_status "newest: exits 0" 0
expect_line "newest: names the newest pull request" "  pull request:  #71 CLOSED https://example.com/pulls/71"
expect_line "newest: not ready" "  state:         not ready: head differs from pull request"
expect_no_line "newest: no cargo command" "( cd "

# truncated: a full page of pull requests might hide an open one, so fail closed.
trunc_wt="$work_tmp/wt-trunc"
git -C "$clone3" worktree add -b branch-trunc "$trunc_wt" >/dev/null 2>&1
commit_file "$trunc_wt" "src/lib.rs" "pub fn t() {}"
trunc_head="$(git -C "$trunc_wt" rev-parse HEAD)"
{
  printf '['
  i=1
  while [ "$i" -le 100 ]; do
    [ "$i" -gt 1 ] && printf ','
    printf '{"number":%d,"state":"MERGED","isDraft":false,"url":"https://example.com/pulls/%d","headRefOid":"%s"}' "$i" "$i" "$trunc_head"
    i=$((i + 1))
  done
  printf ']\n'
} > "$pr_dir/branch-trunc.json"
run_frozen "a full page of pull requests" --worktree "$trunc_wt" --repo example-org/example-repo
expect_status "truncated: exits 0" 0
expect_line "truncated: fails closed" "  state:         not ready: gh failure"
expect_no_line "truncated: no cargo command" "( cd "

# dirty submodule: configuration that ignores submodule changes must not hide work.
sub_src="$work_tmp/sub-src"
git_init "$sub_src"
commit_file "$sub_src" "lib.txt" "submodule content"
sub_wt="$work_tmp/wt-sub"
git -C "$clone3" worktree add -b branch-sub "$sub_wt" >/dev/null 2>&1
git -C "$sub_wt" -c protocol.file.allow=always submodule add -q "$sub_src" vendor/sub >/dev/null 2>&1
git -C "$sub_wt" commit -q -m "add submodule" >/dev/null 2>&1
cat > "$pr_dir/branch-sub.json" <<EOT
[{"number":64,"state":"MERGED","isDraft":false,"url":"https://example.com/pulls/64","headRefOid":"$(git -C "$sub_wt" rev-parse HEAD)"}]
EOT
git -C "$sub_wt" config diff.ignoreSubmodules all
printf 'changed\n' >> "$sub_wt/vendor/sub/lib.txt"
run_frozen "dirty submodule" --worktree "$sub_wt" --repo example-org/example-repo
expect_status "submodule: exits 0" 0
expect_line "submodule: work inside it keeps the worktree not ready" "  state:         not ready: dirty tree"
expect_no_line "submodule: no cargo command" "( cd "

# hidden untracked: configuration hides untracked files from plain status.
hidden_wt="$work_tmp/wt-hidden"
git -C "$clone3" worktree add -b branch-hidden "$hidden_wt" >/dev/null 2>&1
commit_file "$hidden_wt" "src/lib.rs" "pub fn u() {}"
cat > "$pr_dir/branch-hidden.json" <<EOT
[{"number":63,"state":"MERGED","isDraft":false,"url":"https://example.com/pulls/63","headRefOid":"$(git -C "$hidden_wt" rev-parse HEAD)"}]
EOT
git -C "$clone3" config status.showUntrackedFiles no
printf 'scratch\n' > "$hidden_wt/untracked.txt"
run_frozen "hidden untracked file" --worktree "$hidden_wt" --repo example-org/example-repo
expect_status "hidden: exits 0" 0
expect_line "hidden: untracked work still makes it dirty" "  state:         not ready: dirty tree"
git -C "$clone3" config --unset status.showUntrackedFiles
rm -f "$hidden_wt/untracked.txt"

# a main clone whose path contains a worktrees directory is still a main tree.
mkdir -p "$work_tmp/worktrees"
nested_clone="$work_tmp/worktrees/clone"
git_init "$nested_clone"
commit_file "$nested_clone" "README.md" "fixture clone under a worktrees directory"
run_frozen "main clone under a worktrees directory" --worktree "$nested_clone" --repo example-org/example-repo
expect_status "nested main: exits 0" 0
expect_line "nested main: reported as the main working tree" "  state:         not ready: main working tree"
expect_no_line "nested main: no remove command" "worktree remove"

# non-GitHub origins are never looked up on the default host.
run_frozen "unusable origin host" --worktree "$badorigin_wt"
expect_line "host: non-GitHub origin is unusable" "  state:         not ready: unusable origin remote"
expect_gh_calls "host: no gh call" 0

run_frozen "detached head" --worktree "$root/wt-detached"
expect_status "detached: exits 0" 0
expect_line "detached: branch is a dash" "  branch:        -"
expect_line "detached: reason" "  state:         not ready: detached head"
expect_no_line "detached: no cargo command" "( cd "
expect_gh_calls "detached: no gh call" 0

printf '== gh failure and the repo override ==\n'

gh_fail=1
run_frozen "gh failure" --worktree "$root/wt-merged"
gh_fail=0
expect_status "gh failure: still exits 0" 0
expect_line "gh failure: reason" "  state:         not ready: gh failure"
expect_err "gh failure: names the repository on stderr" "gh failed for example-org/example-repo"
expect_no_line "gh failure: gh noise stays off stdout" "boom"
expect_no_line "gh failure: no cargo command" "( cd "
expect_gh_calls "gh failure: one gh attempt" 1

run_frozen "no origin remote" --worktree "$noorigin_wt"
expect_status "no origin: exits 0" 0
expect_line "no origin: reason" "  state:         not ready: no origin remote"
expect_no_line "no origin: no cargo command" "( cd "
expect_gh_calls "no origin: no gh call" 0

run_frozen "repo override" --worktree "$noorigin_wt" --repo example-org/example-repo
expect_status "override: exits 0" 0
expect_line "override: repo line shows the override" "  repo:          example-org/example-repo"
expect_line "override: pull request row" "  pull request:  #50 MERGED https://example.com/pulls/50"
expect_line "override: ready state" "  state:         ready for cleanup"
expect_line "override: remove command names clone3" \
  "    git -C '$clone3' worktree remove '$noorigin_wt'"
expect_gh_has "override: gh uses the override repo" "--repo example-org/example-repo "
expect_gh_has "override: gh still filters the branch" "--head branch-solo "

run_frozen "unusable origin" --worktree "$badorigin_wt"
expect_status "unusable origin: exits 0" 0
expect_line "unusable origin: reason" "  state:         not ready: unusable origin remote"
expect_no_line "unusable origin: no cargo command" "( cd "
expect_gh_calls "unusable origin: no gh call" 0

printf '== paths with a space and a single quote ==\n'

run_frozen "quoted path" --worktree "$quote_wt"
expect_status "quote: exits 0" 0
expect_line "quote: ready state" "  state:         ready for cleanup"
expect_line "quote: pull request row" "  pull request:  #45 MERGED https://example.com/pulls/45"
: > "$eval_log"
eval_command "$(printf '%s\n' "$out" | grep -F "( cd '$root/wt space " | sed 's/^ *//')"
eval_command "$(printf '%s\n' "$out" | grep -F "worktree remove '$root/wt space " | sed 's/^ *//')"
assert_eval_line "quote: the cargo line cds into the exact path" 1 "cargo clean"
assert_eval_line "quote: the remove line evaluates to the exact paths" \
  2 "git -C $root/clone worktree remove $root/wt space 'quote"

printf '== list mode ==\n'

run_frozen "list mode" --root "$root"
expect_status "list: exits 0" 0
expect_line "list: header names the root" "worktrees under $root"
expect_line "list: found and ready counts" "found 10 worktrees, 3 ready for cleanup"
expect_out_regex "list: reclaimable total" \
  '^reclaimable target size \(ready worktrees\): 1\.[0-9] MB$'
expect_line "list: main tree reason" "  state:         not ready: main working tree"
expect_line "list: merged ready row" "  state:         ready for cleanup"
expect_contains "list: open reason" "not ready: open pull request"
expect_contains "list: draft reason" "not ready: draft pull request"
expect_contains "list: nopr reason" "not ready: no pull request"
expect_contains "list: dirty reason" "not ready: dirty tree"
expect_contains "list: unpushed reason" "not ready: head differs from pull request"
expect_contains "list: detached reason" "not ready: detached head"
expect_line "list: rows are numbered from the parent clone" "1. $root/clone"
expect_gh_calls "list: one gh call per checked branch" 7
expect_gh_readonly "list: gh only lists pull requests"
expect_gh_has "list: merged branch checked" "--head branch-merged "
expect_gh_has "list: closed branch checked" "--head branch-closed "
expect_gh_has "list: open branch checked" "--head branch-open "
expect_gh_has "list: draft branch checked" "--head branch-draft "
expect_gh_has "list: nopr branch checked" "--head branch-nopr "
expect_gh_has "list: unpushed branch checked" "--head branch-unpushed "
expect_gh_has "list: quote branch checked" "--head branch-quote "
expect_gh_never "list: dirty branch skips gh" "--head branch-dirty "

: > "$eval_log"
eval_command "$(printf '%s\n' "$out" | grep -F "( cd '$root/wt space " | sed 's/^ *//')"
eval_command "$(printf '%s\n' "$out" | grep -F "worktree remove '$root/wt space " | sed 's/^ *//')"
assert_eval_line "list: the quote row commands evaluate to the exact path" 1 "cargo clean"
assert_eval_line "list: the quote row remove evaluates to the exact paths" \
  2 "git -C $root/clone worktree remove $root/wt space 'quote"

run_frozen "list tsv" --root "$root" --format tsv
expect_status "list tsv: exits 0" 0
expect_line_count "list tsv: ten rows plus one total line" 11
expect_tsv_field "list tsv: merged ready" "$root/wt-merged" 5 "ready"
expect_tsv_field "list tsv: closed ready" "$root/wt-closed" 5 "ready"
expect_tsv_field "list tsv: quote ready" "$quote_wt" 5 "ready"
expect_tsv_field "list tsv: closed has no target" "$root/wt-closed" 7 "0"
expect_tsv_field "list tsv: open reason" "$root/wt-open" 6 "open pull request"
expect_tsv_field "list tsv: draft reason" "$root/wt-draft" 6 "draft pull request"
expect_tsv_field "list tsv: nopr reason" "$root/wt-nopr" 6 "no pull request"
expect_tsv_field "list tsv: dirty reason" "$root/wt-dirty" 6 "dirty tree"
expect_tsv_field "list tsv: unpushed reason" "$root/wt-unpushed" 6 "head differs from pull request"
expect_tsv_field "list tsv: detached reason" "$root/wt-detached" 6 "detached head"
expect_tsv_field "list tsv: main tree reason" "$root/clone" 6 "main working tree"
expect_tsv_field "list tsv: detached has no repo" "$root/wt-detached" 3 "-"
expect_tsv_field "list tsv: dirty row has no cargo command" "$root/wt-dirty" 8 ""
expect_tsv_field "list tsv: open row has no remove command" "$root/wt-open" 9 ""

total_found="$(printf '%s\n' "$out" | awk -F'\t' '$1 == "total" { print $2; exit }')"
total_ready="$(printf '%s\n' "$out" | awk -F'\t' '$1 == "total" { print $3; exit }')"
total_kb="$(printf '%s\n' "$out" | awk -F'\t' '$1 == "total" { print $4; exit }')"
if [ "$total_found" = "10" ] && [ "$total_ready" = "3" ]; then
  ok "list tsv: total counts found and ready"
else
  bad "list tsv: total counts found and ready" "found $total_found ready $total_ready"
fi
merged_kb="$(tsv_field "$root/wt-merged" 7)"
if [ "$total_kb" = "$merged_kb" ]; then
  ok "list tsv: the reclaimable total is the ready target sum"
else
  bad "list tsv: the reclaimable total is the ready target sum" \
    "total $total_kb, merged row $merged_kb"
fi

printf '== empty root ==\n'

empty_root="$work_tmp/empty-root"
mkdir -p "$empty_root"
run_frozen "empty root" --root "$empty_root"
expect_status "empty root: exits 0" 0
expect_line "empty root: zero found" "found 0 worktrees, 0 ready for cleanup"
expect_line "empty root: zero reclaimable" "reclaimable target size (ready worktrees): 0 KB"
expect_gh_calls "empty root: no gh call" 0

printf '== usage errors ==\n'

run_check
expect_status "usage: no mode exits 2" 2
expect_err "usage: no mode names the rule" "one of --worktree or --root is required"
expect_gh_calls "usage: no mode never calls gh" 0

run_check --worktree "$root/wt-merged" --root "$root"
expect_status "usage: both modes exit 2" 2
expect_err "usage: both modes are named" "--worktree and --root cannot be combined"

run_check --root "$work_tmp/no-such-root"
expect_status "usage: missing root exits 2" 2
expect_err "usage: missing root is named" "root directory not found"

run_check --worktree "$work_tmp/no-such-worktree"
expect_status "usage: missing worktree exits 2" 2
expect_err "usage: missing worktree is named" "worktree directory not found"

run_check --worktree "$work_tmp"
expect_status "usage: a plain directory exits 2" 2
expect_err "usage: a plain directory is named" "not a git work tree"

run_check --worktree "$root/wt-merged" --format yaml
expect_status "usage: bad format exits 2" 2
expect_err "usage: bad format names the rule" "--format must be table or tsv: yaml"

run_check --worktree "$root/wt-merged" --repo not-a-slug
expect_status "usage: bad repo exits 2" 2
expect_err "usage: bad repo names the shape" "--repo must be owner/repo"

run_check --repo example-org/example-repo
expect_status "usage: repo alone exits 2" 2
expect_err "usage: repo alone names the rule" "one of --worktree or --root is required"

run_check --bogus
expect_status "usage: unknown argument exits 2" 2
expect_err "usage: unknown argument is named" "unknown argument: --bogus"

run_check --worktree
expect_status "usage: a missing value exits 2" 2
expect_err "usage: a missing value is named" "--worktree needs a path"

run_check --root
expect_status "usage: a missing root value exits 2" 2
expect_err "usage: a missing root value is named" "--root needs a directory"

printf '== help ==\n'

run_check --help
expect_status "help: exits 0" 0
expect_contains "help: prints usage" "Usage: scripts/worktree-cleanup-report.sh"
expect_contains "help: names both modes" "--root DIR"
expect_contains "help: states print-only" "print-only by design"
expect_contains "help: names what it never runs" "It never runs rm, cargo clean, git"
expect_contains "help: states no deleting flag" "There is no flag that deletes."
expect_contains "help: states the launcher contract" "exits 0 even when gh is missing"
expect_gh_calls "help: never calls gh" 0
expect_git_calls "help: never calls git" 0

printf '== missing tools ==\n'

make_tool_path "$work_tmp/no-git" bash sh cat dirname du find jq sort
check_path="$work_tmp/no-git"
run_check --worktree "$root/wt-merged"
expect_status "tools: missing git exits 2" 2
expect_err "tools: missing git is named" "git is required"
expect_gh_calls "tools: missing git never calls gh" 0

make_tool_path "$work_tmp/no-jq" bash sh cat dirname du find git sort
ln -s "$fake_bin/gh" "$work_tmp/no-jq/gh"
check_path="$work_tmp/no-jq"
run_check --worktree "$root/wt-merged"
expect_status "tools: missing jq exits 2" 2
expect_err "tools: missing jq is named" "jq is required"
expect_gh_calls "tools: missing jq never calls gh" 0

make_tool_path "$work_tmp/no-gh" bash sh cat dirname du find git jq sort
check_path="$work_tmp/no-gh"
run_check --worktree "$root/wt-merged"
expect_status "tools: missing gh still reports" 0
expect_contains "tools: missing gh gives the reason" "not ready: gh unavailable"
expect_no_line "tools: missing gh prints no commands" "( cd "
expect_err "tools: missing gh notes it once on stderr" "gh is unavailable on PATH"

run_check --root "$root"
expect_status "tools: missing gh keeps list mode at 0" 0
expect_contains "tools: list mode marks gh unavailable" "not ready: gh unavailable"
expect_line "tools: list mode without gh finds all rows" "found 10 worktrees, 0 ready for cleanup"
expect_no_line "tools: list mode without gh prints no commands" "worktree remove"

check_path="$fake_bin:$PATH"

printf '== the script source stays print-only ==\n'

patterns=(
  '^[[:space:]]*rm([[:space:]]|$)'
  '^[[:space:]]*cargo([[:space:]]|$)'
  '^[[:space:]]*git[[:space:]]'
  'mktemp'
  '(^|[^[:alpha:]])rm[[:space:]]+-[rf]'
)
for pattern in "${patterns[@]+"${patterns[@]}"}"; do
  if grep -Eq -- "$pattern" "$check"; then
    bad "source: forbidden form absent: $pattern" "matched in the script"
  else
    ok "source: forbidden form absent: $pattern"
  fi
done

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
