#!/usr/bin/env bash
# Tests for scripts/event-record.sh and templates/event-record.schema.json.
# Bash 3.2 compatible. Builds secret-shaped strings at runtime by concatenation.
set -u
unset EVENT_STREAM_EMIT EVENT_STREAM_SINK

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
record_script="$repo_root/scripts/event-record.sh"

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

run_cmd() {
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

expect_err() {
  case "$err" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stderr missing '$2'; got: $err" ;;
  esac
}

expect_no_err() {
  case "$err" in
    *"$2"*) bad "$1" "stderr must not echo '$2'" ;;
    *) ok "$1" ;;
  esac
}

expect_out() {
  case "$out" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stdout missing '$2'; got: $out" ;;
  esac
}

printf '== help and usage ==\n'

run_cmd /bin/bash "$record_script" --help
expect_status "help exits 0" 0
expect_out "help documents EVENT_STREAM_SINK" "EVENT_STREAM_SINK"
expect_out "help documents exit codes" "Exit codes:"

usage_cases() {
  # label|expected_exit|args...
  run_cmd /bin/bash "$record_script"
  expect_status "usage: missing subcommand exits 2" 2

  run_cmd /bin/bash "$record_script" bogus
  expect_status "usage: unknown subcommand exits 2" 2

  run_cmd /bin/bash "$record_script" append --kind job.queued --actor bot
  expect_status "usage: append missing --host exits 2" 2

  run_cmd /bin/bash "$record_script" append --kind job.queued --host h1
  expect_status "usage: append missing --actor exits 2" 2

  run_cmd /bin/bash "$record_script" append --actor bot --host h1
  expect_status "usage: append missing --kind exits 2" 2

  run_cmd /bin/bash "$record_script" append --kind job.queued --actor bot --host h1 --lane
  expect_status "usage: append option missing value exits 2" 2

  run_cmd /bin/bash "$record_script" append --kind job.queued --actor bot --host h1 --bogus
  expect_status "usage: append unknown option exits 2" 2

  run_cmd /bin/bash "$record_script" append --kind=job.queued --actor bot --host h1
  expect_status "usage: append equals-form option exits 2" 2

  run_cmd /bin/bash "$record_script" append --kind job.queued --actor bot --host h1 extra-pos
  expect_status "usage: append positional arg exits 2" 2

  run_cmd /bin/bash "$record_script" append --kind job.queued --actor "" --host h1
  expect_status "usage: append empty --actor exits 2" 2

  run_cmd /bin/bash "$record_script" append --kind job.queued --actor bot --host ""
  expect_status "usage: append empty --host exits 2" 2

  run_cmd /bin/bash "$record_script" validate --bogus
  expect_status "usage: validate unknown option exits 2" 2

  run_cmd /bin/bash "$record_script" validate "$work_tmp/a.ndjson" "$work_tmp/b.ndjson"
  expect_status "usage: validate two file args exits 2" 2

  run_cmd /bin/bash "$record_script" spool --bogus
  expect_status "usage: spool unknown option exits 2" 2

  run_cmd /bin/bash "$record_script" spool extra-pos
  expect_status "usage: spool positional arg exits 2" 2

  run_cmd /bin/bash "$record_script" validate "$work_tmp/does-not-exist.ndjson"
  expect_status "validate missing file exits 3" 3
}
usage_cases

printf '== valid record of every kind and default file sink ==\n'

state_home="$work_tmp/state-default"
mkdir -p "$state_home"

kinds="job.queued job.claimed job.started job.heartbeat job.finished job.stopped pr.opened gate.result model_check.posted notify.sent handoff.opened handoff.accepted handoff.done"
idx=1
for k in $kinds; do
  if [ "$k" = "job.finished" ]; then
    out="$(XDG_STATE_HOME="$state_home" /bin/bash "$record_script" append \
      --id "evt-$idx" \
      --ts "2026-03-01T12:00:00Z" \
      --kind "$k" \
      --actor "runner-1" \
      --host "mac-workstation" \
      --job "task-1" \
      --lane "coding" \
      --agent "agy-subscription" \
      --model "gemini-4-carbon-medium" \
      --repo "example/widgets" \
      --issue 193 \
      --pr 42 \
      --head "0123456789abcdef" \
      --outcome "ok" \
      --duration-s 120 \
      --input-tokens 1500 \
      --output-tokens 320 \
      --cost 0.0125 \
      --currency "USD" 2>"$err_file")"
  elif [ "$k" = "job.stopped" ]; then
    out="$(XDG_STATE_HOME="$state_home" /bin/bash "$record_script" append \
      --id "evt-$idx" \
      --ts "2026-03-01T12:00:00Z" \
      --kind "$k" \
      --actor "runner-1" \
      --host "mac-workstation" \
      --job "task-2" \
      --outcome "stopped" \
      --reason "soft-deny" 2>"$err_file")"
  else
    out="$(XDG_STATE_HOME="$state_home" /bin/bash "$record_script" append \
      --id "evt-$idx" \
      --ts "2026-03-01T12:00:00Z" \
      --kind "$k" \
      --actor "runner-1" \
      --host "mac-workstation" \
      --job "task-1" 2>"$err_file")"
  fi
  status=$?
  err="$(cat "$err_file")"
  expect_status "append valid kind $k exits 0" 0
  idx=$((idx + 1))
done

default_ndjson="$state_home/agent-ops-kit/events.ndjson"
if [ -f "$default_ndjson" ] && [ "$(wc -l < "$default_ndjson" | tr -d ' ')" -eq 13 ]; then
  ok "default file sink recorded 13 lines"
else
  bad "default file sink recorded 13 lines" "file missing or wrong line count"
fi

run_cmd /bin/bash "$record_script" validate "$default_ndjson"
expect_status "validate accepts all 13 valid kinds from file" 0

out="$(/bin/bash "$record_script" validate - < "$default_ndjson" 2>"$err_file")"
status=$?
err="$(cat "$err_file")"
expect_status "validate accepts valid NDJSON from stdin" 0

# Generated id and ts when omitted
gen_sink="$work_tmp/generated.ndjson"
out="$(EVENT_STREAM_SINK="file:$gen_sink" /bin/bash "$record_script" append \
  --kind job.queued --actor cost-ops --host box-1 --job task-gen 2>"$err_file")"
status=$?
err="$(cat "$err_file")"
expect_status "append with generated id and ts exits 0" 0
run_cmd /bin/bash "$record_script" validate "$gen_sink"
expect_status "generated id and ts validate cleanly" 0

printf '== explicit file sink and executable sink ==\n'

plain_sink="$work_tmp/plain.ndjson"
out="$(EVENT_STREAM_SINK="$plain_sink" /bin/bash "$record_script" append \
  --id "evt-plain-1" --ts "2026-03-01T12:05:00Z" \
  --kind job.started --actor runner --host host-1 --job job-plain 2>"$err_file")"
status=$?
err="$(cat "$err_file")"
expect_status "plain path file sink exits 0" 0
if [ -f "$plain_sink" ] && grep -Fq '"evt-plain-1"' "$plain_sink"; then
  ok "plain path file sink received record"
else
  bad "plain path file sink received record" "missing line in $plain_sink"
fi

hyphen_dir="$work_tmp/hyphen-sink-dir"
mkdir -p "$hyphen_dir"
out="$(cd "$hyphen_dir" && EVENT_STREAM_SINK="-hyphen.ndjson" /bin/bash "$record_script" append \
  --id "evt-hyphen-1" --ts "2026-03-01T12:05:10Z" \
  --kind job.started --actor runner --host host-1 2>"$err_file")"
status=$?
err="$(cat "$err_file")"
expect_status "hyphen-prefixed file sink exits 0" 0
if [ -z "$err" ]; then
  ok "hyphen-prefixed file sink prints no dirname/mkdir errors"
else
  bad "hyphen-prefixed file sink prints no dirname/mkdir errors" "stderr: $err"
fi
if [ -f "$hyphen_dir/-hyphen.ndjson" ] && grep -Fq '"evt-hyphen-1"' "$hyphen_dir/-hyphen.ndjson"; then
  ok "hyphen-prefixed file sink received record"
else
  bad "hyphen-prefixed file sink received record" "missing record"
fi
out="$(cd "$hyphen_dir" && EVENT_STREAM_SINK="file:-hyphen-sub/events.ndjson" /bin/bash "$record_script" append \
  --id "evt-hyphen-2" --ts "2026-03-01T12:05:11Z" \
  --kind job.started --actor runner --host host-1 2>"$err_file")"
status=$?
err="$(cat "$err_file")"
expect_status "hyphen-prefixed subdir file sink exits 0" 0
if [ -f "$hyphen_dir/-hyphen-sub/events.ndjson" ] && grep -Fq '"evt-hyphen-2"' "$hyphen_dir/-hyphen-sub/events.ndjson"; then
  ok "hyphen-prefixed subdir file sink received record"
else
  bad "hyphen-prefixed subdir file sink received record" "missing record"
fi

exec_out="$work_tmp/exec-received.ndjson"
exec_ok="$work_tmp/exec_ok.sh"
cat > "$exec_ok" <<EOF
#!/usr/bin/env bash
cat >> "$exec_out"
EOF
chmod +x "$exec_ok"

out="$(EVENT_STREAM_SINK="exec:$exec_ok" /bin/bash "$record_script" append \
  --id "evt-exec-1" --ts "2026-03-01T12:06:00Z" \
  --kind pr.opened --actor runner --host host-1 --job job-exec --pr 77 2>"$err_file")"
status=$?
err="$(cat "$err_file")"
expect_status "executable sink exits 0" 0
if [ -f "$exec_out" ] && grep -Fq '"evt-exec-1"' "$exec_out"; then
  ok "executable sink received validated line on stdin"
else
  bad "executable sink received validated line on stdin" "missing line in $exec_out"
fi

printf '== failing sink spooling and --strict ==\n'

spool_home="$work_tmp/state-spool"
mkdir -p "$spool_home"
exec_fail="$work_tmp/exec_fail.sh"
cat > "$exec_fail" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$exec_fail"

out="$(XDG_STATE_HOME="$spool_home" EVENT_STREAM_SINK="exec:$exec_fail" \
  /bin/bash "$record_script" append \
  --id "evt-spool-1" --ts "2026-03-01T12:07:00Z" \
  --kind notify.sent --actor runner --host host-1 2>"$err_file")"
status=$?
err="$(cat "$err_file")"
expect_status "failing sink without --strict exits 0" 0
expect_err "failing sink prints warning" "warning: sink failed, spooled line"

out="$(XDG_STATE_HOME="$spool_home" /bin/bash "$record_script" spool 2>"$err_file")"
status=$?
err="$(cat "$err_file")"
expect_status "spool listing exits 0" 0
expect_out "spool lists spooled record" '"evt-spool-1"'

out="$(XDG_STATE_HOME="$spool_home" EVENT_STREAM_SINK="exec:$exec_fail" \
  /bin/bash "$record_script" append \
  --id "evt-spool-2" --ts "2026-03-01T12:08:00Z" \
  --kind notify.sent --actor runner --host host-1 --strict 2>"$err_file")"
status=$?
err="$(cat "$err_file")"
expect_status "failing sink with --strict exits non-zero (1)" 1
expect_err "strict sink failure reports error" "sink failed (strict mode)"

out="$(XDG_STATE_HOME="$spool_home" /bin/bash "$record_script" spool 2>"$err_file")"
status=$?
expect_out "spool also contains strict failed record" '"evt-spool-2"'

unwriteable_home="$work_tmp/state-unwriteable"
mkdir -p "$unwriteable_home/agent-ops-kit/events.spool.ndjson"
out="$(XDG_STATE_HOME="$unwriteable_home" EVENT_STREAM_SINK="exec:$exec_fail" \
  /bin/bash "$record_script" append \
  --id "evt-spool-fail" --ts "2026-03-01T12:09:00Z" \
  --kind notify.sent --actor runner --host host-1 2>"$err_file")"
status=$?
err="$(cat "$err_file")"
expect_status "failing sink and failing spool exits non-zero (1)" 1
expect_err "spool write failure reports error" "could not write spool file"

exec_bad_home="$work_tmp/state-exec-bad"
mkdir -p "$exec_bad_home"
non_exec_file="$work_tmp/non_exec.sh"
printf '%s\n' '#!/usr/bin/env bash' 'exit 0' > "$non_exec_file"

for bad_sink_case in \
  "internal-function|usage" \
  "shell-builtin|eval" \
  "leading-hyphen|-v" \
  "directory|$work_tmp" \
  "non-executable|$non_exec_file"
do
  bs_label="${bad_sink_case%%|*}"
  bs_target="${bad_sink_case#*|}"
  out="$(XDG_STATE_HOME="$exec_bad_home" EVENT_STREAM_SINK="exec:$bs_target" \
    /bin/bash "$record_script" append \
    --id "evt-bad-exec-$bs_label" --ts "2026-03-01T12:09:30Z" \
    --kind notify.sent --actor runner --host host-1 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
  expect_status "exec sink rejects $bs_label without --strict (spools, exits 0)" 0
  expect_err "exec sink $bs_label prints spool warning" "warning: sink failed, spooled line"

  out="$(XDG_STATE_HOME="$exec_bad_home" EVENT_STREAM_SINK="exec:$bs_target" \
    /bin/bash "$record_script" append \
    --id "evt-bad-exec-strict-$bs_label" --ts "2026-03-01T12:09:31Z" \
    --kind notify.sent --actor runner --host host-1 --strict 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
  expect_status "exec sink rejects $bs_label with --strict (exits 1)" 1
  expect_err "exec sink $bs_label --strict reports error" "sink failed (strict mode)"
done

out="$(XDG_STATE_HOME="$exec_bad_home" /bin/bash "$record_script" spool 2>"$err_file")"
status=$?
expect_out "spool captured rejected exec sink internal-function" '"evt-bad-exec-internal-function"'
expect_out "spool captured rejected exec sink shell-builtin" '"evt-bad-exec-shell-builtin"'
expect_out "spool captured rejected exec sink leading-hyphen" '"evt-bad-exec-leading-hyphen"'

printf '== schema refusals via validate and append ==\n'

bad_ndjson="$work_tmp/bad.ndjson"
str_65="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
str_129="${str_65}${str_65}"
str_129="${str_129:0:129}"
str_141="${str_129}aaaaaaaaaaaa"
hex_41="0123456789abcdef0123456789abcdef012345678"

cat > "$bad_ndjson" <<EOF
{"v":1,"id":"ok-1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
{"v":1,"id":"bad-2","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot"}
{"v":1,"id":"bad-3","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","extra":"nope"}
{"v":1,"id":"bad-4","ts":"2026-03-01T12:00:00Z","kind":"job.bogus","actor":"bot","host":"h1"}
{"v":1,"id":"bad-5","ts":"2026-03-01T12:00:00Z","kind":"job.stopped","actor":"bot","host":"h1","reason":"made-up"}
{"v":1,"id":"bad-6","ts":"2026-02-30T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
{"v":1,"id":"bad-7","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","head":"xyz1234"}
{"v":1,"id":"bad-8","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"$str_65","host":"h1"}
not-json
EOF

run_cmd /bin/bash "$record_script" validate "$bad_ndjson"
expect_status "validate bad NDJSON exits 1" 1
expect_err "line 2 missing required field" "line 2: missing required field: host"
expect_err "line 3 unknown field" "line 3: unknown field: extra"
expect_err "line 4 bad kind" "line 4: bad kind"
expect_err "line 5 bad reason" "line 5: bad reason"
expect_err "line 6 bad ts" "line 6: bad ts"
expect_err "line 7 bad head" "line 7: bad head format"
expect_err "line 8 string too long" "line 8: actor exceeds max length"
expect_err "line 9 invalid JSON" "line 9: invalid JSON"

# Table-driven validate refusal matrix covering every schema constraint.
validate_case_file="$work_tmp/validate-case.ndjson"
check_validate_refusal() {
  local label="$1"
  local expected_msg="$2"
  local payload="$3"
  printf '%s\n' "$payload" > "$validate_case_file"
  run_cmd /bin/bash "$record_script" validate "$validate_case_file"
  expect_status "validate refusal ($label)" 1
  expect_err "validate message ($label)" "$expected_msg"
}

while IFS='|' read -r label expected_msg payload; do
  [ -n "$label" ] || continue
  check_validate_refusal "$label" "$expected_msg" "$payload"
done <<EOF
non-object-array|record must be a JSON object|[]
non-object-string|record must be a JSON object|"str"
empty-line|empty line|   
missing-v|missing required field: v|{"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
missing-id|missing required field: id|{"v":1,"ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
missing-ts|missing required field: ts|{"v":1,"id":"r1","kind":"job.queued","actor":"bot","host":"h1"}
missing-kind|missing required field: kind|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","actor":"bot","host":"h1"}
missing-actor|missing required field: actor|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","host":"h1"}
missing-host|missing required field: host|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot"}
null-actor|missing required field: actor|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":null,"host":"h1"}
v-zero|v must be integer 1|{"v":0,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
v-two|v must be integer 1|{"v":2,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
v-string|v must be integer 1|{"v":"1","id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
v-float|v must be integer 1|{"v":1.5,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
id-empty|id is too short|{"v":1,"id":"","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
id-too-long|id exceeds max length|{"v":1,"id":"$str_129","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
id-bad-charset|bad id format|{"v":1,"id":"bad id","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
id-trailing-lf|bad id format|{"v":1,"id":"ok-id\n","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
ts-bad-shape|bad ts|{"v":1,"id":"r1","ts":"2026-03-01","kind":"job.queued","actor":"bot","host":"h1"}
ts-nonleap-feb29|bad ts|{"v":1,"id":"r1","ts":"2026-02-29T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
ts-century-nonleap|bad ts|{"v":1,"id":"r1","ts":"1900-02-29T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
ts-apr31|bad ts|{"v":1,"id":"r1","ts":"2026-04-31T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
ts-hour24|bad ts|{"v":1,"id":"r1","ts":"2026-03-01T24:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
ts-sec60|bad ts|{"v":1,"id":"r1","ts":"2026-03-01T12:00:60Z","kind":"job.queued","actor":"bot","host":"h1"}
ts-trailing-lf|bad ts|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z\n","kind":"job.queued","actor":"bot","host":"h1"}
kind-number|bad kind|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":123,"actor":"bot","host":"h1"}
actor-empty|actor is too short|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"","host":"h1"}
actor-bad-charset|bad actor format|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bad actor","host":"h1"}
actor-trailing-lf|bad actor format|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot\n","host":"h1"}
actor-tab|bad actor format|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot\t1","host":"h1"}
host-empty|host is too short|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":""}
host-too-long|host exceeds max length|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"$str_129"}
host-bad-charset|bad host format|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"bad host"}
host-trailing-lf|bad host format|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1\n"}
job-empty|job is too short|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","job":""}
job-too-long|job exceeds max length|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","job":"$str_129"}
job-bad-charset|bad job format|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","job":"bad job"}
lane-empty|lane is too short|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","lane":""}
lane-too-long|lane exceeds max length|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","lane":"$str_65"}
lane-bad-charset|bad lane format|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","lane":"bad lane"}
agent-empty|agent is too short|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","agent":""}
agent-too-long|agent exceeds max length|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","agent":"$str_65"}
agent-bad-charset|bad agent format|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","agent":"bad agent"}
model-empty|model is too short|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","model":""}
model-too-long|model exceeds max length|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","model":"$str_129"}
model-bad-charset|bad model format|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","model":"bad model"}
repo-too-short|repo is too short|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","repo":"ab"}
repo-too-long|repo exceeds max length|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","repo":"a/$str_141"}
repo-no-slash|bad repo format|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","repo":"noslash"}
repo-two-slashes|bad repo format|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","repo":"a/b/c"}
repo-trailing-lf|bad repo format|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","repo":"a/b\n"}
issue-zero|issue must be >= 1|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","issue":0}
issue-float|issue must be an integer|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","issue":1.5}
issue-str|issue must be an integer|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","issue":"1"}
pr-zero|pr must be >= 1|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","pr":0}
pr-float|pr must be an integer|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","pr":1.5}
head-too-short|head is too short|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","head":"012345"}
head-too-long|head exceeds max length|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","head":"$hex_41"}
head-trailing-lf|bad head format|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","head":"0123456\n"}
outcome-bad|bad outcome|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.finished","actor":"bot","host":"h1","outcome":"maybe"}
outcome-num|bad outcome|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.finished","actor":"bot","host":"h1","outcome":1}
duration-neg|duration_s must be >= 0|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.finished","actor":"bot","host":"h1","duration_s":-1}
duration-float|duration_s must be an integer|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.finished","actor":"bot","host":"h1","duration_s":1.5}
usage-not-object|usage must be an object|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.finished","actor":"bot","host":"h1","usage":"bad"}
usage-unknown-key|unknown field in usage: extra|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.finished","actor":"bot","host":"h1","usage":{"extra":1}}
usage-cost-only|usage.cost requires usage.currency|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.finished","actor":"bot","host":"h1","usage":{"cost":1.5}}
usage-currency-only|usage.currency requires usage.cost|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.finished","actor":"bot","host":"h1","usage":{"currency":"USD"}}
usage-in-neg|usage.input_tokens must be >= 0|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.finished","actor":"bot","host":"h1","usage":{"input_tokens":-1}}
usage-out-float|usage.output_tokens must be an integer|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.finished","actor":"bot","host":"h1","usage":{"output_tokens":1.5}}
usage-cost-neg|usage.cost must be >= 0|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.finished","actor":"bot","host":"h1","usage":{"cost":-0.1,"currency":"USD"}}
usage-currency-short|usage.currency is too short|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.finished","actor":"bot","host":"h1","usage":{"cost":1,"currency":"US"}}
usage-currency-lower|bad usage.currency format|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.finished","actor":"bot","host":"h1","usage":{"cost":1,"currency":"usd"}}
usage-currency-lf|usage.currency exceeds max length (3)|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.finished","actor":"bot","host":"h1","usage":{"cost":1,"currency":"USD\n"}}
usage-currency-2ch-lf|bad usage.currency format|{"v":1,"id":"r1","ts":"2026-03-01T12:00:00Z","kind":"job.finished","actor":"bot","host":"h1","usage":{"cost":1,"currency":"US\n"}}
EOF

# Duplicate id check across lines
cat > "$validate_case_file" <<'EOF'
{"v":1,"id":"dup-1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
{"v":1,"id":"dup-1","ts":"2026-03-01T12:01:00Z","kind":"job.started","actor":"bot","host":"h1"}
EOF
run_cmd /bin/bash "$record_script" validate "$validate_case_file"
expect_status "validate refusal (duplicate-id)" 1
expect_err "validate message (duplicate-id)" "line 2: duplicate id"

# Standalone schema alignment for calendar dates (leap vs non-leap)
schema_file="$repo_root/templates/event-record.schema.json"
schema_ts_pat="$(jq -r '.properties.ts.pattern' "$schema_file")"
if jq -ne --arg p "$schema_ts_pat" '
  ($p | sub("^\\^"; "\\A") | sub("\\$$"; "\\z")) as $q
  | ("2024-02-29T12:00:00Z" | test($q))
    and ("2000-02-29T00:00:00Z" | test($q))
    and (("2026-02-29T12:00:00Z" | test($q)) | not)
    and (("2026-02-30T12:00:00Z" | test($q)) | not)
    and (("1900-02-29T12:00:00Z" | test($q)) | not)
    and (("2026-04-31T12:00:00Z" | test($q)) | not)
    and (("2026-03-01T24:00:00Z" | test($q)) | not)
    and (("2026-03-01T12:00:60Z" | test($q)) | not)
' >/dev/null 2>&1; then
  ok "schema ts pattern aligns with calendar-aware date-time validation"
else
  bad "schema ts pattern aligns with calendar-aware date-time validation" "schema regex failed calendar cases"
fi

# Table-driven append refusal matrix
check_append_refusal() {
  local label="$1"
  local expected_msg="$2"
  shift 2
  out="$(EVENT_STREAM_SINK="$plain_sink" /bin/bash "$record_script" append "$@" 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
  expect_status "append refusal ($label)" 1
  expect_err "append message ($label)" "$expected_msg"
}

check_append_refusal "id-too-long" "id exceeds max length" --kind job.queued --actor bot --host h1 --id "$str_129"
check_append_refusal "id-bad-charset" "bad id format" --kind job.queued --actor bot --host h1 --id "bad id"
check_append_refusal "id-trailing-lf" "bad id format" --kind job.queued --actor bot --host h1 --id $'ok-id\n'
check_append_refusal "ts-bad-shape" "bad ts" --kind job.queued --actor bot --host h1 --ts "2026-03-01"
check_append_refusal "ts-nonleap-feb29" "bad ts" --kind job.queued --actor bot --host h1 --ts "2026-02-29T12:00:00Z"
check_append_refusal "ts-apr31" "bad ts" --kind job.queued --actor bot --host h1 --ts "2026-04-31T12:00:00Z"
check_append_refusal "ts-trailing-lf" "bad ts" --kind job.queued --actor bot --host h1 --ts $'2026-03-01T12:00:00Z\n'
check_append_refusal "kind-bogus" "bad kind" --kind job.bogus --actor bot --host h1
check_append_refusal "actor-too-long" "actor exceeds max length" --kind job.queued --actor "$str_65" --host h1
check_append_refusal "actor-bad-charset" "bad actor format" --kind job.queued --actor "bad actor" --host h1
check_append_refusal "actor-trailing-lf" "bad actor format" --kind job.queued --actor $'bot\n' --host h1
check_append_refusal "host-too-long" "host exceeds max length" --kind job.queued --actor bot --host "$str_129"
check_append_refusal "host-bad-charset" "bad host format" --kind job.queued --actor bot --host "bad host"
check_append_refusal "host-trailing-lf" "bad host format" --kind job.queued --actor bot --host $'h1\n'
check_append_refusal "job-too-long" "job exceeds max length" --kind job.queued --actor bot --host h1 --job "$str_129"
check_append_refusal "job-bad-charset" "bad job format" --kind job.queued --actor bot --host h1 --job "bad job"
check_append_refusal "lane-too-long" "lane exceeds max length" --kind job.queued --actor bot --host h1 --lane "$str_65"
check_append_refusal "lane-bad-charset" "bad lane format" --kind job.queued --actor bot --host h1 --lane "bad lane"
check_append_refusal "agent-too-long" "agent exceeds max length" --kind job.queued --actor bot --host h1 --agent "$str_65"
check_append_refusal "agent-bad-charset" "bad agent format" --kind job.queued --actor bot --host h1 --agent "bad agent"
check_append_refusal "model-too-long" "model exceeds max length" --kind job.queued --actor bot --host h1 --model "$str_129"
check_append_refusal "model-bad-charset" "bad model format" --kind job.queued --actor bot --host h1 --model "bad model"
check_append_refusal "repo-too-short" "repo is too short" --kind job.queued --actor bot --host h1 --repo "ab"
check_append_refusal "repo-too-long" "repo exceeds max length" --kind job.queued --actor bot --host h1 --repo "a/$str_141"
check_append_refusal "repo-bad-format" "bad repo format" --kind job.queued --actor bot --host h1 --repo "noslash"
check_append_refusal "repo-trailing-lf" "bad repo format" --kind job.queued --actor bot --host h1 --repo $'a/b\n'
check_append_refusal "issue-zero" "issue must be >= 1" --kind job.queued --actor bot --host h1 --issue 0
check_append_refusal "issue-leading-zero" "issue must be an integer >= 1" --kind job.queued --actor bot --host h1 --issue 01
check_append_refusal "issue-nonint" "issue must be an integer >= 1" --kind job.queued --actor bot --host h1 --issue 1.5
check_append_refusal "pr-zero" "pr must be >= 1" --kind job.queued --actor bot --host h1 --pr 0
check_append_refusal "pr-leading-zero" "pr must be an integer >= 1" --kind job.queued --actor bot --host h1 --pr 02
check_append_refusal "pr-nonint" "pr must be an integer >= 1" --kind job.queued --actor bot --host h1 --pr abc
check_append_refusal "head-too-short" "head is too short" --kind job.queued --actor bot --host h1 --head 012345
check_append_refusal "head-too-long" "head exceeds max length" --kind job.queued --actor bot --host h1 --head "$hex_41"
check_append_refusal "head-nonhex" "bad head format" --kind job.queued --actor bot --host h1 --head xyz1234
check_append_refusal "head-trailing-lf" "bad head format" --kind job.queued --actor bot --host h1 --head $'0123456\n'
check_append_refusal "outcome-bad" "bad outcome" --kind job.finished --actor bot --host h1 --outcome maybe
check_append_refusal "reason-bad" "bad reason" --kind job.stopped --actor bot --host h1 --reason made-up
check_append_refusal "duration-neg" "duration_s must be an integer >= 0" --kind job.finished --actor bot --host h1 --duration-s -1
check_append_refusal "duration-leading-zero" "duration_s must be an integer >= 0" --kind job.finished --actor bot --host h1 --duration-s 00
check_append_refusal "input-tokens-neg" "input_tokens must be an integer >= 0" --kind job.finished --actor bot --host h1 --input-tokens -1
check_append_refusal "input-tokens-leading-zero" "input_tokens must be an integer >= 0" --kind job.finished --actor bot --host h1 --input-tokens 05
check_append_refusal "output-tokens-float" "output_tokens must be an integer >= 0" --kind job.finished --actor bot --host h1 --output-tokens 1.5
check_append_refusal "output-tokens-leading-zero" "output_tokens must be an integer >= 0" --kind job.finished --actor bot --host h1 --output-tokens 00
check_append_refusal "cost-neg" "cost must be a non-negative number" --kind job.finished --actor bot --host h1 --cost -0.5 --currency USD
check_append_refusal "cost-trailing-lf" "cost must be a non-negative number" --kind job.finished --actor bot --host h1 --cost $'1.0\nbad' --currency USD
check_append_refusal "cost-no-currency" "usage.cost requires usage.currency" --kind job.finished --actor bot --host h1 --cost 1.50
check_append_refusal "currency-no-cost" "usage.currency requires usage.cost" --kind job.finished --actor bot --host h1 --currency USD
check_append_refusal "currency-short" "usage.currency is too short" --kind job.finished --actor bot --host h1 --cost 1.50 --currency US
check_append_refusal "currency-lower" "bad usage.currency format" --kind job.finished --actor bot --host h1 --cost 1.50 --currency usd
check_append_refusal "currency-trailing-lf" "usage.currency exceeds max length (3)" --kind job.finished --actor bot --host h1 --cost 1.50 --currency $'USD\n'
check_append_refusal "currency-2ch-trailing-lf" "bad usage.currency format" --kind job.finished --actor bot --host h1 --cost 1.50 --currency $'US\n'

printf '== secret refusals (built at runtime by concatenation) ==\n'

# Build every secret-shaped string by concatenation so no literal prefix exists.
sec_ghp="$(printf '%s%s%s' 'ghp' '_' 'fixturesecret001')"
sec_gho="$(printf '%s%s%s' 'gho' '_' 'fixturesecret002')"
sec_ghu="$(printf '%s%s%s' 'ghu' '_' 'fixturesecret011')"
sec_ghs="$(printf '%s%s%s' 'ghs' '_' 'fixturesecret003')"
sec_ghr="$(printf '%s%s%s' 'ghr' '_' 'fixturesecret012')"
sec_gpat="$(printf '%s%s%s%s' 'github' '_' 'pat' '_fixturesecret004')"
sec_xai="$(printf '%s%s%s' 'xai' '-' 'fixturesecret005')"
sec_sk="$(printf '%s%s%s' 'sk' '-' 'fixturesecret006')"
sec_akia="$(printf '%s%s%s' 'AK' 'IA' 'FIXTURESECRET007')"
sec_xox="$(printf '%s%s%s' 'xo' 'xb-' 'fixturesecret008')"
sec_pem="$(printf '%s%s%s' '-----' 'BEGIN ' 'PRIVATE KEY-----')"
sec_bearer="$(printf '%s %s' 'Bearer' 'fixturesecret010')"

check_secret_refusal() {
  local label="$1"
  local secret_val="$2"
  local sec_file="$work_tmp/sec-$label.ndjson"
  local sec_id_file="$work_tmp/sec-id-$label.ndjson"

  out="$(EVENT_STREAM_SINK="$plain_sink" /bin/bash "$record_script" append \
    --kind job.queued --actor "$secret_val" --host h1 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
  expect_status "append refuses secret in actor ($label)" 1
  expect_err "append refusal names secret in actor ($label)" "secret-shaped value"
  expect_no_err "append refusal never echoes actor value ($label)" "$secret_val"

  out="$(EVENT_STREAM_SINK="$plain_sink" /bin/bash "$record_script" append \
    --id "$secret_val" --kind job.queued --actor bot --host h1 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
  expect_status "append refuses secret in id ($label)" 1
  expect_err "append refusal names secret in id ($label)" "secret-shaped value"
  expect_no_err "append refusal never echoes id value ($label)" "$secret_val"

  jq -cn --arg v "$secret_val" \
    '{v:1,id:"sec-1",ts:"2026-03-01T12:00:00Z",kind:"job.queued",actor:$v,host:"h1"}' \
    > "$sec_file"
  run_cmd /bin/bash "$record_script" validate "$sec_file"
  expect_status "validate refuses secret in actor ($label)" 1
  expect_err "validate refusal names secret in actor ($label)" "secret-shaped value"
  expect_no_err "validate refusal never echoes actor value ($label)" "$secret_val"

  jq -cn --arg v "$secret_val" \
    '{v:1,id:$v,ts:"2026-03-01T12:00:00Z",kind:"job.queued",actor:"bot",host:"h1"}' \
    > "$sec_id_file"
  run_cmd /bin/bash "$record_script" validate "$sec_id_file"
  expect_status "validate refuses secret in id ($label)" 1
  expect_err "validate refusal names secret in id ($label)" "secret-shaped value"
  expect_no_err "validate refusal never echoes id value ($label)" "$secret_val"
}

check_secret_refusal "ghp" "$sec_ghp"
check_secret_refusal "gho" "$sec_gho"
check_secret_refusal "ghu" "$sec_ghu"
check_secret_refusal "ghs" "$sec_ghs"
check_secret_refusal "ghr" "$sec_ghr"
check_secret_refusal "github_pat" "$sec_gpat"
check_secret_refusal "xai" "$sec_xai"
check_secret_refusal "sk" "$sec_sk"
check_secret_refusal "akia" "$sec_akia"
check_secret_refusal "xox" "$sec_xox"
check_secret_refusal "pem" "$sec_pem"
check_secret_refusal "bearer" "$sec_bearer"

# JSON-escaped secret-shaped object keys must not bypass scanning or echo decoded keys.
esc_key_ghu="$(printf '%s\\u005f%s' 'ghu' 'fixturesecret011')"
esc_key_ghr="$(printf '%s\\u005f%s' 'ghr' 'fixturesecret012')"
esc_key_bearer="$(printf '%s\\u0020%s' 'Bearer' 'fixturesecret010')"

esc_top_file="$work_tmp/sec-esc-top-key.ndjson"
printf '{"v":1,"id":"sec-k1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","%s":1}\n' "$esc_key_ghu" > "$esc_top_file"
run_cmd /bin/bash "$record_script" validate "$esc_top_file"
expect_status "validate refuses JSON-escaped secret top-level key" 1
expect_err "validate names secret for escaped top-level key" "secret-shaped value"
expect_no_err "validate never echoes decoded top-level key" "$sec_ghu"

esc_usage_file="$work_tmp/sec-esc-usage-key.ndjson"
printf '{"v":1,"id":"sec-k2","ts":"2026-03-01T12:00:00Z","kind":"job.finished","actor":"bot","host":"h1","usage":{"%s":1}}\n' "$esc_key_ghr" > "$esc_usage_file"
run_cmd /bin/bash "$record_script" validate "$esc_usage_file"
expect_status "validate refuses JSON-escaped secret usage key" 1
expect_err "validate names secret for escaped usage key" "secret-shaped value"
expect_no_err "validate never echoes decoded usage key" "$sec_ghr"

esc_bearer_file="$work_tmp/sec-esc-bearer-key.ndjson"
printf '{"v":1,"id":"sec-k3","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","%s":1}\n' "$esc_key_bearer" > "$esc_bearer_file"
run_cmd /bin/bash "$record_script" validate "$esc_bearer_file"
expect_status "validate refuses JSON-escaped Bearer key" 1
expect_err "validate names secret for escaped Bearer key" "secret-shaped value"
expect_no_err "validate never echoes decoded Bearer key" "$sec_bearer"

# Untrusted argument error paths must never echo secret-shaped strings.
check_usage_no_echo() {
  local label="$1"
  local secret_val="$2"
  local expected_exit="$3"
  shift 3
  run_cmd /bin/bash "$record_script" "$@"
  expect_status "no-echo ($label)" "$expected_exit"
  expect_no_err "never echoes secret ($label)" "$secret_val"
}

check_usage_no_echo "append equals-option" "$sec_ghp" 2 append "--actor=$sec_ghp" --kind job.queued --host h1
check_usage_no_echo "append positional" "$sec_xai" 2 append "$sec_xai"
check_usage_no_echo "append trailing positional" "$sec_ghu" 2 append --kind job.queued --actor bot --host h1 "$sec_ghu"
check_usage_no_echo "validate unknown option" "$sec_gho" 2 validate "--file=$sec_gho"
check_usage_no_echo "validate missing file" "$sec_ghr" 3 validate "$sec_ghr"
check_usage_no_echo "spool unknown option" "$sec_ghs" 2 spool "--bad=$sec_ghs"
check_usage_no_echo "spool positional" "$sec_sk" 2 spool "$sec_sk"
check_usage_no_echo "unknown subcommand" "$sec_gpat" 2 "$sec_gpat"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
