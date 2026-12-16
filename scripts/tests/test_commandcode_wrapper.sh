#!/usr/bin/env bash
# Tests for scripts/commandcode-wrapper.sh with a stub agent binary only.
# No test starts a real session or touches the network: the stub sits at
# an absolute path and GOAT_CMD points at it. Every waiting test is
# bounded, so a hang cannot wedge the suite. Bash 3.2 compatible.
# shellcheck disable=SC2016 # awk programs and grep patterns in single quotes
set -u
unset EVENT_STREAM_EMIT EVENT_STREAM_SINK

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
wrapper="$repo_root/scripts/commandcode-wrapper.sh"
adapter="$repo_root/scripts/agents/goat/run"
agent_probe="$repo_root/scripts/agents/goat/probe"

pass=0
fail=0
work_tmp="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/test_commandcode_wrapper.XXXXXX")" && pwd -P)"
trap 'rm -rf "$work_tmp"' EXIT
# No test reads the real consumer config.
export AGENT_OPS_KIT_CONFIG="$work_tmp/no-such-config.json"

ok() {
  pass=$((pass + 1))
  printf 'PASS %s\n' "$1"
}

bad() {
  fail=$((fail + 1))
  printf 'FAIL %s: %s\n' "$1" "$2"
}

# The wrapper and the adapter run the agent under a narrowed environment,
# so the stub cannot read test variables. Its logs and control files live
# at fixed paths baked in here. One line per invocation goes to the
# invocations log: the full argv joined by a unit separator, with newlines
# inside an argument encoded as record separators so one invocation stays
# one line. One line per invocation goes to the env log: the child
# environment names in the same order.
ctl="$work_tmp/ctl"
invlog="$work_tmp/ctl/invocations"
envlog="$work_tmp/ctl/env-names"
mkdir -p "$ctl" "$work_tmp/bin"
us="$(printf '\037')"
cat >"$work_tmp/bin/cmd" <<SH
#!/bin/sh
sep='$us'
line="\$0"
for a in "\$@"; do
  enc=\$(printf '%s' "\$a" | tr '\n' '\036')
  line="\$line\$sep\$enc"
done
printf '%s\n' "\$line" >>"$invlog"
env | sed 's/=.*//' | LC_ALL=C sort | tr '\n' "\$sep" >>"$envlog"
printf '\n' >>"$envlog"
if [ "\${1:-}" = "--no-auto-update" ] && [ "\${2:-}" = "status" ]; then
  if [ -f "$ctl/status-hang" ]; then
    sleep 15
    exit 0
  fi
  if [ -f "$ctl/status-fail" ]; then
    printf 'stub status failure\n' >&2
    exit 3
  fi
  if [ -f "$ctl/status-badjson" ]; then
    printf 'this is not json\n'
    exit 0
  fi
  if [ -f "$ctl/status-unauth" ]; then
    printf '{"authenticated":false,"version":"x","user":"stub-user","model":"m","context_window":1}\n'
  else
    printf '{"authenticated":true,"version":"x","user":"stub-user","model":"m","context_window":1}\n'
  fi
  exit 0
fi
if [ "\${1:-}" = "-p" ]; then
  if [ -f "$ctl/write-path" ]; then
    printf 'edited\n' >>"\$(cat "$ctl/write-path")"
  fi
  if [ -f "$ctl/run-out" ]; then
    cat "$ctl/run-out"
  fi
  exit 0
fi
exit 0
SH
chmod +x "$work_tmp/bin/cmd"
stub="$work_tmp/bin/cmd"
secret="fake-wrapper-key-456"
pinned="moonshotai/kimi-k3.1-pro"

# run_bounded <seconds> <command...>: runs one wrapper invocation with a
# wall-clock bound, so a hung wrapper or agent cannot wedge the suite.
run_bounded() {
  bound=$1
  shift
  out=""
  err=""
  status=0
  bounded_killed=0
  "$@" >"$work_tmp/out" 2>"$work_tmp/err" &
  bounded_pid=$!
  bounded_waited=0
  while kill -0 "$bounded_pid" 2>/dev/null; do
    if [ "$bounded_waited" -ge "$bound" ]; then
      kill "$bounded_pid" 2>/dev/null || true
      bounded_killed=1
      break
    fi
    sleep 1
    bounded_waited=$((bounded_waited + 1))
  done
  wait "$bounded_pid" 2>/dev/null || status=$?
  out="$(cat "$work_tmp/out")"
  err="$(cat "$work_tmp/err")"
}

expect_status() {
  if [ "$status" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "expected exit $2, got $status${bounded_killed:+ (killed by the test bound)}; out: $out err: $err"
  fi
}

expect_text() {
  case "$2" in
    *"$3"*) ok "$1" ;;
    *) bad "$1" "missing: $3" ;;
  esac
}

expect_no_text() {
  case "$2" in
    *"$3"*) bad "$1" "unexpected: $3" ;;
    *) ok "$1" ;;
  esac
}

expect_eq() {
  if [ "$2" = "$3" ]; then
    ok "$1"
  else
    bad "$1" "expected: $2; got: $3"
  fi
}

# The invocation log is one line per invocation with fields split by the
# unit separator (byte 31), so awk can assert on every argument of every
# invocation.
invocation_count() {
  if [ -f "$invlog" ]; then
    awk 'END { print NR }' "$invlog"
  else
    printf '0\n'
  fi
}

run_invocation_count() {
  if [ -f "$invlog" ]; then
    awk 'BEGIN { FS = sprintf("%c", 31) }
      $2 == "-p" { n = n + 1 }
      END { print n + 0 }' "$invlog"
  else
    printf '0\n'
  fi
}

status_invocation_count() {
  if [ -f "$invlog" ]; then
    awk 'BEGIN { FS = sprintf("%c", 31) }
      $2 == "--no-auto-update" && $3 == "status" { n = n + 1 }
      END { print n + 0 }' "$invlog"
  else
    printf '0\n'
  fi
}

run_model_id() {
  if [ -f "$invlog" ]; then
    awk 'BEGIN { FS = sprintf("%c", 31) }
      $2 == "-p" {
        for (i = 2; i < NF; i++)
          if ($i == "--model") { print $(i + 1); exit }
      }' "$invlog"
  fi
}

git_c() {
  git -c user.name=t -c user.email=t@example.invalid "$@"
}

main_repo="$work_tmp/main"
mkdir -p "$main_repo/docs"
git -C "$main_repo" init -q -b main 2>/dev/null || {
  git -C "$main_repo" init -q
  git -C "$main_repo" symbolic-ref HEAD refs/heads/main
}
printf 'one\ntwo\nthree\n' >"$main_repo/docs/a.md"
git -C "$main_repo" add .
git_c -C "$main_repo" commit -q -m init
wt="$work_tmp/wt"
git -C "$main_repo" worktree add -q -b feat/topic "$wt"
brief="$work_tmp/brief.md"
printf 'Review the change.\n' >"$brief"
review_text="$work_tmp/review-text.md"
printf 'VERDICT: PASS\n' >"$review_text"
result="$work_tmp/review.md"

printf '== missing tools and usage ==\n'
run_bounded 15 env GOAT_CMD="$work_tmp/no-such-agent" "$wrapper" --check
expect_status "4: a missing agent binary exits 127" 127
expect_text "4: names the missing binary" "$err" "agent binary not found"
nojq_bin="$work_tmp/nojq-bin"
mkdir -p "$nojq_bin"
ln -s "$(command -v bash)" "$nojq_bin/bash"
# dirname is needed before the jq check: the wrapper resolves its own
# script path first.
ln -s "$(command -v dirname)" "$nojq_bin/dirname"
run_bounded 15 env PATH="$nojq_bin" GOAT_CMD="$stub" "$wrapper" --check
expect_status "4: a missing jq exits 127" 127
expect_text "4: names jq" "$err" "jq is required"

run_bounded 15 env GOAT_CMD="$stub" "$wrapper"
expect_status "5: no arguments exits 2" 2
expect_text "5: suggests the help" "$err" "Try --help."
run_bounded 15 env GOAT_CMD="$stub" "$wrapper" -- "$wt" "$brief" "$result"
expect_status "5: a missing --mode exits 2" 2
run_bounded 15 env GOAT_CMD="$stub" "$wrapper" --mode review -- "$wt" "$brief" "$result"
expect_status "5: a missing --model exits 2" 2
run_bounded 15 env GOAT_CMD="$stub" "$wrapper" --mode shell --model "$pinned" -- "$wt" "$brief" "$result"
expect_status "5: an unknown mode exits 2" 2
run_bounded 15 env GOAT_CMD="$stub" "$wrapper" --mode review --model "$pinned" --bogus -- "$wt" "$brief" "$result"
expect_status "5: an unknown flag exits 2" 2
run_bounded 15 env GOAT_CMD="$stub" "$wrapper" --mode review --model "$pinned" --auth login -- "$wt" "$brief" "$result"
expect_status "5: --auth is refused" 2
run_bounded 15 env GOAT_CMD="$stub" "$wrapper" --mode review --model "$pinned" --yolo -- "$wt" "$brief" "$result"
expect_status "5: --yolo is refused" 2
run_bounded 15 env GOAT_CMD="$stub" "$wrapper" --mode review --model "$pinned" --cmd /bin/sh -- "$wt" "$brief" "$result"
expect_status "5: --cmd is refused" 2
run_bounded 15 env GOAT_CMD="$stub" "$wrapper" --check --mode review
expect_status "5: --check takes no other arguments" 2
run_bounded 15 env GOAT_CMD="$stub" "$wrapper" --mode review --model example/model-x -- "$wt" "$brief" "$result"
expect_status "5: an unpinned model exits 2" 2
run_bounded 15 env GOAT_CMD="$stub" "$wrapper" --mode review --model "Moonshotai/Kimi-K3.1-Pro" -- "$wt" "$brief" "$result"
expect_status "5: a wrong-case model id exits 2" 2
run_bounded 15 env COMMANDCODE_STATUS_TIMEOUT=x GOAT_CMD="$stub" "$wrapper" --check
expect_status "5: a non-digit timeout exits 2 on --check" 2
run_bounded 15 env COMMANDCODE_STATUS_TIMEOUT=x GOAT_CMD="$stub" \
  "$wrapper" --mode review --model "$pinned" -- "$wt" "$brief" "$result"
expect_status "5: a non-digit timeout exits 2 on the run form" 2
run_bounded 15 env COMMANDCODE_STATUS_TIMEOUT=0 GOAT_CMD="$stub" "$wrapper" --check
expect_status "5: a zero timeout exits 2 on --check" 2
for pinned_id in moonshotai/kimi-k3.1-pro deepseek/deepseek-v4-pro deepseek/deepseek-v4.1-flash google/gemini-4-argon; do
  run_bounded 15 env GOAT_CMD="$work_tmp/no-such-agent" "$wrapper" \
    --mode review --model "$pinned_id" -- "$wt" "$brief" "$result"
  expect_status "5: the pinned id $pinned_id passes validation" 127
done
expect_eq "5: no usage or validation error starts the agent" "0" "$(invocation_count)"

printf '== login check ==\n'
run_bounded 15 env GOAT_CMD="$stub" COMMAND_CODE_API_KEY="$secret" "$wrapper" --check
expect_status "1: --check with an authenticated login exits 0" 0
expect_eq "1: --check prints exactly the ok line" "commandcode login: authenticated" "$out"
expect_eq "1: --check prints nothing on stderr" "" "$err"
expect_eq "1: --check starts one status call" "1" "$(invocation_count)"
expect_eq "1: --check starts no model run" "0" "$(run_invocation_count)"

printf '== status refusals ==\n'
touch "$ctl/status-unauth"
run_bounded 15 env GOAT_CMD="$stub" COMMAND_CODE_API_KEY="$secret" "$wrapper" --check
expect_status "2: an unauthenticated status exits 4" 4
expect_text "2: says the login is not verified" "$err" "not verified"
expect_no_text "2: no status content is printed" "$out$err" "stub-user"
expect_eq "2: no model run is started" "0" "$(run_invocation_count)"
rm -f "$ctl/status-unauth"

touch "$ctl/status-fail"
run_bounded 15 env GOAT_CMD="$stub" COMMAND_CODE_API_KEY="$secret" "$wrapper" --check
expect_status "3: a failing status command exits 5" 5
expect_text "3: says the status check failed" "$err" "failed or timed out"
expect_no_text "3: the stub stderr stays in the temp file" "$out$err" "stub status failure"
rm -f "$ctl/status-fail"

touch "$ctl/status-hang"
run_bounded 15 env COMMANDCODE_STATUS_TIMEOUT=2 GOAT_CMD="$stub" \
  COMMAND_CODE_API_KEY="$secret" "$wrapper" --check
expect_status "3: a hanging status command exits 5" 5
expect_eq "3: the wrapper bounds the hang itself" "0" "$bounded_killed"
rm -f "$ctl/status-hang"

touch "$ctl/status-badjson"
run_bounded 15 env GOAT_CMD="$stub" COMMAND_CODE_API_KEY="$secret" "$wrapper" --check
expect_status "3: unparsable status output exits 4" 4
expect_no_text "3: the unparsable text is not printed" "$out$err" "this is not json"
rm -f "$ctl/status-badjson"

printf '== run form ==\n'
{
  jq -cn --arg m "$pinned" '{type: "event", event: {type: "model_request_start", model: $m}}'
  jq -cn --arg m "$pinned" '{type: "event", event: {type: "model_request_end", model: $m}}'
  jq -cn --rawfile t "$review_text" '{type: "result", finalText: $t}'
} >"$ctl/run-out"
before_status="$(status_invocation_count)"
run_bounded 60 env GOAT_CMD="$stub" COMMAND_CODE_API_KEY="$secret" \
  "$wrapper" --mode review --model "$pinned" -- "$wt" "$brief" "$result"
expect_status "6: the run form exits 0" 0
after_status="$(status_invocation_count)"
status_delta=$((after_status - before_status))
if [ "$status_delta" -ge 2 ]; then
  ok "6: the wrapper check and the adapter login verification both ran"
else
  bad "6: the wrapper check and the adapter login verification both ran" \
    "status calls added: $status_delta"
fi
if [ -f "$result" ]; then
  ok "6: the adapter wrote the result file"
else
  bad "6: the adapter wrote the result file" "missing: $result"
fi
case "$(head -n 1 "$result" 2>/dev/null)" in
  'Model: '*) ok "6: the result starts with a Model line" ;;
  *) bad "6: the result starts with a Model line" "first line: $(head -n 1 "$result" 2>/dev/null)" ;;
esac
expect_eq "6: the model run used the pinned model" "$pinned" "$(run_model_id)"
expect_eq "6: exactly one model run started" "1" "$(run_invocation_count)"
if [ -f "$envlog" ] && grep -q 'COMMAND_CODE_API_KEY' "$envlog"; then
  bad "6: the stub never sees COMMAND_CODE_API_KEY" "the key reached a child"
else
  ok "6: the stub never sees COMMAND_CODE_API_KEY"
fi

result2="$work_tmp/review-unauth.md"
touch "$ctl/status-unauth"
before_runs="$(run_invocation_count)"
run_bounded 15 env GOAT_CMD="$stub" COMMAND_CODE_API_KEY="$secret" \
  "$wrapper" --mode review --model "$pinned" -- "$wt" "$brief" "$result2"
expect_status "6: an unauthenticated run form exits 4" 4
expect_no_text "6: the refused run prints no status content" "$out$err" "stub-user"
if [ -f "$result2" ]; then
  bad "6: the refused run writes nothing" "result exists"
else
  ok "6: the refused run writes nothing"
fi
expect_eq "6: the refused run starts no model" "$before_runs" "$(run_invocation_count)"
rm -f "$ctl/status-unauth"

printf '== enforcement ==\n'
if [ -f "$invlog" ]; then
  presence_hits="$(awk 'BEGIN { FS = sprintf("%c", 31) }
    {
      has_nau = 0
      is_run = ($2 == "-p")
      for (i = 2; i <= NF; i++)
        if ($i == "--no-auto-update") has_nau = 1
      if (!has_nau) print NR ": an invocation lacks --no-auto-update"
      if (is_run) {
        has_model = 0
        for (i = 2; i < NF; i++)
          if ($i == "--model" && $(i + 1) == want) has_model = 1
        if (!has_model) print NR ": the model run lacks --model " want
      }
    }' want="$pinned" "$invlog")"
  if [ -z "$presence_hits" ]; then
    ok "7: every recorded invocation carries --no-auto-update"
  else
    bad "7: every recorded invocation carries --no-auto-update" "$presence_hits"
  fi
  lead_hits="$(awk 'BEGIN { FS = sprintf("%c", 31) }
    {
      is_status = 0
      for (i = 2; i <= NF; i++)
        if ($i == "status") is_status = 1
      if (is_status && $2 != "--no-auto-update")
        print NR ": a status call does not lead with --no-auto-update"
    }' "$invlog")"
  if [ -z "$lead_hits" ]; then
    ok "7: every status call leads with --no-auto-update"
  else
    bad "7: every status call leads with --no-auto-update" "$lead_hits"
  fi
else
  bad "7: every recorded invocation carries --no-auto-update" "no stub log"
fi

printf '== static launch-site gate ==\n'
gate_pattern='GOAT_CMD|COMMAND_CODE_API_KEY|(^|[^A-Za-z0-9_])cmd (-p|--|status|whoami)'
found_hits="$(grep -rlE -e "$gate_pattern" --exclude-dir=tests --exclude='*.md' \
  "$repo_root/scripts" 2>/dev/null | LC_ALL=C sort)"
expected_hits="$adapter
$agent_probe
$wrapper"
if [ "$found_hits" = "$(printf '%s\n' "$expected_hits" | LC_ALL=C sort)" ]; then
  ok "8: only the adapter, its probe, and the wrapper can start the agent binary"
else
  bad "8: only the adapter, its probe, and the wrapper can start the agent binary" "found: $found_hits"
fi
for gate_file in "$adapter" "$agent_probe" "$wrapper"; do
  if grep -q -- '--no-auto-update' "$gate_file"; then
    ok "8: $(basename "$gate_file") always passes --no-auto-update"
  else
    bad "8: $(basename "$gate_file") always passes --no-auto-update" "no --no-auto-update in the file"
  fi
done

printf '== wrapper source ==\n'
if grep -q -- '--yolo' "$wrapper"; then
  bad "9: the wrapper source never holds --yolo" "found in scripts/commandcode-wrapper.sh"
else
  ok "9: the wrapper source never holds --yolo"
fi
if grep -qE '(^|[[:space:];|&(])(echo|printf|cat)[[:space:]].*"[$]status_out"' "$wrapper"; then
  bad "9: the wrapper never prints the status temp file" "a print command reads the status temp file"
else
  ok "9: the wrapper never prints the status temp file"
fi
if grep -q 'exec env -u COMMAND_CODE_API_KEY' "$wrapper"; then
  ok "9: the exec drops COMMAND_CODE_API_KEY from the adapter environment"
else
  bad "9: the exec drops COMMAND_CODE_API_KEY from the adapter environment" "the exec line does not use env -u"
fi

printf '== event emission ==\n'
cc_sink="$work_tmp/cc-events.ndjson"
cc_fail_exec="$work_tmp/cc-fail-sink.sh"
printf '#!/usr/bin/env bash\nexit 1\n' >"$cc_fail_exec"
chmod +x "$cc_fail_exec"
cc_unwritable="$work_tmp/cc-unwritable"
mkdir -p "$cc_unwritable/agent-ops-kit/events.spool.ndjson"

run_bounded 60 env GOAT_CMD="$stub" COMMAND_CODE_API_KEY="$secret" \
  EVENT_STREAM_SINK="$cc_sink" "$wrapper" --mode review --model "$pinned" -- "$wt" "$brief" "$result"
expect_status "10: wrapper off exits 0" 0
if [ ! -e "$cc_sink" ]; then
  ok "10: wrapper off writes no sink file"
else
  bad "10: wrapper off writes no sink file" "sink file created"
fi

run_bounded 15 env GOAT_CMD="$stub" COMMAND_CODE_API_KEY="$secret" \
  EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$cc_sink" "$wrapper" --check
expect_status "10: --check with emit=1 exits 0" 0
if [ ! -e "$cc_sink" ]; then
  ok "10: --check writes no sink file"
else
  bad "10: --check writes no sink file" "sink file created"
fi

run_bounded 60 env GOAT_CMD="$stub" COMMAND_CODE_API_KEY="$secret" \
  EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$cc_sink" \
  "$wrapper" --mode review --model "$pinned" -- "$wt" "$brief" "$result"
expect_status "10: wrapper on exits 0" 0
if [ -f "$cc_sink" ] && [ "$(wc -l <"$cc_sink" | tr -d ' ')" -eq 2 ]; then
  ok "10: wrapper on wrote 2 lines"
else
  bad "10: wrapper on wrote 2 lines" "missing or wrong line count"
fi
if /bin/bash "$repo_root/scripts/event-record.sh" validate "$cc_sink" >/dev/null 2>&1; then
  ok "10: wrapper emitted events pass validate"
else
  bad "10: wrapper emitted events pass validate" "validation failed"
fi
expect_eq "10: wrapper emits job.started and job.finished" "job.started,job.finished" \
  "$(jq -rs 'map(.kind) | join(",")' "$cc_sink")"
expect_eq "10: wrapper job.finished has outcome=ok" "ok" \
  "$(jq -rs '.[1].outcome' "$cc_sink")"
expect_no_text "10: wrapper never records API key in events" "$(cat "$cc_sink")" "$secret"

# Failing adapter run emits job.stopped with outcome=failed and preserves exit 1.
rm -f "$cc_sink"
printf 'not valid json\n' >"$ctl/run-out"
run_bounded 60 env GOAT_CMD="$stub" COMMAND_CODE_API_KEY="$secret" \
  EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$cc_sink" \
  "$wrapper" --mode review --model "$pinned" -- "$wt" "$brief" "$work_tmp/review-fail.md"
expect_status "10: adapter failure with emit=1 still exits 1" 1
expect_eq "10: adapter failure emits job.started and job.stopped" "job.started,job.stopped" \
  "$(jq -rs 'map(.kind) | join(",")' "$cc_sink")"
expect_eq "10: adapter failure sets outcome=failed" "failed" \
  "$(jq -rs '.[1].outcome' "$cc_sink")"
if /bin/bash "$repo_root/scripts/event-record.sh" validate "$cc_sink" >/dev/null 2>&1; then
  ok "10: adapter failure events pass validate"
else
  bad "10: adapter failure events pass validate" "validation failed"
fi

# Failing sink preserves exit 0 and exit 1.
{
  jq -cn --arg m "$pinned" '{type: "event", event: {type: "model_request_start", model: $m}}'
  jq -cn --rawfile t "$review_text" '{type: "result", finalText: $t}'
} >"$ctl/run-out"
run_bounded 60 env GOAT_CMD="$stub" COMMAND_CODE_API_KEY="$secret" \
  EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="exec:$cc_fail_exec" XDG_STATE_HOME="$cc_unwritable" \
  "$wrapper" --mode review --model "$pinned" -- "$wt" "$brief" "$result"
expect_status "10: failing sink preserves exit 0" 0

printf 'not valid json\n' >"$ctl/run-out"
run_bounded 60 env GOAT_CMD="$stub" COMMAND_CODE_API_KEY="$secret" \
  EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="exec:$cc_fail_exec" XDG_STATE_HOME="$cc_unwritable" \
  "$wrapper" --mode review --model "$pinned" -- "$wt" "$brief" "$work_tmp/review-fail-sink.md"
expect_status "10: failing sink preserves exit 1" 1

# Fake exec sink must never see COMMAND_CODE_API_KEY in its environment.
{
  jq -cn --arg m "$pinned" '{type: "event", event: {type: "model_request_start", model: $m}}'
  jq -cn --rawfile t "$review_text" '{type: "result", finalText: $t}'
} >"$ctl/run-out"
cc_env_sink="$work_tmp/cc-env-sink.sh"
cc_env_dump="$work_tmp/cc-env-keys"
cc_sink_seen="$work_tmp/cc-sink-events.ndjson"
cat >"$cc_env_sink" <<EOF
#!/usr/bin/env bash
if [ "\${COMMAND_CODE_API_KEY+set}" = "set" ]; then
  printf 'KEY_PRESENT\n' >> "$cc_env_dump"
else
  printf 'KEY_ABSENT\n' >> "$cc_env_dump"
fi
cat >> "$cc_sink_seen"
EOF
chmod +x "$cc_env_sink"
run_bounded 60 env GOAT_CMD="$stub" COMMAND_CODE_API_KEY="$secret" \
  EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="exec:$cc_env_sink" \
  "$wrapper" --mode review --model "$pinned" -- "$wt" "$brief" "$result"
expect_status "10: wrapper with exec sink exits 0" 0
expect_eq "10: exec sink ran twice without COMMAND_CODE_API_KEY" "KEY_ABSENT KEY_ABSENT" \
  "$(tr '\n' ' ' < "$cc_env_dump" | sed 's/ $//')"

# With emission on, INT and TERM are forwarded to the child adapter, waited on, and emit job.stopped cancelled.
sig_kit="$work_tmp/sig-kit"
mkdir -p "$sig_kit/scripts/lib" "$sig_kit/scripts/agents/goat" "$sig_kit/templates"
cp "$wrapper" "$sig_kit/scripts/commandcode-wrapper.sh"
cp "$repo_root/scripts/lib/event-emit.sh" "$sig_kit/scripts/lib/event-emit.sh"
cp "$repo_root/scripts/event-record.sh" "$sig_kit/scripts/event-record.sh"
cp "$repo_root/templates/event-record.schema.json" "$sig_kit/templates/event-record.schema.json"
cat >"$sig_kit/scripts/agents/goat/run" <<'EOF'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
  case "$1" in
    --) shift; break ;;
    *) shift ;;
  esac
done
ready_file="$1"
got_file="$2"
exit_mode="$3"
if [ "$exit_mode" = "uncaught-int" ]; then
  : > "$ready_file"
  sleep 15
  exit 0
fi
trap 'printf "INT\n" > "$got_file"; exit 130' INT
trap 'printf "TERM\n" > "$got_file"; exit 17' TERM
: > "$ready_file"
sig_loops=0
while [ "$sig_loops" -lt 15 ]; do
  sleep 1
  sig_loops=$((sig_loops + 1))
done
EOF
chmod +x "$sig_kit/scripts/agents/goat/run"

for sig_case in "TERM|trap-term|TERM|17" "INT|trap-int|INT|130" "INT|uncaught-int||130"; do
  sig_name="${sig_case%%|*}"
  sig_rest="${sig_case#*|}"
  sig_mode="${sig_rest%%|*}"
  sig_rest="${sig_rest#*|}"
  sig_want_got="${sig_rest%%|*}"
  sig_want_rc="${sig_rest#*|}"

  sig_ready="$work_tmp/sig-ready-$sig_mode"
  sig_got="$work_tmp/sig-got-$sig_mode"
  sig_sink="$work_tmp/sig-sink-$sig_mode.ndjson"
  rm -f "$sig_ready" "$sig_got" "$sig_sink"

  set -m 2>/dev/null || true
  env GOAT_CMD="$stub" COMMAND_CODE_API_KEY="$secret" \
    EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$sig_sink" \
    "$sig_kit/scripts/commandcode-wrapper.sh" --mode review --model "$pinned" -- \
    "$sig_ready" "$sig_got" "$sig_mode" >"$work_tmp/sig-out-$sig_mode" 2>"$work_tmp/sig-err-$sig_mode" &
  sig_wrap_pid=$!
  set +m 2>/dev/null || true

  sig_wait=0
  while [ ! -f "$sig_ready" ] && [ "$sig_wait" -lt 100 ]; do
    sleep 0.1
    sig_wait=$((sig_wait + 1))
  done
  kill -s "$sig_name" "$sig_wrap_pid" 2>/dev/null || true

  status=0
  bounded_killed=0
  sig_finish_wait=0
  while kill -0 "$sig_wrap_pid" 2>/dev/null; do
    if [ "$sig_finish_wait" -ge 100 ]; then
      kill -9 "$sig_wrap_pid" 2>/dev/null || true
      bounded_killed=1
      break
    fi
    sleep 0.1
    sig_finish_wait=$((sig_finish_wait + 1))
  done
  wait "$sig_wrap_pid" 2>/dev/null || status=$?
  out="$(cat "$work_tmp/sig-out-$sig_mode" 2>/dev/null || true)"
  err="$(cat "$work_tmp/sig-err-$sig_mode" 2>/dev/null || true)"
  expect_status "10: $sig_mode forwards $sig_name and exits $sig_want_rc" "$sig_want_rc"
  if [ -n "$sig_want_got" ]; then
    expect_eq "10: $sig_mode adapter received $sig_want_got" "$sig_want_got" "$(cat "$sig_got" 2>/dev/null || true)"
  fi
  expect_eq "10: $sig_mode emits job.started and job.stopped" "job.started,job.stopped" \
    "$(jq -rs 'map(.kind) | join(",")' "$sig_sink" 2>/dev/null || true)"
  expect_eq "10: $sig_mode job.stopped has reason=cancelled" "cancelled" \
    "$(jq -rs '.[1].reason // ""' "$sig_sink" 2>/dev/null || true)"
  if /bin/bash "$repo_root/scripts/event-record.sh" validate "$sig_sink" >/dev/null 2>&1; then
    ok "10: $sig_mode events pass validate"
  else
    bad "10: $sig_mode events pass validate" "validation failed"
  fi
done

# Missing jq preserves exit 127.
run_bounded 15 env PATH="$nojq_bin" GOAT_CMD="$stub" EVENT_STREAM_EMIT=1 \
  "$wrapper" --mode review --model "$pinned" -- "$wt" "$brief" "$result"
expect_status "10: missing jq with emit=1 preserves exit 127" 127

printf '== free models on public repositories ==\n'
free_model="example/free-model:free"
free_cfg="$work_tmp/free-agents.json"
jq -n --arg m "$free_model" '{schema_version: 1,
  agents: {
    goat: {adapter: "goat", display: "d", provider: "p", who_can_launch: "bot", provisioned: true, free_models: [$m]},
    other: {adapter: "stub", display: "d", provider: "p", who_can_launch: "bot", provisioned: true, free_models: ["example/other-adapter:free"]}},
  lanes: {lane: {entries: [{agent: "goat", model: "x", model_name: "X"}]}}}' >"$free_cfg"
empty_cfg="$work_tmp/empty-free-agents.json"
jq 'del(.agents.goat.free_models)' "$free_cfg" >"$empty_cfg"

# A stub gh that answers only from control files and logs every call.
ghbin="$work_tmp/gh-bin"
ghlog="$ctl/gh-calls"
mkdir -p "$ghbin" "$ctl/gh-vis"
cat >"$ghbin/gh" <<SH
#!/bin/sh
printf '%s key=%s\n' "\$*" "\${COMMAND_CODE_API_KEY:-unset}" >>"$ghlog"
f="$ctl/gh-vis/\$(printf '%s' "\$3" | tr '/' '_')"
if [ -f "\$f" ]; then
  cat "\$f"
  exit 0
fi
exit 1
SH
chmod +x "$ghbin/gh"
set_vis() {
  printf '%s\n' "$2" >"$ctl/gh-vis/$1"
}
# last_run_model_id: the model of the most recent model run.
last_run_model_id() {
  if [ -f "$invlog" ]; then
    awk 'BEGIN { FS = sprintf("%c", 31) }
      $2 == "-p" {
        for (i = 2; i < NF; i++)
          if ($i == "--model") { m = $(i + 1); break }
      }
      END { print m }' "$invlog"
  fi
}
gh_call_count() {
  if [ -f "$ghlog" ]; then
    awk 'END { print NR }' "$ghlog"
  else
    printf '0\n'
  fi
}

make_wt() {
  mk_name="$1"
  mk_url="$2"
  mk_repo="$work_tmp/$mk_name-main"
  mkdir -p "$mk_repo/docs"
  git -C "$mk_repo" init -q -b main 2>/dev/null || {
    git -C "$mk_repo" init -q
    git -C "$mk_repo" symbolic-ref HEAD refs/heads/main
  }
  printf 'one\ntwo\nthree\n' >"$mk_repo/docs/a.md"
  git -C "$mk_repo" add .
  git_c -C "$mk_repo" commit -q -m init
  if [ -n "$mk_url" ]; then
    git -C "$mk_repo" remote add origin "$mk_url"
    git -C "$mk_repo" update-ref refs/remotes/origin/main HEAD
    git -C "$mk_repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  fi
  git -C "$mk_repo" worktree add -q -b feat/topic "$work_tmp/$mk_name-wt"
}

free_run() {
  fr_mode="$1"
  shift
  run_bounded 60 env PATH="$ghbin:$PATH" AGENT_OPS_KIT_CONFIG="$free_cfg" \
    GOAT_CMD="$stub" COMMAND_CODE_API_KEY="$secret" \
    "$wrapper" --mode "$fr_mode" --model "$free_model" -- "$@"
}

# expect_refused <label> <expected-text>: the last run exited 2 with the
# text and started nothing: no status call, no model run.
expect_refused() {
  expect_status "$1: exits 2" 2
  expect_text "$1: says why" "$err" "$2"
  expect_eq "$1: starts nothing" "$refuse_before" "$(invocation_count)"
}

set_vis example-org_public-repo PUBLIC
{
  jq -cn --arg m "$free_model" '{type: "event", event: {type: "model_request_start", model: $m}}'
  jq -cn --arg m "$free_model" '{type: "event", event: {type: "model_request_end", model: $m}}'
  jq -cn --rawfile t "$review_text" '{type: "result", finalText: $t}'
} >"$ctl/run-out"
pub_url="https://github.com/example-org/public-repo.git"

make_wt pub-review "$pub_url"
before_runs="$(run_invocation_count)"
before_gh="$(gh_call_count)"
free_run review "$work_tmp/pub-review-wt" "$brief" "$work_tmp/pub-review.md"
expect_status "11: the free model runs in review mode on a public repository" 0
expect_eq "11: the model run used the free model" "$free_model" "$(last_run_model_id)"
expect_eq "11: exactly one more model run" "$((before_runs + 1))" "$(run_invocation_count)"
expect_eq "11: one visibility call" "$((before_gh + 1))" "$(gh_call_count)"
expect_text "11: the visibility call names the repository" \
  "$(tail -n 1 "$ghlog")" "repo view example-org/public-repo --json visibility"
expect_no_text "11: gh never sees the API key" "$(cat "$ghlog")" "key=$secret"

make_wt pub-write "$pub_url"
printf 'docs/a.md\n' >"$ctl/write-path"
free_run write "$work_tmp/pub-write-wt" "$brief" docs
rm -f "$ctl/write-path"
expect_status "11: the free model runs in write mode on a public repository" 0
write_argv="$(grep -F -- "--model$us$free_model$us" "$invlog" | tail -n 1)"
case "$write_argv" in
  *"$us--yolo"*) ok "11: write mode passes --yolo so headless edits work" ;;
  *) bad "11: write mode passes --yolo so headless edits work" "argv: $write_argv" ;;
esac
expect_no_text "11: write mode never uses --permission-mode" "$write_argv" "--permission-mode"
expect_no_text "11: write mode never uses --accept-edits" "$write_argv" "--accept-edits"
yolo_runs="$(awk 'BEGIN { FS = sprintf("%c", 31) }
  $2 == "-p" { for (i = 2; i <= NF; i++) if ($i == "--yolo") { n++; break } }
  END { print n + 0 }' "$invlog")"
expect_eq "11: only the write run passed --yolo" "1" "$yolo_runs"

make_wt pub-patch "git@github.com:example-org/public-repo.git"
{
  jq -cn --arg m "$free_model" '{type: "event", event: {type: "model_request_start", model: $m}}'
  jq -cn --arg m "$free_model" '{type: "event", event: {type: "model_request_end", model: $m}}'
  jq -cn --arg t '```diff
diff --git a/docs/a.md b/docs/a.md
--- a/docs/a.md
+++ b/docs/a.md
@@ -1,3 +1,3 @@
 one
-two
+TWO
 three
```
' '{type: "result", finalText: $t}'
} >"$ctl/run-out"
before_runs="$(run_invocation_count)"
free_run patch "$work_tmp/pub-patch-wt" "$brief"
expect_status "11: the free model runs in patch mode on a public repository (ssh remote)" 0
expect_eq "11: the patch run started" "$((before_runs + 1))" "$(run_invocation_count)"
expect_eq "11: the patch run used the free model" "$free_model" "$(last_run_model_id)"

printf '== free models: refusals ==\n'
make_wt priv "https://github.com/example-org/private-repo.git"
set_vis example-org_private-repo PRIVATE
refuse_before="$(invocation_count)"
free_run review "$work_tmp/priv-wt" "$brief" "$work_tmp/priv.md"
expect_refused "12: a private repository" "not confirmed public"

make_wt internal "https://github.com/example-org/internal-repo.git"
set_vis example-org_internal-repo INTERNAL
refuse_before="$(invocation_count)"
free_run review "$work_tmp/internal-wt" "$brief" "$work_tmp/internal.md"
expect_refused "12: an internal repository" "not confirmed public"

make_wt garbled "https://github.com/example-org/garbled-repo.git"
set_vis example-org_garbled-repo "public maybe"
refuse_before="$(invocation_count)"
free_run review "$work_tmp/garbled-wt" "$brief" "$work_tmp/garbled.md"
expect_refused "12: an unparsable visibility answer" "not confirmed public"

make_wt lower "https://github.com/example-org/lower-repo.git"
set_vis example-org_lower-repo public
refuse_before="$(invocation_count)"
free_run review "$work_tmp/lower-wt" "$brief" "$work_tmp/lower.md"
expect_refused "12: only the exact PUBLIC answer counts" "not confirmed public"

make_wt unknown "https://github.com/example-org/unknown-repo.git"
refuse_before="$(invocation_count)"
free_run review "$work_tmp/unknown-wt" "$brief" "$work_tmp/unknown.md"
expect_refused "12: a failed visibility lookup" "not confirmed public"

make_wt noremote ""
before_gh="$(gh_call_count)"
refuse_before="$(invocation_count)"
free_run review "$work_tmp/noremote-wt" "$brief" "$work_tmp/noremote.md"
expect_refused "12: a worktree with no remote" "not confirmed public"
expect_eq "12: no remote means no lookup" "$before_gh" "$(gh_call_count)"

make_wt otherhost "https://git.example.invalid/example-org/public-repo.git"
before_gh="$(gh_call_count)"
refuse_before="$(invocation_count)"
free_run review "$work_tmp/otherhost-wt" "$brief" "$work_tmp/otherhost.md"
expect_refused "12: a remote that is not on the public host" "not confirmed public"
expect_eq "12: a foreign host means no lookup" "$before_gh" "$(gh_call_count)"

make_wt tworemotes "$pub_url"
git -C "$work_tmp/tworemotes-main" remote add backup "https://github.com/example-org/private-repo.git"
refuse_before="$(invocation_count)"
free_run review "$work_tmp/tworemotes-wt" "$brief" "$work_tmp/tworemotes.md"
expect_refused "12: one private remote among public ones" "not confirmed public"

make_wt pushurl "$pub_url"
git -C "$work_tmp/pushurl-main" remote set-url --push origin "https://github.com/example-org/private-repo.git"
refuse_before="$(invocation_count)"
free_run review "$work_tmp/pushurl-wt" "$brief" "$work_tmp/pushurl.md"
expect_refused "12: a private push url" "not confirmed public"

refuse_before="$(invocation_count)"
run_bounded 15 env PATH="$ghbin:$PATH" AGENT_OPS_KIT_CONFIG="$free_cfg" GOAT_CMD="$stub" \
  "$wrapper" --mode review --model "$free_model" -- "$work_tmp/nonexistent-wt" "$brief" "$work_tmp/x.md"
expect_refused "12: a worktree path that does not exist" "not confirmed public"

refuse_before="$(invocation_count)"
run_bounded 15 env PATH="$ghbin:$PATH" AGENT_OPS_KIT_CONFIG="$free_cfg" GOAT_CMD="$stub" \
  "$wrapper" --mode review --model "$free_model"
expect_refused "12: no worktree argument" "not confirmed public"

# Without gh on PATH the visibility is unknown, so the model is refused.
nogh_bin="$work_tmp/nogh-bin"
mkdir -p "$nogh_bin"
for tool in bash dirname jq git env mktemp rm cat tr readlink; do
  if tool_path="$(command -v "$tool" 2>/dev/null)"; then
    ln -sf "$tool_path" "$nogh_bin/$tool"
  fi
done
refuse_before="$(invocation_count)"
run_bounded 15 env PATH="$nogh_bin" AGENT_OPS_KIT_CONFIG="$free_cfg" GOAT_CMD="$stub" \
  "$wrapper" --mode review --model "$free_model" -- "$work_tmp/pub-review-wt" "$brief" "$work_tmp/nogh.md"
expect_refused "12: gh is not installed" "not confirmed public"

printf '== free models: the model list comes from config ==\n'
set_vis example-org_public-repo PUBLIC
for cfg_case in missing empty other; do
  case "$cfg_case" in
    missing) cfg_path="$work_tmp/absent-config.json" ;;
    empty) cfg_path="$empty_cfg" ;;
    other) cfg_path="$free_cfg" ;;
  esac
  model_try="$free_model"
  if [ "$cfg_case" = other ]; then
    model_try="example/other-adapter:free"
  fi
  before_gh="$(gh_call_count)"
  refuse_before="$(invocation_count)"
  run_bounded 15 env PATH="$ghbin:$PATH" AGENT_OPS_KIT_CONFIG="$cfg_path" GOAT_CMD="$stub" \
    "$wrapper" --mode review --model "$model_try" -- "$work_tmp/pub-review-wt" "$brief" "$work_tmp/cfg.md"
  expect_refused "13: $cfg_case config" "model id is not pinned: $model_try"
  expect_eq "13: $cfg_case config makes no lookup" "$before_gh" "$(gh_call_count)"
done

broken_cfg="$work_tmp/broken-agents.json"
printf '{ not json\n' >"$broken_cfg"
refuse_before="$(invocation_count)"
run_bounded 15 env PATH="$ghbin:$PATH" AGENT_OPS_KIT_CONFIG="$broken_cfg" GOAT_CMD="$stub" \
  "$wrapper" --mode review --model "$free_model" -- "$work_tmp/pub-review-wt" "$brief" "$work_tmp/cfg.md"
expect_refused "13: an invalid config" "model id is not pinned: $free_model"

refuse_before="$(invocation_count)"
run_bounded 15 env PATH="$ghbin:$PATH" AGENT_OPS_KIT_CONFIG="$free_cfg" GOAT_CMD="$stub" \
  "$wrapper" --mode review --model "Example/Free-Model:free" -- "$work_tmp/pub-review-wt" "$brief" "$work_tmp/cfg.md"
expect_refused "13: the id match is exact and case sensitive" "model id is not pinned"

refuse_before="$(invocation_count)"
run_bounded 15 env PATH="$ghbin:$PATH" AGENT_OPS_KIT_CONFIG="$free_cfg" GOAT_CMD="$stub" \
  "$wrapper" --mode review --model "example/unlisted-model:free" -- "$work_tmp/pub-review-wt" "$brief" "$work_tmp/cfg.md"
expect_refused "13: an unpinned id stays refused on a public repository" "model id is not pinned: example/unlisted-model:free"

# A pinned model never reads the config or asks for visibility.
before_gh="$(gh_call_count)"
{
  jq -cn --arg m "$pinned" '{type: "event", event: {type: "model_request_start", model: $m}}'
  jq -cn --arg m "$pinned" '{type: "event", event: {type: "model_request_end", model: $m}}'
  jq -cn --rawfile t "$review_text" '{type: "result", finalText: $t}'
} >"$ctl/run-out"
run_bounded 60 env PATH="$ghbin:$PATH" AGENT_OPS_KIT_CONFIG="$work_tmp/absent-config.json" \
  GOAT_CMD="$stub" COMMAND_CODE_API_KEY="$secret" \
  "$wrapper" --mode review --model "$pinned" -- "$wt" "$brief" "$work_tmp/pinned-nocfg.md"
expect_status "13: a pinned model runs with no config" 0
expect_eq "13: a pinned model asks no visibility" "$before_gh" "$(gh_call_count)"

# The kit holds no free model id: it comes from consumer config only.
if grep -rqi 'crux\|stealth' "$wrapper" "$repo_root/scripts/lib/agent-config.sh" "$repo_root/templates/agent-config.example.json"; then
  bad "13: no free model id in kit defaults" "found in the wrapper, the config lib, or the example"
else
  ok "13: no free model id in kit defaults"
fi

printf 'commandcode wrapper tests: %s passed, %s failed\n' "$pass" "$fail"
if [ "$fail" -gt 0 ]; then
  exit 1
fi
exit 0
