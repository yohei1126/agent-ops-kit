#!/usr/bin/env bash
# Pull request gate: fail when the pull request body or any commit message in
# the range holds a Cursor cloud-agent marker, footer block, or a
# Co-authored-by trailer that names the commit's own author.
#
# Usage: PR_BODY=<body> cursor-agent-footer-pr-check.sh BASE_SHA HEAD_SHA
#
# The body is read from the PR_BODY environment variable only, never from a
# command line. Commits are the first-parent chain BASE_SHA..HEAD_SHA, so
# history merged in from the base branch is not judged again. Read-only.
# Exit codes: 0 clean, 1 a finding, 2 usage error or a git failure.
set -euo pipefail

if [ "$#" -ne 2 ]; then
  printf 'usage: PR_BODY=<body> %s BASE_SHA HEAD_SHA\n' "${0##*/}" >&2
  exit 2
fi
base="$1"
head="$2"
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
footer="$here/cursor-agent-footer.sh"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/footer-pr-check.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
status=0

printf '%s\n' "${PR_BODY-}" > "$tmp/body"
if ! "$footer" --check --file "$tmp/body" > "$tmp/out" 2>&1; then
  status=1
  printf 'pull request body:\n' >&2
  cat "$tmp/out" >&2
fi

git rev-parse --verify --quiet "$base^{commit}" > /dev/null || { printf 'unknown base commit\n' >&2; exit 2; }
git rev-parse --verify --quiet "$head^{commit}" > /dev/null || { printf 'unknown head commit\n' >&2; exit 2; }
git rev-list --first-parent "$base..$head" > "$tmp/commits"

while IFS= read -r sha; do
  [ -n "$sha" ] || continue
  email="$(git log -1 --format=%ae "$sha")"
  git log -1 --format=%B "$sha" > "$tmp/msg"
  if ! "$footer" --check --file "$tmp/msg" --author-email "$email" > "$tmp/out" 2>&1; then
    status=1
    printf 'commit %s:\n' "$sha" >&2
    cat "$tmp/out" >&2
  fi
done < "$tmp/commits"

exit "$status"
