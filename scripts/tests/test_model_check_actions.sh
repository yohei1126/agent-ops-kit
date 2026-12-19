#!/usr/bin/env bash
# Tests for scripts/model-check-actions.sh and the reusable model-check workflow.
# Uses a fake gh on PATH and fake lanes. No network and no real repository.
set -u
unset EVENT_STREAM_EMIT EVENT_STREAM_SINK MODEL_CHECK_KIMI_CMD MODEL_CHECK_FLASH_CMD

root="$(cd "$(dirname "$0")/../.." && pwd)"
mc="$root/scripts/model-check-actions.sh"

pass=0
fail=0
work="$(mktemp -d "${TMPDIR:-/tmp}/test_model_check_actions.XXXXXX")"
trap 'rm -rf "$work"' EXIT

ok() { pass=$((pass + 1)); printf 'PASS %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
expect_eq() {
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want=$3 got=$2"; fi
}

bin="$work/bin"
mkdir -p "$bin"
state="$work/state"
mkdir -p "$state"

# Fake gh: PR state lives in $FAKE_STATE. Comments are a JSON array in
# comments.json. Every posted body is appended to posted/ and recorded in
# comments.json as a comment by the owner. argv is logged.
cat > "$bin/gh" <<'FAKE'
#!/usr/bin/env bash
set -u
s="$FAKE_STATE"
printf '%s\n' "$*" >> "$s/argv"
case "${1:-} ${2:-}" in
  'pr view')
    jq -cn --slurpfile c "$s/comments.json" \
      --arg h "$(cat "$s/head")" --argjson d "$(cat "$s/draft")" --arg st "$(cat "$s/state")" \
      --arg a "$(cat "$s/author")" --argjson x "$(cat "$s/cross")" \
      '{headRefOid:$h,isDraft:$d,state:$st,author:{login:$a},isCrossRepository:$x,comments:$c[0]}'
    ;;
  'pr diff')
    cat "$s/diff"
    ;;
  'pr comment')
    body=""
    prev=""
    for a in "$@"; do
      if [ "$prev" = "--body-file" ]; then body="$a"; fi
      prev="$a"
    done
    n="$(find "$s/posted" -type f | wc -l | tr -d " ")"
    cp "$body" "$s/posted/$n.md"
    jq --rawfile b "$body" --arg a "$(cat "$s/comment_author")" \
      '. + [{body:$b,author:{login:$a}}]' "$s/comments.json" > "$s/comments.tmp" &&
      mv "$s/comments.tmp" "$s/comments.json"
    printf 'https://example.invalid/comment/%s\n' "$n"
    ;;
  *)
    printf 'fake gh: unexpected: %s\n' "$*" >&2
    exit 1
    ;;
esac
FAKE
chmod +x "$bin/gh"
export PATH="$bin:$PATH"
export FAKE_STATE="$state"

sha_a="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
sha_b="bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

reset_state() {
  rm -rf "$state"
  mkdir -p "$state/posted"
  printf '%s\n' "$sha_a" > "$state/head"
  printf 'true\n' > "$state/draft"
  printf 'OPEN\n' > "$state/state"
  printf 'yohei1126\n' > "$state/author"
  printf 'yohei1126\n' > "$state/comment_author"
  printf 'false\n' > "$state/cross"
  printf '[]\n' > "$state/comments.json"
  : > "$state/argv"
  cat > "$state/diff" <<'DIFF'
diff --git a/src/app.sh b/src/app.sh
--- a/src/app.sh
+++ b/src/app.sh
@@ -1,2 +1,3 @@
 #!/usr/bin/env bash
 echo start
+echo added line
DIFF
}

posted_count() { find "$state/posted" -type f | wc -l | tr -d ' '; }
posted_n() { find "$FAKE_STATE/posted" -type f | wc -l | tr -d ' '; }

# Fake lanes.
# shellcheck disable=SC2016
kimi_ok='printf "Findings: 0 blocker, 0 major, 0 minor, 0 nit\nVerdict: PASS\n" > "$MODEL_CHECK_OUT"'
# shellcheck disable=SC2016
flash_ok='printf "Findings: 0 blocker, 0 major, 1 minor, 0 nit\nminor: flash lane\nVerdict: PASS\n" > "$MODEL_CHECK_OUT"'
kimi_len='echo finish_reason=length >&2; exit 65'
kimi_major="printf 'Findings: 0 blocker, 1 major, 0 minor, 0 nit.\nmajor - keys.sh:3: loop bound is off by one\nVerdict: FIX\n' > \"\$MODEL_CHECK_OUT\""
kimi_calls="$work/kimi.calls"

run_n=0
run_mc() {
  run_n=$((run_n + 1))
  out="$(bash "$mc" --repo yohei1126/agent-ops-kit --pr 7 --run "$work/run.$run_n" "$@" 2>"$work/err")"
  rc=$?
}
status_of() { printf '%s' "$out" | jq -r .status 2>/dev/null || printf 'NO_JSON'; }

# 1. First run on a new head posts exactly one comment.
reset_state
MODEL_CHECK_KIMI_CMD="$kimi_ok" run_mc
expect_eq "first run posts" "$(status_of)" posted
expect_eq "first run exit 0" "$rc" 0
expect_eq "first run posts one comment" "$(posted_count)" 1
if grep -q "^model-check-head: $sha_a$" "$state/posted/0.md" && head -n 1 "$state/posted/0.md" | grep -q '^Model: '; then
  ok "comment carries Model line and head marker"
else
  bad "comment carries Model line and head marker" "$(cat "$state/posted/0.md" 2>/dev/null)"
fi
if grep -q '^Model: Fireworks Kimi$' "$state/posted/0.md"; then ok "fireworks lane named on Model line"; else bad "fireworks lane named" "$(head -n1 "$state/posted/0.md")"; fi

# 2. Second run on the same SHA posts no duplicate.
MODEL_CHECK_KIMI_CMD="$kimi_ok" run_mc
expect_eq "second run same SHA skipped" "$(status_of)" skipped
expect_eq "second run same SHA exit 0" "$rc" 0
expect_eq "second run same SHA posts nothing" "$(posted_count)" 1

# 3. A new head SHA gets its own comment.
printf '%s\n' "$sha_b" > "$state/head"
MODEL_CHECK_KIMI_CMD="$kimi_ok" run_mc
expect_eq "new head posts" "$(status_of)" posted
expect_eq "new head total two comments" "$(posted_count)" 2

# 4. A rerun in the same run folder does not post twice either.
reset_state
out="$(MODEL_CHECK_KIMI_CMD="$kimi_ok" bash "$mc" --repo yohei1126/agent-ops-kit --pr 7 --run "$work/same" 2>/dev/null)"; rc=$?
printf '[]\n' > "$state/comments.json"
out="$(MODEL_CHECK_KIMI_CMD="$kimi_ok" bash "$mc" --repo yohei1126/agent-ops-kit --pr 7 --run "$work/same" 2>"$work/err")"; rc=$?
expect_eq "same run folder refuses a second post" "$rc" 1
expect_eq "same run folder posted once" "$(posted_count)" 1

# 5. A gemini-batch-head marker from the batch poster counts as posted.
reset_state
jq -n --arg b "Model: Gemini
gemini-batch-head: $sha_a
Verdict: PASS" '[{body:$b,author:{login:"yohei1126"}}]' > "$state/comments.json"
MODEL_CHECK_KIMI_CMD="$kimi_ok" run_mc
expect_eq "gemini batch marker for head skipped" "$(status_of)" skipped
expect_eq "gemini batch marker posts nothing" "$(posted_count)" 0

# 6. A marker written by an unrelated author does not suppress the check.
reset_state
jq -n --arg b "model-check-head: $sha_a" '[{body:$b,author:{login:"someone-else"}}]' > "$state/comments.json"
MODEL_CHECK_KIMI_CMD="$kimi_ok" run_mc
expect_eq "foreign marker ignored" "$(status_of)" posted

# 7. Dry run posts nothing, even with a lane result.
reset_state
MODEL_CHECK_KIMI_CMD="$kimi_ok" run_mc --dry-run
expect_eq "dry run would post" "$(status_of)" would-post
expect_eq "dry run posts nothing" "$(posted_count)" 0
if [ -f "$work/run.$run_n/COMMENT.md" ]; then ok "dry run builds COMMENT.md"; else bad "dry run builds COMMENT.md" "missing"; fi

# 8. Dry run without lanes calls no model and posts nothing.
reset_state
run_mc --dry-run
expect_eq "dry run without lane" "$(status_of)" would-post
expect_eq "dry run without lane posts nothing" "$(posted_count)" 0
if [ -f "$work/run.$run_n/COMMENT.md" ]; then
  ok "dry run without lane builds COMMENT.md"
else
  bad "dry run without lane builds COMMENT.md" "missing"
fi
if grep -q "^model-check-head: $sha_a$" "$work/run.$run_n/COMMENT.md"; then
  ok "dry run without lane comment carries head marker"
else
  bad "dry run without lane comment carries head marker" "missing"
fi

# 9. Gemini Batch result file uses the same COMMENT.md and posting path.
reset_state
printf 'Model: Gemini 4 Argon (gemini) (Gemini API)\ngemini-batch-head: %s\nFindings: 0 blocker, 0 major, 0 minor, 0 nit\nSee https://example.invalid/x and a at sign\nVerdict: PASS\n' "$sha_a" > "$work/gb.md"
run_mc --result-file "$work/gb.md"
expect_eq "gemini batch result posts" "$(status_of)" posted
expect_eq "gemini batch result one comment" "$(posted_count)" 1
if head -n 1 "$state/posted/0.md" | grep -q '^Model: Gemini 4 Argon' &&
  [ "$(grep -c '^Model: ' "$state/posted/0.md")" = 1 ] &&
  [ "$(grep -c 'gemini-batch-head' "$state/posted/0.md")" = 0 ] &&
  grep -q "^model-check-head: $sha_a$" "$state/posted/0.md" &&
  ! grep -q '://' "$state/posted/0.md"; then
  ok "gemini batch result normalized into COMMENT.md"
else
  bad "gemini batch result normalized" "$(cat "$state/posted/0.md")"
fi
MODEL_CHECK_KIMI_CMD="$kimi_ok" run_mc
expect_eq "fireworks run after batch result posts no duplicate" "$(posted_count)" 1

# 10. Not an open owner draft: nothing posted.
reset_state
printf 'false\n' > "$state/draft"
MODEL_CHECK_KIMI_CMD="$kimi_ok" run_mc
expect_eq "non-draft skipped" "$(status_of)" skipped
expect_eq "non-draft posts nothing" "$(posted_count)" 0
reset_state
printf 'someone-else\n' > "$state/author"
MODEL_CHECK_KIMI_CMD="$kimi_ok" run_mc
expect_eq "non-owner author skipped" "$(status_of)" skipped
reset_state
printf 'true\n' > "$state/cross"
MODEL_CHECK_KIMI_CMD="$kimi_ok" run_mc
expect_eq "fork PR skipped" "$(status_of)" skipped
expect_eq "fork PR posts nothing" "$(posted_count)" 0

# 11. Tier skip (docs only) posts nothing.
reset_state
cat > "$state/diff" <<'DIFF'
diff --git a/docs/guide.md b/docs/guide.md
--- a/docs/guide.md
+++ b/docs/guide.md
@@ -1,2 +1,3 @@
 # Guide
 Intro
+More documentation text.
DIFF
MODEL_CHECK_KIMI_CMD="$kimi_ok" run_mc
expect_eq "tier skip skipped" "$(status_of)" skipped
expect_eq "tier skip posts nothing" "$(posted_count)" 0

# 12. finish_reason=length on kimi moves to the flash lane without retry.
reset_state
: > "$kimi_calls"
MODEL_CHECK_KIMI_CMD="echo call >> '$kimi_calls'; $kimi_len" MODEL_CHECK_FLASH_CMD="$flash_ok" run_mc
expect_eq "length falls back to flash" "$(status_of)" posted
expect_eq "kimi called once" "$(wc -l < "$kimi_calls" | tr -d ' ')" 1
if grep -q 'flash lane' "$state/posted/0.md"; then ok "flash result posted"; else bad "flash result posted" "$(cat "$state/posted/0.md")"; fi

# 13. Lane failure posts nothing.
reset_state
MODEL_CHECK_KIMI_CMD='exit 1' run_mc
expect_eq "lane failure exit 1" "$rc" 1
expect_eq "lane failure posts nothing" "$(posted_count)" 0

# 14. Secret in added lines refuses before any lane.
reset_state
printf '+token = "ghp_%s"\n' "ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789" >> "$state/diff"
MODEL_CHECK_KIMI_CMD="$kimi_ok" run_mc
expect_eq "secret in diff exit 1" "$rc" 1
expect_eq "secret in diff posts nothing" "$(posted_count)" 0

reset_state
sed 's#src/app.sh#src/crypto/keys.sh#g' "$state/diff" > "$state/diff.next"
mv "$state/diff.next" "$state/diff"
MODEL_CHECK_KIMI_CMD="$kimi_major" run_mc --ci-state green
expect_eq "sensitive diff with major finding posts" "$(status_of)" posted
expect_eq "sensitive diff with major finding posts once" "$(posted_count)" 1
if grep -q 'Disposition: blocking' "$state/posted/0.md"; then
  ok "JSON security boolean makes a real major finding blocking"
else
  bad "JSON security boolean makes a real major finding blocking" "$(cat "$state/posted/0.md" 2>/dev/null)"
fi

reset_state
sed 's#src/app.sh#src/crypto/keys.sh#g' "$state/diff" > "$state/diff.next"
mv "$state/diff.next" "$state/diff"
MODEL_CHECK_KIMI_CMD="$kimi_ok" run_mc --ci-state green
expect_eq "sensitive diff with clean result posts" "$(status_of)" posted
expect_eq "sensitive diff with clean result posts once" "$(posted_count)" 1
if grep -q 'Disposition: advisory' "$state/posted/0.md"; then
  ok "zero-count clean summary stays advisory on a sensitive diff"
else
  bad "zero-count clean summary stays advisory on a sensitive diff" "$(cat "$state/posted/0.md" 2>/dev/null)"
fi

# 15. The script never approves, merges, labels, edits or deletes.
if grep -Eq 'pr (review|merge|edit|ready)|--add-label|--remove-label|api .*(DELETE|PATCH)|DELETE|PATCH' "$mc"; then
  bad "no approve merge label or edit commands" "found"
else
  ok "no approve merge label or edit commands"
fi
if grep -Eq 'pr (review|merge|edit|ready)|DELETE|PATCH|label' "$state/argv"; then
  bad "fake gh saw only view diff comment" "$(cat "$state/argv")"
else
  ok "fake gh saw only view diff comment"
fi

# 16. Usage errors.
bash "$mc" --repo bad --pr 1 --run "$work/u" >/dev/null 2>&1
expect_eq "bad repo usage error" "$?" 2
bash "$mc" --repo yohei1126/agent-ops-kit --pr x --run "$work/u" >/dev/null 2>&1
expect_eq "bad pr usage error" "$?" 2

# 17. Workflow structure: callable only, read-only default permissions,
# no write, label, merge, approve, or draft-state change.
wf="$root/.github/workflows/model-check.yml"
if grep -q '^  workflow_call:' "$wf" && ! grep -Eq '^  (pull_request|pull_request_target|push|schedule|workflow_dispatch):' "$wf"; then
  ok "workflow is callable only"
else
  bad "workflow is callable only" "trigger"
fi
if ! grep -Eq ': *write' "$wf"; then ok "workflow requests no write permission"; else bad "workflow requests no write permission" "write found"; fi
if grep -Eq 'pull_request_review|gh pr (merge|review|edit|ready)|--add-label|--remove-label' "$wf"; then
  bad "workflow has no approve merge label" "found"
else
  ok "workflow has no approve merge label"
fi
if ! grep -Rql 'model-check.yml' "$root/.github/workflows" --exclude=model-check.yml --exclude=model-check-ci.yml; then
  ok "no workflow in this repository calls the reusable workflow"
else
  bad "no caller" "caller found"
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
