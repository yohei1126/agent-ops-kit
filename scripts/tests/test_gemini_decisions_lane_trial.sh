#!/usr/bin/env bash
# Deterministic offline tests for scripts/gemini-decisions-lane-trial.sh.
# No network. Bash 3.2 compatible.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
trial_script="$repo_root/scripts/gemini-decisions-lane-trial.sh"
committed_results="$repo_root/scripts/tests/fixtures/gemini-decisions-lane/results.jsonl"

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

expect_json() {
  if printf '%s\n' "$out" | jq -e "$2" >/dev/null 2>&1; then
    ok "$1"
  else
    bad "$1" "jq $2 failed; stdout: $out"
  fi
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
expect_out "help documents --summarize" "--summarize"
expect_out "help documents --holdout-from" "--holdout-from"
expect_out "help documents default threshold 0.70" "0.70"

run_trial --max-calls 61
expect_status "max-calls > 60 exits 2" 2
expect_err "max-calls > 60 explains limit" "between 1 and 60"

run_trial --samples "$work_tmp/missing.jsonl"
expect_status "missing samples exits 2" 2

GEMINI_API_KEY="" run_trial
expect_status "missing GEMINI_API_KEY without --mock exits 2" 2
expect_err "missing GEMINI_API_KEY mentions --mock" "--mock"

run_trial --threshold foo
expect_status "non-numeric threshold exits 2" 2
expect_err "non-numeric threshold names the flag" "--threshold must be a number between 0 and 1"

run_trial --threshold 1.5
expect_status "threshold above 1 exits 2" 2
expect_err "threshold above 1 names the range" "between 0 and 1"

run_trial --threshold -0.1
expect_status "negative threshold exits 2" 2
expect_err "negative threshold names the range" "between 0 and 1"

run_trial --holdout-from abc
expect_status "non-integer holdout-from exits 2" 2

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
expect_json "reports 3 samples" '.samples == 3'
expect_json "reports 2/3 agreement" '.agreed == 2 and .agreement == "2/3"'
expect_json "reports above threshold 2/2" '.above_threshold.agreement == "2/2"'
expect_json "reports below threshold 0/1" '.below_threshold.agreement == "0/1"'
expect_json "reports 300 input tokens and 0 output tokens" '.usage.input_tokens == 300 and .usage.output_tokens == 0'

if [ -f "$mock_out" ] && [ "$(wc -l < "$mock_out" | tr -d ' ')" -eq 3 ]; then
  ok "writes 3 result lines to --out"
else
  bad "writes 3 result lines to --out" "unexpected output file"
fi

printf '== missing and invalid mock, max-calls truncation ==\n'

GEMINI_API_KEY="" run_trial --samples "$mock_samples" --mock "$work_tmp/missing-mocks"
expect_status "missing mock file exits 1" 1
expect_err "missing mock file names the path" "missing mock file"

cat <<'EOF' > "$mock_dir/s2.json"
{"answers":{"lane":{"choice":"","confidence":0.80}},"usage":{"total_input_tokens":120,"total_output_tokens":0}}
EOF
GEMINI_API_KEY="" run_trial --samples "$mock_samples" --mock "$mock_dir"
expect_status "invalid mock payload exits 1" 1
expect_err "invalid mock payload names the sample" "invalid response payload for s2"
# Restore a valid s2 mock for later reuse.
cat <<'EOF' > "$mock_dir/s2.json"
{"answers":{"lane":{"choice":"docs","confidence":0.80,"type":"choice"}},"usage":{"total_input_tokens":120,"total_output_tokens":0}}
EOF

trunc_out="$work_tmp/trunc.jsonl"
GEMINI_API_KEY="" run_trial --samples "$mock_samples" --mock "$mock_dir" --max-calls 2 --out "$trunc_out"
expect_status "max-calls truncation exits 0" 0
expect_json "max-calls 2 evaluates 2 samples" '.samples == 2'
if [ -f "$trunc_out" ] && [ "$(wc -l < "$trunc_out" | tr -d ' ')" -eq 2 ]; then
  ok "max-calls 2 writes 2 result lines"
else
  bad "max-calls 2 writes 2 result lines" "unexpected output file"
fi

printf '== committed results summary ==\n'

run_trial --summarize "$committed_results"
expect_status "summarize of committed results exits 0" 0
expect_json "agreement is 28/30" '.agreed == 28 and .samples == 30 and .agreement == "28/30"'
expect_json "always-majority baseline is coding 20/30" '.baseline.lane == "coding" and .baseline.agreed == 20 and .baseline.total == 30 and .baseline.agreement == "20/30"'
expect_json "review is unmeasured with 2 samples" '.lanes.review.status == "unmeasured" and .lanes.review.samples == 2 and .lanes.review.measured == false'
expect_json "security-review is unmeasured with 1 sample" '.lanes["security-review"].status == "unmeasured" and .lanes["security-review"].samples == 1 and .lanes["security-review"].measured == false'
expect_json "coding and docs are measured" '.lanes.coding.measured == true and .lanes.coding.samples == 20 and .lanes.docs.measured == true and .lanes.docs.samples == 7'
expect_json "27/27 above 0.70 is flagged in-sample" '.above_threshold.agreed == 27 and .above_threshold.total == 27 and .above_threshold.agreement == "27/27" and .threshold_chosen_in_sample == true'
expect_json "confidence buckets match the committed set" '.confidence_buckets["<0.50"] == 2 and .confidence_buckets["0.50-0.69"] == 1 and .confidence_buckets["0.70-0.84"] == 5 and .confidence_buckets[">=0.85"] == 22'
expect_json "usage uses the public input unit price" '.usage.input_tokens == 9403 and .usage.output_tokens == 0 and .usage.input_price_usd_per_million == 0.10'

run_trial --summarize "$committed_results" --recommend-adoption
expect_status "recommend-adoption on in-sample unmeasured set exits 1" 1
expect_err "recommend-adoption flags in-sample threshold" "chosen in-sample"
expect_err "recommend-adoption flags unmeasured lanes" "unmeasured lanes"

run_trial --summarize "$committed_results" --holdout-from 200
expect_status "holdout-from 200 exits 0" 0
expect_json "holdout-from 200 is not in-sample" '.threshold_chosen_in_sample == false and .holdout_from == 200'
expect_json "holdout-from 200 keeps only newer samples" '.samples == 1 and .lanes.coding.samples == 1'

run_trial --summarize "$work_tmp/missing-results.jsonl"
expect_status "missing summarize file exits 2" 2

printf '== summary: %d passed, %d failed ==\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
