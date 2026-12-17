#!/usr/bin/env bash
# Tests for scripts/ci-fix-loop.sh. Stub hooks only; no network.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
loop="$repo_root/scripts/ci-fix-loop.sh"

pass=0
fail=0
case_number=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/test_ci_fix_loop.XXXXXX")"
out_file="$work_tmp/stdout"
err_file="$work_tmp/stderr"
out=""
err=""
status=0

trap 'rm -rf "$work_tmp"' EXIT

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
    bad "$1" "expected exit $2, got $status; stderr: $err; stdout: $out"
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

expect_file_contains() {
  if [ -f "$1" ] && grep -F -q -- "$2" "$1"; then
    ok "$3"
  else
    bad "$3" "file $1 missing fixed text: $2"
  fi
}

expect_file_not_contains() {
  if [ -f "$1" ] && grep -F -q -- "$2" "$1"; then
    bad "$3" "file $1 should not contain fixed text: $2"
  else
    ok "$3"
  fi
}

line_count() {
  if [ -f "$1" ]; then
    wc -l <"$1" | tr -d '[:space:]'
  else
    printf '0'
  fi
}

expect_line_count() {
  actual="$(line_count "$1")"
  if [ "$actual" = "$2" ]; then
    ok "$3"
  else
    bad "$3" "expected $2 lines in $1, got $actual"
  fi
}

read_count() {
  if [ -f "$1" ]; then
    cat "$1"
  else
    printf '0'
  fi
}

expect_count() {
  actual="$(read_count "$1")"
  if [ "$actual" = "$2" ]; then
    ok "$3"
  else
    bad "$3" "expected count $2 in $1, got $actual"
  fi
}

new_case() {
  case_number=$((case_number + 1))
  case_dir="$work_tmp/case$case_number"
  mkdir -p "$case_dir"
}

run_loop() {
  : >"$out_file"
  : >"$err_file"
  /bin/bash "$loop" "$@" >"$out_file" 2>"$err_file"
  status=$?
  out="$(cat "$out_file")"
  err="$(cat "$err_file")"
}

write_counter_hook() {
  # <path> <exit-status>
  hook_path="$1"
  hook_status="$2"
  cat >"$hook_path" <<'EOF'
#!/bin/sh
dir=$(dirname "$0")
counter="$dir/$(basename "$0").count"
n=0
if [ -f "$counter" ]; then
  n=$(cat "$counter")
fi
n=$((n + 1))
printf '%s\n' "$n" >"$counter"
EOF
  printf 'exit %s\n' "$hook_status" >>"$hook_path"
  chmod +x "$hook_path"
}

write_agent_hook() {
  cat >"$1" <<'EOF'
#!/bin/sh
dir=$(dirname "$0")
counter="$dir/agent.count"
n=0
if [ -f "$counter" ]; then
  n=$(cat "$counter")
fi
n=$((n + 1))
printf '%s\n' "$n" >"$counter"
prompt=${1:-}
printf '%s\n' "$prompt" >"$dir/agent.arg.$n"
if [ -n "$prompt" ]; then
  cp "$prompt" "$dir/prompt.$n"
fi
if [ -f "$dir/split-tokens" ]; then
  printf 'ci-fix-loop: tokens_in=10\n'
  printf 'ci-fix-loop: tokens_out=32\n'
else
  printf 'ci-fix-loop: tokens=123\n'
fi
exit 0
EOF
  chmod +x "$1"
}

write_increment_prelude() {
  cat >"$1" <<'EOF'
#!/bin/sh
dir=$(dirname "$0")
counter="$dir/$(basename "$0").count"
n=0
if [ -f "$counter" ]; then
  n=$(cat "$counter")
fi
n=$((n + 1))
printf '%s\n' "$n" >"$counter"
EOF
}

json_signature() {
  # <ndjson> <line-number>
  sed -n "$2p" "$1" | sed -n 's/.*"failure_signature":"\([^"]*\)".*/\1/p'
}

printf '== green on the first round ==\n'

new_case
write_counter_hook "$case_dir/local.sh" 0
write_counter_hook "$case_dir/publish.sh" 0
write_counter_hook "$case_dir/ci.sh" 0
write_agent_hook "$case_dir/agent.sh"
write_counter_hook "$case_dir/probe.sh" 0

run_loop --lane lane-green --work-dir "$case_dir/work" \
  --local-check "$case_dir/local.sh" --publish "$case_dir/publish.sh" \
  --ci-wait "$case_dir/ci.sh" --agent "$case_dir/agent.sh" \
  --quota-probe "$case_dir/probe.sh"
expect_status "1: green round exits 0" 0
expect_no_out "1: green round is not a maintainer stop" "ci-fix-loop: STOP"
expect_line_count "$case_dir/work/rounds.ndjson" 1 "1: green round writes one record"
expect_file_contains "$case_dir/work/rounds.ndjson" '"lane":"lane-green"' "1: green record has the lane"
expect_file_contains "$case_dir/work/rounds.ndjson" '"round":1' "1: green record has round 1"
expect_file_contains "$case_dir/work/rounds.ndjson" '"failure_signature":""' "1: green record has an empty signature"
expect_file_contains "$case_dir/work/rounds.ndjson" '"tokens":"unknown"' "1: green record has unknown tokens"
expect_file_contains "$case_dir/work/rounds.ndjson" '"outcome":"green"' "1: green record is green"
expect_count "$case_dir/local.sh.count" 1 "1: local check ran once"
expect_count "$case_dir/publish.sh.count" 1 "1: publish ran once"
expect_count "$case_dir/ci.sh.count" 1 "1: CI wait ran once"
expect_count "$case_dir/agent.count" 0 "1: agent was not called"
expect_count "$case_dir/probe.sh.count" 0 "1: quota probe was not called"

printf '== local failure is fed back, then green ==\n'

new_case
write_increment_prelude "$case_dir/local.sh"
cat >>"$case_dir/local.sh" <<'EOF'
if [ "$n" -eq 1 ]; then
  printf '%s\n' 'ci-fix-loop: step=unit'
  printf '%s\n' 'ERROR unit failure in src/test.sh'
  exit 1
fi
exit 0
EOF
chmod +x "$case_dir/local.sh"
write_counter_hook "$case_dir/publish.sh" 0
write_counter_hook "$case_dir/ci.sh" 0
write_agent_hook "$case_dir/agent.sh"
write_counter_hook "$case_dir/probe.sh" 0

run_loop --lane lane-local --work-dir "$case_dir/work" \
  --local-check "$case_dir/local.sh" --publish "$case_dir/publish.sh" \
  --ci-wait "$case_dir/ci.sh" --agent "$case_dir/agent.sh" \
  --quota-probe "$case_dir/probe.sh"
expect_status "2: repaired local failure exits green" 0
expect_count "$case_dir/local.sh.count" 2 "2: local check ran in both rounds"
expect_count "$case_dir/publish.sh.count" 1 "2: publish only ran after the local pass"
expect_count "$case_dir/ci.sh.count" 1 "2: CI wait only ran after publish"
expect_count "$case_dir/agent.count" 1 "2: agent was called once"
expect_count "$case_dir/probe.sh.count" 1 "2: quota probe ran before feedback"
expect_line_count "$case_dir/work/rounds.ndjson" 2 "2: two round records"
expect_file_contains "$case_dir/work/rounds.ndjson" '"step":"local:unit"' "2: first record names local:unit"
expect_file_contains "$case_dir/work/rounds.ndjson" '"tokens":123' "2: feedback round records agent tokens"
expect_file_contains "$case_dir/prompt.1" 'Failing step: local:unit' "2: prompt names the failing local step"
expect_file_contains "$case_dir/prompt.1" '    ERROR unit failure in src/test.sh' "2: prompt indents the bounded excerpt"
expect_file_contains "$case_dir/prompt.1" 'Do not weaken checks' "2: prompt forbids weakening checks"

printf '== CI failure is fed back, then green ==\n'

new_case
write_counter_hook "$case_dir/local.sh" 0
write_counter_hook "$case_dir/publish.sh" 0
write_increment_prelude "$case_dir/ci.sh"
cat >>"$case_dir/ci.sh" <<'EOF'
if [ "$n" -eq 1 ]; then
  printf '%s\n' 'ERROR compile failure in crate core'
  exit 1
fi
exit 0
EOF
chmod +x "$case_dir/ci.sh"
write_agent_hook "$case_dir/agent.sh"
touch "$case_dir/split-tokens"
write_counter_hook "$case_dir/probe.sh" 0

run_loop --lane lane-ci --work-dir "$case_dir/work" \
  --local-check "$case_dir/local.sh" --publish "$case_dir/publish.sh" \
  --ci-wait "$case_dir/ci.sh" --agent "$case_dir/agent.sh" \
  --quota-probe "$case_dir/probe.sh"
expect_status "3: repaired CI failure exits green" 0
expect_count "$case_dir/publish.sh.count" 2 "3: publish ran once per round"
expect_count "$case_dir/ci.sh.count" 2 "3: CI wait ran once per round"
expect_count "$case_dir/agent.count" 1 "3: agent was called once"
expect_line_count "$case_dir/work/rounds.ndjson" 2 "3: two round records"
expect_file_contains "$case_dir/work/rounds.ndjson" '"stage":"ci"' "3: failing record is the CI stage"
expect_file_contains "$case_dir/prompt.1" 'Failing step: ci' "3: plain CI log is one step named ci"
expect_file_contains "$case_dir/prompt.1" '    ERROR compile failure in crate core' "3: CI prompt includes only the excerpt"
expect_file_contains "$case_dir/work/rounds.ndjson" '"tokens":42' "3: split token counts are summed"

printf '== weakening-guard CI failure ==\n'

new_case
write_counter_hook "$case_dir/local.sh" 0
write_counter_hook "$case_dir/publish.sh" 0
write_increment_prelude "$case_dir/ci.sh"
cat >>"$case_dir/ci.sh" <<'EOF'
if [ "$n" -eq 1 ]; then
  printf 'weakening-guard\tCheck the pull request\t2026-01-01T00:00:00Z weakening-guard: FAIL test-count scripts/example.sh: total test definitions decreased from 4 to 3\n'
  printf 'weakening-guard\tCheck the pull request\t2026-01-01T00:00:01Z weakening-guard: SUMMARY result=FAIL findings=1 base=abcdef123456 head=fedcba987654\n'
  exit 1
fi
exit 0
EOF
chmod +x "$case_dir/ci.sh"
write_agent_hook "$case_dir/agent.sh"
write_counter_hook "$case_dir/probe.sh" 0

run_loop --lane lane-guard --work-dir "$case_dir/work" \
  --local-check "$case_dir/local.sh" --publish "$case_dir/publish.sh" \
  --ci-wait "$case_dir/ci.sh" --agent "$case_dir/agent.sh" \
  --quota-probe "$case_dir/probe.sh"
expect_status "4: repaired weakening-guard failure exits green" 0
expect_file_contains "$case_dir/prompt.1" 'Failing step: weakening-guard' "4: prompt step is weakening-guard"
expect_file_contains "$case_dir/prompt.1" 'weakening-guard: FAIL test-count' "4: prompt includes the weakening failure line"
expect_file_contains "$case_dir/prompt.1" 'weakening-guard: SUMMARY result=FAIL' "4: prompt includes the weakening summary"
expect_file_contains "$case_dir/work/rounds.ndjson" '"step":"weakening-guard"' "4: round record step is weakening-guard"

printf '== weakening-guard step wins over an earlier failure word ==\n'

new_case
write_counter_hook "$case_dir/local.sh" 0
write_counter_hook "$case_dir/publish.sh" 0
write_increment_prelude "$case_dir/ci.sh"
cat >>"$case_dir/ci.sh" <<'EOF'
if [ "$n" -eq 1 ]; then
  printf 'lint\tRun lint\t2026-01-01T00:00:00Z EARLIER_STEP_no failures in cache, 0 errors\n'
  printf 'weakening-guard\tCheck the pull request\t2026-01-01T00:00:01Z weakening-guard: FAIL workflow .github/workflows/example.yml: workflow file changed\n'
  printf 'weakening-guard\tCheck the pull request\t2026-01-01T00:00:02Z weakening-guard: SUMMARY result=FAIL findings=1 base=abcdef123456 head=fedcba987654\n'
  exit 1
fi
exit 0
EOF
chmod +x "$case_dir/ci.sh"
write_agent_hook "$case_dir/agent.sh"
write_counter_hook "$case_dir/probe.sh" 0

run_loop --lane lane-guard2 --work-dir "$case_dir/work" \
  --local-check "$case_dir/local.sh" --publish "$case_dir/publish.sh" \
  --ci-wait "$case_dir/ci.sh" --agent "$case_dir/agent.sh" \
  --quota-probe "$case_dir/probe.sh"
expect_status "4b: repaired weakening-guard failure exits green" 0
expect_file_contains "$case_dir/work/rounds.ndjson" '"step":"weakening-guard"' "4b: guard step is chosen over an earlier failure word"
expect_file_not_contains "$case_dir/prompt.1" 'EARLIER_STEP' "4b: earlier step lines are not fed back"

printf '== a reused work directory starts a fresh record ==\n'

new_case
write_counter_hook "$case_dir/local.sh" 0
write_counter_hook "$case_dir/publish.sh" 0
write_counter_hook "$case_dir/ci.sh" 0
write_agent_hook "$case_dir/agent.sh"
write_counter_hook "$case_dir/probe.sh" 0
mkdir -p "$case_dir/work"
printf '%s\n' '{"lane":"old"}' >"$case_dir/work/rounds.ndjson"

run_loop --lane lane-reuse --work-dir "$case_dir/work" \
  --local-check "$case_dir/local.sh" --publish "$case_dir/publish.sh" \
  --ci-wait "$case_dir/ci.sh" --agent "$case_dir/agent.sh" \
  --quota-probe "$case_dir/probe.sh"
expect_status "4c: green run in a reused work directory exits 0" 0
expect_line_count "$case_dir/work/rounds.ndjson" 1 "4c: reused work directory holds only this run"
expect_file_not_contains "$case_dir/work/rounds.ndjson" '"lane":"old"' "4c: earlier run records are not kept"

printf '== repeated normalized signature stops ==\n'

new_case
write_increment_prelude "$case_dir/local.sh"
cat >>"$case_dir/local.sh" <<'EOF'
if [ "$n" -eq 1 ]; then
  printf '%s\n' '2024-01-01T00:00:00Z ERROR tests failed sha=abcdef123456 run_id=111111'
else
  printf '%s\n' '2025-02-03T04:05:06Z ERROR tests failed sha=fedcba987654 run_id=222222'
fi
exit 1
EOF
chmod +x "$case_dir/local.sh"
write_counter_hook "$case_dir/publish.sh" 0
write_counter_hook "$case_dir/ci.sh" 0
write_agent_hook "$case_dir/agent.sh"
write_counter_hook "$case_dir/probe.sh" 0

run_loop --lane lane-repeat --work-dir "$case_dir/work" \
  --local-check "$case_dir/local.sh" --publish "$case_dir/publish.sh" \
  --ci-wait "$case_dir/ci.sh" --agent "$case_dir/agent.sh" \
  --quota-probe "$case_dir/probe.sh"
expect_status "5: repeated failure exits 3" 3
expect_out "5: repeat stop line" 'ci-fix-loop: STOP reason=repeat lane=lane-repeat round=2'
expect_count "$case_dir/local.sh.count" 2 "5: local check ran twice"
expect_count "$case_dir/agent.count" 1 "5: repeat stops before another agent call"
expect_line_count "$case_dir/work/rounds.ndjson" 2 "5: repeat writes two records"
sig_one="$(json_signature "$case_dir/work/rounds.ndjson" 1)"
sig_two="$(json_signature "$case_dir/work/rounds.ndjson" 2)"
if [ -n "$sig_one" ] && [ "$sig_one" = "$sig_two" ]; then
  ok "5: timestamps and SHAs normalize to the same signature"
else
  bad "5: timestamps and SHAs normalize to the same signature" "round signatures: $sig_one / $sig_two"
fi
expect_file_contains "$case_dir/work/rounds.ndjson" '"outcome":"stopped","stop_reason":"repeat"' "5: second record is a repeat stop"

printf '== different signatures do not stop as repeats ==\n'

new_case
write_increment_prelude "$case_dir/local.sh"
cat >>"$case_dir/local.sh" <<'EOF'
if [ "$n" -eq 1 ]; then
  printf '%s\n' 'ERROR alpha failure'
  exit 1
fi
if [ "$n" -eq 2 ]; then
  printf '%s\n' 'ERROR beta failure'
  exit 1
fi
exit 0
EOF
chmod +x "$case_dir/local.sh"
write_counter_hook "$case_dir/publish.sh" 0
write_counter_hook "$case_dir/ci.sh" 0
write_agent_hook "$case_dir/agent.sh"
write_counter_hook "$case_dir/probe.sh" 0

run_loop --lane lane-distinct --work-dir "$case_dir/work" \
  --local-check "$case_dir/local.sh" --publish "$case_dir/publish.sh" \
  --ci-wait "$case_dir/ci.sh" --agent "$case_dir/agent.sh" \
  --quota-probe "$case_dir/probe.sh"
expect_status "6: distinct failures can repair green" 0
expect_count "$case_dir/local.sh.count" 3 "6: three local rounds ran"
expect_count "$case_dir/agent.count" 2 "6: the same agent command was called in both repair rounds"
sig_one="$(json_signature "$case_dir/work/rounds.ndjson" 1)"
sig_two="$(json_signature "$case_dir/work/rounds.ndjson" 2)"
if [ -n "$sig_one" ] && [ -n "$sig_two" ] && [ "$sig_one" != "$sig_two" ]; then
  ok "6: distinct errors have distinct signatures"
else
  bad "6: distinct errors have distinct signatures" "round signatures: $sig_one / $sig_two"
fi
expect_file_contains "$case_dir/work/rounds.ndjson" '"lane":"lane-distinct","round":1' "6: round 1 keeps the same lane"
expect_file_contains "$case_dir/work/rounds.ndjson" '"lane":"lane-distinct","round":2' "6: round 2 keeps the same lane"
expect_file_not_contains "$case_dir/work/rounds.ndjson" '"stop_reason":"repeat"' "6: no repeat stop for distinct signatures"

printf '== default maximum of five rounds ==\n'

new_case
write_increment_prelude "$case_dir/local.sh"
cat >>"$case_dir/local.sh" <<'EOF'
case "$n" in
  1) detail=one ;;
  2) detail=two ;;
  3) detail=three ;;
  4) detail=four ;;
  *) detail=five ;;
esac
printf 'ERROR distinct %s failure\n' "$detail"
exit 1
EOF
chmod +x "$case_dir/local.sh"
write_counter_hook "$case_dir/publish.sh" 0
write_counter_hook "$case_dir/ci.sh" 0
write_agent_hook "$case_dir/agent.sh"
write_counter_hook "$case_dir/probe.sh" 0

run_loop --lane lane-max --work-dir "$case_dir/work" \
  --local-check "$case_dir/local.sh" --publish "$case_dir/publish.sh" \
  --ci-wait "$case_dir/ci.sh" --agent "$case_dir/agent.sh" \
  --quota-probe "$case_dir/probe.sh"
expect_status "7: five distinct failures exit 4" 4
expect_out "7: max-round stop line" 'reason=max-rounds lane=lane-max round=5'
expect_count "$case_dir/local.sh.count" 5 "7: local check ran five times"
expect_count "$case_dir/agent.count" 4 "7: max-round stop prevents a fifth agent call"
expect_line_count "$case_dir/work/rounds.ndjson" 5 "7: five rounds are recorded"
sed -n 's/.*"failure_signature":"\([^"]*\)".*/\1/p' "$case_dir/work/rounds.ndjson" >"$case_dir/signatures"
signature_lines="$(line_count "$case_dir/signatures")"
signature_unique="$(sort -u "$case_dir/signatures" | wc -l | tr -d '[:space:]')"
if [ "$signature_lines" = 5 ] && [ "$signature_unique" = 5 ]; then
  ok "7: five distinct signatures were recorded"
else
  bad "7: five distinct signatures were recorded" "lines=$signature_lines unique=$signature_unique"
fi

printf '== custom maximum rounds ==\n'

new_case
write_increment_prelude "$case_dir/local.sh"
cat >>"$case_dir/local.sh" <<'EOF'
printf 'ERROR custom failure number %s\n' "$n"
exit 1
EOF
chmod +x "$case_dir/local.sh"
write_counter_hook "$case_dir/publish.sh" 0
write_counter_hook "$case_dir/ci.sh" 0
write_agent_hook "$case_dir/agent.sh"
write_counter_hook "$case_dir/probe.sh" 0

run_loop --lane lane-custom --work-dir "$case_dir/work" \
  --local-check "$case_dir/local.sh" --publish "$case_dir/publish.sh" \
  --ci-wait "$case_dir/ci.sh" --agent "$case_dir/agent.sh" \
  --quota-probe "$case_dir/probe.sh" --max-rounds 2
expect_status "8: custom max-rounds exits 4" 4
expect_out "8: custom stop is round 2" 'reason=max-rounds lane=lane-custom round=2'
expect_count "$case_dir/local.sh.count" 2 "8: local check stopped at the custom maximum"
expect_count "$case_dir/agent.count" 1 "8: only one agent repair was requested"

printf '== quota stop ==\n'

new_case
write_increment_prelude "$case_dir/local.sh"
cat >>"$case_dir/local.sh" <<'EOF'
printf '%s\n' 'ERROR quota candidate failure'
exit 1
EOF
chmod +x "$case_dir/local.sh"
write_counter_hook "$case_dir/publish.sh" 0
write_counter_hook "$case_dir/ci.sh" 0
write_agent_hook "$case_dir/agent.sh"
write_counter_hook "$case_dir/probe.sh" 1

run_loop --lane lane-quota --work-dir "$case_dir/work" \
  --local-check "$case_dir/local.sh" --publish "$case_dir/publish.sh" \
  --ci-wait "$case_dir/ci.sh" --agent "$case_dir/agent.sh" \
  --quota-probe "$case_dir/probe.sh"
expect_status "9: exhausted lane exits 5" 5
expect_out "9: quota stop line" 'reason=quota lane=lane-quota round=1'
expect_count "$case_dir/probe.sh.count" 1 "9: quota probe ran once"
expect_count "$case_dir/agent.count" 0 "9: agent was not called after quota ran out"
expect_file_contains "$case_dir/work/rounds.ndjson" '"outcome":"stopped","stop_reason":"quota"' "9: record is a quota stop"

printf '== infrastructure stop ==\n'

new_case
write_counter_hook "$case_dir/local.sh" 0
write_counter_hook "$case_dir/publish.sh" 0
write_increment_prelude "$case_dir/ci.sh"
cat >>"$case_dir/ci.sh" <<'EOF'
printf '%s\n' 'runner capacity cancelled the job'
exit 2
EOF
chmod +x "$case_dir/ci.sh"
write_agent_hook "$case_dir/agent.sh"
write_counter_hook "$case_dir/probe.sh" 0

run_loop --lane lane-infra --work-dir "$case_dir/work" \
  --local-check "$case_dir/local.sh" --publish "$case_dir/publish.sh" \
  --ci-wait "$case_dir/ci.sh" --agent "$case_dir/agent.sh" \
  --quota-probe "$case_dir/probe.sh"
expect_status "10: ci-wait exit 2 is infra" 6
expect_out "10: infra stop line" 'reason=infra lane=lane-infra round=1'
expect_count "$case_dir/agent.count" 0 "10: infra failure is not fed back"
expect_count "$case_dir/probe.sh.count" 0 "10: infra does not consume a quota probe"
expect_file_contains "$case_dir/work/rounds.ndjson" '"failure_signature":"","tokens":"unknown","outcome":"stopped","stop_reason":"infra"' "10: infra record has no failure signature"

new_case
write_counter_hook "$case_dir/local.sh" 0
write_counter_hook "$case_dir/publish.sh" 0
write_increment_prelude "$case_dir/ci.sh"
cat >>"$case_dir/ci.sh" <<'EOF'
printf '%s\n' 'ci-fix-loop: infra'
exit 1
EOF
chmod +x "$case_dir/ci.sh"
write_agent_hook "$case_dir/agent.sh"
write_counter_hook "$case_dir/probe.sh" 0

run_loop --lane lane-marker --work-dir "$case_dir/work" \
  --local-check "$case_dir/local.sh" --publish "$case_dir/publish.sh" \
  --ci-wait "$case_dir/ci.sh" --agent "$case_dir/agent.sh" \
  --quota-probe "$case_dir/probe.sh"
expect_status "10: explicit infra marker is infra" 6
expect_count "$case_dir/agent.count" 0 "10: marker infra failure is not fed back"

printf '== bounded excerpts for multi-step gh logs ==\n'

new_case
write_counter_hook "$case_dir/local.sh" 0
write_counter_hook "$case_dir/publish.sh" 0
write_increment_prelude "$case_dir/ci.sh"
cat >>"$case_dir/ci.sh" <<'EOF'
if [ "$n" -eq 1 ]; then
  printf 'build\tsetup\t2026-01-01T00:00:00Z OTHER_STEP_SHOULD_NOT_APPEAR\n'
  printf 'build\ttest\t2026-01-01T00:00:01Z FAR_AWAY_UNIQUE_MARKER\n'
  i=1
  while [ "$i" -le 80 ]; do
    printf 'build\ttest\t2026-01-01T00:00:02Z filler line %s with enough text to exceed the byte budget quickly\n' "$i"
    i=$((i + 1))
  done
  printf 'build\ttest\t2026-01-01T00:00:03Z ERROR final failing assertion\n'
  printf 'build\tdeploy\t2026-01-01T00:00:04Z DEPLOY_STEP_SHOULD_NOT_APPEAR\n'
  exit 1
fi
exit 0
EOF
chmod +x "$case_dir/ci.sh"
write_agent_hook "$case_dir/agent.sh"
write_counter_hook "$case_dir/probe.sh" 0

run_loop --lane lane-bounds --work-dir "$case_dir/work" \
  --local-check "$case_dir/local.sh" --publish "$case_dir/publish.sh" \
  --ci-wait "$case_dir/ci.sh" --agent "$case_dir/agent.sh" \
  --quota-probe "$case_dir/probe.sh" \
  --max-excerpt-lines 8 --max-excerpt-bytes 200
expect_status "11: bounded CI failure repairs green" 0
expect_file_contains "$case_dir/prompt.1" 'ERROR final failing assertion' "11: tail of the failing step is present"
expect_file_not_contains "$case_dir/prompt.1" 'OTHER_STEP_SHOULD_NOT_APPEAR' "11: earlier step lines are absent"
expect_file_not_contains "$case_dir/prompt.1" 'DEPLOY_STEP_SHOULD_NOT_APPEAR' "11: later step lines are absent"
expect_file_not_contains "$case_dir/prompt.1" 'FAR_AWAY_UNIQUE_MARKER' "11: far-away lines are truncated away"
sed -n 's/^    //p' "$case_dir/prompt.1" >"$case_dir/excerpt-copy"
excerpt_lines="$(line_count "$case_dir/excerpt-copy")"
excerpt_bytes="$(wc -c <"$case_dir/excerpt-copy" | tr -d '[:space:]')"
if [ "$excerpt_lines" -le 8 ]; then
  ok "11: excerpt respects the line bound"
else
  bad "11: excerpt respects the line bound" "got $excerpt_lines lines"
fi
if [ "$excerpt_bytes" -le 200 ]; then
  ok "11: excerpt respects the byte bound after indentation is removed"
else
  bad "11: excerpt respects the byte bound after indentation is removed" "got $excerpt_bytes bytes"
fi
expect_file_not_contains "$case_dir/prompt.1" 'filler line 1 with enough text' "11: full log is not copied into the prompt"
if grep -q '^```' "$case_dir/prompt.1"; then
  bad "11: prompt does not use a code fence" "found a fence"
else
  ok "11: prompt does not use a code fence"
fi

printf '== line bound independent of byte bound ==\n'

new_case
write_counter_hook "$case_dir/local.sh" 0
write_counter_hook "$case_dir/publish.sh" 0
write_increment_prelude "$case_dir/ci.sh"
cat >>"$case_dir/ci.sh" <<'EOF'
if [ "$n" -eq 1 ]; then
  printf 'build\tsetup\t2026-01-01T00:00:00Z LINE_OTHER_STEP_SECRET\n'
  printf 'build\ttest\t2026-01-01T00:00:01Z LINE_BOUND_AWAY_MARKER\n'
  i=1
  while [ "$i" -le 10 ]; do
    printf 'build\ttest\t2026-01-01T00:00:02Z short filler %s\n' "$i"
    i=$((i + 1))
  done
  printf 'build\ttest\t2026-01-01T00:00:03Z ERROR line bound final failure\n'
  exit 1
fi
exit 0
EOF
chmod +x "$case_dir/ci.sh"
write_agent_hook "$case_dir/agent.sh"
write_counter_hook "$case_dir/probe.sh" 0

run_loop --lane lane-lines --work-dir "$case_dir/work" \
  --local-check "$case_dir/local.sh" --publish "$case_dir/publish.sh" \
  --ci-wait "$case_dir/ci.sh" --agent "$case_dir/agent.sh" \
  --quota-probe "$case_dir/probe.sh" \
  --max-excerpt-lines 3 --max-excerpt-bytes 1000
expect_status "11: line-bound failure repairs green" 0
expect_file_contains "$case_dir/prompt.1" 'ERROR line bound final failure' "11: line-bound tail is present"
expect_file_not_contains "$case_dir/prompt.1" 'LINE_BOUND_AWAY_MARKER' "11: line bound removes older lines even when bytes allow them"
expect_file_not_contains "$case_dir/prompt.1" 'LINE_OTHER_STEP_SECRET' "11: line-bound excerpt still excludes another step"
sed -n 's/^    //p' "$case_dir/prompt.1" >"$case_dir/excerpt-copy"
excerpt_lines="$(line_count "$case_dir/excerpt-copy")"
excerpt_bytes="$(wc -c <"$case_dir/excerpt-copy" | tr -d '[:space:]')"
if [ "$excerpt_lines" -le 3 ]; then
  ok "11: independent line bound is respected"
else
  bad "11: independent line bound is respected" "got $excerpt_lines lines"
fi
if [ "$excerpt_bytes" -le 1000 ]; then
  ok "11: independent line-bound case stays within the byte cap"
else
  bad "11: independent line-bound case stays within the byte cap" "got $excerpt_bytes bytes"
fi

printf '== JSON escaping ==\n'

new_case
write_increment_prelude "$case_dir/local.sh"
cat >>"$case_dir/local.sh" <<'EOF'
printf '%s\n' 'ci-fix-loop: step=step "quoted" \back'
printf '%s\n' 'ERROR quoted step failure'
exit 1
EOF
chmod +x "$case_dir/local.sh"
write_counter_hook "$case_dir/publish.sh" 0
write_counter_hook "$case_dir/ci.sh" 0
write_agent_hook "$case_dir/agent.sh"
write_counter_hook "$case_dir/probe.sh" 0

run_loop --lane 'lane "quoted"' --work-dir "$case_dir/work" \
  --local-check "$case_dir/local.sh" --publish "$case_dir/publish.sh" \
  --ci-wait "$case_dir/ci.sh" --agent "$case_dir/agent.sh" \
  --quota-probe "$case_dir/probe.sh" --max-rounds 1
expect_status "12: quoted step still terminates as max-rounds" 4
expect_file_contains "$case_dir/work/rounds.ndjson" '"lane":"lane \"quoted\""' "12: lane quote is JSON escaped"
expect_file_contains "$case_dir/work/rounds.ndjson" '"step":"local:step \"quoted\" \\back"' "12: step quote and backslash are JSON escaped"

printf '== publish tool error ==\n'

new_case
write_counter_hook "$case_dir/local.sh" 0
write_counter_hook "$case_dir/publish.sh" 1
write_counter_hook "$case_dir/ci.sh" 0
write_agent_hook "$case_dir/agent.sh"
write_counter_hook "$case_dir/probe.sh" 0

run_loop --lane lane-publish --work-dir "$case_dir/work" \
  --local-check "$case_dir/local.sh" --publish "$case_dir/publish.sh" \
  --ci-wait "$case_dir/ci.sh" --agent "$case_dir/agent.sh" \
  --quota-probe "$case_dir/probe.sh"
expect_status "13: publish failure is a tool error" 2
expect_out "13: publish stop line" 'reason=error lane=lane-publish round=1 step=publish'
expect_count "$case_dir/ci.sh.count" 0 "13: CI wait is not called after publish failure"
expect_count "$case_dir/agent.count" 0 "13: publish failure is not fed back"
expect_file_contains "$case_dir/work/rounds.ndjson" '"outcome":"stopped","stop_reason":"error"' "13: publish error is recorded as error"

printf '== usage errors ==\n'

run_loop
expect_status "14: missing all arguments exits 2" 2
expect_no_out "14: usage failure is not a stop finding" 'ci-fix-loop: STOP'

run_loop --lane lane-usage --work-dir "$work_tmp/usage-work" \
  --local-check true --publish true --ci-wait true --agent true --quota-probe true \
  --unknown-flag
expect_status "14: unknown option exits 2" 2

run_loop --lane lane-usage --work-dir "$work_tmp/usage-work" \
  --local-check true --publish true --ci-wait true --agent true --quota-probe true \
  --max-rounds 0
expect_status "14: invalid max-rounds exits 2" 2

printf '%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
