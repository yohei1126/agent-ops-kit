#!/usr/bin/env bash
# Tests for scripts/python-verify.sh. Most cases use fake ruff, mypy, pytest,
# mutmut, and python commands on PATH, so they need no Python tooling. Cases
# that run the real tools against the fixture projects under
# scripts/tests/fixtures/python-verify run only when ruff, mypy, pytest, and
# hypothesis are installed and PYTHON_VERIFY_REAL_TOOLS is not 0. The real
# mutmut case also needs mutmut. Bash 3.2 compatible.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
tool="$repo_root/scripts/python-verify.sh"
fixtures="$repo_root/scripts/tests/fixtures/python-verify"

pass=0
fail=0
work_tmp="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/python-verify.XXXXXX")" && pwd -P)"
fake_bin="$work_tmp/bin"
argv_file="$work_tmp/argv"
summary="$work_tmp/summary.md"
err_file="$work_tmp/stderr"
mkdir -p "$fake_bin"
trap 'rm -rf "$work_tmp"' EXIT

ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }

# The fakes log their name and arguments, print FAKE_OUT when set, then exit
# with FAKE_RC (default 0).
cat > "$fake_bin/ruff" <<'EOF'
#!/usr/bin/env bash
{ printf '%s' "$(basename "$0")"; if [ "$#" -gt 0 ]; then printf ' %s' "$*"; fi; printf '\n'; } >> "${FAKE_ARGV:-/dev/null}"
if [ -n "${FAKE_OUT:-}" ]; then printf '%s\n' "$FAKE_OUT"; fi
exit "${FAKE_RC:-0}"
EOF
for name in mypy pytest mutmut python; do cp "$fake_bin/ruff" "$fake_bin/$name"; done
chmod +x "$fake_bin"/*

# run_fake ARGS...: runs the tool with fakes first on PATH; sets rc.
run_fake() {
  : > "$argv_file"
  : > "$summary"
  rc=0
  PATH="$fake_bin:$PATH" FAKE_ARGV="$argv_file" \
    bash "$tool" --summary "$summary" "$@" > /dev/null 2> "$err_file" || rc=$?
}

# expect NAME WANT_RC WANT_ARGV: checks the exit code and the logged command lines.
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

work="$work_tmp/project"
mkdir -p "$work"

run_fake --stage format --dir "$work"
expect "1: format checks formatting" 0 "ruff format --check ."

run_fake --stage lint --dir "$work"
expect "2: lint runs ruff check" 0 "ruff check ."

run_fake --stage typecheck --dir "$work"
expect "3: typecheck is strict by default" 0 "mypy --strict ."

run_fake --stage typecheck --dir "$work" --mypy-strict false --mypy-target src
expect "4: typecheck can drop strict and change the target" 0 "mypy src"

run_fake --stage test --dir "$work"
expect "5: test runs pytest" 0 "pytest"

rc=0
: > "$argv_file"
PATH="$fake_bin:$PATH" FAKE_ARGV="$argv_file" FAKE_RC=1 bash "$tool" --stage test --dir "$work" --summary "$summary" > /dev/null 2> "$err_file" || rc=$?
rc_is "6: a failing pytest fails the stage" 1
summary_has "6: failure is recorded in the summary" 'FAIL\*\* test'

rc=0
PATH="$work_tmp/empty:/usr/bin:/bin" bash "$tool" --stage format --dir "$work" --summary "$summary" > /dev/null 2> "$err_file" || rc=$?
rc_is "7: a missing tool fails the stage" 1

# install: tools first, then requirements, then the project.
run_fake --stage install --dir "$work"
expect "8: install pins nothing by default" 0 "python -m pip install ruff mypy pytest"
run_fake --stage install --dir "$work" --ruff-version 0.9.1 --mypy-version 1.14 --pytest-version 8.3.4 \
  --with-hypothesis --with-mutmut 2.5.1 --requirements requirements.txt --install-project --extras test,dev
expect "9: install pins versions and installs requirements and the project" 0 \
  "python -m pip install ruff==0.9.1 mypy==1.14 pytest==8.3.4 hypothesis mutmut==2.5.1
python -m pip install -r requirements.txt
python -m pip install -e .[test,dev]"
rc=0
: > "$argv_file"
PATH="$fake_bin:$PATH" FAKE_ARGV="$argv_file" FAKE_RC=1 bash "$tool" --stage install --dir "$work" --requirements r.txt --summary "$summary" > /dev/null 2> "$err_file" || rc=$?
rc_is "10: a failed tool install stops before the requirements" 1
if [ "$(wc -l < "$argv_file" | tr -d ' ')" = 1 ]; then ok "10: only one command ran"; else bad "10: commands" "$(cat "$argv_file")"; fi

# hypothesis needs a hypothesis dependency, and uses a fixed seed.
mkdir -p "$work_tmp/with-h" "$work_tmp/without-h" "$work_tmp/req-h"
printf '[project]\nname = "x"\n[project.optional-dependencies]\ntest = ["hypothesis>=6"]\n' > "$work_tmp/with-h/pyproject.toml"
printf '[project]\nname = "x"\n' > "$work_tmp/without-h/pyproject.toml"
printf 'pytest\nhypothesis==6.100.0\n' > "$work_tmp/req-h/requirements-dev.txt"
run_fake --stage hypothesis --dir "$work_tmp/with-h" --hypothesis-seed 7
expect "11: hypothesis runs pytest with the seed" 0 "pytest --hypothesis-seed=7"
run_fake --stage hypothesis --dir "$work_tmp/req-h"
expect "12: hypothesis in a requirements file counts, seed defaults to 0" 0 "pytest --hypothesis-seed=0"
run_fake --stage hypothesis --dir "$work_tmp/without-h"
rc_is "13: hypothesis without a hypothesis dependency fails" 1
summary_has "13: the reason is recorded" 'no dependency file lists hypothesis'

# mutants: mutmut run, then the results must have no survivors.
run_fake --stage mutants --dir "$work"
expect "14: mutants runs mutmut and reads the results" 0 "mutmut run
mutmut results"
run_fake --stage mutants --dir "$work" --mutants-paths 'src,lib/calc.py'
expect "15: mutants passes the paths" 0 "mutmut run --paths-to-mutate src,lib/calc.py
mutmut results"
rc=0
: > "$argv_file"
PATH="$fake_bin:$PATH" FAKE_ARGV="$argv_file" FAKE_RC=2 bash "$tool" --stage mutants --dir "$work" --summary "$summary" > /dev/null 2> "$err_file" || rc=$?
rc_is "16: mutmut exit 2 (survived mutants) fails the stage" 1
rc=0
: > "$summary"
PATH="$fake_bin:$PATH" FAKE_ARGV="$argv_file" FAKE_OUT='Survived 🙁 (1)' bash "$tool" --stage mutants --dir "$work" --summary "$summary" > /dev/null 2> "$err_file" || rc=$?
rc_is "17: a survivor in the results fails even when mutmut run exits 0" 1
summary_has "17: the results failure is recorded" 'mutants were not killed'

# Invalid options fail with exit 2 before any command runs.
for case_args in \
  "--stage format --ruff-version 1;rm" \
  "--stage install --mypy-version latest" \
  "--stage install --with-mutmut 2.5" \
  "--stage install --extras a;b" \
  "--stage install --requirements \$(id)" \
  "--stage typecheck --mypy-strict maybe" \
  "--stage typecheck --mypy-target a;b" \
  "--stage hypothesis --hypothesis-seed x" \
  "--stage mutants --mutants-paths a;b" \
  "--stage bogus" \
  "--stage format --nope" \
  "--stage" \
  ""; do
  # shellcheck disable=SC2086
  run_fake --dir "$work" $case_args
  if [ "$rc" -eq 2 ] && [ ! -s "$argv_file" ]; then ok "18: rejects [$case_args]"; else bad "18: [$case_args]" "rc=$rc argv=$(cat "$argv_file")"; fi
done
run_fake --stage format --dir "$work_tmp/no-such-dir"
rc_is "18: a missing directory is a usage error" 2

# Verdict: every enabled stage must report success; disabled stages must be skipped.
verdict() {
  : > "$summary"
  rc=0
  env -i PATH="$PATH" "$@" bash "$tool" --stage verdict --summary "$summary" > /dev/null 2> "$err_file" || rc=$?
}
verdict RESULT_STATIC=success RESULT_TEST=success RESULT_HYPOTHESIS=skipped
rc_is "19: verdict passes when required jobs pass and optional jobs are skipped" 0
verdict RESULT_STATIC=success RESULT_TEST=failure
rc_is "20: a failed required job fails the verdict" 1
verdict RESULT_STATIC=success
rc_is "21: a missing required result fails closed" 1
verdict RESULT_STATIC=success RESULT_TEST=success ENABLE_HYPOTHESIS=true RESULT_HYPOTHESIS=skipped
rc_is "22: an enabled job that was skipped fails the verdict" 1
verdict RESULT_STATIC=success RESULT_TEST=success ENABLE_MUTANTS=true RESULT_MUTANTS=success
rc_is "23: an enabled job that passed is accepted" 0
verdict RESULT_STATIC=success RESULT_TEST=success RESULT_MUTANTS=cancelled
rc_is "24: a job that ran although disabled fails the verdict" 1
summary_has "24: the verdict summary names the problem" 'not enabled but job result is cancelled'

# Real tools against the fixtures.
have_real=0
if [ "${PYTHON_VERIFY_REAL_TOOLS:-1}" != 0 ] && command -v ruff > /dev/null 2>&1 \
  && command -v mypy > /dev/null 2>&1 && command -v pytest > /dev/null 2>&1 \
  && python3 -c 'import hypothesis' > /dev/null 2>&1; then
  have_real=1
fi
if [ "$have_real" -eq 1 ]; then
  # Fixtures run from a copy so tool caches never land in the repository.
  cp -R "$fixtures" "$work_tmp/fixtures"
  real() {
    rc=0
    : > "$summary"
    bash "$tool" --summary "$summary" "$@" > /dev/null 2> "$err_file" || rc=$?
  }
  fx="$work_tmp/fixtures"
  real --stage format --dir "$fx/plain"; rc_is "25: real format passes the plain fixture" 0
  real --stage lint --dir "$fx/plain"; rc_is "26: real lint passes the plain fixture" 0
  real --stage typecheck --dir "$fx/plain"; rc_is "27: real typecheck passes the plain fixture" 0
  real --stage test --dir "$fx/plain"; rc_is "28: real test passes the plain fixture" 0
  real --stage format --dir "$fx/bad-format"; rc_is "29: real format fails the bad-format fixture" 1
  real --stage lint --dir "$fx/bad-lint"; rc_is "30: real lint fails the bad-lint fixture" 1
  real --stage typecheck --dir "$fx/bad-mypy"; rc_is "31: real typecheck fails the bad-mypy fixture" 1
  real --stage test --dir "$fx/bad-test"; rc_is "32: real test fails the bad-test fixture" 1
  real --stage hypothesis --dir "$fx/good"; rc_is "33: real hypothesis passes the good fixture" 0
  real --stage hypothesis --dir "$fx/plain"; rc_is "34: real hypothesis fails a project without hypothesis" 1
  if command -v mutmut > /dev/null 2>&1; then
    real --stage mutants --dir "$fx/good"; rc_is "35: real mutmut passes the good fixture" 0
    real --stage mutants --dir "$fx/weak-tests"; rc_is "36: real mutmut fails when mutants survive" 1
  else
    printf 'skip real mutmut cases (mutmut missing)\n'
  fi
else
  printf 'skip real tool cases (ruff, mypy, pytest, or hypothesis missing, or PYTHON_VERIFY_REAL_TOOLS=0)\n'
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
