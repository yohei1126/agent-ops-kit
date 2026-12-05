#!/usr/bin/env bash
# Tests for scripts/event-record.sh and templates/event-record.schema.json.
# Bash 3.2 compatible. Builds secret-shaped strings at runtime by concatenation.
set -u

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

run_cmd /bin/bash "$record_script"
expect_status "missing subcommand exits 2" 2

run_cmd /bin/bash "$record_script" bogus
expect_status "unknown subcommand exits 2" 2

run_cmd /bin/bash "$record_script" append --kind job.queued --actor bot
expect_status "append missing --host exits 2" 2

run_cmd /bin/bash "$record_script" validate "$work_tmp/does-not-exist.ndjson"
expect_status "validate missing file exits 3" 3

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

printf '== schema refusals via validate and append ==\n'

bad_ndjson="$work_tmp/bad.ndjson"
long_str="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
cat > "$bad_ndjson" <<EOF
{"v":1,"id":"ok-1","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
{"v":1,"id":"bad-2","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot"}
{"v":1,"id":"bad-3","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","extra":"nope"}
{"v":1,"id":"bad-4","ts":"2026-03-01T12:00:00Z","kind":"job.bogus","actor":"bot","host":"h1"}
{"v":1,"id":"bad-5","ts":"2026-03-01T12:00:00Z","kind":"job.stopped","actor":"bot","host":"h1","reason":"made-up"}
{"v":1,"id":"bad-6","ts":"2026-02-30T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1"}
{"v":1,"id":"bad-7","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"bot","host":"h1","head":"xyz1234"}
{"v":1,"id":"bad-8","ts":"2026-03-01T12:00:00Z","kind":"job.queued","actor":"$long_str","host":"h1"}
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

# Also check usage pairing and invalid append flags
out="$(EVENT_STREAM_SINK="$plain_sink" /bin/bash "$record_script" append \
  --kind job.finished --actor bot --host h1 --cost 1.50 2>"$err_file")"
status=$?
err="$(cat "$err_file")"
expect_status "append cost without currency exits 1" 1
expect_err "append cost without currency explains reason" "usage.cost requires usage.currency"

out="$(EVENT_STREAM_SINK="$plain_sink" /bin/bash "$record_script" append \
  --kind job.queued --actor bot --host h1 --head xyz1234 2>"$err_file")"
status=$?
err="$(cat "$err_file")"
expect_status "append bad head exits 1" 1

out="$(EVENT_STREAM_SINK="$plain_sink" /bin/bash "$record_script" append \
  --kind job.queued --actor bot --host h1 --ts 2026-03-01 2>"$err_file")"
status=$?
err="$(cat "$err_file")"
expect_status "append bad ts exits 1" 1

printf '== secret refusals (built at runtime by concatenation) ==\n'

# Build every secret-shaped string by concatenation so no literal prefix exists.
sec_ghp="$(printf '%s%s%s' 'ghp' '_' 'fixturesecret001')"
sec_gho="$(printf '%s%s%s' 'gho' '_' 'fixturesecret002')"
sec_ghs="$(printf '%s%s%s' 'ghs' '_' 'fixturesecret003')"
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

  out="$(EVENT_STREAM_SINK="$plain_sink" /bin/bash "$record_script" append \
    --kind job.queued --actor "$secret_val" --host h1 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
  expect_status "append refuses secret ($label)" 1
  expect_err "append refusal names secret ($label)" "secret-shaped value"
  expect_no_err "append refusal never echoes value ($label)" "$secret_val"

  jq -cn --arg v "$secret_val" \
    '{v:1,id:"sec-1",ts:"2026-03-01T12:00:00Z",kind:"job.queued",actor:$v,host:"h1"}' \
    > "$sec_file"
  run_cmd /bin/bash "$record_script" validate "$sec_file"
  expect_status "validate refuses secret ($label)" 1
  expect_err "validate refusal names secret ($label)" "secret-shaped value"
  expect_no_err "validate refusal never echoes value ($label)" "$secret_val"
}

check_secret_refusal "ghp" "$sec_ghp"
check_secret_refusal "gho" "$sec_gho"
check_secret_refusal "ghs" "$sec_ghs"
check_secret_refusal "github_pat" "$sec_gpat"
check_secret_refusal "xai" "$sec_xai"
check_secret_refusal "sk" "$sec_sk"
check_secret_refusal "akia" "$sec_akia"
check_secret_refusal "xox" "$sec_xox"
check_secret_refusal "pem" "$sec_pem"
check_secret_refusal "bearer" "$sec_bearer"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
