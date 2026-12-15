#!/usr/bin/env bash
# Tests for scripts/dev-loop-gate.sh --check loop-intake.
# Local files only, no network.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
gate="$repo_root/scripts/dev-loop-gate.sh"
bash_bin="${BASH:-bash}"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/loop-intake.XXXXXX")"
err_file="$work_tmp/stderr"
: > "$err_file"

out=""
err=""
status=0

trap 'chmod -R u+rwx "$work_tmp" 2>/dev/null || true; rm -rf "$work_tmp"' EXIT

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

expect_no_out() {
  case "$out" in
    *"$2"*) bad "$1" "stdout should not contain: $2" ;;
    *) ok "$1" ;;
  esac
}

expect_err() {
  case "$err" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stderr missing: $2 (got: $err)" ;;
  esac
}

run_gate() {
  : > "$err_file"
  out="$(cd "$repo_root" && "$bash_bin" "$gate" "$@" 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
}

printf '== valid bodies ==\n'

valid_file="$work_tmp/valid.md"
cat > "$valid_file" <<'MD'
## Why

Production jobs stall when an Issue omits acceptance criteria.

## Done when

- Invalid Issue bodies exit 1 with a clear reason.
- Unit tests pass on macOS and Linux.
MD

run_gate --check loop-intake --issue-file "$valid_file"
expect_status "1: valid body exits 0" 0
expect_out "1: valid body prints PASS loop-intake" "PASS loop-intake"

alt_valid="$work_tmp/alt-valid.md"
cat > "$alt_valid" <<'MD'
## Why it must be solved

CI fails silently on missing files.

## Done when

* Missing files return exit 2.
MD

run_gate --check loop-intake --issue-file "$alt_valid"
expect_status "2: Why it must be solved + star bullet passes" 0
expect_out "2: alt valid prints PASS loop-intake" "PASS loop-intake"

lane_file="$work_tmp/with-lane.md"
cat > "$lane_file" <<'MD'
## Why

Unchecked Issue bodies waste quota on optional work.

## Done when

- Contract template exists.
- Mechanical check rejects missing sections.

## Recommended lane / model / agent

Use the default coding lane for this small shell change.
MD

run_gate --check loop-intake --issue-file "$lane_file"
expect_status "3: valid body with optional lane section passes" 0
expect_out "3: lane body prints PASS loop-intake" "PASS loop-intake"

crlf_file="$work_tmp/crlf.md"
printf '## Why\r\n\r\nMust fix broken parser.\r\n\r\n## Done when\r\n\r\n- Parser passes.\r\n' > "$crlf_file"

run_gate --check loop-intake --issue-file "$crlf_file"
expect_status "4: CRLF line endings pass" 0
expect_out "4: CRLF prints PASS loop-intake" "PASS loop-intake"

printf '== missing and empty sections ==\n'

no_why="$work_tmp/no-why.md"
cat > "$no_why" <<'MD'
## Done when

- Gate passes.
MD

run_gate --check loop-intake --issue-file "$no_why"
expect_status "5: missing-why exits 1 without --strict" 1
expect_out "5: missing-why finding" "FAIL missing-why:"
expect_no_out "5: missing-why does not also emit empty-why" "FAIL empty-why:"
expect_out "5: missing-why summary" "FAIL loop-intake: 1 finding(s)"

run_gate --strict --check loop-intake --issue-file "$no_why"
expect_status "5b: missing-why exits 1 with --strict" 1

empty_why="$work_tmp/empty-why.md"
cat > "$empty_why" <<'MD'
## Why


## Done when

- Gate passes.
MD

run_gate --check loop-intake --issue-file "$empty_why"
expect_status "6: empty-why exits 1" 1
expect_out "6: empty-why finding" "FAIL empty-why:"
expect_out "6: empty-why summary" "FAIL loop-intake: 1 finding(s)"

no_done="$work_tmp/no-done.md"
cat > "$no_done" <<'MD'
## Why

The release check blocks merges until fixed.
MD

run_gate --check loop-intake --issue-file "$no_done"
expect_status "7: missing-done-when exits 1" 1
expect_out "7: missing-done-when finding" "FAIL missing-done-when:"
expect_no_out "7: missing-done-when does not also emit empty-done-when" "FAIL empty-done-when:"
expect_out "7: missing-done-when summary" "FAIL loop-intake: 1 finding(s)"

empty_done_prose="$work_tmp/empty-done-prose.md"
cat > "$empty_done_prose" <<'MD'
## Why

The release check blocks merges until fixed.

## Done when

Everything looks good and passes.
MD

run_gate --check loop-intake --issue-file "$empty_done_prose"
expect_status "8a: prose-only Done when fails empty-done-when" 1
expect_out "8a: empty-done-when finding" "FAIL empty-done-when:"
expect_out "8a: empty-done-when summary" "FAIL loop-intake: 1 finding(s)"

empty_done_blank_bullets="$work_tmp/empty-done-blank-bullets.md"
cat > "$empty_done_blank_bullets" <<'MD'
## Why

The release check blocks merges until fixed.

## Done when

- 
*   
MD

run_gate --check loop-intake --issue-file "$empty_done_blank_bullets"
expect_status "8b: marker-only bullets fail empty-done-when" 1
expect_out "8b: empty-done-when finding" "FAIL empty-done-when:"

printf '== prescribes-how ==\n'

idx=0
while IFS= read -r heading; do
  [ -n "$heading" ] || continue
  idx=$((idx + 1))
  how_file="$work_tmp/how-$idx.md"
  cat > "$how_file" <<MD
## Why

Mandatory fix for broken check.

## Done when

- Check passes.

## $heading

Do step one then step two.
MD
  run_gate --check loop-intake --issue-file "$how_file"
  expect_status "9.$idx ($heading): prescribes-how exits 1" 1
  expect_out "9.$idx ($heading): reports prescribes-how" "FAIL prescribes-how:"
  expect_out "9.$idx ($heading): reports heading text" "$heading"
  expect_out "9.$idx ($heading): reports line number 9" "9"
  expect_out "9.$idx ($heading): summary count" "FAIL loop-intake: 1 finding(s)"
done <<'HEADINGS'
How
How to solve
How to implement
Steps
Implementation
Implementation plan
Approach
Proposed approach
Solution
Proposed solution
Plan
HEADINGS

multi_file="$work_tmp/multi.md"
cat > "$multi_file" <<'MD'
## Done when

No bullet here.

## How

Edit file A.
MD

run_gate --check loop-intake --issue-file "$multi_file"
expect_status "10: multiple findings exits 1" 1
expect_out "10: reports missing-why" "FAIL missing-why:"
expect_out "10: reports empty-done-when" "FAIL empty-done-when:"
expect_out "10: reports prescribes-how" "FAIL prescribes-how:"
expect_out "10: summary reports 3 findings" "FAIL loop-intake: 3 finding(s)"

printf '== fenced code blocks ==\n'

fence_file="$work_tmp/fenced.md"
cat > "$fence_file" <<'MD'
## Why

Example output includes a heading inside a code block.

```markdown
## How

Not a real heading.
```

~~~text
## Steps

Also ignored.
~~~

## Done when

- Fenced headings are ignored.
MD

run_gate --check loop-intake --issue-file "$fence_file"
expect_status "11: ## How inside fenced code blocks is ignored" 0
expect_out "11: fenced example passes" "PASS loop-intake"

printf '== case-insensitive headings ==\n'

case_ok="$work_tmp/case-ok.md"
cat > "$case_ok" <<'MD'
##   wHy   

Case and surrounding spaces are normalized.

##  DONE WHEN  

- Case-insensitive Done when passes.
MD

run_gate --check loop-intake --issue-file "$case_ok"
expect_status "12a: case-insensitive Why and Done when pass" 0
expect_out "12a: case-insensitive prints PASS loop-intake" "PASS loop-intake"

case_how="$work_tmp/case-how.md"
cat > "$case_how" <<'MD'
## WHY

Mandatory fix.

## Done When

- Works.

##   pRoPoSeD SoLuTiOn  

Write a script.
MD

run_gate --check loop-intake --issue-file "$case_how"
expect_status "12b: case-insensitive forbidden heading fails" 1
expect_out "12b: reports prescribes-how" "FAIL prescribes-how:"
expect_out "12b: reports original heading text" "pRoPoSeD SoLuTiOn"
expect_out "12b: reports line 9" "9"

printf '== usage errors ==\n'

run_gate --check loop-intake
expect_status "13a: missing --issue-file exits 2" 2
expect_err "13a: missing --issue-file prints error" "--issue-file"

run_gate --check loop-intake --issue-file=
expect_status "13b: empty --issue-file= exits 2" 2
expect_err "13b: empty --issue-file= prints error" "--issue-file"

run_gate --check loop-intake --issue-file "$work_tmp/does-not-exist.md"
expect_status "13c: nonexistent file exits 2" 2
expect_err "13c: nonexistent file prints error" "cannot read --issue-file"

run_gate --check loop-intake --issue-file "$work_tmp"
expect_status "13d: directory path exits 2" 2
expect_err "13d: directory path prints error" "cannot read --issue-file"

if [ "$(id -u)" -ne 0 ]; then
  unreadable="$work_tmp/unreadable.md"
  cp "$valid_file" "$unreadable"
  chmod 000 "$unreadable"
  run_gate --check loop-intake --issue-file "$unreadable"
  expect_status "13e: unreadable file exits 2" 2
  expect_err "13e: unreadable file prints error" "cannot read --issue-file"
  chmod 644 "$unreadable"
fi

run_gate --check line-cap --issue-file "$valid_file"
expect_status "13f: --issue-file with another check exits 2" 2
expect_err "13f: --issue-file with another check prints error" "needs --check loop-intake"

printf '== shipped template ==\n'

run_gate --check loop-intake --issue-file "$repo_root/templates/loop-intake/ISSUE.md"
expect_status "14: shipped templates/loop-intake/ISSUE.md passes" 0
expect_out "14: shipped template prints PASS loop-intake" "PASS loop-intake"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
