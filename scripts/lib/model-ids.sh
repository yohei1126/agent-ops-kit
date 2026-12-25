#!/usr/bin/env bash
# model-ids named check for scripts/dev-loop-gate.sh.
# Sourced by the gate script, never run on its own. It expects row(), repo,
# and strict from the caller.
#
# Every non-null string lane model id must avoid built-in rolling aliases
# (latest forms and empty tags), then appear in the verified-ids file. An
# optional model-id-denylist.txt beside that list rejects exact ids first; its
# trimmed "# require-tag" directive also requires a colon with a non-empty tag.
# Every null id must carry a TODO in the entry's _comment. The config and list
# are read from the work tree under --repo. When that work tree has its own
# policy/rules, its lane.verified and lane.use records must also allow every
# non-null id.
set -u

repo="${repo:-}"
strict="${strict:-0}"
model_line_file="${model_line_file:-}"
recorded_id_file="${recorded_id_file:-}"

model_ids_config_rel="templates/agent-config.example.json"
model_ids_list_rel="templates/agent-config.verified-model-ids.txt"
model_ids_policy_rel="policy/rules"
model_ids_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
model_ids_policy_lib_loaded=0

# model_ids_known <list> <id>: true when the id is a whole line of the list,
# ignoring blank lines, # comments, and surrounding blanks.
model_ids_known() {
  local list="$1"
  local id="$2"
  local line trimmed

  while IFS= read -r line || [ -n "$line" ]; do
    trimmed="${line#"${line%%[![:space:]]*}"}"
    trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
    case "$trimmed" in
      '' | '#'*) continue ;;
    esac
    if [ "$trimmed" = "$id" ]; then
      return 0
    fi
  done <"$list"
  return 1
}

# model_ids_trim <text>: strip surrounding blanks only, never case.
model_ids_trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

model_ids_rolling_alias() {
  local folded
  folded="$(printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]')"
  case "$folded" in
    latest | *:latest | *-latest | *_latest | */latest | *:) return 0 ;;
  esac
  return 1
}

model_ids_has_explicit_tag() {
  case "$1" in
    *:?*) return 0 ;;
  esac
  return 1
}

# model_ids_has_token <line> <id>: true when id appears as a whole token,
# bounded by start, end, whitespace, parentheses, or backticks. Letter case must match.
model_ids_has_token() {
  awk -v text="$1" -v id="$2" 'BEGIN {
    if (id == "") exit 1
    start = 1
    while ((i = index(substr(text, start), id)) > 0) {
      pos = start + i - 1
      before = (pos == 1) ? "" : substr(text, pos - 1, 1)
      after = substr(text, pos + length(id), 1)
      if ((before == "" || before == " " || before == "\t" || before == "(" ||
           before == "`") &&
          (after == "" || after == " " || after == "\t" || after == ")" ||
           after == "`")) exit 0
      start = pos + 1
    }
    exit 1
  }'
}

# model_ids_model_lines <file>: print each Model line, leading blanks
# stripped, in file order.
model_ids_model_lines() {
  local file="$1"
  local line trimmed
  while IFS= read -r line || [ -n "$line" ]; do
    trimmed="${line#"${line%%[![:space:]]*}"}"
    case "$trimmed" in
      Model:* | Model/Authors:* | "Model /"*) printf '%s\n' "$trimmed" ;;
    esac
  done <"$file"
}

# model_ids_first_id <file>: the first non-empty, non-comment line, trimmed.
model_ids_first_id() {
  local file="$1"
  local line trimmed
  while IFS= read -r line || [ -n "$line" ]; do
    trimmed="$(model_ids_trim "$line")"
    case "$trimmed" in
      '' | '#'*) continue ;;
    esac
    printf '%s' "$trimmed"
    return 0
  done <"$file"
  return 1
}

# model_ids_configured_matches <line> <entries>: true when the line holds one
# configured non-null id as a whole token.
model_ids_configured_matches() {
  local text="$1"
  local entries="$2"
  local lane index agent model has_todo
  while IFS="$(printf '\t')" read -r lane index agent model has_todo; do
    [ -n "$lane" ] || continue
    case "$model" in
      NULL | NOT_A_STRING) continue ;;
    esac
    if model_ids_has_token "$text" "$model"; then
      return 0
    fi
  done <<EOF_CONFIGURED
$entries
EOF_CONFIGURED
  return 1
}

# model_ids_policy_lib: source the policy evaluator on first use. The gate
# sources this file from --help too, so the evaluator is not sourced at file
# load time.
model_ids_policy_lib() {
  if [ "$model_ids_policy_lib_loaded" != 1 ]; then
    # shellcheck source-path=SCRIPTDIR
    # shellcheck source=policy-eval.sh
    . "$model_ids_lib_dir/policy-eval.sh"
    model_ids_policy_lib_loaded=1
  fi
}

run_model_ids() {
  if command -v load_config >/dev/null 2>&1; then
    load_config model-ids
  fi

  if [ -n "${agent_config_arg:-}" ]; then
    model_ids_config_rel="$agent_config_arg"
  elif [ -n "${cfg_model_ids_config:-}" ]; then
    model_ids_config_rel="$cfg_model_ids_config"
  else
    model_ids_config_rel="templates/agent-config.example.json"
  fi

  if [ -n "${verified_ids_arg:-}" ]; then
    model_ids_list_rel="$verified_ids_arg"
  elif [ -n "${cfg_model_ids_list:-}" ]; then
    model_ids_list_rel="$cfg_model_ids_list"
  else
    model_ids_list_rel="templates/agent-config.verified-model-ids.txt"
  fi

  case "$model_ids_config_rel" in
    /*|..|../*|*/../*|*/..)
      printf 'dev-loop-gate: model-ids: config path must be repository-relative: %s\n' "$model_ids_config_rel" >&2
      exit 2
      ;;
  esac
  case "$model_ids_list_rel" in
    /*|..|../*|*/../*|*/..)
      printf 'dev-loop-gate: model-ids: verified-ids path must be repository-relative: %s\n' "$model_ids_list_rel" >&2
      exit 2
      ;;
  esac

  local config="$repo/$model_ids_config_rel"
  local list="$repo/$model_ids_list_rel"
  local denylist denylist_rel denylist_enabled=0 require_tag=0
  local line trimmed
  local entries lane index agent model has_todo where
  local checked=0 hits=0 state
  local model_lines model_line_seen expected_id mline
  local model_line_failed=0
  local policy_rules model_ids_policy policy_status

  if ! command -v jq >/dev/null 2>&1; then
    printf 'dev-loop-gate: jq is required for model-ids\n' >&2
    exit 3
  fi
  if [ ! -f "$config" ]; then
    printf 'dev-loop-gate: model-ids: config not found: %s\n' "$model_ids_config_rel" >&2
    exit 2
  fi
  if [ ! -f "$list" ]; then
    printf 'dev-loop-gate: model-ids: verified-ids list not found: %s\n' "$model_ids_list_rel" >&2
    exit 2
  fi

  case "$model_ids_list_rel" in
    */*) denylist_rel="${model_ids_list_rel%/*}/model-id-denylist.txt" ;;
    *) denylist_rel="model-id-denylist.txt" ;;
  esac
  denylist="$repo/$denylist_rel"
  if [ -e "$denylist" ]; then
    if [ ! -f "$denylist" ] || [ ! -r "$denylist" ]; then
      printf 'dev-loop-gate: model-ids: cannot read model-id denylist: %s\n' "$denylist_rel" >&2
      exit 2
    fi
    denylist_enabled=1
    while IFS= read -r line || [ -n "$line" ]; do
      trimmed="$(model_ids_trim "$line")"
      if [ "$trimmed" = "# require-tag" ]; then
        require_tag=1
      fi
    done <"$denylist"
  fi

  # A policy/rules in the repo under test adds two consistency checks from
  # the decision table: a lane.verified record must verify every non-null id
  # the list accepts, and the lane naming the id must allow it. Without that
  # file the check keeps its list-file-only behaviour, so fixture repos are
  # never judged against the kit policy that happens to sit next to this
  # library. A file that cannot be loaded fails closed.
  policy_rules="$repo/$model_ids_policy_rel"
  model_ids_policy=0
  if [ -f "$policy_rules" ]; then
    model_ids_policy_lib
    if ! policy_eval_load "$policy_rules"; then
      printf 'dev-loop-gate: model-ids: cannot load policy rules: %s\n' \
        "$model_ids_policy_rel" >&2
      exit 2
    fi
    model_ids_policy=1
  fi

  # One tab-separated record per lane entry: lane, index, agent, model or
  # the literal NULL, and whether _comment mentions TODO.
  if ! entries="$(jq -r '
      .lanes | to_entries[] | .key as $lane
      | .value.entries | to_entries[]
      | [$lane, (.key | tostring), (.value.agent // "?"),
         (if .value.model == null then "NULL"
          elif .value.model == "" then "NOT_A_STRING"
          elif (.value.model | type) == "string" then .value.model
          else "NOT_A_STRING" end),
         (if ((.value._comment // "") | type) != "string" then "no"
          elif ((.value._comment // "") | test("TODO")) then "yes"
          else "no" end)]
      | join("\t")' "$config" 2>/dev/null)"; then
    printf 'dev-loop-gate: model-ids: cannot read lanes from %s\n' "$model_ids_config_rel" >&2
    exit 2
  fi

  row Gate Name Status Action
  row ---- ------------------------------ ------ ------

  while IFS="$(printf '\t')" read -r lane index agent model has_todo; do
    [ -n "$lane" ] || continue
    checked=$((checked + 1))
    where="${lane}[${index}] ${agent}"
    case "$model" in
      NULL)
        if [ "$has_todo" != yes ]; then
          row MI "$where" FAIL "null model id without a TODO; add a _comment with TODO saying who confirms the id"
          hits=$((hits + 1))
        fi
        ;;
      NOT_A_STRING)
        row MI "$where" FAIL "model must be an id string or null; use null plus a TODO until the id is confirmed"
        hits=$((hits + 1))
        ;;
      *)
        if model_ids_rolling_alias "$model"; then
          row MI "$where" FAIL "unpinned rolling alias $model in $model_ids_config_rel; use an explicitly tagged id from the verified model ID list $model_ids_list_rel"
          hits=$((hits + 1))
        elif [ "$denylist_enabled" = 1 ] && model_ids_known "$denylist" "$model"; then
          row MI "$where" FAIL "denylisted model alias $model in $model_ids_config_rel; use an explicitly tagged id from the verified model ID list $model_ids_list_rel"
          hits=$((hits + 1))
        elif [ "$require_tag" = 1 ] && ! model_ids_has_explicit_tag "$model"; then
          row MI "$where" FAIL "untagged model alias $model in $model_ids_config_rel; the denylist requires an explicit tag, use an explicitly tagged id from the verified model ID list $model_ids_list_rel"
          hits=$((hits + 1))
        elif ! model_ids_known "$list" "$model"; then
          row MI "$where" FAIL "unverified id $model; add it to $model_ids_list_rel only after a run record or the vendor's model list confirms it, else use null plus a TODO"
          hits=$((hits + 1))
        elif [ "$model_ids_policy" = 1 ]; then
          # The list accepted the id, so the decision table must accept it
          # too. A lane.verified record must verify the id, and the lane
          # naming it must allow it; a deny fails the entry either way.
          policy_status=0
          policy_eval_attr_list=()
          policy_eval_decide lane.verified "$model" || policy_status=$?
          if [ "$policy_status" -ne 0 ]; then
            row MI "$where" FAIL "id $model is not verified by $model_ids_policy_rel rule $policy_eval_rule; add a lane.verified record for it, or use null plus a TODO"
            hits=$((hits + 1))
          else
            policy_status=0
            policy_eval_attr_list=("lane=$lane")
            policy_eval_decide lane.use "$model" || policy_status=$?
            if [ "$policy_status" -ne 0 ]; then
              row MI "$where" FAIL "id $model is not allowed in lane $lane by $model_ids_policy_rel rule $policy_eval_rule; move the entry to a lane the id may run in, or use null plus a TODO"
              hits=$((hits + 1))
            fi
          fi
        fi
        ;;
    esac
  done <<EOF_ENTRIES
$entries
EOF_ENTRIES

  if [ -n "$model_line_file" ]; then
    if [ ! -f "$model_line_file" ]; then
      printf 'dev-loop-gate: model-ids: model-line file not found: %s\n' "$model_line_file" >&2
      exit 2
    fi
    expected_id=""
    if [ -n "$recorded_id_file" ]; then
      if [ ! -f "$recorded_id_file" ]; then
        printf 'dev-loop-gate: model-ids: recorded-id file not found: %s\n' "$recorded_id_file" >&2
        exit 2
      fi
      if ! expected_id="$(model_ids_first_id "$recorded_id_file")"; then
        printf 'dev-loop-gate: model-ids: recorded-id file has no id line: %s\n' "$recorded_id_file" >&2
        exit 2
      fi
    fi
    model_lines="$(model_ids_model_lines "$model_line_file")"
    model_line_seen=0
    while IFS= read -r mline; do
      [ -n "$mline" ] || continue
      model_line_seen=$((model_line_seen + 1))
      if [ -n "$expected_id" ]; then
        if ! model_ids_has_token "$mline" "$expected_id"; then
          row MI "Model line" FAIL "Model line does not name the recorded id $expected_id; copy that id exactly, letter case included"
          hits=$((hits + 1))
          model_line_failed=1
        fi
      elif ! model_ids_configured_matches "$mline" "$entries"; then
        row MI "Model line" FAIL "Model line matches no configured model id; copy one from $model_ids_config_rel exactly, letter case included"
        hits=$((hits + 1))
        model_line_failed=1
      fi
    done <<EOF_MODEL_LINES
$model_lines
EOF_MODEL_LINES
    if [ "$model_line_seen" -eq 0 ]; then
      if [ -n "$expected_id" ]; then
        row MI "Model line" FAIL "no Model line found; add a Model line naming $expected_id"
      else
        row MI "Model line" FAIL "no Model line found; add a Model line naming a configured model id"
      fi
      hits=$((hits + 1))
      model_line_failed=1
    fi
  fi

  if [ "$hits" -gt 0 ]; then
    state=FAIL
  else
    state=PASS
  fi
  row MI model-ids "$state" "$checked entries, $hits hits"

  if [ "$model_line_failed" = 1 ]; then
    return 1
  fi
  if [ "$hits" -gt 0 ] && [ "$strict" = 1 ]; then
    return 1
  fi
  return 0
}
