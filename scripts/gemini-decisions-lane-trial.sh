#!/usr/bin/env bash
# Evaluate Gemini Decisions API (gemini-decision-1) for kit lane selection
# against a sample of real past lane decisions, or summarize committed results.
#
# Usage:
#   scripts/gemini-decisions-lane-trial.sh [--samples <jsonl>] [--out <jsonl>]
#       [--threshold <0.0-1.0>] [--max-calls <1-60>] [--mock <dir>]
#   scripts/gemini-decisions-lane-trial.sh --summarize <results.jsonl>
#       [--threshold <0.0-1.0>] [--holdout-from <n>] [--recommend-adoption]
#   scripts/gemini-decisions-lane-trial.sh --help
#
# Exit codes:
#   0  Trial or summary completed
#   1  API, parse, or adoption-recommendation failure
#   2  Usage, configuration, or cap error
set -euo pipefail

# Default confidence threshold. Below this, ask the maintainer.
DEFAULT_THRESHOLD="0.70"
# Lanes with fewer than this many samples are reported as unmeasured.
MIN_SAMPLES="5"
# Public unit price for gemini-decision-1 input tokens, USD per 1M tokens.
# Output tokens are billed at $0. Source: https://aistudio.google.com/docs/pricing
INPUT_PRICE_USD_PER_MILLION="0.10"
MAX_CALLS_LIMIT="60"

script_dir="$(cd "$(dirname "$0")" && pwd -P)"
default_samples="$script_dir/tests/fixtures/gemini-decisions-lane/samples.jsonl"
default_endpoint="https://generativelanguage.googleapis.com/v1beta/decisions"

samples_path="$default_samples"
out_path=""
threshold="$DEFAULT_THRESHOLD"
max_calls="30"
mock_dir=""
endpoint="$default_endpoint"
summarize_path=""
holdout_from=""
recommend_adoption=0

usage() {
  cat <<EOF
Usage:
  scripts/gemini-decisions-lane-trial.sh [options]
  scripts/gemini-decisions-lane-trial.sh --summarize <results.jsonl> [options]
  scripts/gemini-decisions-lane-trial.sh --help

Options:
  --samples <path>        JSONL file of past lane decisions (default: scripts/tests/fixtures/gemini-decisions-lane/samples.jsonl)
  --out <path>            Optional JSONL path to write per-sample decision results
  --threshold <float>     Confidence threshold 0..1 below which the maintainer is asked (default: ${DEFAULT_THRESHOLD})
  --max-calls <int>       Maximum API calls allowed in this run, 1..${MAX_CALLS_LIMIT} (default: 30)
  --mock <dir>            Read mocked Decisions API responses from <dir>/<id>.json (no network)
  --endpoint <url>        Decisions API endpoint (default: ${default_endpoint})
  --summarize <path>      Print a JSON summary from a results JSONL file (no network)
  --holdout-from <n>      Summarize only samples with GitHub issue or pull number greater than n
  --recommend-adoption    Exit 1 if any lane is unmeasured (fewer than ${MIN_SAMPLES} samples) or the threshold was chosen in-sample
  --help                  Show this help

Environment:
  GEMINI_API_KEY          Required unless --mock or --summarize is provided. Never printed or written.

Exit codes:
  0  Completed
  1  API, parse, or adoption-recommendation failure
  2  Usage, configuration, or call-cap error
EOF
}

need_value() {
  if [ "$#" -lt 2 ]; then
    printf 'gemini-decisions-lane-trial: %s requires a value\n' "$1" >&2
    exit 2
  fi
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h)
      usage
      exit 0
      ;;
    --samples)
      need_value "$@"
      samples_path="$2"
      shift 2
      ;;
    --out)
      need_value "$@"
      out_path="$2"
      shift 2
      ;;
    --threshold)
      need_value "$@"
      threshold="$2"
      shift 2
      ;;
    --max-calls)
      need_value "$@"
      max_calls="$2"
      shift 2
      ;;
    --mock)
      need_value "$@"
      mock_dir="$2"
      shift 2
      ;;
    --endpoint)
      need_value "$@"
      endpoint="$2"
      shift 2
      ;;
    --summarize)
      need_value "$@"
      summarize_path="$2"
      shift 2
      ;;
    --holdout-from)
      need_value "$@"
      holdout_from="$2"
      shift 2
      ;;
    --recommend-adoption)
      recommend_adoption=1
      shift
      ;;
    *)
      printf 'gemini-decisions-lane-trial: unknown option: %s\n' "$1" >&2
      exit 2
      ;;
  esac
done

# Returns 0 when $1 is a finite number in [0, 1].
threshold_ok() {
  python3 -c '
import math
import sys
raw = sys.argv[1].strip()
try:
    value = float(raw)
except ValueError:
    sys.exit(1)
if not math.isfinite(value) or value < 0.0 or value > 1.0:
    sys.exit(1)
' "$1"
}

if ! command -v python3 >/dev/null 2>&1; then
  printf 'gemini-decisions-lane-trial: missing required command: python3\n' >&2
  exit 2
fi

if ! threshold_ok "$threshold"; then
  printf 'gemini-decisions-lane-trial: --threshold must be a number between 0 and 1 (got %s)\n' "$threshold" >&2
  exit 2
fi

if [ -n "$holdout_from" ]; then
  case "$holdout_from" in
    ''|*[!0-9]*)
      printf 'gemini-decisions-lane-trial: --holdout-from must be a positive integer (got %s)\n' "$holdout_from" >&2
      exit 2
      ;;
  esac
  if [ "$holdout_from" -lt 1 ]; then
    printf 'gemini-decisions-lane-trial: --holdout-from must be a positive integer (got %s)\n' "$holdout_from" >&2
    exit 2
  fi
fi

print_summary() {
  results_path="$1"
  python3 - "$results_path" "$threshold" "$MIN_SAMPLES" "$INPUT_PRICE_USD_PER_MILLION" "$holdout_from" "$recommend_adoption" <<'PY'
import json
import math
import re
import sys

results_path = sys.argv[1]
threshold = float(sys.argv[2])
min_samples = int(sys.argv[3])
price = float(sys.argv[4])
holdout_raw = sys.argv[5]
recommend_adoption = sys.argv[6] == "1"

def sample_number(row):
    match = re.search(r"(\d+)$", str(row.get("id", "")))
    if match:
        return int(match.group(1))
    match = re.search(r"#(\d+)", str(row.get("source", "")))
    if match:
        return int(match.group(1))
    return None

def percentile(vals, p):
    if len(vals) == 1:
        return vals[0]
    idx = (len(vals) - 1) * p
    lo = math.floor(idx)
    hi = math.ceil(idx)
    if lo == hi:
        return vals[lo]
    return vals[lo] + (vals[hi] - vals[lo]) * (idx - lo)

rows = []
try:
    with open(results_path, "r", encoding="utf-8") as handle:
        for line in handle:
            line = line.strip()
            if line:
                rows.append(json.loads(line))
except (OSError, json.JSONDecodeError) as exc:
    print(f"gemini-decisions-lane-trial: cannot read results: {exc}", file=sys.stderr)
    sys.exit(1)

threshold_chosen_in_sample = True
holdout_from = None
if holdout_raw != "":
    holdout_from = int(holdout_raw)
    threshold_chosen_in_sample = False
    rows = [
        row for row in rows
        if sample_number(row) is not None and sample_number(row) > holdout_from
    ]

if not rows:
    print("gemini-decisions-lane-trial: no samples evaluated.", file=sys.stderr)
    sys.exit(1)

n = len(rows)
agreed = sum(1 for row in rows if row["agreed"])
confs = sorted(row["confidence"] for row in rows)
total_in = sum(int(row.get("input_tokens") or 0) for row in rows)
total_out = sum(int(row.get("output_tokens") or 0) for row in rows)
cost_usd = (total_in / 1_000_000.0) * price

lane_names = sorted({row["recorded_lane"] for row in rows})
lanes = {}
unmeasured = []
for lane in lane_names:
    group = [row for row in rows if row["recorded_lane"] == lane]
    count = len(group)
    lane_agreed = sum(1 for row in group if row["agreed"])
    measured = count >= min_samples
    entry = {
        "samples": count,
        "agreed": lane_agreed,
        "measured": measured,
    }
    if not measured:
        entry["status"] = "unmeasured"
        unmeasured.append(lane)
    lanes[lane] = entry

counts = {}
for row in rows:
    lane = row["recorded_lane"]
    counts[lane] = counts.get(lane, 0) + 1
majority_lane = sorted(counts.items(), key=lambda item: (-item[1], item[0]))[0][0]
baseline_agreed = counts[majority_lane]

above = [row for row in rows if row["confidence"] >= threshold]
below = [row for row in rows if row["confidence"] < threshold]
above_ok = sum(1 for row in above if row["agreed"])
below_ok = sum(1 for row in below if row["agreed"])

buckets = {
    "<0.50": sum(1 for conf in confs if conf < 0.50),
    "0.50-0.69": sum(1 for conf in confs if 0.50 <= conf < 0.70),
    "0.70-0.84": sum(1 for conf in confs if 0.70 <= conf < 0.85),
    ">=0.85": sum(1 for conf in confs if conf >= 0.85),
}

disagreements = [
    {
        "id": row["id"],
        "source": row.get("source", ""),
        "recorded_lane": row["recorded_lane"],
        "predicted_lane": row["predicted_lane"],
        "confidence": row["confidence"],
    }
    for row in rows
    if not row["agreed"]
]

summary = {
    "samples": n,
    "agreed": agreed,
    "agreement": f"{agreed}/{n}",
    "agreement_rate": agreed / n,
    "baseline": {
        "lane": majority_lane,
        "agreed": baseline_agreed,
        "total": n,
        "agreement": f"{baseline_agreed}/{n}",
    },
    "confidence_summary": {
        "min": confs[0],
        "p25": percentile(confs, 0.25),
        "median": percentile(confs, 0.50),
        "p75": percentile(confs, 0.75),
        "max": confs[-1],
    },
    "confidence_buckets": buckets,
    "threshold": threshold,
    "threshold_chosen_in_sample": threshold_chosen_in_sample,
    "holdout_from": holdout_from,
    "above_threshold": {
        "agreed": above_ok,
        "total": len(above),
        "agreement": f"{above_ok}/{len(above)}" if above else "0/0",
    },
    "below_threshold": {
        "agreed": below_ok,
        "total": len(below),
        "agreement": f"{below_ok}/{len(below)}" if below else "0/0",
    },
    "min_samples": min_samples,
    "lanes": lanes,
    "unmeasured_lanes": unmeasured,
    "disagreements": disagreements,
    "usage": {
        "input_tokens": total_in,
        "output_tokens": total_out,
        "avg_input_tokens": total_in / n,
        "input_price_usd_per_million": price,
        "cost_usd": cost_usd,
    },
}

print(json.dumps(summary, indent=2))

if recommend_adoption:
    reasons = []
    if threshold_chosen_in_sample:
        reasons.append(
            "threshold was chosen in-sample; rerun with --holdout-from on newer samples"
        )
    if unmeasured:
        reasons.append(
            "unmeasured lanes: " + ", ".join(unmeasured)
        )
    if reasons:
        for reason in reasons:
            print(f"gemini-decisions-lane-trial: cannot recommend adoption: {reason}", file=sys.stderr)
        sys.exit(1)
PY
}

if [ -n "$summarize_path" ]; then
  if [ -n "$mock_dir" ] || [ -n "$out_path" ] || [ "$samples_path" != "$default_samples" ] || [ "$endpoint" != "$default_endpoint" ] || [ "$max_calls" != "30" ]; then
    printf 'gemini-decisions-lane-trial: --summarize cannot be combined with --samples, --out, --mock, --endpoint, or --max-calls\n' >&2
    exit 2
  fi
  if [ ! -f "$summarize_path" ]; then
    printf 'gemini-decisions-lane-trial: results file not found: %s\n' "$summarize_path" >&2
    exit 2
  fi
  print_summary "$summarize_path"
  exit $?
fi

case "$max_calls" in
  ''|*[!0-9]*)
    printf 'gemini-decisions-lane-trial: --max-calls must be an integer (got %s)\n' "$max_calls" >&2
    exit 2
    ;;
esac

if [ "$max_calls" -lt 1 ] || [ "$max_calls" -gt "$MAX_CALLS_LIMIT" ]; then
  printf 'gemini-decisions-lane-trial: --max-calls must be between 1 and %s (got %s)\n' "$MAX_CALLS_LIMIT" "$max_calls" >&2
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

if ! command -v jq >/dev/null 2>&1; then
  printf 'gemini-decisions-lane-trial: missing required command: jq\n' >&2
  exit 2
fi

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

    http_code="$(curl -q -sS -o "$resp_file" -w '%{http_code}' -X POST "$endpoint" \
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

print_summary "$results_file"
