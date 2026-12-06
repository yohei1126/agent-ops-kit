#!/usr/bin/env bash
# Tests for scripts/lib/event-emit.sh and end-to-end event emission across
# agent-launch.sh, commandcode-wrapper.sh, fireworks-flex.sh, and
# post-review-comment.sh. Fake binaries and temp file sinks only.
# Bash 3.2 compatible. Builds secret-shaped strings at runtime by concatenation.
set -u
unset EVENT_STREAM_EMIT EVENT_STREAM_SINK

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
emit_lib="$repo_root/scripts/lib/event-emit.sh"
record_script="$repo_root/scripts/event-record.sh"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/event-test.XXXXXX")" || exit 1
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
  if [ "$2" -eq "$3" ]; then
    ok "$1"
  else
    bad "$1" "expected exit $3, got $2"
  fi
}

expect_eq() {
  if [ "$1" = "$2" ]; then
    ok "$3"
  else
    bad "$3" "expected '$2', got '$1'"
  fi
}

expect_not_has() {
  case "$1" in
    *"$2"*) bad "$3" "unexpected '$2' found" ;;
    *) ok "$3" ;;
  esac
}

expect_line_count() {
  local file="$1"
  local want="$2"
  local label="$3"
  local actual=0
  if [ -f "$file" ]; then
    actual="$(wc -l < "$file" | tr -d ' ')"
  fi
  if [ "$actual" -eq "$want" ]; then
    ok "$label"
  else
    bad "$label" "expected $want lines in $file, got $actual"
  fi
}

# Build a closed tool dir without jq for missing-jq tests.
nojq_bin="$work_tmp/nojq-bin"
mkdir -p "$nojq_bin"
for cmd in bash sh cat wc grep tr mktemp rm mkdir rmdir dirname basename date uname hostname sed awk cp mv chmod ln; do
  p="$(command -v "$cmd" 2>/dev/null || true)"
  if [ -n "$p" ]; then
    ln -sf "$p" "$nojq_bin/$cmd"
  fi
done

fail_exec="$work_tmp/fail-sink.sh"
cat > "$fail_exec" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
chmod +x "$fail_exec"

unwritable_state="$work_tmp/unwritable-state"
mkdir -p "$unwritable_state/agent-ops-kit/events.spool.ndjson"

# Secret-shaped fixture built at runtime by concatenation.
sec_tok="$(printf '%s%s%s' 'ghp' '_' 'emittestsecret001')"
prompt_marker="UNIQUE_PROMPT_BODY_DO_NOT_RECORD"

printf '== helper direct unit tests under set -euo pipefail ==\n'

direct_sink="$work_tmp/direct.ndjson"
off_out="$work_tmp/off.out"
off_err="$work_tmp/off.err"

# Off by default: unset, empty, 0, true.
for val in __UNSET__ "" "0" "true"; do
  rc=0
  if [ "$val" = "__UNSET__" ]; then
    # shellcheck disable=SC2016 # positional args expand inside child bash -c
    env -u EVENT_STREAM_EMIT EVENT_STREAM_SINK="$direct_sink" /bin/bash -c '
      set -euo pipefail
      . "$1"
      cd "$2"
      event_emit job.started --actor bot --lane coding --agent a1 --model m1
    ' _ "$emit_lib" "$work_tmp" >"$off_out" 2>"$off_err" || rc=$?
  else
    # shellcheck disable=SC2016 # positional args expand inside child bash -c
    env EVENT_STREAM_EMIT="$val" EVENT_STREAM_SINK="$direct_sink" /bin/bash -c '
      set -euo pipefail
      . "$1"
      cd "$2"
      event_emit job.started --actor bot --lane coding --agent a1 --model m1
    ' _ "$emit_lib" "$work_tmp" >"$off_out" 2>"$off_err" || rc=$?
  fi
  expect_status "helper off ($val) returns 0" "$rc" 0
  expect_eq "$(cat "$off_out")" "" "helper off ($val) writes nothing to stdout"
  expect_eq "$(cat "$off_err")" "" "helper off ($val) writes nothing to stderr"
done
if [ ! -e "$direct_sink" ]; then
  ok "helper off creates no sink file"
else
  bad "helper off creates no sink file" "file was created"
fi

# Enabled: writes valid NDJSON even after caller changes directory and hostname has unsafe chars.
fake_host_bin="$work_tmp/fake-host-bin"
mkdir -p "$fake_host_bin"
cat > "$fake_host_bin/hostname" <<'EOF'
#!/usr/bin/env bash
printf 'my host!bad$1.example.com\n'
EOF
chmod +x "$fake_host_bin/hostname"

rc=0
# shellcheck disable=SC2016 # positional args expand inside child bash -c
env EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$direct_sink" PATH="$fake_host_bin:$PATH" /bin/bash -c '
  set -euo pipefail
  . "$1"
  cd "$2"
  event_emit job.started --actor bot --lane coding --agent a1 --model m1
' _ "$emit_lib" "$work_tmp" >"$off_out" 2>"$off_err" || rc=$?
expect_status "helper on exits 0 under set -euo pipefail" "$rc" 0
expect_eq "$(cat "$off_out")" "" "helper on keeps stdout empty"
expect_eq "$(cat "$off_err")" "" "helper on keeps stderr empty"
expect_line_count "$direct_sink" 1 "helper on wrote 1 line"
if /bin/bash "$record_script" validate "$direct_sink" >/dev/null 2>&1; then
  ok "helper emitted line passes event-record validate"
else
  bad "helper emitted line passes event-record validate" "validation failed"
fi
host_written="$(jq -r '.host' "$direct_sink" 2>/dev/null || true)"
expect_eq "$host_written" "myhostbad1" "helper sanitized short hostname"

# Sourcing via relative path with CDPATH set must not corrupt _event_emit_dir or stdout.
cdpath_kit="$work_tmp/cdpath-kit"
mkdir -p "$cdpath_kit/scripts/lib" "$cdpath_kit/templates"
cp "$emit_lib" "$cdpath_kit/scripts/lib/event-emit.sh"
cp "$record_script" "$cdpath_kit/scripts/event-record.sh"
cp "$repo_root/templates/event-record.schema.json" "$cdpath_kit/templates/event-record.schema.json"
cdpath_sink="$work_tmp/cdpath.ndjson"
rc=0
# shellcheck disable=SC2016 # positional args expand inside child bash -c
env CDPATH="$work_tmp" EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$cdpath_sink" /bin/bash -c '
  set -euo pipefail
  cd "$1"
  . cdpath-kit/scripts/lib/event-emit.sh
  event_emit job.started --actor bot --job job-cdpath
' _ "$work_tmp" >"$off_out" 2>"$off_err" || rc=$?
expect_status "helper relative source with CDPATH returns 0" "$rc" 0
expect_eq "$(cat "$off_out")" "" "helper relative source with CDPATH keeps stdout empty"
expect_line_count "$cdpath_sink" 1 "helper relative source with CDPATH wrote 1 line"

# Refused secret record, sink failure, and missing jq never fail caller and emit at most 1 warning line.
for fail_case in secret sink missing_jq; do
  c_out="$work_tmp/fc-$fail_case.out"
  c_err="$work_tmp/fc-$fail_case.err"
  rc=0
  case "$fail_case" in
    secret)
      # shellcheck disable=SC2016 # positional args expand inside child bash -c
      env EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$direct_sink" /bin/bash -c '
        set -euo pipefail
        . "$1"
        event_emit job.started --actor bot --job "$2"
      ' _ "$emit_lib" "$sec_tok" >"$c_out" 2>"$c_err" || rc=$?
      ;;
    sink)
      # shellcheck disable=SC2016 # positional args expand inside child bash -c
      env EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="exec:$fail_exec" XDG_STATE_HOME="$unwritable_state" /bin/bash -c '
        set -euo pipefail
        . "$1"
        event_emit job.started --actor bot --job job-fail-sink
      ' _ "$emit_lib" >"$c_out" 2>"$c_err" || rc=$?
      ;;
    missing_jq)
      # shellcheck disable=SC2016 # positional args expand inside child bash -c
      env EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$direct_sink" PATH="$nojq_bin" /bin/bash -c '
        set -euo pipefail
        . "$1"
        event_emit job.started --actor bot --job job-nojq
      ' _ "$emit_lib" >"$c_out" 2>"$c_err" || rc=$?
      ;;
  esac
  expect_status "helper $fail_case returns 0" "$rc" 0
  expect_eq "$(cat "$c_out")" "" "helper $fail_case keeps stdout empty"
  err_lines="$(wc -l < "$c_err" | tr -d ' ')"
  if [ "$err_lines" -le 1 ]; then
    ok "helper $fail_case emits at most 1 warning line"
  else
    bad "helper $fail_case emits at most 1 warning line" "got $err_lines lines"
  fi
  expect_not_has "$(cat "$c_err")" "$sec_tok" "helper $fail_case never echoes secret"
done
expect_not_has "$(cat "$direct_sink")" "$sec_tok" "direct sink never contains secret"

printf '== emitter integration across launchers and poster ==\n'

# 1. agent-launch.sh in a copied scripts tree with stub adapter.
kit="$work_tmp/kit"
mkdir -p "$kit/scripts/lib" "$kit/scripts/agents/stub" "$kit/templates"
cp "$repo_root/scripts/agent-launch.sh" "$kit/scripts/agent-launch.sh"
cp "$repo_root/scripts/lib/agent-config.sh" "$kit/scripts/lib/agent-config.sh"
cp "$repo_root/scripts/lib/event-emit.sh" "$kit/scripts/lib/event-emit.sh"
cp "$repo_root/scripts/event-record.sh" "$kit/scripts/event-record.sh"
cp "$repo_root/templates/event-record.schema.json" "$kit/templates/event-record.schema.json"
cat > "$kit/scripts/agents/stub/run" <<'EOF'
#!/usr/bin/env bash
exit "${STUB_EXIT:-0}"
EOF
chmod +x "$kit/scripts/agents/stub/run"

cfg="$work_tmp/agents.json"
cat > "$cfg" <<'JSON'
{
  "schema_version": 1,
  "agents": {
    "bot-agent": {
      "adapter": "stub",
      "display": "Stub",
      "provider": "Provider X",
      "who_can_launch": "bot",
      "provisioned": true
    }
  },
  "lanes": {
    "botonly": {
      "entries": [
        {"agent": "bot-agent", "model": "bot-model", "model_name": "Bot One"}
      ]
    }
  }
}
JSON

al_sink="$work_tmp/al.ndjson"
rc=0
env EVENT_STREAM_SINK="$al_sink" /bin/bash "$kit/scripts/agent-launch.sh" \
  --config "$cfg" --lane botonly --as bot -- arg1 >/dev/null 2>&1 || rc=$?
expect_status "agent-launch off exits 0" "$rc" 0
if [ ! -e "$al_sink" ]; then
  ok "agent-launch off writes no sink"
else
  bad "agent-launch off writes no sink" "sink created"
fi

rc=0
env EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$al_sink" /bin/bash "$kit/scripts/agent-launch.sh" \
  --config "$cfg" --lane botonly --as bot --dry-run -- arg1 >/dev/null 2>&1 || rc=$?
expect_status "agent-launch dry-run with emit=1 exits 0" "$rc" 0
if [ ! -e "$al_sink" ]; then
  ok "agent-launch dry-run writes no sink"
else
  bad "agent-launch dry-run writes no sink" "sink created"
fi

rc=0
env EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$al_sink" /bin/bash "$kit/scripts/agent-launch.sh" \
  --config "$cfg" --lane botonly --as bot -- arg1 >/dev/null 2>&1 || rc=$?
expect_status "agent-launch on exits 0" "$rc" 0
expect_line_count "$al_sink" 1 "agent-launch on wrote 1 line"
if /bin/bash "$record_script" validate "$al_sink" >/dev/null 2>&1; then
  ok "agent-launch emitted line passes validate"
else
  bad "agent-launch emitted line passes validate" "validation failed"
fi
expect_eq "$(jq -r '[.kind,.actor,.lane,.agent,.model] | join("|")' "$al_sink")" \
  "job.started|bot|botonly|bot-agent|bot-model" \
  "agent-launch emitted expected fields"

# Exit code invariance with failing sink and adapter failure.
for mode_case in off on failing_sink; do
  rc=0
  case "$mode_case" in
    off)
      env STUB_EXIT=7 EVENT_STREAM_SINK="$al_sink" /bin/bash "$kit/scripts/agent-launch.sh" \
        --config "$cfg" --lane botonly --as bot -- arg1 >/dev/null 2>&1 || rc=$?
      ;;
    on)
      env STUB_EXIT=7 EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$al_sink" /bin/bash "$kit/scripts/agent-launch.sh" \
        --config "$cfg" --lane botonly --as bot -- arg1 >/dev/null 2>&1 || rc=$?
      ;;
    failing_sink)
      env STUB_EXIT=7 EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="exec:$fail_exec" XDG_STATE_HOME="$unwritable_state" \
        /bin/bash "$kit/scripts/agent-launch.sh" --config "$cfg" --lane botonly --as bot -- arg1 >/dev/null 2>&1 || rc=$?
      ;;
  esac
  expect_status "agent-launch adapter exit 7 preserved ($mode_case)" "$rc" 7
done

# 2. commandcode-wrapper.sh with stub cmd binary.
cc_bin="$work_tmp/cc-bin"
mkdir -p "$cc_bin"
cat > "$cc_bin/cmd" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "--no-auto-update" ] && [ "${2:-}" = "status" ]; then
  printf '{"authenticated":true,"version":"x","user":"u","model":"m","context_window":1}\n'
  exit 0
fi
if [ "${1:-}" = "-p" ]; then
  if [ "${CC_STUB_FAIL:-0}" = "1" ]; then
    exit 1
  fi
  printf '{"type":"event","event":{"type":"model_request_start","model":"moonshotai/kimi-k3.1-pro"}}\n'
  printf '{"type":"event","event":{"type":"model_request_end","model":"moonshotai/kimi-k3.1-pro"}}\n'
  printf '{"type":"result","finalText":"VERDICT: PASS\\n"}\n'
  exit 0
fi
exit 0
EOF
chmod +x "$cc_bin/cmd"

cc_repo="$work_tmp/cc-repo"
mkdir -p "$cc_repo"
git -C "$cc_repo" init -q
printf 'hello\n' > "$cc_repo/a.txt"
git -C "$cc_repo" add a.txt
git -C "$cc_repo" -c user.name=t -c user.email=t.invalid commit -q -m init
cc_brief="$work_tmp/cc-brief.md"
printf '%s\n' "$prompt_marker" > "$cc_brief"
cc_res="$work_tmp/cc-res.md"
cc_sink="$work_tmp/cc.ndjson"

rc=0
env GOAT_CMD="$cc_bin/cmd" EVENT_STREAM_SINK="$cc_sink" /bin/bash "$repo_root/scripts/commandcode-wrapper.sh" \
  --mode review --model moonshotai/kimi-k3.1-pro -- "$cc_repo" "$cc_brief" "$cc_res" >/dev/null 2>&1 || rc=$?
expect_status "commandcode-wrapper off exits 0" "$rc" 0
if [ ! -e "$cc_sink" ]; then
  ok "commandcode-wrapper off writes no sink"
else
  bad "commandcode-wrapper off writes no sink" "sink created"
fi

rc=0
env GOAT_CMD="$cc_bin/cmd" EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$cc_sink" \
  /bin/bash "$repo_root/scripts/commandcode-wrapper.sh" \
  --mode review --model moonshotai/kimi-k3.1-pro -- "$cc_repo" "$cc_brief" "$cc_res" >/dev/null 2>&1 || rc=$?
expect_status "commandcode-wrapper on exits 0" "$rc" 0
expect_line_count "$cc_sink" 2 "commandcode-wrapper on wrote 2 lines"
if /bin/bash "$record_script" validate "$cc_sink" >/dev/null 2>&1; then
  ok "commandcode-wrapper events pass validate"
else
  bad "commandcode-wrapper events pass validate" "validation failed"
fi
expect_eq "$(jq -rs 'map(.kind) | join(",")' "$cc_sink")" "job.started,job.finished" \
  "commandcode-wrapper emitted start and finish"
expect_not_has "$(cat "$cc_sink")" "$prompt_marker" "commandcode-wrapper never records prompt text"

# 3. fireworks-flex.sh with fake curl.
ff_bin="$work_tmp/ff-bin"
mkdir -p "$ff_bin"
cat > "$ff_bin/curl" <<'EOF'
#!/usr/bin/env bash
out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    --config) cat >/dev/null; shift 2 ;;
    *) shift ;;
  esac
done
printf '{"choices":[{"message":{"content":"Verdict: PASS"},"finish_reason":"stop"}],"usage":{"prompt_tokens":120,"completion_tokens":30}}\n' > "$out"
printf '%s' "${FF_MOCK_CODE:-200}"
EOF
chmod +x "$ff_bin/curl"
ff_prompt="$work_tmp/ff-prompt.txt"
printf '%s\n' "$prompt_marker" > "$ff_prompt"
ff_out="$work_tmp/ff-out.md"
ff_sink="$work_tmp/ff.ndjson"
ff_key="$(printf '%s%s%s' 'fw' '-' 'testkeynotreal123')"

rc=0
env PATH="$ff_bin:$PATH" FIREWORKS_API_KEY="$ff_key" EVENT_STREAM_SINK="$ff_sink" \
  /bin/bash "$repo_root/scripts/fireworks-flex.sh" --prompt-file "$ff_prompt" --out "$ff_out" >/dev/null 2>&1 || rc=$?
expect_status "fireworks-flex off exits 0" "$rc" 0
if [ ! -e "$ff_sink" ]; then
  ok "fireworks-flex off writes no sink"
else
  bad "fireworks-flex off writes no sink" "sink created"
fi

rc=0
env PATH="$ff_bin:$PATH" FIREWORKS_API_KEY="$ff_key" EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$ff_sink" \
  /bin/bash "$repo_root/scripts/fireworks-flex.sh" --prompt-file "$ff_prompt" --out "$ff_out" >/dev/null 2>&1 || rc=$?
expect_status "fireworks-flex on exits 0" "$rc" 0
expect_line_count "$ff_sink" 2 "fireworks-flex on wrote 2 lines"
if /bin/bash "$record_script" validate "$ff_sink" >/dev/null 2>&1; then
  ok "fireworks-flex events pass validate"
else
  bad "fireworks-flex events pass validate" "validation failed"
fi
expect_eq "$(jq -rs '.[0].kind + "," + .[1].kind + "," + (.[1].usage.input_tokens|tostring) + "," + (.[1].usage.output_tokens|tostring)' "$ff_sink")" \
  "job.started,job.finished,120,30" "fireworks-flex emitted start, finish, and tokens"
expect_not_has "$(cat "$ff_sink")" "$prompt_marker" "fireworks-flex never records prompt"
expect_not_has "$(cat "$ff_sink")" "$ff_key" "fireworks-flex never records key"
expect_not_has "$(cat "$ff_sink")" "Verdict" "fireworks-flex never records answer"

# 4. post-review-comment.sh with fake gh.
prc_bin="$work_tmp/prc-bin"
mkdir -p "$prc_bin"
cat > "$prc_bin/gh" <<'EOF'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  'pr view')
    printf '{"isDraft":true,"state":"OPEN"}\n'
    exit 0
    ;;
  'pr comment')
    if [ "${PRC_FAIL:-0}" = "1" ]; then
      exit 1
    fi
    printf 'https://github.example/pr/42#comment-1\n'
    exit 0
    ;;
esac
exit 1
EOF
chmod +x "$prc_bin/gh"

prc_run="$work_tmp/prc-run"
mkdir -p "$prc_run"
printf 'Model: example-model\nmodel-check-head: 0123456789abcdef\n%s\n' "$prompt_marker" > "$prc_run/COMMENT.md"
prc_sink="$work_tmp/prc.ndjson"

rc=0
env PATH="$prc_bin:$PATH" EVENT_STREAM_SINK="$prc_sink" \
  /bin/bash "$repo_root/scripts/post-review-comment.sh" --run "$prc_run" --repo yohei1126/example-repo --pr 42 >/dev/null 2>&1 || rc=$?
expect_status "post-review-comment off exits 0" "$rc" 0
if [ ! -e "$prc_sink" ]; then
  ok "post-review-comment off writes no sink"
else
  bad "post-review-comment off writes no sink" "sink created"
fi

rm -rf "$prc_run"
mkdir -p "$prc_run"
printf 'Model: example-model\nmodel-check-head: 0123456789abcdef\n%s\n' "$prompt_marker" > "$prc_run/COMMENT.md"
rc=0
env PATH="$prc_bin:$PATH" EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$prc_sink" \
  /bin/bash "$repo_root/scripts/post-review-comment.sh" --run "$prc_run" --repo yohei1126/example-repo --pr 42 >/dev/null 2>&1 || rc=$?
expect_status "post-review-comment on exits 0" "$rc" 0
expect_line_count "$prc_sink" 1 "post-review-comment on wrote 1 line"
if /bin/bash "$record_script" validate "$prc_sink" >/dev/null 2>&1; then
  ok "post-review-comment event passes validate"
else
  bad "post-review-comment event passes validate" "validation failed"
fi
expect_eq "$(jq -r '[.kind,.repo,(.pr|tostring),.head,.model] | join("|")' "$prc_sink")" \
  "model_check.posted|yohei1126/example-repo|42|0123456789abcdef|example-model" \
  "post-review-comment emitted expected fields"
expect_not_has "$(cat "$prc_sink")" "$prompt_marker" "post-review-comment never records body text"

# Missing jq in PATH still exits 0 for post-review-comment.
rm -rf "$prc_run"
mkdir -p "$prc_run"
printf 'Model: example-model\nReviewed.\n' > "$prc_run/COMMENT.md"
cp "$prc_bin/gh" "$nojq_bin/gh"
rc=0
env PATH="$nojq_bin" EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$prc_sink" \
  /bin/bash "$repo_root/scripts/post-review-comment.sh" --run "$prc_run" --repo yohei1126/example-repo --pr 42 >/dev/null 2>&1 || rc=$?
expect_status "post-review-comment with missing jq exits 0" "$rc" 0

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
