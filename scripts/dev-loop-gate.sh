#!/usr/bin/env bash
# Thin local gate table for templates/dev-loop. No network, no secrets.
# Prints one status per gate: PASS, FAIL, SKIP, JUDGE, or QUIET.
# Exit 1 only on a hard preflight miss (G1, npm-ci, or node-pin), or with
# --strict when any row or named check is FAIL. Otherwise exit 0.
set -u

script_dir="$(cd "$(dirname "$0")" && pwd)"
script_root="$(cd "$script_dir/.." && pwd)"

implemented_check_ids="agent-git line-cap npm-ci node-pin license-allowlist docs-sweep docs-usage-dup prose-dashes md-links model-ids pr-state review-ready review-citations deploy-hash model-check-required model-check-fresh loop-intake checkable-pr child-env exit-code-selfcmp instruction-hygiene fresh-receipt prompt-no-repo-cmds"

implemented_check_ids_csv() {
  local joined=""
  local id
  for id in $implemented_check_ids; do
    if [ -n "$joined" ]; then
      joined="$joined, $id"
    else
      joined="$id"
    fi
  done
  printf '%s' "$joined"
}

implemented_check_help_lines() {
  printf '%s\n' '  --check <id>     Run one named check. The implemented ids are'
  printf '%s\n' "$(implemented_check_ids_csv)" | fold -s -w 52 |
    sed 's/^/                   /'
}

usage() {
  printf '%s\n' \
    'usage: dev-loop-gate.sh [--config <path>] [--repo <root>] [--check <id>] [--strict]' \
    '       dev-loop-gate.sh --check pr-state --pr <number> [--gh-repo <owner/repo>]' \
    '                        [--expect-head <sha>]' \
    '       dev-loop-gate.sh --check checkable-pr --pr <number> --expect-head <sha>' \
    '                        [--gh-repo <owner/repo>]' \
    '' \
    'Options:' \
    '  --config <path>  Gate config JSON. Default: templates/dev-loop/gate.config.json' \
    '                   next to this script. A missing default uses a 500-line cap.' \
    '  --repo <root>    Any git work tree. Default: the work tree of the cwd.' \
    "$(implemented_check_help_lines)" \
    '  --strict         Exit 1 when any row or check is FAIL.' \
    '  --model-line-file <path>   With --check model-ids: a PR body or review' \
    '                   comment. Every Model line must name the recorded id,' \
    '                   or one configured id when no recorded id is given.' \
    '                   A Model-line mismatch exits 1 with or without --strict.' \
    '  --recorded-id-file <path>  With --check model-ids: the first id line to' \
    '                   compare, used exactly, letter case included.' \
    '  --agent-config <path>    With --check model-ids: agent-config JSON path' \
    '                   under --repo. Default: templates/agent-config.example.json.' \
    '  --verified-ids <path>    With --check model-ids: verified-ids list path' \
    '                   under --repo. Default: templates/agent-config.verified-model-ids.txt.' \
    '  --pr <number>    Pull request for pr-state. Env: DEV_LOOP_PR.' \
    '  --gh-repo <slug> owner/repo for pr-state. Default: infer from --repo.' \
    '  --expect-head <sha> Expected head SHA prefix for pr-state, 7 or more' \
    '                   characters. Env: DEV_LOOP_EXPECT_HEAD.' \
    '  --issue-file <path> With --check loop-intake: Issue body file to check.' \
    '                   Exits 1 on any FAIL, with or without --strict.' \
    '  --body-file <path>  With --check instruction-hygiene or fresh-receipt: pull' \
    '                   request body or agent report file; exits 1 on any FAIL.' \
    '  --receipt-file <path> With --check fresh-receipt: test receipt JSONL path.' \
    '  --cwd <dir>      With --check fresh-receipt: expected working directory.' \
    '  -h, --help       Show this help.' \
    '' \
    'Review gates (fail closed: any FAIL exits 1, with or without --strict):' \
    '  --check review-ready --help' \
    '  --check review-citations --help' \
    '  --check model-check-fresh --help' \
    '  --check checkable-pr --help' \
    '  --check fresh-receipt --help' \
    '                   Flags, rows, accepted forms, and exit codes.' \
    '' \
    'agent-git check (only with --check agent-git):' \
    '  Command strings: git add, git commit, git push, and gh pr create.' \
    '  Exact path scope: docs/workstation-handoffs.md, templates/agent-task-issue.md,' \
    '  prompts/*.md, and templates/agent-task*.md. Caller collect and' \
    '  monthly-audit operator examples stay allowed because those paths are' \
    '  out of scope. --strict exits 1 on a hit; without it a hit is advisory' \
    '  and the exit is 0, the same as docs-sweep.' \
    '  See templates/dev-loop/GATES.md and scripts/lib/agent-git.sh.' \
    '' \
    'deploy-hash options (only with --check deploy-hash):' \
    '  --url <URL>             Page URL. Must start with https:// or http://.' \
    '  --source <name>         Value source: html (default) or etag.' \
    '  --baseline <value>      Value recorded before the deploy.' \
    '  --timeout-sec <n>       Wait limit in seconds. Default 600.' \
    '  --interval-sec <n>      Poll interval in seconds. Default 15.' \
    '  --bundle-pattern <ERE>  Asset pattern for the html source.' \
    '  --print-current         Print the current value and exit.' \
    '  See templates/dev-loop/GATES.md for the baseline workflow.' \
    '' \
    'docs-usage-dup: fails a doc that copies a script --help. It reads an explicit' \
    'script list in scripts/lib/docs-usage-dup.sh and flags a pasted help block of' \
    '3 or more help lines, a full usage line, or a restated exit-code mapping.' \
    'Opt out with an HTML comment <!-- docs-usage-dup:allow --> before one fenced' \
    'block, or up to an HTML comment <!-- docs-usage-dup:end -->. With --strict,' \
    'a hit exits 1; without it, hits are advisory and the exit stays 0.' \
    '' \
    'exit-code-selfcmp: fails a tracked shell test script that compares a variable' \
    'to itself in an exit-status assertion. With --strict, a hit exits 1; without' \
    'it, hits are advisory and the exit stays 0.' \
    '' \
    'gate.config.json consumer keys (passed via --config):' \
    '  markdown.include / markdown.exclude: arrays of repo-relative dir prefixes' \
    '    (e.g. docs/), exact .md paths, or tight anchored EREs (^...$ without .*,' \
    '    **, or .+). Shared by prose-dashes, md-links, line-cap, and docs-sweep.' \
    '  model_ids.config / model_ids.verified_ids: repo-relative paths for' \
    '    --check model-ids (overridden by --agent-config / --verified-ids).' \
    'Exit codes: 0 pass or advisory, 1 strict failure, a hard preflight' \
    'miss (G1, npm-ci, node-pin, including --check npm-ci and' \
    '--check node-pin), or a FAIL from review-ready, review-citations,' \
    'model-check-fresh, loop-intake, checkable-pr, instruction-hygiene, license-allowlist, or fresh-receipt, 2 usage or config error, 3 required' \
    'command missing or gh read failure.'
}

config_path=""
repo_arg=""
check_id=""
have_check=0
strict=0
pr_number_arg=""
gh_repo_arg=""
expect_head_arg=""
pr_flags_used=0
comment_arg=""
test_log_arg=""
evidence_out_arg=""
review_flags_used=""
model_line_file=""
recorded_id_file=""
agent_config_arg=""
verified_ids_arg=""
have_model_line_flag=0
have_recorded_id_flag=0
have_agent_config_flag=0
have_verified_ids_flag=0
have_pr_flag=0
have_gh_repo_flag=0
have_expect_head_flag=0
run_arg=""
have_run_flag=0
issue_file_arg=""
have_issue_file_flag=0
body_file_arg=""
have_body_file_flag=0
receipt_file_arg=""
have_receipt_file_flag=0
cwd_arg=""
have_cwd_flag=0
want_help=0

deploy_hash_url=""
deploy_hash_source="html"
deploy_hash_baseline=""
deploy_hash_have_baseline=0
deploy_hash_timeout=600
deploy_hash_interval=15
deploy_hash_bundle_pattern=""
deploy_hash_print_current=0
have_deploy_hash_flag=0

deploy_hash_value() {
  if [ -z "$2" ]; then
    printf 'dev-loop-gate: %s needs a non-empty value\n' "$1" >&2
    exit 2
  fi
}

deploy_hash_number() {
  local n="$2"
  case "$n" in
    ''|*[!0-9]*)
      printf 'dev-loop-gate: %s needs a positive integer\n' "$1" >&2
      exit 2
      ;;
  esac
  n=$((10#$n))
  if [ "$n" -le 0 ]; then
    printf 'dev-loop-gate: %s needs a positive integer\n' "$1" >&2
    exit 2
  fi
  printf '%s' "$n"
}

deploy_hash_url_value() {
  case "$1" in
    https://*|http://*) printf '%s' "$1" ;;
    *)
      printf 'dev-loop-gate: --url must start with https:// or http://\n' >&2
      exit 2
      ;;
  esac
}

deploy_hash_pattern_value() {
  local status
  grep -Eq -- "$1" 2>/dev/null < <(printf '')
  status=$?
  if [ "$status" -gt 1 ]; then
    printf 'dev-loop-gate: --bundle-pattern is not a valid ERE\n' >&2
    exit 2
  fi
  printf '%s' "$1"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --url)
      if [ $# -lt 2 ]; then
        printf 'dev-loop-gate: --url needs a URL\n' >&2
        usage >&2
        exit 2
      fi
      deploy_hash_url="$(deploy_hash_url_value "$2")" || exit 2
      have_deploy_hash_flag=1
      shift 2
      ;;
    --url=*)
      deploy_hash_url="$(deploy_hash_url_value "${1#--url=}")" || exit 2
      have_deploy_hash_flag=1
      shift
      ;;
    --source)
      if [ $# -lt 2 ]; then
        printf 'dev-loop-gate: --source needs a name\n' >&2
        usage >&2
        exit 2
      fi
      deploy_hash_value --source "$2"
      deploy_hash_source="$2"
      have_deploy_hash_flag=1
      shift 2
      ;;
    --source=*)
      deploy_hash_value --source "${1#--source=}"
      deploy_hash_source="${1#--source=}"
      have_deploy_hash_flag=1
      shift
      ;;
    --baseline)
      if [ $# -lt 2 ]; then
        printf 'dev-loop-gate: --baseline needs a value\n' >&2
        usage >&2
        exit 2
      fi
      deploy_hash_value --baseline "$2"
      deploy_hash_baseline="$2"
      deploy_hash_have_baseline=1
      have_deploy_hash_flag=1
      shift 2
      ;;
    --baseline=*)
      deploy_hash_value --baseline "${1#--baseline=}"
      deploy_hash_baseline="${1#--baseline=}"
      deploy_hash_have_baseline=1
      have_deploy_hash_flag=1
      shift
      ;;
    --timeout-sec)
      if [ $# -lt 2 ]; then
        printf 'dev-loop-gate: --timeout-sec needs a number\n' >&2
        usage >&2
        exit 2
      fi
      deploy_hash_timeout="$(deploy_hash_number --timeout-sec "$2")" || exit 2
      have_deploy_hash_flag=1
      shift 2
      ;;
    --timeout-sec=*)
      deploy_hash_timeout="$(deploy_hash_number --timeout-sec "${1#--timeout-sec=}")" || exit 2
      have_deploy_hash_flag=1
      shift
      ;;
    --interval-sec)
      if [ $# -lt 2 ]; then
        printf 'dev-loop-gate: --interval-sec needs a number\n' >&2
        usage >&2
        exit 2
      fi
      deploy_hash_interval="$(deploy_hash_number --interval-sec "$2")" || exit 2
      have_deploy_hash_flag=1
      shift 2
      ;;
    --interval-sec=*)
      deploy_hash_interval="$(deploy_hash_number --interval-sec "${1#--interval-sec=}")" || exit 2
      have_deploy_hash_flag=1
      shift
      ;;
    --bundle-pattern)
      if [ $# -lt 2 ]; then
        printf 'dev-loop-gate: --bundle-pattern needs an ERE\n' >&2
        usage >&2
        exit 2
      fi
      deploy_hash_bundle_pattern="$(deploy_hash_pattern_value "$2")" || exit 2
      have_deploy_hash_flag=1
      shift 2
      ;;
    --bundle-pattern=*)
      deploy_hash_bundle_pattern="$(deploy_hash_pattern_value "${1#--bundle-pattern=}")" || exit 2
      have_deploy_hash_flag=1
      shift
      ;;
    --print-current)
      deploy_hash_print_current=1
      have_deploy_hash_flag=1
      shift
      ;;
    --config)
      if [ $# -lt 2 ]; then
        printf 'dev-loop-gate: --config needs a path\n' >&2
        usage >&2
        exit 2
      fi
      config_path="$2"
      shift 2
      ;;
    --config=*)
      config_path="${1#--config=}"
      shift
      ;;
    --repo)
      if [ $# -lt 2 ]; then
        printf 'dev-loop-gate: --repo needs a path\n' >&2
        usage >&2
        exit 2
      fi
      repo_arg="$2"
      shift 2
      ;;
    --repo=*)
      repo_arg="${1#--repo=}"
      shift
      ;;
    --check)
      if [ $# -lt 2 ]; then
        printf 'dev-loop-gate: --check needs an id\n' >&2
        usage >&2
        exit 2
      fi
      check_id="$2"
      have_check=1
      shift 2
      ;;
    --check=*)
      check_id="${1#--check=}"
      have_check=1
      shift
      ;;
    --strict)
      strict=1
      shift
      ;;
    --comment)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        printf 'dev-loop-gate: --comment needs a path\n' >&2
        exit 2
      fi
      comment_arg="$2"
      review_flags_used="$review_flags_used comment"
      shift 2
      ;;
    --comment=*)
      comment_arg="${1#--comment=}"
      if [ -z "$comment_arg" ]; then
        printf 'dev-loop-gate: --comment needs a path\n' >&2
        exit 2
      fi
      review_flags_used="$review_flags_used comment"
      shift
      ;;
    --test-log)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        printf 'dev-loop-gate: --test-log needs a path\n' >&2
        exit 2
      fi
      test_log_arg="$2"
      review_flags_used="$review_flags_used test-log"
      shift 2
      ;;
    --test-log=*)
      test_log_arg="${1#--test-log=}"
      if [ -z "$test_log_arg" ]; then
        printf 'dev-loop-gate: --test-log needs a path\n' >&2
        exit 2
      fi
      review_flags_used="$review_flags_used test-log"
      shift
      ;;
    --evidence-out)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        printf 'dev-loop-gate: --evidence-out needs a path\n' >&2
        exit 2
      fi
      evidence_out_arg="$2"
      review_flags_used="$review_flags_used evidence-out"
      shift 2
      ;;
    --evidence-out=*)
      evidence_out_arg="${1#--evidence-out=}"
      if [ -z "$evidence_out_arg" ]; then
        printf 'dev-loop-gate: --evidence-out needs a path\n' >&2
        exit 2
      fi
      review_flags_used="$review_flags_used evidence-out"
      shift
      ;;
    --model-line-file)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        printf 'dev-loop-gate: --model-line-file needs a path\n' >&2
        exit 2
      fi
      model_line_file="$2"
      have_model_line_flag=1
      shift 2
      ;;
    --model-line-file=*)
      model_line_file="${1#--model-line-file=}"
      if [ -z "$model_line_file" ]; then
        printf 'dev-loop-gate: --model-line-file needs a path\n' >&2
        exit 2
      fi
      have_model_line_flag=1
      shift
      ;;
    --recorded-id-file)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        printf 'dev-loop-gate: --recorded-id-file needs a path\n' >&2
        exit 2
      fi
      recorded_id_file="$2"
      have_recorded_id_flag=1
      shift 2
      ;;
    --recorded-id-file=*)
      recorded_id_file="${1#--recorded-id-file=}"
      if [ -z "$recorded_id_file" ]; then
        printf 'dev-loop-gate: --recorded-id-file needs a path\n' >&2
        exit 2
      fi
      have_recorded_id_flag=1
      shift
      ;;
    --agent-config)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        printf 'dev-loop-gate: --agent-config needs a path\n' >&2
        exit 2
      fi
      agent_config_arg="$2"
      have_agent_config_flag=1
      shift 2
      ;;
    --agent-config=*)
      agent_config_arg="${1#--agent-config=}"
      if [ -z "$agent_config_arg" ]; then
        printf 'dev-loop-gate: --agent-config needs a path\n' >&2
        exit 2
      fi
      have_agent_config_flag=1
      shift
      ;;
    --verified-ids)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        printf 'dev-loop-gate: --verified-ids needs a path\n' >&2
        exit 2
      fi
      verified_ids_arg="$2"
      have_verified_ids_flag=1
      shift 2
      ;;
    --verified-ids=*)
      verified_ids_arg="${1#--verified-ids=}"
      if [ -z "$verified_ids_arg" ]; then
        printf 'dev-loop-gate: --verified-ids needs a path\n' >&2
        exit 2
      fi
      have_verified_ids_flag=1
      shift
      ;;
    --pr)
      if [ $# -lt 2 ]; then
        printf 'dev-loop-gate: --pr needs a number\n' >&2
        usage >&2
        exit 2
      fi
      pr_number_arg="$2"
      pr_flags_used=1
      have_pr_flag=1
      shift 2
      ;;
    --pr=*)
      pr_number_arg="${1#--pr=}"
      pr_flags_used=1
      have_pr_flag=1
      shift
      ;;
    --gh-repo)
      if [ $# -lt 2 ]; then
        printf 'dev-loop-gate: --gh-repo needs owner/repo\n' >&2
        usage >&2
        exit 2
      fi
      gh_repo_arg="$2"
      pr_flags_used=1
      have_gh_repo_flag=1
      shift 2
      ;;
    --gh-repo=*)
      gh_repo_arg="${1#--gh-repo=}"
      pr_flags_used=1
      have_gh_repo_flag=1
      shift
      ;;
    --expect-head)
      if [ $# -lt 2 ]; then
        printf 'dev-loop-gate: --expect-head needs a SHA prefix\n' >&2
        usage >&2
        exit 2
      fi
      expect_head_arg="$2"
      pr_flags_used=1
      have_expect_head_flag=1
      shift 2
      ;;
    --expect-head=*)
      expect_head_arg="${1#--expect-head=}"
      pr_flags_used=1
      have_expect_head_flag=1
      shift
      ;;
    --run)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        printf 'dev-loop-gate: --run needs a directory\n' >&2
        exit 2
      fi
      run_arg="$2"
      have_run_flag=1
      shift 2
      ;;
    --run=*)
      run_arg="${1#--run=}"
      if [ -z "$run_arg" ]; then
        printf 'dev-loop-gate: --run needs a directory\n' >&2
        exit 2
      fi
      have_run_flag=1
      shift
      ;;
    --issue-file)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        printf 'dev-loop-gate: --issue-file needs a path\n' >&2
        exit 2
      fi
      issue_file_arg="$2"
      have_issue_file_flag=1
      shift 2
      ;;
    --issue-file=*)
      issue_file_arg="${1#--issue-file=}"
      if [ -z "$issue_file_arg" ]; then
        printf 'dev-loop-gate: --issue-file needs a path\n' >&2
        exit 2
      fi
      have_issue_file_flag=1
      shift
      ;;
    --body-file)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        printf 'dev-loop-gate: --body-file needs a path\n' >&2
        exit 2
      fi
      body_file_arg="$2"
      have_body_file_flag=1
      shift 2
      ;;
    --body-file=*)
      body_file_arg="${1#--body-file=}"
      if [ -z "$body_file_arg" ]; then
        printf 'dev-loop-gate: --body-file needs a path\n' >&2
        exit 2
      fi
      have_body_file_flag=1
      shift
      ;;
    --receipt-file)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        printf 'dev-loop-gate: --receipt-file needs a path\n' >&2
        exit 2
      fi
      receipt_file_arg="$2"
      have_receipt_file_flag=1
      shift 2
      ;;
    --receipt-file=*)
      receipt_file_arg="${1#--receipt-file=}"
      if [ -z "$receipt_file_arg" ]; then
        printf 'dev-loop-gate: --receipt-file needs a path\n' >&2
        exit 2
      fi
      have_receipt_file_flag=1
      shift
      ;;
    --cwd)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        printf 'dev-loop-gate: --cwd needs a directory\n' >&2
        exit 2
      fi
      cwd_arg="$2"
      have_cwd_flag=1
      shift 2
      ;;
    --cwd=*)
      cwd_arg="${1#--cwd=}"
      if [ -z "$cwd_arg" ]; then
        printf 'dev-loop-gate: --cwd needs a directory\n' >&2
        exit 2
      fi
      have_cwd_flag=1
      shift
      ;;
    -h|--help)
      want_help=1
      shift
      ;;
    *)
      printf 'dev-loop-gate: unknown option: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [ "$want_help" = 1 ]; then
  # shellcheck source=scripts/lib/review-ready.sh
  . "$script_dir/lib/review-ready.sh"
  # shellcheck source=scripts/lib/review-citations.sh
  . "$script_dir/lib/review-citations.sh"
  # shellcheck source=scripts/lib/model-check-required.sh
  . "$script_dir/lib/model-check-required.sh"
  # shellcheck source=scripts/lib/model-check-fresh.sh
  . "$script_dir/lib/model-check-fresh.sh"
  # shellcheck source=scripts/lib/checkable-pr.sh
  . "$script_dir/lib/checkable-pr.sh"
  # shellcheck source=scripts/lib/fresh-receipt.sh
  . "$script_dir/lib/fresh-receipt.sh"
  case "$check_id" in
    review-ready)
      usage_review_ready
      ;;
    review-citations)
      usage_review_citations
      ;;
    model-check-required)
      usage_model_check_required
      ;;
    model-check-fresh)
      usage_model_check_fresh
      ;;
    checkable-pr)
      usage_checkable_pr
      ;;
    fresh-receipt)
      usage_fresh_receipt
      ;;
    *)
      usage
      ;;
  esac
  exit 0
fi

# Deploy-hash flags are only meaningful with the deploy-hash check. Reject them
# everywhere else, including the no-argument table and other named checks.
if [ "$have_deploy_hash_flag" = 1 ]; then
  if [ "$have_check" = 0 ] || [ "$check_id" != "deploy-hash" ]; then
    printf 'dev-loop-gate: deploy-hash flags need --check deploy-hash\n' >&2
    exit 2
  fi
fi

if [ "$have_recorded_id_flag" = 1 ] && [ "$have_model_line_flag" = 0 ]; then
  printf 'dev-loop-gate: --recorded-id-file needs --model-line-file\n' >&2
  exit 2
fi
if [ "$have_model_line_flag" = 1 ] || [ "$have_recorded_id_flag" = 1 ]; then
  if [ "$have_check" = 0 ] || [ "$check_id" != "model-ids" ]; then
    printf 'dev-loop-gate: --model-line-file and --recorded-id-file need --check model-ids\n' >&2
    exit 2
  fi
fi
if [ "$have_agent_config_flag" = 1 ] || [ "$have_verified_ids_flag" = 1 ]; then
  if [ "$have_check" = 0 ] || [ "$check_id" != "model-ids" ]; then
    printf 'dev-loop-gate: --agent-config and --verified-ids need --check model-ids\n' >&2
    exit 2
  fi
fi

if [ "$have_run_flag" = 1 ] && [ "$have_check" = 1 ] && [ "$check_id" = "checkable-pr" ]; then
  printf 'dev-loop-gate: --run is refused with --check checkable-pr; only a posted pull request comment counts\n' >&2
  exit 2
fi

if [ "$have_run_flag" = 1 ]; then
  if [ "$have_check" = 0 ] || [ "$check_id" != "model-check-fresh" ]; then
    printf 'dev-loop-gate: --run needs --check model-check-fresh\n' >&2
    exit 2
  fi
fi

if [ "$have_issue_file_flag" = 1 ]; then
  if [ "$have_check" = 0 ] || [ "$check_id" != "loop-intake" ]; then
    printf 'dev-loop-gate: --issue-file needs --check loop-intake\n' >&2
    exit 2
  fi
fi

if [ "$have_body_file_flag" = 1 ]; then
  if [ "$have_check" = 0 ] || { [ "$check_id" != "instruction-hygiene" ] && [ "$check_id" != "fresh-receipt" ]; }; then
    printf 'dev-loop-gate: --body-file needs --check instruction-hygiene or fresh-receipt\n' >&2
    exit 2
  fi
fi

if [ "$have_receipt_file_flag" = 1 ] || [ "$have_cwd_flag" = 1 ]; then
  if [ "$have_check" = 0 ] || [ "$check_id" != "fresh-receipt" ]; then
    printf 'dev-loop-gate: --receipt-file and --cwd need --check fresh-receipt\n' >&2
    exit 2
  fi
fi

if [ "$pr_flags_used" = 1 ]; then
  case "$check_id" in
    pr-state | review-ready | model-check-fresh | checkable-pr) ;;
    review-citations | fresh-receipt)
      if [ "$have_pr_flag" = 1 ] || [ "$have_gh_repo_flag" = 1 ]; then
        printf 'dev-loop-gate: %s takes --expect-head, not --pr or --gh-repo\n' "$check_id" >&2
        exit 2
      fi
      ;;
    *)
      printf 'dev-loop-gate: --pr, --gh-repo, and --expect-head need --check pr-state, review-ready, review-citations, model-check-fresh, or checkable-pr\n' >&2
      usage >&2
      exit 2
      ;;
  esac
fi

for flag in $review_flags_used; do
  case "$flag:$check_id" in
    comment:review-citations | test-log:review-ready | evidence-out:review-ready) ;;
    comment:*)
      printf 'dev-loop-gate: --comment needs --check review-citations\n' >&2
      exit 2
      ;;
    *)
      printf 'dev-loop-gate: --%s needs --check review-ready\n' "$flag" >&2
      exit 2
      ;;
  esac
done

# The table keeps working outside a git work tree and without git installed,
# as it did before the named checks existed. Only --check needs both.
repo=""

require_git() {
  if ! command -v git >/dev/null 2>&1; then
    printf 'dev-loop-gate: git is required\n' >&2
    exit 3
  fi
}

resolve_repo() {
  local repo_dir repo_top

  if [ -n "$repo_arg" ]; then
    repo_dir="$repo_arg"
  else
    repo_dir="$PWD"
  fi

  if ! repo_top="$(git -C "$repo_dir" rev-parse --show-toplevel 2>/dev/null)"; then
    printf 'dev-loop-gate: not a git work tree: %s\n' "$repo_dir" >&2
    exit 2
  fi
  if [ -z "$repo_top" ]; then
    printf 'dev-loop-gate: not a git work tree: %s\n' "$repo_dir" >&2
    exit 2
  fi
  repo="$repo_top"
}

row() { printf '%-4s %-30s %-6s %s\n' "$1" "$2" "$3" "$4"; }

# shellcheck source=scripts/lib/docs-sweep.sh
. "$script_dir/lib/docs-sweep.sh"
# shellcheck source=scripts/lib/agent-git.sh
. "$script_dir/lib/agent-git.sh"
# shellcheck source=scripts/lib/docs-usage-dup.sh
. "$script_dir/lib/docs-usage-dup.sh"
# shellcheck source=scripts/lib/exit-code-selfcmp.sh
. "$script_dir/lib/exit-code-selfcmp.sh"
# shellcheck source=scripts/lib/prompt-no-repo-cmds.sh
. "$script_dir/lib/prompt-no-repo-cmds.sh"
# shellcheck source=scripts/lib/md-hygiene.sh
. "$script_dir/lib/md-hygiene.sh"
# shellcheck source=scripts/lib/model-ids.sh
. "$script_dir/lib/model-ids.sh"
# shellcheck source=scripts/lib/review-ready.sh
. "$script_dir/lib/review-ready.sh"
# shellcheck source=scripts/lib/review-citations.sh
. "$script_dir/lib/review-citations.sh"
# shellcheck source=scripts/lib/npm-ci.sh
. "$script_dir/lib/npm-ci.sh"
# shellcheck source=scripts/lib/node-pin.sh
. "$script_dir/lib/node-pin.sh"
# shellcheck source=scripts/lib/model-check-required.sh
. "$script_dir/lib/model-check-required.sh"
# shellcheck source=scripts/lib/model-check-fresh.sh
. "$script_dir/lib/model-check-fresh.sh"
# shellcheck source=scripts/lib/loop-intake.sh
. "$script_dir/lib/loop-intake.sh"
# shellcheck source=scripts/lib/checkable-pr.sh
. "$script_dir/lib/checkable-pr.sh"
# shellcheck source=scripts/lib/instruction-hygiene.sh
. "$script_dir/lib/instruction-hygiene.sh"
# shellcheck source=scripts/lib/child-env.sh
. "$script_dir/lib/child-env.sh"
# shellcheck source=scripts/lib/fresh-receipt.sh
. "$script_dir/lib/fresh-receipt.sh"

run_table() {
  local status=0 any_fail=0
  local npm_ci_root node_pin_root

  if [ -n "$repo_arg" ] && command -v git >/dev/null 2>&1; then
    resolve_repo
  fi

  expected_branch="${DEV_LOOP_BRANCH:-}"
  alias_name="${DEV_LOOP_ALIAS:-}"
  required_path="${DEV_LOOP_REQUIRED_PATH:-}"
  soft_deny_count="${DEV_LOOP_SOFT_DENY_COUNT:-0}"
  model_lane="${DEV_LOOP_MODEL_LANE:-grok}"
  diff_kind="${DEV_LOOP_DIFF_KIND:-other}"
  pr_state="${DEV_LOOP_PR_STATE:-draft}"
  operator_ready="${DEV_LOOP_OPERATOR_READY:-false}"
  vuln_silent="${DEV_LOOP_VULN_SILENT:-false}"
  retro_marker="${DEV_LOOP_RETRO_MARKER:-absent}"
  open_jobs="${DEV_LOOP_OPEN_JOBS:-1}"
  open_prs="${DEV_LOOP_OPEN_PRS:-1}"

  for name in soft_deny_count open_jobs open_prs; do
    value="${!name}"
    case "$value" in ''|*[!0-9]*) printf -v "$name" '%s' 0 ;; esac
  done

  row Gate Name Status Action
  row ---- ------------------------------ ------ ------
  branch_now="$(git -C "${repo_arg:-$PWD}" rev-parse --abbrev-ref HEAD 2>/dev/null || printf 'unknown')"
  g1=PASS; g1_action="Continue."
  if [ -n "$expected_branch" ] && [ "$branch_now" != "$expected_branch" ]; then
    g1=FAIL; g1_action="Do not start; branch is $branch_now. One-line FYI."
  elif [ -n "$alias_name" ] && [ ! -d "$HOME/agy-work/$alias_name" ]; then
    g1=FAIL; g1_action="Do not start; checkout path missing. One-line FYI."
  elif [ -n "$required_path" ] && [ ! -e "$required_path" ]; then
    g1=FAIL; g1_action="Do not start; required path missing. One-line FYI."
  elif [ "$open_jobs" -gt 1 ] || [ "$open_prs" -gt 1 ]; then
    g1=FAIL; g1_action="Do not start; worktree lock needs 1 PR / 1 Issue per job."
  fi
  if [ "$g1" = FAIL ]; then
    status=1
    any_fail=1
  fi
  row G1 "checkout + worktree lock" "$g1" "$g1_action"
  if [ "$soft_deny_count" -lt 2 ] || [ "${model_lane#opencode}" != "$model_lane" ]; then
    g2=PASS; g2_action="Continue."
  else
    g2=FAIL; g2_action="Switch to OpenCode Flash; never widen Allow."
  fi
  row G2 "soft-deny" "$g2" "$g2_action"
  if [ "$diff_kind" = "lock_and_constraint" ]; then
    g3=SKIP; g3_action="Argon SKIP; light review only."
  else
    g3=JUDGE; g3_action="Argon-need via RUBRIC tier A; not an Argon skip."
  fi
  row G3 "lock + matching constraint" "$g3" "$g3_action"
  if [ "$pr_state" = "draft" ] || { [ "$pr_state" = "ready" ] && [ "$operator_ready" = "true" ]; }; then
    g4=PASS; g4_action="Continue."
  else
    g4=FAIL; g4_action="Create or convert the pull request to draft."
  fi
  row G4 "draft" "$g4" "$g4_action"
  if [ "$vuln_silent" = "true" ]; then
    g5=FAIL; g5_action="Block; report every finding with its source."
  else
    g5=PASS; g5_action="Continue."
  fi
  row G5 "vulnerability silence" "$g5" "$g5_action"
  if [ "$retro_marker" = "present" ]; then
    g6=PASS; g6_action="Ingest path may run."
  else
    g6=QUIET; g6_action="Stay quiet; v1 silence, no invented retro."
  fi
  row G6 "RETRO ingest" "$g6" "$g6_action"
  if [ "$open_jobs" -le 1 ] && [ "$open_prs" -le 1 ]; then
    g7=PASS; g7_action="Continue."
  else
    g7=FAIL; g7_action="Refuse new job; completion report only."
  fi
  row G7 "one job" "$g7" "$g7_action"

  npm_ci_root="$(npm_ci_default_root)"
  npm_ci_evaluate "$npm_ci_root"
  row NM npm-ci "$npm_ci_state" "$npm_ci_action"
  if [ "$npm_ci_state" = FAIL ]; then
    status=1
    any_fail=1
  fi

  node_pin_root="$(npm_ci_default_root)"
  node_pin_evaluate "$node_pin_root"
  row NP node-pin "$node_pin_state" "$node_pin_action"
  if [ "$node_pin_state" = FAIL ]; then
    status=1
    any_fail=1
  fi

  if [ "$g2" = FAIL ] || [ "$g4" = FAIL ] || [ "$g5" = FAIL ] || [ "$g7" = FAIL ]; then
    any_fail=1
  fi
  if [ "$strict" = 1 ] && [ "$any_fail" = 1 ]; then
    return 1
  fi
  return "$status"
}

config_errors_program="$(cat <<'JQ'
def isposint: (type == "number") and (. > 0) and (. == (. | floor));
def bad_rel_path:
  (type != "string") or (length == 0) or test("[\n\r\t]") or test("^[ ]+$") or
  startswith("/") or (. == "..") or startswith("../") or contains("/../") or endswith("/..");
def md_pat_err($field; $i):
  if (type != "string") or (length == 0) or test("[\n\r\t]") or test("^[ ]+$") then
    "\($field)[\($i)] must be a non-empty single-line string"
  elif startswith("/") then
    "\($field)[\($i)] must be repository-relative (no leading /)"
  elif (. == "..") or startswith("../") or contains("/../") or endswith("/..") then
    "\($field)[\($i)] must not contain .."
  elif startswith("^") or endswith("$") then
    if ((startswith("^") | not) or (endswith("$") | not)) then
      "\($field)[\($i)] regex pattern must start with ^ and end with $"
    elif . == "^$" then
      "\($field)[\($i)] regex pattern must not be empty"
    elif contains(".*") or contains("**") or contains(".+") then
      "\($field)[\($i)] must not contain broad globs (.*, **, or .+)"
    else empty end
  elif contains("*") or contains("?") or contains("[") or contains("]") or contains("\\") then
    "\($field)[\($i)] must not contain glob or regex characters unless anchored with ^ and $"
  elif (. == "./") or startswith("./") or contains("/./") or contains("//") then
    "\($field)[\($i)] must be a clean repository-relative path"
  elif (endswith("/") or endswith(".md")) | not then
    "\($field)[\($i)] must end with / (directory prefix) or .md"
  else empty end;
if (.line_cap | type) == "null" then
  empty
elif (.line_cap | type) != "object" then
  "line_cap must be an object"
else
  (if (.line_cap.default | isposint | not) then
     "line_cap.default must be a positive integer"
   else empty end),
  (if (.line_cap.exceptions | type) != "array" then
     "line_cap.exceptions must be an array"
   else empty end),
  ((if (.line_cap.exceptions | type) == "array" then .line_cap.exceptions else [] end)
   | to_entries[]
   | .key as $i
   | .value as $e
   | if ($e | type) != "object" then
       "line_cap.exceptions[\($i)] must be an object"
     else
       (if (($e | has("path")) and ($e | has("pattern"))) then
          "line_cap.exceptions[\($i)] has both path and pattern; use exactly one"
        else empty end),
       (if (((($e | has("path")) or ($e | has("pattern"))) | not)) then
          "line_cap.exceptions[\($i)] needs one of path or pattern"
        else empty end),
       (if ($e | has("path")) and ((($e.path | type) != "string") or (($e.path | length) == 0)) then
          "line_cap.exceptions[\($i)].path must be a non-empty string"
        else empty end),
       (if ($e | has("pattern")) and ((($e.pattern | type) != "string") or (($e.pattern | length) == 0)) then
          "line_cap.exceptions[\($i)].pattern must be a non-empty string"
        else empty end),
       (if ($e | has("pattern")) and (($e.pattern | type) == "string") and
           (((($e.pattern | startswith("^")) | not) or (($e.pattern | endswith("$")) | not))) then
          "line_cap.exceptions[\($i)].pattern must start with ^ and end with $"
        else empty end),
       (if ($e | has("pattern")) and (($e.pattern | type) == "string") and
           (($e.pattern | contains(".*")) or ($e.pattern | contains("**"))) then
          "line_cap.exceptions[\($i)].pattern must not contain broad globs (.* or **)"
        else empty end),
       (if ($e.cap | isposint | not) then
          "line_cap.exceptions[\($i)].cap must be a positive integer"
        else empty end),
       (if (($e.reason | type) != "string") or (($e.reason | length) == 0) then
          "line_cap.exceptions[\($i)].reason must be a non-empty single-line string"
        elif ($e.reason | test("\n")) then
          "line_cap.exceptions[\($i)].reason must be a non-empty single-line string"
        else empty end)
     end)
end,
(if (.docs_sweep | type) == "null" then
   empty
 elif (.docs_sweep | type) != "object" then
   "docs_sweep must be an object"
 else
   (if ((.docs_sweep | has("exceptions")) | not) then
      empty
    elif (.docs_sweep.exceptions | type) != "array" then
      "docs_sweep.exceptions must be an array"
    else empty end),
   ((if (.docs_sweep.exceptions | type) == "array" then .docs_sweep.exceptions else [] end)
    | to_entries[]
    | .key as $i
    | .value as $e
    | if ($e | type) != "object" then
        "docs_sweep.exceptions[\($i)] must be an object"
      else
        (if (($e | has("path")) | not) then
           "docs_sweep.exceptions[\($i)].path is required"
         elif (($e.path | type) != "string") or (($e.path | length) == 0) then
           "docs_sweep.exceptions[\($i)].path must be a non-empty string"
         elif (($e.path | contains("*")) or ($e.path | contains("?")) or ($e.path | contains("["))) then
           "docs_sweep.exceptions[\($i)].path must be an exact path, not a glob"
         else empty end),
        (if (($e.reason | type) != "string") or (($e.reason | length) == 0) then
           "docs_sweep.exceptions[\($i)].reason must be a non-empty single-line string"
         elif ($e.reason | test("\n")) then
           "docs_sweep.exceptions[\($i)].reason must be a non-empty single-line string"
         else empty end),
        (if ($e | has("pattern")) then
           (if (($e.pattern | type) != "string") or (($e.pattern | length) == 0) then
              "docs_sweep.exceptions[\($i)].pattern must be a non-empty string"
            elif (($e.pattern | startswith("^")) | not) then
              "docs_sweep.exceptions[\($i)].pattern must start with ^"
            else empty end)
         else empty end),
        (if ($e | has("rules")) then
           (if (($e.rules | type) != "array") then
              "docs_sweep.exceptions[\($i)].rules must be an array"
            elif (($e.rules | length) == 0) then
              "docs_sweep.exceptions[\($i)].rules must not be empty"
            elif ([$e.rules[] | select((type != "string") or
                  ((. != "phase") and (. != "link") and (. != "name")))] | length) > 0 then
              "docs_sweep.exceptions[\($i)].rules must be a subset of phase, link, name"
            else empty end)
         else empty end)
      end)
 end),
(if (.markdown | type) == "null" then
   empty
 elif (.markdown | type) != "object" then
   "markdown must be an object"
 else
   (if ((.markdown | has("include")) | not) or ((.markdown.include | type) == "null") then
      empty
    elif (.markdown.include | type) != "array" then
      "markdown.include must be an array"
    else
      (.markdown.include | to_entries[] | .key as $i | (.value | md_pat_err("markdown.include"; $i)))
    end),
   (if ((.markdown | has("exclude")) | not) or ((.markdown.exclude | type) == "null") then
      empty
    elif (.markdown.exclude | type) != "array" then
      "markdown.exclude must be an array"
    else
      (.markdown.exclude | to_entries[] | .key as $i | (.value | md_pat_err("markdown.exclude"; $i)))
    end),
   (if ((.markdown.include | type) == "array") and ((.markdown.exclude | type) == "array") then
      (.markdown.include[] as $inc | .markdown.exclude[] as $ex |
       if ($inc | type) == "string" and ($ex | type) == "string" then
         if $inc == $ex then
           "markdown.include and markdown.exclude overlap on \($inc)"
         elif (($ex | startswith("^") | not) and ($ex | endswith("/")) and
               ($inc | startswith("^") | not) and ($inc | startswith($ex))) then
           "markdown.exclude (\($ex)) overlaps markdown.include (\($inc))"
         else empty end
       else empty end)
    else empty end)
 end),
(if (.model_ids | type) == "null" then
   empty
 elif (.model_ids | type) != "object" then
   "model_ids must be an object"
 else
   (if ((.model_ids | has("config")) | not) or ((.model_ids.config | type) == "null") then
      empty
    elif (.model_ids.config | bad_rel_path) then
      "model_ids.config must be a non-empty repository-relative path"
    else empty end),
   (if ((.model_ids | has("verified_ids")) | not) or ((.model_ids.verified_ids | type) == "null") then
      empty
    elif (.model_ids.verified_ids | bad_rel_path) then
      "model_ids.verified_ids must be a non-empty repository-relative path"
    else empty end)
 end)
JQ
)"

default_cap=500
exceptions_blob=""
docs_exceptions_blob=""
md_include_blob=""
md_exclude_blob=""
cfg_model_ids_config=""
cfg_model_ids_list=""
line_cap_present=0

load_config() {
  local cfg
  local errors
  local mode="${1:-}"

  line_cap_present=0

  if [ -n "$config_path" ]; then
    cfg="$config_path"
    if [ ! -f "$cfg" ]; then
      printf 'dev-loop-gate: config file not found: %s\n' "$cfg" >&2
      exit 2
    fi
  else
    cfg="$script_root/templates/dev-loop/gate.config.json"
    if [ ! -f "$cfg" ]; then
      return 0
    fi
  fi

  if ! command -v jq >/dev/null 2>&1; then
    printf 'dev-loop-gate: jq is required to read %s\n' "$cfg" >&2
    exit 3
  fi

  if ! jq -e 'type == "object"' "$cfg" >/dev/null 2>&1; then
    printf 'dev-loop-gate: config must be a JSON object: %s\n' "$cfg" >&2
    exit 2
  fi

  if ! errors="$(jq -r "$config_errors_program" "$cfg" 2>/dev/null)"; then
    printf 'dev-loop-gate: config is not valid JSON: %s\n' "$cfg" >&2
    exit 2
  fi

  if [ -n "$errors" ]; then
    while IFS= read -r msg; do
      printf 'dev-loop-gate: config error: %s\n' "$msg" >&2
    done <<EOF
$errors
EOF
    exit 2
  fi

  if jq -e 'has("line_cap") and ((.line_cap | type) == "object")' "$cfg" >/dev/null 2>&1; then
    line_cap_present=1
  fi
  if [ "$mode" = "line-cap" ] && [ "$line_cap_present" = 0 ]; then
    printf 'dev-loop-gate: config error: line_cap must be an object\n' >&2
    exit 2
  fi

  if [ "$line_cap_present" = 1 ]; then
    default_cap="$(jq -r '.line_cap.default' "$cfg")"
    exceptions_blob="$(jq -r '.line_cap.exceptions[] | [(.path // ""), (.pattern // ""), (.cap | tostring)] | join("\u001f")' "$cfg")"
  fi
  docs_exceptions_blob="$(jq -r '(.docs_sweep.exceptions // [])[] | [(.path // ""), (.pattern // ""), ((.rules // ["phase", "link", "name"]) | join(","))] | join("\u001f")' "$cfg")"
  md_include_blob="$(jq -r '(.markdown.include // [])[]' "$cfg")"
  md_exclude_blob="$(jq -r '(.markdown.exclude // [])[]' "$cfg")"
  cfg_model_ids_config="$(jq -r '.model_ids.config // ""' "$cfg")"
  cfg_model_ids_list="$(jq -r '.model_ids.verified_ids // ""' "$cfg")"

  local pat grep_status blob_val
  for blob_val in "$md_include_blob" "$md_exclude_blob"; do
    [ -n "$blob_val" ] || continue
    while IFS= read -r pat; do
      [ -n "$pat" ] || continue
      case "$pat" in
        ^*\$)
          grep_status=0
          LC_ALL=C grep -Eq -- "$pat" </dev/null 2>/dev/null || grep_status=$?
          if [ "$grep_status" -gt 1 ]; then
            printf 'dev-loop-gate: config error: invalid regex pattern: %s\n' "$pat" >&2
            exit 2
          fi
          ;;
      esac
    done <<EOF_MD_PATS
$blob_val
EOF_MD_PATS
  done
}

md_path_matches_blob() {
  local path="$1"
  local blob="$2"
  local pat

  while IFS= read -r pat; do
    [ -n "$pat" ] || continue
    case "$pat" in
      ^*\$)
        if LC_ALL=C grep -Eq -- "$pat" 2>/dev/null < <(printf '%s\n' "$path"); then
          return 0
        fi
        ;;
      */)
        case "$path" in
          "$pat"*) return 0 ;;
        esac
        ;;
      *)
        if [ "$path" = "$pat" ]; then
          return 0
        fi
        ;;
    esac
  done <<EOF_MD_MATCH
$blob
EOF_MD_MATCH
  return 1
}

md_path_selected() {
  local path="$1"

  if [ -n "$md_include_blob" ] && ! md_path_matches_blob "$path" "$md_include_blob"; then
    return 1
  fi
  if [ -n "$md_exclude_blob" ] && md_path_matches_blob "$path" "$md_exclude_blob"; then
    return 1
  fi
  return 0
}

cap_for_path() {
  local path="$1"
  local cap="$default_cap"
  local e_path e_pattern e_cap

  if [ -n "$exceptions_blob" ]; then
    while IFS=$'\x1f' read -r e_path e_pattern e_cap; do
      if [ -n "$e_path" ] && [ "$path" = "$e_path" ]; then
        cap="$e_cap"
        break
      fi
      if [ -n "$e_pattern" ] && [[ "$path" =~ $e_pattern ]]; then
        cap="$e_cap"
        break
      fi
    done <<EOF
$exceptions_blob
EOF
  fi
  printf '%s' "$cap"
}

run_line_cap() {
  local checked=0
  local failed=0
  local path n cap action state

  load_config line-cap

  row Gate Name Status Action
  row ---- ------------------------------ ------ ------

  while IFS= read -r -d '' path; do
    if [ ! -f "$repo/$path" ]; then
      continue
    fi
    if ! md_path_selected "$path"; then
      continue
    fi
    n="$(wc -l < "$repo/$path" 2>/dev/null)"
    n="${n//[!0-9]/}"
    if [ -z "$n" ]; then
      n=0
    fi
    checked=$((checked + 1))
    cap="$(cap_for_path "$path")"
    if [ "$n" -gt "$cap" ]; then
      failed=$((failed + 1))
      action="$n lines > cap $cap; split before adding."
      row LC "$path" FAIL "$action"
    fi
  done < <(git -C "$repo" ls-files -z -- '*.md')

  if [ "$failed" -gt 0 ]; then
    state=FAIL
  else
    state=PASS
  fi
  action="$checked files checked, $failed over cap."
  row LC line-cap "$state" "$action"

  if [ "$failed" -gt 0 ] && [ "$strict" = 1 ]; then
    return 1
  fi
  return 0
}

if [ "$have_check" = 0 ]; then
  run_table
  exit $?
fi

# deploy-hash reads a public URL, so it does not need a git work tree.
if [ "$check_id" = "deploy-hash" ]; then
  deploy_hash_lib="$script_dir/lib/deploy-hash.sh"
  if [ ! -r "$deploy_hash_lib" ]; then
    printf 'dev-loop-gate: cannot read %s\n' "$deploy_hash_lib" >&2
    exit 3
  fi
  # shellcheck source=scripts/lib/deploy-hash.sh
  . "$deploy_hash_lib"
  run_deploy_hash
  exit $?
fi

require_git
resolve_repo

case "$check_id" in
  model-ids)
    run_model_ids
    exit $?
    ;;
  model-check-required)
    run_model_check_required
    exit $?
    ;;
  model-check-fresh)
    run_model_check_fresh
    exit $?
    ;;
  line-cap)
    run_line_cap
    exit $?
    ;;
  npm-ci)
    run_npm_ci
    exit $?
    ;;
  node-pin)
    run_node_pin
    exit $?
    ;;
  license-allowlist)
    "$script_dir/license-check.sh" --root "$repo"
    exit $?
    ;;
  docs-sweep)
    run_docs_sweep
    exit $?
    ;;
  agent-git)
    run_agent_git
    exit $?
    ;;
  docs-usage-dup)
    run_docs_usage_dup
    exit $?
    ;;
  exit-code-selfcmp)
    run_exit_code_selfcmp
    exit $?
    ;;
  prompt-no-repo-cmds)
    run_prompt_no_repo_cmds
    exit $?
    ;;
  prose-dashes)
    run_prose_dashes
    exit $?
    ;;
  md-links)
    run_md_links
    exit $?
    ;;
  review-ready)
    run_review_ready
    exit $?
    ;;
  review-citations)
    run_review_citations
    exit $?
    ;;
  loop-intake)
    run_loop_intake
    exit $?
    ;;
  checkable-pr)
    run_checkable_pr
    exit $?
    ;;
  instruction-hygiene)
    run_instruction_hygiene
    exit $?
    ;;
  fresh-receipt)
    run_fresh_receipt
    exit $?
    ;;
  child-env)
    run_child_env
    exit $?
    ;;
  pr-state)
    if [ ! -f "$script_dir/lib/pr-state.sh" ]; then
      printf 'dev-loop-gate: missing library: %s\n' "$script_dir/lib/pr-state.sh" >&2
      exit 2
    fi
    # shellcheck source-path=SCRIPTDIR
    # shellcheck source=lib/pr-state.sh
    . "$script_dir/lib/pr-state.sh"
    run_pr_state
    exit $?
    ;;
  all-offline|all)
    printf 'check %s is not implemented yet\n' "$check_id" >&2
    exit 2
    ;;
  *)
    printf 'unknown check: %s (implemented: %s)\n' "$check_id" "$(implemented_check_ids_csv)" >&2
    exit 2
    ;;
esac
