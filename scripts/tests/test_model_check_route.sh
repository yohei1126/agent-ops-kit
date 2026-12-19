#!/usr/bin/env bash
# Tests for scripts/model-check-route.sh and tiered routing / added-lines-only
# secret scan integration in scripts/gemini-batch.sh. All fixtures are built at
# runtime in a temp directory. Bash 3.2 compatible.
# shellcheck disable=SC2319,SC2181,SC2016
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
route_script="$repo_root/scripts/model-check-route.sh"
gb_script="$repo_root/scripts/gemini-batch.sh"

pass=0
fail=0
work="$(mktemp -d "${TMPDIR:-/tmp}/test_model_check_route.XXXXXX")"
trap 'rm -rf "$work"' EXIT

ok() { pass=$((pass + 1)); printf 'PASS %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
check() {
  if [ "$2" = 0 ]; then ok "$1"; else bad "$1" "${3:-condition failed}"; fi
}
expect_jq() {
  local name="$1" json="$2" expr="$3" want="$4" got
  got="$(printf '%s' "$json" | jq -r "$expr" 2>/dev/null || printf 'JQ_ERR')"
  if [ "$got" = "$want" ]; then ok "$name"; else bad "$name" "want=$want got=$got"; fi
}

# Helper: create a fresh git repo with an initial commit.
mk_git_repo() {
  local dir="$1"
  rm -rf "$dir"
  mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" config user.name "Test Maintainer"
  git -C "$dir" config user.email "test@example.com"
}

# ==========================================================================
# 1. Tier decisions: skip (docs, generated, dep bump, pure rename)
# ==========================================================================

# 1a. Docs only -> skip
cat > "$work/docs.diff" <<'EOF'
diff --git a/docs/guide.md b/docs/guide.md
--- a/docs/guide.md
+++ b/docs/guide.md
@@ -1,2 +1,3 @@
 # Guide
 Intro
+More documentation text.
EOF
out="$(bash "$route_script" tier --diff-file "$work/docs.diff")"
expect_jq "tier skip: docs only" "$out" ".tier" "skip"
expect_jq "tier skip: docs model_tier none" "$out" ".model_tier" "none"

# 1b. Generated files only -> skip
cat > "$work/gen.diff" <<'EOF'
diff --git a/pkg/service.pb.go b/pkg/service.pb.go
--- a/pkg/service.pb.go
+++ b/pkg/service.pb.go
@@ -1 +1,2 @@
 package pkg
+// generated line
EOF
out="$(bash "$route_script" tier --diff-file "$work/gen.diff")"
expect_jq "tier skip: generated files only" "$out" ".tier" "skip"

# 1c. Dependency bump (lockfile + matching manifest in same dir) -> skip
cat > "$work/depbump.diff" <<'EOF'
diff --git a/app/package.json b/app/package.json
--- a/app/package.json
+++ b/app/package.json
@@ -1 +1 @@
-{"dependencies":{"foo":"1.0.0"}}
+{"dependencies":{"foo":"1.0.1"}}
diff --git a/app/package-lock.json b/app/package-lock.json
--- a/app/package-lock.json
+++ b/app/package-lock.json
@@ -1 +1 @@
-{"lockfileVersion":3,"packages":{"foo":"1.0.0"}}
+{"lockfileVersion":3,"packages":{"foo":"1.0.1"}}
EOF
out="$(bash "$route_script" tier --diff-file "$work/depbump.diff")"
expect_jq "tier skip: dependency bump (lockfile + matching manifest)" "$out" ".tier" "skip"

# 1d. Manifest alone without matching lockfile -> fail closed to light
cat > "$work/manifest-only.diff" <<'EOF'
diff --git a/app/package.json b/app/package.json
--- a/app/package.json
+++ b/app/package.json
@@ -1 +1 @@
-{"dependencies":{"foo":"1.0.0"}}
+{"dependencies":{"foo":"1.0.1"}}
EOF
out="$(bash "$route_script" tier --diff-file "$work/manifest-only.diff")"
expect_jq "tier fail-closed: manifest without lockfile is not skip" "$out" ".tier" "light"

# 1e. Pure move/rename in real git repo (>=95% sim, tests unchanged, CI green, mutation not dropped)
mk_git_repo "$work/repo-move"
mkdir -p "$work/repo-move/src"
i=1; while [ "$i" -le 40 ]; do printf 'line %d of module body\n' "$i"; i=$((i + 1)); done > "$work/repo-move/src/old_name.sh"
git -C "$work/repo-move" add src/old_name.sh
git -C "$work/repo-move" commit -qm "init"
base_sha="$(git -C "$work/repo-move" rev-parse HEAD)"
git -C "$work/repo-move" mv src/old_name.sh src/new_name.sh
git -C "$work/repo-move" commit -qm "pure rename"
head_sha="$(git -C "$work/repo-move" rev-parse HEAD)"

out="$(bash "$route_script" tier --repo "$work/repo-move" --base "$base_sha" --head "$head_sha" --ci-state green --mutation-dropped 0)"
expect_jq "tier skip: pure rename 100% sim + green CI + no mutation drop" "$out" ".tier" "skip"

# Fail closed when CI is not green or unknown or mutation dropped/unknown
out="$(bash "$route_script" tier --repo "$work/repo-move" --base "$base_sha" --head "$head_sha" --ci-state red --mutation-dropped 0)"
expect_jq "tier fail-closed: pure rename with red CI is checked" "$out" ".tier" "light"
out="$(bash "$route_script" tier --repo "$work/repo-move" --base "$base_sha" --head "$head_sha" --ci-state unknown --mutation-dropped 0)"
expect_jq "tier fail-closed: pure rename with unknown CI is checked" "$out" ".tier" "light"
out="$(bash "$route_script" tier --repo "$work/repo-move" --base "$base_sha" --head "$head_sha" --ci-state green --mutation-dropped 1)"
expect_jq "tier fail-closed: pure rename with mutation drop is checked" "$out" ".tier" "light"
out="$(bash "$route_script" tier --repo "$work/repo-move" --base "$base_sha" --head "$head_sha" --ci-state green --mutation-dropped unknown)"
expect_jq "tier fail-closed: pure rename with unknown mutation is checked" "$out" ".tier" "light"
out="$(bash "$route_script" tier --repo "$work/repo-move" --base "$base_sha" --head "$head_sha" --ci-state green --mutation-dropped 0 --tests-unchanged 0)"
expect_jq "tier fail-closed: pure rename with tests changed is checked" "$out" ".tier" "light"

# Fail closed when rename similarity < 95%
mk_git_repo "$work/repo-lowsim"
mkdir -p "$work/repo-lowsim/src"
i=1; while [ "$i" -le 40 ]; do printf 'original line %d\n' "$i"; i=$((i + 1)); done > "$work/repo-lowsim/src/a.sh"
git -C "$work/repo-lowsim" add src/a.sh
git -C "$work/repo-lowsim" commit -qm "init"
base_sha="$(git -C "$work/repo-lowsim" rev-parse HEAD)"
git -C "$work/repo-lowsim" mv src/a.sh src/b.sh
{ i=1; while [ "$i" -le 25 ]; do printf 'original line %d\n' "$i"; i=$((i + 1)); done; i=26; while [ "$i" -le 40 ]; do printf 'rewritten line %d\n' "$i"; i=$((i + 1)); done; } > "$work/repo-lowsim/src/b.sh"
git -C "$work/repo-lowsim" add src/b.sh
git -C "$work/repo-lowsim" commit -qm "rename with rewrite"
head_sha="$(git -C "$work/repo-lowsim" rev-parse HEAD)"
out="$(bash "$route_script" tier --repo "$work/repo-lowsim" --base "$base_sha" --head "$head_sha" --ci-state green --mutation-dropped 0)"
expect_jq "tier fail-closed: rename similarity < 95% is not skip" "$out" ".tier" "light"

# Fail closed on empty/unclear diff
: > "$work/empty.diff"
out="$(bash "$route_script" tier --diff-file "$work/empty.diff")"
expect_jq "tier fail-closed: empty diff defaults to full" "$out" ".tier" "full"

# ==========================================================================
# 2. Tier decisions: light vs full + batch item recording
# ==========================================================================

cat > "$work/light.diff" <<'EOF'
diff --git a/src/format.sh b/src/format.sh
--- a/src/format.sh
+++ b/src/format.sh
@@ -1 +1,2 @@
 echo hi
+echo formatted
EOF
printf '{"key":"k1","status":"queued"}\n' > "$work/item.json"
out="$(bash "$route_script" tier --diff-file "$work/light.diff" --item "$work/item.json")"
expect_jq "tier light: small non-deny diff" "$out" ".tier" "light"
expect_jq "tier light: model_tier low-cost" "$out" ".model_tier" "low-cost"
expect_jq "tier light: recorded .tier on item" "$(cat "$work/item.json")" ".tier" "light"
[ -n "$(jq -r .tier_reason "$work/item.json")" ]; check "tier light: recorded .tier_reason on item" "$?"

# Full tier paths: auth, secrets, credentials, crypto, workflows, permissions, public API
for p in src/auth/login.ts config/secret_store.py pkg/credentials.go src/crypto/cipher.rs .github/workflows/ci.yml src/permissions.ts api/v1/openapi.yaml; do
  printf 'diff --git a/%s b/%s\n--- a/%s\n+++ b/%s\n@@ -1 +1,2 @@\n a\n+b\n' "$p" "$p" "$p" "$p" > "$work/full.diff"
  out="$(bash "$route_script" tier --diff-file "$work/full.diff")"
  expect_jq "tier full: $p" "$out" ".tier" "full"
  expect_jq "tier full security_sensitive: $p" "$out" ".security_sensitive" "true"
done

# ==========================================================================
# 3. Diff filtering & size split (<=60 KB kimi, >60 KB gemini-batch-flash <=40 KB chunks)
# ==========================================================================

# 3a. >60 KB raw diff with huge lockfile + generated + pure rename, small code -> kimi
{
  printf 'diff --git a/package-lock.json b/package-lock.json\n--- a/package-lock.json\n+++ b/package-lock.json\n@@ -1 +1,2000 @@\n'
  i=1; while [ "$i" -le 1800 ]; do printf '+  "dep-%04d": "1.0.0-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx",\n' "$i"; i=$((i + 1)); done
  printf 'diff --git a/pkg/types.pb.go b/pkg/types.pb.go\n--- a/pkg/types.pb.go\n+++ b/pkg/types.pb.go\n@@ -1 +1,300 @@\n'
  i=1; while [ "$i" -le 300 ]; do printf '+// generated proto field %04d xxxxxxxxxxxxxxxxxxxxxxxx\n' "$i"; i=$((i + 1)); done
  printf 'diff --git a/src/old.sh b/src/new.sh\nsimilarity index 100%%\nrename from src/old.sh\nrename to src/new.sh\n'
  printf 'diff --git a/src/app.sh b/src/app.sh\n--- a/src/app.sh\n+++ b/src/app.sh\n@@ -1 +1,2 @@\n echo ok\n+echo small-change\n'
} > "$work/mixed.diff"
prep_small="$(bash "$route_script" prepare --diff-file "$work/mixed.diff" --out-dir "$work/prep-small")"
expect_jq "prepare: stripped lockfile/generated/rename routes to kimi" "$prep_small" ".lane" "kimi"
expect_jq "prepare: kimi uses 1 chunk" "$prep_small" ".chunk_count" "1"
expect_jq "prepare: stripped 3 files" "$prep_small" ".stripped_files | length" "3"
grep -q "small-change" "$work/prep-small/chunk-001.diff"; check "prepare: real code kept in filtered diff" "$?"
! grep -q "dep-0001" "$work/prep-small/chunk-001.diff"; check "prepare: lockfile stripped from filtered diff" "$?"

# 3b. >60 KB real code diff across 5 files (~18 KB each = ~90 KB) -> gemini-batch-flash, chunks <=40 KB
: > "$work/large.diff"
fidx=1
while [ "$fidx" -le 5 ]; do
  {
    printf 'diff --git a/src/mod_%d.sh b/src/mod_%d.sh\n--- a/src/mod_%d.sh\n+++ b/src/mod_%d.sh\n@@ -1 +1,350 @@\n' "$fidx" "$fidx" "$fidx" "$fidx"
    l=1; while [ "$l" -le 350 ]; do printf '+echo "mod_%d line %04d payload_xxxxxxxxxxxxxxxxxxxxxxxxxxxxxx"\n' "$fidx" "$l"; l=$((l + 1)); done
  } >> "$work/large.diff"
  fidx=$((fidx + 1))
done
prep_large="$(bash "$route_script" prepare --diff-file "$work/large.diff" --out-dir "$work/prep-large")"
expect_jq "prepare: >60 KB diff routes to gemini-batch-flash" "$prep_large" ".lane" "gemini-batch-flash"
chunk_cnt="$(printf '%s' "$prep_large" | jq -r ".chunk_count")"
[ "$chunk_cnt" -ge 3 ]; check "prepare: >60 KB diff split into >=3 chunks (got $chunk_cnt)" "$?"
all_under_40k=1
for cf in "$work/prep-large"/chunk-*.diff; do
  cb="$(wc -c < "$cf" | tr -d ' ')"
  if [ "$cb" -gt 40960 ]; then all_under_40k=0; fi
done
[ "$all_under_40k" = 1 ]; check "prepare: every chunk is <= 40 KB (40960 bytes)" "$?"
all_mods_present=1
fidx=1
while [ "$fidx" -le 5 ]; do
  if ! grep -q "mod_${fidx} line 0001" "$work/prep-large"/chunk-*.diff; then all_mods_present=0; fi
  fidx=$((fidx + 1))
done
[ "$all_mods_present" = 1 ]; check "prepare: all 5 file diffs preserved across chunks" "$?"

# ==========================================================================
# 4. No retry on finish_reason=length (run-lanes)
# ==========================================================================

printf '0\n' > "$work/lane1.count"
printf '0\n' > "$work/lane2.count"
lane1_cmd="c=\$(cat '$work/lane1.count'); echo \$((c+1)) > '$work/lane1.count'; echo 'fireworks-flex: finish_reason=length: cap reached' >&2; exit 1"
lane2_cmd="c=\$(cat '$work/lane2.count'); echo \$((c+1)) > '$work/lane2.count'; echo 'Model: Gemini 3.8 Flash' > \"\$LANE_OUT\"; exit 0"
lanes_out="$(bash "$route_script" run-lanes --out "$work/lane-answer.txt" --lane "kimi:$lane1_cmd" --lane "gemini-batch-flash:$lane2_cmd")"
rc=$?
[ "$rc" -eq 0 ]; check "run-lanes: succeeds via fallback lane" "$?"
expect_jq "run-lanes: status ok" "$lanes_out" ".status" "ok"
expect_jq "run-lanes: winner is next lane" "$lanes_out" ".winner" "gemini-batch-flash"
expect_jq "run-lanes: attempt 1 records finish_reason=length" "$lanes_out" ".attempts[0].reason" "finish_reason=length"
expect_jq "run-lanes: attempt 1 not retried" "$lanes_out" ".attempts[0].retried" "false"
[ "$(cat "$work/lane1.count")" = "1" ]; check "run-lanes: kimi called exactly once (no retry on length)" "$?"
[ "$(cat "$work/lane2.count")" = "1" ]; check "run-lanes: next lane called immediately" "$?"

# ==========================================================================
# 5. Added-lines-only secret scan (scan-diff + gemini-batch.sh)
# ==========================================================================

# Build synthetic token at runtime so no contiguous pattern is committed.
tok_prefix="ghp_"
tok_body="1234567890abcdefghijklmnop"
tok_val="${tok_prefix}${tok_body}"

# 5a. Secret/token on context (space) and removed (-) lines only -> clean (exit 0)
{
  printf 'diff --git a/src/client.rs b/src/client.rs\n--- a/src/client.rs\n+++ b/src/client.rs\n@@ -1,4 +1,4 @@\n'
  printf ' let token = token.to_owned();\n'
  printf ' // legacy example %s\n' "$tok_val"
  printf -- '-let old_key = "%s";\n' "$tok_val"
  printf '+let clean = true;\n'
} > "$work/ctx-only.diff"
bash "$route_script" scan-diff --diff-file "$work/ctx-only.diff" 2>"$work/scan.err"; rc=$?
[ "$rc" -eq 0 ]; check "scan-diff: context and removed lines do not trigger refusal" "$?"

# 5b. Secret on added (+) line -> refused (exit 1), secret value never printed
{
  printf 'diff --git a/src/client.rs b/src/client.rs\n--- a/src/client.rs\n+++ b/src/client.rs\n@@ -1,2 +1,3 @@\n'
  printf ' let clean = true;\n'
  printf '+let leaked = "%s";\n' "$tok_val"
} > "$work/added-secret.diff"
bash "$route_script" scan-diff --diff-file "$work/added-secret.diff" 2>"$work/scan.err"; rc=$?
[ "$rc" -eq 1 ]; check "scan-diff: added (+) line secret is refused" "$?"
! grep -q "$tok_val" "$work/scan.err"; check "scan-diff: secret value never printed to stderr" "$?"

# 5c. Non-diff input fails closed
printf 'plain text %s\n' "$tok_val" > "$work/plain.txt"
bash "$route_script" scan-diff --diff-file "$work/plain.txt" 2>/dev/null; rc=$?
[ "$rc" -eq 1 ]; check "scan-diff: non-diff input fails closed" "$?"

# 5d. End-to-end gemini-batch.sh submit: context-line secret allowed, docs-only skipped, tier recorded
fake_bin="$work/fakebin"
mock_dir="$work/mock"
gb_state="$work/gbstate"
mkdir -p "$fake_bin" "$mock_dir" "$gb_state"
cat > "$fake_bin/gh" <<'EOF'
#!/usr/bin/env bash
set -u
m="$MOCK_DIR"
case "${1:-} ${2:-}" in
  "repo view") echo '{"isPrivate":false}' ;;
  "pr list") case "$*" in *yohei1126/agent-ops-kit*) cat "$m/prs.json" ;; *) echo "[]" ;; esac ;;
  "pr view") cat "$m/view-$3.json" ;;
  "pr diff") cat "$m/diff-$3.txt" ;;
  "pr comment")
    body_file=""
    logged_args="$*"
    pr_number="$3"
    while [ "$#" -gt 0 ]; do
      if [ "$1" = "--body-file" ]; then body_file="$2"; shift; fi
      shift
    done
    cp "$body_file" "$m/comment-$pr_number.md"
    printf '%s\n' "$logged_args" >> "$m/comments.log"
    printf 'https://example.invalid/comment\n'
    ;;
  *) echo "gh: unexpected $*" >&2; exit 1 ;;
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
    -K | --connect-timeout | --max-time | -H | -w) shift 2 ;;
    --data-binary) body="${2#@}"; shift 2 ;;
    -*) shift ;;
    *) url="$1"; shift ;;
  esac
done
if [ "$method" = GET ]; then
  case "$url" in
    *batches/*) cat "$m/batch-state.json" > "$outf" ;;
    *) printf '{"models":[{"name":"models/gemini-4-argon","supportedGenerationMethods":["batchGenerateContent"]},{"name":"models/gemini-3.8-flash","supportedGenerationMethods":["batchGenerateContent"]}]}\n' > "$outf" ;;
  esac
else
  case "$url" in
    *gemini-3.8-flash*) cp "$body" "$m/submit-flash.json" ;;
    *) cp "$body" "$m/submit-check.json" ;;
  esac
  printf '{"name":"batches/b1"}\n' > "$outf"
fi
printf '200'
EOF
chmod +x "$fake_bin/gh" "$fake_bin/curl"
cat > "$work/budget" <<'EOF'
month_batches=50
month_requests=100
month_check_requests=50
month_in_tokens=3000000
month_out_tokens=700000
month_cost_microusd=5000000
EOF
HEAD_A="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
HEAD_B="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
HEAD_C="cccccccccccccccccccccccccccccccccccccccc"
printf '[{"number":10,"isDraft":true,"headRefOid":"%s","author":{"login":"yohei1126"},"isCrossRepository":false},{"number":11,"isDraft":true,"headRefOid":"%s","author":{"login":"yohei1126"},"isCrossRepository":false},{"number":12,"isDraft":true,"headRefOid":"%s","author":{"login":"yohei1126"},"isCrossRepository":false}]\n' "$HEAD_A" "$HEAD_B" "$HEAD_C" > "$mock_dir/prs.json"
printf '{"headRefOid":"%s","isDraft":true,"state":"OPEN","author":{"login":"yohei1126"},"isCrossRepository":false,"comments":[]}\n' "$HEAD_A" > "$mock_dir/view-10.json"
printf '{"headRefOid":"%s","isDraft":true,"state":"OPEN","author":{"login":"yohei1126"},"isCrossRepository":false,"comments":[]}\n' "$HEAD_B" > "$mock_dir/view-11.json"
cp "$work/ctx-only.diff" "$mock_dir/diff-10.txt"
printf '{"headRefOid":"%s","isDraft":true,"state":"OPEN","author":{"login":"yohei1126"},"isCrossRepository":false,"comments":[]}\n' "$HEAD_C" > "$mock_dir/view-12.json"
cp "$work/docs.diff" "$mock_dir/diff-11.txt"
cp "$work/large.diff" "$mock_dir/diff-12.txt"
MOCK_DIR="$mock_dir" GEMINI_API_KEY="test-key-0123456789" GEMINI_BATCH_NOW=1798000000 GEMINI_BATCH_BUDGET_FILE="$work/budget" PATH="$fake_bin:$PATH" bash "$gb_script" --state "$gb_state" scan >/dev/null 2>&1
MOCK_DIR="$mock_dir" GEMINI_API_KEY="test-key-0123456789" GEMINI_BATCH_NOW=1798000000 GEMINI_BATCH_BUDGET_FILE="$work/budget" PATH="$fake_bin:$PATH" bash "$gb_script" --state "$gb_state" submit --threshold 1 >"$work/gb_sub.out" 2>"$work/gb_sub.err" || cat "$work/gb_sub.err" >&2
it10="$gb_state/items/yohei1126_agent-ops-kit__pr10__${HEAD_A}.json"
it11="$gb_state/items/yohei1126_agent-ops-kit__pr11__${HEAD_B}.json"
expect_jq "gemini-batch: PR with context-only secret submitted" "$(cat "$it10")" ".status" "submitted"
expect_jq "gemini-batch: PR 10 records tier=light" "$(cat "$it10")" ".tier" "light"
expect_jq "gemini-batch: docs-only PR 11 skipped" "$(cat "$it11")" ".status" "skipped"
expect_jq "gemini-batch: docs-only PR 11 records tier=skip" "$(cat "$it11")" ".tier" "skip"
it12="$gb_state/items/yohei1126_agent-ops-kit__pr12__${HEAD_C}.json"
expect_jq "gemini-batch: >60 KB PR 12 submitted" "$(cat "$it12")" ".status" "submitted"
expect_jq "gemini-batch: >60 KB PR 12 routed to gemini-batch-flash" "$(cat "$it12")" ".lane" "gemini-batch-flash"
expect_jq "gemini-batch: >60 KB PR 12 records tier=full" "$(cat "$it12")" ".tier" "full"

reg_scripts="$work/regression-scripts"
mkdir -p "$reg_scripts/lib"
cp "$gb_script" "$repo_root/scripts/policy-eval.sh" "$reg_scripts/"
cp "$repo_root/scripts/lib/policy-eval.sh" "$reg_scripts/lib/"
cat > "$reg_scripts/model-check-route.sh" <<'EOF'
#!/usr/bin/env bash
set -u
if [ "${1:-}" = prepare ]; then
  diff_file=""; out_dir=""; prev=""
  for arg in "$@"; do
    case "$prev" in
      --diff-file) diff_file="$arg" ;;
      --out-dir) out_dir="$arg" ;;
    esac
    prev="$arg"
  done
  if [ -n "$diff_file" ] && grep -q 'prepare-must-fail' "$diff_file"; then
    exit 1
  fi
  if [ -n "$diff_file" ] && grep -q 'flash-no-chunks' "$diff_file"; then
    mkdir -p "$out_dir"
    cp "$diff_file" "$out_dir/filtered.diff"
    printf '{"lane":"gemini-batch-flash","chunk_count":0}\n'
    exit 0
  fi
fi
exec bash "$REAL_ROUTE_SCRIPT" "$@"
EOF
chmod +x "$reg_scripts/model-check-route.sh"
reg_rules="$work/regression.rules"
cp "$repo_root/policy/rules" "$reg_rules"
cat >> "$reg_rules" <<'EOF'

id=gbatch.allow.repo.regression-test
effect=permit
principal=*
action=gemini-batch.repo
resource=example/project
EOF
queue_regression_item() {
  local state_dir="$1" mock="$2" pr_num="$3" head="$4" key
  key="example_project__pr${pr_num}__${head}"
  mkdir -p "$state_dir/items"
  jq -n --arg k "$key" --argjson p "$pr_num" --arg h "$head" '{key:$k,repo:"example/project",pr:$p,head:$h,queued_at:1798000000,status:"queued"}' > "$state_dir/items/$key.json"
  jq -n --arg h "$head" '{headRefOid:$h,isDraft:true,state:"OPEN",author:{login:"example"},isCrossRepository:false,comments:[]}' > "$mock/view-$pr_num.json"
  printf '%s\n' "$key"
}

case_a_mock="$work/case-a-mock"; case_a_state="$work/case-a-state"
mkdir -p "$case_a_mock" "$case_a_state"
head_a_bad="dddddddddddddddddddddddddddddddddddddddd"
head_a_good="eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
key_a_bad="$(queue_regression_item "$case_a_state" "$case_a_mock" 20 "$head_a_bad")"
key_a_good="$(queue_regression_item "$case_a_state" "$case_a_mock" 21 "$head_a_good")"
cat > "$case_a_mock/diff-20.txt" <<'EOF'
diff --git a/src/broken.sh b/src/broken.sh
--- a/src/broken.sh
+++ b/src/broken.sh
@@ -1 +1,2 @@
 echo old
+echo prepare-must-fail
EOF
cp "$work/light.diff" "$case_a_mock/diff-21.txt"
MOCK_DIR="$case_a_mock" REAL_ROUTE_SCRIPT="$route_script" POLICY_RULES="$reg_rules" GEMINI_API_KEY="test-key-0123456789" GEMINI_BATCH_NOW=1798000000 GEMINI_BATCH_BUDGET_FILE="$work/budget" PATH="$fake_bin:$PATH" bash "$reg_scripts/gemini-batch.sh" --state "$case_a_state" submit --threshold 1 >"$work/case-a.out" 2>"$work/case-a.err"
reg_rc=$?
[ "$reg_rc" -eq 0 ] || cat "$work/case-a.out" "$work/case-a.err" >&2
[ "$reg_rc" -eq 0 ]; check "prepare failure: valid item still submits successfully" "$?"
expect_jq "prepare failure: failed item stays queued" "$(cat "$case_a_state/items/$key_a_bad.json")" ".status" "queued"
expect_jq "prepare failure: failed item has no batch id" "$(cat "$case_a_state/items/$key_a_bad.json")" '.batch // "none"' "none"
expect_jq "prepare failure: valid item is submitted" "$(cat "$case_a_state/items/$key_a_good.json")" ".status" "submitted"
jq -e --arg k "$key_a_good" '.batch.input_config.requests.requests as $r | ($r|length) == 1 and $r[0].metadata.key == $k' "$case_a_mock/submit-check.json" >/dev/null; check "prepare failure: batch contains only the valid request" "$?"
jq -e --arg k "$key_a_good" '.reserved_requests as $r | ($r|length) == 1 and $r[0].key == $k' "$case_a_state"/batches/*.json >/dev/null; check "prepare failure: submitted request record has no empty entry" "$?"
jq -e '.requests == 1 and .check_requests == 1' "$case_a_state"/counters/*.json >/dev/null; check "prepare failure: reservation counts only the valid request" "$?"
grep -q 'prepare failed for example/project#20' "$work/case-a.out" "$work/case-a.err"; check "prepare failure: retry-safe skip is logged" "$?"

case_b_mock="$work/case-b-mock"; case_b_state="$work/case-b-state"
mkdir -p "$case_b_mock" "$case_b_state"
head_b_bad="ffffffffffffffffffffffffffffffffffffffff"
key_b_bad="$(queue_regression_item "$case_b_state" "$case_b_mock" 30 "$head_b_bad")"
key_b_good="$(queue_regression_item "$case_b_state" "$case_b_mock" 31 "$head_a_good")"
cp "$work/large.diff" "$case_b_mock/diff-30.txt"
printf '+echo flash-no-chunks\n' >> "$case_b_mock/diff-30.txt"
cp "$work/large.diff" "$case_b_mock/diff-31.txt"
MOCK_DIR="$case_b_mock" REAL_ROUTE_SCRIPT="$route_script" POLICY_RULES="$reg_rules" GEMINI_API_KEY="test-key-0123456789" GEMINI_BATCH_NOW=1798000000 GEMINI_BATCH_BUDGET_FILE="$work/budget" PATH="$fake_bin:$PATH" bash "$reg_scripts/gemini-batch.sh" --state "$case_b_state" submit --threshold 1 >"$work/case-b.out" 2>"$work/case-b.err"
reg_rc=$?
[ "$reg_rc" -eq 0 ] || cat "$work/case-b.out" "$work/case-b.err" >&2
[ "$reg_rc" -eq 0 ]; check "zero-chunk flash: valid chunked item submits successfully" "$?"
expect_jq "zero-chunk flash: empty item stays queued" "$(cat "$case_b_state/items/$key_b_bad.json")" ".status" "queued"
expect_jq "zero-chunk flash: empty item records zero chunks" "$(cat "$case_b_state/items/$key_b_bad.json")" ".chunks" "0"
expect_jq "zero-chunk flash: empty item has no batch id" "$(cat "$case_b_state/items/$key_b_bad.json")" '.batch // "none"' "none"
expect_jq "zero-chunk flash: valid item is submitted" "$(cat "$case_b_state/items/$key_b_good.json")" ".status" "submitted"
jq -e --arg k "$key_b_good" '.batch.input_config.requests.requests as $r | ($r|length) > 0 and all($r[]; .metadata.key|startswith($k + "__chunk"))' "$case_b_mock/submit-flash.json" >/dev/null; check "zero-chunk flash: batch contains only valid item chunks" "$?"
jq -e --arg k "$key_b_good" '.reserved_requests as $r | ($r|length) > 0 and all($r[]; .key|startswith($k + "__chunk"))' "$case_b_state"/batches/*.json >/dev/null; check "zero-chunk flash: submitted request record excludes empty item" "$?"

flash_key="$(jq -r .key "$it12")"
run_flash_gb() {
  MOCK_DIR="$flash_mock" GEMINI_API_KEY="test-key-0123456789" GEMINI_BATCH_NOW=1798000000 GEMINI_BATCH_THRESHOLD=1 GEMINI_BATCH_BUDGET_FILE="$work/budget" PATH="$fake_bin:$PATH" bash "$gb_script" --state "$flash_state" "$1"
}
setup_flash_case() {
  local name="$1" f
  flash_state="$work/$name-state"
  flash_mock="$work/$name-mock"
  mkdir -p "$flash_state/items" "$flash_mock"
  cp "$mock_dir/view-12.json" "$flash_mock/view-12.json"
  cp "$work/large.diff" "$flash_mock/diff-12.txt"
  jq '.status="queued" | del(.batch, .lane, .chunks)' "$it12" > "$flash_state/items/$flash_key.json"
  : > "$flash_mock/comments.log"
  run_flash_gb submit > "$work/$name-submit.out" 2> "$work/$name-submit.err"
  flash_submit_rc=$?
  flash_item="$flash_state/items/$flash_key.json"
  flash_batch=""
  for f in "$flash_state"/batches/*.json; do
    [ -e "$f" ] && flash_batch="$f"
  done
  return "$flash_submit_rc"
}

setup_flash_case flash-success
check "flash success: large diff submits" "$?" "$(cat "$work/flash-success-submit.err")"
flash_chunks="$(jq -r .chunks "$flash_item")"
jq -e --arg k "$flash_key" --argjson n "$flash_chunks" '
  .batch.input_config.requests.requests as $r |
  ($r | length) == $n and $n >= 2 and all($r[]; .metadata.key | startswith($k + "__chunk"))
' "$flash_mock/submit-flash.json" >/dev/null
check "flash success: batch has two or more chunk keys" "$?"
jq -n --slurpfile s "$flash_mock/submit-flash.json" '
  {done:true,metadata:{state:"JOB_STATE_SUCCEEDED"},response:{inlinedResponses:{inlinedResponses:[
    $s[0].batch.input_config.requests.requests | to_entries[] |
    {metadata:{key:.value.metadata.key},response:{candidates:[{finishReason:"STOP",content:{parts:[{text:("chunk-" + ((.key + 1) | tostring) + "-marker")}]}}]}}
  ]}}}
' > "$flash_mock/batch-state.json"
run_flash_gb poll > "$work/flash-success-poll.out" 2> "$work/flash-success-poll.err"
expect_jq "flash success: poll marks batch done" "$(cat "$flash_batch")" ".status" "done"
run_flash_gb post > "$work/flash-success-post.out" 2> "$work/flash-success-post.err"
expect_jq "flash success: item is posted" "$(cat "$flash_item")" ".status" "posted"
expect_jq "flash success: batch is posted" "$(cat "$flash_batch")" ".status" "posted"
[ "$(wc -l < "$flash_mock/comments.log" | tr -d ' ')" = 1 ] && [ -f "$flash_mock/comment-12.md" ]
check "flash success: exactly one comment is posted" "$?"
expected_order=""
order_labels_ok=1
i=1
while [ "$i" -le "$flash_chunks" ]; do
  expected_order="${expected_order}chunk-$i-marker "
  grep -q "^Chunk $i of $flash_chunks:$" "$flash_mock/comment-12.md" || order_labels_ok=0
  i=$((i + 1))
done
actual_order="$(grep -o 'chunk-[0-9][0-9]*-marker' "$flash_mock/comment-12.md" | tr '\n' ' ')"
[ "$actual_order" = "$expected_order" ] && [ "$order_labels_ok" = 1 ]
check "flash success: every chunk text appears in numeric order" "$?" "want=$expected_order got=$actual_order"

setup_flash_case flash-partial
check "flash partial: large diff submits" "$?" "$(cat "$work/flash-partial-submit.err")"
partial_chunks="$(jq -r .chunks "$flash_item")"
jq -n --slurpfile s "$flash_mock/submit-flash.json" '
  {done:true,metadata:{state:"JOB_STATE_SUCCEEDED"},response:{inlinedResponses:{inlinedResponses:[
    $s[0].batch.input_config.requests.requests | to_entries[] |
    {metadata:{key:.value.metadata.key},response:{candidates:[{finishReason:(if .key == 1 then "MAX_TOKENS" else "STOP" end),content:{parts:[{text:("chunk-" + ((.key + 1) | tostring) + "-marker")}]}}]}}
  ]}}}
' > "$flash_mock/batch-state.json"
run_flash_gb poll > "$work/flash-partial-poll.out" 2> "$work/flash-partial-poll.err"
run_flash_gb post > "$work/flash-partial-post.out" 2> "$work/flash-partial-post.err"
expect_jq "flash partial: item fails without a clean chunk" "$(cat "$flash_item")" ".status" "failed"
expect_jq "flash partial: failure names the missing clean chunk" "$(cat "$flash_item")" ".reason" "no clean response for chunk 2 of $partial_chunks"
[ ! -s "$flash_mock/comments.log" ] && [ ! -e "$flash_mock/comment-12.md" ]
check "flash partial: no partial review is posted" "$?"

setup_flash_case flash-failed
check "flash failure: large diff submits" "$?" "$(cat "$work/flash-failed-submit.err")"
printf '{"done":true,"metadata":{"state":"JOB_STATE_FAILED"}}\n' > "$flash_mock/batch-state.json"
run_flash_gb poll > "$work/flash-failed-poll.out" 2> "$work/flash-failed-poll.err"
expect_jq "flash failure: poll marks batch failed" "$(cat "$flash_batch")" ".status" "failed"
expect_jq "flash failure: mapped item is failed" "$(cat "$flash_item")" ".status" "failed"
[ ! -s "$flash_mock/comments.log" ]
check "flash failure: no comment is posted" "$?"

# ==========================================================================
# 6. Advisory vs blocking result classification (classify-result)
# ==========================================================================

printf 'Finding (major): refactor loop for readability\n' > "$work/res-light.txt"
out="$(bash "$route_script" classify-result --tier light --ci-state green --result-file "$work/res-light.txt")"
expect_jq "classify-result: light tier major is advisory" "$out" ".disposition" "advisory"
expect_jq "classify-result: light tier major blocking=false" "$out" ".blocking" "false"

printf 'Finding (major): tests fail and syntax error on line 10\n' > "$work/res-contra.txt"
out="$(bash "$route_script" classify-result --tier full --ci-state green --security-sensitive 1 --result-file "$work/res-contra.txt")"
expect_jq "classify-result: major contradicting green CI is advisory" "$out" ".disposition" "advisory"
expect_jq "classify-result: contradicting green CI blocking=false" "$out" ".blocking" "false"

printf 'Finding (major): auth bypass vulnerability allows unauthenticated access\n' > "$work/res-sec.txt"
out="$(bash "$route_script" classify-result --tier full --ci-state green --security-sensitive 1 --result-file "$work/res-sec.txt")"
expect_jq "classify-result: full-tier security finding not contradicting CI is blocking" "$out" ".disposition" "blocking"
expect_jq "classify-result: full-tier security finding blocking=true" "$out" ".blocking" "true"

printf 'Findings: 0 blocker, 0 major, 0 minor, 0 nit.\nVerdict: PASS\n' > "$work/res-zero-summary.txt"
out="$(bash "$route_script" classify-result --tier full --ci-state green --security-sensitive 1 --result-file "$work/res-zero-summary.txt")"
expect_jq "classify-result: zero summary is advisory on a sensitive tier" "$out" ".disposition" "advisory"
expect_jq "classify-result: zero summary blocking=false" "$out" ".blocking" "false"

printf 'Findings: 0 blocker, 0 major, 0 minor, 0 nit.\nNo auth changes.\nVerdict: PASS\n' > "$work/res-zero-summary.txt"
out="$(bash "$route_script" classify-result --tier full --ci-state green --result-file "$work/res-zero-summary.txt")"
expect_jq "classify-result: security word without a finding stays advisory" "$out" ".disposition" "advisory"
expect_jq "classify-result: security word without a finding blocking=false" "$out" ".blocking" "false"

printf 'Findings: 1 blocker, 0 major, 0 minor, 0 nit.\nblocker - src/file.sh:3: unchecked boundary\nVerdict: FIX\n' > "$work/res-nonzero-blocker.txt"
out="$(bash "$route_script" classify-result --tier full --ci-state green --security-sensitive 1 --result-file "$work/res-nonzero-blocker.txt")"
expect_jq "classify-result: nonzero blocker summary is blocking" "$out" ".disposition" "blocking"
expect_jq "classify-result: nonzero blocker summary blocking=true" "$out" ".blocking" "true"

printf 'Findings: 0 blocker, 1 major, 0 minor, 0 nit.\nmajor - x: security issue\nVerdict: FIX\n' > "$work/res-nonzero-major.txt"
out="$(bash "$route_script" classify-result --tier full --ci-state green --security-sensitive 1 --result-file "$work/res-nonzero-major.txt")"
expect_jq "classify-result: nonzero major summary is blocking" "$out" ".disposition" "blocking"
expect_jq "classify-result: nonzero major summary blocking=true" "$out" ".blocking" "true"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
