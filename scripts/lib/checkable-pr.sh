#!/usr/bin/env bash
# checkable-pr named check for scripts/dev-loop-gate.sh.
# Sourced by the gate script, never run on its own. It expects the gate's
# pr_number_arg, gh_repo_arg, expect_head_arg, have_pr_flag, have_gh_repo_flag,
# have_expect_head_flag, repo, script_dir, and row().
#
# Joins pr-state and model-check-fresh for one pull request and head into one
# answer. Fail closed: any not-checkable result exits 1 with or without
# --strict. A local model-check record cannot satisfy it, because --run is
# refused for this check by the gate before this file runs.
# shellcheck disable=SC2154
set -u

usage_checkable_pr() {
  cat <<'EOF_USAGE'
usage: dev-loop-gate.sh --check checkable-pr --pr <n> --expect-head <sha>
                        [--gh-repo <owner/repo>] [--repo <checkout>]

--pr is required (or DEV_LOOP_PR when the flag is absent).
--expect-head is required (7+ hex chars; or DEV_LOOP_EXPECT_HEAD when absent).
--gh-repo is optional (owner/repo; inferred from --repo when omitted).
--run is refused: only a model-check comment posted on the pull request counts.

Runs pr-state and model-check-fresh for the same pull request and head, and
prints CP rows. The pull request is checkable only when it is open, a draft,
still at the expected head, has finished green CI (not pending, not empty),
and has a posted model-check comment for that head on the current UTC day.
The final row is checkable-pr: PASS with action "checkable", or FAIL with one
reason:
  pr-not-open  pr-not-draft  head-mismatch  ci-failed  ci-no-checks
  ci-pending   model-check-missing

Exit codes (fail closed: any FAIL exits 1 even without --strict):
  0  checkable
  1  not checkable (see the reason on the final row)
  2  usage error (missing --pr or --expect-head, bad value, --run)
  3  gh or jq missing, a gh failure, or unreadable gh output
EOF_USAGE
}

# Run one named check of this gate in a child process and capture stdout in
# cp_out. Stderr passes through. Sets cp_status.
cp_run_child() {
  local check="$1"
  local bash_bin="${BASH:-bash}"
  cp_out=""
  cp_status=0
  if [ -n "$cp_gh_slug" ]; then
    cp_out="$("$bash_bin" "$script_dir/dev-loop-gate.sh" --check "$check" --repo "$repo" \
      --pr "$cp_pr" --gh-repo "$cp_gh_slug" --expect-head "$cp_expect")"
  else
    cp_out="$("$bash_bin" "$script_dir/dev-loop-gate.sh" --check "$check" --repo "$repo" \
      --pr "$cp_pr" --expect-head "$cp_expect")"
  fi
  cp_status=$?
}

run_checkable_pr() {
  local line tag name state action
  local pr_state_value="" pr_draft_value="" pr_head_state=""
  local pr_checks_state="" pr_checks_action=""
  local reason=""

  if [ "${have_pr_flag:-0}" = 1 ]; then
    cp_pr="$pr_number_arg"
  else
    cp_pr="${DEV_LOOP_PR:-}"
  fi
  if [ -z "$cp_pr" ]; then
    printf 'dev-loop-gate: --pr or DEV_LOOP_PR is required for checkable-pr\n' >&2
    exit 2
  fi
  case "$cp_pr" in
    *[!0-9]*)
      printf 'dev-loop-gate: --pr must be a number: %s\n' "$cp_pr" >&2
      exit 2
      ;;
  esac

  if [ "${have_expect_head_flag:-0}" = 1 ]; then
    cp_expect="$expect_head_arg"
  else
    cp_expect="${DEV_LOOP_EXPECT_HEAD:-}"
  fi
  if [ -z "$cp_expect" ]; then
    printf 'dev-loop-gate: --expect-head or DEV_LOOP_EXPECT_HEAD is required for checkable-pr\n' >&2
    exit 2
  fi
  case "$cp_expect" in
    *[!0-9a-fA-F]*)
      printf 'dev-loop-gate: --expect-head must be a hex SHA prefix\n' >&2
      exit 2
      ;;
  esac
  if [ "${#cp_expect}" -lt 7 ]; then
    printf 'dev-loop-gate: --expect-head needs at least 7 characters\n' >&2
    exit 2
  fi

  cp_gh_slug="$gh_repo_arg"
  if [ "${have_gh_repo_flag:-0}" = 1 ] && [ -z "$cp_gh_slug" ]; then
    printf 'dev-loop-gate: --gh-repo must be owner/repo: (empty)\n' >&2
    exit 2
  fi
  if [ -n "$cp_gh_slug" ] && ! [[ "$cp_gh_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    printf 'dev-loop-gate: --gh-repo must be owner/repo: %s\n' "$cp_gh_slug" >&2
    exit 2
  fi

  # pr-state: one call for the live state, draft flag, head and checks.
  cp_run_child pr-state
  if [ "$cp_status" -ne 0 ]; then
    exit "$cp_status"
  fi
  while IFS= read -r line; do
    # shellcheck disable=SC2086
    set -- $line
    tag="${1:-}"
    name="${2:-}"
    state="${3:-}"
    if [ "$tag" != PR ]; then
      continue
    fi
    shift 3 2>/dev/null || true
    action="$*"
    case "$name" in
      state) pr_state_value="$action" ;;
      draft) pr_draft_value="$action" ;;
      head) pr_head_state="$state" ;;
      checks)
        pr_checks_state="$state"
        pr_checks_action="$action"
        ;;
    esac
  done <<EOF
$cp_out
EOF

  row Gate Name Status Action
  row ---- ------------------------------ ------ ------

  if [ "$pr_state_value" != OPEN ]; then
    reason="pr-not-open"
  elif [ "$pr_draft_value" != true ]; then
    reason="pr-not-draft"
  elif [ "$pr_head_state" != PASS ]; then
    reason="head-mismatch"
  elif [ "$pr_checks_state" = FAIL ]; then
    reason="ci-failed"
  else
    case "$pr_checks_action" in
      "no checks") reason="ci-no-checks" ;;
      success*) ;;
      *) reason="ci-pending" ;;
    esac
  fi

  if [ "$pr_state_value" = OPEN ]; then
    row CP state PASS "$pr_state_value"
  else
    row CP state FAIL "${pr_state_value:-unknown}"
  fi
  if [ "$pr_draft_value" = true ]; then
    row CP draft PASS "$pr_draft_value"
  else
    row CP draft FAIL "${pr_draft_value:-unknown}"
  fi
  row CP head "${pr_head_state:-FAIL}" "expected ${cp_expect}"
  row CP checks "${pr_checks_state:-FAIL}" "${pr_checks_action:-unknown}"

  if [ -z "$reason" ]; then
    # Never pass --run: only a posted pull request comment counts.
    cp_run_child model-check-fresh
    case "$cp_status" in
      0) row CP model-check PASS "posted for this head" ;;
      1)
        reason="model-check-missing"
        row CP model-check FAIL "no fresh posted comment for this head"
        ;;
      *) exit "$cp_status" ;;
    esac
  fi

  if [ -n "$reason" ]; then
    row CP checkable-pr FAIL "$reason"
    return 1
  fi
  row CP checkable-pr PASS checkable
  return 0
}
