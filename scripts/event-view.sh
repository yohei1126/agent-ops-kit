#!/usr/bin/env bash
# Read-only plain-text view over v1 NDJSON event files.
# Never modifies files or makes network calls. Bash 3.2 compatible.
set -euo pipefail

script="event-view"

usage() {
  cat <<'USAGE'
Usage: scripts/event-view.sh [OPTIONS] [FILE ...]

Print a read-only plain-text view of open and recently finished jobs from
one or more v1 NDJSON event files. Never writes files or calls the network.

Options:
  --stale-seconds N  Heartbeat age threshold in seconds (default: 900,
                     env: EVENT_VIEW_STALE_SECONDS)
  --now TS           Reference UTC timestamp YYYY-MM-DDTHH:MM:SSZ or epoch
                     seconds (default: current UTC time, env: EVENT_VIEW_NOW)
  --recent N         Max recent finished jobs to show (default: 10)
  -h, --help         Print this help and exit

Arguments:
  FILE               One or more NDJSON files, or - for stdin.
                     Default: ${XDG_STATE_HOME:-$HOME/.local/state}/agent-ops-kit/events.ndjson

Exit codes:
  0  ok
  1  invalid NDJSON input
  2  usage error
  3  missing jq or unreadable input
USAGE
}

usage_error() {
  printf '%s: %s\n' "$script" "$1" >&2
  exit 2
}

stale_seconds="${EVENT_VIEW_STALE_SECONDS:-900}"
now_arg="${EVENT_VIEW_NOW:-}"
recent_limit=10
files=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --stale-seconds)
      [ "$#" -ge 2 ] || usage_error "--stale-seconds needs an integer"
      stale_seconds="$2"
      shift 2
      ;;
    --stale-seconds=*)
      stale_seconds="${1#--stale-seconds=}"
      shift
      ;;
    --now)
      [ "$#" -ge 2 ] || usage_error "--now needs a UTC timestamp or epoch seconds"
      now_arg="$2"
      shift 2
      ;;
    --now=*)
      now_arg="${1#--now=}"
      shift
      ;;
    --recent)
      [ "$#" -ge 2 ] || usage_error "--recent needs an integer"
      recent_limit="$2"
      shift 2
      ;;
    --recent=*)
      recent_limit="${1#--recent=}"
      shift
      ;;
    -)
      files+=("-")
      shift
      ;;
    -*)
      usage_error "unknown option"
      ;;
    *)
      files+=("$1")
      shift
      ;;
  esac
done

case "$stale_seconds" in
  ''|*[!0-9]*) usage_error "--stale-seconds must be a non-negative integer" ;;
esac
stale_seconds=$((10#$stale_seconds))

case "$recent_limit" in
  ''|*[!0-9]*) usage_error "--recent must be a non-negative integer" ;;
esac
recent_limit=$((10#$recent_limit))

if ! command -v jq >/dev/null 2>&1; then
  printf '%s: jq is required\n' "$script" >&2
  exit 3
fi

if [ -z "$now_arg" ]; then
  now_epoch="$(date -u +%s)"
else
  case "$now_arg" in
    *[!0-9]*)
      if ! grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' < <(printf '%s' "$now_arg"); then
        usage_error "--now must be UTC YYYY-MM-DDTHH:MM:SSZ or epoch seconds"
      fi
      if ! now_epoch="$(jq -nr --arg ts "$now_arg" '
        if (try (($ts | fromdateiso8601 | todateiso8601) == $ts) catch false) then
          ($ts | fromdateiso8601)
        else
          error("bad timestamp")
        end
      ' 2>/dev/null)"; then
        usage_error "--now is not a valid UTC timestamp"
      fi
      ;;
    *)
      now_epoch=$((10#$now_arg))
      ;;
  esac
fi

if [ "${#files[@]}" -eq 0 ]; then
  if [ -n "${XDG_STATE_HOME:-}" ]; then
    default_file="$XDG_STATE_HOME/agent-ops-kit/events.ndjson"
  elif [ -n "${HOME:-}" ]; then
    default_file="$HOME/.local/state/agent-ops-kit/events.ndjson"
  else
    printf '%s: no input file given and HOME/XDG_STATE_HOME is unset\n' "$script" >&2
    exit 3
  fi
  files=("$default_file")
fi

for f in "${files[@]+"${files[@]}"}"; do
  if [ "$f" != "-" ]; then
    if [ ! -f "$f" ] || [ ! -r "$f" ]; then
      printf '%s: cannot read input file: %s\n' "$script" "$f" >&2
      exit 3
    fi
  fi
done

jq_program="$(cat <<'JQ'
def fmt_dur($s):
  if $s == null then "-"
  elif $s >= 3600 then
    "\(($s / 3600) | floor)h \((($s % 3600) / 60) | floor)m \($s % 60)s"
  elif $s >= 60 then
    "\(($s / 60) | floor)m \($s % 60)s"
  else
    "\($s)s"
  end;

def ts_epoch($ts):
  if $ts == null then null
  else (try ($ts | fromdateiso8601) catch null)
  end;

def needs_you_reason($r):
  (["auth", "soft-deny", "scope-gate", "workflow-push-denied", "budget-limit", "model-check-missing"] | index($r // "")) != null;

def reduce_job($evts; $now_ep; $stale_s):
  reduce $evts[] as $e (
    {
      job: $evts[0].job,
      agent: null,
      lane: null,
      model: null,
      repo: null,
      issue: null,
      pr: null,
      state: "waiting_on",
      waiting_on: null,
      last_report: null,
      outcome: null,
      reason: null,
      started_at: null,
      last_heartbeat_at: null,
      finished_at: null,
      duration_s: null,
      updated_at: null
    };
    .agent = ($e.agent // .agent // $e.actor)
    | .lane = ($e.lane // .lane)
    | .model = ($e.model // .model)
    | .repo = ($e.repo // .repo)
    | .issue = ($e.issue // .issue)
    | .pr = ($e.pr // .pr)
    | .updated_at = $e.ts
    | .last_report = (
        $e.kind
        + (if ($e.outcome // null) != null then "(\($e.outcome))" else "" end)
      )
    | if $e.kind == "job.queued" then
        .state = "waiting_on"
        | .waiting_on = ($e.lane // "runner")
        | .outcome = null
        | .reason = ($e.reason // null)
        | .finished_at = null
      elif $e.kind == "job.claimed" then
        .state = "working"
        | .waiting_on = null
        | .outcome = null
        | .reason = null
        | .started_at = (.started_at // $e.ts)
        | .last_heartbeat_at = $e.ts
        | .finished_at = null
      elif $e.kind == "job.started" then
        .state = "working"
        | .waiting_on = null
        | .outcome = null
        | .reason = null
        | .started_at = (.started_at // $e.ts)
        | .last_heartbeat_at = $e.ts
        | .finished_at = null
      elif $e.kind == "job.heartbeat" then
        .state = "working"
        | .waiting_on = null
        | .outcome = null
        | .reason = null
        | .last_heartbeat_at = $e.ts
        | .finished_at = null
      elif $e.kind == "handoff.opened" then
        ($e.agent // $e.lane // "maintainer") as $target
        | .waiting_on = $target
        | .reason = ($e.reason // .reason)
        | .state = (
            if ($target == "maintainer") or needs_you_reason($e.reason) then
              "needs_you"
            else
              "waiting_on"
            end
          )
      elif $e.kind == "handoff.accepted" then
        .state = "working"
        | .waiting_on = null
        | .outcome = null
        | .reason = null
        | .last_heartbeat_at = $e.ts
        | .finished_at = null
      elif $e.kind == "handoff.done" then
        .waiting_on = null
        | if ($e.outcome // "") == "failed" then
            .state = "failed"
            | .outcome = $e.outcome
            | .reason = ($e.reason // .reason)
          elif ($e.outcome // "") == "stopped" then
            .state = "needs_you"
            | .outcome = $e.outcome
            | .reason = ($e.reason // .reason)
          elif ($e.outcome // "") == "stale" then
            .state = "stale"
            | .outcome = $e.outcome
            | .reason = ($e.reason // .reason)
          else
            .state = "working"
            | .outcome = ($e.outcome // null)
            | .reason = null
            | .last_heartbeat_at = $e.ts
            | .finished_at = null
          end
      elif $e.kind == "gate.result" then
        .outcome = ($e.outcome // .outcome)
        | .reason = ($e.reason // .reason)
        | .state = (
            if ($e.outcome // "") == "failed" then "failed"
            elif ($e.outcome // "") == "stopped" then "needs_you"
            elif ($e.outcome // "") == "stale" then "stale"
            else .state
            end
          )
      elif $e.kind == "job.stopped" then
        .waiting_on = null
        | .outcome = ($e.outcome // "stopped")
        | .reason = ($e.reason // .reason)
        | .duration_s = ($e.duration_s // .duration_s)
        | .state = (
            if ($e.outcome // "") == "failed" then "failed"
            elif ($e.outcome // "") == "stale" then "stale"
            else "needs_you"
            end
          )
      elif $e.kind == "job.finished" then
        .waiting_on = null
        | .outcome = ($e.outcome // "ok")
        | .reason = ($e.reason // .reason)
        | .duration_s = ($e.duration_s // .duration_s)
        | .finished_at = $e.ts
        | .state = (
            if ($e.outcome // "ok") == "failed" then "failed"
            elif ($e.outcome // "ok") == "stopped" then "needs_you"
            elif ($e.outcome // "ok") == "stale" then "stale"
            else "finished"
            end
          )
      else
        .
      end
  )
  | (ts_epoch(.finished_at // .updated_at)) as $end_ep
  | (ts_epoch(.started_at)) as $start_ep
  | (ts_epoch(.last_heartbeat_at)) as $hb_ep
  | (if .duration_s != null then .duration_s
     elif ($end_ep != null and $start_ep != null and $end_ep >= $start_ep) then ($end_ep - $start_ep)
     else null end) as $eff_dur
  | (if $hb_ep != null then (if ($now_ep - $hb_ep) < 0 then 0 else ($now_ep - $hb_ep) end) else null end) as $hb_age
  | ((.state == "stale") or ((.state == "working") and ($hb_age != null) and ($hb_age > $stale_s))) as $stale_flag
  | . + {
      duration_s: $eff_dur,
      hb_age_s: $hb_age,
      stale: $stale_flag,
      group: (if $stale_flag then "stale" else .state end)
    };

def fmt_open_row:
  "  \(.job)"
  + (if .stale then "  [STALE]" else "" end)
  + "  agent=\(.agent // "-")"
  + "  lane=\(.lane // "-")"
  + "  repo=\(.repo // "-")"
  + (if .issue != null then "  issue=#\(.issue)" else "" end)
  + (if .pr != null then "  pr=#\(.pr)" else "" end)
  + (if .waiting_on != null then "  waiting_on=\(.waiting_on)" else "" end)
  + (if .reason != null then "  reason=\(.reason)" else "" end)
  + "  last=\(.last_report // "-")"
  + "  updated=\(.updated_at // "-")"
  + (if .hb_age_s != null then "  hb_age=\(fmt_dur(.hb_age_s))" else "" end);

def fmt_finished_row:
  "  \(.job)"
  + "  agent=\(.agent // "-")"
  + "  lane=\(.lane // "-")"
  + "  repo=\(.repo // "-")"
  + (if .issue != null then "  issue=#\(.issue)" else "" end)
  + (if .pr != null then "  pr=#\(.pr)" else "" end)
  + "  duration=\(fmt_dur(.duration_s))"
  + "  finished=\(.finished_at // .updated_at // "-")"
  + "  outcome=\(.outcome // "ok")";

($now | tonumber) as $now_ep
| ($stale | tonumber) as $stale_s
| ($recent | tonumber) as $recent_n
| (if any(.[]; type != "object") then error("record must be an object") else . end)
| [ to_entries[] | select((.value.job // "") != "") | .value + { _idx: .key } ] as $events
| ($events | group_by(.job) | map(sort_by(.ts, ._idx) | reduce_job(.; $now_ep; $stale_s))) as $jobs
| (["working", "waiting_on", "needs_you", "failed", "stale"] | map(
    . as $g
    | ($jobs | map(select(.group == $g)) | sort_by(.job) | reverse | sort_by(.updated_at) | reverse) as $rows
    | [ "\($g) (\($rows | length))" ] + ($rows | map(fmt_open_row))
  ) | flatten) as $open_lines
| ($jobs | map(select(.group == "finished")) | sort_by(.job) | reverse | sort_by(.finished_at // .updated_at) | reverse | .[:$recent_n]) as $fin_rows
| (["recent finished (\($fin_rows | length))"] + ($fin_rows | map(fmt_finished_row))) as $fin_lines
| ($open_lines + [""] + $fin_lines) | join("\n")
JQ
)"

if ! output="$(jq -s -r \
  --arg now "$now_epoch" \
  --arg stale "$stale_seconds" \
  --arg recent "$recent_limit" \
  "$jq_program" "${files[@]+"${files[@]}"}" 2>/dev/null)"; then
  printf '%s: invalid NDJSON input\n' "$script" >&2
  exit 1
fi

printf '%s\n' "$output"
exit 0
