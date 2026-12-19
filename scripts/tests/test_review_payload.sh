#!/usr/bin/env bash
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
scope_script="$repo_root/scripts/review-scope.sh"
pass=0
fail=0
work="$(mktemp -d "${TMPDIR:-/tmp}/test_review_payload.XXXXXX")"
trap 'rm -rf "$work"' EXIT

ok() { pass=$((pass + 1)); printf 'PASS %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
check() {
  if [ "$2" = 0 ]; then ok "$1"; else bad "$1" "${3:-condition failed}"; fi
}

run_scope() {
  rc=0
  "$scope_script" "$@" > "$work/stdout" 2> "$work/stderr.out" || rc=$?
  stderr="$(cat "$work/stderr.out")"
}

assert_contains() {
  grep -Fq -- "$2" "$3"
  check "$1" "$?" "missing [$2] in $3"
}

assert_not_contains() {
  if grep -Fq -- "$2" "$3"; then
    bad "$1" "unexpectedly found [$2] in $3"
  else
    ok "$1"
  fi
}

cat > "$work/mixed.diff" <<'DIFF'
diff --git a/package-lock.json b/package-lock.json
--- a/package-lock.json
+++ b/package-lock.json
@@ -1 +1 @@
-old
+new
diff --git a/web/client.gen.ts b/web/client.gen.ts
--- a/web/client.gen.ts
+++ b/web/client.gen.ts
@@ -1 +1 @@
-old
+new
diff --git a/tests/old_test.sh b/tests/new_test.sh
similarity index 100%
rename from tests/old_test.sh
rename to tests/new_test.sh
diff --git a/scripts/old-name.sh b/scripts/new-name.sh
similarity index 100%
rename from scripts/old-name.sh
rename to scripts/new-name.sh
diff --git a/tests/old_case_test.sh b/tests/changed_case_test.sh
similarity index 96%
rename from tests/old_case_test.sh
rename to tests/changed_case_test.sh
--- a/tests/old_case_test.sh
+++ b/tests/changed_case_test.sh
@@ -1 +1 @@
-old
+changed
diff --git a/src/app.sh b/src/app.sh
--- a/src/app.sh
+++ b/src/app.sh
@@ -1 +1 @@
-old
+new
DIFF

kimi="accounts/fireworks/routers/kimi-k3p1-pro-flex"
deepseek="accounts/fireworks/routers/deepseek-v4p1-flash-1017-flex"
glm="accounts/fireworks/routers/glm-5p3-flex"

printf '== payload exclusions ==\n'
run_scope payload --diff "$work/mixed.diff" --out-dir "$work/mixed" --model "$kimi"
[ "$rc" = 0 ]
check "mixed payload succeeds" "$rc" "$stderr"
jq -e '.lane == "fireworks-flex" and .locks_or_control_flow == true and .threshold_bytes == 30720' "$work/mixed/route.json" >/dev/null
check "Kimi keeps an under-threshold lockfile diff on Fireworks" "$?"
jq -e '.excluded == [{"path":"package-lock.json","reason":"lockfile"},{"path":"web/client.gen.ts","reason":"generated"},{"path":"tests/new_test.sh","reason":"test-move"}]' "$work/mixed/route.json" >/dev/null
check "route records lockfile generated and pure test-move exclusions" "$?"
jq -e --argjson raw "$(wc -c < "$work/mixed.diff" | tr -d '[:space:]')" --argjson payload "$(wc -c < "$work/mixed/payload.diff" | tr -d '[:space:]')" '.raw_bytes == $raw and .payload_bytes == $payload and $payload < $raw' "$work/mixed/route.json" >/dev/null
check "route records raw and filtered byte counts" "$?"
jq -e '.review_args == ["--review","--reasoning-effort","none","--max-tokens","8192"]' "$work/mixed/route.json" >/dev/null
check "Kimi review arguments disable thinking with the standard cap" "$?"
assert_not_contains "lockfile section is absent from payload" "package-lock.json" "$work/mixed/payload.diff"
assert_not_contains "generated section is absent from payload" "web/client.gen.ts" "$work/mixed/payload.diff"
assert_not_contains "pure test move is absent from payload" "tests/new_test.sh" "$work/mixed/payload.diff"
assert_contains "pure non-test move is kept" "scripts/new-name.sh" "$work/mixed/payload.diff"
assert_contains "renamed test with content changes is kept" "tests/changed_case_test.sh" "$work/mixed/payload.diff"
assert_contains "ordinary source change is kept" "src/app.sh" "$work/mixed/payload.diff"

run_scope payload --diff "$work/mixed.diff" --out-dir "$work/deepseek-lock" --model "$deepseek"
[ "$rc" = 0 ]
check "DeepSeek lockfile payload command succeeds" "$rc" "$stderr"
jq -e '.lane == "repo-reading" and .locks_or_control_flow == true' "$work/deepseek-lock/route.json" >/dev/null
check "DeepSeek Flash lockfile diff leaves the single-shot lane" "$?"

cat > "$work/workflow.diff" <<'DIFF'
diff --git a/.github/workflows/review.yml b/.github/workflows/review.yml
--- a/.github/workflows/review.yml
+++ b/.github/workflows/review.yml
@@ -1 +1 @@
-old
+new
DIFF
run_scope payload --diff "$work/workflow.diff" --out-dir "$work/deepseek-workflow" --model "ACCOUNTS/FIREWORKS/ROUTERS/DEEPSEEK-V4P1-FLASH-FLEX"
jq -e '.lane == "repo-reading" and .locks_or_control_flow == true' "$work/deepseek-workflow/route.json" >/dev/null
check "DeepSeek Flash match and workflow safeguard are case-insensitive" "$?"
run_scope payload --diff "$work/workflow.diff" --out-dir "$work/kimi-workflow" --model "$kimi"
jq -e '.lane == "fireworks-flex" and .locks_or_control_flow == true' "$work/kimi-workflow/route.json" >/dev/null
check "Kimi keeps the same workflow diff under the threshold" "$?"

run_scope payload --diff "$work/workflow.diff" --out-dir "$work/glm" --model "$glm"
jq -e '.review_args == ["--review","--reasoning-effort","low","--max-tokens","16384"]' "$work/glm/route.json" >/dev/null
check "GLM review arguments use low effort and 16384 tokens" "$?"

cat > "$work/only-lock.diff" <<'DIFF'
diff --git a/bun.lockb b/bun.lockb
--- a/bun.lockb
+++ b/bun.lockb
@@ -1 +1 @@
-old
+new
DIFF
run_scope payload --diff "$work/only-lock.diff" --out-dir "$work/empty" --model "$kimi"
[ ! -s "$work/empty/payload.diff" ]
check "all-excluded payload is empty" "$?"
jq -e '.lane == "none" and .payload_bytes == 0 and .excluded[0].reason == "lockfile"' "$work/empty/route.json" >/dev/null
check "empty filtered payload routes to none" "$?"

printf '== threshold boundaries ==\n'
make_sized_diff() {
  local target="$1" file="$2" overhead padding
  printf 'diff --git a/src/payload.txt b/src/payload.txt\n--- a/src/payload.txt\n+++ b/src/payload.txt\n@@ -1 +1 @@\n-old\n+' > "$file"
  overhead="$(wc -c < "$file" | tr -d '[:space:]')"
  padding=$((target - overhead - 1))
  [ "$padding" -ge 0 ] || return 1
  awk -v count="$padding" 'BEGIN { for (i = 0; i < count; i++) printf "x"; printf "\n" }' >> "$file"
}

make_sized_diff 30720 "$work/exact.diff"
make_sized_diff 30721 "$work/over.diff"
run_scope payload --diff "$work/exact.diff" --out-dir "$work/exact" --model "$kimi"
jq -e '.payload_bytes == 30720 and .lane == "fireworks-flex"' "$work/exact/route.json" >/dev/null
check "30720-byte payload stays on fireworks-flex" "$?"
run_scope payload --diff "$work/over.diff" --out-dir "$work/over" --model "$kimi"
jq -e '.payload_bytes == 30721 and .lane == "gemini-batch"' "$work/over/route.json" >/dev/null
check "30721-byte payload routes upfront to gemini-batch" "$?"
run_scope payload --diff "$work/over.diff" --out-dir "$work/deepseek-over" --model "$deepseek" --locks-or-control-flow
jq -e '.lane == "gemini-batch"' "$work/deepseek-over/route.json" >/dev/null
check "over-threshold restricted DeepSeek payload still uses gemini-batch" "$?"

printf '== payload usage ==\n'
: > "$work/empty.diff"
run_scope payload --diff "$work/empty.diff" --out-dir "$work/unused"
[ "$rc" = 1 ]
check "empty input diff exits 1" "$?"
run_scope payload --diff "$work/missing.diff" --out-dir "$work/unused"
[ "$rc" = 1 ]
check "unreadable input diff exits 1" "$?"
run_scope payload --diff "$work/mixed.diff"
[ "$rc" = 2 ]
check "missing output directory is a usage error" "$?"
run_scope payload --diff "$work/mixed.diff" --out-dir "$work/unused" --max-bytes -1
[ "$rc" = 2 ]
check "negative payload threshold is a usage error" "$?"

printf '== cross-lane fallback ==\n'
printf 'fireworks-flex: finish_reason=length; no answer written\n' > "$work/length.err"
printf 'fireworks-flex: provider returned HTTP 404\n' > "$work/404.err"
printf 'fireworks-flex: provider returned HTTP 500\n' > "$work/other.err"

run_scope fallback --lane fireworks-flex --exit-code 1 --stderr "$work/length.err" --fallback-lane gemini-batch --out "$work/fallback-length.json"
[ "$rc" = 0 ]
check "length trigger allows a different-lane fallback" "$rc" "$stderr"
jq -e '.action == "fallback" and .failed_lane == "fireworks-flex" and .next_lane == "gemini-batch" and .trigger == "finish_reason=length" and .fallbacks_used == 1' "$work/fallback-length.json" >/dev/null
check "length fallback metadata records one use" "$?"

run_scope fallback --lane fireworks-flex --exit-code 65 --fallback-lane repo-reading --out "$work/fallback-65.json"
[ "$rc" = 0 ]
check "exit code 65 is a length trigger" "$rc"
jq -e '.action == "fallback" and .next_lane == "repo-reading" and .trigger == "finish_reason=length"' "$work/fallback-65.json" >/dev/null
check "exit-code-only fallback records the length trigger" "$?"

run_scope fallback --lane fireworks-flex --exit-code 3 --stderr "$work/404.err" --fallback-lane gemini-batch --out "$work/fallback-404.json"
[ "$rc" = 0 ]
check "HTTP 404 allows a different-lane fallback" "$rc"
jq -e '.action == "fallback" and .next_lane == "gemini-batch" and .trigger == "http-404" and .fallbacks_used == 1' "$work/fallback-404.json" >/dev/null
check "404 fallback metadata records one use" "$?"

run_scope fallback --lane fireworks-flex --exit-code 1 --stderr "$work/length.err" --fallback-lane gemini-batch --fallbacks-used 1 --out "$work/fallback-used.json"
[ "$rc" = 1 ]
check "a second fallback is refused" "$?"
jq -e '.action == "stop" and .next_lane == null and .fallbacks_used == 1' "$work/fallback-used.json" >/dev/null
check "second fallback writes a stop decision" "$?"

run_scope fallback --lane fireworks-flex --exit-code 1 --stderr "$work/length.err" --fallback-lane fireworks-flex --out "$work/fallback-same.json"
[ "$rc" = 1 ]
check "same-lane length retry is refused" "$?"
jq -e '.action == "stop" and .next_lane == null and .reason == "no same-lane retry"' "$work/fallback-same.json" >/dev/null
check "same-lane refusal names no same-lane retry" "$?"

run_scope fallback --lane fireworks-flex --exit-code 3 --stderr "$work/other.err" --fallback-lane gemini-batch --out "$work/fallback-other.json"
[ "$rc" = 1 ]
check "unrelated failure stops without fallback" "$?"
jq -e '.action == "stop" and .next_lane == null and .trigger == null and .fallbacks_used == 0' "$work/fallback-other.json" >/dev/null
check "unrelated failure metadata has no trigger or next lane" "$?"

printf 'review-payload tests: %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
