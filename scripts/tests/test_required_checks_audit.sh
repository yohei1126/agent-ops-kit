#!/usr/bin/env bash
# Tests for scripts/required-checks-audit.sh.
# Uses a fake gh on PATH. No network and no real repository.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
check="$repo_root/scripts/required-checks-audit.sh"
fixtures="$repo_root/scripts/tests/fixtures/required-checks-audit"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/test_required_checks_audit.XXXXXX")"
home_tmp="$work_tmp/home"
fake_bin="$work_tmp/bin"
argv_file="$work_tmp/argv"
err_file="$work_tmp/stderr"
nonget_file="$work_tmp/nonget"
generated="$work_tmp/generated"

mkdir -p "$home_tmp" "$fake_bin" "$generated"
: > "$argv_file"
: > "$err_file"

trap 'rm -rf "$work_tmp"' EXIT

# The recorded rules responses available for this issue contain no
# required_status_checks rule. Derive that case at test time by inserting a
# documented rule into the recorded rules-ruff.json array. The classic
# protection 200 and 404 bodies are handwritten in the documented GitHub API
# shape because they could not be recorded; the other served fixtures are the
# recorded files under scripts/tests/fixtures/required-checks-audit/. Small
# branch-name and total_count variations are derived from those recordings at
# test time.
jq '. + [{
  type: "required_status_checks",
  parameters: {
    required_status_checks: [
      {context: "dev-loop-gate"},
      {context: "workers-rate-limiter"}
    ],
    strict_required_status_checks_policy: false
  },
  ruleset_source_type: "Organization",
  ruleset_source: "astral-sh",
  ruleset_id: 14390474
}]' "$fixtures/rules-ruff.json" > "$generated/rules-required.json"

jq --slurpfile runs "$fixtures/checkruns-kit.json" '. + [{
  type: "required_status_checks",
  parameters: {
    required_status_checks: [
      $runs[0].check_runs[].name | {context: .}
    ],
    strict_required_status_checks_policy: false
  },
  ruleset_source_type: "Organization",
  ruleset_source: "astral-sh",
  ruleset_id: 14390474
}]' "$fixtures/rules-ruff.json" > "$generated/rules-all-required.json"

printf '[{"broken"\n' > "$generated/invalid.json"
jq '.default_branch = "release/1"' "$fixtures/repo.json" \
  > "$generated/repo-branch.json"
jq '.total_count = 46' "$fixtures/checkruns-kit.json" \
  > "$generated/checkruns-truncated.json"

cat > "$fake_bin/gh" <<'FAKEGH'
#!/usr/bin/env bash
set -u

printf '%s\n' "$*" >> "${RCA_ARGV_FILE:-/dev/null}"

write_bad=0
for arg in "$@"; do
  case "$arg" in
    -X|--method|-f|-F|--input|-X?*|--method=*)
      write_bad=1
      ;;
  esac
done
if [ "$write_bad" -eq 1 ]; then
  printf 'non-get\n' > "${RCA_NONGET_FILE:-/dev/null}"
  printf '{"message":"non-GET request","status":"422"}\n'
  printf 'gh: test fake forbids non-GET requests\n' >&2
  exit 42
fi

if [ "${RCA_GH_FAIL:-0}" = 1 ]; then
  printf '{"message":"boom, not logged in","status":"500"}\n'
  printf 'gh: boom, not logged in\n' >&2
  printf 'gh: see the log\n' >&2
  exit 1
fi

paginate=0
if [ "${2:-}" = --paginate ]; then
  paginate=1
  set -- "$1" "$3"
fi
if [ "${1:-}" != api ] || [ -z "${2:-}" ]; then
  printf '{"message":"expected an api endpoint","status":"422"}\n'
  printf 'gh: expected an api endpoint\n' >&2
  exit 1
fi
endpoint="$2"

case "$endpoint" in
  repos/*/rules/branches/*)
    cat "$RCA_RULES_FILE"
    ;;
  repos/*/branches/*/protection)
    case "${RCA_PROTECTION_MODE:-404}" in
      200)
        cat "$RCA_PROTECTION_FILE"
        ;;
      404)
        cat "$RCA_FIXTURE_DIR/protection-404.json"
        printf 'gh: Branch not protected (HTTP 404)\n' >&2
        exit 1
        ;;
      403)
        cat "$RCA_FIXTURE_DIR/protection-403.json"
        printf 'gh: Resource not accessible by personal access token (HTTP 403)\n' >&2
        exit 1
        ;;
      *)
        printf '{"message":"unknown protection mode","status":"500"}\n'
        printf 'gh: unknown protection mode\n' >&2
        exit 1
        ;;
    esac
    ;;
  repos/*/commits/*/check-runs*)
    cat "$RCA_CHECKRUNS_FILE"
    ;;
  repos/*)
    cat "$RCA_REPO_FILE"
    ;;
  *)
    printf '{"message":"unexpected endpoint","status":"404"}\n'
    printf 'gh: unexpected endpoint: %s\n' "$endpoint" >&2
    exit 1
    ;;
esac
FAKEGH
chmod +x "$fake_bin/gh"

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
    bad "$1" "expected exit $2, got $status; stderr: $err"
  fi
}

expect_line() {
  if printf '%s\n' "$out" | grep -Fxq -- "$2"; then
    ok "$1"
  else
    bad "$1" "stdout missing exact line: $2"
  fi
}

expect_no_exact_line() {
  if printf '%s\n' "$out" | grep -Fxq -- "$2"; then
    bad "$1" "stdout should not contain exact line: $2"
  else
    ok "$1"
  fi
}

expect_last_line() {
  local last
  last="$(printf '%s\n' "$out" | tail -n 1)"
  if [ "$last" = "$2" ]; then
    ok "$1"
  else
    bad "$1" "last line is '$last', expected '$2'"
  fi
}

expect_out_eq() {
  if [ "$out" = "$2" ]; then
    ok "$1"
  else
    bad "$1" "stdout is '$out'"
  fi
}

expect_line_count() {
  local actual
  actual="$(printf '%s\n' "$out" | wc -l | tr -d ' ')"
  if [ "$actual" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "stdout has $actual lines, expected $2"
  fi
}

expect_regex_count() {
  local actual
  actual="$(printf '%s\n' "$out" | grep -c -- "$2")"
  if [ "$actual" -eq "$3" ]; then
    ok "$1"
  else
    bad "$1" "stdout has $actual matches for '$2', expected $3"
  fi
}

expect_err() {
  case "$err" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stderr missing: $2" ;;
  esac
}

expect_empty_err() {
  if [ -z "$err" ]; then
    ok "$1"
  else
    bad "$1" "stderr should be empty: $err"
  fi
}

expect_no_err() {
  case "$err" in
    *"$2"*) bad "$1" "stderr should not contain: $2" ;;
    *) ok "$1" ;;
  esac
}

expect_argv_calls() {
  local actual
  actual="$(wc -l < "$argv_file" | tr -d ' ')"
  if [ "$actual" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "argv has $actual calls, expected $2"
  fi
}

expect_argv_has() {
  if grep -Fq -- "$2" "$argv_file"; then
    ok "$1"
  else
    bad "$1" "argv missing: $2"
  fi
}

make_tool_path() {
  local dir="$1"
  shift
  local tool found

  mkdir -p "$dir"
  for tool in "$@"; do
    found="$(command -v "$tool" 2>/dev/null || true)"
    if [ -n "$found" ]; then
      ln -s "$found" "$dir/$tool"
    fi
  done
}

repo_file="$fixtures/repo.json"
rules_file="$fixtures/rules-kit.json"
checkruns_file="$fixtures/checkruns-kit.json"
protection_file="$fixtures/protection-200.json"
protection_mode=404
gh_fail=0
check_path="$fake_bin:$PATH"

set_inputs() {
  repo_file="$fixtures/repo.json"
  rules_file="$fixtures/rules-kit.json"
  checkruns_file="$fixtures/checkruns-kit.json"
  protection_file="$fixtures/protection-200.json"
  protection_mode=404
  gh_fail=0
}

run_check() {
  : > "$argv_file"
  : > "$err_file"
  out="$(env HOME="$home_tmp" \
    RCA_ARGV_FILE="$argv_file" \
    RCA_NONGET_FILE="$nonget_file" \
    RCA_FIXTURE_DIR="$fixtures" \
    RCA_REPO_FILE="$repo_file" \
    RCA_RULES_FILE="$rules_file" \
    RCA_CHECKRUNS_FILE="$checkruns_file" \
    RCA_PROTECTION_FILE="$protection_file" \
    RCA_PROTECTION_MODE="$protection_mode" \
    RCA_GH_FAIL="$gh_fail" \
    PATH="$check_path" \
    bash "$check" "$@" 2>"$err_file")"
  status=$?
  err="$(cat "$err_file")"
}

printf '== ruleset required checks ==\n'

set_inputs
rules_file="$generated/rules-required.json"
run_check --repo yohei1126/agent-ops-kit
expect_status "1: partly required ruleset exits 1" 1
expect_no_exact_line "1: a ruleset-required job is not listed" \
  "yohei1126/agent-ops-kit  main  dev-loop-gate  ruleset"
expect_no_exact_line "1: a second ruleset-required job is not listed" \
  "yohei1126/agent-ops-kit  main  workers-rate-limiter  ruleset"
expect_line "1: an unrequired job is listed" \
  "yohei1126/agent-ops-kit  main  review-gates  ruleset"
expect_last_line "1: summary subtracts the required jobs" \
  "summary: 1 repos, 43 jobs not required"
expect_empty_err "1: ruleset audit has no warning"

printf '== no required-status ruleset and no classic protection ==\n'

set_inputs
run_check --repo yohei1126/agent-ops-kit
expect_status "2: no check protection exits 1" 1
expect_line "2: every job is unrequired" \
  "yohei1126/agent-ops-kit  main  dev-loop-gate  none"
expect_line "2: a second job uses protection none" \
  "yohei1126/agent-ops-kit  main  workers-rate-limiter  none"
expect_regex_count "2: all rows say none" '  none$' 45
expect_line_count "2: 45 rows plus the summary" 46
expect_last_line "2: summary counts all jobs" \
  "summary: 1 repos, 45 jobs not required"

printf '== classic protection required checks ==\n'

set_inputs
protection_mode=200
run_check --repo yohei1126/agent-ops-kit
expect_status "3: classic protection exits 1" 1
expect_no_exact_line "3: a contexts[] job is not listed" \
  "yohei1126/agent-ops-kit  main  workers-rate-limiter  classic"
expect_no_exact_line "3: a checks[].context job is not listed" \
  "yohei1126/agent-ops-kit  main  review-gates  classic"
expect_line "3: an unrequired job is listed as classic" \
  "yohei1126/agent-ops-kit  main  dev-loop-gate  classic"
expect_last_line "3: summary subtracts both classic contexts" \
  "summary: 1 repos, 43 jobs not required"

printf '== ruleset plus classic protection ==\n'

set_inputs
rules_file="$generated/rules-required.json"
protection_mode=200
run_check --repo yohei1126/agent-ops-kit
expect_status "4: combined protection exits 1" 1
expect_no_exact_line "4: a ruleset job is not listed" \
  "yohei1126/agent-ops-kit  main  dev-loop-gate  ruleset+classic"
expect_no_exact_line "4: a classic contexts[] job is not listed" \
  "yohei1126/agent-ops-kit  main  workers-rate-limiter  ruleset+classic"
expect_no_exact_line "4: a classic checks[] job is not listed" \
  "yohei1126/agent-ops-kit  main  review-gates  ruleset+classic"
expect_line "4: an unrequired job uses the combined label" \
  "yohei1126/agent-ops-kit  main  markdownlint  ruleset+classic"
expect_last_line "4: summary subtracts the union" \
  "summary: 1 repos, 42 jobs not required"

printf '== unknown classic protection ==\n'

set_inputs
rules_file="$generated/rules-required.json"
protection_mode=403
run_check --repo yohei1126/agent-ops-kit
expect_status "5: unknown classic protection keeps exit 1" 1
expect_err "5: unknown classic protection warns" \
  "required-checks-audit: yohei1126/agent-ops-kit: classic branch protection unreadable (HTTP 403); rows use rulesets only"
expect_line "5: rows carry the unknown marker" \
  "yohei1126/agent-ops-kit  main  markdownlint  ruleset?"
expect_no_exact_line "5: ruleset-required jobs stay unlisted" \
  "yohei1126/agent-ops-kit  main  dev-loop-gate  ruleset?"
expect_last_line "5: summary uses the readable rulesets" \
  "summary: 1 repos, 43 jobs not required"

printf '== every job required ==\n'

set_inputs
rules_file="$generated/rules-all-required.json"
run_check --repo yohei1126/agent-ops-kit
expect_status "6: every required job exits 0" 0
expect_out_eq "6: every required job prints only the summary" \
  "summary: 1 repos, 0 jobs not required"
expect_empty_err "6: every required job has no warning"

printf '== multiple repositories ==\n'

set_inputs
rules_file="$generated/rules-required.json"
run_check --repo example/one --repo example/two
expect_status "7: two repositories exit 1" 1
expect_line "7: first repository row" \
  "example/one  main  review-gates  ruleset"
expect_line "7: second repository row" \
  "example/two  main  review-gates  ruleset"
expect_last_line "7: summary aggregates both repositories" \
  "summary: 2 repos, 86 jobs not required"
expect_argv_calls "7: four GET calls per repository" 8
expect_argv_has "7: second repository is queried" \
  "api repos/example/two/rules/branches/main"

printf '== usage errors and help ==\n'

set_inputs
run_check
expect_status "8: missing --repo exits 2" 2
expect_err "8: missing --repo names the flag" "--repo is required"
expect_argv_calls "8: missing --repo never calls gh" 0

run_check --repo not-a-slug
expect_status "8: malformed --repo exits 2" 2
expect_err "8: malformed --repo names the shape" "--repo must be owner/repo"
expect_argv_calls "8: malformed --repo never calls gh" 0

run_check --repo example/one --bogus
expect_status "8: unknown argument exits 2" 2
expect_err "8: unknown argument is named" "unknown argument: --bogus"
expect_argv_calls "8: unknown argument never calls gh" 0

run_check --repo
expect_status "8: --repo without a value exits 2" 2
expect_err "8: --repo without a value names the flag" \
  "--repo needs an owner/repo value"
expect_argv_calls "8: --repo without a value never calls gh" 0

run_check --help
expect_status "9: --help exits 0" 0
if printf '%s\n' "$out" | grep -Fq "Usage: scripts/required-checks-audit.sh"; then
  ok "9: --help prints usage"
else
  bad "9: --help prints usage" "stdout missing the usage line"
fi
expect_argv_calls "9: --help never calls gh" 0

printf '== missing tools ==\n'

set_inputs
make_tool_path "$work_tmp/no-gh" bash sh cat mktemp rm jq
check_path="$work_tmp/no-gh"
run_check --repo yohei1126/agent-ops-kit
expect_status "10: missing gh exits 2" 2
expect_err "10: missing gh is named" "gh is required"
expect_argv_calls "10: missing gh never calls gh" 0

make_tool_path "$work_tmp/no-jq" bash sh cat mktemp rm
ln -s "$fake_bin/gh" "$work_tmp/no-jq/gh"
check_path="$work_tmp/no-jq"
run_check --repo yohei1126/agent-ops-kit
expect_status "10: missing jq exits 2" 2
expect_err "10: missing jq is named" "jq is required"
expect_argv_calls "10: missing jq never calls gh" 0
check_path="$fake_bin:$PATH"

printf '== gh failure ==\n'

set_inputs
gh_fail=1
run_check --repo yohei1126/agent-ops-kit
expect_status "11: gh failure exits 2" 2
expect_err "11: gh failure names the repository" \
  "gh failed for yohei1126/agent-ops-kit"
expect_err "11: gh failure shows the first stderr line" \
  "gh: boom, not logged in"
expect_no_err "11: gh failure hides later stderr lines" "see the log"
expect_out_eq "11: gh failure prints no report" ""

printf '== invalid JSON ==\n'

set_inputs
checkruns_file="$generated/invalid.json"
run_check --repo yohei1126/agent-ops-kit
expect_status "12: invalid check-runs JSON exits 2" 2
expect_err "12: invalid JSON names the response" \
  "could not read the check-runs JSON for yohei1126/agent-ops-kit"
expect_out_eq "12: invalid JSON prints no report" ""

printf '== gh argv stays read-only ==\n'

set_inputs
run_check --repo yohei1126/agent-ops-kit >/dev/null
expected_argv='api repos/yohei1126/agent-ops-kit
api repos/yohei1126/agent-ops-kit/rules/branches/main
api repos/yohei1126/agent-ops-kit/branches/main/protection
api --paginate repos/yohei1126/agent-ops-kit/commits/main/check-runs?per_page=100'
actual_argv="$(cat "$argv_file")"
if [ "$actual_argv" = "$expected_argv" ]; then
  ok "13: gh receives the exact GET endpoint sequence"
else
  bad "13: gh receives the exact GET endpoint sequence" \
    "argv was '$actual_argv'"
fi
if [ -e "$nonget_file" ]; then
  bad "13: fake gh saw only GET calls" "non-GET marker exists"
else
  ok "13: fake gh saw only GET calls"
fi
if grep -Eq -- '(^| )(-X|--method|-f|-F|--input)(=| |$)' "$argv_file"; then
  bad "13: argv has no write or method flags" "argv: $actual_argv"
else
  ok "13: argv has no write or method flags"
fi

printf '== branch with slash ==\n'

set_inputs
repo_file="$generated/repo-branch.json"
run_check --repo yohei1126/agent-ops-kit
expect_status "14: a branch with a slash exits 1" 1
expect_line "14: output keeps the branch name" \
  "yohei1126/agent-ops-kit  release/1  dev-loop-gate  none"
expect_argv_has "14: rules endpoint encodes the slash" \
  "api repos/yohei1126/agent-ops-kit/rules/branches/release%2F1"
expect_argv_has "14: protection endpoint encodes the slash" \
  "api repos/yohei1126/agent-ops-kit/branches/release%2F1/protection"
expect_argv_has "14: check-runs endpoint encodes the slash" \
  "api --paginate repos/yohei1126/agent-ops-kit/commits/release%2F1/check-runs?per_page=100"
expect_empty_err "14: encoded branch has no warning"

printf '== truncated check-runs page ==\n'

set_inputs
checkruns_file="$generated/checkruns-truncated.json"
run_check --repo yohei1126/agent-ops-kit
expect_status "15: truncated check-runs page exits 1" 1
expect_err "15: truncation is noted on stderr" \
  "check-runs response may be truncated (total_count 46, received 45)"
expect_last_line "15: truncation does not change the summary" \
  "summary: 1 repos, 45 jobs not required"

printf '== paginated check-runs ==\n'

set_inputs
jq -c '.check_runs[0:20] as $a | {total_count: 45, check_runs: $a}' \
  "$fixtures/checkruns-kit.json" > "$generated/checkruns-page1.json"
jq -c '.check_runs[20:] as $a | {total_count: 45, check_runs: $a}' \
  "$fixtures/checkruns-kit.json" > "$generated/checkruns-page2.json"
cat "$generated/checkruns-page1.json" "$generated/checkruns-page2.json" \
  > "$generated/checkruns-paged.json"
checkruns_file="$generated/checkruns-paged.json"
run_check --repo yohei1126/agent-ops-kit
expect_status "16: paginated check-runs exit 1" 1
expect_line_count "16: both pages are merged, 45 rows plus the summary" 46
expect_last_line "16: paginated summary counts all jobs" \
  "summary: 1 repos, 45 jobs not required"
expect_empty_err "16: merged pages are not reported as truncated"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
