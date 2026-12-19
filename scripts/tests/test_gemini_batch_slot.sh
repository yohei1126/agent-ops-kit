#!/usr/bin/env bash
# Tests for scripts/gemini-batch.sh slot, plan, relay, and day commands.
# Fake gh and curl on PATH, no network, no real provider call. Bash 3.2 compatible.
# The checks pipe a condition into check() through $?, on purpose.
# shellcheck disable=SC2319,SC2181,SC2015
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
gb_script="$repo_root/scripts/gemini-batch.sh"

pass=0
fail=0
work="$(mktemp -d "${TMPDIR:-/tmp}/test-gb-slot.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fake_bin="$work/bin"
mkdir -p "$fake_bin"
KEY="test-key-not-real-0123456789"
# 2026-12-22 22:15:00 UTC == 2026-12-23 06:15:00 UTC+8 (Wednesday)
NOW=1797977700

ok() { pass=$((pass + 1)); printf 'PASS %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
check() { # NAME CONDITION-RC MSG
  if [ "$2" = 0 ]; then ok "$1"; else bad "$1" "${3:-condition failed}"; fi
}

cat > "$fake_bin/gh" <<'EOF'
#!/usr/bin/env bash
set -u
m="$MOCK_DIR"
printf '%s\n' "$*" >> "$m/gh.log"
repo=""
prev=""
for a in "$@"; do
  case "$prev" in -R | --repo) repo="$a" ;; esac
  prev="$a"
done
slug="$(printf '%s' "$repo" | tr '/' '_')"
case "${1:-} ${2:-}" in
  'repo view')
    if [ "${MOCK_PRIVATE:-0}" = 1 ]; then echo '{"isPrivate":true}'; else echo '{"isPrivate":false}'; fi ;;
  'pr list')
    case " $* " in
      *' --state all '*) cat "$m/all-$slug.json" 2>/dev/null || echo '[]' ;;
      *) cat "$m/prs-$slug.json" 2>/dev/null || echo '[]' ;;
    esac ;;
  'pr diff') cat "$m/diff-$3.txt" 2>/dev/null || echo 'diff --git a/x b/x' ;;
  'pr view') cat "$m/view-$3.json" ;;
  'pr comment')
    cp "$(printf '%s\n' "$@" | sed -n '/^--body-file$/{n;p;}')" "$m/comment-$3.md"
    echo "$* " >> "$m/comments.log"
    echo "https://github.example/$repo/pull/$3#issuecomment-1" ;;
  'api '*)
    case " $* " in
      *advisories*) cat "$m/advisories.json" 2>/dev/null || echo '[]' ;;
      *) echo '' ;;
    esac ;;
  *) echo "gh: unexpected: $*" >&2; exit 1 ;;
esac
EOF

cat > "$fake_bin/curl" <<'EOF'
#!/usr/bin/env bash
set -u
m="$MOCK_DIR"
method=GET; outf=""; body=""; url=""
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method="$2"; shift 2 ;;
    -o) outf="$2"; shift 2 ;;
    --data-binary) body="${2#@}"; shift 2 ;;
    -K | --connect-timeout | --max-time | -H | -w) shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
printf '%s %s\n' "$method" "$url" >> "$m/curl.log"
code=200
case "$method $url" in
  'GET '*models*) cat "$m/models.json" > "$outf" ;;
  'POST '*batchGenerateContent)
    n="$(wc -l < "$m/curl.log" | tr -d ' ')"
    cp "$body" "$m/submit-$n.json"
    cp "$body" "$m/submit-last.json"
    case "$url" in
      *gemini-4-argon*)
        cp "$body" "$m/submit-check.json"
        echo '{"name":"batches/check-1"}' > "$outf" ;;
      *)
        cp "$body" "$m/submit-summary.json"
        echo '{"name":"batches/summary-1"}' > "$outf" ;;
    esac
    code="${MOCK_SUBMIT_CODE:-200}" ;;
  'GET '*batches/check-1)
    if [ -f "$m/poll-check.json" ]; then cat "$m/poll-check.json" > "$outf"; else echo '{"done":false}' > "$outf"; fi ;;
  'GET '*batches/summary-1)
    if [ -f "$m/poll-summary.json" ]; then cat "$m/poll-summary.json" > "$outf"; else echo '{"done":false}' > "$outf"; fi ;;
  'GET '*batches/*) cat "$m/batch-state.json" > "$outf" ;;
  *) echo '{}' > "$outf"; code=404 ;;
esac
printf '%s' "$code"
EOF
chmod +x "$fake_bin/gh" "$fake_bin/curl"

budget_fixture="$work/budget-fixture.txt"
cat > "$budget_fixture" <<'EOF_BUDGET'
month_batches=50
month_requests=100
month_check_requests=50
month_in_tokens=3000000
month_out_tokens=700000
month_cost_microusd=5000000
EOF_BUDGET

deny_fixture="$work/deny-fixture.txt"
cat > "$deny_fixture" <<'EOF_DENY'
# test deny rules
employer-name	[Ee]xample[ -]?[Cc]orp
secret-project	[Pp]roject[ -]?[Pp]laceholder
EOF_DENY

new_case() {
  rm -rf "$work/case"
  mkdir -p "$work/case/mock" "$work/case/state" "$work/case/cfg/briefs" "$work/case/inputs"
  MOCK_DIR="$work/case/mock"
  STATE="$work/case/state"
  CFG_DIR="$work/case/cfg"
  INPUTS_DIR="$work/case/inputs"
  export MOCK_DIR
  : > "$MOCK_DIR/gh.log"; : > "$MOCK_DIR/curl.log"
  echo '{"models":[{"name":"models/gemini-4-argon","supportedGenerationMethods":["batchGenerateContent"]},{"name":"models/gemini-3.8-flash","supportedGenerationMethods":["batchGenerateContent"]}]}' > "$MOCK_DIR/models.json"
  unset MOCK_PRIVATE MOCK_SUBMIT_CODE
  NOW_USE="$NOW"
  SLOTS_USE="$CFG_DIR/slots.json"
  DENY_USE="$deny_fixture"
  BUDGET_USE="$budget_fixture"
  cat > "$CFG_DIR/briefs/task-export.txt" <<'EOF'
Summarize the daily task export concisely. Plain text, no links.
EOF
  cat > "$CFG_DIR/briefs/monthly-review.txt" <<'EOF'
Summarize the monthly review items concisely. Plain text, no links.
EOF
  cat > "$SLOTS_USE" <<'EOF'
{
  "utc_offset_minutes": 480,
  "latency_window_minutes": 120,
  "slots": {
    "morning": "06:00",
    "evening": "18:00"
  },
  "jobs": [
    { "id": "security", "kind": "security", "slot": "morning", "cadence": "weekly", "day": "wed", "deadline": "12:00" },
    { "id": "lessons", "kind": "lessons", "slot": "evening", "cadence": "weekly", "day": "sun", "deadline": "09:00" },
    { "id": "task-export", "kind": "summary", "slot": "morning", "cadence": "daily", "deadline": "08:30", "brief_file": "briefs/task-export.txt" },
    { "id": "monthly-review", "kind": "summary", "slot": "morning", "cadence": "monthly", "day": 23, "deadline": "18:00", "brief_file": "briefs/monthly-review.txt" },
    { "id": "disabled-job", "kind": "summary", "slot": "morning", "cadence": "daily", "deadline": "08:30", "brief_file": "briefs/task-export.txt", "enabled": false }
  ],
  "excluded": [
    { "id": "family-notice", "reason": "private personal inputs; never sent to a provider" }
  ]
}
EOF
}

sha() { printf '%s%s' "$1" "$(printf 'a%.0s' 1 2 3 4 5 6)"; }
mk_prs() {
  local out="[" sep="" n
  for n in "$@"; do
    out="$out$sep{\"number\":$n,\"isDraft\":true,\"headRefOid\":\"$(sha "$n")000\",\"author\":{\"login\":\"yohei1126\"},\"isCrossRepository\":false}"
    sep=","
    echo "{\"headRefOid\":\"$(sha "$n")000\",\"isDraft\":true,\"state\":\"OPEN\",\"author\":{\"login\":\"yohei1126\"},\"isCrossRepository\":false,\"comments\":[]}" > "$MOCK_DIR/view-$n.json"
  done
  echo "$out]" > "$MOCK_DIR/prs-yohei1126_agent-ops-kit.json"
}
posts() { grep -c POST "$MOCK_DIR/curl.log" 2>/dev/null || true; }

gb() {
  if [ -n "${SLOTS_USE:-}" ]; then export GEMINI_BATCH_SLOTS_FILE="$SLOTS_USE"; else unset GEMINI_BATCH_SLOTS_FILE; fi
  if [ -n "${DENY_USE:-}" ]; then export GEMINI_BATCH_DENY_FILE="$DENY_USE"; else unset GEMINI_BATCH_DENY_FILE; fi
  if [ -n "${BUDGET_USE:-}" ]; then export GEMINI_BATCH_BUDGET_FILE="$BUDGET_USE"; else unset GEMINI_BATCH_BUDGET_FILE; fi
  GEMINI_API_KEY="$KEY" GEMINI_BATCH_NOW="$NOW_USE" PATH="$fake_bin:$PATH" \
    bash "$gb_script" --state "$STATE" "$@" > "$work/out" 2> "$work/err"
  rc=$?
  out="$(cat "$work/out")"; err="$(cat "$work/err")"
}

# --- 1. plan validation & output ---------------------------------------------
new_case
SLOTS_USE="$repo_root/templates/gemini-batch-slots.example.json"
DENY_USE=""
BUDGET_USE=""
GEMINI_API_KEY="" GEMINI_BATCH_NOW="$NOW_USE" GEMINI_BATCH_SLOTS_FILE="$SLOTS_USE" PATH="$fake_bin:$PATH" \
  bash "$gb_script" --state "$STATE" plan > "$work/out" 2> "$work/err"
rc=$?; out="$(cat "$work/out")"
[ "$rc" = 0 ]; check "plan on example template exits 0 without key or budget" "$?"
line_cnt="$(printf '%s\n' "$out" | grep -c 'on-time' || true)"
[ "$line_cnt" = 2 ]; check "plan prints on-time for each template job" "$?"
grep -q '^excluded	example-excluded	' "$work/out"; check "plan prints excluded line" "$?"

# plan does not block on state lock
new_case
mkdir -p "$STATE/lock.d"
gb plan
[ "$rc" = 0 ]; check "plan skips state lock and does not block" "$?"
rmdir "$STATE/lock.d"

# LATE job (slot 18:00, deadline 19:00, window 120) -> exit 2
new_case
cat > "$CFG_DIR/bad.json" <<'EOF'
{
  "utc_offset_minutes": 480,
  "latency_window_minutes": 120,
  "slots": { "evening": "18:00" },
  "jobs": [
    { "id": "late-job", "kind": "security", "slot": "evening", "cadence": "daily", "deadline": "19:00" }
  ]
}
EOF
SLOTS_USE="$CFG_DIR/bad.json" gb plan
[ "$rc" = 2 ]; check "plan exits 2 on LATE job" "$?"
case "$err" in *late-job*) ok "LATE error names the job" ;; *) bad "LATE error names the job" "$err" ;; esac

# unknown top-level key -> exit 2
new_case
jq '. + {extra: 1}' "$SLOTS_USE" > "$CFG_DIR/bad-top.json"
SLOTS_USE="$CFG_DIR/bad-top.json" gb plan
[ "$rc" = 2 ]; check "plan exits 2 on unknown top-level key" "$?"

# unknown job key -> exit 2
new_case
jq '.jobs[0] += {bogus: 1}' "$SLOTS_USE" > "$CFG_DIR/bad-jobkey.json"
SLOTS_USE="$CFG_DIR/bad-jobkey.json" gb plan
[ "$rc" = 2 ]; check "plan exits 2 on unknown job key" "$?"

# bad time -> exit 2
new_case
jq '.slots.morning = "25:99"' "$SLOTS_USE" > "$CFG_DIR/bad-time.json"
SLOTS_USE="$CFG_DIR/bad-time.json" gb plan
[ "$rc" = 2 ]; check "plan exits 2 on bad slot time" "$?"

# --- slot count bounds: 1 to 4 accepted, 0 and 5+ rejected ---
new_case
jq '.slots.afternoon = "14:00"' "$SLOTS_USE" > "$CFG_DIR/three-slots.json"
SLOTS_USE="$CFG_DIR/three-slots.json" gb plan
[ "$rc" = 0 ]; check "plan accepts 3 slots" "$?"

new_case
jq '.slots = {morning:"06:00",midday:"11:00",afternoon:"14:00",evening:"20:00"}' "$SLOTS_USE" > "$CFG_DIR/four-slots.json"
SLOTS_USE="$CFG_DIR/four-slots.json" gb plan
[ "$rc" = 0 ]; check "plan accepts 4 slots" "$?"

new_case
jq '.slots = {morning:"06:00"} | .jobs = [.jobs[] | select(.slot == "morning")]' "$SLOTS_USE" > "$CFG_DIR/one-slot.json"
SLOTS_USE="$CFG_DIR/one-slot.json" gb plan
[ "$rc" = 0 ]; check "plan accepts 1 slot" "$?"

new_case
jq '.slots = {}' "$SLOTS_USE" > "$CFG_DIR/zero-slots.json"
SLOTS_USE="$CFG_DIR/zero-slots.json" gb plan
[ "$rc" = 2 ]; check "plan exits 2 on 0 slots" "$?"

new_case
jq '.slots = {morning:"06:00",midday:"10:00",afternoon:"14:00",evening:"18:00",night:"21:00"}' "$SLOTS_USE" > "$CFG_DIR/five-slots.json"
SLOTS_USE="$CFG_DIR/five-slots.json" gb plan
[ "$rc" = 2 ]; check "plan exits 2 on 5 slots" "$?"
case "$err" in *"1 to 4 entries"*) ok "5-slot error names the 1 to 4 range" ;; *) bad "5-slot error names the 1 to 4 range" "$err" ;; esac

# duplicate id -> exit 2
new_case
jq '.jobs += [.jobs[0]]' "$SLOTS_USE" > "$CFG_DIR/bad-dup.json"
SLOTS_USE="$CFG_DIR/bad-dup.json" gb plan
[ "$rc" = 2 ]; check "plan exits 2 on duplicate job id" "$?"

# id in both jobs and excluded -> exit 2
new_case
jq '.excluded += [{id:"security",reason:"overlap"}]' "$SLOTS_USE" > "$CFG_DIR/bad-overlap.json"
SLOTS_USE="$CFG_DIR/bad-overlap.json" gb plan
[ "$rc" = 2 ]; check "plan exits 2 when id is in both jobs and excluded" "$?"

# .. in brief_file -> exit 2
new_case
jq '(.jobs[] | select(.id=="task-export")).brief_file = "../secret.txt"' "$SLOTS_USE" > "$CFG_DIR/bad-dotdot.json"
SLOTS_USE="$CFG_DIR/bad-dotdot.json" gb plan
[ "$rc" = 2 ]; check "plan exits 2 on .. in brief_file" "$?"

# unknown --slot -> exit 2
new_case
gb slot --slot nonexistent
[ "$rc" = 2 ]; check "slot with unknown name exits 2" "$?"

# --- 2. happy slot --slot morning on Wednesday (UTC+8 local 2026-12-23) ------
new_case
mk_prs 1
echo '[{"ghsa_id":"GHSA-1111","severity":"high","summary":"Sample advisory","vulnerabilities":[{"package":{"ecosystem":"npm"}}]}]' > "$MOCK_DIR/advisories.json"
printf 'Task one completed.\nTask two open.\n' > "$INPUTS_DIR/task-export.txt"
printf 'Disabled job input that must never be sent.\n' > "$INPUTS_DIR/disabled-job.txt"
printf 'Monthly item one.\n' > "$INPUTS_DIR/monthly-review.txt"
gb slot --slot morning --inputs "$INPUTS_DIR"
[ "$rc" = 0 ]; check "wed morning slot exits 0" "$?"
[ "$(posts)" = 2 ]; check "exactly 1 check batch and 1 summary batch submitted" "$?"
[ -f "$MOCK_DIR/submit-check.json" ] && [ -f "$MOCK_DIR/submit-summary.json" ]; check "both Argon check and Flash summary batches posted" "$?"
jq -e '.batch.input_config.requests.requests | length == 3' "$MOCK_DIR/submit-summary.json" >/dev/null; check "summary batch has security + daily + monthly requests (disabled omitted)" "$?"
jq -e '.batch.input_config.requests.requests | map(.metadata.key) | index("security--2026-12-23") != null and index("task-export--2026-12-23") != null and index("monthly-review--2026-12-23") != null and index("disabled-job--2026-12-23") == null' "$MOCK_DIR/submit-summary.json" >/dev/null; check "summary batch keys use <job>--<local-date>" "$?"
sys_sec="$(jq -r '.batch.input_config.requests.requests[] | select(.metadata.key=="security--2026-12-23") | .request.systemInstruction.parts[0].text' "$MOCK_DIR/submit-summary.json")"
sys_tsk="$(jq -r '.batch.input_config.requests.requests[] | select(.metadata.key=="task-export--2026-12-23") | .request.systemInstruction.parts[0].text' "$MOCK_DIR/submit-summary.json")"
[ "$sys_sec" != "$sys_tsk" ] && case "$sys_tsk" in *"Summarize the daily task export"*) true ;; *) false ;; esac; check "summary requests carry distinct systemInstruction texts" "$?"
[ -f "$STATE/slots/2026-12-23/security.submitted" ] && [ -f "$STATE/slots/2026-12-23/task-export.submitted" ] && [ -f "$STATE/slots/2026-12-23/monthly-review.submitted" ]; check ".submitted markers created under local date" "$?"
[ ! -e "$STATE/slots/2026-12-23/disabled-job.submitted" ]; check "disabled job has no marker" "$?"
jq -e '.batches==2 and .requests==4 and .check_requests==1' "$STATE/counters/2026-12.json" >/dev/null; check "summary counts toward month_requests not check_requests" "$?"
gb day
[ "$rc" = 0 ]; check "day command exits 0" "$?"
printf '%s' "$out" | jq -e '.date=="2026-12-23" and .requests==4 and .reserved_cost_microusd>0 and .jobs["model-check"].requests==1 and .jobs.security.requests==1 and .jobs["task-export"].requests==1 and .jobs["monthly-review"].requests==1' >/dev/null; check "day record counts requests and reserved cost by job" "$?"

# running the same slot again the same day submits no second summary batch
gb slot --slot morning --inputs "$INPUTS_DIR"
[ "$rc" = 0 ] && [ "$(posts)" = 2 ]; check "re-running same slot same day submits no second summary batch" "$?"

# --- 3. non-matching weekday and monthly day ---------------------------------
new_case
echo '[{"ghsa_id":"GHSA-1111","severity":"high","summary":"Sample advisory","vulnerabilities":[{"package":{"ecosystem":"npm"}}]}]' > "$MOCK_DIR/advisories.json"
printf 'Task one.\n' > "$INPUTS_DIR/task-export.txt"
printf 'Monthly item.\n' > "$INPUTS_DIR/monthly-review.txt"
# Advance by 1 day -> Thursday 2026-12-24
NOW_USE=$((NOW + 86400))
gb slot --slot morning --inputs "$INPUTS_DIR"
[ "$rc" = 0 ] && [ "$(posts)" = 1 ]; check "thursday morning submits 1 Flash batch" "$?"
jq -e '.batch.input_config.requests.requests | length == 1 and .[0].metadata.key == "task-export--2026-12-24"' "$MOCK_DIR/submit-summary.json" >/dev/null; check "non-matching weekly and monthly jobs excluded" "$?"

# --- 4. deny pattern refuses only that request, never leaks matched text -----
new_case
echo '[{"ghsa_id":"GHSA-1111","severity":"high","summary":"Sample advisory","vulnerabilities":[{"package":{"ecosystem":"npm"}}]}]' > "$MOCK_DIR/advisories.json"
denied_word="Example"
denied_word="${denied_word} Corp"
printf 'Report about %s project.\n' "$denied_word" > "$INPUTS_DIR/task-export.txt"
gb slot --slot morning --inputs "$INPUTS_DIR"
[ "$rc" = 0 ] && [ "$(posts)" = 1 ]; check "deny hit refuses only that request; security still goes" "$?"
jq -e '.batch.input_config.requests.requests | length == 1 and .[0].metadata.key == "security--2026-12-23"' "$MOCK_DIR/submit-summary.json" >/dev/null; check "only security request in batch after deny refusal" "$?"
jq -e '.refused | length == 1 and .[0].job == "task-export" and .[0].reason == "deny pattern" and .[0].label == "employer-name"' "$STATE/daily/2026-12-23.json" >/dev/null; check "day record records deny refusal with label" "$?"
grep -rq "$denied_word" "$STATE" "$work/out" "$work/err"; [ "$?" != 0 ]; check "matched deny text never appears in state or logs" "$?"

# --- 5. missing GEMINI_BATCH_DENY_FILE refuses summary, security still goes --
new_case
echo '[{"ghsa_id":"GHSA-1111","severity":"high","summary":"Sample advisory","vulnerabilities":[{"package":{"ecosystem":"npm"}}]}]' > "$MOCK_DIR/advisories.json"
printf 'Clean daily input.\n' > "$INPUTS_DIR/task-export.txt"
DENY_USE=""
gb slot --slot morning --inputs "$INPUTS_DIR"
[ "$rc" = 0 ] && [ "$(posts)" = 1 ]; check "unset deny file refuses summary; security still goes" "$?"
jq -e '.batch.input_config.requests.requests | length == 1 and .[0].metadata.key == "security--2026-12-23"' "$MOCK_DIR/submit-summary.json" >/dev/null; check "only security in batch when deny file unset" "$?"
jq -e '.refused | any(.job=="task-export" and .reason=="deny-file-missing")' "$STATE/daily/2026-12-23.json" >/dev/null; check "day record records deny-file-missing" "$?"

# --- 6. missing input and too-large input recorded per request ---------------
new_case
# task-export missing, monthly-review too large (> 120000 tokens -> > 370000 bytes)
dd if=/dev/zero bs=370000 count=1 2>/dev/null | tr '\0' 'a' > "$INPUTS_DIR/monthly-review.txt"
gb slot --slot morning --inputs "$INPUTS_DIR"
[ "$rc" = 0 ] && [ "$(posts)" = 0 ]; check "missing and too-large inputs submit nothing" "$?"
jq -e '.skipped | any(.job=="task-export" and .reason=="no-input")' "$STATE/daily/2026-12-23.json" >/dev/null; check "no-input recorded in skipped" "$?"
jq -e '.refused | any(.job=="monthly-review" and .reason=="too-large")' "$STATE/daily/2026-12-23.json" >/dev/null; check "too-large recorded in refused" "$?"

# --- 7. reserve over cost cap -> no summary batch, cap recorded --------------
new_case
echo '[{"ghsa_id":"GHSA-1111","severity":"high","summary":"Sample advisory","vulnerabilities":[{"package":{"ecosystem":"npm"}}]}]' > "$MOCK_DIR/advisories.json"
printf 'Clean daily input.\n' > "$INPUTS_DIR/task-export.txt"
cat > "$work/tight-budget.txt" <<'EOF'
month_batches=50
month_requests=100
month_check_requests=50
month_in_tokens=3000000
month_out_tokens=700000
month_cost_microusd=100
EOF
BUDGET_USE="$work/tight-budget.txt"
gb slot --slot morning --inputs "$INPUTS_DIR"
[ "$rc" = 1 ] && [ "$(posts)" = 0 ]; check "over cost cap submits nothing and exits non-zero" "$?"
jq -e '.refused | any(.job=="security" and .reason=="cap") and any(.job=="task-export" and .reason=="cap")' "$STATE/daily/2026-12-23.json" >/dev/null; check "cap recorded for each job in day record" "$?"

# --- 8. poll finished summary batch -> outputs, fresh relay, tokens/cost -----
new_case
mk_prs 1
echo '[{"ghsa_id":"GHSA-1111","severity":"high","summary":"Sample advisory","vulnerabilities":[{"package":{"ecosystem":"npm"}}]}]' > "$MOCK_DIR/advisories.json"
printf 'Daily tasks.\n' > "$INPUTS_DIR/task-export.txt"
gb slot --slot morning --inputs "$INPUTS_DIR"
[ "$rc" = 0 ] && [ "$(posts)" = 2 ]; check "poll setup submitted both batches" "$?"

cat > "$MOCK_DIR/poll-check.json" <<'EOF'
{
  "done": true,
  "metadata": { "state": "BATCH_STATE_SUCCEEDED" },
  "response": {
    "inlinedResponses": [
      {
        "metadata": { "key": "yohei1126_agent-ops-kit__pr1__1aaaaaa000" },
        "response": {
          "candidates": [{ "finishReason": "STOP", "content": { "parts": [{ "text": "Findings: 0 blocker, 0 major, 0 minor, 0 nit. Verdict: PASS" }] } }],
          "usageMetadata": { "promptTokenCount": 1000, "candidatesTokenCount": 200, "thoughtsTokenCount": 50 }
        }
      }
    ]
  }
}
EOF
cat > "$MOCK_DIR/poll-summary.json" <<'EOF'
{
  "done": true,
  "metadata": { "state": "BATCH_STATE_SUCCEEDED" },
  "response": {
    "inlinedResponses": [
      {
        "metadata": { "key": "security--2026-12-23" },
        "response": {
          "candidates": [{ "finishReason": "STOP", "content": { "parts": [{ "text": "Security summary ok." }] } }],
          "usageMetadata": { "promptTokenCount": 100, "candidatesTokenCount": 50, "thoughtsTokenCount": 10 }
        }
      },
      {
        "metadata": { "key": "task-export--2026-12-23" },
        "response": {
          "candidates": [{ "finishReason": "STOP", "content": { "parts": [{ "text": "Task export summary ok." }] } }],
          "usageMetadata": { "promptTokenCount": 200, "candidatesTokenCount": 40 }
        }
      }
    ]
  }
}
EOF
# Poll on the next day (2026-12-24 07:00 +0800 -> still credits 2026-12-23!)
NOW_USE=$((NOW + 89100))
gb poll
[ "$rc" = 0 ]; check "poll on next day exits 0" "$?"
[ -f "$STATE/out/task-export/2026-12-23.md" ] && [ "$(head -1 "$STATE/out/task-export/2026-12-23.md")" = "Model: Gemini 3.8 Flash (gemini-3.8-flash) (Gemini API)" ]; check "summary per-date output file written with Model line" "$?"
[ -f "$STATE/out/security/2026-12-23.md" ]; check "security slot output written under security/<date>.md" "$?"
[ "$(head -1 "$STATE/out/relay/task-export.md")" = "Status: fresh" ] && [ "$(sed -n '2p' "$STATE/out/relay/task-export.md")" = "Result-date: 2026-12-23" ]; check "fresh relay md written" "$?"
grep -q "Task export summary ok." "$STATE/out/relay/task-export.md"; check "fresh relay carries result body" "$?"
jq -e '.job=="task-export" and .status=="fresh" and .result_date=="2026-12-23"' "$STATE/out/relay/task-export.json" >/dev/null; check "fresh relay json written" "$?"

gb day --day 2026-12-23
[ "$rc" = 0 ]; check "day --day 2026-12-23 exits 0" "$?"
# Expected usage:
# model-check: in=1000, out=250 -> (1000*2000 + 250*10000 + 999)/1000 = 4500
# security: in=100, out=60 -> (100*750 + 60*3750 + 999)/1000 = (75000 + 225000 + 999)/1000 = 300
# task-export: in=200, out=40 -> (200*750 + 40*3750 + 999)/1000 = (150000 + 150000 + 999)/1000 = 300
# total: in=1300, out=350, cost=5100
printf '%s' "$out" | jq -e '.in_tokens==1300 and .out_tokens==350 and .cost_microusd==5100 and .jobs["model-check"].cost_microusd==4500 and .jobs.security.out_tokens==60 and .jobs["task-export"].cost_microusd==300' >/dev/null; check "poll attributes tokens and cost to submission local date" "$?"

gb day --day 2099-01-01
[ "$rc" = 0 ] && [ "$out" = "{}" ]; check "day for missing date prints {}" "$?"

# --- 9. stale relay after deadline passes with no result --------------------
# At 2026-12-23 09:00 +0800 (NOW + 9900s), task-export 08:30 deadline passed -> stale with No earlier result
# Wait: using previous case where 2026-12-23 exists!
# Advance to 2026-12-24 09:00 +0800 (NOW + 86400 + 9900 = NOW + 96300): task-export 08:30 on 2026-12-24 passed with no 2026-12-24.md!
NOW_USE=$((NOW + 96300))
gb relay
[ "$rc" = 0 ]; check "relay command exits 0" "$?"
[ "$(head -1 "$STATE/out/relay/task-export.md")" = "Status: stale" ]; check "relay marks task-export stale after deadline" "$?"
[ "$(sed -n '2p' "$STATE/out/relay/task-export.md")" = "Expected-date: 2026-12-24" ]; check "stale relay has Expected-date" "$?"
[ "$(sed -n '3p' "$STATE/out/relay/task-export.md")" = "Result-date: 2026-12-23" ]; check "stale relay has previous Result-date" "$?"
grep -q "Task export summary ok." "$STATE/out/relay/task-export.md"; check "stale relay retains previous result body" "$?"
jq -e '.status=="stale" and .expected_date=="2026-12-24" and .result_date=="2026-12-23"' "$STATE/out/relay/task-export.json" >/dev/null; check "stale relay json updated" "$?"
# security (wed weekly) has 2026-12-23.md -> still fresh
[ "$(head -1 "$STATE/out/relay/security.md")" = "Status: fresh" ]; check "job with expected date result stays fresh" "$?"
# monthly-review (day 23) has no 2026-12-23.md and 18:00 deadline passed -> stale with No earlier result.
[ "$(head -1 "$STATE/out/relay/monthly-review.md")" = "Status: stale" ] && grep -q 'No earlier result.' "$STATE/out/relay/monthly-review.md"; check "stale relay with no prior result writes No earlier result." "$?"
[ ! -e "$STATE/out/relay/disabled-job.md" ]; check "relay never writes a disabled job" "$?"

# --- 10. --dry-run writes no markers and no day record -----------------------
new_case
mk_prs 1
echo '[{"ghsa_id":"GHSA-1111","severity":"high","summary":"Sample advisory","vulnerabilities":[{"package":{"ecosystem":"npm"}}]}]' > "$MOCK_DIR/advisories.json"
printf 'Dry run task.\n' > "$INPUTS_DIR/task-export.txt"
gb slot --slot morning --inputs "$INPUTS_DIR" --dry-run
[ "$rc" = 0 ] && [ "$(posts)" = 0 ]; check "dry-run exits 0 and submits nothing" "$?"
[ ! -d "$STATE/slots" ] && [ ! -d "$STATE/daily" ] && [ ! -d "$STATE/out/relay" ]; check "dry-run writes no markers, day record, or relay" "$?"

# --- 11. step failure continues later steps and exits non-zero ---------------
new_case
mk_prs 1
echo '{"models":[{"name":"models/gemini-3.8-flash","supportedGenerationMethods":["batchGenerateContent"]}]}' > "$MOCK_DIR/models.json"
printf 'Clean daily input.\n' > "$INPUTS_DIR/task-export.txt"
gb slot --slot morning --inputs "$INPUTS_DIR"
[ "$rc" = 1 ] && [ "$(posts)" = 1 ]; check "missing Argon model fails check step but still submits Flash summary batch" "$?"

# --- 12. relay returns to fresh when a result for the expected date exists ---
new_case
mkdir -p "$STATE/out/task-export" "$STATE/out/relay"
printf 'Model: test\nLate but present body.\n' > "$STATE/out/task-export/2026-12-24.md"
printf 'Status: stale\nExpected-date: 2026-12-24\nResult-date: none\n\nNo earlier result.\n' > "$STATE/out/relay/task-export.md"
NOW_USE=$((NOW + 96300))
gb relay
[ "$rc" = 0 ] && [ "$(head -1 "$STATE/out/relay/task-export.md")" = "Status: fresh" ] && [ "$(sed -n 2p "$STATE/out/relay/task-export.md")" = "Result-date: 2026-12-24" ]; check "relay refresh turns stale into fresh when the expected result exists" "$?"
jq -e '.status=="fresh" and .result_date=="2026-12-24"' "$STATE/out/relay/task-export.json" >/dev/null; check "fresh relay json after refresh" "$?"

# --- 13. an older late batch never regresses a newer relay; string token counts ---
new_case
mkdir -p "$STATE/out/task-export" "$STATE/out/relay" "$STATE/batches" "$STATE/counters"
printf 'Model: test\nNewer body.\n' > "$STATE/out/task-export/2026-12-24.md"
printf 'Status: fresh\nResult-date: 2026-12-24\n\nNewer body.\n' > "$STATE/out/relay/task-export.md"
printf '{"job":"task-export","status":"fresh","result_date":"2026-12-24","expected_date":"2026-12-24","file":null,"updated_at":1}\n' > "$STATE/out/relay/task-export.json"
printf '{"id":"bold-1","job":"summary","model":"gemini-3.8-flash","status":"submitted","submitted_at":%s,"keys":["task-export--2026-12-22"],"reserved_cost_microusd":1,"api_name":"batches/summary-1"}\n' "$((NOW - 86400))" > "$STATE/batches/bold-1.json"
cat > "$MOCK_DIR/poll-summary.json" <<'EOF'
{"done":true,"metadata":{"state":"BATCH_STATE_SUCCEEDED"},"response":{"inlinedResponses":[{"metadata":{"key":"task-export--2026-12-22"},"response":{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Older body."}]}}],"usageMetadata":{"promptTokenCount":"100","candidatesTokenCount":"40","thoughtsTokenCount":"5"}}}]}}
EOF
NOW_USE=$((NOW + 96300))
gb poll
[ "$rc" = 0 ] && [ -f "$STATE/out/task-export/2026-12-22.md" ]; check "older batch output is still written" "$?"
[ "$(sed -n 2p "$STATE/out/relay/task-export.md")" = "Result-date: 2026-12-24" ]; check "older batch does not regress the newer relay" "$?"
jq -s -e 'map(.out_tokens)|add == 45' "$STATE"/daily/*.json >/dev/null; check "string token counts are converted before adding" "$?"

# --- 14. a deny pattern in the brief file refuses that request only ----------
new_case
echo '[{"ghsa_id":"GHSA-1111","severity":"high","summary":"Sample advisory","vulnerabilities":[{"package":{"ecosystem":"npm"}}]}]' > "$MOCK_DIR/advisories.json"
printf 'Clean daily input.\n' > "$INPUTS_DIR/task-export.txt"
denied_word="Example"; denied_word="${denied_word} Corp"
printf 'Summarize for %s staff.\n' "$denied_word" > "$CFG_DIR/briefs/task-export.txt"
gb slot --slot morning --inputs "$INPUTS_DIR"
jq -e '.refused | any(.job=="task-export" and .reason=="deny pattern in brief" and .label=="employer-name")' "$STATE/daily/2026-12-23.json" >/dev/null; check "deny pattern in the brief is refused with its label" "$?"
jq -e '.batch.input_config.requests.requests | length == 1 and .[0].metadata.key == "security--2026-12-23"' "$MOCK_DIR/submit-summary.json" >/dev/null; check "only the clean request goes when a brief is refused" "$?"
grep -rq "$denied_word" "$STATE" "$work/out" "$work/err"; [ "$?" != 0 ]; check "denied brief text never appears in state or logs" "$?"

# --- 15. deny file that is a directory, or malformed, fails closed ----------
new_case
echo '[{"ghsa_id":"GHSA-1111","severity":"high","summary":"Sample advisory","vulnerabilities":[{"package":{"ecosystem":"npm"}}]}]' > "$MOCK_DIR/advisories.json"
printf 'Clean daily input.\n' > "$INPUTS_DIR/task-export.txt"
DENY_USE="$CFG_DIR"
gb slot --slot morning --inputs "$INPUTS_DIR"
jq -e '.refused | any(.job=="task-export" and .reason=="deny-file-missing")' "$STATE/daily/2026-12-23.json" >/dev/null; check "a directory as deny file refuses summary requests" "$?"
new_case
echo '[{"ghsa_id":"GHSA-1111","severity":"high","summary":"Sample advisory","vulnerabilities":[{"package":{"ecosystem":"npm"}}]}]' > "$MOCK_DIR/advisories.json"
printf 'Clean daily input.\n' > "$INPUTS_DIR/task-export.txt"
printf '\t[Ee]xample#x\n' > "$work/bad-deny.txt"
DENY_USE="$work/bad-deny.txt"
gb slot --slot morning --inputs "$INPUTS_DIR"
jq -e '.refused | any(.job=="task-export" and .label=="invalid-deny-file")' "$STATE/daily/2026-12-23.json" >/dev/null; check "an indented rule with a hash is refused, not skipped as a comment" "$?"

# --- 16. a deny pattern in a model-check diff fails that item ----------------
new_case
mk_prs 1
printf 'diff --git a/x b/x\n+text about %s\n' "Example Corp" > "$MOCK_DIR/diff-1.txt"
gb scan
gb submit --threshold 1
[ "$(posts)" = 0 ]; check "a denied model-check diff is not submitted" "$?"
grep -l 'deny pattern in input' "$STATE"/items/*.json >/dev/null 2>&1; check "the denied item is marked failed with the reason" "$?"

# --- 17. job ids that collide with the key delimiter or the relay folder -----
new_case
jq '.jobs[0].id = "bad--id"' "$SLOTS_USE" > "$CFG_DIR/bad-id.json"
SLOTS_USE="$CFG_DIR/bad-id.json" gb plan
[ "$rc" = 2 ]; check "plan exits 2 on a job id with a double hyphen" "$?"
jq '.jobs[0].id = "relay"' "$SLOTS_USE" > "$CFG_DIR/bad-id2.json"
SLOTS_USE="$CFG_DIR/bad-id2.json" gb plan
[ "$rc" = 2 ]; check "plan exits 2 on the reserved job id relay" "$?"

# --- 18. secret-shaped input is refused per request --------------------------
new_case
echo '[{"ghsa_id":"GHSA-1111","severity":"high","summary":"Sample advisory","vulnerabilities":[{"package":{"ecosystem":"npm"}}]}]' > "$MOCK_DIR/advisories.json"
tok="gh""p_"; tok="${tok}0123456789abcdefghijklmnopqrstuvwxyz"
printf 'token %s\n' "$tok" > "$INPUTS_DIR/task-export.txt"
gb slot --slot morning --inputs "$INPUTS_DIR"
jq -e '.refused | any(.job=="task-export" and .reason=="secret pattern")' "$STATE/daily/2026-12-23.json" >/dev/null; check "secret-shaped input is refused in the day record" "$?"
jq -e '.batch.input_config.requests.requests | length == 1' "$MOCK_DIR/submit-summary.json" >/dev/null; check "only the clean request is submitted after a secret refusal" "$?"
grep -rq "$tok" "$STATE" "$work/out" "$work/err"; [ "$?" != 0 ]; check "secret-shaped text never appears in state or logs" "$?"

# --- 19. rerun on the same day does not duplicate refused entries ------------
new_case
echo '[{"ghsa_id":"GHSA-1111","severity":"high","summary":"Sample advisory","vulnerabilities":[{"package":{"ecosystem":"npm"}}]}]' > "$MOCK_DIR/advisories.json"
printf 'Clean daily input.\n' > "$INPUTS_DIR/task-export.txt"
DENY_USE=""
gb slot --slot morning --inputs "$INPUTS_DIR"
gb slot --slot morning --inputs "$INPUTS_DIR"
jq -e '.refused | map(select(.job=="task-export")) | length == 1' "$STATE/daily/2026-12-23.json" >/dev/null; check "rerun does not duplicate the refused entry" "$?"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
