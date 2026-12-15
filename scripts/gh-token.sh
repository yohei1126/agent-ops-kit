#!/usr/bin/env bash
# Command-line wrapper around scripts/lib/gh-token.sh. It prints only owner
# names and environment variable names, never token values.
set -u

self_dir="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib/gh-token.sh
. "$self_dir/lib/gh-token.sh"

usage() {
  cat <<'USAGE'
usage: scripts/gh-token.sh name OWNER[/REPO]
       scripts/gh-token.sh check OWNER[/REPO] TOKEN_VARIABLE
       scripts/gh-token.sh OWNER[/REPO] [TOKEN_VARIABLE]

Resolve or check the environment variable that holds the GitHub token for a
repository owner. The owner mapping is the JSON file named by
GH_TOKEN_OWNERS_FILE, or $HOME/.config/agent-ops-kit/gh-token-owners.json.

Commands:
  name   Print the required environment variable name.
  check  Fail unless TOKEN_VARIABLE is the required name and that variable is
         set and non-empty. With no command word, one argument means name and
         two arguments mean check.

Exit codes: 0 success, 1 token-variable mismatch, 2 usage, input, mapping,
owner lookup, or empty-token failure, 3 jq missing.
USAGE
}

if [ "${1:-}" = '-h' ] || [ "${1:-}" = '--help' ]; then
  usage
  exit 0
fi

case "${1:-}" in
  name)
    if [ "$#" -ne 2 ]; then
      usage >&2
      exit 2
    fi
    gh_token_var_for_owner "$2"
    ;;
  check)
    if [ "$#" -ne 3 ]; then
      usage >&2
      exit 2
    fi
    gh_token_check "$2" "$3"
    ;;
  '')
    usage >&2
    exit 2
    ;;
  *)
    if [ "$#" -eq 1 ]; then
      gh_token_var_for_owner "$1"
    elif [ "$#" -eq 2 ]; then
      gh_token_check "$1" "$2"
    else
      usage >&2
      exit 2
    fi
    ;;
esac
