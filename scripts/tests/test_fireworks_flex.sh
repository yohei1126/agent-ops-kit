#!/usr/bin/env bash
# Tests for scripts/fireworks-flex.sh. Fake curl on PATH, no network, no real
# key. Bash 3.2 compatible.
# The checks pipe a condition into check() through $?, on purpose.
# shellcheck disable=SC2319,SC2181,SC2015
set -u
unset EVENT_STREAM_EMIT EVENT_STREAM_SINK

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
ff="$repo_root/scripts/fireworks-flex.sh"

pass=0
fail=0
work="$(mktemp -d "${TMPDIR:-/tmp}/test_fireworks_flex.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fake_bin="$work/bin"
mkdir -p "$fake_bin"
KEY="test-key-not-real-0123456789"

ok() { pass=$((pass + 1)); printf 'PASS %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
check() { # NAME CONDITION-RC MSG
  if [ "$2" = 0 ]; then ok "$1"; else bad "$1" "${3:-condition failed}"; fi
}

# Fake curl: records argv and the request body, replays MOCK_BODY with MOCK_CODE.
cat > "$fake_bin/curl" <<'FAKE'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "$MOCK_DIR/argv.log"
out="" data="" cfg=0 headers_out=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) out="$2"; shift 2 ;;
    -D) headers_out="$2"; shift 2 ;;
    --data-binary) data="${2#@}"; shift 2 ;;
    --config) cfg=1; shift 2 ;;
    *) shift ;;
  esac
done
[ "$cfg" = 1 ] && cat > "$MOCK_DIR/config.stdin"
echo x >> "$MOCK_DIR/calls"
n=$(wc -l < "$MOCK_DIR/calls" | tr -d ' ')
[ -n "$data" ] && cp "$data" "$MOCK_DIR/request.json" && cp "$data" "$MOCK_DIR/request.$n.json"
if [ "${MOCK_CURL_FAIL:-0}" = 1 ]; then echo "curl: (6) could not resolve ${MOCK_CURL_ECHO:-}" >&2; exit 6; fi
body_file="${MOCK_BODY:-}"
if [ -n "${MOCK_BODY_SEQUENCE_PREFIX:-}" ] && [ -f "$MOCK_BODY_SEQUENCE_PREFIX.$n" ]; then
  body_file="$MOCK_BODY_SEQUENCE_PREFIX.$n"
fi
code="${MOCK_CODE:-200}"
if [ -n "${MOCK_CODES:-}" ]; then
  i=0
  last=""
  for c in $MOCK_CODES; do
    i=$((i + 1))
    last="$c"
    [ "$i" = "$n" ] && code="$c"
  done
  [ "$n" -gt "$i" ] && code="$last"
fi
cp "$body_file" "$out"
if [ -n "$headers_out" ]; then
  if [ -n "${MOCK_HEADERS_FILE:-}" ] && [ -f "$MOCK_HEADERS_FILE" ]; then
    cp "$MOCK_HEADERS_FILE" "$headers_out"
  else
    : > "$headers_out"
  fi
fi
printf '%s' "$code"
FAKE
chmod +x "$fake_bin/curl"
cat > "$fake_bin/sleep" <<'FAKE_SLEEP'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MOCK_DIR/sleeps"
FAKE_SLEEP
chmod +x "$fake_bin/sleep"

export PATH="$fake_bin:$PATH"
export MOCK_DIR="$work/mock"
mkdir -p "$MOCK_DIR"
export FIREWORKS_API_KEY="$KEY"
unset FIREWORKS_MODEL FIREWORKS_BASE_URL FIREWORKS_SERVICE_TIER FIREWORKS_SPOT_RETRY_DELAY_S

printf 'Review this change.\n' > "$work/prompt.txt"
printf 'diff --git a/x b/x\n+hello\n' > "$work/pr.diff"
out="$work/out/COMMENT.md"

body() { printf '%s' "$1" > "$work/body.json"; export MOCK_BODY="$work/body.json"; }
ok_body='{"choices":[{"message":{"content":"Findings: 0 blocker.\nVerdict: PASS"},"finish_reason":"stop"}],"usage":{"completion_tokens":20,"completion_tokens_details":{"reasoning_tokens":0}}}'
run() { # runs the launcher; sets rc, so, se
  [ ! -f "$MOCK_DIR/calls" ] || cat "$MOCK_DIR/calls" >> "$MOCK_DIR/calls.all"
  rm -f "$MOCK_DIR/calls" "$MOCK_DIR/request.json" "$MOCK_DIR/argv.log" "$MOCK_DIR/config.stdin" "$MOCK_DIR/sleeps" "$MOCK_DIR"/request.[0-9]*.json
  so="$("$ff" "$@" 2>"$work/se")"; rc=$?; se="$(cat "$work/se")"
}
calls() { [ -f "$MOCK_DIR/calls" ] && wc -l < "$MOCK_DIR/calls" | tr -d ' ' || echo 0; }
all_requests_spot() {
  n=1
  total="$(calls)"
  [ "$total" -gt 0 ] || return 1
  while [ "$n" -le "$total" ]; do
    jq -e '.service_tier=="spot"' "$MOCK_DIR/request.$n.json" >/dev/null || return 1
    n=$((n + 1))
  done
}

printf '== usage ==\n'
run --help
[ "$rc" = 0 ]; check "help exits 0" "$?"
run --out "$out"
[ "$rc" = 2 ]; check "missing --prompt-file is a usage error" "$?"
run --prompt-file "$work/prompt.txt"
[ "$rc" = 2 ]; check "missing --out is a usage error" "$?"
run --prompt-file "$work/nope" --out "$out"
[ "$rc" = 2 ]; check "missing prompt file is a usage error" "$?"
printf 'stale\n' > "$work/stale-usage.md"
run --prompt-file "$work/prompt.txt" --out "$work/stale-usage.md" --bogus
[ "$rc" = 2 ] && [ ! -e "$work/stale-usage.md" ]; check "unknown option is a usage error and removes stale output" "$?"
printf 'stale\n' > "$work/stale-usage.md"
run --bogus --out "$work/stale-usage.md"
[ "$rc" = 2 ] && [ ! -e "$work/stale-usage.md" ]; check "an unknown option before --out still removes stale output" "$?"
printf 'stale\n' > "$work/stale-usage.md"
run --prompt-file "$work/prompt.txt" --out "$work/stale-usage.md" --model
[ "$rc" = 2 ] && [ ! -e "$work/stale-usage.md" ]; check "a missing option value is a usage error and removes stale output" "$?"
printf 'stale\n' > "$work/stale-usage.md"
run --prompt-file "$work/nope" --out "$work/stale-usage.md"
[ "$rc" = 2 ] && [ ! -e "$work/stale-usage.md" ]; check "a missing prompt file removes stale output" "$?"
printf 'stale\n' > "$work/stale-usage.md"
run --prompt-file "$work/prompt.txt" --out "$work/stale-usage.md" --model gpt-x
[ "$rc" = 2 ] && [ ! -e "$work/stale-usage.md" ]; check "a bad model id removes stale output" "$?"
cp "$work/prompt.txt" "$work/prompt-keep.txt"
run --prompt-file "$work/prompt-keep.txt" --out "$work/prompt-keep.txt"
[ "$rc" = 2 ] && [ -s "$work/prompt-keep.txt" ]; check "--out equal to the prompt file is refused and the file is kept" "$?"
run --prompt-file "$work/prompt.txt" --input-file "$work/pr.diff" --out "$work/pr.diff"
[ "$rc" = 2 ] && [ -s "$work/pr.diff" ]; check "--out equal to an input file is refused and the file is kept" "$?"
(cd "$work" && "$OLDPWD/scripts/fireworks-flex.sh" --prompt-file prompt-keep.txt --out ./prompt-keep.txt >/dev/null 2>&1); rc=$?
[ "$rc" = 2 ] && [ -s "$work/prompt-keep.txt" ]; check "an alias of the prompt file as --out is refused and the file is kept" "$?"
ln -sf "$work/pr.diff" "$work/pr-link.diff"
run --prompt-file "$work/prompt.txt" --input-file "$work/pr.diff" --out "$work/pr-link.diff"
[ "$rc" = 2 ] && [ -s "$work/pr.diff" ]; check "a link to an input file as --out is refused and the file is kept" "$?"
run --prompt-file "$work/prompt.txt" --out "$out" --max-tokens 000
[ "$rc" = 2 ]; check "a zero max-tokens written with leading zeros is refused" "$?"
run --prompt-file "$work/prompt.txt" --out "$out" --reasoning-effort 000
[ "$rc" = 2 ]; check "a zero reasoning effort written with leading zeros is refused" "$?"
run --prompt-file "$work/prompt.txt" --out "$out" --max-tokens 010 --reasoning-effort 0010 --dry-run
[ "$rc" = 0 ]; check "leading-zero numbers are normalized and accepted" "$?"
case "$so$se" in *"max_tokens=10 "*"reasoning_effort=10 "*) ok "leading-zero numbers print as decimal" ;; *) bad "leading-zero numbers print as decimal" "$so$se" ;; esac
run --prompt-file "$work/prompt.txt" --out "$out" --max-tokens abc
[ "$rc" = 2 ]; check "non-numeric --max-tokens is a usage error" "$?"
run --prompt-file "$work/prompt.txt" --out "$out" --reasoning-effort extreme
[ "$rc" = 2 ]; check "unknown reasoning effort is a usage error" "$?"
run --prompt-file "$work/prompt.txt" --out "$out" --model gpt-x
[ "$rc" = 2 ]; check "non-Fireworks model id is a usage error" "$?"
run --prompt-file "$work/prompt.txt" --out "$out" --service-tier turbo
[ "$rc" = 2 ]; check "unknown service tier is a usage error" "$?"
FIREWORKS_SERVICE_TIER=turbo run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 2 ]; check "unknown FIREWORKS_SERVICE_TIER is a usage error" "$?"
[ "$(calls)" = 0 ] && [ ! -s "$MOCK_DIR/calls.all" ]; check "usage errors send nothing, in every case of this section" "$?"

printf '== request ==\n'
body "$ok_body"
run --prompt-file "$work/prompt.txt" --input-file "$work/pr.diff" --out "$out" --max-tokens 4096
[ "$rc" = 0 ] && [ "$(calls)" = 1 ]; check "success: exit 0 and one call" "$?"
jq -e '.reasoning_effort=="none" and .max_tokens==4096 and .temperature==0 and (.model|endswith("-flex"))' "$MOCK_DIR/request.json" >/dev/null; check "request turns thinking off and defaults to a Flex router" "$?"
jq -e '.messages[0].content|contains("Review this change.") and contains("+hello")' "$MOCK_DIR/request.json" >/dev/null; check "request carries the prompt and the input file" "$?"
jq -e 'has("thinking")|not' "$MOCK_DIR/request.json" >/dev/null; check "request never sends both thinking and reasoning_effort" "$?"
jq -e 'has("service_tier")|not' "$MOCK_DIR/request.json" >/dev/null; check "default requests omit service_tier" "$?"
run --prompt-file "$work/prompt.txt" --out "$out" --service-tier default
[ "$rc" = 0 ] && jq -e 'has("service_tier")|not' "$MOCK_DIR/request.json" >/dev/null; check "explicit default tier is a no-op" "$?"
run --prompt-file "$work/prompt.txt" --out "$out" --reasoning-effort 2048 --model accounts/fireworks/models/x
jq -e '.reasoning_effort==2048 and .model=="accounts/fireworks/models/x"' "$MOCK_DIR/request.json" >/dev/null; check "integer effort and --model are passed through" "$?"
FIREWORKS_MODEL=accounts/fireworks/routers/y-flex run --prompt-file "$work/prompt.txt" --out "$out"
jq -e '.model=="accounts/fireworks/routers/y-flex"' "$MOCK_DIR/request.json" >/dev/null; check "FIREWORKS_MODEL sets the model" "$?"
[ -s "$MOCK_DIR/argv.log" ] && grep -q 'chat/completions' "$MOCK_DIR/argv.log"; check "the fake curl records the real argv" "$?"
grep -q "$KEY" "$MOCK_DIR/argv.log"; [ "$?" != 0 ]; check "the key is not in curl argv" "$?"
grep -q "$KEY" "$MOCK_DIR/config.stdin"; check "the key reaches curl through the stdin config" "$?"
case "$so$se" in *"$KEY"*) bad "output never prints the key" "key leaked" ;; *) ok "output never prints the key" ;; esac

printf '== spot tier ==\n'
body "$ok_body"
run --prompt-file "$work/prompt.txt" --out "$out" --service-tier spot
[ "$rc" = 0 ] && [ "$(calls)" = 1 ] && all_requests_spot; check "spot adds service_tier to the request" "$?"
jq -e '.service_tier=="spot" and .model=="accounts/fireworks/routers/deepseek-v4p1-flash-1017-flex"' "$MOCK_DIR/request.json" >/dev/null; check "spot keeps the selected model id" "$?"
FIREWORKS_SERVICE_TIER=spot run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 0 ] && jq -e '.service_tier=="spot"' "$MOCK_DIR/request.json" >/dev/null; check "FIREWORKS_SERVICE_TIER selects spot" "$?"

printf '{"error":{"message":"spot unavailable"}}\n' > "$work/spot-seq.1"
printf '%s\n' "$ok_body" > "$work/spot-seq.2"
for first_code in 429 503; do
  MOCK_CODES="$first_code 200" MOCK_BODY_SEQUENCE_PREFIX="$work/spot-seq" FIREWORKS_SPOT_RETRY_DELAY_S=0 run --prompt-file "$work/prompt.txt" --out "$out" --service-tier spot
  [ "$rc" = 0 ] && [ "$(calls)" = 2 ] && all_requests_spot && grep -q 'Verdict: PASS' "$out"; check "spot HTTP $first_code retries once and succeeds without dropping the tier" "$?"
  [ "$(cat "$MOCK_DIR/sleeps")" = 0 ]; check "spot HTTP $first_code retry uses the zero test delay" "$?"
done

printf 'Retry-After: 1\r\n\r\n' > "$work/retry-after-1.headers"
MOCK_CODES="503 200" MOCK_BODY_SEQUENCE_PREFIX="$work/spot-seq" MOCK_HEADERS_FILE="$work/retry-after-1.headers" FIREWORKS_SPOT_RETRY_DELAY_S=0 run --prompt-file "$work/prompt.txt" --out "$out" --service-tier spot
[ "$rc" = 0 ] && [ "$(cat "$MOCK_DIR/sleeps")" = 1 ]; check "spot retry honors a numeric Retry-After header" "$?"

printf 'Retry-After: 60\r\n\r\n' > "$work/retry-after-60.headers"
body '{"error":{"message":"spot limited"}}'
MOCK_CODE=429 MOCK_HEADERS_FILE="$work/retry-after-60.headers" FIREWORKS_SPOT_RETRY_DELAY_S=0 run --prompt-file "$work/prompt.txt" --out "$out" --service-tier spot
[ "$rc" = 3 ] && [ "$(calls)" = 3 ] && [ ! -e "$out" ] && all_requests_spot; check "persistent spot 429 exhausts three bounded requests without dropping the tier" "$?"
case "$se" in *"Spot capacity unavailable"*) ok "persistent spot 429 says capacity was unavailable" ;; *) bad "persistent spot 429 says capacity was unavailable" "$se" ;; esac
[ "$(tr '\n' ' ' < "$MOCK_DIR/sleeps" | sed 's/ $//')" = "5 5" ]; check "spot Retry-After waits are capped at five seconds" "$?"

MOCK_CODE=503 FIREWORKS_SPOT_RETRY_DELAY_S=0 run --prompt-file "$work/prompt.txt" --out "$out" --service-tier spot
[ "$rc" = 3 ] && [ "$(calls)" = 3 ] && [ ! -e "$out" ] && all_requests_spot; check "persistent spot 503 exhausts three bounded requests without dropping the tier" "$?"
case "$se" in *"Spot capacity unavailable"*) ok "persistent spot 503 says capacity was unavailable" ;; *) bad "persistent spot 503 says capacity was unavailable" "$se" ;; esac

MOCK_CODE=403 FIREWORKS_SPOT_RETRY_DELAY_S=0 run --prompt-file "$work/prompt.txt" --out "$out" --service-tier spot
[ "$rc" = 3 ] && [ "$(calls)" = 1 ]; check "spot 403 is not retried" "$?"
MOCK_CODE=429 FIREWORKS_SPOT_RETRY_DELAY_S=0 run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 3 ] && [ "$(calls)" = 1 ] && [ ! -e "$MOCK_DIR/sleeps" ]; check "non-spot 429 is not retried" "$?"

printf '== glm 5.3 flex routers ==\n'
for glm_model in accounts/fireworks/routers/glm-5p3-flex accounts/fireworks/routers/glm-5p3-flash-flex; do
  body "$ok_body"
  run --prompt-file "$work/prompt.txt" --out "$out" --model "$glm_model"
  [ "$rc" = 0 ] && jq -e --arg model "$glm_model" '.model==$model' "$MOCK_DIR/request.json" >/dev/null; check "$glm_model is sent as-is" "$?"

  body '{"choices":[{"message":{"content":""},"finish_reason":"stop"}],"usage":{"completion_tokens":0}}'
  run --prompt-file "$work/prompt.txt" --out "$out" --model "$glm_model"
  [ "$rc" = 1 ] && [ ! -e "$out" ]; check "$glm_model still fails closed on an empty answer" "$?"

  body '{"choices":[{"message":{"content":"partial"},"finish_reason":"length"}],"usage":{"completion_tokens":8192}}'
  run --prompt-file "$work/prompt.txt" --out "$out" --model "$glm_model"
  [ "$rc" = 1 ] && [ ! -e "$out" ]; check "$glm_model still fails closed on a length-truncated answer" "$?"
done

printf '== thinking-only glm 5.3 flex effort ==\n'
for glm_model in accounts/fireworks/routers/glm-5p3-flex accounts/fireworks/routers/glm-5p3-flash-flex; do
  body "$ok_body"
  run --prompt-file "$work/prompt.txt" --out "$out" --model "$glm_model"
  [ "$rc" = 0 ] && jq -e '.reasoning_effort=="low"' "$MOCK_DIR/request.json" >/dev/null; check "$glm_model with the default effort sends low" "$?"
  FIREWORKS_MODEL="$glm_model" run --prompt-file "$work/prompt.txt" --out "$out"
  [ "$rc" = 0 ] && jq -e '.reasoning_effort=="low"' "$MOCK_DIR/request.json" >/dev/null; check "$glm_model from FIREWORKS_MODEL with the default effort sends low" "$?"
  run --prompt-file "$work/prompt.txt" --out "$out" --model "$glm_model" --dry-run
  case "$so" in *"reasoning_effort=low"*) ok "$glm_model dry run reports low" ;; *) bad "$glm_model dry run reports low" "$so" ;; esac

  run --prompt-file "$work/prompt.txt" --out "$out" --model "$glm_model" --reasoning-effort medium
  [ "$rc" = 0 ] && jq -e '.reasoning_effort=="medium"' "$MOCK_DIR/request.json" >/dev/null; check "$glm_model keeps an explicit medium" "$?"
  run --prompt-file "$work/prompt.txt" --out "$out" --model "$glm_model" --reasoning-effort 512
  [ "$rc" = 0 ] && jq -e '.reasoning_effort==512' "$MOCK_DIR/request.json" >/dev/null; check "$glm_model keeps an explicit integer effort" "$?"

  printf 'stale\n' > "$work/stale-none.md"
  run --prompt-file "$work/prompt.txt" --out "$work/stale-none.md" --model "$glm_model" --reasoning-effort none
  [ "$rc" = 2 ] && [ "$(calls)" = 0 ] && [ ! -e "$work/stale-none.md" ]; check "$glm_model with an explicit none is a usage error, sends nothing and removes stale output" "$?"
  case "$se" in *"thinking-only"*"none"*) ok "$glm_model explicit none names the cause" ;; *) bad "$glm_model explicit none names the cause" "$se" ;; esac
done
body "$ok_body"
run --prompt-file "$work/prompt.txt" --out "$out" --model accounts/fireworks/routers/deepseek-v4p1-flash-1017-flex
jq -e '.reasoning_effort=="none"' "$MOCK_DIR/request.json" >/dev/null; check "a model not on the thinking-only list keeps the default none" "$?"
run --prompt-file "$work/prompt.txt" --out "$out" --model accounts/fireworks/routers/deepseek-v4p1-flash-1017-flex --reasoning-effort none
[ "$rc" = 0 ] && jq -e '.reasoning_effort=="none"' "$MOCK_DIR/request.json" >/dev/null; check "an explicit none is accepted for a model not on the thinking-only list" "$?"
run --prompt-file "$work/prompt.txt" --out "$out" --model accounts/fireworks/routers/glm-5p3-flex-spot
jq -e '.reasoning_effort=="none"' "$MOCK_DIR/request.json" >/dev/null; check "matching is exact: a similar unlisted id keeps the default none" "$?"

printf '== review parameter selection ==\n'
body "$ok_body"
run --review --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 0 ] && [ "$(calls)" = 1 ] && jq -e '.reasoning_effort=="none" and .max_tokens==8192 and .model=="accounts/fireworks/routers/deepseek-v4p1-flash-1017-flex"' "$MOCK_DIR/request.json" >/dev/null
check "DeepSeek Flash review sends none and keeps the 8192 default" "$?"
body "$ok_body"
run --review --prompt-file "$work/prompt.txt" --out "$out" --model accounts/fireworks/routers/kimi-k3p1-pro-flex
[ "$rc" = 0 ] && jq -e '.reasoning_effort=="none" and .max_tokens==8192' "$MOCK_DIR/request.json" >/dev/null
check "Kimi review sends none and keeps the 8192 default" "$?"
for glm_model in accounts/fireworks/routers/glm-5p3-flex accounts/fireworks/routers/glm-5p3-flash-flex; do
  body "$ok_body"
  run --review --prompt-file "$work/prompt.txt" --out "$out" --model "$glm_model"
  [ "$rc" = 0 ] && jq -e '.reasoning_effort=="low" and .max_tokens==16384' "$MOCK_DIR/request.json" >/dev/null
  check "$glm_model review sends low and 16384 tokens" "$?"
  run --review --prompt-file "$work/prompt.txt" --out "$out" --model "$glm_model" --max-tokens 9000
  [ "$rc" = 0 ] && jq -e '.reasoning_effort=="low" and .max_tokens==9000' "$MOCK_DIR/request.json" >/dev/null
  check "$glm_model review preserves an explicit token cap" "$?"
  run --prompt-file "$work/prompt.txt" --out "$out" --model "$glm_model"
  [ "$rc" = 0 ] && jq -e '.reasoning_effort=="low" and .max_tokens==8192' "$MOCK_DIR/request.json" >/dev/null
  check "$glm_model without review keeps the 8192 default" "$?"
  run --review --dry-run --preflight-above 0 --prompt-file "$work/prompt.txt" --out "$out" --model "$glm_model"
  [ "$rc" = 0 ] && [ "$(calls)" = 0 ]
  check "$glm_model review dry run never preflights" "$?"
  case "$so" in *"max_tokens=16384 "*"reasoning_effort=low"*) ok "$glm_model review dry run reports effective parameters" ;; *) bad "$glm_model review dry run reports effective parameters" "$so" ;; esac
done
run --review --dry-run --preflight-above 0 --prompt-file "$work/prompt.txt" --out "$out"
case "$so" in *"max_tokens=8192 "*"reasoning_effort=none"*) ok "DeepSeek Flash review dry run reports effective parameters" ;; *) bad "DeepSeek Flash review dry run reports effective parameters" "$so" ;; esac

printf '== preflight ==\n'
body '{"choices":[{"message":{"content":""},"finish_reason":"length"}]}'
printf 'stale\n' > "$work/preflight-out.md"
run --preflight --prompt-file "$work/does-not-exist" --out "$work/preflight-out.md"
[ "$rc" = 0 ] && [ "$(calls)" = 1 ] && [ ! -e "$work/preflight-out.md" ]
check "preflight accepts empty capped content and never writes output" "$?"
jq -e '.max_tokens==1 and .messages[0].content=="ping" and .reasoning_effort=="none"' "$MOCK_DIR/request.json" >/dev/null
check "preflight sends only the one-token ping" "$?"
run --preflight --model accounts/fireworks/routers/glm-5p3-flex
[ "$rc" = 0 ] && jq -e '.max_tokens==1 and .reasoning_effort=="low"' "$MOCK_DIR/request.json" >/dev/null
check "preflight needs no prompt or output and keeps GLM effort rules" "$?"

stale_model="accounts/fireworks/routers/stale-model-flex"
body '{"error":{"message":"model not found"}}'
printf 'stale\n' > "$work/preflight-out.md"
MOCK_CODE=404 run --preflight --model "$stale_model" --out "$work/preflight-out.md"
[ "$rc" = 3 ] && [ "$(calls)" = 1 ] && [ ! -e "$work/preflight-out.md" ]
check "preflight HTTP 404 exits 3 and writes nothing" "$?"
case "$se" in *"HTTP 404"*"$stale_model"*) ok "preflight 404 names the status and model id" ;; *) bad "preflight 404 names the status and model id" "$se" ;; esac

awk 'BEGIN { for (i = 0; i < 40000; i++) printf "x"; printf "\n" }' > "$work/large.diff"
body '{"error":{"message":"model not found"}}'
printf 'stale\n' > "$work/review-preflight.md"
MOCK_CODE=404 run --review --prompt-file "$work/prompt.txt" --input-file "$work/large.diff" --out "$work/review-preflight.md" --model "$stale_model"
[ "$rc" = 3 ] && [ "$(calls)" = 1 ] && [ ! -e "$work/review-preflight.md" ] && [ ! -e "$MOCK_DIR/request.2.json" ]
check "default large-review preflight failure never sends the review" "$?"
jq -e '.max_tokens==1 and .messages[0].content=="ping"' "$MOCK_DIR/request.1.json" >/dev/null
check "large review sends the preflight first" "$?"
case "$se" in *"HTTP 404"*"preflight failed before the review"*) ok "large-review preflight failure names both stages" ;; *) bad "large-review preflight failure names both stages" "$se" ;; esac

body "$ok_body"
run --review --preflight-above 100000 --prompt-file "$work/prompt.txt" --input-file "$work/large.diff" --out "$out"
[ "$rc" = 0 ] && [ "$(calls)" = 1 ] && jq -e '.max_tokens==8192' "$MOCK_DIR/request.json" >/dev/null
check "review input below the preflight threshold sends no preflight" "$?"
run --review --dry-run --prompt-file "$work/prompt.txt" --input-file "$work/pr.diff" --out "$out"
exact_preflight_bytes="$(printf '%s\n' "$so" | sed -n 's/.*input_chars=\([0-9][0-9]*\).*/\1/p')"
body "$ok_body"
run --review --preflight-above "$exact_preflight_bytes" --prompt-file "$work/prompt.txt" --input-file "$work/pr.diff" --out "$out"
[ "$rc" = 0 ] && [ "$(calls)" = 1 ] && [ -n "$exact_preflight_bytes" ]
check "review input exactly at the preflight threshold sends no preflight" "$?"
run --preflight-above 0 --prompt-file "$work/prompt.txt" --input-file "$work/large.diff" --out "$out"
[ "$rc" = 0 ] && [ "$(calls)" = 1 ] && jq -e '.max_tokens==8192 and (.messages[0].content != "ping")' "$MOCK_DIR/request.json" >/dev/null
check "non-review calls never preflight even with threshold zero" "$?"

printf '%s\n' '{"choices":[{"message":{"content":""},"finish_reason":"length"}]}' > "$work/preflight-seq.1"
printf '%s\n' "$ok_body" > "$work/preflight-seq.2"
body "$ok_body"
MOCK_BODY_SEQUENCE_PREFIX="$work/preflight-seq" run --review --preflight-above 0 --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 0 ] && [ "$(calls)" = 2 ] && grep -q 'Verdict: PASS' "$out"
check "preflight threshold zero probes once before a small review" "$?"
jq -e '.max_tokens==1 and .messages[0].content=="ping"' "$MOCK_DIR/request.1.json" >/dev/null
check "threshold-zero first request is the probe" "$?"
jq -e '.max_tokens==8192 and (.messages[0].content|contains("Review this change."))' "$MOCK_DIR/request.2.json" >/dev/null
check "threshold-zero second request is the review" "$?"
run --review --preflight-above invalid --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 2 ] && [ "$(calls)" = 0 ]
check "a non-numeric preflight threshold is a usage error" "$?"
run --review --preflight-above -1 --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 2 ] && [ "$(calls)" = 0 ]
check "a negative preflight threshold is a usage error" "$?"

body '{"choices":[{"message":{"content":"partial"},"finish_reason":"length"}],"usage":{"completion_tokens":16384}}'
printf 'stale\n' > "$work/review-length.md"
run --review --prompt-file "$work/prompt.txt" --out "$work/review-length.md"
[ "$rc" = 1 ] && [ "$(calls)" = 1 ] && [ ! -e "$work/review-length.md" ]
check "review length failure writes nothing and makes one request" "$?"
case "$se" in *"finish_reason=length"*) ok "review length failure reports finish_reason=length" ;; *) bad "review length failure reports finish_reason=length" "$se" ;; esac

printf '== success output ==\n'
body "$ok_body"
run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 0 ] && grep -q 'Verdict: PASS' "$out"; check "answer is written to --out" "$?"
case "$so" in *"finish_reason=stop"*"reasoning_tokens=0"*) ok "success line reports usage" ;; *) bad "success line reports usage" "$so" ;; esac

printf '== failures ==\n'
body '{"choices":[{"message":{"content":null,"reasoning_content":"thinking..."},"finish_reason":"length"}],"usage":{"completion_tokens":16384,"completion_tokens_details":{"reasoning_tokens":16384}}}'
run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 1 ] && [ ! -e "$out" ]; check "reasoning-only length failure: exit 1, no output file" "$?"
case "$se" in *finish_reason=length*reasoning_tokens=16384*) ok "length failure names the cause and reasoning tokens" ;; *) bad "length failure names the cause" "$se" ;; esac

printf 'stale\n' > "$work/stale.md"
body '{"choices":[{"message":{"content":""},"finish_reason":"stop"}],"usage":{"completion_tokens":0}}'
run --prompt-file "$work/prompt.txt" --out "$work/stale.md"
[ "$rc" = 1 ] && [ ! -e "$work/stale.md" ]; check "empty content: exit 1 and a stale output file is removed" "$?"
case "$se" in *"empty answer"*) ok "empty content names the cause" ;; *) bad "empty content names the cause" "$se" ;; esac

body '{"choices":[{"message":{"content":"  \n\t"},"finish_reason":"stop"}],"usage":{}}'
run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 1 ] && [ ! -e "$out" ]; check "whitespace-only content is empty" "$?"

body '{"choices":[{"message":{"content":"Verdict: PA"},"finish_reason":"length"}],"usage":{"completion_tokens":8192}}'
run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 1 ] && [ ! -e "$out" ]; check "truncated non-empty content is still a failure" "$?"

body '{"choices":[{"message":{"content":"ok"},"finish_reason":"stop"}]}'
run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 0 ] && grep -q '^ok$' "$out"; check "a response without usage still succeeds" "$?"

body '{"error":{"message":"bad reasoning_effort"}}'
MOCK_CODE=400 run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 3 ] && [ ! -e "$out" ]; check "HTTP 400: exit 3, no output file" "$?"
case "$se" in *"HTTP 400"*"bad reasoning_effort"*) ok "HTTP error shows the provider message" "" ;; *) bad "HTTP error shows the provider message" "$se" ;; esac

body '{"choices":[]}'
run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 3 ] && [ ! -e "$out" ]; check "missing message is a provider error" "$?"

body "$ok_body"
MOCK_CURL_FAIL=1 run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 3 ]; check "curl failure: exit 3" "$?"

# Text from the network that echoes the key never reaches stderr.
body "{\"error\":{\"message\":\"invalid key $KEY\"}}"
MOCK_CODE=401 run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 3 ]; check "an HTTP error that echoes the key exits 3" "$?"
case "$se" in *"$KEY"*) bad "provider message is redacted" "the key reached stderr" ;; *"[redacted]"*) ok "provider message is redacted" ;; *) bad "provider message is redacted" "$se" ;; esac
body "$ok_body"
MOCK_CURL_FAIL=1 MOCK_CURL_ECHO="key=$KEY" run --prompt-file "$work/prompt.txt" --out "$out"
case "$se" in *"$KEY"*) bad "curl diagnostic is redacted" "the key reached stderr" ;; *"[redacted]"*) ok "curl diagnostic is redacted" ;; *) bad "curl diagnostic is redacted" "$se" ;; esac

unset FIREWORKS_API_KEY
printf 'stale\n' > "$work/stale-key.md"
run --prompt-file "$work/prompt.txt" --out "$work/stale-key.md"
[ "$rc" = 3 ] && [ "$(calls)" = 0 ] && [ ! -e "$work/stale-key.md" ]; check "missing key: exit 3, no call, stale output removed" "$?"
export FIREWORKS_API_KEY="$KEY"

printf '== secret scan and dry run ==\n'
body "$ok_body"
# Built at run time so this file holds no token-shaped literal.
tok="ghp_""abcdefghijklmnopqrstuvwxyz0123456789"
printf 'token %s here\n' "$tok" > "$work/leak.txt"
printf 'stale\n' > "$work/stale-leak.md"
run --prompt-file "$work/prompt.txt" --input-file "$work/leak.txt" --out "$work/stale-leak.md"
[ "$rc" = 1 ] && [ "$(calls)" = 0 ] && [ ! -e "$work/stale-leak.md" ]; check "a secret pattern in the input is refused before any call and removes stale output" "$?"
case "$se" in *"secret pattern"*) ok "input refusal names the pattern label" ;; *) bad "input refusal names the pattern label" "$se" ;; esac
case "$se" in *abcdefghijklmnop*) bad "input refusal never prints the match" "$se" ;; *) ok "input refusal never prints the match" ;; esac
body "{\"choices\":[{\"message\":{\"content\":\"here $tok leaked\"},\"finish_reason\":\"stop\"}]}"
run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 1 ] && [ ! -e "$out" ]; check "a secret pattern in the answer is refused" "$?"
body "$ok_body"
run --prompt-file "$work/prompt.txt" --out "$out" --dry-run
[ "$rc" = 0 ] && [ "$(calls)" = 0 ] && [ ! -e "$out" ]; check "dry run sends nothing and writes nothing" "$?"
printf 'keep\n' > "$work/keep.md"
run --prompt-file "$work/prompt.txt" --out "$work/keep.md" --dry-run
[ "$rc" = 0 ] && [ "$(cat "$work/keep.md")" = keep ]; check "dry run leaves an existing output file alone" "$?"

printf '== a broken pattern source refuses the run ==\n'
# The launcher resolves policy-eval.sh next to itself, so copy the scripts
# and break the copy's policy file.
cp -R "$repo_root/scripts" "$work/scripts-broken"
mkdir -p "$work/policy-broken"
: > "$work/policy-broken/rules"
cp "$work/scripts-broken/fireworks-flex.sh" "$work/scripts-broken/ff.sh"
rm -f "$MOCK_DIR/calls"
printf 'stale\n' > "$out"
POLICY_RULES="$work/policy-broken/rules" "$work/scripts-broken/ff.sh" --prompt-file "$work/prompt.txt" --out "$out" >"$work/so2" 2>"$work/se2"; rc=$?
[ "$rc" = 3 ] && [ ! -e "$MOCK_DIR/calls" ] && [ ! -e "$out" ]; check "an unreadable pattern source refuses the run before any call and removes stale output" "$?"
case "$so" in *"reasoning_effort=none"*) ok "dry run reports the effort" ;; *) bad "dry run reports the effort" "$so" ;; esac

# A valid policy file with no secret pattern is also refused, not scanned clean.
printf 'id=only.permit\neffect=permit\nprincipal=*\naction=other.action\nresource=*\n' > "$work/policy-broken/rules"
rm -f "$MOCK_DIR/calls"
printf 'stale\n' > "$out"
POLICY_RULES="$work/policy-broken/rules" "$work/scripts-broken/ff.sh" --prompt-file "$work/prompt.txt" --out "$out" >"$work/so2" 2>"$work/se2"; rc=$?
[ "$rc" = 3 ] && [ ! -e "$MOCK_DIR/calls" ] && [ ! -e "$out" ] && grep -q 'pattern list is empty' "$work/se2"; check "a valid policy with no secret patterns refuses the run and removes stale output" "$?"

# An evaluator that prints one pattern and then fails must not pass as a clean list.
cat > "$work/scripts-broken/policy-eval.sh" <<'FAKE_EVAL'
#!/usr/bin/env bash
printf 'x\tzzz-no-match\ta label\n'
exit 1
FAKE_EVAL
chmod +x "$work/scripts-broken/policy-eval.sh"
rm -f "$MOCK_DIR/calls"
printf 'stale\n' > "$out"
"$work/scripts-broken/ff.sh" --prompt-file "$work/prompt.txt" --out "$out" >"$work/so2" 2>"$work/se2"; rc=$?
[ "$rc" = 3 ] && [ ! -e "$MOCK_DIR/calls" ] && [ ! -e "$out" ] && grep -q 'could not read the secret patterns' "$work/se2"; check "a failing evaluator with a partial list refuses the run" "$?"

printf '== event emission ==\n'
ff_sink="$work/ff-events.ndjson"
ff_fail_exec="$work/ff-fail-sink.sh"
printf '#!/usr/bin/env bash\nexit 1\n' > "$ff_fail_exec"
chmod +x "$ff_fail_exec"
ff_unwritable="$work/ff-unwritable"
mkdir -p "$ff_unwritable/agent-ops-kit/events.spool.ndjson"

body '{"choices":[{"message":{"content":"Findings: 0 blocker.\nVerdict: PASS"},"finish_reason":"stop"}],"usage":{"prompt_tokens":150,"completion_tokens":25}}'
EVENT_STREAM_SINK="$ff_sink" run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 0 ] && [ ! -e "$ff_sink" ]; check "emission off writes no sink file" "$?"

EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$ff_sink" run --prompt-file "$work/prompt.txt" --out "$out" --dry-run
[ "$rc" = 0 ] && [ ! -e "$ff_sink" ]; check "dry-run with emit=1 writes no sink file" "$?"

EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$ff_sink" run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 0 ] && [ -f "$ff_sink" ] && [ "$(wc -l < "$ff_sink" | tr -d ' ')" = 2 ]; check "emit=1 writes 2 event lines on success" "$?"
/bin/bash "$repo_root/scripts/event-record.sh" validate "$ff_sink" >/dev/null 2>&1; check "fireworks-flex events validate cleanly" "$?"
[ "$(jq -rs '.[0].kind + "," + .[1].kind + "," + .[1].outcome + "," + (.[1].usage.input_tokens|tostring) + "," + (.[1].usage.output_tokens|tostring)' "$ff_sink")" = "job.started,job.finished,ok,150,25" ]; check "fireworks-flex records start, finish, outcome, and tokens" "$?"
case "$(cat "$ff_sink")" in *"$KEY"*|*"Review this change"*|*"Findings: 0"*) bad "never records prompt, answer, or key" "leaked" ;; *) ok "never records prompt, answer, or key" ;; esac

rm -f "$ff_sink"
body '{"choices":[{"message":{"content":"truncated"},"finish_reason":"length"}],"usage":{"prompt_tokens":40,"completion_tokens":8192}}'
EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$ff_sink" run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 1 ] && [ "$(jq -rs '.[0].kind + "," + .[1].kind + "," + .[1].outcome + "," + .[1].reason' "$ff_sink")" = "job.started,job.stopped,failed,budget-limit" ]; check "length failure emits job.stopped with budget-limit and keeps exit 1" "$?"
/bin/bash "$repo_root/scripts/event-record.sh" validate "$ff_sink" >/dev/null 2>&1; check "length failure events validate cleanly" "$?"

rm -f "$ff_sink"
body '{"error":{"message":"rate limited"}}'
MOCK_CODE=429 EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$ff_sink" run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 3 ] && [ "$(jq -rs '.[0].kind + "," + .[1].kind + "," + .[1].outcome + "," + .[1].reason' "$ff_sink")" = "job.started,job.stopped,failed,rate-limit" ]; check "HTTP 429 emits job.stopped with rate-limit and keeps exit 3" "$?"

body "$ok_body"
EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="exec:$ff_fail_exec" XDG_STATE_HOME="$ff_unwritable" run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 0 ]; check "failing sink preserves exit 0" "$?"

# Fake exec sink must never see FIREWORKS_API_KEY in its environment.
ff_env_sink="$work/ff-env-sink.sh"
ff_env_dump="$work/ff-env-keys"
ff_env_events="$work/ff-env-events.ndjson"
cat > "$ff_env_sink" <<EOF
#!/usr/bin/env bash
if [ "\${FIREWORKS_API_KEY+set}" = "set" ]; then
  printf 'KEY_PRESENT\n' >> "$ff_env_dump"
else
  printf 'KEY_ABSENT\n' >> "$ff_env_dump"
fi
cat >> "$ff_env_events"
EOF
chmod +x "$ff_env_sink"
body "$ok_body"
EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="exec:$ff_env_sink" run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 0 ] && [ "$(tr '\n' ' ' < "$ff_env_dump" | sed 's/ $//')" = "KEY_ABSENT KEY_ABSENT" ]; check "exec sink never sees FIREWORKS_API_KEY" "$?"

# Integral float and scientific-notation token counts are floored; non-digits or non-integers are dropped.
rm -f "$ff_sink"
body '{"choices":[{"message":{"content":"Verdict: PASS"},"finish_reason":"stop"}],"usage":{"prompt_tokens":150.0,"completion_tokens":1e3}}'
EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$ff_sink" run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 0 ] && [ "$(jq -rs '.[1].usage.input_tokens|tostring' "$ff_sink")" = "150" ] && [ "$(jq -rs '.[1].usage.output_tokens|tostring' "$ff_sink")" = "1000" ]; check "integral float and scientific token counts are floored" "$?"
/bin/bash "$repo_root/scripts/event-record.sh" validate "$ff_sink" >/dev/null 2>&1; check "floored token events validate cleanly" "$?"

rm -f "$ff_sink"
body '{"choices":[{"message":{"content":"Verdict: PASS"},"finish_reason":"stop"}],"usage":{"prompt_tokens":12.5,"completion_tokens":1e30}}'
EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$ff_sink" run --prompt-file "$work/prompt.txt" --out "$out"
[ "$rc" = 0 ] && [ "$(jq -rs '.[1].usage // "none"' "$ff_sink")" = "none" ]; check "non-integral and scientific-overflow token counts are dropped" "$?"
/bin/bash "$repo_root/scripts/event-record.sh" validate "$ff_sink" >/dev/null 2>&1; check "dropped token event validates cleanly" "$?"

ff_nojq_bin="$work/nojq-bin"
mkdir -p "$ff_nojq_bin"
for cmd in bash sh cat rm mkdir dirname tr grep wc cp mv curl head cut; do
  p="$(command -v "$cmd" 2>/dev/null || true)"
  [ -n "$p" ] && ln -sf "$p" "$ff_nojq_bin/$cmd"
done
PATH="$ff_nojq_bin" "$ff" --prompt-file "$work/prompt.txt" --out "$out" >/dev/null 2>&1; rc_nojq_off=$?
PATH="$ff_nojq_bin" EVENT_STREAM_EMIT=1 EVENT_STREAM_SINK="$ff_sink" "$ff" --prompt-file "$work/prompt.txt" --out "$out" >/dev/null 2>&1; rc_nojq_on=$?
[ "$rc_nojq_off" = "$rc_nojq_on" ]; check "missing jq preserves exit code ($rc_nojq_on) with emit on or off" "$?"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
