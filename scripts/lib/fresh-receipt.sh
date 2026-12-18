#!/usr/bin/env bash
# fresh-receipt named check for scripts/dev-loop-gate.sh.
# Sourced by the gate script, never run on its own. It expects repo,
# body_file_arg, have_body_file_flag, receipt_file_arg, cwd_arg, and
# expect_head_arg from the caller.
#
# Fails closed when a PR description or agent report claims tests passed
# without a passing test receipt recorded for the current head SHA, matching
# working directory, and timestamp at or after the head commit.
set -u

repo="${repo:-}"
body_file_arg="${body_file_arg:-}"
have_body_file_flag="${have_body_file_flag:-0}"
receipt_file_arg="${receipt_file_arg:-}"
cwd_arg="${cwd_arg:-}"
expect_head_arg="${expect_head_arg:-}"

usage_fresh_receipt() {
  printf '%s\n' \
    'usage: dev-loop-gate.sh --check fresh-receipt --body-file <path>' \
    '                        [--repo <root>] [--receipt-file <path>]' \
    '                        [--cwd <dir>] [--expect-head <sha>]' \
    '' \
    'Checks whether a PR description or agent report claims tests passed.' \
    'If it does, a passing test receipt (recorded by scripts/test-receipt.sh)' \
    'must exist for the current head SHA, matching working directory, and a' \
    'timestamp at or after the head commit.' \
    '' \
    'Options:' \
    '  --body-file <path>     Pull request body or agent report to inspect.' \
    '  --receipt-file <path>  Receipt JSONL file. Default: TEST_RECEIPT_FILE' \
    '                         or <git-dir>/test-receipts.jsonl.' \
    '  --cwd <dir>            Expected canonical working directory (default: --repo).' \
    '  --expect-head <sha>    Expected head commit SHA (default: HEAD of --repo).' \
    '' \
    'Results:' \
    '  PASS fresh-receipt [pass]     No test-pass claim, or fresh passing receipt found.' \
    '  FAIL fresh-receipt [stale]    Passing receipt(s) exist but are stale' \
    '                                (stale-sha, wrong-cwd, or stale-timestamp).' \
    '  FAIL fresh-receipt [missing]  Receipt file missing, empty, or no passing run.' \
    '' \
    'Exit codes: 0 pass, 1 fail (with or without --strict), 2 usage error, 3 missing tool.'
}

fresh_receipt_find_claim() {
  LC_ALL=C awk '
    function trim(s) {
      sub(/^[ \t]+/, "", s)
      sub(/[ \t]+$/, "", s)
      return s
    }
    {
      line = $0
      sub(/\r$/, "", line)
      gsub(/\*\*/, "", line)
      gsub(/__/, "", line)
      gsub(/`/, "", line)
      line = trim(line)
      sub(/^#+[ \t]+/, "", line)
      sub(/^[-*+][ \t]+/, "", line)
      lower = tolower(line)

      # Ignore negated, failed, skipped, or unrun statements.
      if (lower ~ /(did not|didn\047t|do not|don\047t|not|never) pass/ ||
          lower ~ /tests? (were |was )?(not run|skipped|failed|failing|pending)/ ||
          lower ~ /(not tested|no tests? run|without running tests?|skip(ped|ping)? tests?|untested|0 passed|test failure)/) {
        next
      }

      if (lower ~ /(^|[^a-z])all tests? (have )?pass(ed|ing)?([^a-z]|$)/ ||
          lower ~ /(^|[^a-z])(unit |local |integration |e2e )?tests? (all )?(have )?pass(ed|ing)?([^a-z]|$)/ ||
          lower ~ /(^|[^a-z])test suite (has )?(all )?(pass(ed|ing)?|is green|green)([^a-z]|$)/ ||
          lower ~ /(^|[^a-z])local tests? (are )?(all )?(green|ok|passing)([^a-z]|$)/ ||
          lower ~ /(^|[^a-z])passed all (unit |local )?tests?([^a-z]|$)/ ||
          lower ~ /(^|[^a-z])[1-9][0-9]* passed,[ \t]*0 failed([^a-z]|$)/ ||
          lower ~ /(^|[^a-z])(pytest|cargo test|go test|npm test|vitest|jest|bats)([^a-z0-9].*)?(pass(ed|ing)?|0 failed|green)([^a-z]|$)/) {
        printf "%d:%s\n", NR, line
        exit 0
      }
    }
  ' < "$1"
}

run_fresh_receipt() {
  local claim_line head_sha commit_epoch expected_cwd receipt_file git_dir eval_out eval_kind eval_msg

  if [ "$have_body_file_flag" != 1 ] || [ -z "$body_file_arg" ]; then
    printf 'dev-loop-gate: --check fresh-receipt needs --body-file <path>\n' >&2
    return 2
  fi
  if [ ! -f "$body_file_arg" ] || [ ! -r "$body_file_arg" ]; then
    printf 'dev-loop-gate: cannot read --body-file: %s\n' "$body_file_arg" >&2
    return 2
  fi
  if ! command -v jq >/dev/null 2>&1; then
    printf 'dev-loop-gate: jq is required for fresh-receipt\n' >&2
    return 3
  fi

  claim_line="$(fresh_receipt_find_claim "$body_file_arg")"
  if [ -z "$claim_line" ]; then
    printf 'PASS fresh-receipt [pass]: no test-pass claim in body\n'
    return 0
  fi

  if [ -n "$expect_head_arg" ]; then
    head_sha="$(git -C "$repo" rev-parse --verify "${expect_head_arg}^{commit}" 2>/dev/null || printf '%s' "$expect_head_arg")"
  else
    if ! head_sha="$(git -C "$repo" rev-parse --verify HEAD 2>/dev/null)" || [ -z "$head_sha" ]; then
      printf 'dev-loop-gate: repository has no HEAD commit: %s\n' "$repo" >&2
      return 2
    fi
  fi

  commit_epoch="$(git -C "$repo" show -s --format=%ct "$head_sha" 2>/dev/null || true)"
  case "$commit_epoch" in
    ''|*[!0-9]*) commit_epoch="" ;;
  esac

  if [ -n "$cwd_arg" ]; then
    if [ ! -d "$cwd_arg" ]; then
      printf 'dev-loop-gate: --cwd is not a directory: %s\n' "$cwd_arg" >&2
      return 2
    fi
    expected_cwd="$(cd "$cwd_arg" && pwd -P)"
  else
    expected_cwd="$(cd "$repo" && pwd -P)"
  fi

  if [ -n "$receipt_file_arg" ]; then
    receipt_file="$receipt_file_arg"
  elif [ -n "${TEST_RECEIPT_FILE:-}" ]; then
    receipt_file="$TEST_RECEIPT_FILE"
  else
    git_dir="$(git -C "$repo" rev-parse --git-dir 2>/dev/null)"
    case "$git_dir" in
      /*) ;;
      *) git_dir="$repo/$git_dir" ;;
    esac
    receipt_file="$git_dir/test-receipts.jsonl"
  fi

  if [ ! -f "$receipt_file" ] || [ ! -r "$receipt_file" ] || [ ! -s "$receipt_file" ]; then
    printf 'FAIL fresh-receipt [missing]: body claims tests passed (line %s) but no receipt file found at %s\n' \
      "$claim_line" "$receipt_file"
    return 1
  fi

  eval_out="$(jq -Rnr \
    --arg head "$head_sha" \
    --arg cwd "$expected_cwd" \
    --arg commit_epoch "$commit_epoch" \
    '
    [inputs | fromjson? | select(type == "object")] as $all
    | ($all | map(select((.exit_code == 0) or (.status == "pass")))) as $passing
    | if ($passing | length) == 0 then
        "missing\tno passing test run recorded (" + ($all | length | tostring) + " total entries)"
      else
        (if $commit_epoch == "" then null else ($commit_epoch | tonumber) end) as $ce
        | ($passing | map(
            select(
              (.sha == $head) and
              (.cwd == $cwd) and
              ($ce == null or (.timestamp_epoch | type != "number") or (.timestamp_epoch >= $ce))
            )
          )) as $fresh
        | if ($fresh | length) > 0 then
            ($fresh | last) as $r
            | "pass\tpassing run for " + $head + " in " + $cwd + " at " + ($r.timestamp // "unknown")
          else
            ($passing | last) as $last
            | ([
                (if ($last.sha // "") != $head then "stale-sha" else empty end),
                (if ($last.cwd // "") != $cwd then "wrong-cwd" else empty end),
                (if ($ce != null and ($last.timestamp_epoch | type == "number") and ($last.timestamp_epoch < $ce)) then "stale-timestamp" else empty end)
              ] | join(",")) as $reasons
            | "stale\tno passing run for head " + $head + " in " + $cwd
              + " (latest passing: sha=" + ($last.sha // "-")
              + " cwd=" + ($last.cwd // "-")
              + " at=" + ($last.timestamp // "-")
              + "; reasons=" + (if $reasons == "" then "stale" else $reasons end) + ")"
          end
      end
    ' < "$receipt_file")"

  eval_kind="${eval_out%%	*}"
  eval_msg="${eval_out#*	}"

  case "$eval_kind" in
    pass)
      printf 'PASS fresh-receipt [pass]: %s\n' "$eval_msg"
      return 0
      ;;
    missing)
      printf 'FAIL fresh-receipt [missing]: %s (claim line %s)\n' "$eval_msg" "$claim_line"
      return 1
      ;;
    *)
      printf 'FAIL fresh-receipt [stale]: %s (claim line %s)\n' "$eval_msg" "$claim_line"
      return 1
      ;;
  esac
}
