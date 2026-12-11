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
# The lock is a symlink under agy_session_lock_dir whose target is the launcher
# PID, so it is created atomically with its content and a competing launcher
# never reads a half-written lock. A lock whose PID is no longer alive is stale
# and is replaced, under a short-lived mutex directory so that racing launchers
# cannot both take it. Liveness is kill -0 only. Compatible with macOS bash 3.2
# and Linux bash 5.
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
      --continue | --continue=* | -c | --conversation | --conversation=*)
        agy_session_die "$arg is not allowed: --continue and resuming a conversation are refused; every agy run starts a fresh --new-project session"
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
# already holds the tree. The check-and-take runs under a short-lived mutex
# directory, so two launchers racing for a free or stale lock cannot both win.
agy_session_acquire() {
  local tree="$1"
  local key lock mutex holder tries status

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
  mutex="$lock.mutex"

  tries=0
  until mkdir -- "$mutex" 2>/dev/null; do
    tries=$((tries + 1))
    if [ "$tries" -ge 100 ]; then
      # A launcher that died inside the mutex leaves it behind; break one
      # that is over a minute old and try again.
      if [ -n "$(find "$mutex" -maxdepth 0 -mmin +1 2>/dev/null)" ]; then
        rmdir -- "$mutex" 2>/dev/null || true
        tries=0
        continue
      fi
      agy_session_die "could not take the lock mutex for working tree $tree: $mutex"
      return 1
    fi
    sleep 0.1
  done

  status=0
  if ! ln -s "$$" "$lock" 2>/dev/null; then
    holder="$(readlink "$lock" 2>/dev/null || true)"
    case "$holder" in
      '' | *[!0-9]*) holder="" ;;
    esac
    if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then
      agy_session_die "working tree $tree already has a live agy session (launcher PID $holder); one session per working tree"
      status=1
    else
      # Stale lock: the launcher that held it is gone.
      rm -f -- "$lock"
      ln -s "$$" "$lock" 2>/dev/null || status=1
      if [ "$status" != 0 ]; then
        agy_session_die "working tree $tree already has a live agy session; one session per working tree"
      fi
    fi
  fi
  rmdir -- "$mutex" 2>/dev/null || true
  if [ "$status" = 0 ]; then
    agy_session_lock_path="$lock"
  fi
  return "$status"
}

agy_session_release() {
  if [ -n "$agy_session_lock_path" ]; then
    rm -f -- "$agy_session_lock_path"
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
