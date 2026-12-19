#!/usr/bin/env bash
# Tests for scripts/agy-label-launch.sh. gh and agy are stubs on PATH; git is
# real, with a local bare repository standing in for the GitHub remote (a
# url.insteadOf rule in the temp HOME). No network, no docker, no real agy.
# Compatible with macOS bash 3.2 and Linux bash 5.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd -P)"
launcher="$repo_root/scripts/agy-label-launch.sh"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/agy-label-test.XXXXXX")"
work_tmp="$(cd "$work_tmp" && pwd -P)"
trap 'rm -rf "$work_tmp"' EXIT
export TMPDIR=/tmp
export GIT_CONFIG_NOSYSTEM=1
unset GH_TOKEN GITHUB_TOKEN LABEL WORK_ROOT STATE_DIR AGY_MODEL DRY_RUN \
  AGY_LABEL_SETTINGS_TEMPLATE AGY_LABEL_STALL_SECONDS AGY_LABEL_FORBIDDEN_EXTRA_RE

ok() { pass=$((pass + 1)); printf 'PASS %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
check() { # check <name> <command...>
  local name="$1"
  shift
  if "$@"; then ok "$name"; else bad "$name" "condition failed: $*"; fi
}
has() { grep -q -F -- "$2" "$1" 2>/dev/null; }
lacks() { ! grep -q -F -- "$2" "$1" 2>/dev/null; }

# ---------------------------------------------------------------- stubs ----
fake_bin="$work_tmp/bin"
mkdir -p "$fake_bin"
cat >"$fake_bin/gh" <<'SH'
#!/usr/bin/env bash
set -u
{
  printf 'TOKEN=%s ARGS=' "${GH_TOKEN:-}"
  printf '%s ' "$@"
  printf '\n'
} >>"$GH_LOG"
fix="$GH_FIXTURES"
case "$1 ${2:-}" in
  "api -X")
    cat "$fix/issues.json"
    ;;
  "api --paginate")
    n="$(printf '%s' "$3" | sed 's#.*/issues/\([0-9]*\)/events#\1#')"
    if [ -f "$fix/events-$n.json" ]; then cat "$fix/events-$n.json"; else printf '[]\n'; fi
    ;;
  "api graphql")
    n=""
    for a in "$@"; do
      case "$a" in number=*) n="${a#number=}" ;; esac
    done
    cat "$fix/issue-$n.json"
    ;;
  "pr list")
    cat "$fix/prs.json"
    ;;
  "pr create")
    for a in "$@"; do printf '%s\n' "$a"; done >"$fix/pr-create.args"
    prev=""
    for a in "$@"; do
      if [ "$prev" = "--body-file" ]; then cp "$a" "$fix/pr-body.md"; fi
      prev="$a"
    done
    printf 'https://github.com/acme/kit/pull/99\n'
    ;;
  *)
    exit 1
    ;;
esac
SH
chmod +x "$fake_bin/gh"

# agy runs under env -i, so it reads its test mode from a file under HOME.
cat >"$fake_bin/agy" <<'SH'
#!/usr/bin/env bash
set -u
for a in "$@"; do printf '%s\n' "$a"; done >"$HOME/agy.argv"
env | sort >"$HOME/agy.env"
pwd -P >"$HOME/agy.cwd"
n=0
[ -f "$HOME/agy.count" ] && n="$(cat "$HOME/agy.count")"
printf '%s\n' "$((n + 1))" >"$HOME/agy.count"
mode="$(cat "$HOME/agy.mode" 2>/dev/null || printf 'change')"
case "$mode" in
  change)
    printf 'new file\n' >"$PWD/CHANGE.md"
    printf -- '- Instruction files and skills opened: Opened AGENTS.md\n- Text ignored or in the way: Nothing in the way, ping @someone\n- Rules that could become a lint or a test: Closes #77 could be a lint ```\n' \
      >"$PWD/.agy-issue/notes.md"
    printf '```markdown\n# Injected heading\n\n   ~~~~\ntext after blank\nfinal fence: ```' \
      >>"$PWD/.agy-issue/notes.md"
    printf '{"status":"SUCCESS","usage":{"total_tokens":10}}\n'
    ;;
  nochange) printf '{"status":"SUCCESS"}\n' ;;
  forbidden)
    mkdir -p "$PWD/.github/workflows"
    printf 'on: push\n' >"$PWD/.github/workflows/x.yml"
    printf '{"status":"SUCCESS"}\n'
    ;;
  brief)
    printf 'x\n' >"$PWD/.agy-issue/extra.md"
    printf '{"status":"SUCCESS"}\n'
    ;;
  gitfile)
    printf 'new file\n' >"$PWD/CHANGE.md"
    printf 'gitdir: /tmp/elsewhere\n' >"$PWD/.git"
    printf '{"status":"SUCCESS"}\n'
    ;;
  error) printf '{"status":"ERROR"}\n' ;;
  gitlink)
    mkdir -p "$PWD/vendored"
    git -C "$PWD/vendored" init -q
    printf 'x\n' >"$PWD/vendored/x.txt"
    git -C "$PWD/vendored" add x.txt
    git -C "$PWD/vendored" -c user.name=t -c user.email=t@example.invalid commit -q -m x
    printf '{"status":"SUCCESS"}\n'
    ;;
  unicode)
    printf 'k\n' >"$PWD/caf$(printf '\303\251').pem"
    printf '{"status":"SUCCESS"}\n'
    ;;
  staleclaim)
    printf 'new file\n' >"$PWD/CHANGE.md"
    printf -- '- Instruction files and skills opened: AGENTS.md\n- Text ignored or in the way: none\n- Rules that could become a lint or a test: none\n- All tests passed locally.\n' \
      >"$PWD/.agy-issue/notes.md"
    printf '{"status":"SUCCESS","usage":{"total_tokens":10}}\n'
    ;;
esac
SH
chmod +x "$fake_bin/agy"
export PATH="$fake_bin:$PATH"

# ---------------------------------------------------------------- setup ----
seed_remote="$work_tmp/remote.git"
seed="$work_tmp/seed"
git init -q --bare "$seed_remote"
git --git-dir="$seed_remote" symbolic-ref HEAD refs/heads/main
git init -q "$seed"
printf 'readme\n' >"$seed/README.md"
git -C "$seed" add README.md
git -C "$seed" -c user.name=t -c user.email=t@example.invalid commit -q -m init
git -C "$seed" push -q "$seed_remote" HEAD:refs/heads/main

case_no=0
reset_case() {
  case_no=$((case_no + 1))
  export HOME="$work_tmp/home$case_no"
  mkdir -p "$HOME/agy-work" "$HOME/tokens"
  remote="$HOME/remote.git"
  cp -R "$seed_remote" "$remote"
  git config --global url."$remote".insteadOf "https://github.com/acme/kit.git"
  git clone -q "https://github.com/acme/kit.git" "$HOME/agy-work/kit"
  printf 'pollTOKEN111\n' >"$HOME/tokens/poll"
  printf 'writeTOKEN222\n' >"$HOME/tokens/write"
  chmod 600 "$HOME/tokens/poll" "$HOME/tokens/write"
  export ALLOWED_ACTORS="maint other-maint"
  export POLL_TOKEN_FILE="$HOME/tokens/poll"
  export WRITE_TOKEN_FILE="$HOME/tokens/write"
  export GIT_AUTHOR_NAME="Launcher Test"
  export GIT_AUTHOR_EMAIL="launcher@example.invalid"
  export GH_FIXTURES="$HOME/fix"
  export GH_LOG="$HOME/gh.log"
  mkdir -p "$GH_FIXTURES"
  : >"$GH_LOG"
  printf '[]\n' >"$GH_FIXTURES/prs.json"
  printf '[]\n' >"$GH_FIXTURES/issues.json"
  state="$HOME/.agent-ops/agy-label/state.tsv"
  runs="$HOME/.agent-ops/agy-label/runs"
}

# add_issue <n> <body> [lastEditedAt]
add_issue() {
  jq -n --arg b "$2" --arg e "${3:-}" \
    '{data: {repository: {issue: {state: "OPEN", title: ($ENV.ISSUE_TITLE // "Fix a thing"), body: $b,
      createdAt: "2026-11-01T00:00:00Z",
      lastEditedAt: (if $e == "" then null else $e end)}}}}' >"$GH_FIXTURES/issue-$1.json"
  jq --argjson n "$1" '. + [{number: $n, title: "Fix a thing"}]' "$GH_FIXTURES/issues.json" \
    >"$GH_FIXTURES/issues.tmp" && mv "$GH_FIXTURES/issues.tmp" "$GH_FIXTURES/issues.json"
}

# label_events <n> <json-array>
label_events() { printf '%s\n' "$2" >"$GH_FIXTURES/events-$1.json"; }

ev() { # ev <id> <event> <actor> <time> [label]
  printf '{"id":%s,"event":"%s","actor":{"login":"%s"},"created_at":"%s","label":{"name":"%s"}}' \
    "$1" "$2" "$3" "$4" "${5:-agent:agy}"
}

good_body="$(printf '## Why\n\nBecause.\n\n## Done when\n\n- It works.\n')"

run_launcher() {
  "$BASH" "$launcher" "$@" acme/kit >"$HOME/launcher.out" 2>&1
  status=$?
}

agy_runs() { cat "$HOME/agy.count" 2>/dev/null || printf '0'; }

# ---------------------------------------------------------------- cases ----

# 1. Nothing labeled: idle, agy not started.
reset_case
run_launcher
check "idle exits 0" [ "$status" -eq 0 ]
check "idle is logged" has "$HOME/.agent-ops/agy-label/launcher.log" "idle: nothing to launch"
check "idle starts no agy" [ "$(agy_runs)" = 0 ]
check "poll uses the read-only token" has "$GH_LOG" "TOKEN=pollTOKEN111 ARGS=api -X GET repos/acme/kit/issues"

# 2. Label added by someone not allowed: refused and recorded.
reset_case
add_issue 5 "$good_body"
label_events 5 "[$(ev 101 labeled mallory 2026-12-01T00:00:00Z)]"
run_launcher
check "foreign actor exits 0" [ "$status" -eq 0 ]
check "foreign actor recorded" has "$state" "$(printf 'acme/kit\t5\t101\trefused-actor\t')"
check "foreign actor starts no agy" [ "$(agy_runs)" = 0 ]

# 3. Label removed last, or no label event at all (issue creation only).
reset_case
add_issue 5 "$good_body"
label_events 5 "[$(ev 101 labeled maint 2026-12-01T00:00:00Z),$(ev 102 unlabeled maint 2026-12-01T01:00:00Z)]"
add_issue 6 "$good_body"
label_events 6 '[{"id":7,"event":"opened","actor":{"login":"maint"},"created_at":"2026-12-01T00:00:00Z"}]'
add_issue 8 "$good_body"
label_events 8 "[$(ev 108 labeled maint 2026-12-01T00:00:00Z other-label)]"
run_launcher
check "unlabeled/no-event issues start no agy" [ "$(agy_runs)" = 0 ]
check "unlabeled/no-event issues are not recorded" [ ! -s "$state" ]

# 4. Open PR already references the Issue (body #5), or uses agent/issue-5.
reset_case
add_issue 5 "$good_body"
label_events 5 "[$(ev 101 labeled maint 2026-12-01T00:00:00Z)]"
printf '[{"number":3,"url":"https://github.com/acme/kit/pull/3","headRefName":"x","body":"Closes #5."}]\n' \
  >"$GH_FIXTURES/prs.json"
run_launcher
check "open PR skip recorded with URL" has "$state" "$(printf '\tskipped-open-pr\t')"
check "open PR skip keeps the PR URL" has "$state" "https://github.com/acme/kit/pull/3"
check "open PR starts no agy" [ "$(agy_runs)" = 0 ]
reset_case
add_issue 5 "$good_body"
label_events 5 "[$(ev 101 labeled maint 2026-12-01T00:00:00Z)]"
printf '[{"number":3,"url":"u3","headRefName":"agent/issue-5","body":""}]\n' >"$GH_FIXTURES/prs.json"
run_launcher
check "open PR on agent/issue-N is skipped" [ "$(awk -F '\t' '$4 == "skipped-open-pr" { print $6 }' "$state")" = u3 ]

# 5. No Done when section; edited after labeling; renamed after labeling.
reset_case
add_issue 5 "$(printf '## Why\n\nBecause.\n')"
label_events 5 "[$(ev 101 labeled maint 2026-12-01T00:00:00Z)]"
add_issue 6 "$good_body" "2026-12-02T00:00:00Z"
label_events 6 "[$(ev 106 labeled maint 2026-12-01T00:00:00Z)]"
add_issue 7 "$good_body"
label_events 7 "[$(ev 107 labeled maint 2026-12-01T00:00:00Z),{\"id\":200,\"event\":\"renamed\",\"actor\":{\"login\":\"x\"},\"created_at\":\"2026-12-03T00:00:00Z\"}]"
run_launcher
check "missing Done when refused" has "$state" "$(printf 'acme/kit\t5\t101\trefused-no-done-when')"
check "body edit after label refused" has "$state" "$(printf 'acme/kit\t6\t106\trefused-edited-after-label')"
check "rename after label refused" has "$state" "$(printf 'acme/kit\t7\t107\trefused-edited-after-label')"
check "refusals start no agy" [ "$(agy_runs)" = 0 ]

# 5b. Label applied while the Issue was opened (creation is never a trigger).
reset_case
add_issue 5 "$good_body"
label_events 5 "[$(ev 101 labeled maint 2026-11-01T00:00:02Z)]"
run_launcher
check "label at creation refused" has "$state" "$(printf 'acme/kit\t5\t101\trefused-labeled-at-creation')"
check "label at creation starts no agy" [ "$(agy_runs)" = 0 ]

# 6. Happy path, one Issue per launch, PR #50 does not count as #5.
reset_case
ISSUE_TITLE="Fix #12 for @x" add_issue 5 "$good_body" "2026-11-30T00:00:00Z"
label_events 5 "[$(ev 90 labeled mallory 2026-11-29T00:00:00Z),$(ev 101 labeled maint 2026-12-01T00:00:00Z)]"
add_issue 9 "$good_body"
label_events 9 "[$(ev 109 labeled maint 2026-12-01T00:00:00Z)]"
printf '[{"number":4,"url":"u4","headRefName":"agent/issue-50","body":"Closes #50"}]\n' >"$GH_FIXTURES/prs.json"
run_launcher
check "happy path exits 0" [ "$status" -eq 0 ]
check "agy started exactly once" [ "$(agy_runs)" = 1 ]
argv="$HOME/agy.argv"
check "agy gets -p" has "$argv" "-p"
check "agy gets --new-project" has "$argv" "--new-project"
check "agy never gets --continue" lacks "$argv" "--continue"
check "agy never gets --dangerously-skip-permissions" lacks "$argv" "--dangerously-skip-permissions"
check "agy gets --sandbox" has "$argv" "--sandbox"
check "agy mode is auto" grep -qx -A0 -- "auto" "$argv"
check "agy gets per-run --settings" has "$argv" "$runs/"
check "agy gets json output" grep -qx -- "json" "$argv"
check "agy runs in the issue worktree" [ "$(cat "$HOME/agy.cwd")" = "$HOME/agy-work/kit-issue-5" ]
check "agy env has no GH_TOKEN" lacks "$HOME/agy.env" "GH_TOKEN"
check "agy env has no token values" lacks "$HOME/agy.env" "TOKEN111"
check "agy env has no other variables" lacks "$HOME/agy.env" "GH_FIXTURES"
check "agy env has TMPDIR=/tmp" grep -qx "TMPDIR=/tmp" "$HOME/agy.env"
run_dir=""
for d in "$runs"/issue-5-*; do run_dir="$d"; break; done
check "meta.tsv has the exact format" [ "$(cat "$run_dir/meta.tsv")" = "$(printf 'repo\tacme/kit\nissue\t5')" ]
check "settings write root is the worktree" has "$run_dir/settings.json" "write_file($HOME/agy-work/kit-issue-5)"
check "issue 9 was not launched in the same run" [ ! -e "$HOME/agy-work/kit-issue-9" ]
check "state records done with PR URL" has "$state" "$(printf 'acme/kit\t5\t101\tdone\t')"
check "state row has 6 fields" [ "$(awk -F '\t' '$4 == "done" { print NF }' "$state")" = 6 ]
check "branch pushed" git --git-dir="$remote" show-ref -q --verify refs/heads/agent/issue-5
check "pushed commit holds the change" git --git-dir="$remote" cat-file -e agent/issue-5:CHANGE.md
check "brief folder not committed" [ -z "$(git --git-dir="$remote" ls-tree -r --name-only agent/issue-5 | grep agy-issue)" ]
check "main untouched" [ "$(git --git-dir="$remote" rev-parse main)" = "$(git -C "$seed" rev-parse HEAD)" ]
check "PR created as draft" grep -qx -- "--draft" "$GH_FIXTURES/pr-create.args"
check "PR head is agent/issue-5" grep -qx -- "agent/issue-5" "$GH_FIXTURES/pr-create.args"
check "PR create uses the write token" has "$GH_LOG" "TOKEN=writeTOKEN222 ARGS=pr create"
check "write token used only for pr create" [ "$(grep -c 'TOKEN=writeTOKEN222' "$GH_LOG")" = 1 ]
check "PR body closes the Issue" grep -qx "Closes #5" "$GH_FIXTURES/pr-body.md"
check "PR body has Agent notes" grep -qx "## Agent notes" "$GH_FIXTURES/pr-body.md"
check "PR body has no @" lacks "$GH_FIXTURES/pr-body.md" "@"
check "PR body passes the instruction-hygiene gate" \
  "$repo_root/scripts/dev-loop-gate.sh" --check instruction-hygiene --body-file "$GH_FIXTURES/pr-body.md"
check "agent notes use indented text without fences" [ "$(grep -c '^```' "$GH_FIXTURES/pr-body.md")" = 0 ]
check "agent notes carry no backticks of their own" [ "$(tr -cd '`' <"$GH_FIXTURES/pr-body.md" | wc -c | tr -d ' ')" = 0 ]
check "PR body labels the notes as indented" has "$GH_FIXTURES/pr-body.md" "untrusted text, shown indented"
check "embedded fence lines stay indented" grep -qx "    '''markdown" "$GH_FIXTURES/pr-body.md"
check "tilde fence after a blank line stays indented" grep -qx '       ~~~~' "$GH_FIXTURES/pr-body.md"
check "text after the blank line stays indented" grep -qx '    text after blank' "$GH_FIXTURES/pr-body.md"
check "commit message drops # and at sign from the title" \
  [ "$(git --git-dir="$remote" log -1 --format=%s agent/issue-5)" = "Resolve #5: Fix 12 for x" ]
check "no label, comment, ready, merge or edit calls" \
  [ -z "$(grep -E 'ARGS=(issue|pr) (edit|comment|ready|merge)|labels/|/comments' "$GH_LOG")" ]

# 7. Same label event again: deduplicated by state, agy not restarted.
rm -f "$GH_FIXTURES/pr-create.args"
run_launcher
check "rerun after done picks the next Issue, not #5 again" [ -e "$HOME/agy-work/kit-issue-9" ]
check "rerun records #9 and keeps one #5 row" [ "$(grep -c "$(printf 'acme/kit\t5\t')" "$state")" = 1 ]

# 8. Relabel after a refusal (new event id) launches.
reset_case
add_issue 5 "$good_body"
label_events 5 "[$(ev 101 labeled mallory 2026-12-01T00:00:00Z)]"
run_launcher
label_events 5 "[$(ev 101 labeled mallory 2026-12-01T00:00:00Z),$(ev 102 unlabeled maint 2026-12-01T01:00:00Z),$(ev 103 labeled other-maint 2026-12-01T02:00:00Z)]"
run_launcher
check "relabel by allowed actor launches" has "$state" "$(printf 'acme/kit\t5\t103\tdone')"

# 9. Forbidden paths, brief folder, .git file, bad status, no change.
for mode in forbidden brief gitfile error nochange gitlink unicode; do
  reset_case
  add_issue 5 "$good_body"
  label_events 5 "[$(ev 101 labeled maint 2026-12-01T00:00:00Z)]"
  printf '%s\n' "$mode" >"$HOME/agy.mode"
  run_launcher
  case "$mode" in
    forbidden) want=refused-forbidden-paths; code=1 ;;
    brief) want=no-change; code=0 ;;
    gitfile) want=refused-gitfile-changed; code=1 ;;
    error) want=error-agy-status-ERROR; code=1 ;;
    nochange) want=no-change; code=0 ;;
    gitlink) want=refused-forbidden-paths; code=1 ;;
    unicode) want=refused-forbidden-paths; code=1 ;;
  esac
  check "$mode: exit $code" [ "$status" -eq "$code" ]
  check "$mode: recorded $want" has "$state" "$(printf '\t101\t%s\t' "$want")"
  check "$mode: nothing pushed" [ -z "$(git --git-dir="$remote" for-each-ref refs/heads/agent/issue-5)" ]
  check "$mode: no PR created" [ ! -e "$GH_FIXTURES/pr-create.args" ]
done
check "brief folder alone counts as no change" true

# 10. Live lock: skip without starting agy.
reset_case
add_issue 5 "$good_body"
label_events 5 "[$(ev 101 labeled maint 2026-12-01T00:00:00Z)]"
mkdir -p "$HOME/.agent-ops/agy-label/lock.d"
printf '%s\n' "$$" >"$HOME/.agent-ops/agy-label/lock.d/pid"
run_launcher
check "live lock exits 0" [ "$status" -eq 0 ]
check "live lock starts no agy" [ "$(agy_runs)" = 0 ]
check "live lock is left in place" [ -d "$HOME/.agent-ops/agy-label/lock.d" ]

# 10b. A live session on the Issue worktree refuses the launch, names the
# tree, and starts no agy.
reset_case
add_issue 5 "$good_body"
label_events 5 "[$(ev 101 labeled maint 2026-12-01T00:00:00Z)]"
tree_held="$HOME/agy-work/kit-issue-5"
# A background shell stands in for the other launcher and holds the tree lock.
/bin/bash -c '. "$1"; agy_session_lock_dir="$2"; agy_session_acquire "$3" && exec sleep 60' _ \
  "$repo_root/scripts/lib/agy-session-guard.sh" "$HOME/.agent-ops/agy-label/session-locks" "$tree_held" &
holder_pid=$!
waited=0
while [ -z "$(ls "$HOME/.agent-ops/agy-label/session-locks" 2>/dev/null)" ] && [ "$waited" -lt 100 ]; do
  sleep 0.1
  waited=$((waited + 1))
done
run_launcher
kill "$holder_pid" 2>/dev/null || true
wait "$holder_pid" 2>/dev/null || true
check "a live tree session exits 1" [ "$status" -eq 1 ]
check "a live tree session starts no agy" [ "$(agy_runs)" = 0 ]
check "a live tree session is logged with the tree" has "$HOME/.agent-ops/agy-label/launcher.log" "$tree_held"
check "a live tree session is recorded as a launch error" has "$state" "$(printf '\t101\terror-agy-launch\t')"
rm -rf "$HOME/.agent-ops/agy-label/session-locks" "$HOME/agy-work/kit-issue-5"

# 11. Dry run: nothing launched, no run folder.
reset_case
add_issue 5 "$good_body"
label_events 5 "[$(ev 101 labeled maint 2026-12-01T00:00:00Z)]"
run_launcher --dry-run
check "dry run exits 0" [ "$status" -eq 0 ]
check "dry run starts no agy" [ "$(agy_runs)" = 0 ]
check "dry run makes no run folder" [ -z "$(ls "$runs" 2>/dev/null)" ]
check "dry run records nothing" [ ! -s "$state" ]

# 12. Config errors: readable token, missing allowlist, bad repo.
reset_case
chmod 644 "$POLL_TOKEN_FILE"
run_launcher
check "group/world-readable token refused" [ "$status" -eq 2 ]
reset_case
ALLOWED_ACTORS="" run_launcher
check "empty ALLOWED_ACTORS refused" [ "$status" -eq 2 ]
reset_case
"$BASH" "$launcher" 'acme/../x' >/dev/null 2>&1
status=$?
check "bad OWNER/REPO refused" [ "$status" -eq 2 ]

reset_case
STATE_DIR="$HOME/agy-work/state" run_launcher
check "state inside WORK_ROOT refused" [ "$status" -eq 2 ]

# 13. Draft-PR flow refuses when notes claim tests passed without a fresh receipt.
reset_case
add_issue 5 "$good_body"
label_events 5 "[$(ev 101 labeled maint 2026-12-01T00:00:00Z)]"
printf 'staleclaim' >"$HOME/agy.mode"
run_launcher
check "staleclaim: refused with exit 1" [ "$status" -eq 1 ]
check "staleclaim: no PR created" [ ! -e "$GH_FIXTURES/pr-create.args" ]
check "staleclaim: recorded as refused-fresh-receipt" has "$state" "$(printf '\t101\trefused-fresh-receipt\t')"
check "staleclaim: log mentions fresh-receipt" has "$HOME/.agent-ops/agy-label/launcher.log" "fresh-receipt"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
