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

expect_section_not_has() {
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
    *"$needle"*) bad "$label" "section '$header' unexpectedly contained '$needle'; section was:\n$block" ;;
    *) ok "$label" ;;
  esac
}

expect_section_order() {
  local label="$1"
  local header="$2"
  local first="$3"
  local second="$4"
  local block idx1 idx2
  block="$(printf '%s\n' "$out" | awk -v h="$header" '
    index($0, h) == 1 { in_sec = 1; next }
    in_sec && /^[^ ]/ { exit }
    in_sec { print }
  ')"
  idx1="$(printf '%s\n' "$block" | grep -n -F "$first" | head -n 1 | cut -d: -f1)"
  idx2="$(printf '%s\n' "$block" | grep -n -F "$second" | head -n 1 | cut -d: -f1)"
  if [ -n "$idx1" ] && [ -n "$idx2" ] && [ "$idx1" -lt "$idx2" ]; then
    ok "$label"
  else
    bad "$label" "expected '$first' before '$second' in section '$header'; section was:\n$block"
  fi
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
# Events are intentionally shuffled out of timestamp order across and within files.
cat > "$f1" <<'EOF'
{"v":1,"id":"e12b","ts":"2026-03-01T11:20:00Z","kind":"notify.sent","actor":"runner-1","host":"mac","job":"job-done-derived"}
{"v":1,"id":"e2","ts":"2026-03-01T12:25:00Z","kind":"job.heartbeat","actor":"runner-1","host":"mac","job":"job-working"}
{"v":1,"id":"e1","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-working","lane":"coding","agent":"opencode","repo":"example/widgets","issue":193}
{"v":1,"id":"e3","ts":"2026-03-01T12:20:00Z","kind":"job.queued","actor":"cost-ops","host":"box","job":"job-queued","lane":"docs","repo":"example/widgets"}
{"v":1,"id":"e5","ts":"2026-03-01T12:10:00Z","kind":"job.stopped","actor":"runner-1","host":"mac","job":"job-needs-you","outcome":"stopped","reason":"soft-deny"}
{"v":1,"id":"e4","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-needs-you","lane":"docs","agent":"agy-subscription","repo":"example/widgets"}
{"v":1,"id":"e6","ts":"2026-03-01T11:50:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-failed","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e7","ts":"2026-03-01T11:55:00Z","kind":"job.stopped","actor":"runner-1","host":"mac","job":"job-failed","outcome":"failed","reason":"ci-failed"}
{"v":1,"id":"e9","ts":"2026-03-01T12:14:59Z","kind":"job.heartbeat","actor":"runner-1","host":"mac","job":"job-stale-hb"}
{"v":1,"id":"e8","ts":"2026-03-01T11:40:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-stale-hb","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e10b","ts":"2026-03-01T10:02:05Z","kind":"job.finished","actor":"runner-1","host":"mac","job":"job-done-derived","outcome":"ok","pr":88}
{"v":1,"id":"e10","ts":"2026-03-01T10:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-done-derived","lane":"coding","agent":"opencode","repo":"example/widgets","issue":190}
{"v":1,"id":"e11","ts":"2026-03-01T11:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-done-explicit","lane":"docs","agent":"agy-subscription","repo":"example/widgets"}
{"v":1,"id":"e15","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-hb-exact","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e16","ts":"2026-03-01T12:15:00Z","kind":"job.heartbeat","actor":"runner-1","host":"mac","job":"job-hb-exact"}
{"v":1,"id":"e17","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-handoff-bot","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e18","ts":"2026-03-01T12:05:00Z","kind":"handoff.opened","actor":"opencode","host":"mac","job":"job-handoff-bot","agent":"reviewer","lane":"review"}
{"v":1,"id":"e19","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-handoff-lane-maint","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e20","ts":"2026-03-01T12:05:00Z","kind":"handoff.opened","actor":"opencode","host":"mac","job":"job-handoff-lane-maint","lane":"maintainer"}
{"v":1,"id":"e33","ts":"2026-03-01T12:18:00Z","kind":"job.queued","actor":"cost-ops","host":"box","job":"job-claimed","lane":"coding","repo":"example/widgets"}
{"v":1,"id":"e35","ts":"2026-03-01T11:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-handoff-done-ok","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e36","ts":"2026-03-01T11:05:00Z","kind":"handoff.opened","actor":"opencode","host":"mac","job":"job-handoff-done-ok","agent":"reviewer","reason":"scope-gate"}
EOF

cat > "$f2" <<'EOF'
{"v":1,"id":"e12","ts":"2026-03-01T12:26:00Z","kind":"pr.opened","actor":"runner-1","host":"mac","job":"job-working","pr":101}
{"v":1,"id":"e14","ts":"2026-03-01T11:05:00Z","kind":"job.finished","actor":"runner-1","host":"mac","job":"job-done-explicit","outcome":"ok","duration_s":310}
{"v":1,"id":"e21","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-handoff-default","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e22","ts":"2026-03-01T12:06:00Z","kind":"handoff.opened","actor":"opencode","host":"mac","job":"job-handoff-default"}
{"v":1,"id":"e23","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-handoff-accepted","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e24","ts":"2026-03-01T12:04:00Z","kind":"handoff.opened","actor":"opencode","host":"mac","job":"job-handoff-accepted","agent":"reviewer"}
{"v":1,"id":"e25","ts":"2026-03-01T12:22:00Z","kind":"handoff.accepted","actor":"reviewer","host":"mac","job":"job-handoff-accepted"}
{"v":1,"id":"e26","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-gate-failed","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e27","ts":"2026-03-01T12:08:00Z","kind":"gate.result","actor":"gate","host":"mac","job":"job-gate-failed","outcome":"failed","reason":"ci-failed"}
{"v":1,"id":"e28","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-gate-stopped","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e29","ts":"2026-03-01T12:09:00Z","kind":"gate.result","actor":"gate","host":"mac","job":"job-gate-stopped","outcome":"stopped","reason":"scope-gate"}
{"v":1,"id":"e30","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-gate-ok","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e31","ts":"2026-03-01T12:24:00Z","kind":"job.heartbeat","actor":"runner-1","host":"mac","job":"job-gate-ok"}
{"v":1,"id":"e32","ts":"2026-03-01T12:24:30Z","kind":"gate.result","actor":"gate","host":"mac","job":"job-gate-ok","outcome":"ok"}
{"v":1,"id":"e34","ts":"2026-03-01T12:20:00Z","kind":"job.claimed","actor":"runner-1","host":"mac","job":"job-claimed","agent":"opencode"}
{"v":1,"id":"e37","ts":"2026-03-01T12:27:00Z","kind":"handoff.done","actor":"reviewer","host":"mac","job":"job-handoff-done-ok","outcome":"ok"}
{"v":1,"id":"e38","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-handoff-done-failed","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e39","ts":"2026-03-01T12:01:00Z","kind":"handoff.opened","actor":"opencode","host":"mac","job":"job-handoff-done-failed","agent":"reviewer"}
{"v":1,"id":"e40","ts":"2026-03-01T12:12:00Z","kind":"handoff.done","actor":"reviewer","host":"mac","job":"job-handoff-done-failed","outcome":"failed","reason":"ci-failed"}
{"v":1,"id":"e41","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-handoff-done-stopped","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e42","ts":"2026-03-01T12:01:00Z","kind":"handoff.opened","actor":"opencode","host":"mac","job":"job-handoff-done-stopped","agent":"reviewer"}
{"v":1,"id":"e43","ts":"2026-03-01T12:13:00Z","kind":"handoff.done","actor":"reviewer","host":"mac","job":"job-handoff-done-stopped","outcome":"stopped","reason":"auth"}
{"v":1,"id":"e44","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-order-tie","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e45","ts":"2026-03-01T12:13:00Z","kind":"job.stopped","actor":"runner-1","host":"mac","job":"job-order-tie","outcome":"stopped","reason":"budget-limit"}
{"v":1,"id":"e46","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-handoff-done-stale","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e47","ts":"2026-03-01T12:01:00Z","kind":"handoff.opened","actor":"opencode","host":"mac","job":"job-handoff-done-stale","agent":"reviewer"}
{"v":1,"id":"e48","ts":"2026-03-01T12:14:00Z","kind":"handoff.done","actor":"reviewer","host":"mac","job":"job-handoff-done-stale","outcome":"stale","reason":"timeout"}
{"v":1,"id":"e49","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-stopped-stale","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e50","ts":"2026-03-01T12:16:00Z","kind":"job.stopped","actor":"runner-1","host":"mac","job":"job-stopped-stale","outcome":"stale","reason":"stale-heartbeat"}
{"v":1,"id":"e51","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-finished-stale","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e52","ts":"2026-03-01T12:17:00Z","kind":"job.finished","actor":"runner-1","host":"mac","job":"job-finished-stale","outcome":"stale","reason":"timeout"}
{"v":1,"id":"e53","ts":"2026-03-01T12:00:00Z","kind":"job.started","actor":"runner-1","host":"mac","job":"job-gate-stale","lane":"coding","agent":"opencode","repo":"example/widgets"}
{"v":1,"id":"e54","ts":"2026-03-01T12:18:00Z","kind":"gate.result","actor":"gate","host":"mac","job":"job-gate-stale","outcome":"stale","reason":"stale-heartbeat"}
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

expect_out "working count is 6" "working (6)"
expect_section_has "working has job-working with pr=#101" "working (6)" "job-working"
expect_section_has "working shows issue=#193" "working (6)" "issue=#193"
expect_section_has "working shows pr=#101" "working (6)" "pr=#101"
expect_section_has "working keeps exact-threshold heartbeat job-hb-exact" "working (6)" "job-hb-exact"
expect_section_has "working has handoff.accepted job-handoff-accepted" "working (6)" "job-handoff-accepted"
expect_section_has "working has gate.result(ok) job-gate-ok" "working (6)" "job-gate-ok"
expect_section_has "working has job.claimed job-claimed" "working (6)" "job-claimed"
expect_section_has "working has handoff.done(ok) job-handoff-done-ok" "working (6)" "job-handoff-done-ok"
expect_section_has "handoff.done(ok) resets heartbeat age to 3m 0s" "working (6)" "hb_age=3m 0s"
expect_section_not_has "handoff.done(ok) clears prior scope-gate reason" "working (6)" "reason=scope-gate"
expect_section_order "working orders newest updated_at first" "working (6)" "job-handoff-done-ok" "job-working"
expect_section_order "working orders job-claimed before job-hb-exact" "working (6)" "job-claimed" "job-hb-exact"

expect_out "waiting_on count is 2" "waiting_on (2)"
expect_section_has "waiting_on has job-queued" "waiting_on (2)" "job-queued"
expect_section_has "waiting_on has bot handoff target reviewer" "waiting_on (2)" "job-handoff-bot"
expect_section_has "waiting_on shows waiting_on=reviewer" "waiting_on (2)" "waiting_on=reviewer"
expect_section_order "waiting_on orders newest updated_at first" "waiting_on (2)" "job-queued" "job-handoff-bot"

expect_out "needs_you count is 6" "needs_you (6)"
expect_section_has "needs_you has job-needs-you with soft-deny" "needs_you (6)" "reason=soft-deny"
expect_section_has "needs_you has lane=maintainer handoff" "needs_you (6)" "job-handoff-lane-maint"
expect_section_has "needs_you has default maintainer handoff" "needs_you (6)" "job-handoff-default"
expect_section_has "needs_you has gate.result(stopped)" "needs_you (6)" "job-gate-stopped"
expect_section_has "needs_you has handoff.done(stopped)" "needs_you (6)" "job-handoff-done-stopped"
expect_section_has "needs_you has job-order-tie" "needs_you (6)" "job-order-tie"
expect_section_order "needs_you breaks same-ts tie by job name" "needs_you (6)" "job-handoff-done-stopped" "job-order-tie"
expect_section_order "needs_you orders tied 12:13 before 12:10" "needs_you (6)" "job-order-tie" "job-needs-you"
expect_section_order "needs_you orders 12:09 before 12:06" "needs_you (6)" "job-gate-stopped" "job-handoff-default"

expect_out "failed count is 3" "failed (3)"
expect_section_has "failed has job-failed with ci-failed" "failed (3)" "reason=ci-failed"
expect_section_has "failed has gate.result(failed)" "failed (3)" "job-gate-failed"
expect_section_has "failed has handoff.done(failed)" "failed (3)" "job-handoff-done-failed"
expect_section_order "failed orders newest updated_at first" "failed (3)" "job-handoff-done-failed" "job-gate-failed"

expect_out "stale count is 5" "stale (5)"
expect_section_has "stale has job-stale-hb (1s past threshold)" "stale (5)" "job-stale-hb"
expect_section_has "stale has handoff.done(stale)" "stale (5)" "job-handoff-done-stale"
expect_section_has "stale has job.stopped(stale)" "stale (5)" "job-stopped-stale"
expect_section_has "stale has job.finished(stale)" "stale (5)" "job-finished-stale"
expect_section_has "stale has gate.result(stale)" "stale (5)" "job-gate-stale"
expect_section_has "stale carries [STALE] flag" "stale (5)" "[STALE]"
expect_section_order "stale orders newest updated_at first" "stale (5)" "job-gate-stale" "job-finished-stale"

expect_out "recent finished count is 2" "recent finished (2)"
expect_section_has "finished shows explicit duration 5m 10s" "recent finished (2)" "duration=5m 10s"
expect_section_has "finished shows derived duration 2m 5s despite later notify" "recent finished (2)" "duration=2m 5s"
expect_section_has "finished uses job.finished ts not later notify" "recent finished (2)" "finished=2026-03-01T10:02:05Z"
expect_section_has "finished shows issue=#190" "recent finished (2)" "issue=#190"
expect_section_has "finished shows pr=#88" "recent finished (2)" "pr=#88"
expect_section_not_has "finished excludes outcome=stale job" "recent finished (2)" "job-finished-stale"

# Check --recent 1 limits output using job.finished timestamp, not later notify.sent
run_view /bin/bash "$view_script" \
  --now "2026-03-01T12:30:00Z" \
  --stale-seconds 900 \
  --recent 1 \
  "$f1" "$f2"
expect_status "view with --recent 1 exits 0" 0
expect_out "recent finished limited to 1" "recent finished (1)"
expect_section_has "most recent finished job kept by finished_at" "recent finished (1)" "job-done-explicit"

# Check stdin (-) input
out="$(/bin/bash "$view_script" --now "2026-03-01T12:30:00Z" - < "$f1" 2>"$err_file")"
status=$?
err="$(cat "$err_file")"
expect_status "view reads stdin (-) cleanly" 0
expect_out "stdin view prints working group" "working (2)"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
