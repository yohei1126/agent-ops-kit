#!/usr/bin/env bash
# Tests for scripts/dev-loop-gate.sh --check review-ready.
# A stub gh serves fixture JSON; temp git repos only, no network. Bash 3.2.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
gate="$repo_root/scripts/dev-loop-gate.sh"

pass=0
fail=0
work_tmp="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/test_review_ready.XXXXXX")" && pwd -P)"
trap 'rm -rf "$work_tmp"' EXIT

stub_bin="$work_tmp/bin"
mkdir -p "$stub_bin"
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

unset DEV_LOOP_PR DEV_LOOP_EXPECT_HEAD DEV_LOOP_REVIEW_READY_CHECKS
unset DEV_LOOP_CI DEV_LOOP_CI_IGNORE DEV_LOOP_CALLER_CHECKS GITHUB_JOB GITHUB_EVENT_PATH GITHUB_REPOSITORY

checkout="$work_tmp/checkout"
mkdir -p "$checkout/templates"
git -C "$checkout" init -q
printf '# Readme\n\nShort.\n' >"$checkout/README.md"
# model-ids is now a default review-ready check; a tiny verified pair lets it PASS.
printf '%s\n' '{"lanes":{}}' >"$checkout/templates/agent-config.example.json"
printf '%s\n' '# none' >"$checkout/templates/agent-config.verified-model-ids.txt"
git -C "$checkout" add README.md templates
git -C "$checkout" -c user.name=t -c user.email=t@example.invalid commit -q -m init
head_sha="$(git -C "$checkout" rev-parse HEAD)"
short="${head_sha:0:7}"
printf 'ok 1 - alpha\nok 2 - omega\n' >"$work_tmp/test.log"

fixture() {
  # fixture <name> <rollup json array> [head]
  printf '{"headRefOid":"%s","statusCheckRollup":%s}\n' "${3:-$head_sha}" "$2" >"$work_tmp/$1.json"
}
run_ok='{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"SUCCESS"}'
fixture green "[$run_ok]"
fixture none "[]"
fixture pending "[$run_ok,{\"__typename\":\"CheckRun\",\"name\":\"macos\",\"status\":\"IN_PROGRESS\",\"conclusion\":null}]"
fixture failing "[$run_ok,{\"__typename\":\"CheckRun\",\"name\":\"tests\",\"status\":\"COMPLETED\",\"conclusion\":\"FAILURE\"}]"
fixture stale "[{\"__typename\":\"CheckRun\",\"name\":\"old\",\"status\":\"COMPLETED\",\"conclusion\":\"STALE\"}]"
fixture neutral "[$run_ok,{\"__typename\":\"CheckRun\",\"name\":\"n\",\"status\":\"COMPLETED\",\"conclusion\":\"NEUTRAL\"},{\"__typename\":\"CheckRun\",\"name\":\"s\",\"status\":\"COMPLETED\",\"conclusion\":\"SKIPPED\"}]"
fixture ctx_ok "[{\"__typename\":\"StatusContext\",\"context\":\"ext\",\"state\":\"SUCCESS\"}]"
fixture ctx_pending "[{\"__typename\":\"StatusContext\",\"context\":\"ext\",\"state\":\"PENDING\"}]"
fixture moved "[$run_ok]" "1111111111111111111111111111111111111111"
printf 'not json\n' >"$work_tmp/garbage.json"

ok() {
  pass=$((pass + 1))
  printf 'PASS %s\n' "$1"
}

bad() {
  fail=$((fail + 1))
  printf 'FAIL %s: %s\n' "$1" "$2"
}

out=""
err=""
status=0

# gate_run <fixture> <args...>
gate_run() {
  local fixture_name="$1"
  shift
  out="$(PATH="$stub_bin:$PATH" FAKE_GH_JSON="$work_tmp/$fixture_name.json" \
    FAKE_GH_ARGV="$work_tmp/gh.argv" "$BASH" "$gate" "$@" 2>"$work_tmp/stderr")"
  status=$?
  err="$(cat "$work_tmp/stderr")"
}

expect_status() {
  if [ "$status" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "expected exit $2, got $status; out: $out err: $err"
  fi
}

expect_text() {
  case "$2" in
    *"$3"*) ok "$1" ;;
    *) bad "$1" "missing: $3" ;;
  esac
}

rr() {
  local fixture_name="$1"
  shift
  gate_run "$fixture_name" --check review-ready --repo "$checkout" --pr 7 "$@"
}

# 1. Green head, green checkout, named checks pass.
rr green --expect-head "$short"
expect_status "1: green exits 0" 0
expect_text "1: ci row passes" "$out" "1 checks green"
expect_text "1: line-cap runs" "$out" "line-cap"
expect_text "1: summary passes" "$out" "review-ready                   PASS"
expect_text "1: gh asked for the head and checks" "$(cat "$work_tmp/gh.argv")" "--json headRefOid,statusCheckRollup"

# 2. FAIL exits 1 even without --strict.
rr moved --expect-head "$short"
expect_status "2: moved head exits 1 without --strict" 1
expect_text "2: head row explains" "$out" "re-read the PR and pass the current head"

# 3. Checkout not at the head.
fixture other "[$run_ok]" "2222222222222222222222222222222222222222"
rr other --expect-head 2222222
expect_status "3: checkout elsewhere exits 1" 1
expect_text "3: checkout row explains" "$out" "check out the PR head before review"

# 4. CI states.
rr none --expect-head "$short"
expect_status "4: no checks exits 1" 1
expect_text "4: no checks text" "$out" "no checks reported; wait for CI before review"
rr pending --expect-head "$short"
expect_status "4: pending exits 1" 1
expect_text "4: pending names the check" "$out" "1 pending: macos"
rr failing --expect-head "$short"
expect_status "4: failing exits 1" 1
expect_text "4: failing names the check" "$out" "1 failing: tests; fix CI before review"
rr stale --expect-head "$short"
expect_status "4: stale counts as failing" 1
rr neutral --expect-head "$short"
expect_status "4: neutral and skipped pass" 0
rr ctx_ok --expect-head "$short"
expect_status "4: status context success passes" 0
rr ctx_pending --expect-head "$short"
expect_status "4: status context pending fails" 1

# 5. A failing named check fails the preflight; an unknown id is SKIP.
awk 'BEGIN { for (i = 0; i < 600; i++) print "line" }' >"$checkout/LONG.md"
git -C "$checkout" add LONG.md
git -C "$checkout" -c user.name=t -c user.email=t@example.invalid commit -q -m long
long_sha="$(git -C "$checkout" rev-parse HEAD)"
fixture long "[$run_ok]" "$long_sha"
rr long --expect-head "${long_sha:0:7}"
expect_status "5: line-cap failure exits 1" 1
expect_text "5: names the failing check" "$out" "line-cap failed; run scripts/dev-loop-gate.sh --strict --check line-cap"
git -C "$checkout" -c user.name=t -c user.email=t@example.invalid rm -q LONG.md
git -C "$checkout" -c user.name=t -c user.email=t@example.invalid commit -q -m short
head_sha="$(git -C "$checkout" rev-parse HEAD)"
short="${head_sha:0:7}"
fixture green "[$run_ok]"
out="$(DEV_LOOP_REVIEW_READY_CHECKS="line-cap no-such-check" PATH="$stub_bin:$PATH" \
  FAKE_GH_JSON="$work_tmp/green.json" FAKE_GH_ARGV="$work_tmp/gh.argv" \
  "$BASH" "$gate" --check review-ready --repo "$checkout" --pr 7 --expect-head "$short" 2>/dev/null)"
status=$?
expect_status "5: an unknown id set by the caller fails" 1
expect_text "5: names the unknown id" "$out" "no-such-check failed"
out="$(PATH="$stub_bin:$PATH" FAKE_GH_JSON="$work_tmp/green.json" FAKE_GH_ARGV="$work_tmp/gh.argv" \
  "$BASH" "$gate" --check review-ready --repo "$checkout" --pr 7 --expect-head "$short" 2>/dev/null)"
status=$?
expect_status "5: default implemented ids pass" 0
expect_text "5: model-ids runs" "$out" "model-ids"
expect_text "5: prose-dashes runs" "$out" "prose-dashes"
expect_text "5: md-links runs" "$out" "md-links"

# 5b. Uncommitted edits to tracked files fail the checkout row.
printf 'edited\n' >>"$checkout/README.md"
rr green --expect-head "$short"
expect_status "5b: a dirty checkout exits 1" 1
expect_text "5b: says why" "$out" "uncommitted changes to tracked files"
git -C "$checkout" checkout -q -- README.md
upper="$(printf '%s' "$short" | tr 'a-f' 'A-F')"
rr green --expect-head "$upper"
expect_status "5b: an uppercase head matches" 0

# 6. Evidence on PASS only.
evidence="$work_tmp/evidence.md"
rr green --expect-head "$short" --test-log "$work_tmp/test.log" --evidence-out "$evidence"
expect_status "6: green with evidence exits 0" 0
if [ -f "$evidence" ]; then
  ok "6: evidence written"
  expect_text "6: evidence header" "$(cat "$evidence")" "## Machine evidence (settled; do not re-check)"
  expect_text "6: evidence head" "$(cat "$evidence")" "Head: $head_sha"
  expect_text "6: evidence CI list" "$(cat "$evidence")" "lint=SUCCESS"
  expect_text "6: evidence rows" "$(cat "$evidence")" "RR   ci"
  expect_text "6: evidence log tail" "$(cat "$evidence")" "ok 2 - omega"
else
  bad "6: evidence written" "missing"
fi
rm -f "$evidence"
rr failing --expect-head "$short" --evidence-out "$evidence"
if [ -e "$evidence" ]; then
  bad "6: no evidence on FAIL" "file exists"
else
  ok "6: no evidence on FAIL"
fi
ln -s "$work_tmp/elsewhere" "$work_tmp/link.md"
rr green --expect-head "$short" --evidence-out "$work_tmp/link.md"
expect_status "6: symlinked evidence path exits 2" 2

# 7. Usage.
gate_run green --check review-ready --repo "$checkout" --expect-head "$short"
expect_status "7: missing --pr exits 2" 2
expect_text "7: says both are required" "$err" "needs --pr and --expect-head"
gate_run green --check review-ready --repo "$checkout" --pr 7
expect_status "7: missing --expect-head exits 2" 2
rr green --expect-head "$short" --test-log "$work_tmp/missing.log"
expect_status "7: unreadable --test-log exits 2" 2
gate_run green --check line-cap --repo "$checkout" --test-log "$work_tmp/test.log"
expect_status "7: --test-log without review-ready exits 2" 2
gate_run green --check line-cap --repo "$checkout" --evidence-out "$work_tmp/e.md"
expect_status "7: --evidence-out without review-ready exits 2" 2
gate_run green --check line-cap --repo "$checkout" --comment "$work_tmp/test.log"
expect_status "7: --comment without review-citations exits 2" 2

# 8. gh failures exit 3.
out="$(FAKE_GH_FAIL=1 PATH="$stub_bin:$PATH" FAKE_GH_JSON="$work_tmp/green.json" \
  FAKE_GH_ARGV="$work_tmp/gh.argv" "$BASH" "$gate" --check review-ready --repo "$checkout" \
  --pr 7 --expect-head "$short" 2>"$work_tmp/stderr")"
status=$?
err="$(cat "$work_tmp/stderr")"
expect_status "8: gh failure exits 3" 3
expect_text "8: gh error is shown" "$err" "gh failed: HTTP 404"
rr garbage --expect-head "$short"
expect_status "8: unreadable gh output exits 3" 3

# 9. --help lists both review gates.
out="$("$BASH" "$gate" --help)"
expect_text "9: --help lists review-ready" "$out" "--check review-ready"
expect_text "9: --help lists review-citations" "$out" "--check review-citations"

# 10. --check review-ready --help prints rows and exit codes from the script.
out="$("$BASH" "$gate" --check review-ready --help)"
status=$?
expect_status "10: --check review-ready --help exits 0" 0
expect_text "10: usage line" "$out" "--check review-ready --pr"
expect_text "10: head row" "$out" "Re-read the PR and pass the current head"
expect_text "10: checkout row" "$out" "Check out the PR head before review"
expect_text "10: ci row" "$out" "Every check run is COMPLETED"
expect_text "10: review-ready row" "$out" "No row failed"
expect_text "10: exit 0" "$out" "0  pass"
expect_text "10: exit 1" "$out" "1  any FAIL"
expect_text "10: exit 2" "$out" "2  usage error"
expect_text "10: exit 3" "$out" "3  gh or jq missing"
out="$("$BASH" "$gate" --help --check review-ready)"
status=$?
expect_status "10: --help --check review-ready exits 0" 0
expect_text "10: same help with flags reversed" "$out" "Default named checks:"

# 11. Consumer checkout without kit example files passes review-ready via --config
# and also passes when model-ids is omitted from DEV_LOOP_REVIEW_READY_CHECKS.
consumer_co="$work_tmp/consumer-co"
mkdir -p "$consumer_co/config"
git -C "$consumer_co" init -q
printf '# Consumer\n\nClean.\n' >"$consumer_co/README.md"
printf '%s\n' '{"lanes":{"coding":{"entries":[{"agent":"one","model":"model-a"}]}}}' >"$consumer_co/config/agents.json"
printf '%s\n' 'model-a' >"$consumer_co/config/verified.txt"
git -C "$consumer_co" add README.md config
git -C "$consumer_co" -c user.name=t -c user.email=t@example.invalid commit -q -m init
consumer_head="$(git -C "$consumer_co" rev-parse HEAD)"
fixture consumer_green "[$run_ok]" "$consumer_head"

consumer_cfg="$work_tmp/consumer-rr.json"
cat >"$consumer_cfg" <<'JSON'
{
  "line_cap": { "default": 500, "exceptions": [] },
  "model_ids": {
    "config": "config/agents.json",
    "verified_ids": "config/verified.txt"
  }
}
JSON
gate_run consumer_green --check review-ready --repo "$consumer_co" --pr 7 \
  --expect-head "${consumer_head:0:7}" --config "$consumer_cfg"
expect_status "11: consumer without kit templates passes review-ready via --config" 0
expect_text "11: model-ids row passes" "$out" "model-ids"

out="$(PATH="$stub_bin:$PATH" FAKE_GH_JSON="$work_tmp/consumer_green.json" \
  FAKE_GH_ARGV="$work_tmp/gh.argv" DEV_LOOP_REVIEW_READY_CHECKS="line-cap prose-dashes" \
  "$BASH" "$gate" --check review-ready --repo "$consumer_co" --pr 7 \
  --expect-head "${consumer_head:0:7}" 2>"$work_tmp/stderr")"
status=$?
expect_status "11: review-ready without model-ids in list passes without kit templates" 0

# 12. CI mode (DEV_LOOP_CI=1): the current job may be pending, nothing else may.
# rr_env <fixture> <VAR=value>... -- <gate args>
rr_env() {
  local fixture_name="$1" envs=()
  shift
  while [ "$1" != "--" ]; do
    envs+=("$1")
    shift
  done
  shift
  out="$(env ${envs[@]+"${envs[@]}"} PATH="$stub_bin:$PATH" FAKE_GH_JSON="$work_tmp/$fixture_name.json" \
    FAKE_GH_ARGV="$work_tmp/gh.argv" "$BASH" "$gate" "$@" 2>"$work_tmp/stderr")"
  status=$?
  err="$(cat "$work_tmp/stderr")"
}
self_pending='{"__typename":"CheckRun","name":"gate-job","status":"IN_PROGRESS","conclusion":null}'
self_failed='{"__typename":"CheckRun","name":"gate-job","status":"COMPLETED","conclusion":"FAILURE"}'
macos_pending='{"__typename":"CheckRun","name":"macos","status":"IN_PROGRESS","conclusion":null}'
tests_failed='{"__typename":"CheckRun","name":"tests","status":"COMPLETED","conclusion":"FAILURE"}'
spaced_pending='{"__typename":"CheckRun","name":"build (ubuntu, 3.12)","status":"QUEUED","conclusion":null}'
fixture ci_self "[$run_ok,$self_pending]"
fixture ci_self_third "[$run_ok,$self_pending,$macos_pending]"
fixture ci_self_failing "[$run_ok,$self_pending,$tests_failed]"
fixture ci_self_failed "[$run_ok,$self_failed]"
fixture ci_only_self "[$self_pending]"
fixture ci_spaced "[$run_ok,$spaced_pending]"
rr_ci() {
  local fixture_name="$1"
  shift
  rr_env "$fixture_name" DEV_LOOP_CI=1 DEV_LOOP_REVIEW_READY_CHECKS=line-cap "$@" -- \
    --check review-ready --repo "$checkout" --pr 7 --expect-head "$short"
}
rr_ci ci_self GITHUB_JOB=gate-job
expect_status "12: only the current job pending passes" 0
expect_text "12: ci row counts the ignored entry" "$out" "1 checks green, 1 ignored"
rr_ci ci_self_third GITHUB_JOB=gate-job
expect_status "12: a pending third-party check still fails" 1
expect_text "12: names the third-party check" "$out" "1 pending: macos"
rr_ci ci_self_failing GITHUB_JOB=gate-job
expect_status "12: a failing third-party check still fails" 1
expect_text "12: names the failing check" "$out" "1 failing: tests"
rr_ci ci_self_failed GITHUB_JOB=gate-job
expect_status "12: a completed failure on the ignored name still fails" 1
expect_text "12: names the ignored failure" "$out" "1 failing: gate-job"
rr_ci ci_self_failed DEV_LOOP_CI_IGNORE=gate-job
expect_status "12: a completed failure on a listed name still fails" 1
rr_ci ci_only_self GITHUB_JOB=gate-job
expect_status "12: every check ignored fails" 1
expect_text "12: says no other check ran" "$out" "every reported check is ignored"
rr_ci ci_spaced DEV_LOOP_CI_IGNORE="x, build (ubuntu, 3.12)"
expect_status "12: a comma-separated list cannot represent a name that contains a comma" 1
rr_ci ci_spaced DEV_LOOP_CI_IGNORE="build (ubuntu), 3.12"
expect_status "12: a name that only matches part of the check does not ignore it" 1
# A trailing newline must be written with $'\n'; a command substitution
# would strip it and leave a comma-separated string.
ignore_nl="build (ubuntu, 3.12)"$'\n'
rr_ci ci_spaced DEV_LOOP_CI_IGNORE="$ignore_nl"
expect_status "12: a newline-separated name with a comma is ignored while pending" 0
expect_text "12: ci row counts the comma-containing ignored name" "$out" "1 checks green, 1 ignored"
ignore_nl2="x"$'\n'"build (ubuntu, 3.12)"
rr_ci ci_spaced DEV_LOOP_CI_IGNORE="$ignore_nl2"
expect_status "12: a newline-separated list of two names still matches" 0
fixture ci_spaced_one "[$run_ok,{\"__typename\":\"CheckRun\",\"name\":\"build (ubuntu)\",\"status\":\"QUEUED\",\"conclusion\":null}]"
rr_ci ci_spaced_one DEV_LOOP_CI_IGNORE="build (ubuntu)"
expect_status "12: a listed name passes while pending" 0
rr_ci ci_self GITHUB_JOB=other-job
expect_status "12: a different job id does not hide the pending job" 1
rr_ci ci_self DEV_LOOP_CI=2
expect_status "12: a bad DEV_LOOP_CI value exits 2" 2
rr_ci ci_self
expect_status "12: no GITHUB_JOB and no ignore list exits 2" 2
rr_ci ci_self DEV_LOOP_CI_IGNORE=
expect_status "12: an empty ignore list exits 2" 2
rr_ci ci_self DEV_LOOP_CI_IGNORE="a,,b"
expect_status "12: an empty ignore name exits 2" 2
rr_ci ci_self DEV_LOOP_CI_IGNORE="gate-*"
expect_status "12: a wildcard ignore name exits 2" 2
rr_ci ci_self DEV_LOOP_CI_IGNORE="a,b,c,d,e,f"
expect_status "12: more than 5 ignore names exits 2" 2
rr_ci ci_self DEV_LOOP_CI_IGNORE="a,b,c,d,gate-job"
expect_status "12: exactly 5 ignore names is accepted" 0

# 13. CI mode: pull request and head from the Actions environment, explicit checks.
printf '{"pull_request":{"number":7,"head":{"sha":"%s"}}}\n' "$head_sha" >"$work_tmp/event.json"
rm -f "$work_tmp/gh.argv"
rr_env ci_self DEV_LOOP_CI=1 DEV_LOOP_REVIEW_READY_CHECKS=line-cap GITHUB_JOB=gate-job \
  GITHUB_EVENT_PATH="$work_tmp/event.json" GITHUB_REPOSITORY=acme/widgets -- \
  --check review-ready --repo "$checkout"
expect_status "13: pull request and head come from the event file" 0
expect_text "13: gh asked for that pull request in that repository" "$(cat "$work_tmp/gh.argv")" "pr view 7 -R acme/widgets"
rr_env ci_self DEV_LOOP_CI=1 DEV_LOOP_REVIEW_READY_CHECKS=line-cap GITHUB_JOB=gate-job \
  DEV_LOOP_PR=7 DEV_LOOP_EXPECT_HEAD="$short" -- --check review-ready --repo "$checkout"
expect_status "13: DEV_LOOP_PR and DEV_LOOP_EXPECT_HEAD work in CI mode" 0
rr_env ci_self DEV_LOOP_CI=1 DEV_LOOP_REVIEW_READY_CHECKS=line-cap GITHUB_JOB=gate-job -- \
  --check review-ready --repo "$checkout"
expect_status "13: missing pull request and head in CI mode exits 2" 2
expect_text "13: says what is missing" "$err" "needs the pull request number and head"
printf '{"pull_request":{"number":7}}\n' >"$work_tmp/event-nohead.json"
rr_env ci_self DEV_LOOP_CI=1 DEV_LOOP_REVIEW_READY_CHECKS=line-cap GITHUB_JOB=gate-job \
  GITHUB_EVENT_PATH="$work_tmp/event-nohead.json" -- --check review-ready --repo "$checkout"
expect_status "13: an event file without a head exits 2" 2
rr_env ci_self DEV_LOOP_CI=1 GITHUB_JOB=gate-job -- \
  --check review-ready --repo "$checkout" --pr 7 --expect-head "$short"
expect_status "13: CI mode without an explicit check list exits 2" 2
expect_text "13: says the default list is specific" "$err" "specific to this repository"
rr_env ci_self DEV_LOOP_CI=1 DEV_LOOP_REVIEW_READY_CHECKS=" " GITHUB_JOB=gate-job -- \
  --check review-ready --repo "$checkout" --pr 7 --expect-head "$short"
expect_status "13: a blank check list in CI mode exits 2" 2
rr_env ci_self DEV_LOOP_CI=1 DEV_LOOP_REVIEW_READY_CHECKS=line-cap GITHUB_JOB=gate-job \
  GITHUB_REPOSITORY=bad -- --check review-ready --repo "$checkout" --pr 7 --expect-head "$short"
expect_status "13: a bad GITHUB_REPOSITORY exits 2" 2
rr_env green DEV_LOOP_CI=0 -- --check review-ready --repo "$checkout" --pr 7 --expect-head "$short"
expect_status "13: DEV_LOOP_CI=0 keeps the default checks" 0
expect_text "13: default list ran" "$out" "md-links"
rr_env green DEV_LOOP_CI=0 -- --check review-ready --repo "$checkout"
expect_status "13: DEV_LOOP_CI=0 still needs --pr and --expect-head" 2
rr_env green DEV_LOOP_CI=0 GITHUB_JOB=x DEV_LOOP_CI_IGNORE="*" -- \
  --check review-ready --repo "$checkout" --pr 7 --expect-head "$short"
expect_status "13: CI variables are ignored when CI mode is off" 0
out="$("$BASH" "$gate" --check review-ready --help)"
expect_text "13: help documents CI mode" "$out" "DEV_LOOP_CI=1"
expect_text "13: help documents the ignore list" "$out" "DEV_LOOP_CI_IGNORE"
expect_text "13: help documents caller rows" "$out" "DEV_LOOP_CALLER_CHECKS"
expect_text "13: help says the default list is repository specific" "$out" "specific to this repository"

# 14. Caller rows (both modes): recorded on PASS only, validated first.
tab="$(printf '\t')"
caller="$work_tmp/caller.tsv"
printf '# local checks\nlocal-lint%sPASS%sno findings\n\nunit%sSKIP%sno tests changed\n' "$tab" "$tab" "$tab" "$tab" >"$caller"
rr_env green DEV_LOOP_CALLER_CHECKS="$caller" -- \
  --check review-ready --repo "$checkout" --pr 7 --expect-head "$short" --evidence-out "$evidence"
expect_status "14: caller rows pass" 0
expect_text "14: caller row is shown" "$out" "caller:local-lint"
if grep -Eq '^RR +caller:local-lint +PASS +no findings$' "$evidence"; then ok "14: evidence has the caller PASS row"; else bad "14: evidence has the caller PASS row" "missing"; fi
if grep -Eq '^RR +caller:unit +SKIP +no tests changed$' "$evidence"; then ok "14: evidence has the caller SKIP row"; else bad "14: evidence has the caller SKIP row" "missing"; fi
rows_before="$(printf '%s\n' "$out" | grep -c '^RR   head ')"
if [ "$rows_before" = 1 ]; then ok "14: kit rows are not repeated"; else bad "14: kit rows are not repeated" "$rows_before"; fi
printf 'head%sFAIL%scaller says no\n' "$tab" "$tab" >"$work_tmp/caller-shadow.tsv"
rr_env green DEV_LOOP_CALLER_CHECKS="$work_tmp/caller-shadow.tsv" -- \
  --check review-ready --repo "$checkout" --pr 7 --expect-head "$short"
expect_status "14: a FAIL caller row fails the check" 1
expect_text "14: the caller row is namespaced" "$out" "caller:head"
if printf '%s\n' "$out" | grep -Eq '^RR +head +PASS'; then ok "14: the kit head row still passes"; else bad "14: the kit head row still passes" "$out"; fi
rm -f "$evidence"
rr_env green DEV_LOOP_CALLER_CHECKS="$work_tmp/caller-shadow.tsv" -- \
  --check review-ready --repo "$checkout" --pr 7 --expect-head "$short" --evidence-out "$evidence"
if [ -e "$evidence" ]; then bad "14: no evidence with a FAIL caller row" "file exists"; else ok "14: no evidence with a FAIL caller row"; fi
bad_caller() {
  # bad_caller <name> <file>
  rm -f "$evidence" "$work_tmp/gh.argv"
  rr_env green DEV_LOOP_CALLER_CHECKS="$2" -- \
    --check review-ready --repo "$checkout" --pr 7 --expect-head "$short" --evidence-out "$evidence"
  expect_status "14: $1 exits 2" 2
  if [ -e "$evidence" ]; then bad "14: $1 writes nothing" "evidence exists"; else ok "14: $1 writes nothing"; fi
  if [ -e "$work_tmp/gh.argv" ]; then bad "14: $1 stops before gh" "gh was called"; else ok "14: $1 stops before gh"; fi
}
bad_caller "a missing file" "$work_tmp/no-such.tsv"
bad_caller "a directory" "$work_tmp"
ln -s "$caller" "$work_tmp/caller-link.tsv"
bad_caller "a symlink" "$work_tmp/caller-link.tsv"
printf 'only-two%sPASS\n' "$tab" >"$work_tmp/c1.tsv"
bad_caller "a row with two fields" "$work_tmp/c1.tsv"
printf 'a%sPASS%sok%sextra\n' "$tab" "$tab" "$tab" >"$work_tmp/c1b.tsv"
bad_caller "a row with a tab in the reason" "$work_tmp/c1b.tsv"
printf 'bad id%sPASS%sok\n' "$tab" "$tab" >"$work_tmp/c2.tsv"
bad_caller "an id with a space" "$work_tmp/c2.tsv"
printf 'a%sPASS%sok\na%sSKIP%sagain\n' "$tab" "$tab" "$tab" "$tab" >"$work_tmp/c3.tsv"
bad_caller "a repeated id" "$work_tmp/c3.tsv"
printf 'a%smaybe%sok\n' "$tab" "$tab" >"$work_tmp/c4.tsv"
bad_caller "an unknown status" "$work_tmp/c4.tsv"
printf 'a%sPASS%s\n' "$tab" "$tab" >"$work_tmp/c5.tsv"
bad_caller "an empty reason" "$work_tmp/c5.tsv"
printf 'a%sPASS%s%s\n' "$tab" "$tab" "$(awk 'BEGIN { for (i = 0; i < 121; i++) printf "x" }')" >"$work_tmp/c6.tsv"
bad_caller "a 121 character reason" "$work_tmp/c6.tsv"
# shellcheck disable=SC2016
printf 'a%sPASS%shas `tick`\n' "$tab" "$tab" >"$work_tmp/c7.tsv"
bad_caller "a backtick in the reason" "$work_tmp/c7.tsv"
awk -v t="$tab" 'BEGIN { for (i = 0; i < 21; i++) printf "c%d%sPASS%sok\n", i, t, t }' >"$work_tmp/c8.tsv"
bad_caller "21 rows" "$work_tmp/c8.tsv"
awk 'BEGIN { for (i = 0; i < 9000; i++) print "#" }' >"$work_tmp/c9.tsv"
bad_caller "a file over 8192 bytes" "$work_tmp/c9.tsv"
printf 'a%sPASS%sbell\a\n' "$tab" "$tab" >"$work_tmp/c10.tsv"
bad_caller "a control character in the reason" "$work_tmp/c10.tsv"
rr_env ci_self DEV_LOOP_CI=1 DEV_LOOP_REVIEW_READY_CHECKS=line-cap GITHUB_JOB=gate-job \
  DEV_LOOP_CALLER_CHECKS="$caller" -- --check review-ready --repo "$checkout" --pr 7 --expect-head "$short"
expect_status "14: caller rows also work in CI mode" 0

printf 'review-ready tests: %s passed, %s failed\n' "$pass" "$fail"
if [ "$fail" -gt 0 ]; then
  exit 1
fi
exit 0
