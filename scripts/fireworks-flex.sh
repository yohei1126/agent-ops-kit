#!/usr/bin/env bash
# One chat-completions call to Fireworks, for a pay-per-use lane a consumer
# configures (see docs/agy-quota-and-coding-lanes.md). Flex routers are preferred when one
# exists for the model. Thinking is turned off in the request, because a
# thinking model can spend the whole output budget on reasoning and return no
# answer. By default an empty answer or finish_reason=length is a failure:
# nothing is written to --out and the exit code is not 0. A one-token probe can
# explicitly allow non-empty capped text. Bash 3.2 compatible. Never prints the
# API key. This is the only network call; tests use a fake curl.
set -euo pipefail

script="fireworks-flex"
self_dir="$(cd "$(dirname "$0")" && pwd)"
policy_eval="$self_dir/policy-eval.sh"

case "$-" in
  *x*) printf '%s: refusing to run with xtrace on\n' "$script" >&2; exit 2 ;;
esac
case "${SHELLOPTS:-}" in
  *xtrace*) printf '%s: refusing to run with xtrace on\n' "$script" >&2; exit 2 ;;
esac

usage() {
  cat <<'USAGE'
Usage: scripts/fireworks-flex.sh --prompt-file FILE --out FILE [options]
       scripts/fireworks-flex.sh --preflight [--out FILE] [options]

Sends the prompt file, then each --input-file, as one user message and writes
the answer text to --out. Preflight sends only a one-token "ping" probe.

Options (env in brackets):
  --prompt-file FILE     Instructions (required except with --preflight)
  --input-file FILE      Extra text appended after the prompt; repeatable
  --out FILE             Answer file (required except with --preflight);
                         removed first thing and written only on success
  --review               Model-check review; thinking-only GLM 5.3 routers
                         default to 16384 tokens and reasoning_effort low
  --preflight            Send only max_tokens 1 with the fixed prompt "ping";
                         ignore prompt/input contents and never write --out
  --preflight-above N    With --review, preflight when total input bytes exceed
                         N [default 30720]; 0 always preflights; other calls
                         never preflight
  --model ID             Model id [FIREWORKS_MODEL, default
                         accounts/fireworks/routers/deepseek-v4p1-flash-1017-flex]
                         Also supports the Flex routers
                         accounts/fireworks/routers/glm-5p3-flex and
                         accounts/fireworks/routers/glm-5p3-flash-flex.
                         These GLM 5.3 routers are thinking-only and reject
                         reasoning_effort none, so with them the default
                         effort becomes low, and an explicit
                         --reasoning-effort none is a usage error.
  --service-tier V       default (no service_tier key) or spot
                         [FIREWORKS_SERVICE_TIER, default default]. Spot sends
                         service_tier:"spot" and retries HTTP 429 or 503 at
                         most twice, always with the same tier; it never falls
                         back to the Standard tier. A numeric Retry-After is
                         honored, capped at five seconds. The fallback delay is
                         FIREWORKS_SPOT_RETRY_DELAY_S seconds [default 2].
  --max-tokens N         Output cap, counts reasoning too [default 8192]
  --reasoning-effort V   none (default), low, medium, high, or a positive
                         integer. Anything but none can spend the cap on
                         reasoning; the launcher still fails closed then.
  --allow-length-with-content
                         Accept a non-empty answer at the output cap (for a
                         one-token probe); an empty answer still fails
  --dry-run              Print the request summary and send nothing
  -h, --help

Needs FIREWORKS_API_KEY (never printed), curl and jq. FIREWORKS_BASE_URL
overrides https://api.fireworks.ai/inference/v1 (tests only).
Send only text that is allowed to leave for a third-party provider. Input and
answer are refused when they match a secret pattern from policy/rules.

Exit codes: 0 answer written, 1 empty answer, truncated answer or refused
input, 2 usage error, 3 provider or dependency error.
USAGE
}

# redact TEXT: removes the exact API key from text that came from the network, so
# a provider or curl message that echoes it cannot reach the terminal or a log.
redact() {
  local t="$1"
  [ -z "${FIREWORKS_API_KEY:-}" ] || t="${t//"$FIREWORKS_API_KEY"/[redacted]}"
  printf '%s' "$t"
}
die() { printf '%s: %s\n' "$script" "$1" >&2; exit "${2:-1}"; }

prompt_file=""
out_file=""
model="${FIREWORKS_MODEL:-accounts/fireworks/routers/deepseek-v4p1-flash-1017-flex}"
service_tier="${FIREWORKS_SERVICE_TIER:-default}"
max_tokens=8192
max_tokens_explicit=0
effort="none"
effort_explicit=0
review=0
preflight=0
preflight_above=30720
# Thinking-only models that reject reasoning_effort none. For these, the
# default effort becomes low; an explicit none is refused before any call.
thinking_only_models="
accounts/fireworks/routers/glm-5p3-flex
accounts/fireworks/routers/glm-5p3-flash-flex
"
allow_length_with_content=0
dry=0
parse_err=""
inputs=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h | --help) usage; exit 0 ;;
    --dry-run) dry=1; shift ;;
    --review) review=1; shift ;;
    --preflight) preflight=1; shift ;;
    --allow-length-with-content) allow_length_with_content=1; shift ;;
    --prompt-file | --input-file | --out | --model | --service-tier | --max-tokens | --reasoning-effort | --preflight-above)
      if [ "$#" -lt 2 ]; then parse_err="$1 needs a value"; break; fi
      case "$1" in
        --prompt-file) prompt_file="$2" ;;
        --input-file) inputs+=("$2") ;;
        --out) out_file="$2" ;;
        --model) model="$2" ;;
        --service-tier) service_tier="$2" ;;
        --max-tokens) max_tokens="$2"; max_tokens_explicit=1 ;;
        --reasoning-effort) effort="$2"; effort_explicit=1 ;;
        --preflight-above) preflight_above="$2" ;;
      esac
      shift 2 ;;
    *) parse_err="${parse_err:-unknown option: $1}"; shift ;;
  esac
done

# A failed run must never leave an older answer behind for a caller to use, so
# the answer file is removed as soon as it is known, before any check that can
# refuse. A dry run changes nothing. The answer file may not be an input file.
[ "$preflight" = 1 ] || [ -n "$out_file" ] || die "${parse_err:---out is required}" 2
# Same string or same file (an alias such as ./a and a, or a link) is refused.
same_file() { [ "$1" = "$2" ] || { [ -e "$1" ] && [ -e "$2" ] && [ "$1" -ef "$2" ]; }; }
if [ -n "$out_file" ]; then
  if [ -n "$prompt_file" ] && same_file "$out_file" "$prompt_file"; then die "--out must not be the prompt file" 2; fi
  if [ "${#inputs[@]}" -gt 0 ]; then
    for f in "${inputs[@]+"${inputs[@]}"}"; do ! same_file "$out_file" "$f" || die "--out must not be an input file" 2; done
  fi
  [ "$dry" = 1 ] || rm -f "$out_file"
fi
[ -z "$parse_err" ] || die "$parse_err" 2
if [ "$preflight" != 1 ]; then
  [ -n "$prompt_file" ] || die "--prompt-file is required" 2
  [ -f "$prompt_file" ] || die "prompt file not found: $prompt_file" 2
  if [ "${#inputs[@]}" -gt 0 ]; then
    for f in "${inputs[@]+"${inputs[@]}"}"; do [ -f "$f" ] || die "input file not found: $f" 2; done
  fi
fi
# Numbers are normalized as decimal first (010 is 10, 000 is zero), so the JSON
# below never gets a leading-zero literal and zero is refused after normalizing.
case "$max_tokens" in '' | *[!0-9]*) die "--max-tokens must be a positive integer" 2 ;; esac
[ "${#max_tokens}" -le 9 ] || die "--max-tokens is too large" 2
max_tokens=$((10#$max_tokens))
[ "$max_tokens" -gt 0 ] || die "--max-tokens must be a positive integer" 2
case "$preflight_above" in '' | *[!0-9]*) die "--preflight-above must be a non-negative integer" 2 ;; esac
[ "${#preflight_above}" -le 9 ] || die "--preflight-above is too large" 2
preflight_above=$((10#$preflight_above))
case "$effort" in
  none | low | medium | high) effort_json="\"$effort\"" ;;
  '' | *[!0-9]*) die "--reasoning-effort must be none, low, medium, high or a positive integer" 2 ;;
  *)
    [ "${#effort}" -le 9 ] || die "--reasoning-effort is too large" 2
    effort=$((10#$effort))
    [ "$effort" -gt 0 ] || die "--reasoning-effort must be none, low, medium, high or a positive integer" 2
    effort_json="$effort"
    ;;
esac
thinking_only=0
while IFS= read -r m; do
  if [ -n "$m" ] && [ "$m" = "$model" ]; then thinking_only=1; fi
done <<EOF_THINKING_ONLY
$thinking_only_models
EOF_THINKING_ONLY
if [ "$thinking_only" = 1 ]; then
  if [ "$effort_explicit" = 0 ]; then
    effort="low"
    effort_json='"low"'
  elif [ "$effort" = none ]; then
    die "$model is thinking-only and rejects --reasoning-effort none; use low, medium, high or a positive integer" 2
  fi
  if [ "$review" = 1 ] && [ "$max_tokens_explicit" = 0 ]; then
    max_tokens=16384
  fi
fi
case "$service_tier" in
  default | spot) ;;
  *) die "--service-tier must be default or spot" 2 ;;
esac
spot_retry_delay="${FIREWORKS_SPOT_RETRY_DELAY_S:-2}"
case "$spot_retry_delay" in '' | *[!0-9]*) die "FIREWORKS_SPOT_RETRY_DELAY_S must be an integer from 0 through 5" 2 ;; esac
[ "${#spot_retry_delay}" -le 2 ] || die "FIREWORKS_SPOT_RETRY_DELAY_S must be an integer from 0 through 5" 2
spot_retry_delay=$((10#$spot_retry_delay))
[ "$spot_retry_delay" -le 5 ] || die "FIREWORKS_SPOT_RETRY_DELAY_S must be an integer from 0 through 5" 2
spot_max_attempts=3
spot_retry_cap_s=5
case "$model" in
  accounts/*) ;;
  *) die "--model must be a Fireworks id starting with accounts/" 2 ;;
esac
command -v jq >/dev/null 2>&1 || die "jq is required" 3

tmpd="$(mktemp -d "${TMPDIR:-/tmp}/fireworks-flex.XXXXXX")"
trap 'rm -rf "$tmpd"' EXIT

# The secret patterns are policy data. An evaluator failure or an empty list
# refuses the run instead of skipping the scan.
patterns="$("$policy_eval" --list-forbids --action gemini-batch.input-scan)" || die "could not read the secret patterns; refused" 3
[ -n "$patterns" ] || die "the secret pattern list is empty; refused" 3

# scan_file FILE LABEL: 0 clean; 1 hit or grep error (prints the pattern label,
# never the match).
scan_file() {
  local _id ere label hit=0 rc
  while IFS="$(printf '\t')" read -r _id ere label; do
    [ -n "$ere" ] || continue
    rc=0
    LC_ALL=C grep -Eq -- "$ere" "$1" || rc=$?
    if [ "$rc" = 0 ]; then
      printf '%s: secret pattern (%s) in %s; refused\n' "$script" "$label" "$2" >&2
      hit=1
    elif [ "$rc" != 1 ]; then
      printf '%s: pattern scan failed (%s) on %s; refused\n' "$script" "$label" "$2" >&2
      hit=1
    fi
  done <<EOF_PATTERNS
$patterns
EOF_PATTERNS
  return "$hit"
}


request_max_tokens="$max_tokens"
if [ "$preflight" = 1 ]; then
  request_max_tokens=1
  printf '%s' 'ping' > "$tmpd/user.txt"
else
  {
    cat "$prompt_file"
    if [ "${#inputs[@]}" -gt 0 ]; then
      for f in "${inputs[@]+"${inputs[@]}"}"; do printf '\n\n--- %s ---\n' "$(basename "$f")"; cat "$f"; done
    fi
  } > "$tmpd/user.txt"
fi

scan_file "$tmpd/user.txt" input || exit 1
input_bytes="$(wc -c < "$tmpd/user.txt" | tr -d ' ')"

if [ "$service_tier" = spot ]; then
  jq -n --arg model "$model" --rawfile user "$tmpd/user.txt" --argjson max "$request_max_tokens" \
    --argjson effort "$effort_json" \
    '{model:$model,messages:[{role:"user",content:$user}],max_tokens:$max,temperature:0,reasoning_effort:$effort,service_tier:"spot"}' \
    > "$tmpd/request.json"
else
  jq -n --arg model "$model" --rawfile user "$tmpd/user.txt" --argjson max "$request_max_tokens" \
    --argjson effort "$effort_json" \
    '{model:$model,messages:[{role:"user",content:$user}],max_tokens:$max,temperature:0,reasoning_effort:$effort}' \
    > "$tmpd/request.json"
fi

if [ "$dry" = 1 ]; then
  printf '%s: dry run: model=%s service_tier=%s max_tokens=%s reasoning_effort=%s input_chars=%s; nothing sent\n' \
    "$script" "$model" "$service_tier" "$request_max_tokens" "$effort" "$input_bytes"
  exit 0
fi

[ -n "${FIREWORKS_API_KEY:-}" ] || die "FIREWORKS_API_KEY is not set" 3
command -v curl >/dev/null 2>&1 || die "curl is required" 3
base="${FIREWORKS_BASE_URL:-https://api.fireworks.ai/inference/v1}"

if [ "$review" = 1 ] && [ "$preflight" != 1 ] && [ "$input_bytes" -gt "$preflight_above" ]; then
  preflight_rc=0
  "$0" --preflight --model "$model" --service-tier "$service_tier" --reasoning-effort "$effort" || preflight_rc=$?
  if [ "$preflight_rc" -ne 0 ]; then
    printf '%s: preflight failed before the review; no review request sent\n' "$script" >&2
    exit "$preflight_rc"
  fi
fi

emit_lib="$self_dir/lib/event-emit.sh"
emit_started=0
emit_job=""
emit_start_s=0
emit_in_tokens=""
emit_out_tokens=""
if [ "${EVENT_STREAM_EMIT:-}" = "1" ] && [ -r "$emit_lib" ]; then
  # shellcheck source-path=SCRIPTDIR
  # shellcheck source=lib/event-emit.sh
  . "$emit_lib"
  emit_job="fireworks-flex-$(date -u +%Y%m%dT%H%M%SZ 2>/dev/null || printf '0')-$$"
  emit_start_s="$(date -u +%s 2>/dev/null || printf '0')"
  (
    unset FIREWORKS_API_KEY
    event_emit job.started --actor fireworks-flex --job "$emit_job" --model "$model"
  )
  emit_started=1
fi

emit_finish_or_stop() {
  local kind="$1" outcome="$2" reason="${3:-}"
  [ "$emit_started" = 1 ] || return 0
  local emit_end_s emit_dur_s
  emit_end_s="$(date -u +%s 2>/dev/null || printf '0')"
  emit_dur_s=$((emit_end_s - emit_start_s))
  if [ "$emit_dur_s" -lt 0 ]; then
    emit_dur_s=0
  fi
  local emit_args=(--actor fireworks-flex --job "$emit_job" --model "$model" --outcome "$outcome" --duration-s "$emit_dur_s")
  if [ -n "$reason" ]; then
    emit_args[${#emit_args[@]}]="--reason"
    emit_args[${#emit_args[@]}]="$reason"
  fi
  if [ -n "$emit_in_tokens" ]; then
    emit_args[${#emit_args[@]}]="--input-tokens"
    emit_args[${#emit_args[@]}]="$emit_in_tokens"
  fi
  if [ -n "$emit_out_tokens" ]; then
    emit_args[${#emit_args[@]}]="--output-tokens"
    emit_args[${#emit_args[@]}]="$emit_out_tokens"
  fi
  (
    unset FIREWORKS_API_KEY
    event_emit "$kind" "${emit_args[@]+"${emit_args[@]}"}"
  )
  emit_started=0
}

# The key goes through a curl config on stdin, never through argv.
spot_attempt=1
spot_exhausted=0
while :; do
  curl_rc=0
  code="$(printf 'header = "Authorization: Bearer %s"\n' "$FIREWORKS_API_KEY" |
    curl -q -sS -o "$tmpd/response.json" -D "$tmpd/headers.txt" -w '%{http_code}' --config - \
      -H 'Content-Type: application/json' --data-binary "@$tmpd/request.json" \
      "$base/chat/completions" 2>"$tmpd/curl.err")" || curl_rc=$?
  if [ "$curl_rc" -ne 0 ]; then
    if [ "$curl_rc" -eq 28 ]; then
      emit_finish_or_stop job.stopped failed timeout
    else
      emit_finish_or_stop job.stopped failed provider-error
    fi
    die "request failed: $(redact "$(tr -d '\n' < "$tmpd/curl.err")" | cut -c1-200)" 3
  fi

  spot_exhausted=0
  if [ "$service_tier" = spot ]; then
    case "$code" in
      429 | 503)
        if [ "$spot_attempt" -lt "$spot_max_attempts" ]; then
          wait_s="$spot_retry_delay"
          retry_after="$(tr -d '\r' < "$tmpd/headers.txt" | sed -n 's/^[Rr]etry-[Aa]fter:[[:space:]]*\([0-9][0-9]*\)[[:space:]]*$/\1/p' | head -n 1)"
          case "$retry_after" in
            '' | *[!0-9]*) ;;
            *)
              if [ "${#retry_after}" -gt 9 ]; then
                wait_s="$spot_retry_cap_s"
              else
                retry_after=$((10#$retry_after))
                wait_s="$retry_after"
              fi
              ;;
          esac
          [ "$wait_s" -le "$spot_retry_cap_s" ] || wait_s="$spot_retry_cap_s"
          sleep "$wait_s"
          spot_attempt=$((spot_attempt + 1))
          continue
        fi
        spot_exhausted=1
        ;;
    esac
  fi
  break
done

if [ "$code" != 200 ]; then
  case "$code" in
    429) emit_finish_or_stop job.stopped failed rate-limit ;;
    401|403) emit_finish_or_stop job.stopped failed auth ;;
    408|504) emit_finish_or_stop job.stopped failed timeout ;;
    *) emit_finish_or_stop job.stopped failed provider-error ;;
  esac
  if [ "$spot_exhausted" = 1 ]; then
    die "Spot capacity unavailable after $spot_max_attempts attempts (last HTTP $code); no answer written" 3
  fi
  if [ "$preflight" = 1 ] && [ "$code" = 404 ]; then
    die "preflight returned HTTP 404 for model $model; stale or invalid model id" 3
  fi
  msg="$(jq -r '.error.message // .error // empty' "$tmpd/response.json" 2>/dev/null | head -c 300 || true)"
  msg="$(redact "$msg")"
  die "provider returned HTTP $code: ${msg:-no message}" 3
fi

if [ "$preflight" = 1 ]; then
  emit_finish_or_stop job.finished ok
  printf '%s: preflight ok (HTTP 200) model=%s\n' "$script" "$model"
  exit 0
fi

if ! jq -e '.choices[0].message' "$tmpd/response.json" >/dev/null 2>&1; then
  emit_finish_or_stop job.stopped failed provider-error
  die "response has no choices[0].message" 3
fi

finish="$(jq -r '.choices[0].finish_reason // "none"' "$tmpd/response.json")"
reasoning_tokens="$(jq -r '.usage.completion_tokens_details.reasoning_tokens // 0' "$tmpd/response.json")"
completion_tokens="$(jq -r '.usage.completion_tokens // 0' "$tmpd/response.json")"
sanitize_uint() {
  (
    LC_ALL=C
    case "${1:-}" in
      ''|*[!0-9]*|0[0-9]*) ;;
      *) printf '%s' "$1" ;;
    esac
  )
}

if [ "$emit_started" = 1 ]; then
  emit_in_tokens="$(jq -r '(.usage.prompt_tokens // .usage.input_tokens // empty) | if (type == "number") and (. >= 0) and (. == floor) then floor else empty end' "$tmpd/response.json" 2>/dev/null || true)"
  emit_out_tokens="$(jq -r '(.usage.completion_tokens // .usage.output_tokens // empty) | if (type == "number") and (. >= 0) and (. == floor) then floor else empty end' "$tmpd/response.json" 2>/dev/null || true)"
  emit_in_tokens="$(sanitize_uint "$emit_in_tokens")"
  emit_out_tokens="$(sanitize_uint "$emit_out_tokens")"
fi
jq -r '.choices[0].message.content // ""' "$tmpd/response.json" > "$tmpd/answer.txt"
summary="finish_reason=$finish completion_tokens=$completion_tokens reasoning_tokens=$reasoning_tokens"

# Normally finish_reason=length means the cap cut the answer, even when some
# text came back. A one-token probe may explicitly accept non-empty capped text.
if [ "$finish" = length ]; then
  if [ "$allow_length_with_content" = 1 ] &&
    ! grep -q '[^[:space:]]' "$tmpd/answer.txt"; then
    emit_finish_or_stop job.stopped failed provider-error
    die "empty answer ($summary); no answer written" 1
  elif [ "$allow_length_with_content" = 0 ]; then
    emit_finish_or_stop job.stopped failed budget-limit
    die "finish_reason=length: the $max_tokens-token cap was reached ($summary); no answer written. Lower the reasoning effort or raise --max-tokens" 1
  fi
fi
if ! grep -q '[^[:space:]]' "$tmpd/answer.txt"; then
  emit_finish_or_stop job.stopped failed provider-error
  die "empty answer ($summary); no answer written" 1
fi
if ! scan_file "$tmpd/answer.txt" answer; then
  emit_finish_or_stop job.stopped failed soft-deny
  exit 1
fi

mkdir -p "$(dirname "$out_file")"
cp "$tmpd/answer.txt" "$out_file.tmp.$$"
mv "$out_file.tmp.$$" "$out_file"
emit_finish_or_stop job.finished ok
printf '%s: ok (%s) wrote %s\n' "$script" "$summary" "$out_file"
