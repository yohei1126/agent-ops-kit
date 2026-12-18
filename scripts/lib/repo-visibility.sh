#!/usr/bin/env bash
# Shared fail-closed repository visibility guard.
#
# Source this file to define repo_visibility_is_public and
# repo_slug_from_url, or run it directly to check one repository. The check
# uses `gh repo view --json visibility` and treats every error or unexpected
# answer as non-public. It must be called by the caller before an agent is
# started under env -i, because gh needs the caller's own credentials.
# Stdout stays clean and no token or gh output is printed.
# shellcheck shell=bash

# repo_slug_from_url <url>: prints owner/name for a github.com remote url
# (https with optional credentials, ssh://, or scp-style). Returns non-zero
# for any other host or shape.
repo_slug_from_url() {
  local url="${1:-}"
  local rest authority path owner name
  case "$url" in
    https://*) rest="${url#https://}" ;;
    ssh://*) rest="${url#ssh://}" ;;
    git@github.com:*) rest="github.com/${url#git@github.com:}" ;;
    *) return 1 ;;
  esac
  case "$rest" in
    */*) ;;
    *) return 1 ;;
  esac
  authority="${rest%%/*}"
  path="${rest#*/}"
  [ "${authority##*@}" = "github.com" ] || return 1
  path="${path%/}"
  path="${path%.git}"
  case "$path" in
    */*/* | */ | /* | '') return 1 ;;
    */*) ;;
    *) return 1 ;;
  esac
  owner="${path%%/*}"
  name="${path#*/}"
  [[ $owner =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || return 1
  [[ $name =~ ^[A-Za-z0-9._-]+$ ]] || return 1
  printf '%s/%s\n' "$owner" "$name"
}

# repo_visibility_valid_slug <owner/name>: true for a plain owner/name.
repo_visibility_valid_slug() {
  local slug="${1:-}"
  local owner name
  case "$slug" in
    */*/* | /* | */ | '') return 1 ;;
    */*) ;;
    *) return 1 ;;
  esac
  owner="${slug%%/*}"
  name="${slug#*/}"
  [[ $owner =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || return 1
  [[ $name =~ ^[A-Za-z0-9._-]+$ ]] || return 1
  return 0
}

# repo_visibility_timeout_secs: prints the positive digit-only bound.
repo_visibility_timeout_secs() {
  local secs="${REPO_VISIBILITY_TIMEOUT:-30}"
  case "$secs" in
    '' | *[!0-9]*) return 1 ;;
  esac
  # timeout 0 means no limit, so the bound must be a positive integer.
  case "$secs" in
    *[!0]*) ;;
    *) return 1 ;;
  esac
  printf '%s\n' "$secs"
}

# repo_visibility_is_public <owner/name>: returns 0 only when GitHub reports
# exactly PUBLIC. A missing gh, non-zero exit, timeout, auth error, invalid
# input, or any other output returns non-zero.
repo_visibility_is_public() {
  local slug="${1:-}"
  local gh_bin timeout_cmd secs visibility
  local out_file pid waited rc

  repo_visibility_valid_slug "$slug" || return 1
  secs="$(repo_visibility_timeout_secs)" || return 1
  gh_bin="$(command -v gh 2>/dev/null)" || return 1
  [ -n "$gh_bin" ] || return 1

  timeout_cmd=""
  if command -v timeout >/dev/null 2>&1; then
    timeout_cmd="$(command -v timeout)"
  elif command -v gtimeout >/dev/null 2>&1; then
    timeout_cmd="$(command -v gtimeout)"
  fi

  visibility=""
  if [ -n "$timeout_cmd" ]; then
    visibility="$("$timeout_cmd" "$secs" \
      env GH_HOST=github.com GH_PROMPT_DISABLED=1 GH_PAGER=cat \
      "$gh_bin" repo view "$slug" --json visibility --jq .visibility \
      </dev/null 2>/dev/null)" || return 1
  else
    out_file="$(mktemp "${TMPDIR:-/tmp}/repo-visibility.XXXXXX" 2>/dev/null)" || return 1
    env GH_HOST=github.com GH_PROMPT_DISABLED=1 GH_PAGER=cat \
      "$gh_bin" repo view "$slug" --json visibility --jq .visibility \
      </dev/null >"$out_file" 2>/dev/null &
    pid=$!
    waited=0
    while [ "$waited" -lt "$secs" ] && kill -0 "$pid" 2>/dev/null; do
      sleep 1
      waited=$((waited + 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      sleep 1
      kill -9 "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      rm -f -- "$out_file"
      return 1
    fi
    rc=0
    wait "$pid" || rc=$?
    if [ "$rc" -ne 0 ] || [ ! -r "$out_file" ]; then
      rm -f -- "$out_file"
      return 1
    fi
    visibility="$(cat "$out_file")" || {
      rm -f -- "$out_file"
      return 1
    }
    rm -f -- "$out_file"
  fi

  [ "$visibility" = "PUBLIC" ] || return 1
  return 0
}

repo_visibility_usage() {
  cat <<'EOF'
Usage:
  scripts/lib/repo-visibility.sh --help
  scripts/lib/repo-visibility.sh <owner/name>
  scripts/lib/repo-visibility.sh --repo <owner/name>

Checks repository visibility with `gh repo view --json visibility` and exits
0 only when GitHub reports exactly PUBLIC. A missing gh, non-zero exit,
timeout, auth error, invalid input, or unexpected output is treated as
non-public and exits non-zero. Stdout stays clean and no token is printed.

When sourced, this file defines:
  repo_visibility_is_public <owner/name>
      Returns 0 only when GitHub reports exactly PUBLIC.
  repo_slug_from_url <url>
      Prints owner/name for a github.com remote url.

Environment:
  REPO_VISIBILITY_TIMEOUT  seconds for the lookup, digits only (default: 30)

Call this guard from the caller before starting an agent under env -i, so
gh can use the caller's own credentials and the agent never sees them.
EOF
}

repo_visibility_main() {
  local slug=""
  case "${1:-}" in
    -h | --help)
      repo_visibility_usage
      exit 0
      ;;
  esac
  if [ "$#" -eq 1 ]; then
    case "$1" in
      -*) repo_visibility_usage >&2; exit 2 ;;
      *) slug="$1" ;;
    esac
  elif [ "$#" -eq 2 ] && [ "$1" = "--repo" ]; then
    slug="$2"
  else
    repo_visibility_usage >&2
    exit 2
  fi
  if repo_visibility_is_public "$slug"; then
    exit 0
  fi
  printf 'repo-visibility: the repository is not confirmed public: %s\n' "$slug" >&2
  exit 1
}

if [ "${BASH_SOURCE[0]:-$0}" = "$0" ]; then
  repo_visibility_main "$@"
fi
