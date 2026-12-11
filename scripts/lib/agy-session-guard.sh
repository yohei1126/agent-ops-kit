#!/usr/bin/env bash
# agy session guard. Sourced by every launcher that starts the agy CLI.
#
# Enforced here, in code, for each launch through scripts/lib/launch-run.sh:
#   - every agy command line carries --new-project (a fresh session per run);
#   - --continue and -c are refused, wherever they appear;
#   - one live session per working tree: a second launch against a tree that
#     already holds a live lock is refused and names that tree.
#
# Sourcing this file defines launch_run_check_args, the hook that
# launch_run_start_and_wait calls with the final argument list before every
# attempt, so a launcher cannot skip the argument check. A launcher takes the
# per-tree lock by starting through agy_session_run instead of launch_run_run.
#
# The lock is a directory under agy_session_lock_dir holding the launcher PID.
# A lock whose PID is no longer alive is stale and is replaced. Liveness is
# kill -0 only. Compatible with macOS bash 3.2 and Linux bash 5.
# shellcheck shell=bash

# Set by the launcher before agy_session_run. Keep it outside the write root
# that agy gets.
agy_session_lock_dir="${agy_session_lock_dir:-}"
agy_session_lock_path=""

agy_session_die() {
  printf 'agy-session-guard: %s\n' "$1" >&2
}

# agy_session_check_args <argument>...
# Returns 1 with a clear error when --continue or -c is present, or when
# --new-project is missing.
agy_session_check_args() {
  local arg
  local seen_new=0
  for arg in "$@"; do
    case "$arg" in
      --continue | --continue=* | -c)
        agy_session_die "--continue is not allowed: every agy run starts a fresh --new-project session"
        return 1
        ;;
      --new-project)
        seen_new=1
        ;;
    esac
  done
  if [ "$seen_new" != 1 ]; then
    agy_session_die "the agy command line is missing --new-project: every run must start a fresh session"
    return 1
  fi
  return 0
}

# Hook called by scripts/lib/launch-run.sh before each start.
launch_run_check_args() {
  agy_session_check_args "$@"
}

# agy_session_acquire <working-tree>
# Takes the per-tree lock for this launcher. Returns 1 when a live session
# already holds the tree.
agy_session_acquire() {
  local tree="$1"
  local key lock holder

  if [ -z "$tree" ] || [ -z "$agy_session_lock_dir" ]; then
    agy_session_die "internal error: no working tree or lock directory"
    return 1
  fi
  if [ -L "$agy_session_lock_dir" ]; then
    agy_session_die "refusing symlinked lock directory: $agy_session_lock_dir"
    return 1
  fi
  mkdir -p -- "$agy_session_lock_dir" || return 1

  # One lock name per path, built in bash alone: "_" and "/" get distinct
  # escapes, and any other unsafe character becomes "_x".
  key="${tree//_/_u}"
  key="${key//\//_s}"
  key="${key//[!A-Za-z0-9._-]/_x}"
  lock="$agy_session_lock_dir/$key"

  if ! mkdir -- "$lock" 2>/dev/null; then
    holder="$(tr -d '[:space:]' <"$lock/pid" 2>/dev/null || true)"
    case "$holder" in
      '' | *[!0-9]*) holder="" ;;
    esac
    if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then
      agy_session_die "working tree $tree already has a live agy session (launcher PID $holder); one session per working tree"
      return 1
    fi
    # Stale lock: the launcher that held it is gone.
    rm -rf -- "$lock"
    if ! mkdir -- "$lock" 2>/dev/null; then
      agy_session_die "working tree $tree already has a live agy session; one session per working tree"
      return 1
    fi
  fi
  printf '%s\n' "$$" >"$lock/pid"
  printf '%s\n' "$tree" >"$lock/tree"
  agy_session_lock_path="$lock"
  return 0
}

agy_session_release() {
  if [ -n "$agy_session_lock_path" ]; then
    rm -rf -- "$agy_session_lock_path"
    agy_session_lock_path=""
  fi
  return 0
}

# agy_session_run <working-tree>
# launch_run_run under the per-tree lock. Returns launch_run_run's status, or
# 1 when the tree is already held.
agy_session_run() {
  local status=0
  agy_session_acquire "$1" || return 1
  launch_run_run || status=$?
  agy_session_release
  return "$status"
}
