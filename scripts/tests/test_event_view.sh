#!/usr/bin/env bash
# Tests for scripts/event-view.sh.
# Uses fixture NDJSON files only. No network, read-only. Bash 3.2 compatible.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
view_script="$repo_root/scripts/event-view.sh"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/event-test.XXXXXX")" || exit 1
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

run_view() {
  : > "$err_file"
  out="$("$@" 2>"$err_file")"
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

expect_out() {
  case "$out" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stdout missing '$2'; got:\n$out" ;;
  esac
}

expect_section_has() {
  local label="$1"
  local header="$2"
  local needle="$3"
  local block
  block="$(printf '%s\n' "$out" | awk -v h="$header" '
    index($0, h) == 1 { in_sec = 1; next }
    in_sec && /^[^ ]/ { exit }
    in_sec { print }
  ')"
  case "$block" in
    *"$needle"*) ok "$label" ;;
    *) bad "$label" "section '$header' missing '$needle'; section was:\n$block" ;;
  esac
}

printf '== help and error handling ==\n'

run_view /bin/bash "$view_script" --help
expect_status "help exits 0" 0
expect_out "help states read-only" "read-only"

run_view /bin/bash "$view_script" --bogus
expect_status "unknown flag exits 2" 2

run_view /bin/bash "$view_script" --stale-seconds abc "$work_tmp/none.ndjson"
expect_status "non-numeric --stale-seconds exits 2" 2

run_view /bin/bash "$view_script" "$work_tmp/missing.ndjson"
expect_status "missing input file exits 3" 3

bad_file="$work_tmp/bad.ndjson"
printf '%s\n' '{bad-json' > "$bad_file"
run_view /bin/bash "$view_script" "$bad_file"
expect_status "invalid NDJSON input exits 1" 1

printf '== grouping, durations, and stale flag across two fixture files ==\n'

f1="$work_tmp/events-part1.ndjson"
f2="$work_tmp/events-part2.ndjson"

# Fixed reference clock: 2026-03-01T12:30:00Z, stale threshold 900s (15m).
cat > "$f1" <<'EOF'
{"v":1,"id":"e1","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-working","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e2","ts":"2026-03-01T12:25:00Z","kind":"job.heartbeat","actor":"runner-1","host":"mac","job":"job-working"}
{"v":1,"id":"e3","ts":"2026-03-01T12:20:00Z","kind":"job.queued","actor":"cost-ops","host":"box","job":"job-queued","lane":"docs","repo":"example/widgets"}
{"v":1,"id":"e4","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-needs-you","lane":"docs","agent":"agy-subscription","repo":"example/widgets"}
{"v":1,"id":"e5","ts":"2026-03-01T12:10:00Z","kind":"job.stopped","actor":"runner-1","host":"mac","job":"job-needs-you","outcome":"stopped","reason":"soft-deny"}
{"v":1,"id":"e6","ts":"2026-03-01T11:50:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-failed","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e7","ts":"2026-03-01T11:55:00Z","kind":"job.stopped","actor":"runner-1","host":"mac","job":"job-failed","outcome":"failed","reason":"ci-failed"}
{"v":1,"id":"e8","ts":"2026-03-01T11:40:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-stale-hb","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e9","ts":"2026-03-01T11:45:00Z","kind":"job.heartbeat","actor":"runner-1","host":"mac","job":"job-stale-hb"}
{"v":1,"id":"e10","ts":"2026-03-01T10:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-done-derived","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e11","ts":"2026-03-01T11:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-done-explicit","lane":"docs","agent":"agy-subscription","repo":"example/widgets"}
EOF

cat > "$f2" <<'EOF'
{"v":1,"id":"e12","ts":"2026-03-01T12:26:00Z","kind":"pr.opened","actor":"runner-1","host":"mac","job":"job-working","pr":101}
{"v":1,"id":"e13","ts":"2026-03-01T10:02:05Z","kind":"job.finished","actor":"runner-1","host":"mac","job":"job-done-derived","outcome":"ok","pr":88}
{"v":1,"id":"e14","ts":"2026-03-01T11:05:00Z","kind":"job.finished","actor":"runner-1","host":"mac","job":"job-done-explicit","outcome":"ok","duration_s":310}
EOF

before_ck="$(cksum "$f1" "$f2")"

run_view /bin/bash "$view_script" \
  --now "2026-03-01T12:30:00Z" \
  --stale-seconds 900 \
  "$f1" "$f2"
expect_status "view exits 0 on multi-file fixture" 0

after_ck="$(cksum "$f1" "$f2")"
if [ "$before_ck" = "$after_ck" ]; then
  ok "view never modifies input files"
else
  bad "view never modifies input files" "checksum changed"
fi

expect_out "working count is 1" "working (1)"
expect_section_has "working has job-working with pr=#101" "working (1)" "job-working"
expect_section_has "working shows pr=#101" "working (1)" "pr=#101"

expect_out "waiting_on count is 1" "waiting_on (1)"
expect_section_has "waiting_on has job-queued" "waiting_on (1)" "job-queued"

expect_out "needs_you count is 1" "needs_you (1)"
expect_section_has "needs_you has job-needs-you with soft-deny" "needs_you (1)" "reason=soft-deny"

expect_out "failed count is 1" "failed (1)"
expect_section_has "failed has job-failed with ci-failed" "failed (1)" "reason=ci-failed"

expect_out "stale count is 1" "stale (1)"
expect_section_has "stale has job-stale-hb" "stale (1)" "job-stale-hb"
expect_section_has "stale carries [STALE] flag" "stale (1)" "[STALE]"

expect_out "recent finished count is 2" "recent finished (2)"
expect_section_has "finished shows explicit duration 5m 10s" "recent finished (2)" "duration=5m 10s"
expect_section_has "finished shows derived duration 2m 5s" "recent finished (2)" "duration=2m 5s"
expect_section_has "finished shows pr=#88" "recent finished (2)" "pr=#88"

# Check --recent 1 limits output
run_view /bin/bash "$view_script" \
  --now "2026-03-01T12:30:00Z" \
  --stale-seconds 900 \
  --recent 1 \
  "$f1" "$f2"
expect_status "view with --recent 1 exits 0" 0
expect_out "recent finished limited to 1" "recent finished (1)"
expect_section_has "most recent finished job kept" "recent finished (1)" "job-done-explicit"

# Check stdin (-) input
out="$(/bin/bash "$view_script" --now "2026-03-01T12:30:00Z" - < "$f1" 2>"$err_file")"
status=$?
err="$(cat "$err_file")"
expect_status "view reads stdin (-) cleanly" 0
expect_out "stdin view prints working group" "working (1)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
