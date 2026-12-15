#!/usr/bin/env bash
# Structure checks for .github/workflows/python-verify.yml, the reusable Python
# verification workflow. They are text checks that need no GitHub runner:
#   - the only trigger is workflow_call
#   - permissions are read-only
#   - every uses: line is a full commit SHA (or a local path)
#   - no run: block interpolates an expression, so inputs cannot inject shell
#   - the opt-in inputs default to false
#   - the verdict job always runs and needs every other job
#   - every --stage the workflow passes exists in scripts/python-verify.sh
# The checks also run against broken copies to prove each one can fail.
# Bash 3.2 compatible.
# shellcheck disable=SC2016
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
workflow="$repo_root/.github/workflows/python-verify.yml"
tool="$repo_root/scripts/python-verify.sh"

pass=0
fail=0
work_tmp="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/python-verify-wf.XXXXXX")" && pwd -P)"
trap 'rm -rf "$work_tmp"' EXIT

ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }

# check_workflow FILE: prints one line per violation; empty output means clean.
check_workflow() {
  local f="$1"

  # Triggers: the keys one level under on: must be exactly workflow_call.
  awk '
    /^on:/ { in_on = 1; next }
    /^[^ #]/ { in_on = 0 }
    in_on && /^  [A-Za-z_]+:/ { gsub(/[ :]/, "", $0); if ($0 != "workflow_call") print "trigger other than workflow_call: " $0 }
  ' "$f"

  # Top-level permissions: contents read and nothing writable.
  if ! grep -Eq '^permissions:$' "$f" || ! grep -Eq '^  contents: read$' "$f"; then
    printf 'missing top-level permissions: contents: read\n'
  fi
  if grep -Eq '^[[:space:]]+[a-z-]+: write$' "$f"; then
    printf 'a write permission is granted\n'
  fi

  # uses: must be a full SHA or a local path.
  grep -E '^[[:space:]]*(-[[:space:]]+)?uses:' "$f" | while IFS= read -r line; do
    case "$line" in
      *'uses: ./'*) ;;
      *) printf '%s\n' "$line" | grep -Eq 'uses: [^ ]+@[0-9a-f]{40}( |$)' || printf 'uses is not pinned to a full SHA: %s\n' "$line" ;;
    esac
  done

  # No expression inside a run: block or a one-line run:.
  awk '
    function indent(s) { match(s, /^ */); return RLENGTH }
    {
      line = $0
      if (in_run && line !~ /^[[:space:]]*$/ && indent(line) <= run_indent) in_run = 0
      if (in_run && line ~ /\$\{\{/) printf "expression inside run block at line %d\n", NR
      if (line ~ /^[[:space:]]*(- )?run:/) {
        run_indent = indent(line)
        if (line ~ /\$\{\{/) printf "expression inside run at line %d\n", NR
        if (line ~ /run:[[:space:]]*[|>]/) in_run = 1
      }
    }
  ' "$f"

  # Opt-in inputs default to false.
  local name
  for name in hypothesis mutants; do
    awk -v n="$name" '
      $0 == "      " n ":" { found = 1; next }
      found && /default:/ { if ($2 != "false") print "input " n " does not default to false"; found = 0 }
    ' "$f"
  done

  # verdict: always() and needs every other job.
  local jobs job
  jobs="$(awk '/^jobs:/ { j = 1; next } j && /^  [a-z][a-z-]*:$/ { gsub(/[ :]/, "", $0); print }' "$f")"
  grep -Eq 'if: \$\{\{ always\(\) \}\}' "$f" || printf 'verdict lacks if: always()\n'
  for job in $jobs; do
    [ "$job" = "verdict" ] && continue
    awk -v j="$job" '/^  verdict:/ { v = 1 } v && $0 == "      - " j { found = 1 } END { exit !found }' "$f" \
      || printf 'verdict does not need %s\n' "$job"
  done
  printf '%s\n' "$jobs" | grep -qx verdict || printf 'no verdict job\n'

  # Every stage the workflow runs is a stage the script knows.
  grep -Eo -- '--stage "?[a-z$-]+"?' "$f" | sed -e 's/--stage //' -e 's/"//g' | sort -u | while IFS= read -r st; do
    [ "$st" = '$stage' ] && continue
    bash "$tool" --help | grep -Eq "^  $st( |$)" || printf 'unknown stage in workflow: %s\n' "$st"
  done
}

expect_clean() {
  local out
  out="$(check_workflow "$2")"
  if [ -z "$out" ]; then ok "$1"; else bad "$1" "$out"; fi
}

expect_violation() {
  local out
  out="$(check_workflow "$2")"
  if printf '%s\n' "$out" | grep -q -- "$3"; then ok "$1"; else bad "$1" "wanted [$3], got [$out]"; fi
}

expect_clean "1: the shipped workflow is clean" "$workflow"

# Every stage the static and test jobs run exists in the script.
for stage in install format lint typecheck test; do
  if bash "$tool" --help | grep -Eq "^  $stage( |$)"; then ok "2: static stage $stage exists"; else bad "2: stage $stage" "missing"; fi
done

# mutate NAME SED_EXPR: writes a broken copy to $work_tmp/NAME.yml.
mutate() {
  sed -e "$2" "$workflow" > "$work_tmp/$1.yml"
}

mutate trigger 's/^  workflow_call:$/  pull_request:\n  workflow_call:/'
expect_violation "3: an extra trigger is caught" "$work_tmp/trigger.yml" 'trigger other than workflow_call'

mutate perms 's/^  contents: read$/  contents: write/'
expect_violation "4: a write permission is caught" "$work_tmp/perms.yml" 'permissions\|write'

mutate pin 's#checkout@[0-9a-f]\{40\}#checkout@v5#'
expect_violation "5: an unpinned action is caught" "$work_tmp/pin.yml" 'not pinned'

mutate inject 's#^\(.*\)bash .agent-ops-kit/scripts/python-verify.sh --stage verdict#\1echo ${{ inputs.extras }}#'
expect_violation "6: an expression in a run line is caught" "$work_tmp/inject.yml" 'expression inside run'

mutate injectblock 's#^\(  *\)bash .agent-ops-kit/scripts/python-verify.sh --stage lint .*#\1echo ${{ inputs.extras }}#'
expect_violation "7: an expression in a run block is caught" "$work_tmp/injectblock.yml" 'expression inside run block'

mutate optin '/^      hypothesis:$/,/default:/ s/default: false/default: true/'
expect_violation "8: an opt-in input that defaults to true is caught" "$work_tmp/optin.yml" 'hypothesis does not default to false'

mutate always 's/if: \${{ always() }}/if: true/'
expect_violation "9: a verdict job without always() is caught" "$work_tmp/always.yml" 'always'

mutate needs 's/^      - mutants$/      - nothing/'
expect_violation "10: a verdict job that skips a job is caught" "$work_tmp/needs.yml" 'does not need mutants'

mutate stage 's/--stage verdict/--stage nonsense/'
expect_violation "11: an unknown stage is caught" "$work_tmp/stage.yml" 'unknown stage'

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
