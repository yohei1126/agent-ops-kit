#!/usr/bin/env bash
# Deterministic verification stages for a Go consumer repository. The reusable
# workflow .github/workflows/go-verify.yml runs one stage per step so the same
# commands run locally and in CI. Every stage fails closed: a failed command, a
# missing tool, or an invalid option exits non-zero. Bash 3.2 compatible.
set -euo pipefail

script="go-verify"

usage() {
  cat <<'USAGE'
Usage: scripts/go-verify.sh --stage STAGE [options]

Stages:
  setup       Verify that the selected Go toolchain can run.
  fmt         gofmt -l on every .go file outside vendor/, .git/, and .agent-ops-kit/
  vet         go vet ./...
  lint        golangci-lint with a strict correctness-focused linter set
  test        go test -race ./...
  fuzz        go test -fuzz once for every discovered fuzz target
  rapid       go test -race ./... with RAPID_CHECKS set; fails if rapid is not a dependency
  mutants     gremlins unleash with strict efficacy, coverage, and failure gates
  install-lint
              go install golangci-lint at the pinned version
  install-mutants
              go install gremlins at the pinned version
  verdict     Combine job results from RESULT_<NAME> and ENABLE_<NAME> env vars

Options:
  --dir DIR                Module directory [default .]
  --toolchain NAME         GOTOOLCHAIN value: local (default), auto, or goX.Y.Z
  --lint-version V         golangci-lint version for install-lint, without the leading v
  --lint-timeout D         golangci-lint --timeout [default 5m]
  --fuzz-time D            go test -fuzztime [default 30s]
  --rapid-checks N         RAPID_CHECKS for the rapid stage [default 256]
  --mutants-version V      gremlins version for install-mutants, without the leading v
  --mutants-workers N      gremlins --workers [default 2]
  --mutants-efficacy P     gremlins --threshold-efficacy percent [default 100]
  --mutants-coverage P     gremlins --threshold-mcover percent [default 100]
  --mutants-diff REF       gremlins --diff REF, usually a pull request base commit
  --summary FILE           Append a result line [default $GITHUB_STEP_SUMMARY when set]
  -h, --help

Exit codes: 0 stage passed, 1 stage failed, 2 usage or option error.
USAGE
}

die() { printf '%s: %s\n' "$script" "$1" >&2; exit "${2:-2}"; }

stage=""
dir="."
toolchain="local"
lint_version=""
lint_timeout="5m"
fuzz_time="30s"
rapid_checks="256"
mutants_version=""
mutants_workers="2"
mutants_efficacy="100"
mutants_coverage="100"
mutants_diff=""
summary="${GITHUB_STEP_SUMMARY:-}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h | --help) usage; exit 0 ;;
    --stage | --dir | --toolchain | --lint-version | --lint-timeout | --fuzz-time | \
      --rapid-checks | --mutants-version | --mutants-workers | --mutants-efficacy | \
      --mutants-coverage | --mutants-diff | --summary)
      [ "$#" -ge 2 ] || die "$1 needs a value"
      case "$1" in
        --stage) stage="$2" ;;
        --dir) dir="$2" ;;
        --toolchain) toolchain="$2" ;;
        --lint-version) lint_version="$2" ;;
        --lint-timeout) lint_timeout="$2" ;;
        --fuzz-time) fuzz_time="$2" ;;
        --rapid-checks) rapid_checks="$2" ;;
        --mutants-version) mutants_version="$2" ;;
        --mutants-workers) mutants_workers="$2" ;;
        --mutants-efficacy) mutants_efficacy="$2" ;;
        --mutants-coverage) mutants_coverage="$2" ;;
        --mutants-diff) mutants_diff="$2" ;;
        --summary) summary="$2" ;;
      esac
      shift 2
      ;;
    *) die "unknown option: $1" ;;
  esac
done

[ -n "$stage" ] || { usage >&2; exit 2; }

# Option values reach commands as single arguments, but they are still checked
# against a narrow character set so a bad input fails before anything runs.
check_re() {
  [[ "$2" =~ $3 ]] || die "invalid $1: $2"
}
check_re "toolchain" "$toolchain" '^(local|auto|go[0-9]+[.][0-9]+[.][0-9]+)$'
check_re "lint-version" "$lint_version" '^([0-9]+[.][0-9]+[.][0-9]+)?$'
check_re "lint-timeout" "$lint_timeout" '^[0-9][0-9A-Za-z.]*$'
check_re "fuzz-time" "$fuzz_time" '^[0-9][0-9A-Za-z.]*$'
check_re "rapid-checks" "$rapid_checks" '^[1-9][0-9]*$'
check_re "mutants-version" "$mutants_version" '^([0-9]+[.][0-9]+[.][0-9]+)?$'
check_re "mutants-workers" "$mutants_workers" '^[1-9][0-9]*$'
check_re "mutants-efficacy" "$mutants_efficacy" '^[0-9]+([.][0-9]+)?$'
check_re "mutants-coverage" "$mutants_coverage" '^[0-9]+([.][0-9]+)?$'
check_re "mutants-diff" "$mutants_diff" '^([A-Za-z0-9._/@+=()~-]*)$'

check_percent() {
  awk -v n="$2" 'BEGIN { exit !(n >= 0 && n <= 100) }' || die "invalid $1: $2 (use 0 through 100)"
}
check_percent "mutants-efficacy" "$mutants_efficacy"
check_percent "mutants-coverage" "$mutants_coverage"

# record RESULT NAME DETAIL: one line on stderr and, when set, in the summary.
record() {
  printf '%s: %s %s\n' "$script" "$1" "$2" >&2
  if [ -n "$summary" ]; then
    printf -- '- **%s** %s: %s\n' "$1" "$2" "$3" >> "$summary"
  fi
}

# run_stage NAME CMD...: runs the command in --dir, records the result, and
# returns its status. A missing command is a failure, not a skip.
run_stage() {
  local name="$1"
  shift
  local rc=0
  (cd "$dir" && "$@") || rc=$?
  if [ "$rc" -eq 0 ]; then
    record PASS "$name" "$*"
    return 0
  fi
  record FAIL "$name" "$* (exit $rc)"
  return 1
}

if [ "$stage" != "verdict" ]; then
  if [ ! -d "$dir" ]; then
    die "directory not found: $dir"
  fi
  dir="$(cd "$dir" && pwd -P)"
fi

export GOTOOLCHAIN="$toolchain"

fail=0

# Correctness and security checks beyond the golangci-lint standard set. The
# install stage pins golangci-lint, so this explicit list cannot drift.
strict_linters="errcheck,govet,ineffassign,staticcheck,unused,asasalint,asciicheck,bidichk,bodyclose,containedctx,contextcheck,copyloopvar,durationcheck,errchkjson,errorlint,exhaustive,fatcontext,forcetypeassert,gocheckcompilerdirectives,gosec,loggercheck,makezero,mirror,musttag,nakedret,nilerr,nilnesserr,nilnil,noctx,nosprintfhostport,predeclared,reassign,rowserrcheck,spancheck,sqlclosecheck,testableexamples,thelper,tparallel,unconvert,unparam,usestdlibvars,whitespace,wastedassign"

case "$stage" in
  setup)
    run_stage setup go version || fail=1
    ;;
  fmt)
    files=()
    while IFS= read -r file; do
      [ -n "$file" ] || continue
      files+=("$file")
    done <<EOF
$(find "$dir" \( -name vendor -o -name .git -o -name .agent-ops-kit \) -prune -o -type f -name '*.go' -print | sort)
EOF
    if [ "${#files[@]}" -eq 0 ]; then
      record FAIL fmt "no Go files found"
      fail=1
    else
      fmt_rc=0
      fmt_out="$(gofmt -l "${files[@]+"${files[@]}"}" 2>&1)" || fmt_rc=$?
      if [ "$fmt_rc" -ne 0 ]; then
        [ -z "$fmt_out" ] || printf '%s\n' "$fmt_out" >&2
        record FAIL fmt "gofmt failed (exit $fmt_rc)"
        fail=1
      elif [ -n "$fmt_out" ]; then
        printf '%s\n' "$fmt_out" >&2
        record FAIL fmt "files are not gofmt-clean"
        fail=1
      else
        record PASS fmt "gofmt checked ${#files[@]} files"
      fi
    fi
    ;;
  vet)
    run_stage vet go vet ./... || fail=1
    ;;
  lint)
    run_stage lint golangci-lint run \
      --timeout "$lint_timeout" \
      --max-issues-per-linter 0 \
      --max-same-issues 0 \
      --default none \
      --enable "$strict_linters" \
      ./... || fail=1
    ;;
  test)
    run_stage test go test -race ./... || fail=1
    ;;
  rapid)
    rapid_found=1
    if [ -f "$dir/go.mod" ] \
      && sed 's://.*$::' "$dir/go.mod" | grep -Eq '^[[:space:]]*(require[[:space:]]+)?pgregory\.net/rapid([[:space:]]|$)'; then
      rapid_found=0
    fi
    if [ "$rapid_found" -ne 0 ]; then
      record FAIL rapid "rapid is enabled but no go.mod lists pgregory.net/rapid"
      fail=1
    else
      export RAPID_CHECKS="$rapid_checks"
      run_stage rapid go test -race ./... || fail=1
    fi
    ;;
  fuzz)
    # Ask the Go toolchain which fuzz targets really compile in each package.
    # This respects build tags, vendor/, testdata/, and dot directories, and it
    # cannot mistake a commented-out or string-literal function for a target.
    list_rc=0
    # Keep stderr out of the package list: successful commands may print
    # module-download progress there, and those lines are not package paths.
    pkg_out="$(cd "$dir" && go list ./...)" || list_rc=$?
    if [ "$list_rc" -ne 0 ]; then
      record FAIL fuzz "go list ./... (exit $list_rc)"
      fail=1
    else
      fuzz_found=0
      while IFS= read -r pkg; do
        [ -n "$pkg" ] || continue
        fuzz_list_rc=0
        fuzz_list="$(cd "$dir" && go test -list '^Fuzz' "$pkg" 2>&1)" || fuzz_list_rc=$?
        if [ "$fuzz_list_rc" -ne 0 ]; then
          printf '%s\n' "$fuzz_list" >&2
          record FAIL fuzz-list "go test -list ^Fuzz $pkg (exit $fuzz_list_rc)"
          fail=1
          continue
        fi
        while IFS= read -r name; do
          [ -n "$name" ] || continue
          fuzz_found=1
          run_stage "fuzz-$name" go test -run '^$' -fuzz "^$name$" -fuzztime "$fuzz_time" "$pkg" || fail=1
        done <<EOF
$(printf '%s\n' "$fuzz_list" | awk '/^Fuzz[^[:space:]]*$/ { print }')
EOF
      done <<EOF
$pkg_out
EOF
      if [ "$fuzz_found" -eq 0 ] && [ "$fail" -eq 0 ]; then
        record FAIL fuzz "fuzz is enabled but no fuzz targets were found"
        fail=1
      fi
    fi
    ;;
  install-lint)
    [ -n "$lint_version" ] || die "install-lint needs --lint-version"
    run_stage install-lint go install "github.com/golangci/golangci-lint/v2/cmd/golangci-lint@v$lint_version" || fail=1
    ;;
  install-mutants)
    [ -n "$mutants_version" ] || die "install-mutants needs --mutants-version"
    run_stage install-mutants go install "github.com/go-gremlins/gremlins/cmd/gremlins@v$mutants_version" || fail=1
    ;;
  mutants)
    args=(gremlins unleash
      --threshold-efficacy "$mutants_efficacy"
      --threshold-mcover "$mutants_coverage"
      --fail-on "timed-out,errored"
      --workers "$mutants_workers")
    if [ -n "$mutants_diff" ]; then
      args+=(--diff "$mutants_diff")
    fi
    args+=(./...)
    mutants_rc=0
    (cd "$dir" && "${args[@]+"${args[@]}"}") || mutants_rc=$?
    if [ "$mutants_rc" -eq 0 ]; then
      record PASS mutants "${args[*]+"${args[*]}"}"
    else
      case "$mutants_rc" in
        1) meaning="gremlins could not run" ;;
        10) meaning="test efficacy is below the threshold" ;;
        11) meaning="mutant coverage is below the threshold" ;;
        12) meaning="a mutant timed out or errored" ;;
        19) meaning="no mutant was judged" ;;
        20) meaning="the diff changed no files in the mutation run scope" ;;
        130) meaning="the run was interrupted" ;;
        *) meaning="mutation testing failed" ;;
      esac
      record FAIL mutants "${args[*]+"${args[*]}"} (exit $mutants_rc: $meaning)"
      fail=1
    fi
    ;;
  verdict)
    if [ -n "$summary" ]; then
      printf '%s\n' '### Go verification' >> "$summary"
    fi
    for name in static test fuzz rapid mutants; do
      upper="$(printf '%s' "$name" | tr '[:lower:]' '[:upper:]')"
      enabled_var="ENABLE_$upper"
      result_var="RESULT_$upper"
      enabled="${!enabled_var:-}"
      result="${!result_var:-}"
      case "$name" in
        static | test) enabled="true" ;;
      esac
      if [ "$enabled" = "true" ]; then
        if [ "$result" = "success" ]; then
          record PASS "$name" "job result success"
        else
          record FAIL "$name" "job result ${result:-missing}"
          fail=1
        fi
      elif [ -z "$result" ] || [ "$result" = "skipped" ]; then
        record SKIP "$name" "not enabled"
      else
        record FAIL "$name" "not enabled but job result is $result"
        fail=1
      fi
    done
    ;;
  *)
    die "unknown stage: $stage"
    ;;
esac

exit "$fail"
