#!/usr/bin/env bash
# test-receipt.sh: run a test command and append a deterministic JSONL receipt
# recording the commit SHA, canonical working directory, UTC timestamp, exit
# code, status, and command.
#
# Usage:
#   scripts/test-receipt.sh [--repo <dir>] [--receipt-file <path>] -- <cmd> [args...]
#
# Default receipt file: ${TEST_RECEIPT_FILE:-<git-dir>/test-receipts.jsonl}.
# Exits with the command's exit code (2 on usage error, 3 if git/jq missing).
# Compatible with macOS bash 3.2 and Linux bash 5.
set -u

usage() {
  printf '%s\n' \
    'usage: test-receipt.sh [--repo <dir>] [--receipt-file <path>] -- <cmd> [args...]' \
    '' \
    'Options:' \
    '  --repo <dir>           Git work tree (default: current directory).' \
    '  --receipt-file <path>  JSONL file to append to (default: TEST_RECEIPT_FILE' \
    '                         or <git-dir>/test-receipts.jsonl).' \
    '  -h, --help             Show this help.'
}

repo_arg=""
receipt_file_arg=""

while [ $# -gt 0 ]; do
  case "$1" in
    --repo)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        printf 'test-receipt: --repo needs a directory\n' >&2
        exit 2
      fi
      repo_arg="$2"
      shift 2
      ;;
    --repo=*)
      repo_arg="${1#--repo=}"
      if [ -z "$repo_arg" ]; then
        printf 'test-receipt: --repo needs a directory\n' >&2
        exit 2
      fi
      shift
      ;;
    --receipt-file)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        printf 'test-receipt: --receipt-file needs a path\n' >&2
        exit 2
      fi
      receipt_file_arg="$2"
      shift 2
      ;;
    --receipt-file=*)
      receipt_file_arg="${1#--receipt-file=}"
      if [ -z "$receipt_file_arg" ]; then
        printf 'test-receipt: --receipt-file needs a path\n' >&2
        exit 2
      fi
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*)
      printf 'test-receipt: unknown option: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
    *)
      break
      ;;
  esac
done

if [ $# -eq 0 ]; then
  printf 'test-receipt: missing command after --\n' >&2
  usage >&2
  exit 2
fi

if ! command -v git >/dev/null 2>&1; then
  printf 'test-receipt: git is required\n' >&2
  exit 3
fi
if ! command -v jq >/dev/null 2>&1; then
  printf 'test-receipt: jq is required\n' >&2
  exit 3
fi

repo_dir="${repo_arg:-$PWD}"
if ! repo_root="$(git -C "$repo_dir" rev-parse --show-toplevel 2>/dev/null)" || [ -z "$repo_root" ]; then
  printf 'test-receipt: not a git work tree: %s\n' "$repo_dir" >&2
  exit 2
fi

if ! head_sha="$(git -C "$repo_root" rev-parse --verify HEAD 2>/dev/null)" || [ -z "$head_sha" ]; then
  printf 'test-receipt: repository has no HEAD commit: %s\n' "$repo_root" >&2
  exit 2
fi

if [ -n "$receipt_file_arg" ]; then
  receipt_file="$receipt_file_arg"
elif [ -n "${TEST_RECEIPT_FILE:-}" ]; then
  receipt_file="$TEST_RECEIPT_FILE"
else
  git_dir="$(git -C "$repo_root" rev-parse --git-dir 2>/dev/null)"
  case "$git_dir" in
    /*) ;;
    *) git_dir="$repo_root/$git_dir" ;;
  esac
  receipt_file="$git_dir/test-receipts.jsonl"
fi

cwd_abs="$(pwd -P)"

cmd_str=""
for arg in "$@"; do
  if [ -n "$cmd_str" ]; then
    cmd_str="$cmd_str $arg"
  else
    cmd_str="$arg"
  fi
done

"$@"
cmd_status=$?

ts_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
ts_epoch="$(date -u +%s)"
if [ "$cmd_status" -eq 0 ]; then
  run_status="pass"
else
  run_status="fail"
fi

receipt_dir="$(dirname "$receipt_file")"
if [ ! -d "$receipt_dir" ]; then
  mkdir -p "$receipt_dir" || exit 3
fi

jq -cn \
  --arg sha "$head_sha" \
  --arg cwd "$cwd_abs" \
  --arg timestamp "$ts_iso" \
  --argjson timestamp_epoch "$ts_epoch" \
  --argjson exit_code "$cmd_status" \
  --arg status "$run_status" \
  --arg command "$cmd_str" \
  '{sha: $sha, cwd: $cwd, timestamp: $timestamp, timestamp_epoch: $timestamp_epoch, exit_code: $exit_code, status: $status, command: $command}' \
  >> "$receipt_file"

exit "$cmd_status"
