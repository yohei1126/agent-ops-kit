#!/usr/bin/env bash
# weakening-guard.sh: fail when a change weakens verification compared with
# the merge base of a base revision and a head revision. Local git data only.
# Compatible with macOS bash 3.2 and Linux bash 5.
set -u

script_dir="$(cd "$(dirname "$0")" && pwd -P)"
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib/forbidden-paths.sh
. "$script_dir/lib/forbidden-paths.sh"

usage() {
  cat >&2 <<'USAGE'
Usage: scripts/weakening-guard.sh --base <rev> [--head <rev>] [--repo <dir>]

Compare merge-base(base, head) with head. Exit 0 when no weakening is found,
1 when weakening is found, and 2 for usage or tool errors. The maintainer can
override findings only by applying the pull request label that CI passes in
WEAKENING_GUARD_OVERRIDE_LABELS.
USAGE
}

base=""
head="HEAD"
repo="."
while [ "$#" -gt 0 ]; do
  case "$1" in
    --base)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      base="$2"; shift 2 ;;
    --head)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      head="$2"; shift 2 ;;
    --repo)
      [ "$#" -ge 2 ] || { usage; exit 2; }
      repo="$2"; shift 2 ;;
    -h|--help)
      usage; exit 0 ;;
    *)
      printf 'weakening-guard: unknown argument: %s\n' "$1" >&2
      usage
      exit 2 ;;
  esac
done
if [ -z "$base" ]; then
  printf 'weakening-guard: --base is required\n' >&2
  usage
  exit 2
fi
if [ ! -d "$repo" ]; then
  printf 'weakening-guard: ERROR repository directory does not exist: %s\n' "$repo" >&2
  exit 2
fi

command -v git >/dev/null 2>&1 || { printf 'weakening-guard: ERROR git is required\n' >&2; exit 2; }

wg_git() {
  git -C "$repo" -c core.hooksPath=/dev/null -c core.quotepath=off "$@"
}

tool_error() {
  printf 'weakening-guard: ERROR %s\n' "$1" >&2
  exit 2
}

work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/weakening-guard.XXXXXX")" || tool_error "cannot create a temporary directory"
trap 'rm -rf "$work_tmp"' EXIT
scan_blob="$work_tmp/blob"
changed_z="$work_tmp/changed.z"
findings=0

override=0
case ",${WEAKENING_GUARD_OVERRIDE_LABELS:-}," in
  *,weakening-override,*) override=1 ;;
esac

safe_path() {
  local p="$1"
  p=${p//$'\n'/\\n}
  p=${p//$'\r'/\\r}
  p=${p//$'\t'/\\t}
  printf '%s' "$p"
}

report() {
  # <signal> <path> <detail>
  local word="FAIL"
  [ "$override" -eq 1 ] && word="OVERRIDDEN"
  findings=$((findings + 1))
  printf 'weakening-guard: %s %s %s: %s\n' "$word" "$1" "$2" "$3"
}

count_re() {
  # <file> <ERE>: count matching occurrences, including several on one line.
  (grep -a -o -E -e "$2" "$1" 2>/dev/null || true) | wc -l | tr -d '[:space:]'
}

fixture_excluded() {
  case "$1" in
    scripts/tests/fixtures/weakening-guard/*) return 0 ;;
  esac
  return 1
}

# Test-definition expressions. The JavaScript expression intentionally does
# not count skipped or todo tests; those are suppression markers instead.
rust_test_re='#[[:space:]]*\[[[:space:]]*(test|tokio::test|rstest)'
python_test_re='^[[:space:]]*(async[[:space:]]+)?def[[:space:]]+test_'
go_test_re='^[[:space:]]*func[[:space:]]+Test'
js_test_re='(^|[^[:alnum:]_])(it|test)[[:space:]]*(\(|\.each[[:space:]]*\()'
shell_test_re='^[[:space:]]*(ok|bad|check|expect_status|expect_out|expect_err|expect_no_out|expect_var)[[:space:]]+[^[:space:]]'

suppression_markers='rust_ignore pytest_skip pytest_skipif unittest_skip pytest_skip_call go_skip xf_marker rust_allow noqa type_ignore eslint_disable js_skip'
scan_suppressions() {
  # <blob file> <encoded path> <rows file> <counts file>
  # One awk pass counts every suppression marker. pytest-skip is the broad
  # pytest mark count minus the skipif count, so the two markers stay distinct.
  awk -v path="$2" -v rows="$3" -v counts="$4" '
{
  rest = $0
  while (match(rest, /#[[:space:]]*\[[[:space:]]*ignore/)) { ci++; rest = substr(rest, RSTART + RLENGTH) }
  rest = $0
  while (match(rest, /pytest[.]mark[.]skip/)) { cpsb++; rest = substr(rest, RSTART + RLENGTH) }
  rest = $0
  while (match(rest, /pytest[.]mark[.]skipif/)) { cpsi++; rest = substr(rest, RSTART + RLENGTH) }
  rest = $0
  while (match(rest, /@unittest[.]skip/)) { cu++; rest = substr(rest, RSTART + RLENGTH) }
  rest = $0
  while (match(rest, /pytest[.]skip[[:space:]]*\(/)) { cpc++; rest = substr(rest, RSTART + RLENGTH) }
  rest = $0
  while (match(rest, /t[.]Skip[[:space:]]*\(/)) { cg++; rest = substr(rest, RSTART + RLENGTH) }
  rest = $0
  while (match(rest, /x[f]ail/)) { cx++; rest = substr(rest, RSTART + RLENGTH) }
  rest = $0
  while (match(rest, /#!?[[:space:]]*\[[[:space:]]*allow[[:space:]]*\(/)) { ca++; rest = substr(rest, RSTART + RLENGTH) }
  rest = $0
  while (match(rest, /#[[:space:]]*noqa/)) { cn++; rest = substr(rest, RSTART + RLENGTH) }
  rest = $0
  while (match(rest, /#[[:space:]]*type:[[:space:]]*ignore/)) { ct++; rest = substr(rest, RSTART + RLENGTH) }
  rest = $0
  while (match(rest, /eslint[-]disable/)) { ce++; rest = substr(rest, RSTART + RLENGTH) }
  rest = $0
  while (match(rest, /(^|[^[:alnum:]_])(it|test|describe)[[:space:]]*[.][[:space:]]*skip[[:space:]]*\(|(^|[^[:alnum:]_])xit[[:space:]]*\(|(^|[^[:alnum:]_])xdescribe[[:space:]]*\(/)) { cj++; rest = substr(rest, RSTART + RLENGTH) }
}
END {
  cps = cpsb - cpsi
  if (cps < 0) cps = 0
  if (ci > 0) printf "%s\t%s\t%s\n", path, "rust_ignore", ci >> rows
  if (cps > 0) printf "%s\t%s\t%s\n", path, "pytest_skip", cps >> rows
  if (cpsi > 0) printf "%s\t%s\t%s\n", path, "pytest_skipif", cpsi >> rows
  if (cu > 0) printf "%s\t%s\t%s\n", path, "unittest_skip", cu >> rows
  if (cpc > 0) printf "%s\t%s\t%s\n", path, "pytest_skip_call", cpc >> rows
  if (cg > 0) printf "%s\t%s\t%s\n", path, "go_skip", cg >> rows
  if (cx > 0) printf "%s\t%s\t%s\n", path, "xf_marker", cx >> rows
  if (ca > 0) printf "%s\t%s\t%s\n", path, "rust_allow", ca >> rows
  if (cn > 0) printf "%s\t%s\t%s\n", path, "noqa", cn >> rows
  if (ct > 0) printf "%s\t%s\t%s\n", path, "type_ignore", ct >> rows
  if (ce > 0) printf "%s\t%s\t%s\n", path, "eslint_disable", ce >> rows
  if (cj > 0) printf "%s\t%s\t%s\n", path, "js_skip", cj >> rows
  print ci + 0, cps + 0, cpsi + 0, cu + 0, cpc + 0, cg + 0, cx + 0, ca + 0, cn + 0, ct + 0, ce + 0, cj + 0 > counts
}
' "$1"
}

threshold_candidate() {
  case "$1" in
    .github/workflows/*|scripts/*|*.sh) return 0 ;;
  esac
  case "${1##*/}" in
    pyproject.toml|setup.cfg|.coveragerc|package.json|stryker.conf.*|stryker.config.*) return 0 ;;
  esac
  return 1
}

extract_thresholds() {
  # <blob file> <encoded path> <is stryker config> <output file>
  awk -v path="$2" -v stryker="$3" '
function emit(key, rest, v) {
  sub(/^[[:space:]]*[=:]?[[:space:]]*/, "", rest)
  if (match(rest, /[0-9]+([.][0-9]+)?/)) {
    v = substr(rest, RSTART, RLENGTH)
    print path "\t" key "\t" v
  }
}
function keyed(line, key, normal, pos) {
  pos = index(line, key)
  if (pos > 0) emit(normal, substr(line, pos + length(key)))
}
{
  line = $0
  keyed(line, "fail_under", "fail_under")
  keyed(line, "--cov-fail-under", "cov-fail-under")
  keyed(line, "--mutation-break", "mutation-break")
  keyed(line, "mutation-break", "mutation-break")
  keyed(line, "--threshold-efficacy", "threshold-efficacy")
  keyed(line, "--threshold-mcover", "threshold-mcover")
  keyed(line, "mutants-efficacy", "mutants-efficacy")
  keyed(line, "mutants-coverage", "mutants-coverage")
  if (match(line, /coverage[[:space:]]+minimum/)) {
    emit("coverage-minimum", substr(line, RSTART + RLENGTH))
  }
  if (stryker == 1) {
    keyed(line, "\"break\"", "threshold-break")
    keyed(line, "break:", "threshold-break")
    keyed(line, "\"low\"", "threshold-low")
    keyed(line, "low:", "threshold-low")
    keyed(line, "\"high\"", "threshold-high")
    keyed(line, "high:", "threshold-high")
  }
}
' "$1" >>"$4"
}

extract_deny_entries() {
  # <blob file> <encoded path> <output file>
  awk -v path="$2" '
function emit_quoted(line, list, rest, value) {
  rest = line
  while (match(rest, /"[^"]*"/)) {
    value = substr(rest, RSTART + 1, RLENGTH - 2)
    print path "\t" list "\t" value
    rest = substr(rest, RSTART + RLENGTH)
  }
}
function clean_object(line, value) {
  value = line
  gsub(/[[:space:]]+/, " ", value)
  gsub(/^[ ]+|[ ]+$/, "", value)
  return value
}
/^[[:space:]]*\[/ {
  section = $0
  gsub(/[[:space:]]/, "", section)
  in_advisories = (section == "[advisories]")
  in_licenses = (section == "[licenses]")
  in_ignore = 0
  in_exceptions = 0
  next
}
{
  line = $0
  if (in_advisories && line ~ /^[[:space:]]*ignore[[:space:]]*=/) in_ignore = 1
  if (in_licenses && line ~ /^[[:space:]]*exceptions[[:space:]]*=/) in_exceptions = 1
  if (in_ignore) {
    emit_quoted(line, "advisories-ignore")
    if (index(line, "]") > 0) in_ignore = 0
  }
  if (in_exceptions) {
    if (index(line, "{") > 0) {
      print path "\tlicenses-exceptions\t" clean_object(line)
    } else {
      emit_quoted(line, "licenses-exceptions")
    }
    if (index(line, "]") > 0) in_exceptions = 0
  }
}
' "$1" >>"$3"
}

scan_tree() {
  # <revision> <output prefix>; writes count, suppression, deny and threshold data.
  local rev="$1" out="$2"
  : >"$out.suppressions"
  : >"$out.deny"
  : >"$out.thresholds"
  if ! wg_git ls-tree -r -z --full-tree "$rev" >"$out.lstree" 2>/dev/null; then
    return 1
  fi
  (
    scan_failed=0
    test_total=0
    c_rust_ignore=0; c_pytest_skip=0; c_pytest_skipif=0; c_unittest_skip=0
    c_pytest_skip_call=0; c_go_skip=0; c_xf_marker=0; c_rust_allow=0
    c_noqa=0; c_type_ignore=0; c_eslint_disable=0; c_js_skip=0
    tab="$(printf '\t')"
    while IFS= read -r -d '' rec; do
      case "$rec" in
        *"$tab"*) ;;
        *) continue ;;
      esac
      meta=${rec%%"$tab"*}
      path=${rec#*"$tab"}
      case "$meta" in
        *" blob "*) ;;
        *) continue ;;
      esac
      fixture_excluded "$path" && continue
      if ! wg_git show "$rev:$path" >"$scan_blob" 2>/dev/null; then
        scan_failed=1
        continue
      fi

      case "$path" in
        *.rs) n="$(count_re "$scan_blob" "$rust_test_re")"; test_total=$((test_total + n)) ;;
        *.py) n="$(count_re "$scan_blob" "$python_test_re")"; test_total=$((test_total + n)) ;;
        *.go) n="$(count_re "$scan_blob" "$go_test_re")"; test_total=$((test_total + n)) ;;
        *.js|*.jsx|*.ts|*.tsx|*.mjs|*.cjs|*.mts|*.cts)
          n="$(count_re "$scan_blob" "$js_test_re")"; test_total=$((test_total + n)) ;;
      esac
      shell_test_file=0
      case "$path" in
        scripts/tests/*) shell_test_file=1 ;;
        *.sh)
          case "${path##*/}" in
            test_*.sh|*_test.sh) shell_test_file=1 ;;
          esac
          ;;
      esac
      if [ "$shell_test_file" -eq 1 ]; then
        n="$(count_re "$scan_blob" "$shell_test_re")"
        test_total=$((test_total + n))
      fi

      sp="$(safe_path "$path")"
      n_rust_ignore=0; n_pytest_skip=0; n_pytest_skipif=0; n_unittest_skip=0
      n_pytest_skip_call=0; n_go_skip=0; n_xf_marker=0; n_rust_allow=0
      n_noqa=0; n_type_ignore=0; n_eslint_disable=0; n_js_skip=0
      if scan_suppressions "$scan_blob" "$sp" "$out.suppressions" "$work_tmp/suppression-counts"; then
        IFS=' ' read -r n_rust_ignore n_pytest_skip n_pytest_skipif n_unittest_skip \
          n_pytest_skip_call n_go_skip n_xf_marker n_rust_allow n_noqa n_type_ignore \
          n_eslint_disable n_js_skip <"$work_tmp/suppression-counts"
      else
        scan_failed=1
      fi
      c_rust_ignore=$((c_rust_ignore + n_rust_ignore))
      c_pytest_skip=$((c_pytest_skip + n_pytest_skip))
      c_pytest_skipif=$((c_pytest_skipif + n_pytest_skipif))
      c_unittest_skip=$((c_unittest_skip + n_unittest_skip))
      c_pytest_skip_call=$((c_pytest_skip_call + n_pytest_skip_call))
      c_go_skip=$((c_go_skip + n_go_skip))
      c_xf_marker=$((c_xf_marker + n_xf_marker))
      c_rust_allow=$((c_rust_allow + n_rust_allow))
      c_noqa=$((c_noqa + n_noqa))
      c_type_ignore=$((c_type_ignore + n_type_ignore))
      c_eslint_disable=$((c_eslint_disable + n_eslint_disable))
      c_js_skip=$((c_js_skip + n_js_skip))

      case "${path##*/}" in
        deny.toml) extract_deny_entries "$scan_blob" "$sp" "$out.deny" ;;
      esac

      if threshold_candidate "$path"; then
        is_stryker=0
        case "${path##*/}" in
          stryker.conf.*|stryker.config.*) is_stryker=1 ;;
        esac
        extract_thresholds "$scan_blob" "$sp" "$is_stryker" "$out.thresholds"
      fi
    done <"$out.lstree"
    printf '%s\n' "$test_total" >"$out.test-count"
    printf '%s\n' "$c_rust_ignore" >"$out.count.rust_ignore"
    printf '%s\n' "$c_pytest_skip" >"$out.count.pytest_skip"
    printf '%s\n' "$c_pytest_skipif" >"$out.count.pytest_skipif"
    printf '%s\n' "$c_unittest_skip" >"$out.count.unittest_skip"
    printf '%s\n' "$c_pytest_skip_call" >"$out.count.pytest_skip_call"
    printf '%s\n' "$c_go_skip" >"$out.count.go_skip"
    printf '%s\n' "$c_xf_marker" >"$out.count.xf_marker"
    printf '%s\n' "$c_rust_allow" >"$out.count.rust_allow"
    printf '%s\n' "$c_noqa" >"$out.count.noqa"
    printf '%s\n' "$c_type_ignore" >"$out.count.type_ignore"
    printf '%s\n' "$c_eslint_disable" >"$out.count.eslint_disable"
    printf '%s\n' "$c_js_skip" >"$out.count.js_skip"
    [ "$scan_failed" -eq 0 ]
  )
}

extract_pyproject_sections() {
  # <revision> <path> <output file>
  if wg_git show "$1:$2" >"$scan_blob" 2>/dev/null; then
    awk '
/^[[:space:]]*\[/ {
  h = $0
  gsub(/[[:space:]]/, "", h)
  target = (h ~ /^\[tool\.(ruff|black|mypy|pytest|isort|flake8)(\.|\])/)
}
target { print }
' "$scan_blob" >"$3"
  else
    : >"$3"
  fi
}

extract_setup_sections() {
  # <revision> <path> <output file>
  if wg_git show "$1:$2" >"$scan_blob" 2>/dev/null; then
    awk '
/^[[:space:]]*\[/ {
  h = $0
  gsub(/[[:space:]]/, "", h)
  target = (h == "[flake8]" || h == "[mypy]" || h == "[tool:pytest]" || h == "[isort]")
}
target { print }
' "$scan_blob" >"$3"
  else
    : >"$3"
  fi
}

base_check="$(wg_git rev-parse --verify "$base^{commit}" 2>/dev/null)" || tool_error "unknown base revision: $base"
head_check="$(wg_git rev-parse --verify "$head^{commit}" 2>/dev/null)" || tool_error "unknown head revision: $head"
[ -n "$base_check" ] || tool_error "unknown base revision: $base"
[ -n "$head_check" ] || tool_error "unknown head revision: $head"
merge_base="$(wg_git merge-base "$base" "$head" 2>/dev/null)" || tool_error "no merge base for $base and $head"
[ -n "$merge_base" ] || tool_error "no merge base for $base and $head"
head_commit="$head_check"

if ! wg_git diff --name-only -z --no-renames "$merge_base" "$head_commit" >"$changed_z" 2>/dev/null; then
  tool_error "git diff failed"
fi

scan_tree "$merge_base" "$work_tmp/base" || tool_error "tree scan failed for the merge base"
scan_tree "$head_commit" "$work_tmp/head" || tool_error "tree scan failed for the head"
for f in "$work_tmp/base.test-count" "$work_tmp/head.test-count"; do
  [ -f "$f" ] || tool_error "tree scan failed"
done

base_tests="$(cat "$work_tmp/base.test-count")"
head_tests="$(cat "$work_tmp/head.test-count")"
if [ "$head_tests" -lt "$base_tests" ]; then
  report test-count "<tree>" "total test definitions decreased from $base_tests to $head_tests"
fi

# A control character in a changed path can hide workflow or lint-config
# matches in the inherited newline-oriented matcher. Report it with control
# characters escaped rather than emitting raw terminal control sequences.
if forbidden_paths_have_control_chars "$changed_z"; then
  control_path=""
  while IFS= read -r -d '' p; do
    case "$p" in
      *[[:cntrl:]]*) control_path="$p"; break ;;
    esac
  done <"$changed_z"
  [ -n "$control_path" ] || control_path="<unprintable>"
  report unsafe-path "$(safe_path "$control_path")" "control character in a changed path"
fi

workflow_re='(^|/)\.github/workflows/'
workflow_matches="$(forbidden_paths_matching_ere "$changed_z" "$workflow_re")"
if [ -n "$workflow_matches" ]; then
  printf '%s\n' "$workflow_matches" | while IFS= read -r p; do
    [ -n "$p" ] && printf '%s\n' "$p" >>"$work_tmp/workflow.paths"
  done
  while IFS= read -r p; do
    report workflow "$(safe_path "$p")" "workflow file changed"
  done <"$work_tmp/workflow.paths"
fi

lint_re='(^|/)(\.markdownlint[^/]*|\.eslintrc[^/]*|eslint\.config\.[^/]+|\.prettierrc[^/]*|prettier\.config\.[^/]+|\.ruff\.toml|ruff\.toml|rustfmt\.toml|\.rustfmt\.toml|clippy\.toml|\.clippy\.toml|\.flake8|\.shellcheckrc|biome\.json|biome\.jsonc|\.golangci\.yml|\.golangci\.yaml|\.golangci\.toml|\.pylintrc|mypy\.ini|\.stylelintrc[^/]*)$'
lint_matches="$(forbidden_paths_matching_ere "$changed_z" "$lint_re")"
: >"$work_tmp/lint.paths"
if [ -n "$lint_matches" ]; then
  printf '%s\n' "$lint_matches" | while IFS= read -r p; do
    case "$p" in
      scripts/tests/fixtures/*|"") ;;
      *) printf '%s\n' "$p" >>"$work_tmp/lint.paths" ;;
    esac
  done
  while IFS= read -r p; do
    report lint-config "$(safe_path "$p")" "lint or format configuration changed"
  done <"$work_tmp/lint.paths"
fi

# pyproject.toml and setup.cfg count only when their tool sections changed.
while IFS= read -r -d '' p; do
  case "$p" in
    scripts/tests/fixtures/*) continue ;;
  esac
  case "${p##*/}" in
    pyproject.toml)
      extract_pyproject_sections "$merge_base" "$p" "$work_tmp/pyproject.base"
      extract_pyproject_sections "$head_commit" "$p" "$work_tmp/pyproject.head"
      if ! cmp -s "$work_tmp/pyproject.base" "$work_tmp/pyproject.head"; then
        report lint-config "$(safe_path "$p")" "Python tool configuration section changed"
      fi
      ;;
    setup.cfg)
      extract_setup_sections "$merge_base" "$p" "$work_tmp/setup.base"
      extract_setup_sections "$head_commit" "$p" "$work_tmp/setup.head"
      if ! cmp -s "$work_tmp/setup.base" "$work_tmp/setup.head"; then
        report lint-config "$(safe_path "$p")" "Python lint or test configuration section changed"
      fi
      ;;
  esac
done <"$changed_z"

# Suppression totals are compared per marker. When a total increased, report
# each file whose count for that marker increased.
tab="$(printf '\t')"
for marker in $suppression_markers; do
  b="$(cat "$work_tmp/base.count.$marker")"
  h="$(cat "$work_tmp/head.count.$marker")"
  if [ "$h" -gt "$b" ]; then
    awk -F '\t' -v marker="$marker" '
FILENAME == ARGV[1] {
  if ($2 == marker) base[$1] = $3 + 0
  next
}
$2 == marker {
  old = (($1 in base) ? base[$1] : 0)
  if (($3 + 0) > old) print $1 "\t" old "\t" $3
}
' "$work_tmp/base.suppressions" "$work_tmp/head.suppressions" >"$work_tmp/suppression.increases"
    while IFS="$tab" read -r sp old new; do
      [ -n "$sp" ] || continue
      report suppression "$sp" "$marker occurrences increased from $old to $new"
    done <"$work_tmp/suppression.increases"
  fi
done

# deny.toml exception and ignore entries. A replacement is a new entry even
# when the number of entries stays the same. Report each affected list once.
awk -F '\t' '
FILENAME == ARGV[1] {
  key = $1 FS $2
  bcount[key]++
  bseen[$1 FS $2 FS $3] = 1
  next
}
{
  key = $1 FS $2
  hcount[key]++
  hp[key] = $1
  hl[key] = $2
  ekey = $1 FS $2 FS $3
  if (!(ekey in bseen) && !(ekey in entryreported)) {
    entryreported[ekey] = 1
    newdetail[key] = newdetail[key] "new entry: " $3 "; "
  }
}
END {
  for (key in hcount) {
    old = ((key in bcount) ? bcount[key] : 0)
    increased = (hcount[key] > old)
    hasnew = (key in newdetail)
    if (increased || hasnew) {
      detail = ""
      if (increased) detail = "entries increased from " old " to " hcount[key]
      if (hasnew) {
        if (detail != "") detail = detail "; "
        detail = detail newdetail[key]
      }
      print hp[key] "\t" hl[key] "\t" detail
    }
  }
}
' "$work_tmp/base.deny" "$work_tmp/head.deny" >"$work_tmp/deny.findings"
while IFS="$tab" read -r sp list detail; do
  [ -n "$sp" ] || continue
  report deny-exception "$sp" "$list: $detail"
done <"$work_tmp/deny.findings"

# Thresholds: use the lowest value for repeated occurrences of a key in one
# file, then compare the same key in the same file across the revisions.
sort -u "$work_tmp/base.thresholds" >"$work_tmp/base.thresholds.sorted" 2>/dev/null || cp "$work_tmp/base.thresholds" "$work_tmp/base.thresholds.sorted"
sort -u "$work_tmp/head.thresholds" >"$work_tmp/head.thresholds.sorted" 2>/dev/null || cp "$work_tmp/head.thresholds" "$work_tmp/head.thresholds.sorted"
awk -F '\t' '
FILENAME == ARGV[1] {
  key = $1 FS $2
  v = $3 + 0
  if (!(key in base) || v < base[key]) base[key] = v
  bp[key] = $1
  bk[key] = $2
  next
}
{
  key = $1 FS $2
  v = $3 + 0
  if (!(key in head) || v < head[key]) head[key] = v
  hp[key] = $1
  hk[key] = $2
}
END {
  for (key in head) {
    if ((key in base) && head[key] < base[key]) {
      print hp[key] "\t" hk[key] "\t" base[key] "\t" head[key]
    }
  }
  # A threshold that existed in the base and is gone from the same file in
  # the head counts as lowered, unless the file moved and the same key
  # appears elsewhere in the head with a value at least as high.
  for (key in base) {
    if (key in head) continue
    bkey = bk[key]
    moved = 0
    for (h in head) {
      if (hk[h] == bkey && head[h] >= base[key]) moved = 1
    }
    if (!moved) print bp[key] "\t" bkey "\t" base[key] "\tremoved"
  }
}
' "$work_tmp/base.thresholds.sorted" "$work_tmp/head.thresholds.sorted" >"$work_tmp/threshold.findings"
while IFS="$tab" read -r sp key old new; do
  [ -n "$sp" ] || continue
  report threshold "$sp" "$key lowered from $old to $new"
done <"$work_tmp/threshold.findings"

if [ "$findings" -eq 0 ]; then
  printf 'weakening-guard: SUMMARY result=PASS findings=0 base=%s head=%s\n' "$merge_base" "$head_commit"
  exit 0
fi
if [ "$override" -eq 1 ]; then
  printf 'weakening-guard: SUMMARY result=OVERRIDDEN findings=%s base=%s head=%s\n' "$findings" "$merge_base" "$head_commit"
  exit 0
fi
printf 'weakening-guard: SUMMARY result=FAIL findings=%s base=%s head=%s\n' "$findings" "$merge_base" "$head_commit"
exit 1
