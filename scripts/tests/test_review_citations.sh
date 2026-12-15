#!/usr/bin/env bash
# Tests for scripts/dev-loop-gate.sh --check review-citations.
# Local temp git repos only, no network. Bash 3.2.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
gate="$repo_root/scripts/dev-loop-gate.sh"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/test_review_citations.XXXXXX")"
trap 'rm -rf "$work_tmp"' EXIT

out=""
err=""
status=0
err_file="$work_tmp/stderr"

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

expect_regex() {
  if printf '%s\n' "$out" | grep -Eq "$2"; then
    ok "$1"
  else
    bad "$1" "stdout missing line matching: $2"
  fi
}

make_repo() {
  local dir i
  dir="$(mktemp -d "$work_tmp/repo.XXXXXX")"
  git -C "$dir" init -q
  mkdir -p "$dir/a"
  printf 'one\ntwo\nthree\nfour\nfive\n' > "$dir/a/b.sh"
  printf 'one\ntwo' > "$dir/a/noeol.sh"
  : > "$dir/a/long.sh"
  i=1
  while [ "$i" -le 200 ]; do
    printf 'line %s\n' "$i" >> "$dir/a/long.sh"
    i=$((i + 1))
  done
  git -C "$dir" add a/b.sh a/noeol.sh a/long.sh
  git -C "$dir" -c user.name=t -c user.email=t@example.invalid commit -q -m init
  printf '%s\n' "$dir"
}

run_gate() {
  : > "$err_file"
  out="$("$BASH" "$gate" "$@" 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
}

dir="$(make_repo)"
sha="$(git -C "$dir" rev-parse HEAD)"

cat > "$work_tmp/valid.md" <<'MD'
Seen in a/b.sh:3 and a/b.sh:2-4, plus a/b.sh:L2-L4 and a/b.sh#L1-L2.
Also `a/b.sh:1` and ./a/b.sh:1.
MD

run_gate --check review-citations --repo "$dir" --comment "$work_tmp/valid.md" --expect-head "$sha"
expect_status "1: valid citations pass" 0
expect_out "1: summary counts six" "6 citations, 0 bad"
expect_regex "1: summary passes" "^RC +review-citations +PASS"

cat > "$work_tmp/eight.md" <<'MD'
See a/b.sh:10 a/b.sh:11 a/b.sh:12 a/b.sh:13 a/b.sh:14 a/b.sh:15 a/b.sh:16 a/b.sh:17.
MD
run_gate --check review-citations --repo "$dir" --comment "$work_tmp/eight.md" --expect-head "$sha"
expect_status "2: out of range citations fail" 1
expect_regex "2: summary counts eight bad" "^RC +review-citations +FAIL +8 citations, 8 bad$"
n="$(printf '%s\n' "$out" | grep -cE '^RC +a/b\.sh:[0-9]+ +FAIL')"
if [ "$n" -eq 8 ]; then
  ok "2: lists all eight bad citations"
else
  bad "2: lists all eight bad citations" "found $n"
fi

cat > "$work_tmp/reversed.md" <<'MD'
See a/b.sh:4-2.
MD
run_gate --check review-citations --repo "$dir" --comment "$work_tmp/reversed.md" --expect-head "$sha"
expect_status "3: reversed range fails" 1
expect_out "3: reversed range message" "reversed range; write the lower line first"

cat > "$work_tmp/zero.md" <<'MD'
See a/b.sh:0.
MD
run_gate --check review-citations --repo "$dir" --comment "$work_tmp/zero.md" --expect-head "$sha"
expect_status "4: line zero fails" 1
expect_regex "4: line zero row" "^RC +a/b\.sh:0 +FAIL"

printf 'x\n' > "$dir/a/untracked.sh"
cat > "$work_tmp/untracked.md" <<'MD'
See a/untracked.sh:1.
MD
run_gate --check review-citations --repo "$dir" --comment "$work_tmp/untracked.md" --expect-head "$sha"
expect_status "5: untracked file fails" 1
expect_out "5: untracked message" "not a tracked file at"

cat > "$work_tmp/missing.md" <<'MD'
See a/ghost.sh:1.
MD
run_gate --check review-citations --repo "$dir" --comment "$work_tmp/missing.md" --expect-head "$sha"
expect_status "6: missing file fails" 1
expect_out "6: missing file message" "not a tracked file at"

cat > "$work_tmp/urls.md" <<'MD'
See http://localhost:8787 and https://example.com:443/x for details.
MD
run_gate --check review-citations --repo "$dir" --comment "$work_tmp/urls.md" --expect-head "$sha"
expect_status "7: URLs are not citations" 0
expect_out "7: zero citations" "0 citations; nothing to check"

cat > "$work_tmp/trailing.md" <<'MD'
See a/long.sh:173-196,420 for the block.
MD
run_gate --check review-citations --repo "$dir" --comment "$work_tmp/trailing.md" --expect-head "$sha"
expect_status "8: a comma list checks every line" 1
expect_out "8: the trailing line is checked, not dropped" "line 420 is past the end"

cat > "$work_tmp/noeol-ok.md" <<'MD'
See a/noeol.sh:2.
MD
run_gate --check review-citations --repo "$dir" --comment "$work_tmp/noeol-ok.md" --expect-head "$sha"
expect_status "9: last line without newline counts" 0
cat > "$work_tmp/noeol-bad.md" <<'MD'
See a/noeol.sh:3.
MD
run_gate --check review-citations --repo "$dir" --comment "$work_tmp/noeol-bad.md" --expect-head "$sha"
expect_status "10: line past a short file fails" 1

run_gate --check review-citations --repo "$dir" --comment "$work_tmp/valid.md" --expect-head 0000000
expect_status "11: head mismatch exits 1" 1
expect_out "11: head mismatch message" "check out the reviewed head"
expect_no_out "11: no citation summary before the check" "citations, "

run_gate --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "12: missing --comment exits 2" 2
run_gate --check review-citations --repo "$dir" --comment "$work_tmp/valid.md"
expect_status "13: missing --expect-head exits 2" 2

cat > "$work_tmp/empty.md" <<'MD'
Nothing to cite here.
MD
run_gate --check review-citations --repo "$dir" --comment "$work_tmp/empty.md" --expect-head "$sha"
expect_status "14: zero citations pass" 0
expect_out "14: zero citation summary" "0 citations; nothing to check"

# 15. Tracked root files without a dot are citations; prose is not.
rootdir="$(make_repo)"
printf 'all:\n\ttrue\n' >"$rootdir/Makefile"
printf 'node_modules\n' >"$rootdir/.gitignore"
git -C "$rootdir" add Makefile .gitignore
git -C "$rootdir" -c user.name=t -c user.email=t@example.invalid commit -q -m root
rootsha="$(git -C "$rootdir" rev-parse HEAD)"
cat >"$work_tmp/root.md" <<'MD'
See Makefile:2 and .gitignore:1, step:1, and example.com:443.
MD
run_gate --check review-citations --repo "$rootdir" --comment "$work_tmp/root.md" --expect-head "$rootsha"
expect_status "15: tracked root files pass" 0
expect_out "15: two citations counted, prose skipped" "2 citations, 0 bad"
cat >"$work_tmp/root-bad.md" <<'MD'
See Makefile:9 and missing.sh:3.
MD
run_gate --check review-citations --repo "$rootdir" --comment "$work_tmp/root-bad.md" --expect-head "$rootsha"
expect_status "15: a bad root citation fails" 1
expect_out "15: Makefile past the end" "Makefile:9: line 9 is past the end"
expect_out "15: an untracked script name fails" "missing.sh:3: not a tracked file"

# 15b. Emphasis and Markdown links around a citation.
cat >"$work_tmp/md.md" <<'MD'
See **a/b.sh:9**, _a/b.sh:2_, and [the block](a/b.sh:7).
MD
run_gate --check review-citations --repo "$dir" --comment "$work_tmp/md.md" --expect-head "$sha"
expect_status "15b: bad citations in emphasis or links fail" 1
expect_out "15b: three citations counted" "3 citations, 2 bad"

# 16. Column suffix, comma lists, and uppercase or short heads.
cat >"$work_tmp/col.md" <<'MD'
See a/b.sh:2:5 and a/b.sh:1,3-4.
MD
run_gate --check review-citations --repo "$dir" --comment "$work_tmp/col.md" --expect-head "$sha"
expect_status "16: column suffix and a comma list pass" 0
expect_out "16: both counted" "2 citations, 0 bad"
upper="$(printf '%s' "$sha" | tr 'a-f' 'A-F')"
run_gate --check review-citations --repo "$dir" --comment "$work_tmp/col.md" --expect-head "$upper"
expect_status "16: an uppercase head matches" 0
run_gate --check review-citations --repo "$dir" --comment "$work_tmp/col.md" --expect-head abc
expect_status "16: a head shorter than 7 exits 2" 2
run_gate --check review-citations --repo "$dir" --comment "$work_tmp/col.md" --expect-head zzzzzzz
expect_status "16: a non-hex head exits 2" 2

# 17. --check review-citations --help prints forms, FAIL actions, and exit codes.
run_gate --check review-citations --help
expect_status "17: --check review-citations --help exits 0" 0
expect_out "17: usage line" "--check review-citations --comment"
expect_out "17: path:N form" "path:N"
expect_out "17: range form" "path:N-M"
expect_out "17: LN form" "path:LN-LM"
expect_out "17: hash form" "path#LN-LM"
expect_out "17: not tracked FAIL" "not a tracked file at"
expect_out "17: past the end FAIL" "past the end"
expect_out "17: line 0 FAIL" "line 0 is not a valid line"
expect_out "17: reversed range FAIL" "reversed range"
expect_out "17: exit 0" "0  pass"
expect_out "17: exit 1" "1  any FAIL"
expect_out "17: exit 2" "2  usage error"
expect_out "17: exit 3" "3  git missing"

# 18. CI mode (DEV_LOOP_CI=1): read the model-check comment posted for the head.
stub_bin="$work_tmp/bin"
mkdir -p "$stub_bin" "$work_tmp/ctmp"
cat >"$stub_bin/gh" <<'SH'
#!/bin/sh
if [ -n "${FAKE_GH_FAIL:-}" ]; then
  printf 'HTTP 404: not found\n' >&2
  exit 1
fi
printf '%s\n' "$*" >>"$FAKE_GH_ARGV"
cat "$FAKE_GH_JSON"
SH
chmod +x "$stub_bin/gh"
unset DEV_LOOP_CI DEV_LOOP_PR DEV_LOOP_EXPECT_HEAD DEV_LOOP_CI_REQUIRE_COMMENT GITHUB_EVENT_PATH GITHUB_REPOSITORY

# cfix <name> <live head> <comments as a JSON array>
cfix() {
  printf '{"headRefOid":"%s","comments":%s}\n' "$2" "$3" >"$work_tmp/$1.json"
}
# cbody <first line> <marker line> <text>: a JSON comment body
cbody() {
  printf '%s\n%s\n\n%s\n' "$1" "$2" "$3" | jq -Rs '.'
}
other="1111111111111111111111111111111111111111"
good_body="$(cbody 'Model: reviewer-a' "model-check-head: $sha" 'Fine at a/b.sh:2 and a/b.sh:3.')"
bad_body="$(cbody 'Model: reviewer-a' "model-check-head: $sha" 'Wrong place a/b.sh:99.')"
batch_body="$(cbody 'Model: reviewer-b' "gemini-batch-head: ${sha:0:12}" 'See a/b.sh:1.')"
stale_body="$(cbody 'Model: reviewer-a' "model-check-head: $other" 'Old note a/b.sh:99.')"
plain_body="$(printf '%s\n' "model-check-head: $sha" | jq -Rs '.')"
cfix c_good "$sha" "[{\"body\":$good_body,\"createdAt\":\"2026-12-01T10:00:00Z\"}]"
cfix c_bad "$sha" "[{\"body\":$bad_body,\"createdAt\":\"2026-12-01T10:00:00Z\"}]"
cfix c_batch "$sha" "[{\"body\":$batch_body,\"createdAt\":\"2026-12-01T10:00:00Z\"}]"
cfix c_none "$sha" "[]"
cfix c_stale "$sha" "[{\"body\":$stale_body,\"createdAt\":\"2026-12-01T10:00:00Z\"},{\"body\":$plain_body,\"createdAt\":\"2026-12-01T11:00:00Z\"}]"
cfix c_latest "$sha" "[{\"body\":$bad_body,\"createdAt\":\"2026-12-01T10:00:00Z\"},{\"body\":$good_body,\"createdAt\":\"2026-12-01T11:00:00Z\"}]"
cfix c_latest_bad "$sha" "[{\"body\":$good_body,\"createdAt\":\"2026-12-01T10:00:00Z\"},{\"body\":$bad_body,\"createdAt\":\"2026-12-01T11:00:00Z\"}]"
cfix c_moved "$other" "[{\"body\":$good_body,\"createdAt\":\"2026-12-01T10:00:00Z\"}]"
printf 'not json\n' >"$work_tmp/c_garbage.json"

# ci_gate <fixture> <VAR=value>... -- <gate args>
ci_gate() {
  local fixture_name="$1" envs=()
  shift
  while [ "$1" != "--" ]; do
    envs+=("$1")
    shift
  done
  shift
  : >"$err_file"
  out="$(env DEV_LOOP_CI=1 TMPDIR="$work_tmp/ctmp" ${envs[@]+"${envs[@]}"} PATH="$stub_bin:$PATH" FAKE_GH_JSON="$work_tmp/$fixture_name.json" \
    FAKE_GH_ARGV="$work_tmp/gh.argv" "$BASH" "$gate" "$@" 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
}
rm -f "$work_tmp/gh.argv"
ci_gate c_good DEV_LOOP_PR=7 GITHUB_REPOSITORY=acme/widgets -- --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "18: a posted comment with good citations passes" 0
expect_out "18: counts the citations" "2 citations, 0 bad"
if grep -q 'pr view 7 --repo acme/widgets --json headRefOid,comments' "$work_tmp/gh.argv"; then
  ok "18: gh read the pull request comments"
else
  bad "18: gh read the pull request comments" "$(cat "$work_tmp/gh.argv" 2>/dev/null)"
fi
ci_gate c_bad DEV_LOOP_PR=7 -- --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "18: a bad path:line in the posted comment fails" 1
expect_out "18: names the bad citation" "past the end"
ci_gate c_batch DEV_LOOP_PR=7 -- --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "18: a gemini-batch head marker counts" 0
ci_gate c_stale DEV_LOOP_PR=7 -- --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "18: a comment for another head or without Model: is ignored (SKIP)" 0
expect_regex "18: skip row" "^RC +review-citations +SKIP +no model-check comment for ${sha:0:7} yet"
ci_gate c_latest DEV_LOOP_PR=7 -- --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "18: the latest matching comment wins (good)" 0
ci_gate c_latest_bad DEV_LOOP_PR=7 -- --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "18: the latest matching comment wins (bad)" 1
ci_gate c_none DEV_LOOP_PR=7 -- --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "18: no comment yet is a SKIP by default" 0
expect_regex "18: no comment skip row" "^RC +review-citations +SKIP"
ci_gate c_none DEV_LOOP_PR=7 DEV_LOOP_CI_REQUIRE_COMMENT=1 -- --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "18: no comment fails when DEV_LOOP_CI_REQUIRE_COMMENT=1" 1
expect_regex "18: no comment fail row" "^RC +review-citations +FAIL +no model-check comment"
ci_gate c_moved DEV_LOOP_PR=7 -- --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "18: a live head that moved fails" 1
expect_regex "18: head row" "^RC +head +FAIL"
git -C "$dir" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m next
ci_gate c_good DEV_LOOP_PR=7 -- --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "18: a checkout at another head fails" 1
ci_gate c_none DEV_LOOP_PR=7 -- --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "18: a missing comment does not SKIP when the checkout is elsewhere" 1
expect_regex "18: checkout fail row when the comment is missing" "^RC +checkout +FAIL"
git -C "$dir" reset -q --hard "$sha"
ci_gate c_good DEV_LOOP_PR=7 DEV_LOOP_EXPECT_HEAD="${sha:0:10}" -- --check review-citations --repo "$dir"
expect_status "18: DEV_LOOP_EXPECT_HEAD works" 0
printf '{"pull_request":{"number":7,"head":{"sha":"%s"}}}\n' "$sha" >"$work_tmp/event.json"
ci_gate c_good GITHUB_EVENT_PATH="$work_tmp/event.json" -- --check review-citations --repo "$dir"
expect_status "18: pull request and head come from the event file" 0
ci_gate c_good -- --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "18: a missing pull request exits 2" 2
ci_gate c_good DEV_LOOP_PR=7 -- --check review-citations --repo "$dir"
expect_status "18: a missing head exits 2" 2
ci_gate c_good DEV_LOOP_PR=x -- --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "18: a non-numeric pull request exits 2" 2
ci_gate c_good DEV_LOOP_PR=7 GITHUB_REPOSITORY=bad -- --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "18: a bad GITHUB_REPOSITORY exits 2" 2
ci_gate c_good DEV_LOOP_PR=7 DEV_LOOP_CI=2 -- --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "18: a bad DEV_LOOP_CI value exits 2" 2
ci_gate c_garbage DEV_LOOP_PR=7 -- --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "18: unreadable gh output exits 3" 3
ci_gate c_good DEV_LOOP_PR=7 FAKE_GH_FAIL=1 -- --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "18: a gh failure exits 3" 3
rm -f "$work_tmp/gh.argv"
ci_gate c_none -- --check review-citations --repo "$dir" --comment "$work_tmp/valid.md" --expect-head "$sha"
expect_status "18: --comment still works in CI mode" 0
expect_out "18: --comment is checked as before" "6 citations, 0 bad"
ci_gate c_none DEV_LOOP_CI=2 -- --check review-citations --repo "$dir" --comment "$work_tmp/valid.md" --expect-head "$sha"
expect_status "18: a bad DEV_LOOP_CI value exits 2 even with --comment" 2
if [ -e "$work_tmp/gh.argv" ]; then bad "18: --comment does not call gh" "gh was called"; else ok "18: --comment does not call gh"; fi
ci_gate c_none DEV_LOOP_CI=0 -- --check review-citations --repo "$dir" --expect-head "$sha"
expect_status "18: DEV_LOOP_CI=0 still needs --comment" 2
leftover="$(find "$work_tmp/ctmp" -type f | wc -l | tr -d ' ')"
if [ "$leftover" = 0 ]; then ok "18: no temp files left behind"; else bad "18: no temp files left behind" "$leftover"; fi
run_gate --check review-citations --help
expect_out "18: help documents CI mode" "DEV_LOOP_CI=1"
expect_out "18: help documents the fail-closed switch" "DEV_LOOP_CI_REQUIRE_COMMENT=1"
expect_out "18: help documents the SKIP" "SKIP row and exit 0"

printf 'review-citations tests: %s passed, %s failed\n' "$pass" "$fail"
if [ "$fail" -gt 0 ]; then
  exit 1
fi
exit 0
