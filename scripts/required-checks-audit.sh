#!/usr/bin/env bash
# Read-only audit of check runs on the default branch that are not required
# by an active ruleset or by classic branch protection.
set -euo pipefail

script="required-checks-audit"

usage() {
  cat <<'USAGE'
Usage: scripts/required-checks-audit.sh --repo OWNER/REPO [--repo OWNER/REPO ...]

List CI jobs that ran on the default branch but are not required by the
repository's active rulesets or classic branch protection.

Options:
  --repo OWNER/REPO  Repository to audit. Repeat for each repository.
  -h, --help         Print this help and exit.

This script is read-only. It only performs GET requests through gh api and
never changes rulesets, branch protection, or repository settings.

Output rows are: REPO  BRANCH  JOB  PROTECTION. PROTECTION is ruleset,
classic, ruleset+classic, or none. A trailing question mark means classic
branch protection could not be read, so the rows use rulesets only.

Exit codes: 0 no unrequired jobs found, 1 at least one unrequired job, 2
usage error, missing gh or jq, gh failure other than the classic-protection
404/403 cases, or unreadable JSON. Unknown classic protection is a warning
and does not change the exit code.
USAGE
}

usage_error() {
  printf '%s: %s\n' "$script" "$1" >&2
  exit 2
}

repos=""
have_repo=0

add_repo() {
  if ! [[ "$1" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    usage_error "--repo must be owner/repo: $1"
  fi
  repos="$repos$1"$'\n'
  have_repo=1
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --repo)
      if [ "$#" -lt 2 ]; then
        usage_error "--repo needs an owner/repo value"
      fi
      add_repo "$2"
      shift 2
      ;;
    --repo=*)
      add_repo "${1#--repo=}"
      shift
      ;;
    *)
      usage_error "unknown argument: $1"
      ;;
  esac
done

if [ "$have_repo" -eq 0 ]; then
  usage_error "--repo is required"
fi

if ! command -v gh >/dev/null 2>&1; then
  usage_error "gh is required"
fi
if ! command -v jq >/dev/null 2>&1; then
  usage_error "jq is required"
fi

gh_err="$(mktemp "${TMPDIR:-/tmp}/required-checks-audit.XXXXXX")" ||
  usage_error "could not create a temporary file"
trap 'rm -f "$gh_err"' EXIT
trap 'rm -f "$gh_err"; exit 129' HUP
trap 'rm -f "$gh_err"; exit 130' INT
trap 'rm -f "$gh_err"; exit 143' TERM

jq_repo_branch='
if type == "object" and (.default_branch | type) == "string"
    and .default_branch != "" then
  .default_branch
else
  error("bad repository response")
end
'

jq_rules_count='
if type != "array" then
  error("bad rules response")
else
  [.[] | select(type == "object" and .type == "required_status_checks")]
  | length
end
'

jq_rules_contexts='
if type != "array" then
  error("bad rules response")
else
  [.[] | select(type == "object" and .type == "required_status_checks")
    | if (.parameters | type) == "object"
        and ((.parameters.required_status_checks // []) | type) == "array"
      then
        .parameters.required_status_checks[]
      else
        empty
      end
    | select(type == "object" and (.context | type) == "string")
    | .context]
  | unique | .[] | @json
end
'

jq_classic_present='
if type != "object" then
  error("bad protection response")
elif ((.required_status_checks // null) | type) == "object" then
  1
else
  0
end
'

jq_classic_contexts='
if type != "object" then
  error("bad protection response")
else
  [if ((.required_status_checks // null) | type) == "object" then
     ((.required_status_checks.contexts // [])
       | if type == "array" then .[] else empty end | strings),
     ((.required_status_checks.checks // [])
       | if type == "array" then .[] else empty end
       | select(type == "object" and (.context | type) == "string")
       | .context)
   else
     empty
   end]
  | unique | .[] | @json
end
'

jq_check_counts='
if type == "object" and (.total_count | type) == "number"
    and (.check_runs | type) == "array" then
  [(.total_count | tostring), ((.check_runs | length) | tostring)] | join(" ")
else
  error("bad check-runs response")
end
'

jq_check_names='
if type != "object" or (.total_count | type) != "number"
    or (.check_runs | type) != "array" then
  error("bad check-runs response")
elif ([.check_runs[]
    | select((type != "object") or ((.name | type) != "string"))]
    | length) != 0 then
  error("bad check-run object")
else
  [.check_runs[].name] | unique | .[] | @json
end
'

gh_failed() {
  local first_line=""
  IFS= read -r first_line < "$gh_err" || true
  printf '%s: gh failed for %s: %s\n' "$script" "$1" "$first_line" >&2
  exit 2
}

bad_json() {
  printf '%s: could not read the %s JSON for %s\n' "$script" "$1" "$2" >&2
  exit 2
}

list_contains() {
  local needle="$1"
  local haystack="$2"
  local line

  while IFS= read -r line; do
    if [ -n "$line" ] && [ "$line" = "$needle" ]; then
      return 0
    fi
  done <<LIST
$haystack
LIST
  return 1
}

repo_count=0
unrequired=0

while IFS= read -r repo; do
  [ -n "$repo" ] || continue

  if ! repo_json="$(gh api "repos/$repo" </dev/null 2>"$gh_err")"; then
    gh_failed "$repo"
  fi
  if ! branch="$(printf '%s' "$repo_json" |
    jq -r "$jq_repo_branch" 2>/dev/null)"; then
    bad_json repository "$repo"
  fi

  encoded_branch="$branch"
  case "$branch" in
    */*) encoded_branch="${branch//\//%2F}" ;;
  esac

  if ! rules_json="$(gh api \
    "repos/$repo/rules/branches/$encoded_branch" </dev/null 2>"$gh_err")"; then
    gh_failed "$repo"
  fi
  if ! rules_count="$(printf '%s' "$rules_json" |
    jq -r "$jq_rules_count" 2>/dev/null)"; then
    bad_json rules "$repo"
  fi
  if ! rules_contexts="$(printf '%s' "$rules_json" |
    jq -r "$jq_rules_contexts" 2>/dev/null)"; then
    bad_json rules "$repo"
  fi

  classic_state=none
  classic_contexts=""
  classic_present=0
  if classic_json="$(gh api \
    "repos/$repo/branches/$encoded_branch/protection" \
    </dev/null 2>"$gh_err")"; then
    if ! classic_present="$(printf '%s' "$classic_json" |
      jq -r "$jq_classic_present" 2>/dev/null)"; then
      bad_json protection "$repo"
    fi
    if ! classic_contexts="$(printf '%s' "$classic_json" |
      jq -r "$jq_classic_contexts" 2>/dev/null)"; then
      bad_json protection "$repo"
    fi
    if [ "$classic_present" = 1 ]; then
      classic_state=present
    fi
  else
    error_status="$(printf '%s' "$classic_json" |
      jq -r '(.status // "") | tostring' 2>/dev/null || true)"
    error_message="$(printf '%s' "$classic_json" |
      jq -r '.message // ""' 2>/dev/null || true)"
    if [ "$error_status" = 404 ] &&
      [ "$error_message" = "Branch not protected" ]; then
      classic_state=none
    elif [ "$error_status" = 403 ]; then
      classic_state=unknown
      printf '%s: %s: classic branch protection unreadable (HTTP 403); rows use rulesets only\n' \
        "$script" "$repo" >&2
    else
      gh_failed "$repo"
    fi
  fi

  if ! check_json="$(gh api --paginate \
    "repos/$repo/commits/$encoded_branch/check-runs?per_page=100" \
    </dev/null 2>"$gh_err")"; then
    gh_failed "$repo"
  fi
  # --paginate prints one JSON document per page; merge them into one.
  if ! check_json="$(printf '%s' "$check_json" | jq -s '
    if length == 0 then error("no page")
    elif all(.[]; type == "object" and (.check_runs | type) == "array")
    then {total_count: .[0].total_count,
          check_runs: [.[].check_runs[]]}
    else error("bad page") end' 2>/dev/null)"; then
    bad_json check-runs "$repo"
  fi
  if ! check_counts="$(printf '%s' "$check_json" |
    jq -r "$jq_check_counts" 2>/dev/null)"; then
    bad_json check-runs "$repo"
  fi
  if ! job_json_lines="$(printf '%s' "$check_json" |
    jq -r "$jq_check_names" 2>/dev/null)"; then
    bad_json check-runs "$repo"
  fi

  total_count="${check_counts%% *}"
  returned_count="${check_counts#* }"
  if [ "$total_count" -gt "$returned_count" ]; then
    printf '%s: %s: check-runs response may be truncated (total_count %s, received %s)\n' \
      "$script" "$repo" "$total_count" "$returned_count" >&2
  fi

  protection=none
  if [ "$rules_count" -gt 0 ] && [ "$classic_state" = present ]; then
    protection=ruleset+classic
  elif [ "$rules_count" -gt 0 ]; then
    protection=ruleset
  elif [ "$classic_state" = present ]; then
    protection=classic
  fi
  if [ "$classic_state" = unknown ]; then
    protection="$protection?"
  fi

  required_contexts="$rules_contexts"
  if [ -n "$classic_contexts" ]; then
    if [ -n "$required_contexts" ]; then
      required_contexts="$required_contexts"$'\n'"$classic_contexts"
    else
      required_contexts="$classic_contexts"
    fi
  fi

  repo_count=$((repo_count + 1))
  while IFS= read -r job_json; do
    [ -n "$job_json" ] || continue
    if ! list_contains "$job_json" "$required_contexts"; then
      if ! job_name="$(printf '%s' "$job_json" |
        jq -r '. | gsub("[\t\r\n]+"; " ")' 2>/dev/null)"; then
        bad_json check-runs "$repo"
      fi
      printf '%s  %s  %s  %s\n' "$repo" "$branch" "$job_name" "$protection"
      unrequired=$((unrequired + 1))
    fi
  done <<ROWS
$job_json_lines
ROWS
done <<REPOS
$repos
REPOS

printf 'summary: %s repos, %s jobs not required\n' "$repo_count" "$unrequired"

if [ "$unrequired" -gt 0 ]; then
  exit 1
fi
exit 0
