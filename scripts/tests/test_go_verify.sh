#!/usr/bin/env bash
# Tests for scripts/go-verify.sh. Most cases use fake go, gofmt, golangci-lint,
# and gremlins commands on PATH, so they need no Go toolchain. Cases that run
# the real Go toolchain against the fixture modules under
# scripts/tests/fixtures/go-verify run only when go and gofmt are installed and
# GO_VERIFY_REAL_GO is not 0. Bash 3.2 compatible.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tool="$repo_root/scripts/go-verify.sh"
fixtures="$repo_root/scripts/tests/fixtures/go-verify"

pass=0
fail=0
work_tmp="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/go-verify.XXXXXX")" && pwd -P)"
fake_bin="$work_tmp/bin"
argv_file="$work_tmp/argv"
env_file="$work_tmp/env"
summary="$work_tmp/summary.md"
err_file="$work_tmp/stderr"
mkdir -p "$fake_bin"
trap 'rm -rf "$work_tmp"' EXIT

ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }

# The fakes log their arguments and the env the stages set, then exit with
# their FAKE_*_RC value (default 0). gofmt prints FAKE_GOFMT_OUT.
cat > "$fake_bin/go" <<'EOF'
#!/usr/bin/env bash
printf 'go %s\n' "$*" >> "${FAKE_ARGV:-/dev/null}"
printf 'GOTOOLCHAIN=%s RAPID_CHECKS=%s\n' "${GOTOOLCHAIN:-}" "${RAPID_CHECKS:-}" >> "${FAKE_ENV:-/dev/null}"
if [ "${1:-}" = "list" ]; then
  printf '%s\n' "${FAKE_GO_LIST:-}"
elif [ "${1:-}" = "test" ] && [ "${2:-}" = "-list" ]; then
  case "${4:-}" in
    example.com/fuzzmod) printf '%s\n' "${FAKE_GO_FUZZ_ROOT:-}" ;;
    example.com/fuzzmod/sub) printf '%s\n' "${FAKE_GO_FUZZ_SUB:-}" ;;
    *) printf '%s\n' "${FAKE_GO_FUZZ_LIST:-}" ;;
  esac
fi
exit "${FAKE_GO_RC:-${FAKE_RC:-0}}"
EOF
cat > "$fake_bin/gofmt" <<'EOF'
#!/usr/bin/env bash
printf 'gofmt %s\n' "$*" >> "${FAKE_ARGV:-/dev/null}"
printf '%s' "${FAKE_GOFMT_OUT:-}"
exit "${FAKE_GOFMT_RC:-${FAKE_RC:-0}}"
EOF
cat > "$fake_bin/golangci-lint" <<'EOF'
#!/usr/bin/env bash
printf 'golangci-lint %s\n' "$*" >> "${FAKE_ARGV:-/dev/null}"
exit "${FAKE_LINT_RC:-${FAKE_RC:-0}}"
EOF
cat > "$fake_bin/gremlins" <<'EOF'
#!/usr/bin/env bash
printf 'gremlins %s\n' "$*" >> "${FAKE_ARGV:-/dev/null}"
exit "${FAKE_GREMLINS_RC:-${FAKE_RC:-0}}"
EOF
chmod +x "$fake_bin/go" "$fake_bin/gofmt" "$fake_bin/golangci-lint" "$fake_bin/gremlins"

# run_fake ARGS...: runs the tool with fakes first on PATH; sets rc.
run_fake() {
  : > "$argv_file"
  : > "$env_file"
  : > "$summary"
  rc=0
  PATH="$fake_bin:$PATH" FAKE_ARGV="$argv_file" FAKE_ENV="$env_file" \
    bash "$tool" --summary "$summary" "$@" > /dev/null 2> "$err_file" || rc=$?
}

# expect NAME WANT_RC WANT_ARGV: checks the exit code and all logged command lines.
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

work="$work_tmp/module"
mkdir -p "$work/sub" "$work/vendor" "$work/.agent-ops-kit"
printf 'package module\n' > "$work/x.go"
printf 'package sub\n' > "$work/sub/z.go"
printf 'package vendor\n' > "$work/vendor/skip.go"
printf 'package kit\n' > "$work/.agent-ops-kit/skip.go"

run_fake --stage setup --dir "$work"
expect "1: setup verifies the Go toolchain" 0 "go version"
if grep -q 'GOTOOLCHAIN=local' "$env_file"; then ok "1: setup defaults to the local toolchain"; else bad "1: GOTOOLCHAIN" "$(cat "$env_file")"; fi
run_fake --stage setup --dir "$work" --toolchain go1.27.5
if grep -q 'GOTOOLCHAIN=go1.27.5' "$env_file"; then ok "2: an exact toolchain is exported" 0; else bad "2: GOTOOLCHAIN" "$(cat "$env_file")"; fi

run_fake --stage fmt --dir "$work"
expect "3: fmt scans module files and skips vendor and the kit checkout" 0 \
  "gofmt -l $work/sub/z.go $work/x.go"

FAKE_GOFMT_OUT="$work/x.go
" run_fake --stage fmt --dir "$work"
expect "4: listed files fail the fmt stage" 1 \
  "gofmt -l $work/sub/z.go $work/x.go"
summary_has "4: fmt failure is recorded in the summary" 'FAIL\*\* fmt'

mkdir -p "$work_tmp/empty"
run_fake --stage fmt --dir "$work_tmp/empty"
expect "5: fmt fails closed when no Go files exist" 1 ""

run_fake --stage vet --dir "$work"
expect "6: vet checks every package" 0 "go vet ./..."

strict_linters="errcheck,govet,ineffassign,staticcheck,unused,asasalint,asciicheck,bidichk,bodyclose,containedctx,contextcheck,copyloopvar,durationcheck,errchkjson,errorlint,exhaustive,fatcontext,forcetypeassert,gocheckcompilerdirectives,gosec,loggercheck,makezero,mirror,musttag,nakedret,nilerr,nilnesserr,nilnil,noctx,nosprintfhostport,predeclared,reassign,rowserrcheck,spancheck,sqlclosecheck,testableexamples,thelper,tparallel,unconvert,unparam,usestdlibvars,whitespace,wastedassign"
run_fake --stage lint --dir "$work" --lint-timeout 2m
expect "7: lint uses the strict explicit linter set" 0 \
  "golangci-lint run --timeout 2m --max-issues-per-linter 0 --max-same-issues 0 --default none --enable $strict_linters ./..."

run_fake --stage test --dir "$work"
expect "8: tests run with the race detector" 0 "go test -race ./..."

rc=0
: > "$argv_file"
PATH="$fake_bin:$PATH" FAKE_ARGV="$argv_file" FAKE_GO_RC=7 bash "$tool" --stage test --dir "$work" --summary "$summary" > /dev/null 2> "$err_file" || rc=$?
rc_is "9: a failing go command fails the stage" 1
summary_has "9: failure is recorded in the summary" 'FAIL\*\* test'

# rapid needs the dependency, and sets RAPID_CHECKS.
mkdir -p "$work_tmp/with-rapid" "$work_tmp/without-rapid"
printf 'module example.com/x\n\nrequire pgregory.net/rapid v1.3.0\n' > "$work_tmp/with-rapid/go.mod"
printf 'module example.com/x\n' > "$work_tmp/without-rapid/go.mod"
run_fake --stage rapid --dir "$work_tmp/with-rapid" --rapid-checks 64
expect "10: rapid runs race-checked tests" 0 "go test -race ./..."
if grep -q 'RAPID_CHECKS=64' "$env_file"; then ok "10: rapid sets RAPID_CHECKS"; else bad "10: RAPID_CHECKS" "$(cat "$env_file")"; fi
run_fake --stage rapid --dir "$work_tmp/without-rapid"
expect "11: rapid without the dependency fails closed and runs nothing" 1 ""
cat > "$work_tmp/without-rapid/go.mod" <<'EOF'
module example.com/x

require (
	pgregory.net/rapid v1.3.0
)
EOF
run_fake --stage rapid --dir "$work_tmp/without-rapid"
rc_is "12: a require block counts as a rapid dependency" 0
printf 'module example.com/x\n\n// require pgregory.net/rapid v1.3.0\n' > "$work_tmp/without-rapid/go.mod"
run_fake --stage rapid --dir "$work_tmp/without-rapid"
rc_is "13: a commented rapid dependency does not count" 1
mkdir -p "$work_tmp/nested-only/nested"
printf 'module example.com/nested\n\nrequire pgregory.net/rapid v1.3.0\n' > "$work_tmp/nested-only/nested/go.mod"
run_fake --stage rapid --dir "$work_tmp/nested-only"
rc_is "13: a nested module's rapid dependency does not satisfy the root module" 1

# Fuzz targets are discovered per package and run one at a time.
mkdir -p "$work_tmp/fuzzmod/sub"
cat > "$work_tmp/fuzzmod/fuzz_test.go" <<'EOF'
package fuzzmod

func FuzzRoot(f *testing.F) {}
EOF
cat > "$work_tmp/fuzzmod/sub/fuzz_test.go" <<'EOF'
package sub

func FuzzSub(f *testing.F) {}
EOF
FAKE_GO_LIST="example.com/fuzzmod
example.com/fuzzmod/sub" FAKE_GO_FUZZ_ROOT=FuzzRoot FAKE_GO_FUZZ_SUB=FuzzSub \
  run_fake --stage fuzz --dir "$work_tmp/fuzzmod" --fuzz-time 10ms
expect "14: fuzz asks Go for targets and runs each in its own package" 0 \
  "go list ./...
go test -list ^Fuzz example.com/fuzzmod
go test -run ^$ -fuzz ^FuzzRoot$ -fuzztime 10ms example.com/fuzzmod
go test -list ^Fuzz example.com/fuzzmod/sub
go test -run ^$ -fuzz ^FuzzSub$ -fuzztime 10ms example.com/fuzzmod/sub"
FAKE_GO_LIST=example.com/module run_fake --stage fuzz --dir "$work"
expect "15: fuzz with no targets fails closed without fuzzing" 1 \
  "go list ./...
go test -list ^Fuzz example.com/module"

run_fake --stage mutants --dir "$work"
expect "16: mutants use strict thresholds" 0 \
  "gremlins unleash --threshold-efficacy 100 --threshold-mcover 100 --fail-on timed-out,errored --workers 2 ./..."
run_fake --stage mutants --dir "$work" --mutants-workers 4 --mutants-efficacy 95.5 \
  --mutants-coverage 98 --mutants-diff origin/main
expect "17: mutants passes workers, thresholds, and diff" 0 \
  "gremlins unleash --threshold-efficacy 95.5 --threshold-mcover 98 --fail-on timed-out,errored --workers 4 --diff origin/main ./..."
rc=0
: > "$summary"
PATH="$fake_bin:$PATH" FAKE_ARGV="$argv_file" FAKE_GREMLINS_RC=10 bash "$tool" --stage mutants --dir "$work" --summary "$summary" > /dev/null 2> "$err_file" || rc=$?
rc_is "18: a mutation efficacy failure fails the stage" 1
summary_has "18: the summary explains the mutation failure" 'test efficacy is below the threshold'

run_fake --stage install-lint --dir "$work" --lint-version 2.15.0
expect "19: install-lint pins the version" 0 \
  "go install github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v2.15.0"
run_fake --stage install-lint --dir "$work"
rc_is "19: install-lint without a version is a usage error" 2
run_fake --stage install-mutants --dir "$work" --mutants-version 0.8.0
expect "20: install-mutants pins the version" 0 \
  "go install github.com/go-gremlins/gremlins/cmd/gremlins@v0.8.0"
run_fake --stage install-mutants --dir "$work"
rc_is "20: install-mutants without a version is a usage error" 2

# Invalid options fail with exit 2 before any command runs.
for case_args in \
  "--stage setup --toolchain stable;rm" \
  "--stage lint --lint-timeout \$(id)" \
  "--stage fuzz --fuzz-time 1s;rm" \
  "--stage rapid --rapid-checks 0" \
  "--stage mutants --mutants-workers x" \
  "--stage mutants --mutants-efficacy 101" \
  "--stage mutants --mutants-coverage -1" \
  "--stage mutants --mutants-diff \$(id)" \
  "--stage install-lint --lint-version v2.15.0" \
  "--stage bogus" \
  "--stage fmt --nope" \
  "--stage" \
  ""; do
  # shellcheck disable=SC2086
  run_fake --dir "$work" $case_args
  if [ "$rc" -eq 2 ] && [ ! -s "$argv_file" ]; then ok "21: rejects [$case_args]"; else bad "21: [$case_args]" "rc=$rc argv=$(cat "$argv_file")"; fi
done
run_fake --stage fmt --dir "$work_tmp/no-such-dir"
rc_is "21: a missing directory is a usage error" 2

# Verdict: every enabled stage must report success; disabled stages must be skipped.
verdict() {
  : > "$summary"
  rc=0
  env -i PATH="$PATH" "$@" bash "$tool" --stage verdict --summary "$summary" > /dev/null 2> "$err_file" || rc=$?
}
verdict RESULT_STATIC=success RESULT_TEST=success RESULT_FUZZ=skipped
rc_is "22: verdict passes when required jobs pass and optional jobs are skipped" 0
verdict RESULT_STATIC=success RESULT_TEST=failure
rc_is "23: a failed required job fails the verdict" 1
verdict RESULT_STATIC=success
rc_is "24: a missing required result fails closed" 1
verdict RESULT_STATIC=success RESULT_TEST=success ENABLE_FUZZ=true RESULT_FUZZ=skipped
rc_is "25: an enabled job that was skipped fails the verdict" 1
verdict RESULT_STATIC=success RESULT_TEST=success ENABLE_MUTANTS=true RESULT_MUTANTS=success
rc_is "26: an enabled job that passed is accepted" 0
verdict RESULT_STATIC=success RESULT_TEST=success RESULT_MUTANTS=cancelled
rc_is "27: a job that ran although disabled fails the verdict" 1
summary_has "27: the verdict summary names the problem" 'not enabled but job result is cancelled'

# Real Go against the fixtures.
have_real=0
if [ "${GO_VERIFY_REAL_GO:-1}" != 0 ] && command -v go > /dev/null 2>&1 \
  && command -v gofmt > /dev/null 2>&1; then
  have_real=1
fi
if [ "$have_real" -eq 1 ]; then
  real() {
    rc=0
    : > "$summary"
    bash "$tool" --summary "$summary" "$@" > /dev/null 2> "$err_file" || rc=$?
  }
  real --stage fmt --dir "$fixtures/plain"; rc_is "28: real fmt passes the plain fixture" 0
  real --stage vet --dir "$fixtures/plain"; rc_is "29: real vet passes the plain fixture" 0
  real --stage test --dir "$fixtures/plain"; rc_is "30: real race tests pass the plain fixture" 0
  real --stage fmt --dir "$fixtures/bad-fmt"; rc_is "31: real fmt fails the bad-fmt fixture" 1
  real --stage vet --dir "$fixtures/bad-vet"; rc_is "32: real vet fails the bad-vet fixture" 1
  real --stage test --dir "$fixtures/bad-test"; rc_is "33: real tests fail the bad-test fixture" 1
  real --stage test --dir "$fixtures/good"; rc_is "34: real race tests pass the good fixture" 0
  real --stage rapid --dir "$fixtures/good" --rapid-checks 32; rc_is "35: real rapid tests pass the good fixture" 0
  real --stage fuzz --dir "$fixtures/good" --fuzz-time 1s; rc_is "36: real fuzzing passes the good fixture" 0
  if command -v golangci-lint > /dev/null 2>&1; then
    real --stage lint --dir "$fixtures/good"; rc_is "37: real lint passes the good fixture" 0
    real --stage lint --dir "$fixtures/bad-lint"; rc_is "38: real lint fails the bad-lint fixture" 1
  else
    printf 'skip real golangci-lint cases (golangci-lint missing)\n'
  fi
  if command -v gremlins > /dev/null 2>&1; then
    real --stage mutants --dir "$fixtures/good"; rc_is "39: strict real mutation testing passes the good fixture" 0
    real --stage mutants --dir "$fixtures/bad-mutants"; rc_is "40: a lived real mutant fails the bad-mutants fixture" 1
    summary_has "40: the real mutation failure summary gives the reason" 'test efficacy is below the threshold'
  else
    printf 'skip real gremlins case (gremlins missing)\n'
  fi
else
  printf 'skip real Go cases (go or gofmt missing, or GO_VERIFY_REAL_GO=0)\n'
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
