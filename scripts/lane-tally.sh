#!/usr/bin/env bash
# Machine tally of the lane an Issue recommended against the lane that
# actually did the work, one row per merged pull request.
#
# collect writes one JSON object per merged pull request in a merge window.
# tally reads that file, optional v1 event files, and an optional alias table
# offline. The script never edits a RETRO, never posts, and only collect
# calls gh. Bash 3.2 compatible; needs jq.
set -euo pipefail

script="lane-tally"

# xtrace would print expanded values, so refuse before any argument is read.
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

# The unit separator joins machine-read fields; a tab joins the row columns.
unit_sep=$'\037'
tab=$'\t'

usage() {
  cat <<'USAGE'
Usage: scripts/lane-tally.sh collect --repo OWNER/REPO --since YYYY-MM-DD
                              [--until YYYY-MM-DD] --out FILE
       scripts/lane-tally.sh tally --input FILE [--events FILE ...]
                              [--aliases FILE] [--format tsv|summary]

Compare the lane an Issue recommended with the lane that actually did the
work, one row per merged pull request. The record is built from data that
already exists (Issue bodies, pull request bodies, and v1 events), so a
RETRO does not need lane lines.

Commands:
  collect  Lists the pull requests merged in the window with gh and reads
           the linked Issue body of each one. Writes one JSON object per
           line to --out, ordered by pull request number:
           {"repo","pr","merged_at","pr_body","issue","issue_ref",
           "issue_body"}. issue_ref is closing, body, title, or none and
           records which reference made the link. Closing references win
           over body references, which win over title references. With
           several references of the chosen kind the lowest Issue number
           is read. issue is null, issue_ref is none, and issue_body is ""
           when no local Issue reference is found. Both window days are
           inclusive (UTC). gh error text is never printed, and --out is
           replaced only after every gh call succeeds.

  tally    Reads the collect file offline and prints one tab-separated row
           per pull request: repo, pr, recommended, actual, result, verdict,
           chooser. chooser is machine-gate or decision-model when the
           Recommended lane section of the Issue carries exactly that value
           on a Chooser line, otherwise missing.
           recommended is read from the Issue section whose heading line
           starts with "Recommended lane" (any heading level, matched
           without regard to letter case): the text after the first "Lane:"
           on a line of that section, up to the first ";" or the end of the
           line, trimmed and lowercased. It is used when it is an exact
           lane id, else looked up in the aliases file, else it is
           "unmapped". No Issue or no such section gives "none"; a section
           without a "Lane:" line gives "unmapped".
           actual is the lane of the latest matching event that has a lane
           (an event with the same repo and pr, or the same repo and the
           closing Issue number), else the last "Lane: <lane-id>" line of
           the pull request body, else "none".
           result is the outcome (ok, failed, stopped, or stale) of the
           latest matching job.finished or job.stopped event; with no such
           event or any other outcome word it is "unknown".
           verdict is match, mismatch, unmapped, no-recommendation, or
           no-actual. Rows are sorted by repository, then by numeric pull
           request number, so repeated runs print the same output.

Options:
  collect:
    --repo OWNER/REPO   Repository to read. Required.
    --since YYYY-MM-DD  First merged day of the window. Required.
    --until YYYY-MM-DD  Last merged day of the window. Default: no end.
    --out FILE          Output file. Required.
  tally:
    --input FILE        The collect output. Required.
    --events FILE       v1 NDJSON event file. Repeat for several files.
    --aliases FILE      TSV alias table; see below.
    --format tsv|summary  tsv (default) prints the rows and then the
                        summary; summary prints only the summary.
  -h, --help            Print this help and exit.

A lane id matches [a-z0-9._:/-]+ in 1 to 64 characters. Lane ids compare
without regard to letter case and are printed in lowercase.

Event lines that are not JSON objects, lack kind or ts, or carry another
schema version are skipped. A malformed line in the collect file or in the
aliases file makes tally exit 2 and name the line number only; the line
itself is never printed.

Aliases file: one "phrase<TAB>lane-id" pair per line. Blank lines and lines
that start with "#" are ignored. The phrase must equal the lowercased
recommended text exactly.

Summary block (after the rows in tsv format, alone in summary format):
  total, match, mismatch, unmapped, no-recommendation, and no-actual
  counts; match-rate (100 times match divided by match plus mismatch,
  rounded to a whole percent, or "n/a" when that sum is zero); then
  "mismatches:" and one
  "  repo#pr recommended -> actual (result)" line per mismatch; then one
  "chooser <name> <count> match <m> mismatch <n> match-rate <rate>" line
  for each of machine-gate, decision-model, and missing.

Exit codes:
  0  ok
  2  usage or input error: a bad flag, an unreadable file, a malformed line
     in the collect file or the aliases file, or jq is missing
  3  collect transport error: gh is missing, a gh call failed, or gh
     returned unusable data

The script refuses to run when shell xtrace is on (set -x or bash -x),
because xtrace would print expanded values.
USAGE
}

usage_error() {
  printf '%s: %s\n' "$script" "$1" >&2
  exit 2
}

transport_error() {
  printf '%s: %s\n' "$script" "$1" >&2
  exit 3
}

require_jq() {
  if ! command -v jq >/dev/null 2>&1; then
    usage_error "jq is required"
  fi
}

# valid_repo OWNER/REPO: the event-record repo shape, 3 to 140 characters.
valid_repo() {
  [[ "$1" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] && [ "${#1}" -le 140 ]
}

# valid_date YYYY-MM-DD: a real calendar date, not only the shape.
valid_date() {
  case "$1" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]) ;;
    *) return 1 ;;
  esac
  jq -e -n --arg d "$1" '
    ($d + "T00:00:00Z") as $ts
    | (try ($ts | fromdateiso8601 | todateiso8601) catch "") == $ts
  ' >/dev/null 2>&1
}

# needs_value COUNT FLAG: a flag needs a value after it. COUNT is the number
# of arguments still unread, because $# inside this function is not.
needs_value() {
  [ "$1" -ge 2 ] || usage_error "$2 needs a value"
}

# once SEEN FLAG: a single-value flag given twice is a usage error.
once() {
  [ "$1" = 0 ] || usage_error "$2 was given more than once"
}

cmd_collect() {
  local repo="" since="" until="" out=""
  local have_repo=0 have_since=0 have_until=0 have_out=0
  local search="" limit=1000
  local work="" tmp_out="" pr_rows="" pr_total=""
  local pr_number="" issue_number="" issue_file=""
  local out_dir=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      -h|--help)
        usage
        exit 0
        ;;
      --repo)
        needs_value "$#" "$1"
        once "$have_repo" "$1"
        repo="$2"
        have_repo=1
        shift 2
        ;;
      --repo=*)
        once "$have_repo" "--repo"
        repo="${1#--repo=}"
        have_repo=1
        shift
        ;;
      --since)
        needs_value "$#" "$1"
        once "$have_since" "$1"
        since="$2"
        have_since=1
        shift 2
        ;;
      --since=*)
        once "$have_since" "--since"
        since="${1#--since=}"
        have_since=1
        shift
        ;;
      --until)
        needs_value "$#" "$1"
        once "$have_until" "$1"
        until="$2"
        have_until=1
        shift 2
        ;;
      --until=*)
        once "$have_until" "--until"
        until="${1#--until=}"
        have_until=1
        shift
        ;;
      --out)
        needs_value "$#" "$1"
        once "$have_out" "$1"
        out="$2"
        have_out=1
        shift 2
        ;;
      --out=*)
        once "$have_out" "--out"
        out="${1#--out=}"
        have_out=1
        shift
        ;;
      -*)
        usage_error "unknown option: ${1%%=*}"
        ;;
      *)
        usage_error "unexpected argument"
        ;;
    esac
  done

  # The date checks below need jq, so name a missing jq first.
  require_jq
  [ "$have_repo" -eq 1 ] || usage_error "--repo is required"
  [ "$have_since" -eq 1 ] || usage_error "--since is required"
  [ "$have_out" -eq 1 ] || usage_error "--out is required"
  valid_repo "$repo" || usage_error "--repo must be owner/repo"
  valid_date "$since" || usage_error "--since must be a real date, YYYY-MM-DD"
  if [ "$have_until" -eq 1 ]; then
    valid_date "$until" || usage_error "--until must be a real date, YYYY-MM-DD"
    [[ "$until" < "$since" ]] && usage_error "--until must not be before --since"
  fi
  [ -n "$out" ] || usage_error "--out needs a file path"
  [ -d "$out" ] && usage_error "--out must be a file, not a directory"
  out_dir="$(dirname -- "$out")"
  [ -d "$out_dir" ] || usage_error "the directory of --out does not exist"
  if [ -e "$out" ] && [ ! -w "$out" ]; then
    usage_error "--out is not writable"
  fi
  if ! command -v gh >/dev/null 2>&1; then
    transport_error "gh is required for collect"
  fi

  work="$(mktemp -d "${TMPDIR:-/tmp}/lane-tally.XXXXXX")" ||
    usage_error "could not create a temporary directory"
  trap 'rm -rf "$work"' EXIT
  trap 'rm -rf "$work"; exit 129' HUP
  trap 'rm -rf "$work"; exit 130' INT
  trap 'rm -rf "$work"; exit 143' TERM

  search="merged:>=$since"
  if [ "$have_until" -eq 1 ]; then
    search="$search merged:<=$until"
  fi

  # gh output and gh error text stay in files or /dev/null: an error line
  # from gh is never echoed.
  if ! gh pr list --repo "$repo" --state merged --search "$search" \
    --limit "$limit" \
    --json number,title,body,mergedAt,closingIssuesReferences \
    </dev/null >"$work/prs.json" 2>/dev/null; then
    transport_error "gh failed to list the merged pull requests of $repo"
  fi

  # Every number is validated here before it reaches a command line. One
  # line per pull request merged inside the window, in number order, with
  # fields joined by the unit separator: number, closing Issue.
  # shellcheck disable=SC2016 # the jq program is intentionally single-quoted
  list_program='def bad: error("unusable pull request data");

# Replace every match with spaces, preserving byte positions and line breaks.
def blank_matches($re):
  reduce ([match($re; "g")] | reverse[]) as $m
    (.; .[0:$m.offset] + (" " * $m.length) + .[$m.offset + $m.length:]);

# Fenced code blocks use the same opening and closing rules as tally.
def fence_start:
  match("^[ \t]{0,3}(?<mark>`{3,}|~{3,})(?<rest>.*)$") as $m
  | ($m.captures[0].string) as $mark
  | select(($mark | startswith("~")) or (($m.captures[1].string | contains("`")) | not))
  | {ch: $mark[0:1], n: ($mark | length)};

def fence_end($f):
  ("^[ \t]{0,3}" + $f.ch + "{" + ($f.n | tostring) + ",}[ \t]*$") as $re
  | test($re);

# Blank fenced code and quoted lines, then blank URLs, HTML anchors and tags,
# and inline code spans. What remains is the only text scanned for "#N".
def reference_text:
  reduce (gsub("\r\n"; "\n") | split("\n")[]) as $line ({fence: null, out: []};
    if .fence != null then
      .fence as $open
      | (if ($line | fence_end($open)) then .fence = null else . end)
      | .out += [" "]
    else
      ([$line | fence_start] | .[0]) as $open
      | if $open != null then
          .fence = $open | .out += [" "]
        elif ($line | test("^ {0,3}>")) then
          .out += [" "]
        else
          .out += [$line]
        end
    end)
  | .out | join("\n")
  | blank_matches("(?is)<a\\b[^>]*>.*?</a>")
  | blank_matches("(?i)https?://\\S+")
  | blank_matches("<[^<>]*>")
  | blank_matches("(?s)(?<ticks>`+)(?<body>.*?)\\k<ticks>");

# Local Issue references in one text. A reference is "#N" with N above zero,
# bounded so repository names and number-like words do not count. A prefix of
# "PR" or "pull request" names a pull request, not an Issue.
def local_issue_refs:
  reference_text as $text
  | ($text | [ match("(?<![A-Za-z0-9_/\\-.&])#([0-9]+)(?![A-Za-z0-9_])"; "g")
      | select((.captures[0].string | tonumber) > 0)
      | select((.offset as $o
          | ($text[0:$o] | test("(?i)(?:^|[^A-Za-z0-9_])(?:pull requests?|prs?) ?$"))) | not)
      | .captures[0].string | tonumber
    ]);

def iso_time: test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$");
def is_count: (type == "number") and . == floor and . >= 1;
# gh pr list reports a closing Issue repository as name plus owner.login,
# not as nameWithOwner. Accept either shape; an unknown shape is not other.
def repo_name:
  if ((.nameWithOwner // null) | type) == "string" and .nameWithOwner != "" then
    .nameWithOwner
  elif ((.name // null) | type) == "string" and .name != ""
    and ((.owner // null) | type) == "object"
    and ((.owner.login // null) | type) == "string" and .owner.login != "" then
    "\(.owner.login)/\(.name)"
  else "" end;
def other_repo($repo):
  (type == "object")
  and ((.repository // null) | type) == "object"
  and ((.repository | repo_name) != "")
  and (((.repository | repo_name) | ascii_downcase) != ($repo | ascii_downcase));
def closing_issue($repo):
  [ (.closingIssuesReferences // [])[]
    | . as $ref
    | (if ($ref | type) == "object" then $ref.number else $ref end) as $n
    | if ($n | is_count | not) then bad
      elif ($ref | other_repo($repo)) then empty
      else $n end
  ] | min;
# The linked Issue and the kind of reference that made the link. Closing
# references outrank body references, which outrank title references.
def issue_link($repo):
  (closing_issue($repo)) as $closing
  | if $closing != null then
      {issue: $closing, kind: "closing"}
    else
      ((.body // "") | local_issue_refs | min) as $body_issue
      | if $body_issue != null then
          {issue: $body_issue, kind: "body"}
        else
          ((.title // "") | local_issue_refs | min) as $title_issue
          | if $title_issue != null then
              {issue: $title_issue, kind: "title"}
            else
              {issue: null, kind: "none"}
            end
        end
    end;
.
| if type != "array" then bad else . end
| map(
    if type != "object" then bad
      elif (.number | is_count | not) then bad
      elif has("mergedAt") and .mergedAt != null and ((.mergedAt | type) != "string" or (.mergedAt | iso_time | not)) then bad
      elif has("title") and .title != null and (.title | type) != "string" then bad
      elif has("body") and .body != null and (.body | type) != "string" then bad
      elif has("closingIssuesReferences") and .closingIssuesReferences != null and (.closingIssuesReferences | type) != "array" then bad
      else . end)
| if (([.[].number] | unique | length) != length) then bad else . end
| sort_by(.number)
| [ .[] as $pr
    | select(
        ($pr.mergedAt // null) as $m
        | $m == null
          or (($m[0:10] >= $since) and ($until == "" or $m[0:10] <= $until)))
    | ($pr | issue_link($repo)) as $link
    | "\($pr.number)\u001f\($link.issue // "")\u001f\($link.kind)" ]
| .[]'
  if ! pr_rows="$(jq -r --arg repo "$repo" --arg since "$since" --arg until "$until" \
    "$list_program" "$work/prs.json" 2>/dev/null)"; then
    transport_error "gh returned unusable pull request data for $repo"
  fi
  pr_total="$(jq 'length' "$work/prs.json" 2>/dev/null)" ||
    transport_error "gh returned unusable pull request data for $repo"

  # The record is found by its validated number, never by position.
  # shellcheck disable=SC2016 # the jq program is intentionally single-quoted
  record_program='def is_count: (type == "number") and . == floor and . >= 1;
([ .[] | select(.number == $number) ] | .[0]) as $pr
| if $pr == null then error("unusable pull request data") else . end
| ($issue[0]) as $iss
| if $iss == null then
    {repo: $repo, pr: $pr.number, merged_at: ($pr.mergedAt // null),
     pr_body: ($pr.body // ""), issue: null, issue_ref: "none", issue_body: ""}
  else
    (if ($iss | type) != "object"
        or ($iss.number | is_count | not)
        or $iss.number != $want
        or ($iss.body != null and ($iss.body | type) != "string")
     then error("unusable issue data") else null end) as $checked
    | {repo: $repo, pr: $pr.number, merged_at: ($pr.mergedAt // null),
       pr_body: ($pr.body // ""), issue: $iss.number,
       issue_ref: $issue_ref, issue_body: ($iss.body // "")}
  end'

  tmp_out="$work/records.ndjson"
  : > "$tmp_out"
  printf 'null\n' > "$work/no-issue.json"

  while IFS="$unit_sep" read -r pr_number issue_number issue_ref; do
    [ -n "$pr_number" ] || continue
    issue_file="$work/no-issue.json"
    if [ -n "$issue_number" ]; then
      case "$issue_number" in
        ''|*[!0-9]*|0|0[0-9]*)
          transport_error "gh returned an unusable Issue number for pull request $pr_number of $repo"
          ;;
      esac
      if ! gh issue view "$issue_number" --repo "$repo" --json number,body \
        </dev/null >"$work/issue.json" 2>/dev/null; then
        transport_error "gh failed to read Issue $issue_number of $repo"
      fi
      issue_file="$work/issue.json"
    fi
    if ! jq -c --arg repo "$repo" --argjson number "$pr_number" \
      --argjson want "${issue_number:-0}" --arg issue_ref "$issue_ref" --slurpfile issue "$issue_file" \
      "$record_program" "$work/prs.json" >>"$tmp_out" 2>/dev/null; then
      transport_error "gh returned unusable data for pull request $pr_number of $repo"
    fi
  done <<EOF
$pr_rows
EOF

  if [ "$pr_total" -eq "$limit" ]; then
    printf '%s: gh returned %s pull requests, the --limit; the list may be truncated\n' \
      "$script" "$limit" >&2
  fi

  if ! cat "$tmp_out" >"$out"; then
    usage_error "could not write the output file"
  fi
  exit 0
}

cmd_tally() {
  local input_file="" aliases_file="" format="tsv"
  local have_input=0 have_aliases=0 have_format=0
  local events=()
  local alias_args=()
  local f="" rendered="" kind="" line_no="" err_prefix="" err_rest=""
  local jq_program=""

  while [ "$#" -gt 0 ]; do
    case "$1" in
      -h|--help)
        usage
        exit 0
        ;;
      --input)
        needs_value "$#" "$1"
        once "$have_input" "$1"
        input_file="$2"
        have_input=1
        shift 2
        ;;
      --input=*)
        once "$have_input" "--input"
        input_file="${1#--input=}"
        have_input=1
        shift
        ;;
      --events)
        needs_value "$#" "$1"
        events+=("$2")
        shift 2
        ;;
      --events=*)
        events+=("${1#--events=}")
        shift
        ;;
      --aliases)
        needs_value "$#" "$1"
        once "$have_aliases" "$1"
        aliases_file="$2"
        have_aliases=1
        shift 2
        ;;
      --aliases=*)
        once "$have_aliases" "--aliases"
        aliases_file="${1#--aliases=}"
        have_aliases=1
        shift
        ;;
      --format)
        needs_value "$#" "$1"
        once "$have_format" "$1"
        format="$2"
        have_format=1
        shift 2
        ;;
      --format=*)
        once "$have_format" "--format"
        format="${1#--format=}"
        have_format=1
        shift
        ;;
      -*)
        usage_error "unknown option: ${1%%=*}"
        ;;
      *)
        usage_error "unexpected argument"
        ;;
    esac
  done

  require_jq
  [ "$have_input" -eq 1 ] || usage_error "--input is required"
  if [ ! -f "$input_file" ] || [ ! -r "$input_file" ]; then
    usage_error "cannot read the input file: $input_file"
  fi
  for f in ${events[@]+"${events[@]}"}; do
    if [ ! -f "$f" ] || [ ! -r "$f" ]; then
      usage_error "cannot read an events file: $f"
    fi
  done
  case "$format" in
    tsv|summary) ;;
    *) usage_error "--format must be tsv or summary" ;;
  esac
  if [ "$have_aliases" -eq 1 ]; then
    if [ ! -f "$aliases_file" ] || [ ! -r "$aliases_file" ]; then
      usage_error "cannot read the aliases file: $aliases_file"
    fi
    alias_args=(--rawfile aliases_text "$aliases_file")
  else
    alias_args=(--arg aliases_text "")
  fi

  # One jq pass. The first file operand holds the collect records and is
  # checked strictly; the rest are event files and are checked loosely. The
  # first output line starts with the unit separator only on an input error.
  # shellcheck disable=SC2016 # the jq program is intentionally single-quoted
  jq_program='def is_lane_id: type == "string" and test("^[a-z0-9._:/-]{1,64}$");

def body_lines: gsub("\r\n"; "\n") | split("\n");

# Text of a Markdown heading line, levels 1 to 6, or nothing.
def heading_text:
  match("^[ \\t]*(?<marks>#{1,6})(?<rest>.*)$") as $m
  | ($m.captures[1].string) as $rest
  | select(($rest | length) == 0 or ($rest | test("^[ \\t]")))
  | ($rest | gsub("^[ \\t]+"; ""));

def fence_start:
  match("^[ \\t]{0,3}(?<mark>`{3,}|~{3,})(?<rest>.*)$") as $m
  | ($m.captures[0].string) as $mark
  | select(($mark | startswith("~")) or (($m.captures[1].string | contains("`")) | not))
  | {ch: $mark[0:1], n: ($mark | length)};

def fence_end($f):
  ("^[ \\t]{0,3}" + $f.ch + "{" + ($f.n | tostring) + ",}[ \\t]*$") as $re
  | test($re);

# Lines outside fenced code blocks; a heading inside a fence is not a heading.
def visible_lines:
  reduce .[] as $line ({fence: null, out: []};
    if .fence != null then
      .fence as $open
      | if ($line | fence_end($open)) then .fence = null else . end
    else
      ([$line | fence_start] | .[0]) as $open
      | if $open != null then .fence = $open else .out += [$line] end
    end)
  | .out;

def valid_record:
  (type == "object")
  and ((.repo | type) == "string")
  and (.repo | test("^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$"))
  and ((.repo | length) <= 140)
  and ((.pr | type) == "number") and .pr == (.pr | floor) and (.pr >= 1)
  and ((.merged_at | type) == "string" or .merged_at == null)
  and ((.pr_body | type) == "string")
  and (.issue == null or (((.issue | type) == "number") and .issue == (.issue | floor) and (.issue >= 1)))
  and ((.issue_body | type) == "string");

def load_aliases:
  reduce (split("\n") | to_entries[]) as $e ({map: {}, bad: null};
    ($e.key + 1) as $ln
    | ($e.value | sub("\r$"; "")) as $line
    | if .bad != null then .
      elif ($line | test("^[ \\t]*$")) or ($line | test("^[ \\t]*#")) then .
      else ($line | split("\t")) as $cols
        | if ($cols | length) != 2
            or ($cols[0] == "")
            or (($cols[1] | ascii_downcase) | is_lane_id | not) then .bad = $ln
          elif .map[$cols[0]] != null then .bad = $ln
          else .map[$cols[0]] = ($cols[1] | ascii_downcase) end
      end);

# Lines of the first "Recommended lane" section of an Issue body.
def recommended_lane_section($body):
  ($body | body_lines | visible_lines) as $lines
  | ([ $lines | to_entries[]
       | select(.value | heading_text | ascii_downcase | startswith("recommended lane"))
       | .key ] | .[0]) as $start
  | if $start == null then {found: false, lines: []}
    else
      ([ range($start + 1; $lines | length)
         | select($lines[.] | heading_text | length > 0) ] | .[0]) as $end
      | {found: true, lines: $lines[$start + 1 : ($end // ($lines | length))]}
    end;

# The recommended lane of an Issue body, as a lane id, "unmapped", or "none".
def recommended($body; $aliases):
  (recommended_lane_section($body)) as $section_data
  | if ($section_data.found | not) then "none"
    else ($section_data.lines) as $section
      | ([ $section[]
         | select(test("lane:"; "i"))
         | capture("lane:(?<rest>.*)$"; "i")
         | .rest | split(";")[0]
         | gsub("^[ \\s]+"; "") | gsub("[ \\s]+$"; "")
         | ascii_downcase ] | .[0]) as $text
      | if $text == null then "unmapped"
        elif $text | is_lane_id then $text
        elif $aliases[$text] != null then $aliases[$text]
        else "unmapped" end
    end;

# The chooser of an Issue body. Only one exact value survives; every other
# shape, including an empty or unknown value, is reported as missing.
def chooser($body):
  ([ recommended_lane_section($body).lines[]
     | capture("^[ \\t]*(?:[-*+][ \\t]+)?chooser:(?<rest>.*)$"; "i")
     | .rest
     | gsub("^[ \\t]+"; "") | gsub("[ \\t]+$"; "")
  ] | .[0]) as $value
  | if $value == "machine-gate" or $value == "decision-model" then $value
    else "missing" end;

# The lane ids of the "Lane: <lane-id>" lines of a pull request body.
def pr_body_lanes:
  [ body_lines[]
    | capture("^[ \\t]*(?:[-*+][ \\t]+)?lane:[ \\t]*(?<id>[^ \\t]+)[ \\t]*$"; "i")
    | .id | ascii_downcase | select(is_lane_id) ];

def event_ok:
  (type == "object")
  and ((.kind | type) == "string")
  and ((.ts | type) == "string")
  and ((has("v") | not) or .v == 1);

def matches($r):
  ((.e.repo // "") == $r.repo)
  and (((.e.pr // null) == $r.pr)
       or ($r.issue != null and ((.e.issue // null) == $r.issue)));

# latest_with(KEEP): the latest event entry for which KEEP is true. KEEP is a
# filter (not a $value) so that it is tested against each entry.
def latest_with(keep): map(select(keep)) | sort_by([.e.ts, .i]) | .[-1];

def tally_row($r; $events; $aliases):
  ($events | map(select(matches($r)))) as $m
  | ($m | latest_with((.e.lane // "") | ascii_downcase | is_lane_id)
      | if . == null then null else (.e.lane | ascii_downcase) end) as $event_lane
  | ($r.pr_body | pr_body_lanes | .[-1]) as $body_lane
  | (if $event_lane != null then $event_lane
     elif $body_lane != null then $body_lane
     else "none" end) as $actual
  | ($m | latest_with(.e.kind == "job.finished" or .e.kind == "job.stopped")
      | .e.outcome) as $outcome
  | (if ($outcome | type) == "string"
        and ($outcome | test("^(ok|failed|stopped|stale)$"))
     then $outcome else "unknown" end) as $result
  | recommended($r.issue_body; $aliases) as $recommended
  | (if $recommended == "none" then "no-recommendation"
     elif $recommended == "unmapped" then "unmapped"
     elif $actual == "none" then "no-actual"
     elif $recommended == $actual then "match"
     else "mismatch" end) as $verdict
  | {repo: $r.repo, pr: $r.pr, recommended: $recommended, actual: $actual,
     result: $result, verdict: $verdict, chooser: chooser($r.issue_body)};

def chooser_summary($rows; $name):
  ($rows | map(select(.chooser == $name)) | length) as $count
  | ($rows | map(select(.chooser == $name and .verdict == "match")) | length) as $match
  | ($rows | map(select(.chooser == $name and .verdict == "mismatch")) | length) as $mismatch
  | (if ($match + $mismatch) == 0 then "n/a"
     else "\((100 * $match / ($match + $mismatch)) | round)%"
     end) as $rate
  | "chooser \($name) \($count) match \($match) mismatch \($mismatch) match-rate \($rate)";

reduce inputs as $line ({records: [], events: [], seen: {}, bad: null};
    if input_filename != $input_name then .events += [$line]
    elif .bad != null then .
    elif ($line | test("^\\s*$")) then .
    else (try ($line | sub("\r$"; "") | fromjson) catch null) as $v
      | if ($v | valid_record) then
          ("\($v.repo)#\($v.pr)") as $key
          | if .seen[$key] != null then
              .bad = {kind: "duplicate", line: input_line_number}
            else
              .seen[$key] = input_line_number
              | .records += [$v]
            end
        else
          .bad = {kind: "malformed", line: input_line_number}
        end
    end)
| if .bad != null then
    "\u001fERR\t\(.bad.kind)\t\(.bad.line)"
  else
    ($aliases_text | load_aliases) as $aliases
    | if $aliases.bad != null then
        "\u001fERR\taliases\t\($aliases.bad)"
      else
        ([ .events | to_entries[]
           | {i: .key, e: (try (.value | sub("\r$"; "") | fromjson) catch null)}
           | select(.e | event_ok) ]) as $events
        | [ .records[] as $r | tally_row($r; $events; $aliases.map) ]
          | sort_by([.repo, .pr]) as $rows
        | ($rows | map(select(.verdict == "match")) | length) as $match
        | ($rows | map(select(.verdict == "mismatch")) | length) as $mismatch
        | (if ($match + $mismatch) == 0 then "n/a"
           else "\((100 * $match / ($match + $mismatch)) | round)%"
           end) as $rate
        | (if $format == "tsv" then
             $rows[]
             | [.repo, (.pr | tostring), .recommended, .actual, .result, .verdict, .chooser]
               | join("\t")
           else empty end),
          "total \($rows | length)",
          "match \($match)",
          "mismatch \($mismatch)",
          "unmapped \($rows | map(select(.verdict == "unmapped")) | length)",
          "no-recommendation \($rows | map(select(.verdict == "no-recommendation")) | length)",
          "no-actual \($rows | map(select(.verdict == "no-actual")) | length)",
          "match-rate \($rate)",
          "mismatches:",
          ($rows[] | select(.verdict == "mismatch")
            | "  \(.repo)#\(.pr) \(.recommended) -> \(.actual) (\(.result))"),
          chooser_summary($rows; "machine-gate"),
          chooser_summary($rows; "decision-model"),
          chooser_summary($rows; "missing")
      end
  end'

  if ! rendered="$(jq -n -r -R "${alias_args[@]+"${alias_args[@]}"}" \
    --arg input_name "$input_file" --arg format "$format" \
    "$jq_program" "$input_file" ${events[@]+"${events[@]}"} 2>/dev/null)"; then
    usage_error "could not read the input file: $input_file"
  fi

  err_prefix="$unit_sep""ERR$tab"
  case "$rendered" in
    "$err_prefix"*)
      err_rest="${rendered#"$err_prefix"}"
      kind="${err_rest%%"$tab"*}"
      line_no="${err_rest##*"$tab"}"
      case "$kind" in
        malformed)
          usage_error "malformed input line $line_no in $input_file"
          ;;
        duplicate)
          usage_error "duplicate record for one pull request at input line $line_no in $input_file"
          ;;
        aliases)
          usage_error "malformed or duplicate aliases line $line_no in $aliases_file"
          ;;
        *)
          usage_error "could not read the input file: $input_file"
          ;;
      esac
      ;;
    *)
      printf '%s\n' "$rendered"
      ;;
  esac
  exit 0
}

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
  collect)
    shift
    cmd_collect "$@"
    ;;
  tally)
    shift
    cmd_tally "$@"
    ;;
  '')
    usage_error "a command is required: collect or tally"
    ;;
  *)
    usage_error "unknown command: ${1%%=*}"
    ;;
esac
