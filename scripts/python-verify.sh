#!/usr/bin/env bash
# Deterministic verification stages for a Python consumer repository. The
# reusable workflow .github/workflows/python-verify.yml runs one stage per step
# so the same commands run locally and in CI. Every stage fails closed: a failed
# command, a missing tool, or an invalid option exits non-zero. Bash 3.2
# compatible.
set -euo pipefail

script="python-verify"

usage() {
  cat <<'USAGE'
Usage: scripts/python-verify.sh --stage STAGE [options]

Stages:
  install     pip install ruff, mypy, pytest, the project, and opt-in tools.
  format      ruff format --check .
  lint        ruff check .
  typecheck   mypy --strict (see --mypy-strict, --mypy-target)
  test        pytest
  hypothesis  pytest with a fixed Hypothesis seed; fails if hypothesis is not a dependency
  mutants     mutmut run, then fail on any survived, timed out, or suspicious mutant
  verdict     Combine job results from RESULT_<NAME> and ENABLE_<NAME> env vars

Options:
  --dir DIR               Project directory [default .]
  --ruff-version V        ruff version for install [default: latest]
  --mypy-version V        mypy version for install [default: latest]
  --pytest-version V      pytest version for install [default: latest]
  --requirements FILE     pip install -r FILE (relative to --dir), for install
  --install-project       pip install -e . after the tools, for install
  --extras LIST           Comma separated extras for --install-project
  --with-hypothesis       Also install hypothesis, for install
  --with-mutmut V         Also install mutmut V, an exact x.y.z version, for install
  --mypy-strict BOOL      Pass --strict to mypy [default true]
  --mypy-target PATH      Path mypy checks [default .]
  --hypothesis-seed N     Seed for the hypothesis stage [default 0]
  --mutants-paths PATH    mutmut --paths-to-mutate; empty uses the project's mutmut config
  --summary FILE          Append a result line [default $GITHUB_STEP_SUMMARY when set]
  -h, --help

Exit codes: 0 stage passed, 1 stage failed, 2 usage or option error.
USAGE
}

die() { printf '%s: %s\n' "$script" "$1" >&2; exit "${2:-2}"; }

stage=""
dir="."
ruff_version=""
mypy_version=""
pytest_version=""
requirements=""
install_project=0
extras=""
with_hypothesis=0
with_mutmut=""
mypy_strict="true"
mypy_target="."
hypothesis_seed="0"
mutants_paths=""
summary="${GITHUB_STEP_SUMMARY:-}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h | --help) usage; exit 0 ;;
    --install-project) install_project=1; shift ;;
    --with-hypothesis) with_hypothesis=1; shift ;;
    --stage | --dir | --ruff-version | --mypy-version | --pytest-version | \
      --requirements | --extras | --with-mutmut | --mypy-strict | --mypy-target | \
      --hypothesis-seed | --mutants-paths | --summary)
      [ "$#" -ge 2 ] || die "$1 needs a value"
      case "$1" in
        --stage) stage="$2" ;;
        --dir) dir="$2" ;;
        --ruff-version) ruff_version="$2" ;;
        --mypy-version) mypy_version="$2" ;;
        --pytest-version) pytest_version="$2" ;;
        --requirements) requirements="$2" ;;
        --extras) extras="$2" ;;
        --with-mutmut) with_mutmut="$2" ;;
        --mypy-strict) mypy_strict="$2" ;;
        --mypy-target) mypy_target="$2" ;;
        --hypothesis-seed) hypothesis_seed="$2" ;;
        --mutants-paths) mutants_paths="$2" ;;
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
version_re='^([0-9]+([.][0-9]+){1,2})?$'
check_re "ruff-version" "$ruff_version" "$version_re"
check_re "mypy-version" "$mypy_version" "$version_re"
check_re "pytest-version" "$pytest_version" "$version_re"
check_re "with-mutmut" "$with_mutmut" '^([0-9]+[.][0-9]+[.][0-9]+)?$'
check_re "extras" "$extras" '^[A-Za-z0-9,_.-]*$'
check_re "requirements" "$requirements" '^[A-Za-z0-9_./-]*$'
check_re "mypy-target" "$mypy_target" '^[A-Za-z0-9_./-]+$'
check_re "mutants-paths" "$mutants_paths" '^[A-Za-z0-9_./,-]*$'
check_re "hypothesis-seed" "$hypothesis_seed" '^[0-9]+$'
case "$mypy_strict" in
  true | false) ;;
  *) die "invalid mypy-strict: $mypy_strict (use true or false)" ;;
esac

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

# pin NAME VERSION: prints NAME==VERSION, or NAME alone when VERSION is empty.
pin() {
  if [ -n "$2" ]; then printf '%s==%s' "$1" "$2"; else printf '%s' "$1"; fi
}

if [ "$stage" != "verdict" ] && [ ! -d "$dir" ]; then
  die "directory not found: $dir"
fi

fail=0

case "$stage" in
  install)
    pkgs=("$(pin ruff "$ruff_version")" "$(pin mypy "$mypy_version")" "$(pin pytest "$pytest_version")")
    if [ "$with_hypothesis" -eq 1 ]; then
      pkgs+=(hypothesis)
    fi
    if [ -n "$with_mutmut" ]; then
      pkgs+=("mutmut==$with_mutmut")
    fi
    run_stage install-tools python -m pip install "${pkgs[@]+"${pkgs[@]}"}" || fail=1
    if [ "$fail" -eq 0 ] && [ -n "$requirements" ]; then
      run_stage install-requirements python -m pip install -r "$requirements" || fail=1
    fi
    if [ "$fail" -eq 0 ] && [ "$install_project" -eq 1 ]; then
      target="."
      if [ -n "$extras" ]; then
        target=".[$extras]"
      fi
      run_stage install-project python -m pip install -e "$target" || fail=1
    fi
    ;;
  format)
    run_stage format ruff format --check . || fail=1
    ;;
  lint)
    run_stage lint ruff check . || fail=1
    ;;
  typecheck)
    args=(mypy)
    if [ "$mypy_strict" = "true" ]; then
      args+=(--strict)
    fi
    args+=("$mypy_target")
    run_stage typecheck "${args[@]+"${args[@]}"}" || fail=1
    ;;
  test)
    run_stage test pytest || fail=1
    ;;
  hypothesis)
    if ! grep -R -i -E '(^|[^A-Za-z0-9_-])hypothesis([^A-Za-z0-9_-]|$)' \
      --include=pyproject.toml --include='requirements*.txt' --include=setup.cfg --include=setup.py \
      --include=tox.ini --include=Pipfile \
      --exclude-dir=.venv --exclude-dir=.git --exclude-dir=.agent-ops-kit --exclude-dir=node_modules \
      "$dir" > /dev/null 2>&1; then
      record FAIL hypothesis "hypothesis is enabled but no dependency file lists hypothesis"
      fail=1
    else
      # A fixed seed makes a failure reproducible. An unknown option fails
      # closed when the hypothesis pytest plugin is not installed.
      run_stage hypothesis pytest "--hypothesis-seed=$hypothesis_seed" || fail=1
    fi
    ;;
  mutants)
    args=(mutmut run)
    if [ -n "$mutants_paths" ]; then
      args+=(--paths-to-mutate "$mutants_paths")
    fi
    run_stage mutants "${args[@]+"${args[@]}"}" || fail=1
    # A mutmut exit code can miss survivors depending on the version, so the
    # result list is checked as well: anything not killed fails the stage.
    if [ "$fail" -eq 0 ]; then
      results_rc=0
      results_out="$(cd "$dir" && mutmut results 2>&1)" || results_rc=$?
      if [ "$results_rc" -ne 0 ]; then
        record FAIL mutants-results "mutmut results exit $results_rc"
        fail=1
      elif printf '%s\n' "$results_out" | grep -q -i -E 'survived|timed out|timeout|suspicious'; then
        record FAIL mutants-results "mutants were not killed"
        printf '%s\n' "$results_out" >&2
        fail=1
      else
        record PASS mutants-results "no surviving mutants"
      fi
    fi
    ;;
  verdict)
    if [ -n "$summary" ]; then
      printf '%s\n' '### Python verification' >> "$summary"
    fi
    for name in static test hypothesis mutants; do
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
