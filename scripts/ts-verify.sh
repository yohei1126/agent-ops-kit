#!/usr/bin/env bash
# Deterministic verification stages for a TypeScript or JavaScript consumer
# repository. The reusable workflow .github/workflows/ts-verify.yml runs one
# stage per step so the same commands run locally and in CI. Every stage fails
# closed: a failed command, a missing tool, or an invalid option exits non-zero.
# Bash 3.2 compatible.
# shellcheck disable=SC2016
set -euo pipefail

script="ts-verify"

usage() {
  cat <<'USAGE'
Usage: scripts/ts-verify.sh --stage STAGE [options]

Stages:
  setup      Install locked dependencies with the selected package manager
  typecheck  run node_modules/.bin/tsc --noEmit --strict
  lint       run the package.json lint script
  format     run the package.json format:check script
  test       run the package.json test script
  property   run tests with FC_NUM_RUNS set; requires fast-check
  mutation   run Stryker; requires @stryker-mutator/core and JSON config
  verdict    Combine job results from RESULT_<NAME> and ENABLE_<NAME> env vars

Options:
  --dir DIR               Project directory [default .]
  --package-manager PM    npm (default), pnpm, or yarn. npm uses npm ci;
                          pnpm uses install --frozen-lockfile; Yarn 2+ uses
                          install --immutable. pnpm and yarn need an exact
                          packageManager entry in package.json.
  --fast-check-runs N     FC_NUM_RUNS for the property stage [default 256]
  --mutation-break N      Stryker mutation-score break threshold [default 100]
  --summary FILE          Append a result line [default $GITHUB_STEP_SUMMARY when set]
  -h, --help

Exit codes: 0 stage passed, 1 stage failed, 2 usage or option error.
USAGE
}

die() { printf '%s: %s\n' "$script" "$1" >&2; exit "${2:-2}"; }

stage=""
dir="."
package_manager="npm"
fast_check_runs="256"
mutation_break="100"
summary="${GITHUB_STEP_SUMMARY:-}"

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h | --help) usage; exit 0 ;;
    --stage | --dir | --package-manager | --fast-check-runs | --mutation-break | --summary)
      [ "$#" -ge 2 ] || die "$1 needs a value"
      case "$1" in
        --stage) stage="$2" ;;
        --dir) dir="$2" ;;
        --package-manager) package_manager="$2" ;;
        --fast-check-runs) fast_check_runs="$2" ;;
        --mutation-break) mutation_break="$2" ;;
        --summary) summary="$2" ;;
      esac
      shift 2
      ;;
    *) die "unknown option: $1" ;;
  esac
done

[ -n "$stage" ] || { usage >&2; exit 2; }

check_re() {
  [[ "$2" =~ $3 ]] || die "invalid $1: $2"
}
case "$package_manager" in
  npm | pnpm | yarn) ;;
  *) die "invalid package-manager: $package_manager (use npm, pnpm, or yarn)" ;;
esac
check_re "fast-check-runs" "$fast_check_runs" '^[1-9][0-9]*$'
check_re "mutation-break" "$mutation_break" '^(100|[1-9]|[1-9][0-9])$'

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

if [ "$stage" != "verdict" ] && [ ! -d "$dir" ]; then
  die "directory not found: $dir"
fi

package_json="$dir/package.json"

# json_has_script NAME: true when package.json has scripts.NAME. Values travel
# through the environment, never through JavaScript string interpolation.
json_has_script() {
  TS_VERIFY_PACKAGE_JSON="$package_json" TS_VERIFY_NAME="$1" node -e '
const fs = require("fs");
const pkg = JSON.parse(fs.readFileSync(process.env.TS_VERIFY_PACKAGE_JSON, "utf8"));
process.exit(pkg.scripts && Object.prototype.hasOwnProperty.call(pkg.scripts, process.env.TS_VERIFY_NAME) ? 0 : 1);
' > /dev/null 2>&1
}

# json_has_dependency NAME: true when package.json lists NAME in any dependency table.
json_has_dependency() {
  TS_VERIFY_PACKAGE_JSON="$package_json" TS_VERIFY_NAME="$1" node -e '
const fs = require("fs");
const pkg = JSON.parse(fs.readFileSync(process.env.TS_VERIFY_PACKAGE_JSON, "utf8"));
for (const table of ["dependencies", "devDependencies", "peerDependencies", "optionalDependencies"]) {
  if (pkg[table] && Object.prototype.hasOwnProperty.call(pkg[table], process.env.TS_VERIFY_NAME)) process.exit(0);
}
process.exit(1);
' > /dev/null 2>&1
}

# exact_package_manager_pin: true when packageManager names the selected manager
# at one exact semantic version, with an optional corepack integrity hash.
# corepack uses that pin, so the install does not resolve a floating
# package-manager version.
exact_package_manager_pin() {
  TS_VERIFY_PACKAGE_JSON="$package_json" TS_VERIFY_PM="$package_manager" node -e '
const fs = require("fs");
const pkg = JSON.parse(fs.readFileSync(process.env.TS_VERIFY_PACKAGE_JSON, "utf8"));
const value = typeof pkg.packageManager === "string" ? pkg.packageManager : "";
const escaped = process.env.TS_VERIFY_PM.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
const re = new RegExp("^" + escaped + "@[0-9]+\\.[0-9]+\\.[0-9]+(\\+sha(224|256|384|512)\\.[0-9a-f]+)?$");
process.exit(re.test(value) ? 0 : 1);
' > /dev/null 2>&1
}

require_dependency() {
  local stage_name="$1" dependency="$2"
  if json_has_dependency "$dependency"; then
    return 0
  fi
  record FAIL "$stage_name" "$dependency is enabled but package.json does not list that dependency"
  return 1
}

require_script() {
  local stage_name="$1" script_name="$2"
  if json_has_script "$script_name"; then
    return 0
  fi
  record FAIL "$stage_name" "package.json has no scripts.$script_name entry"
  return 1
}

# run_local_bin NAME BIN ARGS...: runs a binary installed in node_modules.
# Unlike npx or a package-manager exec command, this never downloads a floating
# package when the local install is missing or incomplete.
run_local_bin() {
  local stage_name="$1" bin="$2"
  shift 2
  if [ ! -x "$dir/node_modules/.bin/$bin" ]; then
    record FAIL "$stage_name" "node_modules/.bin/$bin is missing; run the setup stage first"
    return 1
  fi
  run_stage "$stage_name" "node_modules/.bin/$bin" "$@"
}

# write_mutation_config OUT: reads the consumer's JSON Stryker configuration and
# writes a copy whose complete thresholds object uses --mutation-break as break.
# JSON keeps this transformation deterministic. JavaScript configuration files are
# programming language input, so this small verifier intentionally does not execute
# them merely to change one value.
write_mutation_config() {
  local source_config="$1" out_config="$2"
  TS_VERIFY_SOURCE_CONFIG="$source_config" TS_VERIFY_OUT_CONFIG="$out_config" \
    TS_VERIFY_BREAK="$mutation_break" node -e '
const fs = require("fs");
const config = JSON.parse(fs.readFileSync(process.env.TS_VERIFY_SOURCE_CONFIG, "utf8"));
if (!config || Array.isArray(config) || typeof config !== "object") process.exit(1);
const old = config.thresholds && typeof config.thresholds === "object" ? config.thresholds : {};
config.thresholds = {
  high: typeof old.high === "number" ? old.high : 80,
  low: typeof old.low === "number" ? old.low : 60,
  break: Number(process.env.TS_VERIFY_BREAK),
};
fs.writeFileSync(process.env.TS_VERIFY_OUT_CONFIG, JSON.stringify(config, null, 2) + "\n");
' > /dev/null 2>&1
}

# stryker_json_config: print the first supported JSON Stryker config in the project.
stryker_json_config() {
  local name
  for name in stryker.conf.json .stryker.conf.json stryker.config.json .stryker.config.json; do
    if [ -f "$dir/$name" ]; then
      printf '%s' "$dir/$name"
      return 0
    fi
  done
  return 1
}

fail=0

case "$stage" in
  setup)
    [ -f "$package_json" ] || die "package.json not found in: $dir"
    if [ "$package_manager" != "npm" ]; then
      if exact_package_manager_pin; then
        run_stage corepack corepack enable || fail=1
      else
        record FAIL setup "package.json needs an exact packageManager pin for $package_manager"
        fail=1
      fi
    fi
    if [ "$fail" -eq 0 ]; then
      case "$package_manager" in
        npm)
          if [ -f "$dir/package-lock.json" ]; then
            run_stage setup npm ci || fail=1
          else
            record FAIL setup "package-lock.json not found; npm ci needs the committed lockfile"
            fail=1
          fi
          ;;
        pnpm)
          if [ -f "$dir/pnpm-lock.yaml" ]; then
            run_stage setup pnpm install --frozen-lockfile || fail=1
          else
            record FAIL setup "pnpm-lock.yaml not found; frozen installation needs the committed lockfile"
            fail=1
          fi
          ;;
        yarn)
          if [ -f "$dir/yarn.lock" ]; then
            run_stage setup yarn install --immutable || fail=1
          else
            record FAIL setup "yarn.lock not found; immutable installation needs the committed lockfile"
            fail=1
          fi
          ;;
      esac
    fi
    ;;
  typecheck)
    if require_dependency typecheck typescript; then
      run_local_bin typecheck tsc --noEmit --strict || fail=1
    else
      fail=1
    fi
    ;;
  lint)
    if require_script lint lint; then
      run_stage lint "$package_manager" run lint || fail=1
    else
      fail=1
    fi
    ;;
  format)
    if require_script format format:check; then
      run_stage format "$package_manager" run format:check || fail=1
    else
      fail=1
    fi
    ;;
  test)
    if require_script test test; then
      run_stage test "$package_manager" run test || fail=1
    else
      fail=1
    fi
    ;;
  property)
    if ! require_dependency property fast-check; then
      fail=1
    elif ! require_script property test; then
      fail=1
    else
      export FC_NUM_RUNS="$fast_check_runs"
      run_stage property "$package_manager" run test || fail=1
    fi
    ;;
  mutation)
    if ! require_dependency mutation @stryker-mutator/core; then
      fail=1
    else
      mutation_source="$(stryker_json_config)" || mutation_source=""
      if [ -z "$mutation_source" ]; then
        record FAIL mutation "no JSON Stryker config found; add stryker.config.json"
        fail=1
      elif ! mkdir -p "$dir/.stryker-tmp" 2> /dev/null; then
        record FAIL mutation "cannot create .stryker-tmp"
        fail=1
      else
        mutation_config="$dir/.stryker-tmp/ts-verify-stryker-config.json"
        if ! write_mutation_config "$mutation_source" "$mutation_config"; then
          record FAIL mutation "cannot read the JSON Stryker config"
          fail=1
        else
          run_local_bin mutation stryker run ".stryker-tmp/ts-verify-stryker-config.json" || fail=1
        fi
        rm -f "$mutation_config"
      fi
    fi
    ;;
  verdict)
    if [ -n "$summary" ]; then
      printf '%s\n' '### TypeScript/JavaScript verification' >> "$summary"
    fi
    for name in static test property mutation; do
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
