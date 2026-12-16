#!/usr/bin/env bash
# Tests for commit-scoped and range-scoped model-check diffs in
# scripts/gemini-batch.sh. Fake gh and curl on PATH, no network, no real
# provider call, no real repository. Bash 3.2 compatible.
# The checks pipe a condition into check() through $?, on purpose.
# shellcheck disable=SC2319,SC2181,SC2016,SC2034
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
gb_script="$repo_root/scripts/gemini-batch.sh"

pass=0
fail=0
work="$(mktemp -d "${TMPDIR:-/tmp}/test_gemini_batch_scope.XXXXXX")"
trap 'rm -rf "$work"' EXIT
fake_bin="$work/bin"
mkdir -p "$fake_bin"
KEY="test-key-not-real-0123456789"
NOW=1798000000
REPO_SLUG="yohei1126_agent-ops-kit"

ok() { pass=$((pass + 1)); printf 'PASS %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
check() { # NAME CONDITION-RC MSG
  if [ "$2" = 0 ]; then ok "$1"; else bad "$1" "${3:-condition failed}"; fi
}

# Fake gh. `api repos/<repo>/commits/<ref>` answers from
# $MOCK_DIR/commit-<ref>.json (metadata) or commit-<ref>.diff (diff media
# type); `api repos/<repo>/compare/<a>...<b>` answers from
# compare-<a>...<b>.json or .diff. A missing fixture is a 404 (exit 1).
cat > "$fake_bin/gh" <<'EOF'
#!/usr/bin/env bash
set -u
m="$MOCK_DIR"
printf '%s\n' "$*" >> "$m/gh.log"
repo=""
prev=""
diff_media=0
for a in "$@"; do
  case "$prev" in -R | --repo) repo="$a" ;; esac
  case "$a" in *application/vnd.github.diff* | *application/vnd.github.v3.diff*) diff_media=1 ;; esac
  prev="$a"
done
slug="$(printf '%s' "$repo" | tr '/' '_')"
case "${1:-} ${2:-}" in
  'repo view')
    if [ "${MOCK_PRIVATE:-0}" = 1 ]; then echo '{"isPrivate":true}'; else echo '{"isPrivate":false}'; fi ;;
  'pr list') cat "$m/prs-$slug.json" 2>/dev/null || echo '[]' ;;
  'pr diff') cat "$m/diff-$3.txt" 2>/dev/null || echo 'diff --git a/x b/x' ;;
  'pr view') cat "$m/view-$3.json" ;;
  'api '*)
    path=""
    for a in "$@"; do case "$a" in repos/*) path="$a" ;; esac; done
    case "$path" in
      */commits/*)
        ref="${path##*/commits/}"
        if [ "$diff_media" = 1 ]; then f="$m/commit-$ref.diff"; else f="$m/commit-$ref.json"; fi ;;
      */compare/*)
        ref="${path##*/compare/}"
        if [ "$diff_media" = 1 ]; then f="$m/compare-$ref.diff"; else f="$m/compare-$ref.json"; fi ;;
      *) cat "$m/advisories.json" 2>/dev/null || echo '[]'; exit 0 ;;
    esac
    [ -f "$f" ] || { echo '{"message":"Not Found"}' >&2; exit 1; }
    cat "$f" ;;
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
    n=$(($(wc -l < "$m/curl.log")))
    cp "$body" "$m/submit-$n.json"; cp "$body" "$m/submit-last.json"
    echo '{"name":"batches/abc"}' > "$outf" ;;
  *) echo '{}' > "$outf"; code=404 ;;
esac
printf '%s' "$code"
EOF
chmod +x "$fake_bin/gh" "$fake_bin/curl"

new_case() {
  rm -rf "$work/case"; mkdir -p "$work/case/mock" "$work/case/state"
  MOCK_DIR="$work/case/mock"; STATE="$work/case/state"
  export MOCK_DIR
  : > "$MOCK_DIR/gh.log"; : > "$MOCK_DIR/curl.log"
  echo '{"models":[{"name":"models/gemini-4-argon","supportedGenerationMethods":["batchGenerateContent"]},{"name":"models/gemini-3.8-flash","supportedGenerationMethods":["batchGenerateContent"]}]}' > "$MOCK_DIR/models.json"
}
budget_fixture="$work/budget-fixture.txt"
cat > "$budget_fixture" <<'EOF_BUDGET'
# fixture caps for this test
month_batches=50
month_requests=100
month_check_requests=50
month_in_tokens=3000000
month_out_tokens=700000
month_cost_microusd=5000000
EOF_BUDGET
gb() {
  GEMINI_API_KEY="$KEY" GEMINI_BATCH_NOW="$NOW" GEMINI_BATCH_BUDGET_FILE="$budget_fixture" PATH="$fake_bin:$PATH" \
    bash "$gb_script" --state "$STATE" "$@" > "$work/out" 2> "$work/err"
  rc=$?
  out="$(cat "$work/out")"; err="$(cat "$work/err")"
}
posts() { grep -c POST "$MOCK_DIR/curl.log" 2>/dev/null || true; }
count_status() {
  local n=0 f
  for f in "$STATE"/items/*.json; do [ -e "$f" ] && [ "$(jq -r .status "$f")" = "$1" ] && n=$((n + 1)); done
  echo "$n"
}
item_file() { local f; for f in "$STATE"/items/*.json; do printf '%s' "$f"; return 0; done; }
sent_text() { jq -r '[.batch.input_config.requests.requests[].request.contents[].parts[].text] | join("\n")' "$MOCK_DIR/submit-last.json" 2>/dev/null; }

HEAD1="1111111aaaa0000000000000000000000000aaaa"
C_A="aaaaaaa1111111111111111111111111111aaaa"
C_B="bbbbbbb2222222222222222222222222222bbbb"
C_OTHER="ccccccc3333333333333333333333333333cccc"
mk_pr() { # one owner draft, PR 1, with a full-PR diff holding all markers
  printf '[{"number":1,"isDraft":true,"headRefOid":"%s","author":{"login":"yohei1126"},"isCrossRepository":false}]\n' "$HEAD1" > "$MOCK_DIR/prs-$REPO_SLUG.json"
  printf '{"headRefOid":"%s","isDraft":true,"state":"OPEN","author":{"login":"yohei1126"},"isCrossRepository":false,"comments":[]}\n' "$HEAD1" > "$MOCK_DIR/view-1.json"
  printf 'diff --git a/full b/full\n+FULL_PR_MARKER\n+COMMIT_A_MARKER\n' > "$MOCK_DIR/diff-1.txt"
  printf '{"sha":"%s","parents":[{"sha":"%s"}]}\n' "$C_A" "$C_B" > "$MOCK_DIR/commit-$C_A.json"
  printf 'diff --git a/a b/a\n+COMMIT_A_MARKER\n' > "$MOCK_DIR/commit-$C_A.diff"
  printf '{"sha":"%s","parents":[{"sha":"%s"}]}\n' "$C_B" "$HEAD1" > "$MOCK_DIR/commit-$C_B.json"
  printf '{"status":"ahead","commits":[{"sha":"%s"}]}\n' "$C_A" > "$MOCK_DIR/compare-$C_B...$C_A.json"
  printf 'diff --git a/a b/a\n+RANGE_MARKER\n' > "$MOCK_DIR/compare-$C_B...$C_A.diff"
  # C_OTHER exists nowhere in this repo: every lookup of it is a 404.
}
set_item() { # jq filter applied to the queued item
  local f; f="$(item_file)"
  jq "$1" "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}

# --- an item with no commit or range behaves as before --------------------------
new_case; mk_pr
gb scan; gb submit --threshold 1
[ "$(posts)" = 1 ] && [ "$(count_status submitted)" = 1 ]; check "plain item: submitted" "$?"
sent_text | grep -q FULL_PR_MARKER; check "plain item: full PR diff is sent" "$?"
grep -q '^pr diff 1 ' "$MOCK_DIR/gh.log"; check "plain item: diff comes from gh pr diff" "$?"

# --- a commit-scoped item uses only that commit's diff ---------------------------
new_case; mk_pr
gb scan; set_item ".commit=\"$C_A\""
gb submit --threshold 1
[ "$(posts)" = 1 ] && [ "$(count_status submitted)" = 1 ]; check "commit item: submitted" "$?"
sent_text | grep -q COMMIT_A_MARKER; check "commit item: the commit diff is sent" "$?"
sent_text | grep -q FULL_PR_MARKER; [ "$?" != 0 ]; check "commit item: the full PR diff is not sent" "$?"
grep -q '^pr diff' "$MOCK_DIR/gh.log"; [ "$?" != 0 ]; check "commit item: gh pr diff is not called" "$?"

# an abbreviated commit SHA is accepted and resolved in the PR's repo
new_case; mk_pr
cp "$MOCK_DIR/commit-$C_A.json" "$MOCK_DIR/commit-aaaaaaa.json"
cp "$MOCK_DIR/commit-$C_A.diff" "$MOCK_DIR/commit-aaaaaaa.diff"
gb scan; set_item '.commit="aaaaaaa"'
gb submit --threshold 1
sent_text | grep -q COMMIT_A_MARKER && ! sent_text | grep -q FULL_PR_MARKER; check "commit item: abbreviated SHA uses the commit diff" "$?"

# --- a range item works -----------------------------------------------------------
new_case; mk_pr
gb scan; set_item ".range=\"$C_B..$C_A\""
gb submit --threshold 1
[ "$(posts)" = 1 ] && [ "$(count_status submitted)" = 1 ]; check "range item: submitted" "$?"
sent_text | grep -q RANGE_MARKER; check "range item: the range diff is sent" "$?"
sent_text | grep -q FULL_PR_MARKER; [ "$?" != 0 ]; check "range item: the full PR diff is not sent" "$?"

# --- invalid values are rejected ---------------------------------------------------
reject_case() { # NAME JQ-FILTER
  new_case; mk_pr
  gb scan; set_item "$2"
  gb submit --threshold 1
  [ "$(posts)" = 0 ] && [ "$(count_status failed)" = 1 ] && [ "$(count_status submitted)" = 0 ]; check "$1: refused, nothing sent" "$?" "rc=$rc status=$(jq -c '{status,reason}' "$(item_file)") posts=$(posts)"
  grep -q '^pr diff' "$MOCK_DIR/gh.log"; [ "$?" != 0 ]; check "$1: no fallback to the full PR diff" "$?"
}
reject_case "non-hex commit" '.commit="zzzzzzz"'
reject_case "short commit" '.commit="abc"'
reject_case "shell syntax in commit" ".commit=\"$C_A;touch $work/pwned\""
reject_case "command substitution in commit" '.commit="$(touch pwned)"'
reject_case "three-dot range" ".range=\"$C_B...$C_A\""
reject_case "range missing head" ".range=\"$C_B..\""
reject_case "range with a ref name" '.range="main..HEAD"'
reject_case "range with shell syntax" ".range=\"$C_B..$C_A && touch $work/pwned\""
reject_case "commit and range together" ".commit=\"$C_A\" | .range=\"$C_B..$C_A\""
reject_case "non-string commit" '.commit=1234567'
reject_case "commit not in the PR repo" ".commit=\"$C_OTHER\""
reject_case "range end not in the PR repo" ".range=\"$C_B..$C_OTHER\""
[ ! -e "$work/pwned" ]; check "shell syntax never executed" "$?"

# --- the secret scan still blocks a commit diff with a secret pattern --------------
fake_gh_prefix="ghp_"
fake_gh_body="abcdefghijklmnopqrstuvwxyz0123"
new_case; mk_pr
printf 'diff --git a/a b/a\n+TOKEN=%s%s\n' "$fake_gh_prefix" "$fake_gh_body" > "$MOCK_DIR/commit-$C_A.diff"
gb scan; set_item ".commit=\"$C_A\""
gb submit --threshold 1
[ "$(posts)" = 0 ] && [ "$(count_status failed)" = 1 ]; check "commit diff with a secret pattern: refused" "$?"
[ "$(jq -r .reason "$(item_file)")" = "secret pattern in input" ]; check "commit diff with a secret pattern: same reason as before" "$?"

new_case; mk_pr
printf 'diff --git a/a b/a\n+TOKEN=%s%s\n' "$fake_gh_prefix" "$fake_gh_body" > "$MOCK_DIR/compare-$C_B...$C_A.diff"
gb scan; set_item ".range=\"$C_B..$C_A\""
gb submit --threshold 1
[ "$(posts)" = 0 ] && [ "$(count_status failed)" = 1 ]; check "range diff with a secret pattern: refused" "$?"

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
