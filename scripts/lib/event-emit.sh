#!/usr/bin/env bash
# Shared event emitter helper sourced by launchers and gates.
# Defines one function: event_emit KIND [event-record append flags...].
# Off by default unless EVENT_STREAM_EMIT=1. Bash 3.2 compatible.
# shellcheck shell=bash

_event_emit_record=""
if [ -n "${BASH_SOURCE[0]:-}" ]; then
  _event_emit_self="${BASH_SOURCE[0]}"
  _event_emit_hops=0
  while [ -L "$_event_emit_self" ] && [ "$_event_emit_hops" -lt 40 ]; do
    _event_emit_hops=$((_event_emit_hops + 1))
    _event_emit_target="$(readlink "$_event_emit_self" 2>/dev/null || true)"
    [ -n "$_event_emit_target" ] || break
    case "$_event_emit_target" in
      /*) _event_emit_self="$_event_emit_target" ;;
      *) _event_emit_self="$(dirname -- "$_event_emit_self" 2>/dev/null || printf '.')/$_event_emit_target" ;;
    esac
  done
  if _event_emit_dir="$(CDPATH="" cd -- "$(dirname -- "$_event_emit_self" 2>/dev/null)/.." 2>/dev/null && pwd -P)"; then
    _event_emit_record="$_event_emit_dir/event-record.sh"
  fi
  unset _event_emit_self _event_emit_hops _event_emit_target _event_emit_dir
fi

# event_emit KIND [event-record append flags...]
# Emits one v1 event through scripts/event-record.sh append when
# EVENT_STREAM_EMIT=1. Never fails or blocks the caller and never prints to
# stdout; at most one warning line goes to stderr.
event_emit() {
  [ "${EVENT_STREAM_EMIT:-}" = "1" ] || return 0

  if [ "$#" -lt 1 ] || [ -z "${1:-}" ]; then
    printf 'event-emit: warning: missing event kind\n' >&2
    return 0
  fi
  local kind="$1"
  shift

  if [ -z "${_event_emit_record:-}" ] || [ ! -f "$_event_emit_record" ]; then
    printf 'event-emit: warning: event-record.sh not found\n' >&2
    return 0
  fi

  local raw_host="" host=""
  if command -v hostname >/dev/null 2>&1; then
    raw_host="$(hostname -s 2>/dev/null || hostname 2>/dev/null || true)"
  fi
  if [ -z "$raw_host" ] && command -v uname >/dev/null 2>&1; then
    raw_host="$(uname -n 2>/dev/null || true)"
  fi
  raw_host="${raw_host%%.*}"
  host="$(printf '%s' "$raw_host" | LC_ALL=C tr -cd 'A-Za-z0-9._:/-' || true)"
  host="${host:0:128}"
  if [ -z "$host" ]; then
    host="unknown"
  fi

  local err_out="" rc=0
  if [ "$#" -gt 0 ]; then
    err_out="$("/bin/bash" "$_event_emit_record" append --kind "$kind" --host "$host" "$@" 2>&1 >/dev/null)" || rc=$?
  else
    err_out="$("/bin/bash" "$_event_emit_record" append --kind "$kind" --host "$host" 2>&1 >/dev/null)" || rc=$?
  fi

  if [ -n "$err_out" ]; then
    err_out="${err_out%%$'\n'*}"
    printf '%s\n' "$err_out" >&2
  elif [ "$rc" -ne 0 ]; then
    printf 'event-emit: warning: event-record exited %s\n' "$rc" >&2
  fi
  return 0
}
