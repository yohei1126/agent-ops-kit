#!/usr/bin/env bash
# Resolve the GitHub token variable required for a repository owner and check
# that a caller selected that variable. Source this file; sourcing has no side
# effects beyond defining functions.
#
# The owner mapping is consumer configuration. GH_TOKEN_OWNERS_FILE overrides
# the default path, $HOME/.config/agent-ops-kit/gh-token-owners.json. The file
# is a JSON object whose keys are owner names and whose values are environment
# variable names. Token values are never printed.
#
# Exit statuses:
#   0  success
#   1  the selected token variable does not match the owner mapping
#   2  usage input, mapping, owner lookup, or empty-token failure
#   3  jq is missing
# shellcheck shell=bash
set -u

gh_token_var_name_re='^[A-Za-z_][A-Za-z0-9_]*$'
gh_token_owner_re='^[A-Za-z0-9][A-Za-z0-9-]*$'

gh_token_error() {
  printf 'gh-token: %s\n' "$1" >&2
}

gh_token_mapping_path() {
  if [ -n "${GH_TOKEN_OWNERS_FILE:-}" ]; then
    printf '%s\n' "$GH_TOKEN_OWNERS_FILE"
  else
    printf '%s\n' "${HOME:-}/.config/agent-ops-kit/gh-token-owners.json"
  fi
}

gh_token_valid_var_name() {
  [[ $1 =~ $gh_token_var_name_re ]]
}

# gh_token_subject_owner <owner|owner/repo>
# Prints the owner. The repository part is not needed for lookup, but its
# shape is validated here so error examples cannot contain extra path parts.
gh_token_subject_owner() {
  local subject="$1"
  local owner

  case "$subject" in
    ''|/*|*/|*//*|*/*/*)
      gh_token_error "expected OWNER or OWNER/REPO, got: $subject"
      return 2
      ;;
  esac
  owner="${subject%%/*}"
  if ! [[ $owner =~ $gh_token_owner_re ]]; then
    gh_token_error "invalid GitHub owner name: $owner"
    return 2
  fi
  printf '%s\n' "$owner"
}

# gh_token_var_for_owner <owner|owner/repo>
# Prints the name of the environment variable configured for the owner.
gh_token_var_for_owner() {
  local subject="$1"
  local owner path required

  if ! owner="$(gh_token_subject_owner "$subject")"; then
    return 2
  fi
  path="$(gh_token_mapping_path)"

  if ! command -v jq >/dev/null 2>&1; then
    gh_token_error 'jq is required to read the owner-token mapping'
    return 3
  fi
  if [ ! -f "$path" ]; then
    gh_token_error "owner-token mapping not found: $path"
    return 2
  fi
  if [ ! -r "$path" ]; then
    gh_token_error "owner-token mapping is not readable: $path"
    return 2
  fi
  if ! jq -e 'type == "object"' "$path" >/dev/null 2>&1; then
    gh_token_error "owner-token mapping is not a valid JSON object: $path"
    return 2
  fi
  if ! jq -e --arg owner "$owner" 'has($owner)' "$path" >/dev/null 2>&1; then
    gh_token_error "owner is not in the owner-token mapping: $owner"
    return 2
  fi

  required="$(jq -r --arg owner "$owner" '.[$owner]' "$path" 2>/dev/null)"
  if ! gh_token_valid_var_name "$required"; then
    gh_token_error "mapping for owner $owner does not contain a valid environment variable name"
    return 2
  fi
  printf '%s\n' "$required"
}

gh_token_correct_usage() {
  local subject="$1"
  local required="$2"
  local target

  case "$subject" in
    */*) target="$subject" ;;
    *) target="$subject/repo" ;;
  esac
  printf 'gh-token: correct use: GH_TOKEN="$%s" gh ... -R %s\n' "$required" "$target" >&2
}

# gh_token_check <owner|owner/repo> <selected-variable-name>
# The selected variable is the source variable whose value the caller intends
# to copy into GH_TOKEN. It must be exactly the variable configured for the
# owner. The matching variable must also be set and non-empty.
gh_token_check() {
  local subject="$1"
  local selected="$2"
  local owner required

  if ! gh_token_valid_var_name "$selected"; then
    # Do not echo the rejected argument: a caller that passed a token value
    # by mistake would otherwise leak it.
    gh_token_error "invalid token variable name (expected an environment variable name)"
    return 2
  fi
  local lookup_status=0
  required="$(gh_token_var_for_owner "$subject")" || lookup_status=$?
  if [ "$lookup_status" -ne 0 ]; then
    # Keep the lookup status, including 3 when jq is missing.
    return "$lookup_status"
  fi
  owner="$(gh_token_subject_owner "$subject")"

  if [ "$selected" != "$required" ]; then
    # The selected argument is not echoed: it may be a token value passed by mistake.
    gh_token_error "owner $owner requires token variable $required, but a different variable was selected"
    gh_token_correct_usage "$subject" "$required"
    return 1
  fi
  if [ -z "${!required:-}" ]; then
    gh_token_error "required token variable $required is unset or empty"
    gh_token_correct_usage "$subject" "$required"
    return 2
  fi
  return 0
}
