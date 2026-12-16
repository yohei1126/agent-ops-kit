#!/usr/bin/env bash
# Tests for scripts/lib/gh-token.sh and scripts/gh-token.sh. Local JSON
# fixtures only, no network.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
cli="$repo_root/scripts/gh-token.sh"
lib="$repo_root/scripts/lib/gh-token.sh"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/test_gh_token.XXXXXX")"
trap 'rm -rf "$work_tmp"' EXIT

out=""
err=""
status=0
fake_secret="FAKE_SECRET_VALUE_123"
mapping="$work_tmp/owners.json"
all_output="$work_tmp/all-output"
: > "$all_output"

cat > "$mapping" <<'JSON'
{
  "example-owner": "GH_TOKEN_EXAMPLE_OWNER",
  "example-org": "GH_TOKEN_EXAMPLE_ORG"
}
JSON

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

expect_err() {
  case "$err" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "stderr missing: $2; stderr: $err" ;;
  esac
}

expect_exact_out() {
  if [ "$out" = "$2" ]; then
    ok "$1"
  else
    bad "$1" "expected stdout <$2>, got <$out>"
  fi
}

# run_cli <set|unset|empty> <cli arguments...>
# The token state controls whether GH_TOKEN_EXAMPLE_OWNER is exported with the
# fake value, omitted entirely, or exported empty. env -i keeps unrelated real
# environment secrets out of the test process.
run_cli() {
  local token_state="$1"
  shift
  local stdout_file="$work_tmp/stdout"
  local stderr_file="$work_tmp/stderr"

  case "$token_state" in
    set)
      env -i PATH="$PATH" \
        GH_TOKEN_OWNERS_FILE="$mapping" \
        GH_TOKEN_EXAMPLE_OWNER="$fake_secret" \
        GH_TOKEN_EXAMPLE_ORG="$fake_secret" \
        bash "$cli" "$@" >"$stdout_file" 2>"$stderr_file"
      ;;
    unset)
      env -i PATH="$PATH" \
        GH_TOKEN_OWNERS_FILE="$mapping" \
        bash "$cli" "$@" >"$stdout_file" 2>"$stderr_file"
      ;;
    empty)
      env -i PATH="$PATH" \
        GH_TOKEN_OWNERS_FILE="$mapping" \
        GH_TOKEN_EXAMPLE_OWNER="" \
        GH_TOKEN_EXAMPLE_ORG="" \
        bash "$cli" "$@" >"$stdout_file" 2>"$stderr_file"
      ;;
    *)
      printf 'run_cli: unknown token state: %s\n' "$token_state" >&2
      return 99
      ;;
  esac
  status=$?
  out="$(cat "$stdout_file")"
  err="$(cat "$stderr_file")"
  cat "$stdout_file" "$stderr_file" >> "$all_output"
}

printf '== lookup and matching checks ==\n'

# shellcheck disable=SC2016 # the command runs in a child shell with $1 bound there
out="$(env -i PATH="$PATH" GH_TOKEN_OWNERS_FILE="$mapping" \
  bash -c '. "$1"; gh_token_var_for_owner example-owner' _ "$lib" 2>"$work_tmp/lib-stderr")"
status=$?
err="$(cat "$work_tmp/lib-stderr")"
printf '%s\n%s\n' "$out" "$err" >> "$all_output"
expect_status '1: sourceable library lookup succeeds' 0
expect_exact_out '1: library prints the variable name' 'GH_TOKEN_EXAMPLE_OWNER'

run_cli set name example-owner
expect_status '2: CLI name lookup succeeds' 0
expect_exact_out '2: CLI prints the variable name' 'GH_TOKEN_EXAMPLE_OWNER'

run_cli set check example-owner GH_TOKEN_EXAMPLE_OWNER
expect_status '3: matching owner and variable succeeds' 0

run_cli set check example-owner/repo GH_TOKEN_EXAMPLE_OWNER
expect_status '4: owner/repo input succeeds' 0

run_cli set example-owner/repo GH_TOKEN_EXAMPLE_OWNER
expect_status '5: shorthand check succeeds' 0

mapping="$repo_root/templates/gh-token-owners.example.json"
run_cli set name example-org
expect_status '6: shipped example mapping is valid' 0
expect_exact_out '6: example org maps to its placeholder variable' 'GH_TOKEN_EXAMPLE_ORG'
mapping="$work_tmp/owners.json"

printf '== mismatch and lookup failures ==\n'

run_cli set check example-owner/repo GH_TOKEN_EXAMPLE_ORG
expect_status '7: mismatched owner and variable fails' 1
expect_err '7: error names the required variable' 'requires token variable GH_TOKEN_EXAMPLE_OWNER'
expect_err '7: error says a different variable was selected' 'but a different variable was selected'
expect_err '7: error shows correct invocation' "correct use: GH_TOKEN=\"\$GH_TOKEN_EXAMPLE_OWNER\" gh ... -R example-owner/repo"

run_cli set check unknown-owner GH_TOKEN_EXAMPLE_OWNER
expect_status '8: unknown owner fails' 2
expect_err '8: unknown owner error names the owner' 'owner is not in the owner-token mapping: unknown-owner'

missing_mapping="$mapping"
mapping="$work_tmp/missing.json"
run_cli set check example-owner GH_TOKEN_EXAMPLE_OWNER
expect_status '9: missing mapping fails' 2
expect_err '9: missing mapping error names the path' 'owner-token mapping not found:'
mapping="$missing_mapping"

printf '%s\n' 'not json' > "$work_tmp/invalid.json"
missing_mapping="$mapping"
mapping="$work_tmp/invalid.json"
run_cli set check example-owner GH_TOKEN_EXAMPLE_OWNER
expect_status '10: invalid JSON mapping fails' 2
expect_err '10: invalid mapping is explained' 'not a valid JSON object'
mapping="$missing_mapping"

printf '%s\n' '["example-owner"]' > "$work_tmp/array.json"
missing_mapping="$mapping"
mapping="$work_tmp/array.json"
run_cli set check example-owner GH_TOKEN_EXAMPLE_OWNER
expect_status '11: non-object JSON mapping fails' 2
expect_err '11: non-object mapping is explained' 'not a valid JSON object'
mapping="$missing_mapping"

printf '== unset, empty, and invalid names ==\n'

run_cli unset check example-owner GH_TOKEN_EXAMPLE_OWNER
expect_status '12: unset required variable fails closed' 2
expect_err '12: unset error names the required variable' 'required token variable GH_TOKEN_EXAMPLE_OWNER is unset or empty'

run_cli empty check example-owner GH_TOKEN_EXAMPLE_OWNER
expect_status '13: empty required variable fails closed' 2
expect_err '13: empty error names the required variable' 'required token variable GH_TOKEN_EXAMPLE_OWNER is unset or empty'

run_cli set check example-owner '1BAD;TOKEN'
expect_status '14: invalid selected variable name fails' 2
expect_err '14: invalid selected name is explained' 'invalid token variable name'

printf '%s\n' '{"example-owner":"1BAD"}' > "$work_tmp/invalid-name.json"
missing_mapping="$mapping"
mapping="$work_tmp/invalid-name.json"
run_cli set name example-owner
expect_status '15: invalid mapped variable name fails' 2
expect_err '15: invalid mapping value is not echoed' 'does not contain a valid environment variable name'
mapping="$missing_mapping"

run_cli set check example_owner GH_TOKEN_EXAMPLE_OWNER
expect_status '16: invalid owner name fails' 2
expect_err '16: invalid owner is explained' 'invalid GitHub owner name'

run_cli set check example-owner/repo/extra GH_TOKEN_EXAMPLE_OWNER
expect_status '17: subject with extra path parts fails' 2
expect_err '17: malformed subject is explained' 'expected OWNER or OWNER/REPO'

# A caller that passes the token value itself instead of the variable name
# must not see that value echoed back.
run_cli set check example-owner "$fake_secret"
expect_status '19: token value passed as the variable name fails' 1
expect_err '19: error still names the required variable' 'requires token variable GH_TOKEN_EXAMPLE_OWNER'
run_cli set example-owner "$fake_secret"
expect_status '20: shorthand with token value as the variable name fails' 1

printf '== missing jq keeps exit 3 ==\n'

# A PATH with bash and the usual tools but no jq.
nojq_bin="$work_tmp/nojq-bin"
mkdir -p "$nojq_bin"
for tool in bash env cat dirname; do
  src="$(command -v "$tool")" && ln -s "$src" "$nojq_bin/$tool"
done
stdout_file="$work_tmp/stdout"
stderr_file="$work_tmp/stderr"
env -i PATH="$nojq_bin" GH_TOKEN_OWNERS_FILE="$mapping" GH_TOKEN_EXAMPLE_OWNER="$fake_secret" \
  bash "$cli" check example-owner GH_TOKEN_EXAMPLE_OWNER >"$stdout_file" 2>"$stderr_file"
status=$?
out="$(cat "$stdout_file")"
err="$(cat "$stderr_file")"
cat "$stdout_file" "$stderr_file" >> "$all_output"
expect_status '21: check without jq keeps exit 3' 3
expect_err '21: missing jq is explained' 'jq is required'
env -i PATH="$nojq_bin" GH_TOKEN_OWNERS_FILE="$mapping" \
  bash "$cli" name example-owner >"$stdout_file" 2>"$stderr_file"
status=$?
cat "$stdout_file" "$stderr_file" >> "$all_output"
expect_status '22: name lookup without jq exits 3' 3

printf '== token-value secrecy ==\n'

if grep -Fq "$fake_secret" "$all_output"; then
  bad '18: token values never appear in output' 'the distinctive fake value appeared in captured stdout or stderr'
else
  ok '18: token values never appear in output'
fi

printf '\nPassed: %s Failed: %s\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
