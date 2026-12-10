#!/usr/bin/env bash
# Offline tests for lane fallback and the per-adapter answer probes.
# Every model call is a stub. Bash 3.2 compatible; no docker or network.
# shellcheck disable=SC2016 # literal jq programs use $variables
set -u
unset EVENT_STREAM_EMIT EVENT_STREAM_SINK
TMPDIR=/tmp
export TMPDIR

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
work_tmp="$(mktemp -d "$TMPDIR/lane-probe-test.XXXXXX")"
trap 'rm -rf "$work_tmp"' EXIT
pass=0
fail=0
out=""
err=""
status=0

ok() { pass=$((pass + 1)); printf 'PASS %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
expect_status() {
  if [ "$status" -eq "$2" ]; then ok "$1"; else bad "$1" "expected exit $2, got $status; stderr: $err"; fi
}
expect_has() {
  case "$2" in *"$3"*) ok "$1" ;; *) bad "$1" "missing [$3] in [$2]" ;; esac
}
expect_not_has() {
  case "$2" in *"$3"*) bad "$1" "unexpected [$3] in [$2]" ;; *) ok "$1" ;; esac
}
expect_eq() {
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$3], got [$2]"; fi
}
expect_record_line() {
  if grep -qxF -- "$3" "$2" 2>/dev/null; then ok "$1"; else bad "$1" "missing record line [$3]"; fi
}
expect_reason() {
  expect_status "$1" 1
  expect_eq "$1 reason" "$err" "$2"
  expect_eq "$1 stdout" "$out" ""
}

printf '== lane walk and probe opt-in ==\n'
kit="$work_tmp/kit"
mkdir -p "$kit/scripts/lib" "$kit/scripts/agents/stub" "$kit/scripts/agents/missing-probe"
cp "$repo_root/scripts/agent-launch.sh" "$kit/scripts/"
cp "$repo_root/scripts/lib/agent-config.sh" "$repo_root/scripts/lib/lane-probe.sh" "$kit/scripts/lib/"
cat >"$kit/scripts/agents/stub/run" <<'SH'
#!/usr/bin/env bash
set -u
printf 'RUN\n' >>"$PROBE_TEST_RECORD"
for arg in "$@"; do printf '%s\n' "$arg" >>"$PROBE_TEST_RECORD"; done
printf 'ADAPTER_OK\n'
SH
cat >"$kit/scripts/agents/stub/probe" <<'SH'
#!/usr/bin/env bash
set -u
[ "$#" -eq 2 ] && [ "$1" = "--model" ] || { printf 'no-probe\n' >&2; exit 2; }
printf 'PROBE %s\n' "$2" >>"$PROBE_TEST_RECORD"
case "$2" in
  pass | pass-*) exit 0 ;;
  empty | truncated | quota | credit | auth | timeout | provider-error)
    printf '%s\n' "$2" >&2
    exit 1
    ;;
  *) printf 'provider-error\n' >&2; exit 1 ;;
esac
SH
cp "$kit/scripts/agents/stub/run" "$kit/scripts/agents/missing-probe/run"
chmod +x "$kit/scripts/agents/stub/run" "$kit/scripts/agents/stub/probe" "$kit/scripts/agents/missing-probe/run"

base_config="$work_tmp/base.json"
cat >"$base_config" <<'JSON'
{
  "schema_version": 1,
  "agents": {
    "one": {"adapter":"stub","display":"One","provider":"Provider","who_can_launch":"bot","provisioned":true},
    "two": {"adapter":"stub","display":"Two","provider":"Provider","who_can_launch":"bot","provisioned":true},
    "hand": {"adapter":"stub","display":"Hand","provider":"Provider","who_can_launch":"maintainer","provisioned":true},
    "human": {"adapter":"stub","display":"Human","provider":"Provider","who_can_launch":"maintainer","provisioned":true},
    "unready": {"adapter":"stub","display":"Unready","provider":"Provider","who_can_launch":"bot","provisioned":false},
    "absent": {"adapter":"missing-probe","display":"Absent","provider":"Provider","who_can_launch":"bot","provisioned":true}
  },
  "lanes": {"case": {"entries": [{"agent":"one","model":"pass","model_name":"Pass"}]}}
}
JSON
current_config="$base_config"
make_lane() {
  local name="$1" required="$2" entries="$3" filter
  if [ "$required" = 1 ]; then
    filter='.lanes.case = {quota_probe:"required", entries:$entries}'
  else
    filter='.lanes.case = {entries:$entries}'
  fi
  current_config="$work_tmp/$name.json"
  jq --argjson entries "$entries" "$filter" "$base_config" >"$current_config"
}
record="$work_tmp/record"
run_launch() {
  local tag="$1"
  shift
  : >"$record"
  out="$(AGENT_OPS_KIT_CONFIG="$current_config" PROBE_TEST_RECORD="$record" \
    /bin/bash "$kit/scripts/agent-launch.sh" "$@" 2>"$work_tmp/$tag.err")"
  status=$?
  err="$(cat "$work_tmp/$tag.err")"
}

make_lane valid 1 '[{"agent":"one","model":"pass","model_name":"Pass"}]'
run_launch validate --validate
expect_status "required lane validates" 0
expect_has "validation succeeds" "$out" "VALID=1"
jq '.lanes.case.quota_probe = "sometimes"' "$current_config" >"$work_tmp/invalid-probe.json"
current_config="$work_tmp/invalid-probe.json"
run_launch validate-bad --validate
expect_status "unknown quota_probe value is a config error" 2
expect_has "validation names quota_probe" "$err" 'quota_probe must be "required"'

make_lane off 0 '[{"agent":"one","model":"empty","model_name":"Empty"}]'
run_launch off --lane case --as bot -- repo brief
expect_status "opt-in off preserves adapter launch" 0
expect_not_has "opt-in off sends no probe" "$(cat "$record")" "PROBE empty"
expect_has "opt-in off starts the adapter" "$(cat "$record")" "RUN"
run_launch off-dry --lane case --as bot --dry-run --
expect_status "opt-in off dry-run succeeds" 0
expect_not_has "opt-in off has no probe output" "$out" "PROBE="

make_lane dry 1 '[{"agent":"one","model":"empty","model_name":"Empty"},{"agent":"two","model":"pass-second","model_name":"Second"}]'
run_launch dry --lane case --as bot --dry-run --
expect_status "required dry-run succeeds without a probe" 0
expect_has "required dry-run reports skipped" "$out" "PROBE=skipped"
expect_has "required dry-run keeps static selection" "$out" "MODEL=empty"
expect_eq "required dry-run sends nothing" "$(cat "$record")" ""
run_launch dry-probe --lane case --as bot --dry-run --probe --
expect_status "explicit dry-run probe succeeds" 0
expect_has "explicit dry-run probe reports pass" "$out" "PROBE=pass"
expect_has "explicit dry-run probe selects fallback" "$out" "MODEL=pass-second"
expect_record_line "explicit dry-run probes first entry" "$record" "PROBE empty"
expect_record_line "explicit dry-run probes second entry" "$record" "PROBE pass-second"
expect_not_has "explicit dry-run starts no adapter" "$(cat "$record")" "RUN"

make_lane pass 1 '[{"agent":"one","model":"pass","model_name":"Pass"}]'
run_launch pass --lane case --as bot -- repo brief
expect_status "probe pass launches" 0
expect_record_line "probe pass called the selected model" "$record" "PROBE pass"
expect_has "probe pass reaches the adapter" "$out" "ADAPTER_OK"

for reason in empty truncated quota credit; do
  make_lane "fall-$reason" 1 "[{\"agent\":\"one\",\"model\":\"$reason\",\"model_name\":\"Failure\"},{\"agent\":\"two\",\"model\":\"pass-second\",\"model_name\":\"Second\"}]"
  run_launch "fall-$reason" --lane case --as bot -- repo brief
  expect_status "$reason failure falls through" 0
  expect_has "$reason failure is reported" "$err" "lane case entry 1 (agent one, model $reason) probe: $reason"
  expect_record_line "$reason fallback probes second" "$record" "PROBE pass-second"
  expect_has "$reason fallback launches second" "$out" "ADAPTER_OK"
done

make_lane no-probe 1 '[{"agent":"absent","model":"unavailable","model_name":"Unavailable"},{"agent":"two","model":"pass-second","model_name":"Second"}]'
run_launch no-probe --lane case --as bot -- repo brief
expect_status "missing probe fails closed and falls through" 0
expect_has "missing probe reason is no-probe" "$err" "model unavailable) probe: no-probe"
expect_has "missing probe fallback launches" "$out" "ADAPTER_OK"

make_lane handoff 1 '[{"agent":"hand","model":"handoff-model","model_name":"Handoff","mode":"issue"},{"agent":"two","model":"pass-second","model_name":"Second"}]'
run_launch handoff --lane case --as bot -- repo brief
expect_status "bot skips issue hand-off during fallback" 0
expect_not_has "hand-off is never probed for a bot" "$(cat "$record")" "PROBE handoff-model"
expect_record_line "bot probes the model fallback" "$record" "PROBE pass-second"
expect_has "bot launches the model fallback" "$out" "ADAPTER_OK"

make_lane eligibility 1 '[{"agent":"unready","model":"empty","model_name":"Unready"},{"agent":"human","model":"quota","model_name":"Human"},{"agent":"two","model":"pass-second","model_name":"Second"}]'
run_launch eligibility --lane case --as bot -- repo brief
expect_status "fallback preserves static eligibility" 0
expect_eq "ineligible entries are not probed" "$(grep '^PROBE' "$record")" "PROBE pass-second"

make_lane all-fail 1 '[{"agent":"one","model":"empty","model_name":"Empty"},{"agent":"two","model":"truncated","model_name":"Truncated"},{"agent":"one","model":"quota","model_name":"Quota"},{"agent":"two","model":"credit","model_name":"Credit"},{"agent":"absent","model":"unavailable","model_name":"Unavailable"},{"agent":"one","model":"auth","model_name":"Auth"},{"agent":"two","model":"timeout","model_name":"Timeout"},{"agent":"one","model":"provider-error","model_name":"Provider"}]'
run_launch all-fail --lane case --as bot -- repo brief
expect_status "all failed probes refuse the launch" 1
expect_not_has "all failed probes start no adapter" "$(cat "$record")" "RUN"
index=1
for expected in \
  'one empty empty' \
  'two truncated truncated' \
  'one quota quota' \
  'two credit credit' \
  'absent unavailable no-probe' \
  'one auth auth' \
  'two timeout timeout' \
  'one provider-error provider-error'; do
  IFS=' ' read -r expected_agent expected_model expected_reason <<EOF_EXPECTED
$expected
EOF_EXPECTED
  expect_has "refusal lists tried entry $index" "$err" "lane case entry $index (agent $expected_agent, model $expected_model) probe: $expected_reason"
  index=$((index + 1))
done
expect_has "refusal says no adapter started" "$err" "no adapter started"

printf '== Command Code adapter probe ==\n'
cc_probe="$repo_root/scripts/agents/goat/probe"
cc_ctl="$work_tmp/command-code-control"
cc_bin="$work_tmp/command-code-bin"
mkdir -p "$cc_ctl" "$cc_bin"
fake_key="test-key-not-real-0123456789"
cc_timeout=30
reset_cc() { rm -f "${cc_ctl:?}"/*; }
run_cc() {
  reset_cc
  out="$(PATH="$cc_bin:$PATH" GOAT_CMD=custom-command COMMAND_CODE_API_KEY="$fake_key" \
    COMMAND_CODE_PROBE_TIMEOUT="$cc_timeout" "$cc_probe" --model example/model 2>"$work_tmp/cc.err")"
  status=$?
  err="$(cat "$work_tmp/cc.err")"
}
# The default response is ready; control files override it for failure cases.
cat >"$cc_bin/custom-command" <<SH
#!/usr/bin/env bash
set -u
printf '%s\n' "\$@" >"$cc_ctl/argv"
pwd -P >"$cc_ctl/cwd"
printf '%s\n' "\$HOME" >"$cc_ctl/home"
: >"$cc_ctl/called"
if [ -f "$cc_ctl/hang" ]; then trap '' TERM; while :; do :; done; fi
if [ -f "$cc_ctl/stdout" ]; then cat "$cc_ctl/stdout"; else printf 'ready\n'; fi
if [ -f "$cc_ctl/stderr" ]; then cat "$cc_ctl/stderr" >&2; fi
if [ -f "$cc_ctl/leak" ]; then printf '%s\n' "\$COMMAND_CODE_API_KEY" >&2; fi
if [ -f "$cc_ctl/exit" ]; then exit "\$(cat "$cc_ctl/exit")"; fi
exit 0
SH
chmod +x "$cc_bin/custom-command"
run_cc
expect_status "Command Code probe pass" 0
expect_eq "Command Code probe pass is quiet" "$out$err" ""
for arg in --no-auto-update --no-session --max-turns 1 --model example/model; do
  expect_record_line "Command Code probe passes $arg" "$cc_ctl/argv" "$arg"
done
expect_has "Command Code probe uses a tiny one-word prompt" "$(cat "$cc_ctl/argv")" "Reply with exactly one word: ready."
if [ ! -e "$(cat "$cc_ctl/cwd")" ] && [ ! -e "$(cat "$cc_ctl/home")" ]; then
  ok "Command Code probe removes its throwaway directory"
else
  bad "Command Code probe removes its throwaway directory" "temporary path remains"
fi

run_cc_with_controls() {
  out="$(PATH="$cc_bin:$PATH" GOAT_CMD=custom-command COMMAND_CODE_API_KEY="$fake_key" \
    COMMAND_CODE_PROBE_TIMEOUT="$cc_timeout" "$cc_probe" --model example/model 2>"$work_tmp/cc.err")"
  status=$?
  err="$(cat "$work_tmp/cc.err")"
}
reset_cc
printf ' \n\t\n' >"$cc_ctl/stdout"
run_cc_with_controls
expect_reason "Command Code empty answer" empty
reset_cc
printf '10\n' >"$cc_ctl/exit"
run_cc_with_controls
expect_reason "Command Code exit 10 is credit" credit
reset_cc
printf 'Insufficient credits\n' >"$cc_ctl/stderr"
printf '1\n' >"$cc_ctl/exit"
run_cc_with_controls
expect_reason "Command Code credit diagnostic" credit
reset_cc
printf '8\n' >"$cc_ctl/exit"
run_cc_with_controls
expect_reason "Command Code turn cap is truncated" truncated
reset_cc
printf '401 unauthorized\n' >"$cc_ctl/stderr"
printf '1\n' >"$cc_ctl/exit"
run_cc_with_controls
expect_reason "Command Code auth diagnostic" auth
reset_cc
printf 'quota exhausted\n' >"$cc_ctl/stderr"
printf '1\n' >"$cc_ctl/exit"
run_cc_with_controls
expect_reason "Command Code quota diagnostic" quota
reset_cc
: >"$cc_ctl/hang"
cc_timeout=1
run_cc_with_controls
expect_reason "Command Code probe kills a CLI that ignores TERM" timeout
cc_timeout=30
reset_cc
: >"$cc_ctl/leak"
printf '1\n' >"$cc_ctl/exit"
run_cc_with_controls
expect_reason "Command Code generic provider failure" provider-error
expect_not_has "Command Code never relays credentials" "$out$err" "$fake_key"
reset_cc
out="$(env -u COMMAND_CODE_API_KEY PATH="$cc_bin:$PATH" GOAT_CMD=custom-command \
  "$cc_probe" --model example/model 2>"$work_tmp/cc.err")"
status=$?
err="$(cat "$work_tmp/cc.err")"
expect_reason "Command Code missing credential" auth
if [ ! -e "$cc_ctl/called" ]; then ok "missing credential starts no CLI"; else bad "missing credential starts no CLI" "CLI ran"; fi

printf '== Fireworks adapter probe ==\n'
fw_probe="$repo_root/scripts/agents/opencode/probe"
fw_mock="$work_tmp/fireworks-mock"
fw_bin="$work_tmp/fireworks-bin"
mkdir -p "$fw_mock" "$fw_bin"
cat >"$fw_bin/curl" <<'SH'
#!/usr/bin/env bash
set -u
out_file=""
data_file=""
use_config=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out_file="$2"; shift 2 ;;
    --data-binary) data_file="${2#@}"; shift 2 ;;
    --config) use_config=1; shift 2 ;;
    *) shift ;;
  esac
done
[ "$use_config" = 0 ] || cat >/dev/null
[ -z "$data_file" ] || cp "$data_file" "$MOCK_DIR/request.json"
if [ "${MOCK_CURL_EXIT:-0}" -ne 0 ]; then
  printf 'curl: (%s) request failed\n' "$MOCK_CURL_EXIT" >&2
  exit "$MOCK_CURL_EXIT"
fi
cp "$MOCK_BODY" "$out_file"
printf '%s' "${MOCK_CODE:-200}"
SH
chmod +x "$fw_bin/curl"
export MOCK_DIR="$fw_mock"
export MOCK_CODE=200
export MOCK_CURL_EXIT=0
fw_body() { printf '%s' "$1" >"$fw_mock/body.json"; export MOCK_BODY="$fw_mock/body.json"; }
run_fw() {
  out="$(PATH="$fw_bin:$PATH" FIREWORKS_API_KEY="$fake_key" \
    "$fw_probe" --model fireworks-ai/accounts/fireworks/models/example 2>"$work_tmp/fw.err")"
  status=$?
  err="$(cat "$work_tmp/fw.err")"
  export MOCK_CODE=200 MOCK_CURL_EXIT=0
}
fw_body '{"choices":[{"message":{"content":"ready"},"finish_reason":"stop"}]}'
run_fw
expect_status "Fireworks probe pass" 0
expect_eq "Fireworks probe pass is quiet" "$out$err" ""
if jq -e '.max_tokens == 1 and .reasoning_effort == "none" and .model == "accounts/fireworks/models/example" and .messages[0].content == "Reply with exactly one word: ready.\n"' \
  "$fw_mock/request.json" >/dev/null; then
  ok "Fireworks probe sends one token, thinking off, and the fixed prompt"
else
  bad "Fireworks probe request" "$(cat "$fw_mock/request.json")"
fi
fw_body '{"choices":[{"message":{"content":"r"},"finish_reason":"length"}]}'
run_fw
expect_status "non-empty answer at the one-token cap passes" 0
fw_body '{"choices":[{"message":{"content":""},"finish_reason":"length"}]}'
run_fw
expect_reason "empty answer at the one-token cap fails" empty
fw_body '{"choices":[{"message":{"content":" \n"},"finish_reason":"stop"}]}'
run_fw
expect_reason "whitespace answer is empty" empty
fw_body '{"error":{"message":"quota exhausted"}}'
MOCK_CODE=429 run_fw
expect_reason "Fireworks quota response" quota
fw_body '{"error":{"message":"Insufficient credits"}}'
MOCK_CODE=402 run_fw
expect_reason "Fireworks credit response" credit
fw_body '{"error":{"message":"unauthorized"}}'
MOCK_CODE=401 run_fw
expect_reason "Fireworks auth response" auth
fw_body '{"choices":[]}'
MOCK_CURL_EXIT=28 run_fw
expect_reason "Fireworks curl timeout" timeout
fw_body '{"error":{"message":"provider failed"}}'
MOCK_CODE=500 run_fw
expect_reason "Fireworks provider failure" provider-error
expect_not_has "Fireworks probe never relays credentials" "$out$err" "$fake_key"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
