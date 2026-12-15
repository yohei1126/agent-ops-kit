#!/usr/bin/env bash
# Tests for the child-env gate check (curl -q on credential-carrying requests)
# and for secret-stripped child agent environments in scripts/lib/launch-run.sh.
# Local temp git repos and a stub agent binary only, no network.
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
gate="$repo_root/scripts/dev-loop-gate.sh"
launch_lib="$repo_root/scripts/lib/launch-run.sh"

pass=0
fail=0
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/test_child_env.XXXXXX")"
trap 'rm -rf "$work_tmp"' EXIT

out=""
err=""
status=0

ok() {
  pass=$((pass + 1))
  printf 'PASS %s\n' "$1"
}

bad() {
  fail=$((fail + 1))
  printf 'FAIL %s: %s\n' "$1" "$2"
}

expect_status() {
  if [ "$status" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "expected exit $2, got $status; stderr: $err"
  fi
}

expect_out() {
  case "$out" in
    *"$2"*) ok "$1" ;;
    *) bad "$1" "output missing: $2" ;;
  esac
}

# expect_var <name> <label> <state>: the child env dump has (present) or lacks
# (absent) a line that starts with NAME=. Line-anchored so a value that quotes
# a name cannot match.
expect_var() {
  local present=0
  if printf '%s\n' "$out" | grep -q "^$1="; then
    present=1
  fi
  if [ "$3" = present ] && [ "$present" -eq 1 ]; then
    ok "$2"
  elif [ "$3" = absent ] && [ "$present" -eq 0 ]; then
    ok "$2"
  else
    bad "$2" "variable $1 expected $3"
  fi
}

expect_no_out() {
  case "$out" in
    *"$2"*) bad "$1" "output has unexpected: $2" ;;
    *) ok "$1" ;;
  esac
}

# The word is assembled so this file never holds a credential-carrying call
# that the gate would flag in its own source.
c=cu
c="${c}rl"

make_repo() {
  local d
  d="$(mktemp -d "$work_tmp/repo.XXXXXX")"
  git -C "$d" init -q
  printf '%s\n' "$d"
}

# add_script <repo> <path> <body>
add_script() {
  mkdir -p "$(dirname "$1/$2")"
  printf '#!/usr/bin/env bash\n%s\n' "$3" > "$1/$2"
  git -C "$1" add "$2"
}

run_check() {
  local r="$1"
  shift
  out="$(cd "$r" && bash "$gate" --repo "$r" --check child-env "$@" 2>"$work_tmp/stderr")"
  status=$?
  err="$(cat "$work_tmp/stderr")"
}

printf '== curl -q check ==\n'

r="$(make_repo)"
add_script "$r" a.sh "$c -sS -H \"Authorization: Bearer \$GH_TOKEN\" https://example.invalid/x"
run_check "$r" --strict
expect_status "1: auth header without -q fails under --strict" 1
expect_out "1: row names the file and line" "a.sh:2"
expect_out "1: row says -q" "without -q"
run_check "$r"
expect_status "1: without --strict the exit is 0" 0
expect_out "1: without --strict the row is still FAIL" "FAIL"

r="$(make_repo)"
add_script "$r" a.sh "$c -q -sS -H \"Authorization: Bearer \$GH_TOKEN\" https://example.invalid/x"
run_check "$r" --strict
expect_status "2: -q first passes" 0
expect_out "2: summary PASS" "PASS"

r="$(make_repo)"
add_script "$r" a.sh "$c --disable -sS -H \"x-goog-api-key: \$KEY_VALUE\" https://example.invalid/x"
run_check "$r" --strict
expect_status "3: --disable first passes" 0

r="$(make_repo)"
add_script "$r" a.sh "$c -sS -q -H \"Authorization: token \$T\" https://example.invalid/x"
run_check "$r" --strict
expect_status "4: -q that is not first still fails" 1

r="$(make_repo)"
add_script "$r" a.sh "x=1
code=\"\$($c -sS -o /dev/null \\
  --max-time 5 \\
  -H \"x-goog-api-key: \$GEMINI_API_KEY\" \\
  https://example.invalid/x)\""
run_check "$r" --strict
expect_status "5: header on a continuation line fails" 1
expect_out "5: row points at the first line of the call" "a.sh:3"

r="$(make_repo)"
add_script "$r" a.sh "$c -sS -K \"\$cfg\" https://example.invalid/x"
run_check "$r" --strict
expect_status "6: curl config file without -q fails" 1
add_script "$r" a.sh "$c -q -sS -K \"\$cfg\" https://example.invalid/x"
run_check "$r" --strict
expect_status "6: curl config file with -q passes" 0

r="$(make_repo)"
add_script "$r" a.sh "$c -sS --max-time 5 https://example.invalid/x
if ! command -v $c >/dev/null 2>&1; then echo \"$c is required\"; fi
# $c -H 'Authorization: Bearer x' in a comment"
run_check "$r" --strict
expect_status "7: no credential, a comment, and a presence test pass" 0

r="$(make_repo)"
mkdir -p "$r/bin"
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\n%s -sS -u "$USER:$PASSWORD" https://example.invalid/x\n' "$c" > "$r/bin/tool"
printf '%s -H "Authorization: Bearer x" https://example.invalid/x\n' "$c" > "$r/notes.txt"
git -C "$r" add bin/tool notes.txt
run_check "$r" --strict
expect_status "8: shebang script without extension is scanned" 1
expect_out "8: row names the extensionless script" "bin/tool:2"
expect_no_out "8: a plain text file is not scanned" "notes.txt"

printf '== this repo ==\n'
out="$(cd "$repo_root" && bash "$gate" --strict --check child-env 2>"$work_tmp/stderr")"
status=$?
err="$(cat "$work_tmp/stderr")"
expect_status "9: tracked scripts pass the check" 0
expect_out "9: summary PASS" "PASS"

printf '== secret-stripped child environment ==\n'

stub="$work_tmp/stub-agent"
cat > "$stub" <<'SH'
#!/usr/bin/env bash
env > "$CHILD_ENV_DUMP"
SH
chmod +x "$stub"

# Runs the real launch helper in a subshell with secrets exported, then reads
# the environment the stub child saw. $1 = extra setup for the case.
child_env_run() {
  local dump="$work_tmp/child-env.dump"
  : > "$dump"
  (
    cd "$work_tmp" || exit 9
    export CHILD_ENV_DUMP="$dump"
    export GH_TOKEN=gh-secret-111 GITHUB_TOKEN=gh-secret-222
    export GH_TOKEN_OTHER=gh-secret-333 GEMINI_API_KEY=key-secret-444
    export SERVICE_API_KEY=key-secret-555 DB_PASSWORD=pw-secret-666
    export CUSTOM_CREDENTIAL=listed-secret-777 PLAIN_SETTING=visible-888
    export LAUNCH_TEST_STALL_SECONDS=0
    eval "$1"
    # shellcheck source=scripts/lib/launch-run.sh
    . "$launch_lib"
    launch_run_tag="child env test"
    launch_run_binary="$stub"
    launch_run_env_prefix=LAUNCH_TEST
    launch_run_child_tag="child env test"
    launch_run_stdout_log="$work_tmp/child.out"
    launch_run_stderr_log="$work_tmp/child.err"
    launch_run_pid_file="$work_tmp/child.pid"
    launch_run_prepare_args() { launch_run_args=(); return 0; }
    launch_run_start_and_wait
  ) >"$work_tmp/run.out" 2>"$work_tmp/run.err"
  status=$?
  out="$(cat "$dump")"
  err="$(cat "$work_tmp/run.err" "$work_tmp/child.err" 2>/dev/null)"
  # An empty dump means the child never ran, which would make every
  # "absent" assertion pass for the wrong reason.
  if [ ! -s "$dump" ]; then
    bad "child environment dump is empty" "child stderr: $err"
  fi
}

child_env_run ':'
expect_status "10: the launch helper ran the child" 0
expect_var PATH "10: the child ran and kept PATH" present
expect_var PLAIN_SETTING "10: a plain setting is kept" present
expect_var GH_TOKEN "10: GH_TOKEN is stripped" absent
expect_var GITHUB_TOKEN "10: GITHUB_TOKEN is stripped" absent
expect_var GH_TOKEN_OTHER "10: a GH_TOKEN_* name is stripped" absent
expect_var GEMINI_API_KEY "10: an API key name is stripped" absent
expect_var SERVICE_API_KEY "10: a SERVICE_API_KEY name is stripped" absent
expect_var DB_PASSWORD "10: a password name is stripped" absent
expect_var CUSTOM_CREDENTIAL "10: an unlisted name is kept" present
expect_no_out "10: no pattern-matched value reaches the child" "gh-secret"
expect_no_out "10: no API key value reaches the child" "key-secret"
expect_no_out "10: no password value reaches the child" "pw-secret"

child_env_run 'export AGENT_CHILD_ENV_STRIP="CUSTOM_CREDENTIAL"'
expect_var CUSTOM_CREDENTIAL "11: a configured name is stripped" absent
expect_var PLAIN_SETTING "11: a plain setting is still kept" present

child_env_run 'export AGENT_CHILD_ENV_KEEP="GEMINI_API_KEY"'
expect_var GEMINI_API_KEY "12: a kept name reaches the child" present
expect_var GH_TOKEN "12: other secrets are still stripped" absent

printf '\nPassed: %s Failed: %s\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
