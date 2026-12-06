#!/usr/bin/env bash
# Deterministic offline tests for scripts/gemini-decisions-lane-trial.sh.
# No network. Bash 3.2 compatible.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
trial_script="$repo_root/scripts/gemini-decisions-lane-trial.sh"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/test-decisions-trial.XXXXXX")"
err_file="$work_tmp/stderr"
: > "$err_file"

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
    bad "$1" "expected exit $2, got $status; stderr: $err"
  fi
}

expect_out() {
  case "$out" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stdout missing: $2" ;;
  esac
}

expect_err() {
  case "$err" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stderr missing: $2" ;;
  esac
}

run_trial() {
  : > "$err_file"
  out="$(bash "$trial_script" "$@" 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
}

printf '== help and validation ==\n'

run_trial --help
expect_status "help exits 0" 0
expect_out "help documents --threshold" "--threshold"
expect_out "help documents --mock" "--mock"

run_trial --max-calls 61
expect_status "max-calls > 60 exits 2" 2
expect_err "max-calls > 60 explains limit" "between 1 and 60"

run_trial --samples "$work_tmp/missing.jsonl"
expect_status "missing samples exits 2" 2

GEMINI_API_KEY="" run_trial
expect_status "missing GEMINI_API_KEY without --mock exits 2" 2
expect_err "missing GEMINI_API_KEY mentions --mock" "--mock"

printf '== offline mock run ==\n'

mock_samples="$work_tmp/samples.jsonl"
mock_dir="$work_tmp/mocks"
mock_out="$work_tmp/out.jsonl"
mkdir -p "$mock_dir"

cat <<'EOF' > "$mock_samples"
{"id":"s1","source":"issue #1","recorded_lane":"coding","input":"Add unit tests"}
{"id":"s2","source":"issue #2","recorded_lane":"docs","input":"Update README"}
{"id":"s3","source":"issue #3","recorded_lane":"review","input":"Review PR"}
EOF

cat <<'EOF' > "$mock_dir/s1.json"
{"answers":{"lane":{"choice":"coding","confidence":0.95,"type":"choice"}},"usage":{"total_input_tokens":100,"total_output_tokens":0}}
EOF
cat <<'EOF' > "$mock_dir/s2.json"
{"answers":{"lane":{"choice":"docs","confidence":0.80,"type":"choice"}},"usage":{"total_input_tokens":120,"total_output_tokens":0}}
EOF
cat <<'EOF' > "$mock_dir/s3.json"
{"answers":{"lane":{"choice":"coding","confidence":0.45,"type":"choice"}},"usage":{"total_input_tokens":80,"total_output_tokens":0}}
EOF

GEMINI_API_KEY="" run_trial --samples "$mock_samples" --mock "$mock_dir" --threshold 0.70 --out "$mock_out"
expect_status "mock run exits 0" 0
expect_out "reports 3 samples" "samples=3"
expect_out "reports 2/3 agreement" "agreed=2/3 (66.7%)"
expect_out "reports above threshold 2/2" "above=2/2"
expect_out "reports below threshold 0/1" "below_ask_maintainer=0/1"
expect_out "reports 300 input tokens and 0 output tokens" "input_tokens:300 output_tokens:0"

if [ -f "$mock_out" ] && [ "$(wc -l < "$mock_out" | tr -d ' ')" -eq 3 ]; then
  ok "writes 3 result lines to --out"
else
  bad "writes 3 result lines to --out" "unexpected output file"
fi

printf '== summary: %d passed, %d failed ==\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
