#!/usr/bin/env bash
# Validate, build, and append v1 NDJSON event records through a pluggable sink.
# Never echoes secret-shaped values. Bash 3.2 compatible.
set -euo pipefail

script="event-record"
self_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$self_dir/.." && pwd)"
schema_file="$repo_root/templates/event-record.schema.json"

usage() {
  cat <<'USAGE'
Usage: scripts/event-record.sh append --kind KIND --actor ACTOR --host HOST [OPTIONS]
       scripts/event-record.sh validate [FILE|-]
       scripts/event-record.sh spool

Validate, build, and append v1 NDJSON event records.

Subcommands:
  append    Build one record from flags, validate it, and send it to the sink.
  validate  Read NDJSON from FILE or stdin (-) and report each bad line with
            its line number and one reason.
  spool     List locally spooled NDJSON lines (if any).

Append options:
  --id ID              Unique event id (default: generated UTC/pid/hex id)
  --ts UTC             UTC timestamp YYYY-MM-DDTHH:MM:SSZ (default: now)
  --kind KIND          Event kind (required)
  --actor ACTOR        Actor identifier (required)
  --host HOST          Host identifier (required)
  --job JOB            Job identifier
  --lane LANE          Execution lane
  --agent AGENT        Agent identifier
  --model MODEL        Model identifier
  --repo OWNER/REPO    Repository slug
  --issue N            Issue integer (>= 1)
  --pr N               Pull request integer (>= 1)
  --head SHA           Commit SHA (7 to 40 hex characters)
  --outcome OUTCOME    ok, failed, stopped, or stale
  --reason REASON      Fixed reason code from schema v1
  --duration-s N       Duration in seconds (integer >= 0)
  --input-tokens N     Input tokens (integer >= 0)
  --output-tokens N    Output tokens (integer >= 0)
  --cost NUMBER        Cost number (>= 0; requires --currency)
  --currency CODE      Three uppercase letters, e.g. USD (requires --cost)
  --strict             Still spool on sink failure, but exit non-zero
  -h, --help           Print this help and exit

Sink configuration:
  EVENT_STREAM_SINK    Controls where append writes validated records:
                         unset or empty  Append to local state NDJSON file
                                         (${XDG_STATE_HOME:-$HOME/.local/state}/agent-ops-kit/events.ndjson)
                         file:<path>     Append to <path> (or plain <path>)
                         exec:<path>     Pipe each validated line to <path> on stdin
  Spool file on sink failure:
    ${XDG_STATE_HOME:-$HOME/.local/state}/agent-ops-kit/events.spool.ndjson

Exit codes:
  0  ok (including spooled sink failure unless --strict)
  1  validation refusal (or sink failure with --strict or unwriteable spool)
  2  usage error
  3  missing jq or unreadable input
USAGE
}

usage_error() {
  printf '%s: %s\n' "$script" "$1" >&2
  exit 2
}

require_jq_and_schema() {
  if ! command -v jq >/dev/null 2>&1; then
    printf '%s: jq is required\n' "$script" >&2
    exit 3
  fi
  if [ ! -f "$schema_file" ] || [ ! -r "$schema_file" ]; then
    printf '%s: cannot read schema file: %s\n' "$script" "$schema_file" >&2
    exit 3
  fi
}

state_dir() {
  if [ -n "${XDG_STATE_HOME:-}" ]; then
    printf '%s/agent-ops-kit' "$XDG_STATE_HOME"
  elif [ -n "${HOME:-}" ]; then
    printf '%s/.local/state/agent-ops-kit' "$HOME"
  else
    return 1
  fi
}

generate_id() {
  local ts_compact rand_hex
  ts_compact="$(date -u +%Y%m%dT%H%M%SZ)"
  if [ -r /dev/urandom ]; then
    rand_hex="$(od -An -tx1 -N4 /dev/urandom 2>/dev/null | tr -d ' \n' || true)"
  else
    rand_hex=""
  fi
  if [ -z "$rand_hex" ]; then
    rand_hex="$(printf '%04x%04x' "$RANDOM" "$RANDOM")"
  fi
  printf 'evt-%s-%s-%s' "$ts_compact" "$$" "$rand_hex"
}

# Shared jq library for secret detection and schema v1 validation.
# Never includes field values in refusal messages.
jq_validate_lib() {
  cat <<'JQ'
def secret_reason($s):
  if ($s | test("(?:^|[^A-Za-z0-9])(?:ghp_|gho_|ghu_|ghs_|ghr_|github_pat_|xai-|AKIA|xox)")) then
    "secret-shaped value (token prefix)"
  elif ($s | test("(?:^|[^A-Za-z0-9_-])sk-")) then
    "secret-shaped value (token prefix)"
  elif ($s | test("-----BEGIN [A-Za-z0-9 ]*-----")) then
    "secret-shaped value (PEM header)"
  elif ($s | test("(?:^|[^A-Za-z0-9_])[Bb]earer[[:space:]]+")) then
    "secret-shaped value (Bearer value)"
  else
    null
  end;

def is_int:
  (type == "number") and (. == floor);

def valid_utc_ts:
  (type == "string")
  and test("\\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\\z")
  and (try ((. | fromdateiso8601 | todateiso8601) == .) catch false);

def validate_prop($name; $val; $prop):
  if $name == "v" then
    if ($val | is_int) and ($val == $prop.const) then null
    else "v must be integer 1" end
  elif $name == "ts" then
    if ($val | valid_utc_ts) then null
    else "bad ts (expected UTC YYYY-MM-DDTHH:MM:SSZ)" end
  elif ($prop.enum // null) != null then
    if ($val | type == "string") and (($prop.enum | index($val)) != null) then null
    else "bad \($name)" end
  elif $prop.type == "string" then
    if ($val | type != "string") then
      "\($name) must be a string"
    elif (($prop.minLength // null) != null) and (($val | length) < $prop.minLength) then
      "\($name) is too short"
    elif (($prop.maxLength // null) != null) and (($val | length) > $prop.maxLength) then
      "\($name) exceeds max length (\($prop.maxLength))"
    elif (($prop.pattern // null) != null) and (($val | test($prop.pattern | sub("^\\^"; "\\A") | sub("\\$$"; "\\z"))) | not) then
      "bad \($name) format"
    else
      null
    end
  elif $prop.type == "integer" then
    if ($val | is_int) | not then
      "\($name) must be an integer"
    elif (($prop.minimum // null) != null) and ($val < $prop.minimum) then
      "\($name) must be >= \($prop.minimum)"
    else
      null
    end
  elif $prop.type == "number" then
    if ($val | type != "number") then
      "\($name) must be a number"
    elif (($prop.minimum // null) != null) and ($val < $prop.minimum) then
      "\($name) must be >= \($prop.minimum)"
    else
      null
    end
  else
    null
  end;

def validate_usage($u; $uprop):
  if ($u | type != "object") then
    "usage must be an object"
  else
    ([ $u | keys_unsorted[] as $k | select(($uprop.properties | has($k)) | not) | $k ]) as $bad_keys
    | if ($bad_keys | length) > 0 then
        "unknown field in usage: \(if secret_reason($bad_keys[0]) != null then "[redacted]" else $bad_keys[0] end)"
      elif ($u | has("cost")) and (($u | has("currency")) | not) then
        "usage.cost requires usage.currency"
      elif ($u | has("currency")) and (($u | has("cost")) | not) then
        "usage.currency requires usage.cost"
      else
        ([ $u | keys_unsorted[] as $k
           | validate_prop("usage." + $k; $u[$k]; $uprop.properties[$k])
           | select(. != null) ])[0] // null
      end
  end;

def validate_record($schema):
  if (type != "object") then
    "record must be a JSON object"
  else
    ([ ((.. | strings), (.. | objects | keys_unsorted[])) | secret_reason(.) | select(. != null) ])[0] as $sec
    | if $sec != null then
        $sec
      else
        ([ $schema.required[] as $req
           | select((has($req) | not) or (.[$req] == null))
           | "missing required field: \($req)" ])[0] as $miss
        | if $miss != null then
            $miss
          else
            ([ keys_unsorted[] as $k | select(($schema.properties | has($k)) | not) | $k ]) as $unk
            | if ($unk | length) > 0 then
                "unknown field: \(if secret_reason($unk[0]) != null then "[redacted]" else $unk[0] end)"
              else
                ([ keys_unsorted[] as $k
                   | if $k == "usage" then
                       validate_usage(.[$k]; $schema.properties.usage)
                     else
                       validate_prop($k; .[$k]; $schema.properties[$k])
                     end
                   | select(. != null) ])[0] // null
              end
          end
      end
  end;
JQ
}

check_flag_secret() {
  local flag_name="$1"
  local val="$2"
  local reason
  reason="$(jq -rn --arg s "$val" "$(jq_validate_lib) secret_reason(\$s) // \"\"")"
  if [ -n "$reason" ]; then
    printf '%s: refused: %s in %s\n' "$script" "$reason" "$flag_name" >&2
    exit 1
  fi
}

require_uint_flag() {
  local name="$1"
  local val="$2"
  local min_desc="$3"
  if [ -n "$val" ]; then
    case "$val" in
      ''|*[!0-9]*|0[0-9]*)
        printf '%s: refused: %s must be an integer >= %s\n' "$script" "$name" "$min_desc" >&2
        exit 1
        ;;
    esac
  fi
}

cmd_append() {
  local id="" ts="" kind="" actor="" host=""
  local job="" lane="" agent="" model="" repo="" issue="" pr="" head=""
  local outcome="" reason="" duration_s=""
  local input_tokens="" output_tokens="" cost="" currency=""
  local strict=0

  while [ "$#" -gt 0 ]; do
    case "$1" in
      -h|--help)
        usage
        exit 0
        ;;
      --strict)
        strict=1
        shift
        ;;
      --id|--ts|--kind|--actor|--host|--job|--lane|--agent|--model|--repo|--issue|--pr|--head|--outcome|--reason|--duration-s|--input-tokens|--output-tokens|--cost|--currency)
        if [ "$#" -lt 2 ]; then
          usage_error "$1 needs a value"
        fi
        case "$1" in
          --id) id="$2" ;;
          --ts) ts="$2" ;;
          --kind) kind="$2" ;;
          --actor) actor="$2" ;;
          --host) host="$2" ;;
          --job) job="$2" ;;
          --lane) lane="$2" ;;
          --agent) agent="$2" ;;
          --model) model="$2" ;;
          --repo) repo="$2" ;;
          --issue) issue="$2" ;;
          --pr) pr="$2" ;;
          --head) head="$2" ;;
          --outcome) outcome="$2" ;;
          --reason) reason="$2" ;;
          --duration-s) duration_s="$2" ;;
          --input-tokens) input_tokens="$2" ;;
          --output-tokens) output_tokens="$2" ;;
          --cost) cost="$2" ;;
          --currency) currency="$2" ;;
        esac
        shift 2
        ;;
      -*)
        usage_error "unknown option for append"
        ;;
      *)
        usage_error "unexpected argument for append"
        ;;
    esac
  done

  [ -n "$kind" ] || usage_error "--kind is required"
  [ -n "$actor" ] || usage_error "--actor is required"
  [ -n "$host" ] || usage_error "--host is required"

  require_jq_and_schema

  # Scan all supplied values for secrets first so no value is ever echoed.
  check_flag_secret "--id" "$id"
  check_flag_secret "--ts" "$ts"
  check_flag_secret "--kind" "$kind"
  check_flag_secret "--actor" "$actor"
  check_flag_secret "--host" "$host"
  check_flag_secret "--job" "$job"
  check_flag_secret "--lane" "$lane"
  check_flag_secret "--agent" "$agent"
  check_flag_secret "--model" "$model"
  check_flag_secret "--repo" "$repo"
  check_flag_secret "--issue" "$issue"
  check_flag_secret "--pr" "$pr"
  check_flag_secret "--head" "$head"
  check_flag_secret "--outcome" "$outcome"
  check_flag_secret "--reason" "$reason"
  check_flag_secret "--duration-s" "$duration_s"
  check_flag_secret "--input-tokens" "$input_tokens"
  check_flag_secret "--output-tokens" "$output_tokens"
  check_flag_secret "--cost" "$cost"
  check_flag_secret "--currency" "$currency"

  if [ -z "$id" ]; then
    id="$(generate_id)"
  fi
  if [ -z "$ts" ]; then
    ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  fi

  # Validate integer / number flag strings cleanly before building JSON.
  require_uint_flag "issue" "$issue" "1"
  require_uint_flag "pr" "$pr" "1"
  require_uint_flag "duration_s" "$duration_s" "0"
  require_uint_flag "input_tokens" "$input_tokens" "0"
  require_uint_flag "output_tokens" "$output_tokens" "0"
  if [ -n "$cost" ]; then
    if ! jq -ne --arg c "$cost" '$c | test("\\A(0|[1-9][0-9]*)(\\.[0-9]+)?\\z")' >/dev/null 2>&1; then
      printf '%s: refused: cost must be a non-negative number\n' "$script" >&2
      exit 1
    fi
  fi

  local build_prog build_out
  build_prog="$(jq_validate_lib)
$(cat <<'JQ'
({
  v: 1,
  id: $id,
  ts: $ts,
  kind: $kind,
  actor: $actor,
  host: $host
}
+ (if $job != "" then {job: $job} else {} end)
+ (if $lane != "" then {lane: $lane} else {} end)
+ (if $agent != "" then {agent: $agent} else {} end)
+ (if $model != "" then {model: $model} else {} end)
+ (if $repo != "" then {repo: $repo} else {} end)
+ (if $issue != "" then {issue: ($issue | tonumber)} else {} end)
+ (if $pr != "" then {pr: ($pr | tonumber)} else {} end)
+ (if $head != "" then {head: $head} else {} end)
+ (if $outcome != "" then {outcome: $outcome} else {} end)
+ (if $reason != "" then {reason: $reason} else {} end)
+ (if $duration_s != "" then {duration_s: ($duration_s | tonumber)} else {} end)
+ (
    ( {}
      + (if $input_tokens != "" then {input_tokens: ($input_tokens | tonumber)} else {} end)
      + (if $output_tokens != "" then {output_tokens: ($output_tokens | tonumber)} else {} end)
      + (if $cost != "" then {cost: ($cost | tonumber)} else {} end)
      + (if $currency != "" then {currency: $currency} else {} end)
    ) as $u
    | if ($u | length) > 0 then {usage: $u} else {} end
  )
) as $rec
| ($rec | validate_record($schema[0])) as $err
| if $err != null then
    {ok: false, err: $err}
  else
    {ok: true, rec: $rec}
  end
JQ
)"
  build_out="$(jq -cn \
    --slurpfile schema "$schema_file" \
    --arg id "$id" \
    --arg ts "$ts" \
    --arg kind "$kind" \
    --arg actor "$actor" \
    --arg host "$host" \
    --arg job "$job" \
    --arg lane "$lane" \
    --arg agent "$agent" \
    --arg model "$model" \
    --arg repo "$repo" \
    --arg issue "$issue" \
    --arg pr "$pr" \
    --arg head "$head" \
    --arg outcome "$outcome" \
    --arg reason "$reason" \
    --arg duration_s "$duration_s" \
    --arg input_tokens "$input_tokens" \
    --arg output_tokens "$output_tokens" \
    --arg cost "$cost" \
    --arg currency "$currency" \
    "$build_prog")"

  local is_ok
  is_ok="$(printf '%s' "$build_out" | jq -r '.ok')"
  if [ "$is_ok" != "true" ]; then
    local err_msg
    err_msg="$(printf '%s' "$build_out" | jq -r '.err')"
    printf '%s: refused: %s\n' "$script" "$err_msg" >&2
    exit 1
  fi

  local record_line
  record_line="$(printf '%s' "$build_out" | jq -c '.rec')"

  deliver_record "$record_line" "$strict"
}

deliver_record() {
  local record_line="$1"
  local strict="$2"
  local sdir sink_spec sink_type sink_target sink_ok=0
  local spool_file

  sdir="$(state_dir)" || {
    printf '%s: HOME or XDG_STATE_HOME is required for state directory\n' "$script" >&2
    exit 3
  }
  spool_file="$sdir/events.spool.ndjson"
  sink_spec="${EVENT_STREAM_SINK:-}"

  if [ -z "$sink_spec" ]; then
    sink_type="file"
    sink_target="$sdir/events.ndjson"
  elif [ "${sink_spec#exec:}" != "$sink_spec" ]; then
    sink_type="exec"
    sink_target="${sink_spec#exec:}"
  elif [ "${sink_spec#file:}" != "$sink_spec" ]; then
    sink_type="file"
    sink_target="${sink_spec#file:}"
  else
    sink_type="file"
    sink_target="$sink_spec"
  fi

  if [ "$sink_type" = "file" ]; then
    if [ -n "$sink_target" ] && [ ! -d "$sink_target" ]; then
      local sink_dir=""
      sink_dir="$(dirname -- "$sink_target" 2>/dev/null || true)"
      if [ -n "$sink_dir" ] && mkdir -p -- "$sink_dir" 2>/dev/null && printf '%s\n' "$record_line" >> "$sink_target" 2>/dev/null; then
        sink_ok=1
      fi
    fi
  else
    local resolved_exec=""
    if [ -n "$sink_target" ]; then
      case "$sink_target" in
        */*)
          if [ -f "$sink_target" ] && [ -x "$sink_target" ]; then
            resolved_exec="$sink_target"
          fi
          ;;
        *)
          resolved_exec="$(type -P -- "$sink_target" 2>/dev/null || true)"
          if [ -n "$resolved_exec" ] && { [ ! -f "$resolved_exec" ] || [ ! -x "$resolved_exec" ]; }; then
            resolved_exec=""
          fi
          ;;
      esac
    fi
    if [ -n "$resolved_exec" ]; then
      if printf '%s\n' "$record_line" | "$resolved_exec" >/dev/null 2>&1; then
        sink_ok=1
      fi
    fi
  fi

  if [ "$sink_ok" -eq 1 ]; then
    return 0
  fi

  if ! mkdir -p "$sdir" 2>/dev/null || ! printf '%s\n' "$record_line" >> "$spool_file" 2>/dev/null; then
    printf '%s: sink failed and could not write spool file: %s\n' "$script" "$spool_file" >&2
    exit 1
  fi

  if [ "$strict" -eq 1 ]; then
    printf '%s: sink failed (strict mode), spooled line to %s\n' "$script" "$spool_file" >&2
    exit 1
  fi
  printf '%s: warning: sink failed, spooled line to %s\n' "$script" "$spool_file" >&2
  return 0
}

cmd_validate() {
  local input_file="-"
  local have_file=0

  while [ "$#" -gt 0 ]; do
    case "$1" in
      -h|--help)
        usage
        exit 0
        ;;
      -*)
        if [ "$1" = "-" ] && [ "$have_file" -eq 0 ]; then
          input_file="-"
          have_file=1
          shift
        else
          usage_error "unknown option for validate"
        fi
        ;;
      *)
        if [ "$have_file" -eq 1 ]; then
          usage_error "validate accepts at most one file argument"
        fi
        input_file="$1"
        have_file=1
        shift
        ;;
    esac
  done

  require_jq_and_schema

  if [ "$input_file" != "-" ]; then
    if [ ! -f "$input_file" ] || [ ! -r "$input_file" ]; then
      local file_sec
      file_sec="$(jq -rn --arg s "$input_file" "$(jq_validate_lib) secret_reason(\$s) // \"\"")"
      if [ -n "$file_sec" ]; then
        printf '%s: cannot read input file (redacted)\n' "$script" >&2
      else
        printf '%s: cannot read input file: %s\n' "$script" "$input_file" >&2
      fi
      exit 3
    fi
  fi

  local jq_prog errors
  jq_prog="$(jq_validate_lib)
$(cat <<'JQ'
foreach inputs as $line (
  {n: 0, seen: {}, err: null};
  .n += 1
  | (.n) as $ln
  | ($line | secret_reason($line)) as $raw_sec
  | if $raw_sec != null then
      .err = "line \($ln): \($raw_sec)"
    elif ($line | test("\\A\\s*\\z")) then
      .err = "line \($ln): empty line"
    else
      (try ($line | fromjson) catch "__PARSE_ERR__") as $obj
      | if $obj == "__PARSE_ERR__" then
          .err = "line \($ln): invalid JSON"
        else
          ($obj | validate_record($schema[0])) as $verr
          | if $verr != null then
              .err = "line \($ln): \($verr)"
            elif (.seen[$obj.id] // false) then
              .err = "line \($ln): duplicate id"
            else
              .seen[$obj.id] = true
              | .err = null
            end
        end
    end;
  select(.err != null) | .err
)
JQ
)"

  if [ "$input_file" = "-" ]; then
    errors="$(jq -Rn -r --slurpfile schema "$schema_file" "$jq_prog")"
  else
    errors="$(jq -Rn -r --slurpfile schema "$schema_file" "$jq_prog" "$input_file")"
  fi

  if [ -n "$errors" ]; then
    printf '%s\n' "$errors" >&2
    exit 1
  fi
  return 0
}

cmd_spool() {
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -h|--help)
        usage
        exit 0
        ;;
      *)
        usage_error "unknown option or argument for spool"
        ;;
    esac
  done

  local sdir spool_file
  sdir="$(state_dir)" || {
    printf '%s: HOME or XDG_STATE_HOME is required for state directory\n' "$script" >&2
    exit 3
  }
  spool_file="$sdir/events.spool.ndjson"
  if [ ! -e "$spool_file" ]; then
    return 0
  fi
  if [ ! -f "$spool_file" ] || [ ! -r "$spool_file" ]; then
    printf '%s: cannot read spool file: %s\n' "$script" "$spool_file" >&2
    exit 3
  fi
  cat "$spool_file"
}

if [ "$#" -eq 0 ]; then
  usage_error "subcommand required (append, validate, or spool)"
fi

case "$1" in
  -h|--help)
    usage
    exit 0
    ;;
  append)
    shift
    cmd_append "$@"
    ;;
  validate)
    shift
    cmd_validate "$@"
    ;;
  spool)
    shift
    cmd_spool "$@"
    ;;
  *)
    usage_error "unknown subcommand"
    ;;
esac
