#!/usr/bin/env bash
# review-ready named check for scripts/dev-loop-gate.sh.
# Sourced by the gate script, never run on its own. It expects row(), repo,
# script_dir, and the pr flag globals (pr_number_arg, expect_head_arg,
# gh_repo_arg, have_*_flag) plus test_log_arg and evidence_out_arg.
#
# Fail closed: a model review starts only when CI is green for the exact head
# under review, the checkout is at that head, and the offline named checks
# pass. Any FAIL exits 1, with or without --strict.
set -u

repo="${repo:-}"
script_dir="${script_dir:-}"
pr_number_arg="${pr_number_arg:-}"
expect_head_arg="${expect_head_arg:-}"
gh_repo_arg="${gh_repo_arg:-}"
test_log_arg="${test_log_arg:-}"
evidence_out_arg="${evidence_out_arg:-}"

# Offline named checks the review needs. A default id this kit version does
# not implement yet is a SKIP row, so the list can name checks that land in
# other changes. An id set through DEV_LOOP_REVIEW_READY_CHECKS must exist:
# a typo there is a FAIL, never a silent skip.
review_ready_default_checks="agent-git line-cap docs-sweep prose-dashes md-links model-ids docs-usage-dup"

usage_review_ready() {
  cat <<'EOF'
usage: dev-loop-gate.sh --check review-ready --pr <n> --expect-head <sha>
                        [--gh-repo <owner/repo>] [--repo <checkout>]
                        [--test-log <path>] [--evidence-out <path>]

--pr and --expect-head are required (or DEV_LOOP_PR and DEV_LOOP_EXPECT_HEAD
when the flag is absent), except in CI mode below. The check reads
gh pr view <n> --json headRefOid,statusCheckRollup and prints RR rows.

Row            PASS when                                         FAIL action
head           The live PR head starts with --expect-head        Re-read the PR and pass the current head
checkout       --repo is checked out at that head, with no       Check out the PR head before review;
               uncommitted changes to tracked files              or stash or commit local edits
ci             Every check run is COMPLETED with SUCCESS,        Names the failing or pending checks
               NEUTRAL, or SKIPPED, and every status context
               is SUCCESS
named check    --strict --check <id> passes on the checkout      Run that check and fix its rows
review-ready   No row failed                                     Number of failed rows

No reported checks is a FAIL: wait for CI before review. A STALE or any
other conclusion counts as failing.

EOF
  printf 'Default named checks: %s\n' "$review_ready_default_checks"
  cat <<'EOF'
A default id this kit version does not implement yet is a SKIP row, so
the list can name checks that land later. DEV_LOOP_REVIEW_READY_CHECKS
overrides the list, and there an unknown id is a FAIL, so a typo never
turns a check off. The default list is specific to this repository.

CI mode runs this check as a step of the pull request's own workflow.
DEV_LOOP_CI=1 turns it on; unset, empty, or 0 is off (the behavior above),
and any other value exits 2. There is no flag for it.
  - --pr and --expect-head fall back to DEV_LOOP_PR and DEV_LOOP_EXPECT_HEAD,
    then to .pull_request.number and .pull_request.head.sha in the JSON file
    named by GITHUB_EVENT_PATH. Either one still missing exits 2.
  - --gh-repo falls back to GITHUB_REPOSITORY (owner/repo, else exit 2).
  - DEV_LOOP_REVIEW_READY_CHECKS must be set and non-empty. CI mode never
    applies the default list, because that list is specific to this
    repository. An unknown id is a FAIL.
  - The ci row ignores a pending entry only when its name is exactly
    GITHUB_JOB or exactly one of the names in DEV_LOOP_CI_IGNORE. The list
    is comma-separated, or newline-separated when a name itself contains a
    comma (matrix check names often do). Spaces inside a comma-separated
    name are kept. GITHUB_JOB is the job id, so set DEV_LOOP_CI_IGNORE to
    the check name when the job has a name: or a matrix. Without
    GITHUB_JOB, DEV_LOOP_CI_IGNORE is required. Exit 2 for an empty list,
    an empty name, a name with * ? [ or ], or more than 5 names. An ignored
    name that completed with a failing conclusion still FAILs, as does
    every other pending or failing entry. If every entry is ignored the row
    FAILs. The PASS row counts the ignored entries.
  - The caller must check out the pull request head, not the merge commit.
    The checkout row is unchanged.

Caller rows, in both modes: DEV_LOOP_CALLER_CHECKS=<file> adds results of
the caller's own checks. One row per line, three tab-separated fields: id,
status (PASS, FAIL, or SKIP), and a reason of 1 to 120 characters with no
backticks or control characters. Blank lines and lines starting with # are
ignored. An id matches ^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$ and is unique. At
most 20 rows and 8192 bytes; the file must be a regular, readable,
non-symlink file. Rows show as caller:<id> before the review-ready row, so
they never replace a kit row, and they reach --evidence-out on PASS only. A
FAIL caller row fails the check. Nothing named by a caller row is run. Any
violation exits 2 before gh is called and before anything is written.

On PASS, --evidence-out <path> gets a "## Machine evidence (settled; do not
re-check)" block: the full head SHA, each CI check with its conclusion,
the rows above, and the last 40 lines of --test-log when given. On FAIL
nothing is written. A symlinked evidence path exits 2.

Exit codes:
  0  pass
  1  any FAIL
  2  usage error (missing --pr or --expect-head, unreadable --test-log,
     symlinked --evidence-out, or a bad CI mode or caller input above)
  3  gh or jq missing, a gh failure, or unreadable gh output

A lane that opts in with "preflight": "review-ready" is started through
scripts/agent-launch.sh; see scripts/agent-launch.sh --help for those flags.
EOF
}

# Prints "<STATE>\t<action>\t<names>" for the statusCheckRollup.
# shellcheck disable=SC2016 # a jq program, not shell expansions
review_ready_ci_jq='
def good_run: (.status == "COMPLETED") and
  ((.conclusion // "") as $c | ($c == "SUCCESS" or $c == "NEUTRAL" or $c == "SKIPPED"));
def is_ctx: (.__typename == "StatusContext") or (has("context") and has("state"));
def check_label: (.name // .context // "?");
def pending: if is_ctx then (.state == "PENDING" or .state == "EXPECTED")
  else ((.status // "") != "COMPLETED") end;
def good: if is_ctx then .state == "SUCCESS" else good_run end;
def ignored: check_label as $n |
  ([($ignore | split("\n") | .[] | select(. != "")), (if $job == "" then empty else $job end)]
   | map(. == $n) | any);
def names: (map(check_label) | if length > 5 then (.[0:5] | join(", ")) + ", ..." else join(", ") end);
(.statusCheckRollup // []) as $all
| ($all | map(select(pending))) as $pend_all
| ($pend_all | map(select(ignored | not))) as $pend
| (($pend_all | length) - ($pend | length)) as $skipped
| ($all | map(select((pending | not) and (good | not)))) as $bad
| [$all[] | "\(check_label)=\(.conclusion // .state // .status // "?")" + (if pending and ignored then " (ignored)" else "" end)] as $summary
| if ($all | length) == 0 then
    ["FAIL", "no checks reported; wait for CI before review", ""]
  elif ($bad | length) > 0 then
    ["FAIL", "\($bad | length) failing: \($bad | names); fix CI before review", ($summary | join(", "))]
  elif ($pend | length) > 0 then
    ["FAIL", "\($pend | length) pending: \($pend | names); wait for CI to finish", ($summary | join(", "))]
  elif ($ci == "1") and (($all | map(select(ignored | not)) | length) == 0) then
    ["FAIL", "every reported check is ignored (\($all | names)); no other check ran, so fix DEV_LOOP_CI_IGNORE or add a real check", ($summary | join(", "))]
  elif $ci == "1" then
    ["PASS", "\(($all | length) - $skipped) checks green, \($skipped) ignored", ($summary | join(", "))]
  else
    ["PASS", "\($all | length) checks green", ($summary | join(", "))]
  end
| @tsv
'

# Returns 0 when DEV_LOOP_CI is 1 and 1 when it is off. Any other value exits 2.
review_ready_ci_enabled() {
  case "${DEV_LOOP_CI:-}" in
    '' | 0) return 1 ;;
    1) return 0 ;;
  esac
  printf 'dev-loop-gate: DEV_LOOP_CI must be 0 or 1: %s\n' "$DEV_LOOP_CI" >&2
  exit 2
}

# Prints one jq -e filter result from the GITHUB_EVENT_PATH file, or nothing.
review_ready_event_field() {
  local ev="${GITHUB_EVENT_PATH:-}"
  if [ -n "$ev" ] && [ -f "$ev" ] && [ -r "$ev" ]; then
    jq -er "$1" "$ev" 2>/dev/null || true
  fi
}

# Sets review_ready_job and review_ready_ignore (names, one per line) for CI
# mode, or exits 2. DEV_LOOP_CI_IGNORE is comma-separated, or newline-separated
# when a name itself contains a comma. Spaces inside a comma-separated name
# are kept. Newlines are allowed; any other control character exits 2.
review_ready_load_ignore() {
  local rest seg n=0 ignore_src

  review_ready_job="${GITHUB_JOB:-}"
  review_ready_ignore=""
  if [ -z "${DEV_LOOP_CI_IGNORE+x}" ]; then
    if [ -z "$review_ready_job" ]; then
      printf 'dev-loop-gate: CI mode needs GITHUB_JOB or DEV_LOOP_CI_IGNORE so the ci row knows which check is this job\n' >&2
      exit 2
    fi
    return 0
  fi
  case "$DEV_LOOP_CI_IGNORE" in
    *'*'* | *'?'* | *'['* | *']'*)
      printf 'dev-loop-gate: DEV_LOOP_CI_IGNORE takes exact check names, not patterns\n' >&2
      exit 2
      ;;
  esac
  rest="$(printf '%s' "$DEV_LOOP_CI_IGNORE" | tr -d '\n')"
  case "$rest" in
    *[[:cntrl:]]*)
      printf 'dev-loop-gate: DEV_LOOP_CI_IGNORE has a control character\n' >&2
      exit 2
      ;;
  esac
  if [ "$rest" != "$DEV_LOOP_CI_IGNORE" ]; then
    # The here-doc adds a final newline, so strip one trailing newline from
    # the value first. A second trailing newline is still an empty name.
    ignore_src="$DEV_LOOP_CI_IGNORE"
    case "$ignore_src" in
      *$'\n') ignore_src="${ignore_src%$'\n'}" ;;
    esac
    while IFS= read -r seg || [ -n "$seg" ]; do
      seg="${seg#"${seg%%[![:space:]]*}"}"
      seg="${seg%"${seg##*[![:space:]]}"}"
      if [ -z "$seg" ]; then
        printf 'dev-loop-gate: DEV_LOOP_CI_IGNORE is empty or has an empty name\n' >&2
        exit 2
      fi
      n=$((n + 1))
      review_ready_ignore="$review_ready_ignore$seg"$'\n'
    done <<EOF_IGNORE
$ignore_src
EOF_IGNORE
  else
    rest="$DEV_LOOP_CI_IGNORE,"
    while [ -n "$rest" ]; do
      seg="${rest%%,*}"
      rest="${rest#*,}"
      seg="${seg#"${seg%%[![:space:]]*}"}"
      seg="${seg%"${seg##*[![:space:]]}"}"
      if [ -z "$seg" ]; then
        printf 'dev-loop-gate: DEV_LOOP_CI_IGNORE is empty or has an empty name\n' >&2
        exit 2
      fi
      n=$((n + 1))
      review_ready_ignore="$review_ready_ignore$seg"$'\n'
    done
  fi
  if [ "$n" -gt 5 ]; then
    printf 'dev-loop-gate: DEV_LOOP_CI_IGNORE has %s names; at most 5\n' "$n" >&2
    exit 2
  fi
}

# Validates DEV_LOOP_CALLER_CHECKS and sets caller_rows to "id<TAB>status<TAB>reason" lines.
review_ready_load_caller_checks() {
  local file="${DEV_LOOP_CALLER_CHECKS:-}" line id rest cstatus reason size
  local n=0 seen=" " id_re='^[A-Za-z0-9][A-Za-z0-9._-]{0,39}$' why=""

  caller_rows=""
  [ -n "$file" ] || return 0
  if [ -L "$file" ]; then
    why="refusing a symlink"
  elif [ ! -f "$file" ] || [ ! -r "$file" ]; then
    why="not a readable regular file"
  else
    size="$(wc -c <"$file")"
    if [ "$((size + 0))" -gt 8192 ]; then
      why="larger than 8192 bytes"
    fi
  fi
  if [ -z "$why" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in '' | '#'*) continue ;; esac
      n=$((n + 1))
      case "$line" in
        *$'\t'*) ;;
        *) why="row $n needs three tab-separated fields" ;;
      esac
      id="${line%%$'\t'*}"
      rest="${line#*$'\t'}"
      case "$rest" in
        *$'\t'*) ;;
        *) why="row $n needs three tab-separated fields" ;;
      esac
      cstatus="${rest%%$'\t'*}"
      reason="${rest#*$'\t'}"
      if [ "$n" -gt 20 ]; then
        why="more than 20 rows"
      elif ! [[ "$id" =~ $id_re ]]; then
        why="row $n has a bad id"
      elif [[ "$seen" == *" $id "* ]]; then
        why="row $n repeats the id $id"
      elif [ "$cstatus" != PASS ] && [ "$cstatus" != FAIL ] && [ "$cstatus" != SKIP ]; then
        why="row $n status must be PASS, FAIL, or SKIP"
      elif [ -z "$reason" ] || [ "${#reason}" -gt 120 ]; then
        why="row $n reason must be 1 to 120 characters"
      else
        case "$reason" in
          *'`'* | *$'\t'* | *[[:cntrl:]]*) why="row $n reason has a backtick or control character" ;;
        esac
      fi
      [ -z "$why" ] || break
      seen="$seen$id "
      caller_rows="$caller_rows$id"$'\t'"$cstatus"$'\t'"$reason"$'\n'
    done <"$file"
  fi
  if [ -n "$why" ]; then
    printf 'dev-loop-gate: DEV_LOOP_CALLER_CHECKS %s: %s\n' "$file" "$why" >&2
    exit 2
  fi
}

run_review_ready() {
  local pr expect gh_json first_line live_head local_head gh_slug
  local ci_line ci_state ci_action ci_summary
  local rows_file fails=0 id err_file status
  local ci_mode=0 checks cstatus reason slug_re='^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'
  local review_ready_job review_ready_ignore caller_rows

  if review_ready_ci_enabled; then
    ci_mode=1
  fi
  pr="$pr_number_arg"
  if [ "${have_pr_flag:-0}" != 1 ]; then
    pr="${DEV_LOOP_PR:-}"
  fi
  expect="$expect_head_arg"
  if [ "${have_expect_head_flag:-0}" != 1 ]; then
    expect="${DEV_LOOP_EXPECT_HEAD:-}"
  fi
  if [ "$ci_mode" = 1 ] && { [ -z "$pr" ] || [ -z "$expect" ]; } && [ -n "${GITHUB_EVENT_PATH:-}" ]; then
    if ! command -v jq >/dev/null 2>&1; then
      printf 'dev-loop-gate: jq is required for review-ready\n' >&2
      exit 3
    fi
    if [ -z "$pr" ]; then
      pr="$(review_ready_event_field '.pull_request.number | numbers | tostring')"
    fi
    if [ -z "$expect" ]; then
      expect="$(review_ready_event_field '.pull_request.head.sha | strings')"
    fi
  fi
  if [ -z "$pr" ] || [ -z "$expect" ]; then
    if [ "$ci_mode" = 1 ]; then
      printf 'dev-loop-gate: review-ready in CI mode needs the pull request number and head: pass --pr and --expect-head, set DEV_LOOP_PR and DEV_LOOP_EXPECT_HEAD, or run on a pull_request event with GITHUB_EVENT_PATH\n' >&2
    else
      printf 'dev-loop-gate: review-ready needs --pr and --expect-head so the review is pinned to one head\n' >&2
    fi
    exit 2
  fi
  case "$pr" in
    *[!0-9]*)
      printf 'dev-loop-gate: --pr must be a number: %s\n' "$pr" >&2
      exit 2
      ;;
  esac
  case "$expect" in
    *[!0-9a-fA-F]*)
      printf 'dev-loop-gate: --expect-head must be a hex SHA prefix\n' >&2
      exit 2
      ;;
  esac
  if [ "${#expect}" -lt 7 ]; then
    printf 'dev-loop-gate: --expect-head needs at least 7 characters\n' >&2
    exit 2
  fi
  expect="$(printf '%s' "$expect" | tr 'A-F' 'a-f')"
  if [ -n "$gh_repo_arg" ] && ! [[ "$gh_repo_arg" =~ $slug_re ]]; then
    printf 'dev-loop-gate: --gh-repo must be owner/repo: %s\n' "$gh_repo_arg" >&2
    exit 2
  fi
  gh_slug="$gh_repo_arg"
  if [ "$ci_mode" = 1 ] && [ -z "$gh_slug" ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
    gh_slug="$GITHUB_REPOSITORY"
    if ! [[ "$gh_slug" =~ $slug_re ]]; then
      printf 'dev-loop-gate: GITHUB_REPOSITORY must be owner/repo: %s\n' "$gh_slug" >&2
      exit 2
    fi
  fi
  if [ -n "$test_log_arg" ] && { [ ! -f "$test_log_arg" ] || [ ! -r "$test_log_arg" ]; }; then
    printf 'dev-loop-gate: --test-log is not a readable file: %s\n' "$test_log_arg" >&2
    exit 2
  fi
  if [ -n "$evidence_out_arg" ] && [ -L "$evidence_out_arg" ]; then
    printf 'dev-loop-gate: refusing symlinked --evidence-out: %s\n' "$evidence_out_arg" >&2
    exit 2
  fi
  checks="${DEV_LOOP_REVIEW_READY_CHECKS:-$review_ready_default_checks}"
  if [ "$ci_mode" = 1 ]; then
    case "${DEV_LOOP_REVIEW_READY_CHECKS:-}" in
      *[![:space:]]*) checks="$DEV_LOOP_REVIEW_READY_CHECKS" ;;
      *)
        printf 'dev-loop-gate: CI mode needs DEV_LOOP_REVIEW_READY_CHECKS; the built-in default list is specific to this repository\n' >&2
        exit 2
        ;;
    esac
    review_ready_load_ignore
  fi
  review_ready_load_caller_checks
  if ! command -v gh >/dev/null 2>&1; then
    printf 'dev-loop-gate: gh is required for review-ready\n' >&2
    exit 3
  fi
  if ! command -v jq >/dev/null 2>&1; then
    printf 'dev-loop-gate: jq is required for review-ready\n' >&2
    exit 3
  fi

  err_file="$(mktemp "${TMPDIR:-/tmp}/review-ready-err.XXXXXX")"
  rows_file="$(mktemp "${TMPDIR:-/tmp}/review-ready-rows.XXXXXX")"
  trap 'rm -f "$err_file" "$rows_file"' EXIT

  set -- pr view "$pr"
  if [ -n "$gh_slug" ]; then
    set -- "$@" -R "$gh_slug"
  fi
  set -- "$@" --json headRefOid,statusCheckRollup
  status=0
  gh_json="$(cd "$repo" && gh "$@" 2>"$err_file")" || status=$?
  if [ "$status" -ne 0 ]; then
    first_line=""
    IFS= read -r first_line <"$err_file" || true
    printf 'dev-loop-gate: gh failed: %s\n' "$first_line" >&2
    exit 3
  fi
  if ! live_head="$(printf '%s' "$gh_json" | jq -er '.headRefOid | strings' 2>/dev/null)" ||
    ! ci_line="$(printf '%s' "$gh_json" | jq -er --arg ci "$ci_mode" --arg job "${review_ready_job:-}" \
      --arg ignore "${review_ready_ignore:-}" "$review_ready_ci_jq" 2>/dev/null)"; then
    printf 'dev-loop-gate: could not read the gh JSON output\n' >&2
    exit 3
  fi
  IFS=$'\t' read -r ci_state ci_action ci_summary <<EOF_CI
$ci_line
EOF_CI

  {
    row Gate Name Status Action
    row ---- ------------------------------ ------ ------
    case "$live_head" in
      "$expect"*) row RR head PASS "${live_head:0:12}" ;;
      *)
        row RR head FAIL "live head ${live_head:0:12} != expected $expect; re-read the PR and pass the current head"
        fails=$((fails + 1))
        ;;
    esac
    local_head="$(git -C "$repo" rev-parse HEAD 2>/dev/null || printf 'none')"
    case "$local_head" in
      "$expect"*)
        # The named checks read the work tree, so local edits to tracked
        # files could make them pass for a head that would fail.
        if git -C "$repo" diff --quiet HEAD -- 2>/dev/null; then
          row RR checkout PASS "${local_head:0:12}"
        else
          row RR checkout FAIL "uncommitted changes to tracked files; stash or commit them so the checks see the PR head"
          fails=$((fails + 1))
        fi
        ;;
      *)
        row RR checkout FAIL "checkout is at ${local_head:0:12}; check out the PR head before review"
        fails=$((fails + 1))
        ;;
    esac
    row RR ci "$ci_state" "$ci_action"
    if [ "$ci_state" != PASS ]; then
      fails=$((fails + 1))
    fi
    for id in $checks; do
      status=0
      set -- --strict --check "$id" --repo "$repo"
      if [ -n "${config_path:-}" ]; then
        set -- "$@" --config "$config_path"
      fi
      # Same bash as this gate, so a bash 3.2 run checks the children too.
      "${BASH:-bash}" "$script_dir/dev-loop-gate.sh" "$@" >/dev/null 2>"$err_file" || status=$?
      if [ "$status" -eq 0 ]; then
        row RR "$id" PASS "Continue."
      elif [ "$status" -eq 2 ] && grep -q 'unknown check' "$err_file" &&
        [ -z "${DEV_LOOP_REVIEW_READY_CHECKS:-}" ]; then
        row RR "$id" SKIP "not in this kit version"
      else
        row RR "$id" FAIL "$id failed; run scripts/dev-loop-gate.sh --strict --check $id and fix the rows"
        fails=$((fails + 1))
      fi
    done
    while IFS=$'\t' read -r id cstatus reason; do
      [ -n "$id" ] || continue
      row RR "caller:$id" "$cstatus" "$reason"
      if [ "$cstatus" = FAIL ]; then
        fails=$((fails + 1))
      fi
    done <<EOF_CALLER
$caller_rows
EOF_CALLER
    if [ "$fails" -gt 0 ]; then
      row RR review-ready FAIL "$fails rows failed"
    else
      row RR review-ready PASS "0 rows failed"
    fi
  } >"$rows_file"
  cat "$rows_file"

  if [ "$fails" -gt 0 ]; then
    rm -f "$err_file" "$rows_file"
    trap - EXIT
    return 1
  fi

  if [ -n "$evidence_out_arg" ]; then
    {
      printf '## Machine evidence (settled; do not re-check)\n\n'
      printf 'Head: %s\n\n' "$live_head"
      printf 'CI: %s\n\n' "$ci_summary"
      printf 'Gate rows:\n\n```text\n'
      cat "$rows_file"
      printf '```\n\n'
      if [ -n "$test_log_arg" ]; then
        printf 'Test log tail (%s, last 40 lines):\n\n```text\n' "$test_log_arg"
        tail -n 40 "$test_log_arg"
        printf '```\n\n'
      else
        printf 'Test log tail: none provided.\n\n'
      fi
      printf 'Review only what these checks cannot decide: design, correctness, security, and the acceptance criteria of the linked Issue.\n'
    } >"$evidence_out_arg" || {
      printf 'dev-loop-gate: could not write --evidence-out: %s\n' "$evidence_out_arg" >&2
      rm -f "$err_file" "$rows_file"
      trap - EXIT
      return 1
    }
  fi
  rm -f "$err_file" "$rows_file"
  trap - EXIT
  return 0
}
