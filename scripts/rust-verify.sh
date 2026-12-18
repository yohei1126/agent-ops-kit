#!/usr/bin/env bash
# Deterministic verification stages for a Rust consumer repository. The reusable
# workflow .github/workflows/rust-verify.yml runs one stage per step so the same
# commands run locally and in CI. Every stage fails closed: a failed command, a
# missing tool, or an invalid option exits non-zero. Bash 3.2 compatible.
set -euo pipefail

script="rust-verify"

usage() {
  cat <<'USAGE'
Usage: scripts/rust-verify.sh --stage STAGE [options]

Stages:
  setup      Install a toolchain with rustup (--toolchain, --components).
  fmt        cargo fmt --all -- --check
  clippy     cargo clippy --all-targets -- -D warnings
  check      cargo check --all-targets with warnings denied
  unsafe     Scan .rs files for unsafe code (--unsafe-policy)
  test       cargo test
  proptest   cargo test with PROPTEST_CASES set; fails if proptest is not a dependency
  miri       cargo +TOOLCHAIN miri test (undefined behavior check)
  mutants    cargo mutants (mutation testing); any missed mutant or timeout fails
  install-mutants
             cargo install cargo-mutants --locked --version V
  verdict    Combine job results from RESULT_<NAME> and ENABLE_<NAME> env vars

Options:
  --dir DIR               Crate or workspace directory [default .]
  --features LIST         Comma or space separated cargo features
  --all-features          Pass --all-features
  --locked                Pass --locked to cargo
  --toolchain NAME        Toolchain for setup and miri [default stable, miri: nightly]
  --components LIST       Comma separated rustup components for setup
  --unsafe-policy P       forbid (default): any unsafe fails.
                          document: unsafe needs a SAFETY: comment within 3 lines above.
                          off: skip the scan.
  --proptest-cases N      PROPTEST_CASES for the proptest stage [default 256]
  --mutants-version V     cargo-mutants version for install-mutants
  --mutants-jobs N        cargo mutants --jobs [default 2]
  --mutants-timeout S     cargo mutants --timeout in seconds [default: tool default]
  --mutants-file GLOB     cargo mutants --file; repeat for more globs
  --mutants-in-diff FILE  cargo mutants --in-diff FILE (only mutate changed lines)
  --summary FILE          Append a result line [default $GITHUB_STEP_SUMMARY when set]
  -h, --help

Exit codes: 0 stage passed, 1 stage failed, 2 usage or option error.
USAGE
}

die() { printf '%s: %s\n' "$script" "$1" >&2; exit "${2:-2}"; }

stage=""
dir="."
features=""
all_features=0
locked=0
toolchain=""
components=""
unsafe_policy="forbid"
proptest_cases="256"
mutants_version=""
mutants_jobs="2"
mutants_timeout=""
mutants_diff=""
mutants_files=()
summary="${GITHUB_STEP_SUMMARY:-}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h | --help) usage; exit 0 ;;
    --all-features) all_features=1; shift ;;
    --locked) locked=1; shift ;;
    --stage | --dir | --features | --toolchain | --components | --unsafe-policy | \
      --proptest-cases | --mutants-version | --mutants-jobs | --mutants-timeout | \
      --mutants-file | --mutants-in-diff | --summary)
      [ "$#" -ge 2 ] || die "$1 needs a value"
      case "$1" in
        --stage) stage="$2" ;;
        --dir) dir="$2" ;;
        --features) features="$2" ;;
        --toolchain) toolchain="$2" ;;
        --components) components="$2" ;;
        --unsafe-policy) unsafe_policy="$2" ;;
        --proptest-cases) proptest_cases="$2" ;;
        --mutants-version) mutants_version="$2" ;;
        --mutants-jobs) mutants_jobs="$2" ;;
        --mutants-timeout) mutants_timeout="$2" ;;
        --mutants-file) mutants_files+=("$2") ;;
        --mutants-in-diff) mutants_diff="$2" ;;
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
check_re "toolchain" "${toolchain:-stable}" '^[A-Za-z0-9][A-Za-z0-9._-]*$'
check_re "components" "$components" '^[A-Za-z0-9,_-]*$'
check_re "features" "$features" '^[A-Za-z0-9_,/ .:+-]*$'
check_re "proptest-cases" "$proptest_cases" '^[1-9][0-9]*$'
check_re "mutants-version" "$mutants_version" '^([0-9]+[.][0-9]+[.][0-9]+)?$'
check_re "mutants-jobs" "$mutants_jobs" '^[1-9][0-9]*$'
check_re "mutants-timeout" "$mutants_timeout" '^([1-9][0-9]*)?$'
case "$unsafe_policy" in
  forbid | document | off) ;;
  *) die "invalid unsafe-policy: $unsafe_policy (use forbid, document, or off)" ;;
esac

# record RESULT NAME DETAIL: one line on stderr and, when set, in the summary.
record() {
  printf '%s: %s %s\n' "$script" "$1" "$2" >&2
  if [ -n "$summary" ]; then
    printf -- '- **%s** %s: %s\n' "$1" "$2" "$3" >> "$summary"
  fi
}

feature_args=()
if [ "$all_features" -eq 1 ]; then
  feature_args+=(--all-features)
fi
if [ -n "$features" ]; then
  feature_args+=(--features "$(printf '%s' "$features" | tr ' ' ',')")
fi
if [ "$locked" -eq 1 ]; then
  feature_args+=(--locked)
fi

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

if [ "$stage" != "verdict" ] && [ ! -d "$dir" ]; then
  die "directory not found: $dir"
fi

fail=0

case "$stage" in
  setup)
    args=(rustup toolchain install "${toolchain:-stable}" --profile minimal)
    if [ -n "$components" ]; then
      args+=(--component "$components")
    fi
    run_stage setup "${args[@]+"${args[@]}"}" || fail=1
    if [ "$fail" -eq 0 ]; then
      run_stage setup-default rustup default "${toolchain:-stable}" || fail=1
    fi
    ;;
  fmt)
    run_stage fmt cargo fmt --all -- --check || fail=1
    ;;
  clippy)
    run_stage clippy cargo clippy --all-targets ${feature_args[@]+"${feature_args[@]}"} -- -D warnings || fail=1
    ;;
  check)
    # Warnings are errors, so type and lint drift cannot hide in a log.
    export RUSTFLAGS="${RUSTFLAGS:-} -D warnings"
    run_stage check cargo check --all-targets ${feature_args[@]+"${feature_args[@]}"} || fail=1
    ;;
  unsafe)
    # shellcheck source-path=SCRIPTDIR
    # shellcheck source=lib/rust-unsafe-scan.sh
    . "$(cd "$(dirname "$0")" && pwd)/lib/rust-unsafe-scan.sh"
    if [ "$unsafe_policy" = "off" ]; then
      record SKIP unsafe "unsafe-policy is off"
    elif rust_unsafe_scan "$dir" "$unsafe_policy"; then
      record PASS unsafe "policy $unsafe_policy"
    else
      record FAIL unsafe "policy $unsafe_policy"
      fail=1
    fi
    ;;
  test)
    run_stage test cargo test ${feature_args[@]+"${feature_args[@]}"} || fail=1
    ;;
  proptest)
    if ! grep -R -E '^[[:space:]]*(proptest([.[:space:]=]|$)|\[[a-z-]*dependencies\.proptest\])' --include=Cargo.toml \
      --exclude-dir=target --exclude-dir=.git --exclude-dir=.agent-ops-kit "$dir" > /dev/null 2>&1; then
      record FAIL proptest "proptest is enabled but no Cargo.toml lists a proptest dependency"
      fail=1
    else
      export PROPTEST_CASES="$proptest_cases"
      run_stage proptest cargo test ${feature_args[@]+"${feature_args[@]}"} || fail=1
    fi
    ;;
  miri)
    run_stage miri cargo "+${toolchain:-nightly}" miri test ${feature_args[@]+"${feature_args[@]}"} || fail=1
    ;;
  install-mutants)
    [ -n "$mutants_version" ] || die "install-mutants needs --mutants-version"
    run_stage install-mutants cargo install cargo-mutants --locked --version "$mutants_version" || fail=1
    ;;
  mutants)
    args=(cargo mutants --jobs "$mutants_jobs")
    if [ -n "$mutants_timeout" ]; then
      args+=(--timeout "$mutants_timeout")
    fi
    if [ -n "$mutants_diff" ]; then
      case "$mutants_diff" in
        /*) ;;
        *) mutants_diff="$PWD/$mutants_diff" ;;
      esac
      [ -f "$mutants_diff" ] || die "diff file not found: $mutants_diff"
      args+=(--in-diff "$mutants_diff")
    fi
    for g in ${mutants_files[@]+"${mutants_files[@]}"}; do
      args+=(--file "$g")
    done
    args+=(${feature_args[@]+"${feature_args[@]}"})
    # Any non-zero exit fails: missed mutants (2), timeouts (3), or a failing
    # baseline (4) all mean the tests do not pin the behavior.
    run_stage mutants "${args[@]+"${args[@]}"}" || fail=1
    ;;
  verdict)
    if [ -n "$summary" ]; then
      printf '%s\n' '### Rust verification' >> "$summary"
    fi
    for name in static test proptest miri mutants; do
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
