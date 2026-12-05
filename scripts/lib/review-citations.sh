#!/usr/bin/env bash
# review-citations named check for scripts/dev-loop-gate.sh.
# Sourced by the gate script, never run on its own. It expects row(), repo,
# expect_head_arg, and comment_arg to come from the caller.
set -u

repo="${repo:-}"
expect_head_arg="${expect_head_arg:-}"
comment_arg="${comment_arg:-}"
review_citations_tmp=""
review_citations_err=""

usage_review_citations() {
  cat <<'EOF'
usage: dev-loop-gate.sh --check review-citations --comment <file>
                        --expect-head <sha> [--repo <checkout>]

--comment (a readable regular file) and --expect-head are required, except
in CI mode without --comment (see below).
--repo must be checked out at --expect-head, so citations resolve against
the head the review saw. Hex case in --expect-head does not matter.

Accepted citation forms:
  path:N
  path:N-M
  path:LN-LM
  path:N,M-P          (comma lists; each range is checked)
  path:N:column       (optional column suffix is ignored)
  path#LN-LM

URLs (any word containing ://) are skipped. A file tracked at HEAD is a
citation whatever its name (Makefile:3, .gitignore:2). An untracked word
counts only when it looks like a path, with a slash or a source or doc
extension such as .sh or .md; other words such as host:443 are prose.

Each bad citation prints one RC FAIL row, and a summary row counts them.
Line counts come from git show HEAD:<path>, not the work tree, so local
edits do not change the result. A comment with no citations passes with
one row saying so.

FAIL action                                          When
not a tracked file at <head>                         The path is not a file in the HEAD commit
line N is past the end (M lines at <head>)           A cited line is beyond the file's last line
line 0 is not a valid line                           A citation of line 0
reversed range                                       A range such as :20-10

Any FAIL exits 1, and so does a checkout at another head.

CI mode runs this check as a step of the pull request's own workflow.
DEV_LOOP_CI=1 turns it on; unset, empty, or 0 is off (the behavior above),
and any other value exits 2. There is no flag for it. With --comment, CI
mode changes nothing and gh is not called. Without --comment, the check
reads the model-check comment already posted for the head:
  - The head comes from --expect-head, then DEV_LOOP_EXPECT_HEAD, then
    .pull_request.head.sha in the JSON file named by GITHUB_EVENT_PATH. The
    pull request comes from DEV_LOOP_PR, then .pull_request.number in that
    file. The repository comes from GITHUB_REPOSITORY (owner/repo). A missing
    pull request or head exits 2.
  - It runs gh pr view <n> --repo <owner/repo> --json headRefOid,comments. A
    live head that does not start with the expected head is an RC head FAIL.
  - A comment counts when its first line starts with "Model: " and it has a
    line "model-check-head: <sha>" or "gemini-batch-head: <sha>" (7 to 40
    hex chars) for that head. The latest such comment by createdAt is
    checked with the rules above, so a bad path:line still FAILs.
  - No such comment yet is a SKIP row and exit 0, so this step can sit in the
    same workflow as the build and become blocking once a comment exists.
    DEV_LOOP_CI_REQUIRE_COMMENT=1 makes that case a FAIL instead (fail
    closed). Either way the check never posts or starts a model check.
  - The checkout must be at the head, as above.

Exit codes:
  0  pass, or CI mode SKIP
  1  any FAIL, or a checkout at another head
  2  usage error (missing or unreadable --comment, or a missing, non-hex,
     or shorter than 7 --expect-head; in CI mode a missing pull request or
     head, a bad DEV_LOOP_CI value, or a bad GITHUB_REPOSITORY)
  3  git missing (shared gate precondition); in CI mode gh or jq missing,
     a gh failure, or unreadable gh output
EOF
}

# Returns 0 when DEV_LOOP_CI is 1 and 1 when it is off. Any other value exits 2.
review_citations_ci_enabled() {
  case "${DEV_LOOP_CI:-}" in
    '' | 0) return 1 ;;
    1) return 0 ;;
  esac
  printf 'dev-loop-gate: DEV_LOOP_CI must be 0 or 1: %s\n' "$DEV_LOOP_CI" >&2
  exit 2
}

# One jq -e field from the GITHUB_EVENT_PATH file, or nothing.
review_citations_event_field() {
  local ev="${GITHUB_EVENT_PATH:-}"
  if [ -n "$ev" ] && [ -f "$ev" ] && [ -r "$ev" ]; then
    jq -er "$1" "$ev" 2>/dev/null || true
  fi
}

# CI mode without --comment. Sets expect_head_arg and, when a model-check
# comment exists for that head, comment_arg (a temp file removed on exit).
# Sets review_citations_skip=1 when none exists. Exits 2 or 3 on bad input.
review_citations_ci_fetch() {
  local pr slug gh_json first_line status found
  local slug_re='^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$'

  if ! command -v jq >/dev/null 2>&1; then
    printf 'dev-loop-gate: jq is required for review-citations in CI mode\n' >&2
    exit 3
  fi
  if [ -z "$expect_head_arg" ]; then
    expect_head_arg="${DEV_LOOP_EXPECT_HEAD:-}"
  fi
  if [ -z "$expect_head_arg" ]; then
    expect_head_arg="$(review_citations_event_field '.pull_request.head.sha | strings')"
  fi
  pr="${DEV_LOOP_PR:-}"
  if [ -z "$pr" ]; then
    pr="$(review_citations_event_field '.pull_request.number | numbers | tostring')"
  fi
  if [ -z "$expect_head_arg" ] || [ -z "$pr" ]; then
    printf 'dev-loop-gate: review-citations in CI mode needs the pull request number and head: pass --expect-head, set DEV_LOOP_PR and DEV_LOOP_EXPECT_HEAD, or run on a pull_request event with GITHUB_EVENT_PATH\n' >&2
    exit 2
  fi
  case "$pr" in
    *[!0-9]*)
      printf 'dev-loop-gate: DEV_LOOP_PR must be a number: %s\n' "$pr" >&2
      exit 2
      ;;
  esac
  case "$expect_head_arg" in
    *[!0-9a-fA-F]*)
      printf 'dev-loop-gate: --expect-head must be a hex SHA prefix\n' >&2
      exit 2
      ;;
  esac
  if [ "${#expect_head_arg}" -lt 7 ]; then
    printf 'dev-loop-gate: --expect-head needs at least 7 characters\n' >&2
    exit 2
  fi
  expect_head_arg="$(printf '%s' "$expect_head_arg" | tr 'A-F' 'a-f')"
  slug="${GITHUB_REPOSITORY:-}"
  if [ -n "$slug" ] && ! [[ "$slug" =~ $slug_re ]]; then
    printf 'dev-loop-gate: GITHUB_REPOSITORY must be owner/repo: %s\n' "$slug" >&2
    exit 2
  fi
  if ! command -v gh >/dev/null 2>&1; then
    printf 'dev-loop-gate: gh is required for review-citations in CI mode\n' >&2
    exit 3
  fi

  review_citations_err="$(mktemp "${TMPDIR:-/tmp}/review-citations-err.XXXXXX")"
  review_citations_tmp="$(mktemp "${TMPDIR:-/tmp}/review-citations-comment.XXXXXX")"
  trap 'rm -f "$review_citations_err" "$review_citations_tmp"' EXIT
  set -- pr view "$pr"
  if [ -n "$slug" ]; then
    set -- "$@" --repo "$slug"
  fi
  set -- "$@" --json headRefOid,comments
  status=0
  gh_json="$(cd "$repo" && gh "$@" 2>"$review_citations_err")" || status=$?
  if [ "$status" -ne 0 ]; then
    first_line=""
    IFS= read -r first_line <"$review_citations_err" || true
    printf 'dev-loop-gate: gh failed: %s\n' "$first_line" >&2
    exit 3
  fi
  if ! printf '%s' "$gh_json" | jq -e '(.headRefOid | type == "string") and (.comments | type == "array")' >/dev/null 2>&1; then
    printf 'dev-loop-gate: could not read the gh JSON output\n' >&2
    exit 3
  fi
  review_citations_live_head="$(printf '%s' "$gh_json" | jq -r '.headRefOid')"
  case "$review_citations_live_head" in
    "$expect_head_arg"*) ;;
    *)
      review_citations_skip=2
      return 0
      ;;
  esac
  # shellcheck disable=SC2016 # a jq program, not shell expansions
  found="$(printf '%s' "$gh_json" | jq -r --arg expect "$expect_head_arg" '
    (.headRefOid | ascii_downcase) as $live
    | [ .comments[]
        | select((.body | type) == "string" and (.body | startswith("Model: ")))
        | . as $c
        | (($c.body | split("\n") | map(rtrimstr("\r"))) as $lines
           | ([ $lines[]
                | capture("^(?:gemini-batch-head|model-check-head): (?<sha>[0-9a-fA-F]{7,40})[ \\t]*$")?
                | .sha | ascii_downcase ] | .[0] // "")) as $h
        | select($h != ""
            and ($live | startswith($h))
            and (($h | startswith($expect)) or ($expect | startswith($h))))
        | $c ]
    | sort_by(.createdAt // "") | last | .body // empty' 2>/dev/null)" || true
  if [ -z "$found" ]; then
    review_citations_skip=1
    return 0
  fi
  printf '%s\n' "$found" >"$review_citations_tmp"
  comment_arg="$review_citations_tmp"
}

# Prints the table header and the checkout FAIL row, then returns 1, when
# the work tree is not at --expect-head. Otherwise returns 0 and leaves the
# header unprinted so the caller can print it once.
review_citations_checkout_ok() {
  head_sha="$(git -C "$repo" rev-parse HEAD 2>/dev/null || true)"
  short="${head_sha:0:7}"
  if [ -z "$head_sha" ] || [ "${head_sha#"$expect_head_arg"}" = "$head_sha" ]; then
    row Gate Name Status Action
    row ---- ------------------------------ ------ ------
    row RC checkout FAIL "checkout is at $short; check out the reviewed head"
    return 1
  fi
  return 0
}

run_review_citations() {
  local head_sha short text count bad
  local word path cite start end lines specs spec
  local lead_chars trail_chars cite_re words
  local review_citations_skip=0 review_citations_live_head=""

  # A bad DEV_LOOP_CI value is a usage error even when --comment is given.
  review_citations_ci_enabled || true

  if [ -z "$comment_arg" ] && review_citations_ci_enabled; then
    review_citations_ci_fetch
    if [ "$review_citations_skip" != 0 ]; then
      if ! review_citations_checkout_ok; then
        return 1
      fi
      row Gate Name Status Action
      row ---- ------------------------------ ------ ------
      short="${expect_head_arg:0:7}"
      if [ "$review_citations_skip" = 2 ]; then
        row RC head FAIL "live head ${review_citations_live_head:0:7} != expected $short; re-read the PR and pass the current head"
        return 1
      fi
      if [ "${DEV_LOOP_CI_REQUIRE_COMMENT:-}" = 1 ]; then
        row RC review-citations FAIL "no model-check comment for $short yet and DEV_LOOP_CI_REQUIRE_COMMENT=1"
        return 1
      fi
      row RC review-citations SKIP "no model-check comment for $short yet"
      return 0
    fi
  fi
  if [ -z "$comment_arg" ]; then
    printf 'dev-loop-gate: --comment is required for review-citations\n' >&2
    exit 2
  fi
  if [ -z "$expect_head_arg" ]; then
    printf 'dev-loop-gate: --expect-head is required for review-citations\n' >&2
    exit 2
  fi
  case "$expect_head_arg" in
    *[!0-9a-fA-F]*)
      printf 'dev-loop-gate: --expect-head must be a hex SHA prefix\n' >&2
      exit 2
      ;;
  esac
  if [ "${#expect_head_arg}" -lt 7 ]; then
    printf 'dev-loop-gate: --expect-head needs at least 7 characters\n' >&2
    exit 2
  fi
  expect_head_arg="$(printf '%s' "$expect_head_arg" | tr 'A-F' 'a-f')"
  if [ ! -f "$comment_arg" ] || [ ! -r "$comment_arg" ]; then
    printf 'dev-loop-gate: cannot read --comment file: %s\n' "$comment_arg" >&2
    exit 2
  fi

  if ! review_citations_checkout_ok; then
    exit 1
  fi

  row Gate Name Status Action
  row ---- ------------------------------ ------ ------

  text="$(cat "$comment_arg")"
  # Markdown emphasis (*, _, ~) and quotes around a citation are stripped.
  lead_chars='`([{"'\''<*_~'
  trail_chars=']`)}"'\''>.,;:!?*_~'
  # path:N, path:N-M, path:LN-LM, comma lists (path:3,9-12), an optional
  # :column suffix, and path#LN or path#LN-LM. Anchored at both ends, so a
  # trailing ,420 is checked as its own line, not dropped.
  cite_re='^(([A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+)(:(L?[0-9]+(-L?[0-9]+)?(,L?[0-9]+(-L?[0-9]+)?)*)(:[0-9]+)?|#(L[0-9]+(-L?[0-9]+)?))$'

  # shellcheck disable=SC2016
  words="$(printf '%s\n' "$text" | awk -v lead="$lead_chars" -v trail="$trail_chars" '
    {
      # A Markdown link [label](a/b.sh:3) yields its target as a word.
      gsub(/\]\(/, " ")
      for (i = 1; i <= NF; i++) {
        w = $i
        sub("^[" lead "]+", "", w)
        sub("[" trail "]+$", "", w)
        if (w ~ /:\/\//) continue
        if (w != "") print w
      }
    }')"

  count=0
  bad=0
  while IFS= read -r word; do
    [ -n "$word" ] || continue
    case "$word" in
      ./*) word="${word#./}" ;;
    esac
    if [[ ! "$word" =~ $cite_re ]]; then
      continue
    fi
    path="${BASH_REMATCH[1]}"
    cite="${BASH_REMATCH[0]}"
    specs="${BASH_REMATCH[4]}"
    if [ -z "$specs" ]; then
      specs="${BASH_REMATCH[9]}"
    fi
    # A tracked file at HEAD is a citation whatever its name (Makefile:3,
    # .gitignore:2). An untracked word is one only when it looks like a path:
    # it has a slash or a source or doc extension. Anything else (host:port,
    # step:1) is prose.
    if [ "$(git -C "$repo" cat-file -t "HEAD:$path" 2>/dev/null)" != blob ]; then
      case "$path" in
        */* | *.sh | *.bash | *.md | *.json | *.yml | *.yaml | *.toml | *.txt | \
          *.js | *.mjs | *.cjs | *.ts | *.tsx | *.jsx | *.py | *.go | *.rs | \
          *.html | *.css)
          count=$((count + 1))
          row RC "$cite" FAIL "$cite: not a tracked file at $short; cite a path that exists in the PR head"
          bad=$((bad + 1))
          ;;
      esac
      continue
    fi
    count=$((count + 1))
    lines="$(git -C "$repo" show "HEAD:$path" 2>/dev/null | awk 'END{print NR}')"
    case "$lines" in '' | *[!0-9]*) lines=0 ;; esac
    specs="${specs//L/}"
    for spec in ${specs//,/ }; do
      start="${spec%%-*}"
      end=""
      case "$spec" in
        *-*) end="${spec#*-}" ;;
      esac
      start=$((10#$start))
      if [ -n "$end" ]; then
        end=$((10#$end))
      fi
      if [ "$start" -eq 0 ]; then
        row RC "$cite" FAIL "$cite: line 0 is not a valid line; cite a line that exists or drop the line number"
        bad=$((bad + 1))
        break
      fi
      if [ -n "$end" ] && [ "$end" -lt "$start" ]; then
        row RC "$cite" FAIL "$cite: reversed range; write the lower line first"
        bad=$((bad + 1))
        break
      fi
      if [ -n "$end" ] && [ "$end" -gt "$start" ]; then
        start="$end"
      fi
      if [ "$start" -gt "$lines" ]; then
        row RC "$cite" FAIL "$cite: line $start is past the end ($lines lines at $short); cite a line that exists or drop the line number"
        bad=$((bad + 1))
        break
      fi
    done
  done <<EOF
$words
EOF

  if [ "$count" -eq 0 ]; then
    row RC review-citations PASS "0 citations; nothing to check"
    return 0
  fi
  if [ "$bad" -gt 0 ]; then
    row RC review-citations FAIL "$count citations, $bad bad"
    return 1
  fi
  row RC review-citations PASS "$count citations, 0 bad"
  return 0
}
