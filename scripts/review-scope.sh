#!/usr/bin/env bash
# Deterministic, fail-closed pre-post scope filter for model-check comments.
# Reads a comment body, the pull request diff (or --diff) and/or an explicit
# --scope path list, and either passes unchanged, drops out-of-scope minor/nit
# findings with a Scope note, or refuses (exit 1).
set -euo pipefail

script="review-scope"

case "$-" in
  *x*)
    printf '%s: refusing to run with shell xtrace on; it would print values\n' "$script" >&2
    exit 2
    ;;
esac
case "${SHELLOPTS:-}" in
  *xtrace*)
    printf '%s: refusing to run with shell xtrace on; it would print values\n' "$script" >&2
    exit 2
    ;;
esac

usage() {
  cat <<'USAGE'
Usage: scripts/review-scope.sh --comment FILE
         [--repo OWNER/REPO --pr N | --diff FILE] [--scope FILE]
         [--out FILE | --in-place] [--sidecar FILE] [-h|--help]
       scripts/review-scope.sh payload --diff FILE --out-dir DIR [options]
       scripts/review-scope.sh fallback --lane NAME --exit-code N [options]

Filter or refuse a model-check comment whose citations fall outside the pull
request's changed paths or a caller-declared path scope. Deterministic only;
never calls a model and never posts.

Options:
  --comment FILE     Comment markdown file to check. Required.
  --repo OWNER/REPO  Repository holding the pull request (paired with --pr).
  --pr N             Pull request number, positive integer (paired with --repo).
  --diff FILE        Unified diff file to use instead of calling gh pr diff.
  --scope FILE       Caller-declared path scope file (one path per line;
                     blank lines and # comments ignored). Combined with the
                     diff when --repo/--pr or --diff is also given.
  --out FILE         Write the unchanged or rewritten body to FILE.
  --in-place         Overwrite --comment with the rewritten body when items
                     are dropped.
  --sidecar FILE     Write machine-readable decision metadata to FILE.
  -h, --help         Print this help and exit.

Recognised citation forms (matching review-citations):
  path:N             path:N-M            path:LN[-LM]
  path:N,M-P         path:N:column       path#LN[-LM]
  [label](path:N)    ./path:N (leading ./ stripped)
URLs (*://*) are skipped. Tokens without / or . (such as host:443 or step:1)
are treated as prose unless listed in the diff or scope.

Scope policy (fail closed):
  - Findings are parsed from list items or severity-prefixed lines (blocker,
    major, minor, nit). If a Findings: header claims > 0 findings and the
    parsed count does not match, or a finding lacks a severity, the comment
    is unparsable and refused (exit 1).
  - A finding with no recognised citation fails closed (refused, exit 1),
    because its scope cannot be verified.
  - A finding with any out-of-scope citation:
      * blocker or major -> refused (exit 1, nothing written to --out).
      * minor or nit     -> dropped from --out with a Scope note appended,
                            unless all findings would be dropped (refused,
                            exit 1).
  - Out-of-scope citations in non-finding prose are refused (exit 1).
  - Unreadable, missing, or empty diff or scope fails closed (exit 1 or 3).

Exit codes:
  0  in scope (unchanged, or rewritten with minor/nit drops recorded)
  1  refused by scope check, unparsable comment, or empty/unreadable diff/scope
  2  usage error
  3  gh is missing or gh pr diff failed
USAGE
}

usage_error() {
  printf '%s: %s\n' "$script" "$1" >&2
  exit 2
}

fail_closed() {
  printf '%s: %s\n' "$script" "$1" >&2
  exit 1
}

gh_error() {
  printf '%s: %s\n' "$script" "$1" >&2
  exit 3
}

review_payload_tmpd=""

review_payload_usage() {
  cat <<'USAGE'
Usage: scripts/review-scope.sh payload --diff FILE --out-dir DIR
         [--model ID] [--max-bytes N] [--locks-or-control-flow]

Write payload.diff, excluded.tsv, and route.json. Payloads over 30720 bytes
route to gemini-batch; smaller payloads route to fireworks-flex unless the
DeepSeek Flash locks/control-flow restriction requires repo-reading.
USAGE
}

review_fallback_usage() {
  cat <<'USAGE'
Usage: scripts/review-scope.sh fallback --lane NAME --exit-code N
         [--stderr FILE] --fallback-lane NAME [--fallbacks-used N] --out FILE

Allow one cross-lane fallback only for finish_reason=length or HTTP 404.
Never emit a same-lane retry.
USAGE
}

review_payload_lower() {
  printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]'
}

review_payload_is_lockfile() {
  local base="${1##*/}"
  case "$base" in
    package-lock.json | yarn.lock | pnpm-lock.yaml | Cargo.lock | go.sum | poetry.lock | uv.lock | Gemfile.lock | composer.lock | flake.lock | bun.lockb) return 0 ;;
  esac
  return 1
}

review_payload_is_generated() {
  case "$1" in
    *.pb.go | *.generated.* | *_generated.* | *.gen.go | *.gen.ts | *.min.js | *.min.css | *.snap | dist/* | */dist/* | build/* | */build/*) return 0 ;;
  esac
  return 1
}

review_payload_is_test() {
  local base="${1##*/}"
  case "$1" in
    test/* | */test/* | tests/* | */tests/* | spec/* | */spec/* | __tests__/* | */__tests__/*) return 0 ;;
  esac
  case "$base" in
    test_* | *_test.* | *.test.* | *_spec.*) return 0 ;;
  esac
  return 1
}

review_payload_is_control_flow() {
  local lower
  lower="$(review_payload_lower "$1")"
  case "$lower" in
    *lock* | .github/workflows/* | .github/*.yml | .github/*.yaml | scripts/*gate* | scripts/lib/*) return 0 ;;
  esac
  return 1
}

review_payload_mode() {
  local diff_file="" out_dir="" model="accounts/fireworks/routers/deepseek-v4p1-flash-1017-flex"
  local max_bytes=30720 locks_or_control_flow=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -h | --help) review_payload_usage; return 0 ;;
      --diff | --out-dir | --model | --max-bytes)
        [ "$#" -ge 2 ] || usage_error "payload: $1 needs a value"
        case "$1" in
          --diff) diff_file="$2" ;;
          --out-dir) out_dir="$2" ;;
          --model) model="$2" ;;
          --max-bytes) max_bytes="$2" ;;
        esac
        shift 2
        ;;
      --locks-or-control-flow) locks_or_control_flow=1; shift ;;
      *) usage_error "payload: unknown argument: $1" ;;
    esac
  done

  [ -n "$diff_file" ] || usage_error "payload: --diff is required"
  [ -n "$out_dir" ] || usage_error "payload: --out-dir is required"
  case "$max_bytes" in '' | *[!0-9]*) usage_error "payload: --max-bytes must be a non-negative integer" ;; esac
  [ "${#max_bytes}" -le 9 ] || usage_error "payload: --max-bytes is too large"
  max_bytes=$((10#$max_bytes))
  if [ ! -f "$diff_file" ] || [ ! -r "$diff_file" ] || [ ! -s "$diff_file" ]; then
    fail_closed "payload: unreadable or empty diff: $diff_file"
  fi
  command -v jq >/dev/null 2>&1 || fail_closed "payload: jq is required"

  local raw_bytes section first_line old_p new_p p reason sim
  local has_rename_from has_rename_to has_hunk excluded_json review_args
  local payload_bytes lane route_reason locks_json excluded_count
  review_payload_tmpd="$(mktemp -d "${TMPDIR:-/tmp}/review-payload.XXXXXX")" || fail_closed "payload: could not create temporary directory"
  trap 'rm -rf "$review_payload_tmpd"' EXIT
  mkdir -p "$review_payload_tmpd/sections" "$out_dir"
  rm -f "$out_dir/payload.diff" "$out_dir/excluded.tsv" "$out_dir/route.json"
  : > "$out_dir/payload.diff"
  : > "$out_dir/excluded.tsv"
  raw_bytes="$(wc -c < "$diff_file" | tr -d '[:space:]')"

  if ! awk -v sec_dir="$review_payload_tmpd/sections" '
    /^diff --git / {
      if (out != "") close(out)
      idx++
      out = sprintf("%s/%06d.diff", sec_dir, idx)
    }
    idx > 0 { print > out }
    END {
      if (out != "") close(out)
      if (idx == 0) exit 1
    }
  ' "$diff_file"; then
    fail_closed "payload: unreadable or empty diff: $diff_file"
  fi

  for section in "$review_payload_tmpd/sections"/*.diff; do
    [ -e "$section" ] || continue
    first_line="$(head -n 1 "$section")"
    old_p=""
    new_p=""
    case "$first_line" in
      "diff --git a/"*" b/"*)
        old_p="${first_line#diff --git a/}"
        old_p="${old_p%% b/*}"
        new_p="${first_line#* b/}"
        ;;
    esac
    p="$(sed -n 's|^--- a/||p' "$section" | head -n 1)"
    [ -z "$p" ] || old_p="$p"
    p="$(sed -n 's|^+++ b/||p' "$section" | head -n 1)"
    [ -z "$p" ] || new_p="$p"

    has_rename_from=0
    has_rename_to=0
    if grep -q '^rename from ' "$section"; then
      has_rename_from=1
      old_p="$(sed -n 's/^rename from //p' "$section" | head -n 1)"
    fi
    if grep -q '^rename to ' "$section"; then
      has_rename_to=1
      new_p="$(sed -n 's/^rename to //p' "$section" | head -n 1)"
    fi
    sim="$(sed -n 's/^similarity index \([0-9][0-9]*\)%.*/\1/p' "$section" | head -n 1)"
    case "$sim" in '' | *[!0-9]*) sim=0 ;; esac
    has_hunk=0
    if grep -q '^@@' "$section"; then has_hunk=1; fi

    if [ -z "$old_p" ] && [ -z "$new_p" ]; then
      locks_or_control_flow=1
    else
      for p in "$old_p" "$new_p"; do
        if [ -n "$p" ] && review_payload_is_control_flow "$p"; then
          locks_or_control_flow=1
        fi
      done
    fi

    reason=""
    for p in "$old_p" "$new_p"; do
      if [ -n "$p" ] && review_payload_is_lockfile "$p"; then
        reason="lockfile"
        break
      fi
    done
    if [ -z "$reason" ]; then
      for p in "$old_p" "$new_p"; do
        if [ -n "$p" ] && review_payload_is_generated "$p"; then
          reason="generated"
          break
        fi
      done
    fi
    if [ -z "$reason" ] && [ "$has_rename_from" = 1 ] && [ "$has_rename_to" = 1 ] &&
      [ "$sim" -ge 95 ] && [ "$has_hunk" = 0 ] &&
      { { [ -n "$old_p" ] && review_payload_is_test "$old_p"; } ||
        { [ -n "$new_p" ] && review_payload_is_test "$new_p"; }; }; then
      reason="test-move"
    fi
    if [ -n "$reason" ]; then
      printf '%s\t%s\n' "${new_p:-$old_p}" "$reason" >> "$out_dir/excluded.tsv"
    else
      cat "$section" >> "$out_dir/payload.diff"
    fi
  done

  payload_bytes="$(wc -c < "$out_dir/payload.diff" | tr -d '[:space:]')"
  lane="fireworks-flex"
  route_reason="payload is within the $max_bytes-byte threshold"
  if [ ! -s "$out_dir/payload.diff" ]; then
    lane="none"
    route_reason="payload is empty after exclusions"
  elif [ "$payload_bytes" -gt "$max_bytes" ]; then
    lane="gemini-batch"
    route_reason="payload exceeds the $max_bytes-byte threshold"
  else
    local lower_model
    lower_model="$(review_payload_lower "$model")"
    case "$lower_model" in
      *deepseek*)
        case "$lower_model" in
          *flash*)
            if [ "$locks_or_control_flow" = 1 ]; then
              lane="repo-reading"
              route_reason="DeepSeek Flash is restricted for locks or control flow"
            fi
            ;;
        esac
        ;;
    esac
  fi

  case "$model" in
    accounts/fireworks/routers/glm-5p3-flex | accounts/fireworks/routers/glm-5p3-flash-flex)
      review_args='["--review","--reasoning-effort","low","--max-tokens","16384"]'
      ;;
    *)
      review_args='["--review","--reasoning-effort","none","--max-tokens","8192"]'
      ;;
  esac
  excluded_json="$(jq -R -s 'split("\n") | map(select(length > 0) | split("\t") | {path:.[0], reason:.[1]})' "$out_dir/excluded.tsv")"
  locks_json=false
  [ "$locks_or_control_flow" = 0 ] || locks_json=true
  jq -n \
    --arg lane "$lane" \
    --arg reason "$route_reason" \
    --argjson payload_bytes "$payload_bytes" \
    --argjson raw_bytes "$raw_bytes" \
    --argjson threshold_bytes "$max_bytes" \
    --argjson excluded "$excluded_json" \
    --argjson locks_or_control_flow "$locks_json" \
    --argjson review_args "$review_args" \
    '{lane:$lane,payload_bytes:$payload_bytes,raw_bytes:$raw_bytes,threshold_bytes:$threshold_bytes,excluded:$excluded,locks_or_control_flow:$locks_or_control_flow,review_args:$review_args,reason:$reason}' \
    > "$out_dir/route.json"
  excluded_count="$(wc -l < "$out_dir/excluded.tsv" | tr -d '[:space:]')"
  printf '%s: lane=%s payload_bytes=%s raw_bytes=%s threshold_bytes=%s excluded=%s\n' \
    "$script" "$lane" "$payload_bytes" "$raw_bytes" "$max_bytes" "$excluded_count"
  return 0
}

review_fallback_mode() {
  local lane="" exit_code="" stderr_file="" fallback_lane="" fallbacks_used=0 out_file=""
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -h | --help) review_fallback_usage; return 0 ;;
      --lane | --exit-code | --stderr | --fallback-lane | --fallbacks-used | --out)
        [ "$#" -ge 2 ] || usage_error "fallback: $1 needs a value"
        case "$1" in
          --lane) lane="$2" ;;
          --exit-code) exit_code="$2" ;;
          --stderr) stderr_file="$2" ;;
          --fallback-lane) fallback_lane="$2" ;;
          --fallbacks-used) fallbacks_used="$2" ;;
          --out) out_file="$2" ;;
        esac
        shift 2
        ;;
      *) usage_error "fallback: unknown argument: $1" ;;
    esac
  done
  [ -n "$lane" ] || usage_error "fallback: --lane is required"
  [ -n "$exit_code" ] || usage_error "fallback: --exit-code is required"
  [ -n "$fallback_lane" ] || usage_error "fallback: --fallback-lane is required"
  [ -n "$out_file" ] || usage_error "fallback: --out is required"
  case "$exit_code" in '' | *[!0-9]*) usage_error "fallback: --exit-code must be a non-negative integer" ;; esac
  case "$fallbacks_used" in '' | *[!0-9]*) usage_error "fallback: --fallbacks-used must be a non-negative integer" ;; esac
  [ "${#exit_code}" -le 9 ] || usage_error "fallback: --exit-code is too large"
  [ "${#fallbacks_used}" -le 9 ] || usage_error "fallback: --fallbacks-used is too large"
  exit_code=$((10#$exit_code))
  fallbacks_used=$((10#$fallbacks_used))
  if [ -n "$stderr_file" ] && { [ ! -f "$stderr_file" ] || [ ! -r "$stderr_file" ]; }; then
    usage_error "fallback: --stderr must be a readable file"
  fi
  command -v jq >/dev/null 2>&1 || fail_closed "fallback: jq is required"
  rm -f "$out_file"

  local trigger="" action="stop" next_lane="" reason=""
  if [ "$exit_code" = 65 ]; then
    trigger="finish_reason=length"
  elif [ -n "$stderr_file" ] && grep -Fq 'finish_reason=length' "$stderr_file"; then
    trigger="finish_reason=length"
  elif [ -n "$stderr_file" ] && grep -Fq 'HTTP 404' "$stderr_file"; then
    trigger="http-404"
  fi

  if [ "$fallbacks_used" -ge 1 ]; then
    reason="at most one cross-lane fallback is allowed"
  elif [ "$fallback_lane" = "$lane" ]; then
    reason="no same-lane retry"
  elif [ -z "$trigger" ]; then
    reason="no automatic fallback for this failure"
  else
    action="fallback"
    next_lane="$fallback_lane"
    fallbacks_used=1
    reason="one cross-lane fallback after $trigger"
  fi

  jq -n \
    --arg action "$action" \
    --arg failed_lane "$lane" \
    --arg next_lane "$next_lane" \
    --arg trigger "$trigger" \
    --arg reason "$reason" \
    --argjson fallbacks_used "$fallbacks_used" \
    '{action:$action,failed_lane:$failed_lane,next_lane:(if $next_lane == "" then null else $next_lane end),trigger:(if $trigger == "" then null else $trigger end),fallbacks_used:$fallbacks_used,reason:$reason}' \
    > "$out_file"
  printf '%s: action=%s failed_lane=%s next_lane=%s trigger=%s\n' \
    "$script" "$action" "$lane" "${next_lane:-null}" "${trigger:-null}"
  if [ "$action" = fallback ]; then return 0; fi
  return 1
}

case "${1:-}" in
  payload)
    shift
    review_payload_mode "$@" || exit $?
    exit 0
    ;;
  fallback)
    shift
    review_fallback_mode "$@" || exit $?
    exit 0
    ;;
esac

comment_file=""
repo=""
pr=""
diff_file=""
scope_file=""
out_file=""
in_place=0
sidecar_file=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --comment)
      [ "$#" -ge 2 ] || usage_error "--comment needs a file"
      comment_file="$2"
      shift 2
      ;;
    --comment=*)
      comment_file="${1#--comment=}"
      shift
      ;;
    --repo)
      [ "$#" -ge 2 ] || usage_error "--repo needs an owner/repo value"
      repo="$2"
      shift 2
      ;;
    --repo=*)
      repo="${1#--repo=}"
      shift
      ;;
    --pr)
      [ "$#" -ge 2 ] || usage_error "--pr needs a positive integer"
      pr="$2"
      shift 2
      ;;
    --pr=*)
      pr="${1#--pr=}"
      shift
      ;;
    --diff)
      [ "$#" -ge 2 ] || usage_error "--diff needs a file"
      diff_file="$2"
      shift 2
      ;;
    --diff=*)
      diff_file="${1#--diff=}"
      shift
      ;;
    --scope)
      [ "$#" -ge 2 ] || usage_error "--scope needs a file"
      scope_file="$2"
      shift 2
      ;;
    --scope=*)
      scope_file="${1#--scope=}"
      shift
      ;;
    --out)
      [ "$#" -ge 2 ] || usage_error "--out needs a file"
      out_file="$2"
      shift 2
      ;;
    --out=*)
      out_file="${1#--out=}"
      shift
      ;;
    --in-place)
      in_place=1
      shift
      ;;
    --sidecar)
      [ "$#" -ge 2 ] || usage_error "--sidecar needs a file"
      sidecar_file="$2"
      shift 2
      ;;
    --sidecar=*)
      sidecar_file="${1#--sidecar=}"
      shift
      ;;
    *)
      usage_error "unknown argument: $1"
      ;;
  esac
done

[ -n "$comment_file" ] || usage_error "--comment is required"
if [ "$in_place" -eq 1 ] && [ -n "$out_file" ]; then
  usage_error "--in-place and --out cannot be used together"
fi
if [ -n "$repo" ] && [ -z "$pr" ]; then
  usage_error "--repo requires --pr"
fi
if [ -n "$pr" ] && [ -z "$repo" ]; then
  usage_error "--pr requires --repo"
fi
if [ -n "$diff_file" ] && [ -n "$repo" ]; then
  usage_error "--diff cannot be combined with --repo/--pr"
fi
if [ -z "$diff_file" ] && [ -z "$repo" ] && [ -z "$scope_file" ]; then
  usage_error "provide --repo/--pr, --diff, or --scope"
fi

if [ -n "$repo" ]; then
  if ! [[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    usage_error "--repo must be owner/repo: $repo"
  fi
  case "$pr" in
    ''|*[!0-9]*) usage_error "--pr must be a positive integer: ${pr:-empty}" ;;
  esac
  pr=$((10#$pr))
  [ "$pr" -gt 0 ] || usage_error "--pr must be a positive integer: $pr"
fi

[ ! -L "$comment_file" ] || fail_closed "--comment must not be a symlink: $comment_file"
if [ ! -f "$comment_file" ] || [ ! -r "$comment_file" ]; then
  fail_closed "--comment is missing or unreadable: $comment_file"
fi

if [ -n "$out_file" ] && [ -L "$out_file" ]; then
  fail_closed "--out must not be a symlink: $out_file"
fi
if [ -n "$sidecar_file" ] && [ -L "$sidecar_file" ]; then
  fail_closed "--sidecar must not be a symlink: $sidecar_file"
fi

# shellcheck source-path=SCRIPTDIR
# shellcheck source=lib/review-scope.sh
. "$(cd "$(dirname "$0")" && pwd)/lib/review-scope.sh"

tmp_diff=""
tmp_err=""
tmp_out=""

# shellcheck disable=SC2317,SC2329
cleanup() {
  [ -z "$tmp_diff" ] || rm -f "$tmp_diff" 2>/dev/null || true
  [ -z "$tmp_err" ] || rm -f "$tmp_err" 2>/dev/null || true
  [ -z "$tmp_out" ] || rm -f "$tmp_out" 2>/dev/null || true
}
trap cleanup EXIT

allowed_paths=""

if [ -n "$repo" ]; then
  command -v gh >/dev/null 2>&1 || gh_error "gh is required"
  tmp_diff="$(mktemp "${TMPDIR:-/tmp}/review-scope.diff.XXXXXX")" || gh_error "could not create temporary file"
  tmp_err="$(mktemp "${TMPDIR:-/tmp}/review-scope.err.XXXXXX")" || gh_error "could not create temporary file"
  if ! gh pr diff "$pr" --repo "$repo" </dev/null >"$tmp_diff" 2>"$tmp_err"; then
    err_line=""
    IFS= read -r err_line < "$tmp_err" || true
    gh_error "gh pr diff failed for $repo#$pr: $err_line"
  fi
  diff_file="$tmp_diff"
fi

if [ -n "$diff_file" ]; then
  [ ! -L "$diff_file" ] || fail_closed "--diff must not be a symlink: $diff_file"
  diff_paths="$(review_scope_diff_paths "$diff_file")" ||
    fail_closed "unreadable or empty diff: $diff_file"
  allowed_paths="$diff_paths"
fi

if [ -n "$scope_file" ]; then
  [ ! -L "$scope_file" ] || fail_closed "--scope must not be a symlink: $scope_file"
  scope_paths="$(review_scope_read_scope_file "$scope_file")" ||
    fail_closed "unreadable or empty scope file: $scope_file"
  if [ -z "$allowed_paths" ]; then
    allowed_paths="$scope_paths"
  else
    allowed_paths="$allowed_paths"$'\n'"$scope_paths"
  fi
fi

target_out="$out_file"
if [ "$in_place" -eq 1 ]; then
  tmp_out="$(mktemp "${TMPDIR:-/tmp}/review-scope.out.XXXXXX")" || fail_closed "could not create temporary file"
  target_out="$tmp_out"
fi

status="$(review_scope_apply "$comment_file" "$allowed_paths" "$target_out" "$sidecar_file" "$script")" || exit 1

if [ "$in_place" -eq 1 ] && [ "$status" = "rewritten" ]; then
  mv "$tmp_out" "$comment_file"
  tmp_out=""
fi

exit 0
