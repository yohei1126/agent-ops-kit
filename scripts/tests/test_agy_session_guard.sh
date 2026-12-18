#!/usr/bin/env bash
# Tests for scripts/lib/agy-session-guard.sh and the agy launchers that use it:
# every run is a fresh --new-project session, --continue and -c are refused,
# and a working tree that already has a live session refuses a second launch.
# A stub agy on PATH records its argv; no real agy runs, no network, no docker.
# Compatible with macOS bash 3.2 and Linux bash 5.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd -P)"
adapter="$repo_root/scripts/agents/agy/run"
guard="$repo_root/scripts/lib/agy-session-guard.sh"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/agy-session-guard-test.XXXXXX")"
work_tmp="$(cd "$work_tmp" && pwd -P)"
bg_pids=""
cleanup() {
  for p in $bg_pids; do
    kill "$p" 2>/dev/null || true
  done
  rm -rf "$work_tmp"
}
trap cleanup EXIT
export TMPDIR=/tmp

ok() { pass=$((pass + 1)); printf 'PASS %s\n' "$1"; }
bad() { fail=$((fail + 1)); printf 'FAIL %s: %s\n' "$1" "$2"; }
check() { # check <name> <command...>
  local name="$1"
  shift
  if "$@"; then ok "$name"; else bad "$name" "condition failed: $*"; fi
}
has() { grep -q -F -- "$2" "$1" 2>/dev/null; }
lacks() { ! grep -q -F -- "$2" "$1" 2>/dev/null; }
# expect_code <name> <expected> <actual>: two different values, never one twice.
expect_code() {
  if [ "$3" -eq "$2" ]; then ok "$1"; else bad "$1" "expected exit $2, got $3"; fi
}

fake_bin="$work_tmp/bin"
mkdir -p "$fake_bin"
cat >"$fake_bin/agy" <<'SH'
#!/usr/bin/env bash
set -u
{
  printf 'RUN\n'
  for a in "$@"; do printf '%s\n' "$a"; done
} >>"$FAKE_AGY_LOG"
hold="${FAKE_AGY_HOLD:-}"
if [ -n "$hold" ] && [ -e "$hold" ]; then
  : >"$hold.started"
  n=0
  while [ -e "$hold" ] && [ "$n" -lt 300 ]; do
    sleep 0.1
    n=$((n + 1))
  done
fi
printf 'agy output\n'
SH
chmod +x "$fake_bin/agy"

test_home="$work_tmp/home"
mkdir -p "$test_home/agy-work/repo" "$test_home/agy-work/other-repo" "$test_home/agy-inbox"
printf 'readme\n' >"$test_home/agy-work/repo/README.md"
printf 'Update the docs.\n' >"$test_home/agy-inbox/brief.txt"
brief="$test_home/agy-inbox/brief.txt"
log="$work_tmp/agy.log"
tree_repo="$(cd "$test_home/agy-work/repo" && pwd -P)"

err=""
status=0
run_adapter() { # run_adapter <adapter args...>
  : >"$work_tmp/err"
  HOME="$test_home" PATH="$fake_bin:$PATH" FAKE_AGY_LOG="$log" /bin/bash "$adapter" "$@" >/dev/null 2>"$work_tmp/err"
  status=$?
  err="$(cat "$work_tmp/err")"
}
agy_runs() { grep -c '^RUN$' "$log" 2>/dev/null || true; }

printf '== argument check ==\n'
# shellcheck source-path=SCRIPTDIR
# shellcheck source=../lib/agy-session-guard.sh
. "$guard"
check "fresh session args pass" agy_session_check_args --new-project -p x
check "--continue is refused" bash -c ". '$guard'; ! agy_session_check_args --new-project --continue" 2>/dev/null
check "--conversation is refused" bash -c ". '$guard'; ! agy_session_check_args --new-project --conversation abc" 2>/dev/null
check "-c is refused" bash -c ". '$guard'; ! agy_session_check_args --new-project -c" 2>/dev/null
check "--continue=value is refused" bash -c ". '$guard'; ! agy_session_check_args --new-project --continue=1" 2>/dev/null
check "a missing --new-project is refused" bash -c ". '$guard'; ! agy_session_check_args -p x" 2>/dev/null
msg="$(agy_session_check_args --new-project --continue 2>&1 || true)"
case "$msg" in
  *"--continue is not allowed"*) ok "the --continue error says so" ;;
  *) bad "the --continue error says so" "got: $msg" ;;
esac

printf '== the shared launch helper calls the hook ==\n'
hook_log="$work_tmp/hook-agy.log"
cat >"$work_tmp/hook.sh" <<'SH'
#!/usr/bin/env bash
set -u
. "$1/scripts/lib/launch-run.sh"
. "$1/scripts/lib/agy-session-guard.sh"
launch_run_tag="hook-test"
launch_run_stdout_log="$2/out.log"
launch_run_stderr_log="$2/err.log"
launch_run_pid_file="$2/pid"
launch_run_binary="agy"
launch_run_child_tag="hook-child"
launch_run_env_prefix="HOOKTEST"
launch_run_brief_used=""
case "$3" in
  good) hook_args=(--new-project -p x) ;;
  continue) hook_args=(--new-project --continue -p x) ;;
  short) hook_args=(--new-project -c) ;;
  no-new-project) hook_args=(-p x) ;;
esac
launch_run_prepare_args() { launch_run_args=("${hook_args[@]+"${hook_args[@]}"}"); }
launch_run_start_and_wait
SH
for variant in good continue short no-new-project; do
  mkdir -p "$work_tmp/hook-$variant"
  : >"$hook_log"
  PATH="$fake_bin:$PATH" FAKE_AGY_LOG="$hook_log" HOOKTEST_STALL_SECONDS=0 \
    /bin/bash "$work_tmp/hook.sh" "$repo_root" "$work_tmp/hook-$variant" "$variant" >/dev/null 2>&1
  hook_status=$?
  case "$variant" in
    good)
      expect_code "hook lets a fresh session start" 0 "$hook_status"
      ;;
    *)
      check "hook: $variant is refused" [ "$hook_status" -ne 0 ]
      check "hook: $variant starts no agy" [ "$(grep -c '^RUN$' "$hook_log")" = 0 ]
      ;;
  esac
done

printf '== adapter: fresh session and no --continue ==\n'
: >"$log"
run_adapter --mode docs --model test-model -- repo "$brief" stem-a
expect_code "docs launch exits 0" 0 "$status"
check "agy started once" [ "$(agy_runs)" = 1 ]
check "agy gets --new-project" grep -qx -- "--new-project" "$log"
check "agy never gets --continue" lacks "$log" "--continue"

: >"$log"
run_adapter --mode docs --model test-model --continue -- repo "$brief" stem-b
expect_code "--continue before the separator exits 2" 2 "$status"
case "$err" in
  *"--continue"*"not allowed"*) ok "--continue error says it is not allowed" ;;
  *) bad "--continue error says it is not allowed" "got: $err" ;;
esac
check "--continue starts no agy" [ "$(agy_runs)" = 0 ]

for flag in -c --continue --conversation; do
  : >"$log"
  run_adapter --mode docs --model test-model -- repo "$brief" "$flag"
  expect_code "$flag after the separator exits 2" 2 "$status"
  check "$flag after the separator starts no agy" [ "$(agy_runs)" = 0 ]
done

: >"$log"
run_adapter --mode review --model test-model -c -- run-1 "$test_home/agy-work/repo" "$brief"
expect_code "review -c exits 2" 2 "$status"
check "review -c starts no agy" [ "$(agy_runs)" = 0 ]

: >"$log"
run_adapter --mode review --model test-model -- run-2 "$test_home/agy-work/repo" "$brief"
expect_code "review launch exits 0" 0 "$status"
check "review agy gets --new-project" grep -qx -- "--new-project" "$log"

printf '== adapter: one session per working tree ==\n'
: >"$log"
hold="$work_tmp/hold"
: >"$hold"
(
  HOME="$test_home" PATH="$fake_bin:$PATH" FAKE_AGY_LOG="$log" FAKE_AGY_HOLD="$hold" \
    /bin/bash "$adapter" --mode docs --model test-model -- repo "$brief" stem-held >/dev/null 2>&1
) &
first_pid=$!
bg_pids="$bg_pids $first_pid"
waited=0
while [ ! -e "$hold.started" ] && [ "$waited" -lt 100 ]; do
  sleep 0.1
  waited=$((waited + 1))
done
check "the first session is live" [ -e "$hold.started" ]

run_adapter --mode docs --model test-model -- repo "$brief" stem-second
check "a second launch on the same tree is refused" [ "$status" -ne 0 ]
case "$err" in
  *"$tree_repo"*"live agy session"*) ok "the refusal names the working tree" ;;
  *) bad "the refusal names the working tree" "got: $err" ;;
esac
check "the refused launch started no agy" [ "$(agy_runs)" = 1 ]

run_adapter --mode review --model test-model -- run-held "$test_home/agy-work/repo" "$brief"
check "a review on the held tree is refused" [ "$status" -ne 0 ]
case "$err" in
  *"$tree_repo"*"live agy session"*) ok "the review refusal names the working tree" ;;
  *) bad "the review refusal names the working tree" "got: $err" ;;
esac
check "the refused review started no agy" [ "$(agy_runs)" = 1 ]

run_adapter --mode docs --model test-model -- other-repo "$brief" stem-other
expect_code "a different working tree is not blocked" 0 "$status"

rm -f "$hold"
wait "$first_pid"
first_status=$?
expect_code "the first session finishes" 0 "$first_status"
run_adapter --mode docs --model test-model -- repo "$brief" stem-third
expect_code "the tree is free again after the session ends" 0 "$status"

printf '== stale locks are replaced ==\n'
lock_dir="$work_tmp/locks"
mkdir -p "$lock_dir"
sleep 0 &
dead_pid=$!
wait "$dead_pid"
stale_key="$(printf '%s' "/tmp/stale-tree" | sed -e 's#_#_u#g' -e 's#/#_s#g')"
ln -s "$dead_pid" "$lock_dir/$stale_key"
# Read by agy_session_acquire in the sourced guard.
# shellcheck disable=SC2034
agy_session_lock_dir="$lock_dir"
check "a lock held by a dead PID is replaced" agy_session_acquire /tmp/stale-tree
check "the new lock records this launcher" [ "$(readlink "$lock_dir/$stale_key")" = "$$" ]
check "a live lock refuses a second acquire" bash -c ". '$guard'; agy_session_lock_dir='$lock_dir'; ! agy_session_acquire /tmp/stale-tree" 2>/dev/null
agy_session_release
check "release removes the lock" [ ! -L "$lock_dir/$stale_key" ]

printf '== racing launchers: exactly one wins the tree ==\n'
race_dir="$work_tmp/race-locks"
for round in fresh stale; do
  rm -rf "$race_dir"
  mkdir -p "$race_dir"
  : >"$work_tmp/winners"
  if [ "$round" = stale ]; then
    ln -s "$dead_pid" "$race_dir/_stmp_srace-tree"
  fi
  race_pids=""
  # shellcheck disable=SC2034
  for n in 1 2 3 4 5 6 7 8; do
    /bin/bash -c '. "$1"; agy_session_lock_dir="$2"; if agy_session_acquire /tmp/race-tree 2>/dev/null; then echo won >>"$3"; sleep 3; fi' \
      _ "$guard" "$race_dir" "$work_tmp/winners" &
    race_pids="$race_pids $!"
  done
  for p in $race_pids; do
    wait "$p"
  done
  check "$round lock: exactly one racing launcher wins" [ "$(wc -l <"$work_tmp/winners" | tr -d ' ')" = 1 ]
done

printf '== every launcher goes through the guard ==\n'
for f in "$repo_root/scripts/agents/agy/run" "$repo_root/scripts/agy-label-launch.sh"; do
  name="${f#"$repo_root"/}"
  check "$name starts through agy_session_run" grep -q -F "agy_session_run " "$f"
  check "$name never calls launch_run_run directly" [ "$(grep -c -E '(^|[^_a-z])launch_run_run( |$)' "$f")" = 0 ]
  check "$name sources the guard" grep -q -F "agy-session-guard.sh" "$f"
done

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
