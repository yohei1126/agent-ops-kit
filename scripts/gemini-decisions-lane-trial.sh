#!/usr/bin/env bash
# Evaluate Gemini Decisions API (gemini-decision-1) for kit lane selection
# against a sample of real past lane decisions.
#
# Usage:
#   scripts/gemini-decisions-lane-trial.sh [--samples <jsonl>] [--out <jsonl>]
#       [--threshold <0.0-1.0>] [--max-calls <1-60>] [--mock <dir>]
#   scripts/gemini-decisions-lane-trial.sh --help
#
# Exit codes:
#   0  Trial completed and summary printed
#   1  API or parse failure
#   2  Usage, configuration, or cap error (e.g. missing GEMINI_API_KEY, max-calls > 60)
set -euo pipefail

script_dir="$(cd "$(dirname "$0")" && pwd -P)"
default_samples="$script_dir/tests/fixtures/gemini-decisions-lane/samples.jsonl"
default_endpoint="https://generativelanguage.googleapis.com/v1beta/decisions"

samples_path="$default_samples"
out_path=""
threshold="0.70"
max_calls="30"
mock_dir=""
endpoint="$default_endpoint"

usage() {
  cat <<'EOF'
Usage:
  scripts/gemini-decisions-lane-trial.sh [options]
  scripts/gemini-decisions-lane-trial.sh --help

Options:
  --samples <path>     JSONL file of past lane decisions (default: scripts/tests/fixtures/gemini-decisions-lane/samples.jsonl)
  --out <path>         Optional JSONL path to write per-sample decision results
  --threshold <float>  Confidence threshold below which the maintainer is asked (default: 0.70)
  --max-calls <int>    Maximum API calls allowed in this run, 1..60 (default: 30)
  --mock <dir>         Read mocked Decisions API responses from <dir>/<id>.json (no network)
  --endpoint <url>     Decisions API endpoint (default: https://generativelanguage.googleapis.com/v1beta/decisions)
  --help               Show this help

Environment:
  GEMINI_API_KEY       Required unless --mock is provided. Never printed or written.

Exit codes:
  0  Completed
  1  API or response parse failure
  2  Usage, configuration, or call-cap error
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h)
      usage
      exit 0
      ;;
    --samples)
      [ "$#" -ge 2 ] || { printf 'gemini-decisions-lane-trial: --samples requires a value\n' >&2; exit 2; }
      samples_path="$2"
      shift 2
      ;;
    --out)
      [ "$#" -ge 2 ] || { printf 'gemini-decisions-lane-trial: --out requires a value\n' >&2; exit 2; }
      out_path="$2"
      shift 2
      ;;
    --threshold)
      [ "$#" -ge 2 ] || { printf 'gemini-decisions-lane-trial: --threshold requires a value\n' >&2; exit 2; }
      threshold="$2"
      shift 2
      ;;
    --max-calls)
      [ "$#" -ge 2 ] || { printf 'gemini-decisions-lane-trial: --max-calls requires a value\n' >&2; exit 2; }
      max_calls="$2"
      shift 2
      ;;
    --mock)
      [ "$#" -ge 2 ] || { printf 'gemini-decisions-lane-trial: --mock requires a value\n' >&2; exit 2; }
      mock_dir="$2"
      shift 2
      ;;
    --endpoint)
      [ "$#" -ge 2 ] || { printf 'gemini-decisions-lane-trial: --endpoint requires a value\n' >&2; exit 2; }
      endpoint="$2"
      shift 2
      ;;
    *)
      printf 'gemini-decisions-lane-trial: unknown option: %s\n' "$1" >&2
      exit 2
      ;;
  esac
done

case "$max_calls" in
  ''|*[!0-9]*)
    printf 'gemini-decisions-lane-trial: --max-calls must be an integer (got %s)\n' "$max_calls" >&2
    exit 2
    ;;
esac

if [ "$max_calls" -lt 1 ] || [ "$max_calls" -gt 60 ]; then
  printf 'gemini-decisions-lane-trial: --max-calls must be between 1 and 60 (got %s)\n' "$max_calls" >&2
  exit 2
fi

if [ ! -f "$samples_path" ]; then
  printf 'gemini-decisions-lane-trial: samples file not found: %s\n' "$samples_path" >&2
  exit 2
fi

if [ -z "$mock_dir" ] && [ -z "${GEMINI_API_KEY:-}" ]; then
  printf 'gemini-decisions-lane-trial: GEMINI_API_KEY is not set (use --mock for offline runs)\n' >&2
  exit 2
fi

for cmd in jq python3; do
  if ! command -v "$cmd" >/dev/null 2>&1; then
    printf 'gemini-decisions-lane-trial: missing required command: %s\n' "$cmd" >&2
    exit 2
  fi
done

if [ -z "$mock_dir" ] && ! command -v curl >/dev/null 2>&1; then
  printf 'gemini-decisions-lane-trial: missing required command: curl\n' >&2
  exit 2
fi

work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/decisions-trial.XXXXXX")"
trap 'rm -rf "$work_tmp"' EXIT

results_file="$work_tmp/results.jsonl"
: > "$results_file"

call_count=0
while IFS= read -r line || [ -n "$line" ]; do
  [ -n "$line" ] || continue
  if [ "$call_count" -ge "$max_calls" ]; then
    break
  fi

  sample_id="$(printf '%s\n' "$line" | jq -r '.id')"
  sample_source="$(printf '%s\n' "$line" | jq -r '.source')"
  recorded_lane="$(printf '%s\n' "$line" | jq -r '.recorded_lane')"
  input_text="$(printf '%s\n' "$line" | jq -r '.input')"

  resp_file="$work_tmp/resp_${sample_id}.json"
  if [ -n "$mock_dir" ]; then
    mock_file="$mock_dir/${sample_id}.json"
    if [ ! -f "$mock_file" ]; then
      printf 'gemini-decisions-lane-trial: missing mock file: %s\n' "$mock_file" >&2
      exit 1
    fi
    cp "$mock_file" "$resp_file"
  else
    req_file="$work_tmp/req_${sample_id}.json"
    jq -n --arg input "$input_text" '{
      model: "gemini-decision-1",
      input: $input,
      questions: {
        lane: {
          type: "choice",
          instructions: "Select the execution lane for this task in agent-ops-kit.",
          criteria: {
            coding: "Code changes, shell scripts, CI checks, tests, adapters, or policy rules.",
            docs: "Documentation, Markdown prose, runbooks, or rule-sync updates with no code changes.",
            review: "Pull request review, model review calibration, or review-launcher tuning.",
            "security-review": "Security audit, vulnerability triage, secret/token hygiene, or security-sensitive review."
          }
        }
      }
    }' > "$req_file"

    http_code="$(curl -sS -o "$resp_file" -w '%{http_code}' -X POST "$endpoint" \
      -H "x-goog-api-key: $GEMINI_API_KEY" \
      -H "Content-Type: application/json" \
      --data-binary "@$req_file")"

    if [ "$http_code" != "200" ]; then
      printf 'gemini-decisions-lane-trial: API error HTTP %s for %s\n' "$http_code" "$sample_id" >&2
      cat "$resp_file" >&2
      exit 1
    fi
  fi

  predicted_lane="$(jq -r '.answers.lane.choice // empty' "$resp_file")"
  confidence="$(jq -r '.answers.lane.confidence // empty' "$resp_file")"
  in_tokens="$(jq -r '.usage.total_input_tokens // 0' "$resp_file")"
  out_tokens="$(jq -r '.usage.total_output_tokens // 0' "$resp_file")"

  if [ -z "$predicted_lane" ] || [ -z "$confidence" ]; then
    printf 'gemini-decisions-lane-trial: invalid response payload for %s\n' "$sample_id" >&2
    exit 1
  fi

  jq -cn \
    --arg id "$sample_id" \
    --arg source "$sample_source" \
    --arg recorded_lane "$recorded_lane" \
    --arg predicted_lane "$predicted_lane" \
    --argjson confidence "$confidence" \
    --argjson input_tokens "$in_tokens" \
    --argjson output_tokens "$out_tokens" \
    '{
      id: $id,
      source: $source,
      recorded_lane: $recorded_lane,
      predicted_lane: $predicted_lane,
      agreed: ($recorded_lane == $predicted_lane),
      confidence: $confidence,
      input_tokens: $input_tokens,
      output_tokens: $output_tokens
    }' >> "$results_file"

  call_count=$((call_count + 1))
done < "$samples_path"

if [ -n "$out_path" ]; then
  mkdir -p "$(dirname "$out_path")"
  cp "$results_file" "$out_path"
fi

python3 - "$results_file" "$threshold" <<'PY'
import json
import math
import sys

results_path = sys.argv[1]
threshold = float(sys.argv[2])

rows = []
with open(results_path, "r", encoding="utf-8") as f:
    for line in f:
        line = line.strip()
        if line:
            rows.append(json.loads(line))

n = len(rows)
if n == 0:
    print("No samples evaluated.", file=sys.stderr)
    sys.exit(1)

agreed = sum(1 for r in rows if r["agreed"])
confs = sorted(r["confidence"] for r in rows)
total_in = sum(r["input_tokens"] for r in rows)
total_out = sum(r["output_tokens"] for r in rows)
cost_usd = (total_in / 1_000_000.0) * 0.10

def pct(vals, p):
    if len(vals) == 1:
        return vals[0]
    idx = (len(vals) - 1) * p
    lo = math.floor(idx)
    hi = math.ceil(idx)
    if lo == hi:
        return vals[lo]
    return vals[lo] + (vals[hi] - vals[lo]) * (idx - lo)

above = [r for r in rows if r["confidence"] >= threshold]
below = [r for r in rows if r["confidence"] < threshold]
above_ok = sum(1 for r in above if r["agreed"])
below_ok = sum(1 for r in below if r["agreed"])

buckets = {
    "<0.50": sum(1 for c in confs if c < 0.50),
    "0.50-0.69": sum(1 for c in confs if 0.50 <= c < 0.70),
    "0.70-0.84": sum(1 for c in confs if 0.70 <= c < 0.85),
    ">=0.85": sum(1 for c in confs if c >= 0.85),
}

print(f"samples={n}")
print(f"agreed={agreed}/{n} ({agreed / n * 100:.1f}%)")
print(
    f"confidence_summary=min:{confs[0]:.4f} p25:{pct(confs, 0.25):.4f} "
    f"median:{pct(confs, 0.50):.4f} p75:{pct(confs, 0.75):.4f} max:{confs[-1]:.4f}"
)
print(
    "confidence_buckets="
    + " ".join(f"{k}:{v}" for k, v in buckets.items())
)
print(
    f"threshold={threshold:.2f} "
    f"above={above_ok}/{len(above)} "
    f"below_ask_maintainer={below_ok}/{len(below)}"
)
print(
    f"usage=input_tokens:{total_in} output_tokens:{total_out} "
    f"avg_input_tokens:{total_in / n:.1f} cost_usd:{cost_usd:.6f}"
)

disagreements = [r for r in rows if not r["agreed"]]
if disagreements:
    print("disagreements:")
    for r in disagreements:
        print(
            f"  - {r['id']} ({r['source']}): recorded={r['recorded_lane']} "
            f"predicted={r['predicted_lane']} confidence={r['confidence']:.4f}"
        )
PY
