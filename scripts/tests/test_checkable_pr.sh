#!/usr/bin/env bash
# Tests for scripts/dev-loop-gate.sh --check checkable-pr.
# Uses a fake gh on PATH. No network and no real repository.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
gate="$repo_root/scripts/dev-loop-gate.sh"
bash_bin="${BASH:-bash}"

pass=0
fail=0
work_tmp="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/checkable-pr.XXXXXX")" && pwd -P)"
trap 'rm -rf "$work_tmp"' EXIT

stub_bin="$work_tmp/bin"
calls_file="$work_tmp/gh.calls"
mkdir -p "$stub_bin"
: > "$calls_file"

# The fake gh answers by the requested --json field list: the pr-state call
# asks for statusCheckRollup, the model-check-fresh call asks for comments.
cat > "$stub_bin/gh" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "$FAKE_GH_CALLS"
if [ -n "${FAKE_GH_FAIL:-}" ]; then
  printf 'gh: boom, not logged in\n' >&2
  exit 1
fi
case "$*" in
  *statusCheckRollup*) cat "$FAKE_GH_STATE_JSON" ;;
  *comments*) cat "$FAKE_GH_COMMENTS_JSON" ;;
  *) exit 9 ;;
esac
SH
chmod +x "$stub_bin/gh"

unset DEV_LOOP_PR DEV_LOOP_EXPECT_HEAD DEV_LOOP_NOW FAKE_GH_FAIL

checkout="$work_tmp/checkout"
mkdir -p "$checkout"
git -C "$checkout" init -q
printf '# Readme\n' > "$checkout/README.md"
git -C "$checkout" add README.md
git -C "$checkout" -c user.name=t -c user.email=t@example.invalid commit -q -m init

head_full="9f1c2d3e4a5b6c7d8e9f0a1b2c3d4e5f60718293"
head_short="9f1c2d3"
other_head="1111111222222233333334444444555555566666"

export FAKE_GH_CALLS="$calls_file"
export FAKE_GH_STATE_JSON="$work_tmp/state.json"
export FAKE_GH_COMMENTS_JSON="$work_tmp/comments.json"
export DEV_LOOP_NOW="2026-12-05T10:00:00Z"
PATH="$stub_bin:$PATH"
export PATH

ok() {
  pass=$((pass + 1))
  printf 'PASS %s\n' "$1"
}

bad() {
  fail=$((fail + 1))
  printf 'FAIL %s: %s\n' "$1" "$2"
}

# write_state <state> <isDraft> <head> <rollup-json>
write_state() {
  printf '{"number":7,"state":"%s","isDraft":%s,"headRefOid":"%s","mergeable":"MERGEABLE","mergeStateStatus":"BLOCKED","statusCheckRollup":%s,"url":"https://example.invalid/pulls/7"}\n' \
    "$1" "$2" "$3" "$4" > "$FAKE_GH_STATE_JSON"
}

green='[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS"}]'
red='[{"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"FAILURE"}]'
pending='[{"__typename":"CheckRun","name":"build","status":"IN_PROGRESS","conclusion":""}]'

# write_comments <head> <comment-body-json-string-or-empty> <createdAt>
write_comments() {
  local body="$2"
  if [ -n "$body" ]; then
    printf '{"headRefOid":"%s","comments":[{"body":"%s","createdAt":"%s"}]}\n' \
      "$1" "$body" "$3" > "$FAKE_GH_COMMENTS_JSON"
  else
    printf '{"headRefOid":"%s","comments":[]}\n' "$1" > "$FAKE_GH_COMMENTS_JSON"
  fi
}

posted_body="Model: test-model\\n\\nVERDICT: PASS\\n\\nmodel-check-head: $head_short"

out=""
err=""
status=0

cp_run() {
  : > "$calls_file"
  out="$("$bash_bin" "$gate" --check checkable-pr --repo "$checkout" "$@" 2> "$work_tmp/stderr")"
  status=$?
  err="$(cat "$work_tmp/stderr")"
}

expect_status() {
  if [ "$status" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "expected exit $2, got $status; out: $out; err: $err"
  fi
}

expect_final() {
  local squeezed
  squeezed="$(printf '%s\n' "$out" | tr -s ' ')"
  case "$squeezed" in
    *"CP checkable-pr $2 $3") ok "$1" ;;
    *) bad "$1" "final row missing: $2 $3 (got: $out)" ;;
  esac
}

expect_err() {
  case "$err" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stderr missing: $2 (got: $err)" ;;
  esac
}

expect_no_text() {
  case "$2" in
    *"$3"*) bad "$1" "should not contain: $3" ;;
    *) ok "$1" ;;
  esac
}

gh_calls() { wc -l < "$calls_file" | tr -d ' '; }

# Passing case: open, draft, head matches, CI green, posted comment for head.
write_state OPEN true "$head_full" "$green"
write_comments "$head_full" "$posted_body" "2026-12-05T09:00:00Z"
cp_run --pr 7 --expect-head "$head_short"
expect_status "checkable passes" "$status" 0
expect_final "checkable final row" PASS checkable
expect_no_text "checkable output has no FAIL row" "$(printf '%s\n' "$out" | tr -s ' ')" " FAIL "
case "$(gh_calls)" in
  2) ok "checkable reads the pull request twice" ;;
  *) bad "checkable reads the pull request twice" "calls: $(cat "$calls_file")" ;;
esac

# gh-repo is passed to both reads.
cp_run --pr 7 --expect-head "$head_short" --gh-repo example/repo
expect_status "gh-repo passes" "$status" 0
if [ "$(grep -c -- '-R example/repo' "$calls_file")" = 2 ]; then
  ok "gh-repo reaches both reads"
else
  bad "gh-repo reaches both reads" "calls: $(cat "$calls_file")"
fi

# DEV_LOOP_PR and DEV_LOOP_EXPECT_HEAD are read when the flags are absent.
out="$(DEV_LOOP_PR=7 DEV_LOOP_EXPECT_HEAD="$head_short" "$bash_bin" "$gate" --check checkable-pr --repo "$checkout" 2> "$work_tmp/stderr")"
status=$?
expect_status "env pr and head pass" "$status" 0

# Each not-checkable reason exits 1 with exactly one reason.
write_state MERGED true "$head_full" "$green"
cp_run --pr 7 --expect-head "$head_short"
expect_status "merged is not checkable" "$status" 1
expect_final "merged reason" FAIL pr-not-open

write_state CLOSED true "$head_full" "$green"
cp_run --pr 7 --expect-head "$head_short"
expect_final "closed reason" FAIL pr-not-open

write_state OPEN false "$head_full" "$green"
cp_run --pr 7 --expect-head "$head_short"
expect_status "ready is not checkable" "$status" 1
expect_final "ready reason" FAIL pr-not-draft

write_state OPEN true "$head_full" "$green"
cp_run --pr 7 --expect-head "${other_head:0:7}"
expect_status "moved head is not checkable" "$status" 1
expect_final "moved head reason" FAIL head-mismatch

write_state OPEN true "$head_full" "$red"
cp_run --pr 7 --expect-head "$head_short"
expect_status "red CI is not checkable" "$status" 1
expect_final "red CI reason" FAIL ci-failed

write_state OPEN true "$head_full" "$pending"
cp_run --pr 7 --expect-head "$head_short"
expect_status "pending CI is not checkable" "$status" 1
expect_final "pending CI reason" FAIL ci-pending

write_state OPEN true "$head_full" '[]'
cp_run --pr 7 --expect-head "$head_short"
expect_status "empty CI is not checkable" "$status" 1
expect_final "empty CI reason" FAIL ci-no-checks

# A pr-state failure stops before the comment read.
case "$(gh_calls)" in
  1) ok "a failed pr-state row skips the comment read" ;;
  *) bad "a failed pr-state row skips the comment read" "calls: $(cat "$calls_file")" ;;
esac

# Model-check reasons: no comment, comment for another head, comment from a
# previous UTC day.
write_state OPEN true "$head_full" "$green"
write_comments "$head_full" "" ""
cp_run --pr 7 --expect-head "$head_short"
expect_status "no comment is not checkable" "$status" 1
expect_final "no comment reason" FAIL model-check-missing

write_comments "$head_full" "Model: test-model\\n\\nmodel-check-head: ${other_head:0:7}" "2026-12-05T09:00:00Z"
cp_run --pr 7 --expect-head "$head_short"
expect_final "comment for another head reason" FAIL model-check-missing

write_comments "$head_full" "$posted_body" "2026-12-04T09:00:00Z"
cp_run --pr 7 --expect-head "$head_short"
expect_final "comment from a previous day reason" FAIL model-check-missing

write_comments "$head_full" "Just a note\\n\\nmodel-check-head: $head_short" "2026-12-05T09:00:00Z"
cp_run --pr 7 --expect-head "$head_short"
expect_final "comment without a Model line reason" FAIL model-check-missing

# A local record cannot stand in for a posted comment, and --run is refused.
rundir="$work_tmp/run"
mkdir -p "$rundir"
printf 'head\t%s\ntime\t2026-12-05T09:30:00Z\n' "$head_full" > "$rundir/model-check.record"
write_comments "$head_full" "" ""
cp_run --pr 7 --expect-head "$head_short" --run "$rundir"
expect_status "--run is a usage error" "$status" 2
expect_err "--run refusal names the reason" "only a posted pull request comment counts"
cp_run --pr 7 --expect-head "$head_short" --run="$rundir"
expect_status "--run= is a usage error" "$status" 2
case "$(gh_calls)" in
  0) ok "--run refusal makes no gh call" ;;
  *) bad "--run refusal makes no gh call" "calls: $(cat "$calls_file")" ;;
esac
# --run still works for model-check-fresh on its own, so the refusal is local.
out="$("$bash_bin" "$gate" --check model-check-fresh --repo "$checkout" --pr 7 --run "$rundir" 2> "$work_tmp/stderr")"
status=$?
expect_status "model-check-fresh still takes --run" "$status" 0

# Usage errors.
write_state OPEN true "$head_full" "$green"
write_comments "$head_full" "$posted_body" "2026-12-05T09:00:00Z"
cp_run --expect-head "$head_short"
expect_status "missing --pr is a usage error" "$status" 2
cp_run --pr 7
expect_status "missing --expect-head is a usage error" "$status" 2
expect_err "missing --expect-head names the flag" "--expect-head or DEV_LOOP_EXPECT_HEAD is required"
cp_run --pr 7 --expect-head abc
expect_status "short --expect-head is a usage error" "$status" 2
cp_run --pr 7 --expect-head zzzzzzzz
expect_status "non-hex --expect-head is a usage error" "$status" 2
cp_run --pr abc --expect-head "$head_short"
expect_status "non-numeric --pr is a usage error" "$status" 2
cp_run --pr 7 --expect-head "$head_short" --gh-repo notaslug
expect_status "bad --gh-repo is a usage error" "$status" 2

# gh failure exits 3 and prints no token or environment value.
FAKE_GH_FAIL=1 GH_TOKEN="secret-token-value" cp_run --pr 7 --expect-head "$head_short"
expect_status "gh failure exits 3" "$status" 3
expect_no_text "gh failure prints no token" "$out$err" "secret-token-value"

# Help names the check and every reason.
help_out="$("$bash_bin" "$gate" --check checkable-pr --help)"
for word in checkable-pr pr-not-open pr-not-draft head-mismatch ci-failed ci-no-checks ci-pending model-check-missing; do
  case "$help_out" in
    *"$word"*) ok "help names $word" ;;
    *) bad "help names $word" "missing" ;;
  esac
done
# The pr flags are accepted only with a check that reads a pull request.
out="$("$bash_bin" "$gate" --check line-cap --repo "$checkout" --expect-head "$head_short" 2> "$work_tmp/stderr")"
status=$?
expect_status "pr flags still refused for other checks" "$status" 2

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
