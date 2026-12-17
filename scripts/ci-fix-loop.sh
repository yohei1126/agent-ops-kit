#!/usr/bin/env bash
# ci-fix-loop.sh: run local checks, wait for CI, and feed bounded failures
# back to one coding agent with explicit stop conditions. No network itself.
# Compatible with macOS bash 3.2 and Linux bash 5.
set -u

usage() {
  cat >&2 <<'USAGE'
Usage: scripts/ci-fix-loop.sh --lane <lane> --work-dir <dir>
       --local-check <cmd> --publish <cmd> --ci-wait <cmd>
       --agent <cmd> --quota-probe <cmd>
       [--max-rounds 5] [--max-excerpt-bytes 4096] [--max-excerpt-lines 60]

Run one repair loop around caller-supplied hooks. The loop itself only runs
those hooks and records rounds.ndjson; it never publishes or edits a review
object directly. Exit codes: 0 green, 2 usage or tool error, 3 repeated
failure signature, 4 maximum rounds, 5 quota exhausted, 6 CI infrastructure
failure.
USAGE
}

usage_error() {
  printf 'ci-fix-loop: %s\n' "$1" >&2
  usage
  exit 2
}

positive_int() {
  positive_value=""
  case "$2" in
    ''|*[!0-9]*) usage_error "$1 needs a positive integer" ;;
  esac
  positive_value=$((10#$2))
  if [ "$positive_value" -le 0 ]; then
    positive_value=""
    usage_error "$1 needs a positive integer"
  fi
}

lane=""
work_dir=""
local_check=""
publish_cmd=""
ci_wait_cmd=""
agent_cmd=""
quota_probe_cmd=""
max_rounds=5
max_excerpt_bytes=4096
max_excerpt_lines=60
want_help=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --lane)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then usage_error "--lane needs a value"; fi
      lane="$2"; shift 2 ;;
    --lane=*)
      lane="${1#--lane=}"
      [ -n "$lane" ] || usage_error "--lane needs a value"
      shift ;;
    --work-dir)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then usage_error "--work-dir needs a value"; fi
      work_dir="$2"; shift 2 ;;
    --work-dir=*)
      work_dir="${1#--work-dir=}"
      [ -n "$work_dir" ] || usage_error "--work-dir needs a value"
      shift ;;
    --local-check)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then usage_error "--local-check needs a value"; fi
      local_check="$2"; shift 2 ;;
    --local-check=*)
      local_check="${1#--local-check=}"
      [ -n "$local_check" ] || usage_error "--local-check needs a value"
      shift ;;
    --publish)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then usage_error "--publish needs a value"; fi
      publish_cmd="$2"; shift 2 ;;
    --publish=*)
      publish_cmd="${1#--publish=}"
      [ -n "$publish_cmd" ] || usage_error "--publish needs a value"
      shift ;;
    --ci-wait)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then usage_error "--ci-wait needs a value"; fi
      ci_wait_cmd="$2"; shift 2 ;;
    --ci-wait=*)
      ci_wait_cmd="${1#--ci-wait=}"
      [ -n "$ci_wait_cmd" ] || usage_error "--ci-wait needs a value"
      shift ;;
    --agent)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then usage_error "--agent needs a value"; fi
      agent_cmd="$2"; shift 2 ;;
    --agent=*)
      agent_cmd="${1#--agent=}"
      [ -n "$agent_cmd" ] || usage_error "--agent needs a value"
      shift ;;
    --quota-probe)
      if [ "$#" -lt 2 ] || [ -z "$2" ]; then usage_error "--quota-probe needs a value"; fi
      quota_probe_cmd="$2"; shift 2 ;;
    --quota-probe=*)
      quota_probe_cmd="${1#--quota-probe=}"
      [ -n "$quota_probe_cmd" ] || usage_error "--quota-probe needs a value"
      shift ;;
    --max-rounds)
      [ "$#" -ge 2 ] || usage_error "--max-rounds needs a value"
      positive_int --max-rounds "$2"
      max_rounds="$positive_value"
      shift 2 ;;
    --max-rounds=*)
      positive_int --max-rounds "${1#--max-rounds=}"
      max_rounds="$positive_value"
      shift ;;
    --max-excerpt-bytes)
      [ "$#" -ge 2 ] || usage_error "--max-excerpt-bytes needs a value"
      positive_int --max-excerpt-bytes "$2"
      max_excerpt_bytes="$positive_value"
      shift 2 ;;
    --max-excerpt-bytes=*)
      positive_int --max-excerpt-bytes "${1#--max-excerpt-bytes=}"
      max_excerpt_bytes="$positive_value"
      shift ;;
    --max-excerpt-lines)
      [ "$#" -ge 2 ] || usage_error "--max-excerpt-lines needs a value"
      positive_int --max-excerpt-lines "$2"
      max_excerpt_lines="$positive_value"
      shift 2 ;;
    --max-excerpt-lines=*)
      positive_int --max-excerpt-lines "${1#--max-excerpt-lines=}"
      max_excerpt_lines="$positive_value"
      shift ;;
    -h|--help)
      want_help=1
      shift ;;
    *)
      usage_error "unknown option: $1" ;;
  esac
done

if [ "$want_help" = 1 ]; then
  usage
  exit 0
fi

[ -n "$lane" ] || usage_error "--lane is required"
[ -n "$work_dir" ] || usage_error "--work-dir is required"
[ -n "$local_check" ] || usage_error "--local-check is required"
[ -n "$publish_cmd" ] || usage_error "--publish is required"
[ -n "$ci_wait_cmd" ] || usage_error "--ci-wait is required"
[ -n "$agent_cmd" ] || usage_error "--agent is required"
[ -n "$quota_probe_cmd" ] || usage_error "--quota-probe is required"

if ! mkdir -p "$work_dir" 2>/dev/null; then
  printf 'ci-fix-loop: ERROR cannot create work directory: %s\n' "$work_dir" >&2
  exit 2
fi
if [ ! -d "$work_dir" ]; then
  printf 'ci-fix-loop: ERROR not a work directory: %s\n' "$work_dir" >&2
  exit 2
fi

work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/ci-fix-loop.XXXXXX")"
if [ -z "$work_tmp" ] || [ ! -d "$work_tmp" ]; then
  printf 'ci-fix-loop: ERROR cannot create a temporary directory\n' >&2
  exit 2
fi
trap 'rm -rf "$work_tmp"' EXIT

rounds_file="$work_dir/rounds.ndjson"
: > "$rounds_file" || { printf 'ci-fix-loop: ERROR cannot write %s\n' "$rounds_file" >&2; exit 2; }
signatures_file="$work_tmp/signatures"
: > "$signatures_file"

run_hook() {
  # <shell command> <combined-output-file>
  sh -c "$1" >"$2" 2>&1
  return $?
}

shell_quote() {
  quoted="$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"
  printf "'%s'" "$quoted"
}

run_agent_hook() {
  # <shell command> <prompt path> <combined-output-file>
  prompt_quoted="$(shell_quote "$2")"
  sh -c "$1 $prompt_quoted" >"$3" 2>&1
  return $?
}

hash_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    cksum "$1" | awk '{if (NF >= 2) print $1 "-" $2; else print $1}'
  fi
}

json_escape() {
  # Escape as a JSON string without depending on jq. Bytes outside ASCII are
  # copied through unchanged, preserving valid UTF-8 input byte-for-byte.
  input="$1"
  bytes_file="$work_tmp/json-bytes"
  printf '%s' "$input" | od -An -v -tu1 | tr -s '[:space:]' '\n' >"$bytes_file"
  escaped=""
  while IFS= read -r byte; do
    case "$byte" in
      ''|*[!0-9]*) continue ;;
    esac
    case "$byte" in
      34) escaped="$escaped\\\"" ;;
      92) escaped="$escaped\\\\" ;;
      8) escaped="$escaped\\b" ;;
      9) escaped="$escaped\\t" ;;
      10) escaped="$escaped\\n" ;;
      12) escaped="$escaped\\f" ;;
      13) escaped="$escaped\\r" ;;
      *)
        if [ "$byte" -lt 32 ] || [ "$byte" -eq 127 ]; then
          hex="$(printf '%04x' "$byte")"
          escaped="$escaped\\u$hex"
        else
          octal="$(printf '%03o' "$byte")"
          # octal is generated only from a decimal byte value above.
          # shellcheck disable=SC2059
          printf -v char "\\$octal"
          escaped="$escaped$char"
        fi
        ;;
    esac
  done <"$bytes_file"
  printf '"%s"' "$escaped"
}

write_record() {
  # <round> <stage> <step> <signature> <tokens> <outcome> <stop reason>
  rec_round="$1"
  rec_stage="$2"
  rec_step="$3"
  rec_signature="$4"
  rec_tokens="$5"
  rec_outcome="$6"
  rec_stop="$7"

  lane_json="$(json_escape "$lane")"
  stage_json="$(json_escape "$rec_stage")"
  step_json="$(json_escape "$rec_step")"
  signature_json="$(json_escape "$rec_signature")"
  outcome_json="$(json_escape "$rec_outcome")"
  stop_json="$(json_escape "$rec_stop")"
  case "$rec_tokens" in
    ''|*[!0-9]*) tokens_json="$(json_escape unknown)" ;;
    *) tokens_json="$rec_tokens" ;;
  esac
  printf '{"lane":%s,"round":%s,"stage":%s,"step":%s,"failure_signature":%s,"tokens":%s,"outcome":%s,"stop_reason":%s}\n' \
    "$lane_json" "$rec_round" "$stage_json" "$step_json" "$signature_json" \
    "$tokens_json" "$outcome_json" "$stop_json" >>"$rounds_file"
}

extract_tokens() {
  awk '
match($0, /ci-fix-loop: tokens=/) {
  total = substr($0, RSTART + RLENGTH)
  while (total ~ /^[0-9]/) {
    digit = substr(total, 1, 1)
    total = substr(total, 2)
    num = num digit
  }
  if (num != "") direct = num
  num = ""
  next
}
match($0, /ci-fix-loop: tokens_in=/) {
  piece = substr($0, RSTART + RLENGTH)
  value = ""
  while (piece ~ /^[0-9]/) {
    value = value substr(piece, 1, 1)
    piece = substr(piece, 2)
  }
  tin += value + 0
  have_in = 1
  next
}
match($0, /ci-fix-loop: tokens_out=/) {
  piece = substr($0, RSTART + RLENGTH)
  value = ""
  while (piece ~ /^[0-9]/) {
    value = value substr(piece, 1, 1)
    piece = substr(piece, 2)
  }
  tout += value + 0
  have_out = 1
  next
}
END {
  if (direct != "") print direct
  else if (have_in || have_out) print tin + tout
}
' "$1"
}

extract_local_step() {
  step_name="$(awk '
/^ci-fix-loop: step=/ {
  line = $0
  sub(/^ci-fix-loop: step=/, "", line)
  last = line
}
END { if (last != "") print last }
' "$1")"
  if [ -n "$step_name" ]; then
    printf 'local:%s' "$step_name"
  else
    printf 'local:local-check'
  fi
}

select_ci_key() {
  # Prints "<job>\t<step>" for the failing step of a gh-format log.
  # Priority: a step printing the #258 weakening-guard FAIL line, then a step
  # with a GitHub ##[error] annotation, then the last step with a failure
  # word, then the last step in the log.
  awk -F '\t' '
function is_gh_line(fields) {
  return fields >= 3 && $3 ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9][Tt ][0-9][0-9]:/
}
function failish(s, lower) {
  lower = tolower(s)
  return lower ~ /error|fail|fatal|exception|panic|assertion|not ok/
}
function message(   i, out) {
  out = $3
  for (i = 4; i <= NF; i++) out = out "\t" $i
  return out
}
{
  if (is_gh_line(NF)) {
    key = $1 "\t" $2
    last_key = key
    msg = message()
    if (msg ~ /weakening-guard: FAIL /) {
      guard_key = key
    }
    if (index(msg, "##[error]") > 0) {
      error_key = key
    }
    if (failish(msg)) {
      fail_key = key
    }
  }
}
END {
  if (guard_key != "") print guard_key
  else if (error_key != "") print error_key
  else if (fail_key != "") print fail_key
  else if (last_key != "") print last_key
}
' "$1"
}

prepare_ci_failure() {
  # <log> <filtered-output>; sets failing_step.
  ci_log="$1"
  ci_filtered="$2"
  tab="$(printf '\t')"
  ci_key="$(select_ci_key "$ci_log")"
  if [ -n "$ci_key" ]; then
    ci_job="${ci_key%%"$tab"*}"
    ci_steppart="${ci_key#*"$tab"}"
    AWK_JOB="$ci_job" AWK_STEP="$ci_steppart" awk -F '\t' '
$1 == ENVIRON["AWK_JOB"] && $2 == ENVIRON["AWK_STEP"] && NF >= 3 { print }
' "$ci_log" >"$ci_filtered"
    if [ "$ci_job" = "weakening-guard" ] && grep -q 'weakening-guard:' "$ci_filtered"; then
      failing_step="weakening-guard"
    else
      failing_step="$ci_job/$ci_steppart"
    fi
  else
    cat "$ci_log" >"$ci_filtered"
    failing_step="ci"
  fi
}

normalize_log() {
  # <input> <output>: normalized lines, one per input line. Keep this in awk
  # so the transformations are identical on Linux and macOS.
  awk -F '\t' '
function norm(s, x) {
  x = s
  gsub(/\033\[[0-9;?]*[A-Za-z]/, "", x)
  gsub(/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9][Tt ][0-9][0-9]:[0-9][0-9]:[0-9][0-9]([.][0-9]+)?([Zz]|[+-][0-9][0-9]:?[0-9][0-9])?/, "<timestamp>", x)
  gsub(/[0-9][0-9]:[0-9][0-9]:[0-9][0-9]([.][0-9]+)?[Zz]?/, "<time>", x)
  gsub(/[0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f][0-9A-Fa-f]*/, "<sha>", x)
  gsub(/([Rr][Uu][Nn]|[Jj][Oo][Bb])[_ -]?[Ii][Dd](=|:| )[0-9]+/, "id=<id>", x)
  gsub(/[Ll][Ii][Nn][Ee] [0-9]+/, "line <n>", x)
  gsub(/:[0-9]+:/, ":<n>:", x)
  gsub(/:[0-9]+$/, ":<n>", x)
  gsub(/[0-9]+[mM][0-9]+([.][0-9]+)?[sS]/, "<duration>", x)
  gsub(/[0-9]+([.][0-9]+)?[mM]illiseconds/, "<duration>", x)
  gsub(/[0-9]+([.][0-9]+)?[mM]illisecond/, "<duration>", x)
  gsub(/[0-9]+([.][0-9]+)?[sS]econds/, "<duration>", x)
  gsub(/[0-9]+([.][0-9]+)?[sS]econd/, "<duration>", x)
  gsub(/[0-9]+([.][0-9]+)?[mM]inutes/, "<duration>", x)
  gsub(/[0-9]+([.][0-9]+)?[mM]inute/, "<duration>", x)
  gsub(/[0-9]+([.][0-9]+)?[hH]ours/, "<duration>", x)
  gsub(/[0-9]+([.][0-9]+)?[hH]our/, "<duration>", x)
  gsub(/[0-9]+([.][0-9]+)?[mM][sS]/, "<duration>", x)
  gsub(/[0-9]+([.][0-9]+)?[sS]/, "<duration>", x)
  gsub(/[[:space:]]+/, " ", x)
  gsub(/^ | $/, "", x)
  return x
}
{
  line = $0
  if (NF >= 3 && $3 ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9][Tt ][0-9][0-9]:/) {
    line = $3
    for (field = 4; field <= NF; field++) line = line "\t" $field
  }
  print norm(line)
}
' "$1" >"$2"
}

failure_signature() {
  # <step> <filtered-log>; prints the stable signature.
  sig_step="$1"
  sig_log="$2"
  sig_all="$work_tmp/normalized-all"
  sig_errors="$work_tmp/normalized-errors"
  sig_input="$work_tmp/signature-input"
  normalize_log "$sig_log" "$sig_all"
  awk 'tolower($0) ~ /error|fail|fatal|exception|panic|assertion|not ok/ { print }' \
    "$sig_all" >"$sig_errors"
  if [ -s "$sig_errors" ]; then
    sig_source="$sig_errors"
  else
    sig_source="$sig_all"
  fi
  {
    printf 'step=%s\n' "$sig_step"
    cat "$sig_source"
  } >"$sig_input"
  hash_file "$sig_input"
}

build_excerpt() {
  # <filtered-log> <excerpt-output>; always bounded in both dimensions.
  excerpt_source="$1"
  excerpt_out="$2"
  excerpt_lines_file="$work_tmp/excerpt-lines"
  tail -n "$max_excerpt_lines" "$excerpt_source" >"$excerpt_lines_file" 2>/dev/null
  tail -c "$max_excerpt_bytes" "$excerpt_lines_file" >"$excerpt_out" 2>/dev/null
}

write_prompt() {
  # <path> <step> <excerpt-file>
  prompt_path="$1"
  prompt_step="$2"
  prompt_excerpt="$3"
  {
    printf 'ci-fix-loop repair request\n\n'
    printf 'Failing step: %s\n\n' "$prompt_step"
    printf '%s\n' 'Fix the underlying failure. Do not weaken checks: do not remove, skip, suppress, or loosen tests, CI workflows, lint or format configuration, suppression rules, or verification gates.'
    printf '\n%s\n' 'Bounded excerpt from the failing step, oldest omitted when truncated:'
    sed 's/^/    /' "$prompt_excerpt"
    printf '\n'
  } >"$prompt_path"
}

print_stop() {
  # <reason> <round> <step> <signature>
  printf 'ci-fix-loop: STOP reason=%s lane=%s round=%s step=%s signature=%s\n' \
    "$1" "$lane" "$2" "$3" "$4"
}

round=1
while [ "$round" -le "$max_rounds" ]; do
  local_log="$work_tmp/local.log"
  publish_log="$work_tmp/publish.log"
  ci_log="$work_tmp/ci.log"
  filtered_log="$work_tmp/filtered.log"
  excerpt_file="$work_tmp/excerpt"
  agent_log="$work_tmp/agent.log"
  quota_log="$work_tmp/quota.log"

  run_hook "$local_check" "$local_log"
  local_status=$?
  if [ "$local_status" -ne 0 ]; then
    stage="local"
    failing_step="$(extract_local_step "$local_log")"
    cat "$local_log" >"$filtered_log"
    failure_sig="$(failure_signature "$failing_step" "$filtered_log")"
    printf '%s\n' "$failure_sig" >>"$signatures_file"
    seen_count="$(awk -v s="$failure_sig" '$0 == s { n++ } END { print n + 0 }' "$signatures_file")"

    stop_reason=""
    if [ "$seen_count" -ge 2 ]; then
      stop_reason="repeat"
    elif [ "$round" -ge "$max_rounds" ]; then
      stop_reason="max-rounds"
    else
      run_hook "$quota_probe_cmd" "$quota_log"
      quota_status=$?
      if [ "$quota_status" -ne 0 ]; then
        stop_reason="quota"
      fi
    fi

    tokens="unknown"
    outcome="failed"
    if [ -z "$stop_reason" ]; then
      build_excerpt "$filtered_log" "$excerpt_file"
      prompt_file="$work_dir/ci-fix-loop-round-$round.prompt"
      write_prompt "$prompt_file" "$failing_step" "$excerpt_file"
      run_agent_hook "$agent_cmd" "$prompt_file" "$agent_log"
      agent_status=$?
      token_report="$(extract_tokens "$agent_log")"
      if [ -n "$token_report" ]; then
        tokens="$token_report"
      fi
      if [ "$agent_status" -ne 0 ]; then
        stop_reason="error"
        outcome="stopped"
      fi
    else
      outcome="stopped"
    fi

    write_record "$round" "$stage" "$failing_step" "$failure_sig" "$tokens" "$outcome" "$stop_reason"
    if [ "$stop_reason" = "repeat" ]; then
      print_stop repeat "$round" "$failing_step" "$failure_sig"
      exit 3
    fi
    if [ "$stop_reason" = "max-rounds" ]; then
      print_stop max-rounds "$round" "$failing_step" "$failure_sig"
      exit 4
    fi
    if [ "$stop_reason" = "quota" ]; then
      print_stop quota "$round" "$failing_step" "$failure_sig"
      exit 5
    fi
    if [ "$stop_reason" = "error" ]; then
      print_stop error "$round" "$failing_step" "$failure_sig"
      exit 2
    fi
    round=$((round + 1))
    continue
  fi

  run_hook "$publish_cmd" "$publish_log"
  publish_status=$?
  if [ "$publish_status" -ne 0 ]; then
    write_record "$round" ci publish "" unknown stopped error
    print_stop error "$round" publish ""
    exit 2
  fi

  run_hook "$ci_wait_cmd" "$ci_log"
  ci_status=$?
  if [ "$ci_status" -eq 0 ]; then
    write_record "$round" ci "" "" unknown green ""
    exit 0
  fi

  if [ "$ci_status" -ge 2 ] || grep -q '^ci-fix-loop: infra[[:space:]]*$' "$ci_log"; then
    write_record "$round" ci ci "" unknown stopped infra
    print_stop infra "$round" ci ""
    exit 6
  fi

  stage="ci"
  prepare_ci_failure "$ci_log" "$filtered_log"
  failure_sig="$(failure_signature "$failing_step" "$filtered_log")"
  printf '%s\n' "$failure_sig" >>"$signatures_file"
  seen_count="$(awk -v s="$failure_sig" '$0 == s { n++ } END { print n + 0 }' "$signatures_file")"

  stop_reason=""
  if [ "$seen_count" -ge 2 ]; then
    stop_reason="repeat"
  elif [ "$round" -ge "$max_rounds" ]; then
    stop_reason="max-rounds"
  else
    run_hook "$quota_probe_cmd" "$quota_log"
    quota_status=$?
    if [ "$quota_status" -ne 0 ]; then
      stop_reason="quota"
    fi
  fi

  tokens="unknown"
  outcome="failed"
  if [ -z "$stop_reason" ]; then
    build_excerpt "$filtered_log" "$excerpt_file"
    prompt_file="$work_dir/ci-fix-loop-round-$round.prompt"
    write_prompt "$prompt_file" "$failing_step" "$excerpt_file"
    run_agent_hook "$agent_cmd" "$prompt_file" "$agent_log"
    agent_status=$?
    token_report="$(extract_tokens "$agent_log")"
    if [ -n "$token_report" ]; then
      tokens="$token_report"
    fi
    if [ "$agent_status" -ne 0 ]; then
      stop_reason="error"
      outcome="stopped"
    fi
  else
    outcome="stopped"
  fi

  write_record "$round" "$stage" "$failing_step" "$failure_sig" "$tokens" "$outcome" "$stop_reason"
  if [ "$stop_reason" = "repeat" ]; then
    print_stop repeat "$round" "$failing_step" "$failure_sig"
    exit 3
  fi
  if [ "$stop_reason" = "max-rounds" ]; then
    print_stop max-rounds "$round" "$failing_step" "$failure_sig"
    exit 4
  fi
  if [ "$stop_reason" = "quota" ]; then
    print_stop quota "$round" "$failing_step" "$failure_sig"
    exit 5
  fi
  if [ "$stop_reason" = "error" ]; then
    print_stop error "$round" "$failing_step" "$failure_sig"
    exit 2
  fi
  round=$((round + 1))
done

# The loop body always stops at max-rounds, so reaching this line means the
# round counter was inconsistent. Treat that as a tool error rather than as a
# finding.
printf 'ci-fix-loop: ERROR internal round-counter inconsistency\n' >&2
exit 2
