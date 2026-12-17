#!/usr/bin/env bash
# Tests for scripts/test-receipt.sh and scripts/dev-loop-gate.sh --check fresh-receipt.
# Local temp git repos only, no network.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
gate="$repo_root/scripts/dev-loop-gate.sh"
recorder="$repo_root/scripts/test-receipt.sh"
bash_bin="${BASH:-bash}"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/fresh-receipt.XXXXXX")"
err_file="$work_tmp/stderr"
: > "$err_file"

out=""
err=""
status=0

trap 'chmod -R u+rwx "$work_tmp" 2>/dev/null || true; rm -rf "$work_tmp"' EXIT

unset TEST_RECEIPT_FILE DEV_LOOP_EXPECT_HEAD

ok() {
  pass=$((pass + 1))
  printf 'PASS %s\n' "$1"
}

bad() {
  fail=$((fail + 1))
  printf 'FAIL %s: %s\n' "$1" "$2"
}

expect_status() {
  if [ "$status" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "expected exit $2, got $status; stdout: $out; stderr: $err"
  fi
}

expect_out() {
  case "$out" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stdout missing: $2 (got: $out)" ;;
  esac
}

expect_err() {
  case "$err" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stderr missing: $2 (got: $err)" ;;
  esac
}

run_cmd() {
  : > "$err_file"
  out="$("$@" 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
}

make_repo() {
  local dir
  dir="$(mktemp -d "$work_tmp/repo.XXXXXX")/work"
  mkdir -p "$dir/sub"
  git -C "$dir" init -q
  git -C "$dir" config user.name "Test Author"
  git -C "$dir" config user.email "test@example.invalid"
  printf 'v1\n' > "$dir/file.txt"
  git -C "$dir" add file.txt
  git -C "$dir" commit -q -m "initial"
  (cd "$dir" && pwd -P)
}

body_claim="$work_tmp/body-claim.md"
cat > "$body_claim" <<'MD'
Closes #256

## Summary
- Implemented fresh receipt check.
- All tests passed locally.
MD

body_no_claim="$work_tmp/body-no-claim.md"
cat > "$body_no_claim" <<'MD'
Closes #256

## Summary
- Updated workflow config only.
MD

body_negated="$work_tmp/body-negated.md"
cat > "$body_negated" <<'MD'
Closes #256

## Summary
- Local tests were not run yet; tests did not pass before this change.
- 0 passed so far.
MD

printf '== 1. fresh passing run ==\n'
repo1="$(make_repo)"
head1="$(git -C "$repo1" rev-parse HEAD)"
(cd "$repo1" && "$bash_bin" "$recorder" -- true)
status=$?
expect_status "1a: test-receipt.sh exits 0 on passing cmd" 0

run_cmd "$bash_bin" "$gate" --check fresh-receipt --repo "$repo1" --body-file "$body_claim"
expect_status "1b: fresh receipt passes" 0
expect_out "1c: output reports [pass]" "PASS fresh-receipt [pass]"
expect_out "1d: output includes head sha" "$head1"

printf '== 2. stale SHA (new commit after test run) ==\n'
printf 'v2\n' > "$repo1/file.txt"
git -C "$repo1" add file.txt
git -C "$repo1" commit -q -m "second"
head2="$(git -C "$repo1" rev-parse HEAD)"

run_cmd "$bash_bin" "$gate" --check fresh-receipt --repo "$repo1" --body-file "$body_claim"
expect_status "2a: stale SHA fails with exit 1" 1
expect_out "2b: output reports [stale]" "FAIL fresh-receipt [stale]"
expect_out "2c: output names stale-sha" "stale-sha"
expect_out "2d: output names new head" "$head2"

# Recording a new run on head2 makes it pass again.
(cd "$repo1" && "$bash_bin" "$recorder" -- true)
run_cmd "$bash_bin" "$gate" --check fresh-receipt --repo "$repo1" --body-file "$body_claim"
expect_status "2e: re-running after commit passes" 0
expect_out "2f: re-run output reports [pass]" "PASS fresh-receipt [pass]"

printf '== 3. wrong cwd ==\n'
repo2="$(make_repo)"
# Run from subdirectory instead of repo root.
(cd "$repo2/sub" && "$bash_bin" "$recorder" --repo "$repo2" -- true)
status=$?
expect_status "3a: test-receipt.sh from subdir exits 0" 0

run_cmd "$bash_bin" "$gate" --check fresh-receipt --repo "$repo2" --body-file "$body_claim"
expect_status "3b: wrong cwd fails with exit 1" 1
expect_out "3c: output reports [stale]" "FAIL fresh-receipt [stale]"
expect_out "3d: output names wrong-cwd" "wrong-cwd"

# Passing --cwd matching the subdir passes.
run_cmd "$bash_bin" "$gate" --check fresh-receipt --repo "$repo2" --cwd "$repo2/sub" --body-file "$body_claim"
expect_status "3e: matching --cwd passes" 0
expect_out "3f: matching --cwd reports [pass]" "PASS fresh-receipt [pass]"

printf '== 4. missing receipt ==\n'
repo3="$(make_repo)"
run_cmd "$bash_bin" "$gate" --check fresh-receipt --repo "$repo3" --body-file "$body_claim"
expect_status "4a: missing receipt fails with exit 1" 1
expect_out "4b: output reports [missing]" "FAIL fresh-receipt [missing]"

printf '== 5. only failing runs recorded ==\n'
(cd "$repo3" && "$bash_bin" "$recorder" -- false)
status=$?
expect_status "5a: test-receipt.sh propagates non-zero exit" 1

run_cmd "$bash_bin" "$gate" --check fresh-receipt --repo "$repo3" --body-file "$body_claim"
expect_status "5b: failing run does not satisfy claim" 1
expect_out "5c: output reports [missing]" "FAIL fresh-receipt [missing]"

printf '== 6. stale timestamp (run before commit epoch) ==\n'
repo4="$(make_repo)"
head4="$(git -C "$repo4" rev-parse HEAD)"
commit_epoch4="$(git -C "$repo4" show -s --format=%ct "$head4")"
old_epoch=$((commit_epoch4 - 3600))
custom_receipt="$work_tmp/backdated.jsonl"
jq -cn --arg sha "$head4" --arg cwd "$repo4" --argjson epoch "$old_epoch" \
  '{sha: $sha, cwd: $cwd, timestamp: "2020-01-01T00:00:00Z", timestamp_epoch: $epoch, exit_code: 0, status: "pass", command: "true"}' \
  > "$custom_receipt"

run_cmd "$bash_bin" "$gate" --check fresh-receipt --repo "$repo4" --receipt-file "$custom_receipt" --body-file "$body_claim"
expect_status "6a: backdated receipt fails with exit 1" 1
expect_out "6b: output reports [stale]" "FAIL fresh-receipt [stale]"
expect_out "6c: output names stale-timestamp" "stale-timestamp"

printf '== 7. no claim and negated claims ==\n'
run_cmd "$bash_bin" "$gate" --check fresh-receipt --repo "$repo4" --body-file "$body_no_claim"
expect_status "7a: body without test-pass claim passes" 0
expect_out "7b: prints no test-pass claim" "no test-pass claim"

run_cmd "$bash_bin" "$gate" --check fresh-receipt --repo "$repo4" --body-file "$body_negated"
expect_status "7c: negated claim passes without receipt" 0
expect_out "7d: negated claim prints no test-pass claim" "no test-pass claim"

printf '== 8. usage and option boundaries ==\n'
run_cmd "$bash_bin" "$gate" --check fresh-receipt --help
expect_status "8a: --check fresh-receipt --help exits 0" 0
expect_out "8b: help mentions --receipt-file" "--receipt-file"

run_cmd "$bash_bin" "$gate" --check fresh-receipt --repo "$repo4"
expect_status "8c: missing --body-file exits 2" 2
expect_err "8d: stderr mentions --body-file" "--body-file"

run_cmd "$bash_bin" "$gate" --check line-cap --repo "$repo4" --receipt-file "$custom_receipt"
expect_status "8e: --receipt-file with wrong check exits 2" 2
expect_err "8f: stderr mentions --check fresh-receipt" "--check fresh-receipt"

run_cmd "$bash_bin" "$gate" --check line-cap --repo "$repo4" --cwd "$repo4"
expect_status "8g: --cwd with wrong check exits 2" 2

run_cmd "$bash_bin" "$recorder"
expect_status "8h: test-receipt.sh without command exits 2" 2

printf 'fresh-receipt tests: %s passed, %s failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
