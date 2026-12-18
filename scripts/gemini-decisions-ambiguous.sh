#!/usr/bin/env bash
# Ask the Gemini Decisions API only the model-check questions that the
# deterministic path and size rules leave open (#205).
#
#   scripts/gemini-decisions-ambiguous.sh --repo <owner/repo> --tier <skip|light|full|ambiguous> --base <sha> [--head <sha>]
#   scripts/gemini-decisions-ambiguous.sh --compare-results <d2.jsonl> <d1.jsonl> [--threshold <0..1>]
#
# --tier is the answer of the deterministic rules; this script never changes
# them and never calls the API unless --tier is exactly "ambiguous".
# Prints one JSON object. Exit 0: a decided outcome ("full" or "light").
# Exit 3: "ask-maintainer" (fail closed). Exit 2: usage error.
set -euo pipefail

MODEL="gemini-decision-2"
QUESTION="public_api"
DEFAULT_ENDPOINT="https://generativelanguage.googleapis.com/v1beta/decisions"
MAX_DIFF_BYTES=200000

repo=""
tier=""
base=""
head_ref="HEAD"
config_file="${GEMINI_DECISIONS_CONFIG_FILE:-}"
endpoint="${GEMINI_DECISIONS_ENDPOINT:-$DEFAULT_ENDPOINT}"
compare=0
cmp_a=""
cmp_b=""
threshold=""

usage() {
  cat <<'EOF'
Usage:
  scripts/gemini-decisions-ambiguous.sh --repo <owner/repo> --tier <skip|light|full|ambiguous> --base <sha> [--head <sha>] [--config <file>]
  scripts/gemini-decisions-ambiguous.sh --compare-results <decision-2.jsonl> <decision-1.jsonl> [--threshold <0..1>]
  scripts/gemini-decisions-ambiguous.sh --help

Options:
  --repo <owner/repo>  Repository whose visibility decides the key tier
  --tier <tier>        Outcome of the deterministic path and size rules: skip, light, full, or ambiguous
  --base <sha>         Base commit of the diff sent for an ambiguous tier
  --head <sha>         Head commit of the diff (default: HEAD)
  --config <file>      Consumer settings file (default: $GEMINI_DECISIONS_CONFIG_FILE, else $HOME/.config/agent-ops-kit/gemini-decisions.conf)
  --compare-results    Offline: compare recorded yes/no results of the two decision models on the same ids

Settings file (KEY=VALUE, consumer-provided; kit ships empty values):
  confidence_threshold             below this confidence the maintainer is asked
  paid_input_price_microusd_per_m  paid-tier input price, microUSD per 1M input tokens
  month_cap_microusd               monthly provider cap for projected cost
  calls_per_month                  expected calls per month for projected cost

Environment:
  GEMINI_DECISIONS_FREE_API_KEY    used only when the repository is PUBLIC
  GEMINI_DECISIONS_PAID_API_KEY    required for every repository that is not PUBLIC

Exit codes: 0 decided, 2 usage error, 3 ask the maintainer (fail closed)
EOF
}

die_usage() {
  printf 'gemini-decisions-ambiguous: %s\n' "$1" >&2
  exit 2
}

need_value() {
  [ "$#" -ge 2 ] || die_usage "$1 requires a value"
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --repo) need_value "$@"; repo="$2"; shift 2 ;;
    --tier) need_value "$@"; tier="$2"; shift 2 ;;
    --base) need_value "$@"; base="$2"; shift 2 ;;
    --head) need_value "$@"; head_ref="$2"; shift 2 ;;
    --config) need_value "$@"; config_file="$2"; shift 2 ;;
    --threshold) need_value "$@"; threshold="$2"; shift 2 ;;
    --compare-results)
      need_value "$@"
      [ "$#" -ge 3 ] || die_usage "--compare-results requires two files"
      compare=1; cmp_a="$2"; cmp_b="$3"; shift 3 ;;
    *) die_usage "unknown option: $1" ;;
  esac
done

command -v jq >/dev/null 2>&1 || die_usage "missing required command: jq"
command -v python3 >/dev/null 2>&1 || die_usage "missing required command: python3"

# is_unit_interval VALUE: 0 when VALUE is a finite number in [0, 1].
is_unit_interval() {
  python3 -c '
import math, sys
try:
    v = float(sys.argv[1])
except ValueError:
    sys.exit(1)
sys.exit(0 if math.isfinite(v) and 0.0 <= v <= 1.0 else 1)
' "$1"
}

if [ "$compare" -eq 1 ]; then
  [ -z "$repo$tier$base" ] || die_usage "--compare-results takes no --repo, --tier or --base"
  if [ ! -r "$cmp_a" ] || [ ! -r "$cmp_b" ]; then
    die_usage "--compare-results files must be readable"
  fi
  if [ -n "$threshold" ] && ! is_unit_interval "$threshold"; then
    die_usage "--threshold must be a number between 0 and 1"
  fi
  python3 - "$cmp_a" "$cmp_b" "$threshold" <<'PY'
import json, sys

def load(path):
    rows = {}
    with open(path, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if not line:
                continue
            r = json.loads(line)
            rows[str(r["id"])] = r
    return rows

a = load(sys.argv[1])
b = load(sys.argv[2])
thr = float(sys.argv[3]) if sys.argv[3] else None
ids = sorted(set(a) & set(b))

def summarize(rows):
    decided = [rows[i] for i in ids if "answer" in rows[i]]
    labeled = [r for r in decided if "label" in r]
    agreed = sum(1 for r in labeled if bool(r["answer"]) == bool(r["label"]))
    confs = sorted(float(r["confidence"]) for r in decided)
    out = {
        "rows": len(decided),
        "labeled": len(labeled),
        "agreed_with_label": agreed,
        "confidence_min": confs[0] if confs else None,
        "confidence_median": confs[len(confs) // 2] if confs else None,
        "input_tokens": sum(int(r.get("input_tokens") or 0) for r in decided),
    }
    if thr is not None:
        below = [r for r in decided if float(r["confidence"]) < thr]
        out["below_threshold"] = len(below)
        out["at_or_above_threshold"] = len(decided) - len(below)
    return out

both = [i for i in ids if "answer" in a[i] and "answer" in b[i]]
print(json.dumps({
    "paired_ids": len(ids),
    "gemini-decision-2": summarize(a),
    "gemini-decision-1": summarize(b),
    "models_agree": sum(1 for i in both if bool(a[i]["answer"]) == bool(b[i]["answer"])),
    "models_compared": len(both),
    "threshold": thr,
}, sort_keys=True))
PY
  exit 0
fi

[ -n "$repo" ] || die_usage "--repo is required"
[ -n "$tier" ] || die_usage "--tier is required"
case "$repo" in
  *[!A-Za-z0-9._/-]* | */*/* | /* | */) die_usage "--repo must be owner/repo" ;;
  */*) ;;
  *) die_usage "--repo must be owner/repo" ;;
esac

emit() { # OUTCOME REASON [extra jq args...]
  local outcome="$1" reason="$2"
  shift 2
  jq -cn --arg outcome "$outcome" --arg reason "$reason" --arg tier "$tier" --arg repo "$repo" \
    "$@" '{outcome:$outcome, reason:$reason, deterministic_tier:$tier, repo:$repo} + $ARGS.named'
}

finish() { # OUTCOME REASON [extra...]
  emit "$@"
  case "$1" in
    full|light|skip) exit 0 ;;
    *) exit 3 ;;
  esac
}

# The deterministic rules keep their answer. Only "ambiguous" reaches the API.
case "$tier" in
  skip|light|full) finish "$tier" "deterministic tier kept; no Decisions API call" --argjson api_called false ;;
  ambiguous) ;;
  *) die_usage "--tier must be skip, light, full or ambiguous" ;;
esac
[ -n "$base" ] || die_usage "--base is required for an ambiguous tier"

# ---- consumer settings -------------------------------------------------------
if [ -z "$config_file" ]; then
  config_file="${HOME:-}/.config/agent-ops-kit/gemini-decisions.conf"
fi
cfg_threshold=""
cfg_price=""
cfg_cap=""
cfg_calls=""
load_config() {
  local line k v seen=" "
  [ -f "$config_file" ] && [ -r "$config_file" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line="$(printf '%s' "$line" | tr -d '[:space:]')"
    [ -n "$line" ] || continue
    case "$line" in *=*) ;; *) return 1 ;; esac
    k="${line%%=*}"
    v="${line#*=}"
    case "$seen" in *" $k "*) return 1 ;; esac
    seen="$seen$k "
    case "$k" in
      confidence_threshold)
        is_unit_interval "$v" || return 1
        cfg_threshold="$v" ;;
      paid_input_price_microusd_per_m|month_cap_microusd|calls_per_month)
        case "$v" in ''|*[!0-9]*) return 1 ;; esac
        [ "${#v}" -le 15 ] || return 1
        case "$k" in
          paid_input_price_microusd_per_m) cfg_price="$v" ;;
          month_cap_microusd) cfg_cap="$v" ;;
          calls_per_month) cfg_calls="$v" ;;
        esac ;;
      *) return 1 ;;
    esac
  done < "$config_file"
  [ -n "$cfg_threshold" ]
}
if ! load_config; then
  finish ask-maintainer "consumer settings missing, unreadable or invalid (confidence_threshold is required)" --argjson api_called false
fi

# ---- visibility decides the key tier ---------------------------------------
# Only an exact PUBLIC from a successful lookup counts as public.
visibility="unknown"
if command -v gh >/dev/null 2>&1; then
  if vis_json="$(gh repo view "$repo" --json visibility 2>/dev/null)"; then
    v="$(printf '%s' "$vis_json" | jq -r 'if type == "object" and (.visibility | type) == "string" then .visibility else empty end' 2>/dev/null || true)"
    [ -z "$v" ] || visibility="$v"
  fi
fi

api_key=""
key_tier=""
cost_basis=""
if [ "$visibility" = "PUBLIC" ]; then
  if [ -n "${GEMINI_DECISIONS_FREE_API_KEY:-}" ]; then
    api_key="$GEMINI_DECISIONS_FREE_API_KEY"; key_tier="free"
  elif [ -n "${GEMINI_DECISIONS_PAID_API_KEY:-}" ]; then
    api_key="$GEMINI_DECISIONS_PAID_API_KEY"; key_tier="paid"
  fi
else
  if [ -n "${GEMINI_DECISIONS_PAID_API_KEY:-}" ]; then
    api_key="$GEMINI_DECISIONS_PAID_API_KEY"; key_tier="paid"
  else
    finish ask-maintainer "repository is not confirmed PUBLIC and no paid-tier key is set; nothing sent" \
      --argjson api_called false --arg visibility "$visibility"
  fi
fi
if [ -z "$api_key" ]; then
  finish ask-maintainer "no Decisions API key is set; nothing sent" --argjson api_called false --arg visibility "$visibility"
fi
if [ "$key_tier" = "paid" ]; then cost_basis="paid"; else cost_basis="free"; fi

# ---- diff --------------------------------------------------------------------
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/decisions-ambiguous.XXXXXX")"
trap 'rm -rf "$work_tmp"' EXIT
git rev-parse --verify --quiet "$base^{commit}" >/dev/null 2>&1 || finish ask-maintainer "base does not resolve" --argjson api_called false
git rev-parse --verify --quiet "$head_ref^{commit}" >/dev/null 2>&1 || finish ask-maintainer "head does not resolve" --argjson api_called false
git diff --no-color --no-ext-diff "$base" "$head_ref" > "$work_tmp/diff" 2>/dev/null || finish ask-maintainer "cannot read diff" --argjson api_called false
diff_bytes="$(wc -c < "$work_tmp/diff" | tr -d ' ')"
if [ "$diff_bytes" -eq 0 ] || [ "$diff_bytes" -gt "$MAX_DIFF_BYTES" ]; then
  finish ask-maintainer "diff is empty or larger than $MAX_DIFF_BYTES bytes" --argjson api_called false
fi

jq -n --rawfile input "$work_tmp/diff" --arg model "$MODEL" '{
  model: $model,
  input: $input,
  questions: {
    public_api: {
      type: "noul",
      instructions: "Does this diff change a public API surface, such as exported functions, types, command-line flags, config keys, workflow inputs, or file formats that other repositories or users depend on?",
      criteria: {
        true_description: "A caller or user outside this repository could observe a changed name, signature, flag, key, or format.",
        false_description: "Only internal code, tests, comments, or documentation change."
      }
    }
  }
}' > "$work_tmp/req.json"

command -v curl >/dev/null 2>&1 || finish ask-maintainer "missing required command: curl" --argjson api_called false
http_code="$(curl -q -sS --max-time 60 -o "$work_tmp/resp.json" -w '%{http_code}' -X POST "$endpoint" \
  -H "x-goog-api-key: $api_key" -H "Content-Type: application/json" \
  --data-binary "@$work_tmp/req.json" 2>/dev/null)" || http_code="000"
if [ "$http_code" != "200" ]; then
  finish ask-maintainer "Decisions API call failed (HTTP $http_code)" --argjson api_called true \
    --arg visibility "$visibility" --arg key_tier "$key_tier" --arg model "$MODEL"
fi

parsed="$(jq -r --arg q "$QUESTION" '
  .answers[$q] as $a
  | if ($a | type) == "object" and $a.type == "noul"
       and ($a.noul | type) == "number" and ($a.confidence | type) == "number"
       and $a.noul >= 0 and $a.noul <= 1 and $a.confidence >= 0 and $a.confidence <= 1
    then "\($a.noul) \($a.confidence) \(.usage.total_input_tokens // 0)"
    else empty end' "$work_tmp/resp.json" 2>/dev/null || true)"
if [ -z "$parsed" ]; then
  finish ask-maintainer "Decisions API response is missing or malformed" --argjson api_called true \
    --arg visibility "$visibility" --arg key_tier "$key_tier" --arg model "$MODEL"
fi
p_yes="${parsed%% *}"
rest="${parsed#* }"
conf="${rest%% *}"
in_tokens="${rest#* }"
case "$in_tokens" in ''|*[!0-9]*) in_tokens=0 ;; esac

proj_args=(--argjson input_tokens "$in_tokens")
if [ "$cost_basis" = "paid" ] && [ -n "$cfg_price" ]; then
  call_cost=$(( (in_tokens * cfg_price + 999999) / 1000000 ))
  proj_args+=(--argjson call_cost_microusd "$call_cost")
  if [ -n "$cfg_calls" ]; then
    month_cost=$(( call_cost * cfg_calls ))
    proj_args+=(--argjson projected_month_microusd "$month_cost")
    if [ -n "$cfg_cap" ]; then
      if [ "$month_cost" -le "$cfg_cap" ]; then fits=true; else fits=false; fi
      proj_args+=(--argjson projected_fits_cap "$fits")
    fi
  fi
fi

common=(--argjson api_called true --arg visibility "$visibility" --arg key_tier "$key_tier" --arg model "$MODEL"
  --argjson probability_yes "$p_yes" --argjson confidence "$conf" --argjson threshold "$cfg_threshold" "${proj_args[@]+"${proj_args[@]}"}")

below="$(python3 -c 'import sys; print("yes" if float(sys.argv[1]) < float(sys.argv[2]) else "no")' "$conf" "$cfg_threshold")"
if [ "$below" = "yes" ]; then
  finish ask-maintainer "confidence below threshold" "${common[@]+"${common[@]}"}"
fi
yes="$(python3 -c 'import sys; print("yes" if float(sys.argv[1]) >= 0.5 else "no")' "$p_yes")"
if [ "$yes" = "yes" ]; then
  finish full "confident: the diff changes a public API surface" "${common[@]+"${common[@]}"}"
fi
finish light "confident: the diff does not change a public API surface" "${common[@]+"${common[@]}"}"
