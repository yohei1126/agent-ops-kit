#!/usr/bin/env bash
# Walk one configured lane in order and select the first entry whose adapter
# probe answers. Source after agent-config.sh. This library holds no lane order
# or adapter policy: both the entries and the probe implementations come from
# the caller.
# shellcheck shell=bash

# lane_probe_select <lane> <caller> <requested-agent> <adapters-root>
# Sets lane_probe_agent, lane_probe_index (zero based), and lane_probe_state
# (pass or handoff). Returns 1 when no candidate can start. Every failed probe
# is reported with its one-based lane index, agent, model, and sanitized reason.
# shellcheck disable=SC2034,SC2154 # results and the hand-off constant belong to the sourcing caller
lane_probe_select() {
  local lane="$1"
  local caller="$2"
  local requested="$3"
  local adapters_root="$4"
  local count index name who provisioned mode adapter model
  local probe_cmd probe_status probe_stderr reason

  lane_probe_agent=""
  lane_probe_index=""
  lane_probe_state=""
  count="$(agent_config_lane_entry_count "$lane")"
  index=0

  while [ "$index" -lt "$count" ]; do
    name="$(agent_config_lane_entry_field "$lane" "$index" agent)"
    if [ -n "$requested" ] && [ "$name" != "$requested" ]; then
      index=$((index + 1))
      continue
    fi

    who="$(agent_config_agent_field "$name" who_can_launch)"
    provisioned="$(agent_config_agent_field "$name" provisioned)"
    mode="$(agent_config_lane_entry_field "$lane" "$index" mode)"

    # Keep the static eligibility decision identical to agent_config_select.
    reason=""
    if [ "$who" = "maintainer" ] && [ "$caller" != "maintainer" ] &&
      [ "$mode" != "$agent_config_handoff_mode" ]; then
      reason="who_can_launch"
    elif [ "$provisioned" != "true" ]; then
      reason="not-provisioned"
    fi
    if [ -n "$reason" ]; then
      index=$((index + 1))
      continue
    fi

    if [ "$mode" = "$agent_config_handoff_mode" ]; then
      if [ "$caller" = "bot" ]; then
        index=$((index + 1))
        continue
      fi
      lane_probe_agent="$name"
      lane_probe_index="$index"
      lane_probe_state="handoff"
      return 0
    fi

    adapter="$(agent_config_agent_field "$name" adapter)"
    model="$(agent_config_lane_entry_field "$lane" "$index" model)"
    probe_cmd="$adapters_root/$adapter/probe"
    probe_status=0
    probe_stderr=""

    if [ -z "$model" ] || [ ! -f "$probe_cmd" ] || [ ! -x "$probe_cmd" ]; then
      probe_status=1
      reason="no-probe"
    else
      # Probe stdout is not part of the interface. Capture stderr so an adapter
      # cannot accidentally print provider output or credentials through us.
      probe_stderr="$("$probe_cmd" --model "$model" 2>&1 >/dev/null)" || probe_status=$?
      reason="$probe_stderr"
    fi

    if [ "$probe_status" -eq 0 ]; then
      lane_probe_agent="$name"
      lane_probe_index="$index"
      lane_probe_state="pass"
      return 0
    fi

    case "$reason" in
      empty | truncated | quota | credit | auth | timeout | provider-error | no-probe) ;;
      *) reason="provider-error" ;;
    esac
    printf 'agent-launch: lane %s entry %s (agent %s, model %s) probe: %s\n' \
      "$lane" "$((index + 1))" "$name" "${model:-null}" "$reason" >&2
    index=$((index + 1))
  done

  return 1
}
