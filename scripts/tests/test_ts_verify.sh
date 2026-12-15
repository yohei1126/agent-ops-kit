#!/usr/bin/env bash
# Tests for scripts/ts-verify.sh. Most cases use fake package managers on PATH,
# so they need no Node dependencies and no network. Cases that run real commands
# use the fixture under scripts/tests/fixtures/ts-verify/good only when its
# node_modules tree has already been installed; otherwise they skip cleanly.
# Bash 3.2 compatible.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tool="$repo_root/scripts/ts-verify.sh"
fixtures="$repo_root/scripts/tests/fixtures/ts-verify"

pass=0
fail=0
work_tmp="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/ts-verify.XXXXXX")" && pwd -P)"
fake_bin="$work_tmp/bin"
argv_file="$work_tmp/argv"
env_file="$work_tmp/env"
summary="$work_tmp/summary.md"
err_file="$work_tmp/stderr"
mutation_config_copy="$work_tmp/mutation-config.json"
mkdir -p "$fake_bin"
trap 'rm -rf "$work_tmp"' EXIT

ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }

# The fakes log their arguments and the env the stages set, then exit with
# FAKE_RC (default 0).
for cmd in npm pnpm yarn corepack tsc stryker; do
  cat > "$fake_bin/$cmd" <<'FAKE'
#!/usr/bin/env bash
printf '%s %s\n' "$(basename "$0")" "$*" >> "${FAKE_ARGV:-/dev/null}"
printf 'FC_NUM_RUNS=%s\n' "${FC_NUM_RUNS:-}" >> "${FAKE_ENV:-/dev/null}"
exit "${FAKE_RC:-0}"
FAKE
  chmod +x "$fake_bin/$cmd"
done
cat > "$fake_bin/stryker" <<'FAKE'
#!/usr/bin/env bash
printf '%s %s\n' "$(basename "$0")" "$*" >> "${FAKE_ARGV:-/dev/null}"
printf 'FC_NUM_RUNS=%s\n' "${FC_NUM_RUNS:-}" >> "${FAKE_ENV:-/dev/null}"
if [ -f "${2:-}" ]; then
  cp "$2" "${FAKE_MUTATION_CONFIG:-/dev/null}" 2>/dev/null || true
fi
exit "${FAKE_RC:-0}"
FAKE
chmod +x "$fake_bin/stryker"

# run_fake ARGS...: runs the tool with fakes first on PATH; sets rc.
run_fake() {
  : > "$argv_file"
  : > "$env_file"
  : > "$summary"
  rc=0
  PATH="$fake_bin:$PATH" FAKE_ARGV="$argv_file" FAKE_ENV="$env_file" FAKE_MUTATION_CONFIG="$mutation_config_copy" \
    bash "$tool" --summary "$summary" "$@" > /dev/null 2> "$err_file" || rc=$?
}

# expect NAME WANT_RC WANT_ARGV: checks the exit code and logged package-manager lines.
expect() {
  local name="$1" want_rc="$2" want_argv="$3" got
  got="$(cat "$argv_file")"
  if [ "$rc" -eq "$want_rc" ] && [ "$got" = "$want_argv" ]; then
    ok "$name"
  else
    bad "$name" "rc=$rc argv=[$got] want rc=$want_rc argv=[$want_argv]"
  fi
}

# rc_is NAME WANT_RC: checks only the exit code.
rc_is() {
  if [ "$rc" -eq "$2" ]; then ok "$1"; else bad "$1" "rc=$rc want $2: $(cat "$err_file")"; fi
}

summary_has() {
  if grep -q -- "$2" "$summary"; then ok "$1"; else bad "$1" "summary lacks [$2]: $(cat "$summary")"; fi
}

# package_json_edit FILE pin VALUE, or delete-dependency VALUE. Node keeps the
# JSON edits portable across GNU and BSD userlands; values travel through env.
package_json_edit() {
  TS_VERIFY_EDIT_FILE="$1" TS_VERIFY_EDIT_KIND="$2" TS_VERIFY_EDIT_VALUE="$3" node -e '
const fs = require("fs");
const file = process.env.TS_VERIFY_EDIT_FILE;
const pkg = JSON.parse(fs.readFileSync(file, "utf8"));
if (process.env.TS_VERIFY_EDIT_KIND === "pin") {
  pkg.packageManager = process.env.TS_VERIFY_EDIT_VALUE;
} else if (process.env.TS_VERIFY_EDIT_KIND === "delete-dependency") {
  for (const table of ["dependencies", "devDependencies", "peerDependencies", "optionalDependencies"]) {
    if (pkg[table]) delete pkg[table][process.env.TS_VERIFY_EDIT_VALUE];
  }
}
fs.writeFileSync(file, JSON.stringify(pkg, null, 2) + "\n");
'
}

work="$work_tmp/project"
mkdir -p "$work"
cat > "$work/package.json" <<'JSON'
{
  "name": "fake-project",
  "private": true,
  "scripts": {
    "lint": "node lint.js",
    "format:check": "node format.js",
    "test": "node --test"
  },
  "devDependencies": {
    "@stryker-mutator/core": "8.7.1",
    "fast-check": "3.23.2",
    "typescript": "5.9.3"
  }
}
JSON
printf 'lock\n' > "$work/package-lock.json"
cat > "$work/stryker.config.json" <<'JSON'
{"testRunner":"command","thresholds":{"high":90,"low":70,"break":1}}
JSON
mkdir -p "$work/node_modules/.bin"
ln -s "$fake_bin/tsc" "$work/node_modules/.bin/tsc"
ln -s "$fake_bin/stryker" "$work/node_modules/.bin/stryker"

run_fake --stage setup --dir "$work"
expect "1: npm setup uses npm ci" 0 "npm ci"

rm "$work/package-lock.json"
run_fake --stage setup --dir "$work"
expect "2: npm setup without a lockfile fails closed" 1 ""
printf 'lock\n' > "$work/package-lock.json"

package_json_edit "$work/package.json" pin pnpm@9.15.0
printf 'lock\n' > "$work/pnpm-lock.yaml"
run_fake --stage setup --dir "$work" --package-manager pnpm
expect "3: pnpm setup enables corepack and freezes the lockfile" 0 "corepack enable
pnpm install --frozen-lockfile"

package_json_edit "$work/package.json" pin pnpm
run_fake --stage setup --dir "$work" --package-manager pnpm
expect "4: pnpm setup without an exact pin fails closed" 1 ""
package_json_edit "$work/package.json" pin pnpm@9.15.0+sha512.0123abcd
run_fake --stage setup --dir "$work" --package-manager pnpm
expect "4a: pnpm setup accepts a corepack integrity hash" 0 "corepack enable
pnpm install --frozen-lockfile"
package_json_edit "$work/package.json" pin pnpm@9.15.0

package_json_edit "$work/package.json" pin yarn@4.5.3
printf 'lock\n' > "$work/yarn.lock"
run_fake --stage setup --dir "$work" --package-manager yarn
expect "4b: yarn setup enables corepack and uses an immutable install" 0 "corepack enable
yarn install --immutable"

run_fake --stage typecheck --dir "$work"
expect "5: typecheck is strict and emits nothing" 0 "tsc --noEmit --strict"
rm "$work/node_modules/.bin/tsc"
run_fake --stage typecheck --dir "$work" --package-manager pnpm
expect "6: typecheck without the local binary fails closed" 1 ""
ln -s "$fake_bin/tsc" "$work/node_modules/.bin/tsc"

run_fake --stage lint --dir "$work"
expect "7: lint runs the lint script" 0 "npm run lint"
run_fake --stage format --dir "$work"
expect "8: format runs the format:check script" 0 "npm run format:check"
run_fake --stage test --dir "$work"
expect "9: test runs the test script" 0 "npm run test"

mkdir -p "$work_tmp/no-scripts"
cat > "$work_tmp/no-scripts/package.json" <<'JSON'
{"name":"x","private":true,"devDependencies":{"typescript":"5.6.3","fast-check":"3.23.2"}}
JSON
run_fake --stage lint --dir "$work_tmp/no-scripts"
expect "10: a missing lint script fails closed" 1 ""
run_fake --stage test --dir "$work_tmp/no-scripts"
expect "11: a missing test script fails closed" 1 ""

run_fake --stage property --dir "$work" --fast-check-runs 64
expect "12: property reruns the test suite" 0 "npm run test"
if grep -q 'FC_NUM_RUNS=64' "$env_file"; then ok "12: property sets FC_NUM_RUNS"; else bad "12: FC_NUM_RUNS" "$(cat "$env_file")"; fi

mkdir -p "$work_tmp/no-fast-check"
cp "$work/package.json" "$work_tmp/no-fast-check/package.json"
mkdir -p "$work_tmp/no-fast-check/node_modules/.bin"
ln -s "$fake_bin/stryker" "$work_tmp/no-fast-check/node_modules/.bin/stryker"
package_json_edit "$work_tmp/no-fast-check/package.json" delete-dependency fast-check
run_fake --stage property --dir "$work_tmp/no-fast-check"
expect "13: property without fast-check fails closed" 1 ""

run_fake --stage mutation --dir "$work" --mutation-break 95
expect "14: mutation runs Stryker with a generated config" 0 \
  "stryker run .stryker-tmp/ts-verify-stryker-config.json"
if grep -q '"break": 95' "$mutation_config_copy" && grep -q '"high": 90' "$mutation_config_copy"; then
  ok "14: mutation config preserves thresholds and overrides break"
else
  bad "14: generated mutation config" "$(cat "$mutation_config_copy" 2>/dev/null)"
fi
if [ ! -e "$work/.stryker-tmp/ts-verify-stryker-config.json" ]; then
  ok "14: generated mutation config is removed"
else
  bad "14: generated mutation config cleanup" "file remains"
fi
run_fake --stage mutation --dir "$work_tmp/no-fast-check"
expect "15: mutation without a JSON config fails closed" 1 ""

# The no-fast-check copy still has Stryker. Remove it for a precise missing-tool case.
package_json_edit "$work_tmp/no-fast-check/package.json" delete-dependency @stryker-mutator/core
run_fake --stage mutation --dir "$work_tmp/no-fast-check"
expect "16: mutation without @stryker-mutator/core fails closed" 1 ""

rc=0
: > "$argv_file"
PATH="$fake_bin:$PATH" FAKE_ARGV="$argv_file" FAKE_RC=7 bash "$tool" --stage test --dir "$work" --summary "$summary" > /dev/null 2> "$err_file" || rc=$?
rc_is "17: a failing package-manager command fails the stage" 1
summary_has "17: failure is recorded in the summary" 'FAIL\*\* test'

# Invalid options fail with exit 2 before any command runs.
for case_args in \
  "--stage setup --package-manager npmci" \
  "--stage property --fast-check-runs 0" \
  "--stage mutation --mutation-break 0" \
  "--stage mutation --mutation-break 101" \
  "--stage mutation --mutation-break 1x" \
  "--stage bogus" \
  "--stage test --nope" \
  "--stage" \
  ""; do
  # shellcheck disable=SC2086
  run_fake --dir "$work" $case_args
  if [ "$rc" -eq 2 ] && [ ! -s "$argv_file" ]; then ok "18: rejects [$case_args]"; else bad "18: [$case_args]" "rc=$rc argv=$(cat "$argv_file")"; fi
done
run_fake --stage test --dir "$work_tmp/no-such-dir"
rc_is "18: a missing directory is a usage error" 2

# Verdict: every enabled stage must report success; disabled stages must be skipped.
verdict() {
  : > "$summary"
  rc=0
  env -i PATH="$PATH" "$@" bash "$tool" --stage verdict --summary "$summary" > /dev/null 2> "$err_file" || rc=$?
}
verdict RESULT_STATIC=success RESULT_TEST=success RESULT_PROPERTY=skipped RESULT_MUTATION=skipped
rc_is "19: verdict passes when required jobs pass and optional jobs are skipped" 0
verdict RESULT_STATIC=success RESULT_TEST=failure
rc_is "20: a failed required job fails the verdict" 1
verdict RESULT_STATIC=success
rc_is "21: a missing required result fails closed" 1
verdict RESULT_STATIC=success RESULT_TEST=success ENABLE_PROPERTY=true RESULT_PROPERTY=skipped
rc_is "22: an enabled job that was skipped fails the verdict" 1
verdict RESULT_STATIC=success RESULT_TEST=success ENABLE_MUTATION=true RESULT_MUTATION=success
rc_is "23: an enabled job that passed is accepted" 0
verdict RESULT_STATIC=success RESULT_TEST=success RESULT_MUTATION=cancelled
rc_is "24: a job that ran although disabled fails the verdict" 1
summary_has "24: the verdict summary names the problem" 'not enabled but job result is cancelled'

# Real commands against the fixtures. These run only when the good fixture's
# dependencies were installed beforehand, so the test itself never needs network.
have_real=0
if [ "${TS_VERIFY_REAL_NPM:-1}" != 0 ] && command -v node > /dev/null 2>&1 \
  && command -v npm > /dev/null 2>&1 && [ -x "$fixtures/good/node_modules/.bin/tsc" ]; then
  have_real=1
fi
if [ "$have_real" -eq 1 ]; then
  real_copy() {
    local src="$1" dst="$work_tmp/real-$2"
    mkdir -p "$dst"
    (cd "$src" && tar cf - --exclude=node_modules --exclude=.stryker-tmp .) | (cd "$dst" && tar xf -)
    ln -s "$fixtures/good/node_modules" "$dst/node_modules"
    printf '%s' "$dst"
  }
  real() {
    rc=0
    : > "$summary"
    bash "$tool" --summary "$summary" "$@" > /dev/null 2> "$err_file" || rc=$?
  }
  good_copy="$(real_copy "$fixtures/good" good)"
  plain_copy="$(real_copy "$fixtures/plain" plain)"
  bad_tsc_copy="$(real_copy "$fixtures/bad-tsc" bad-tsc)"
  bad_lint_copy="$(real_copy "$fixtures/bad-lint" bad-lint)"
  bad_format_copy="$(real_copy "$fixtures/bad-format" bad-format)"
  bad_test_copy="$(real_copy "$fixtures/bad-test" bad-test)"
  real --stage typecheck --dir "$plain_copy"; rc_is "25: real typecheck passes the plain fixture" 0
  real --stage lint --dir "$plain_copy"; rc_is "26: real lint passes the plain fixture" 0
  real --stage format --dir "$plain_copy"; rc_is "27: real format passes the plain fixture" 0
  real --stage test --dir "$plain_copy"; rc_is "28: real test passes the plain fixture" 0
  real --stage property --dir "$good_copy" --fast-check-runs 8; rc_is "29: real property passes the good fixture" 0
  real --stage typecheck --dir "$bad_tsc_copy"; rc_is "30: real typecheck fails the bad-tsc fixture" 1
  real --stage lint --dir "$bad_lint_copy"; rc_is "31: real lint fails the bad-lint fixture" 1
  real --stage format --dir "$bad_format_copy"; rc_is "32: real format fails the bad-format fixture" 1
  real --stage test --dir "$bad_test_copy"; rc_is "33: real test fails the bad-test fixture" 1
else
  printf 'skip real npm cases (node, npm, or fixture node_modules missing, or TS_VERIFY_REAL_NPM=0)\n'
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
