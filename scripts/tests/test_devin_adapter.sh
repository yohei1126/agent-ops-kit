#!/usr/bin/env bash
# Tests for scripts/agents/devin/run with stub binaries only. No test starts
# the real devin CLI or touches the network. Bash 3.2 compatible.
# shellcheck disable=SC2016 # awk programs, trap strings, and sed expressions
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
adapter="$repo_root/scripts/agents/devin/run"

pass=0
fail=0
work_tmp="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/test_devin_adapter.XXXXXX")" && pwd -P)"
trap 'rm -rf -- "$work_tmp"' EXIT

ok() {
  pass=$((pass + 1))
  printf 'PASS %s\n' "$1"
}

bad() {
  fail=$((fail + 1))
  printf 'FAIL %s: %s\n' "$1" "$2"
}

stub_bin="$work_tmp/bin"
ctl="$work_tmp/ctl"
mkdir -p "$stub_bin" "$ctl"
export PATH="$stub_bin:$PATH"

cat >"$stub_bin/devin" <<SH
#!/bin/sh
ctl="$ctl"
printf 'called\n' >"\$ctl/devin-called"
: >"\$ctl/devin-argv"
for a in "\$@"; do
  printf '%s\n' "\$a" >>"\$ctl/devin-argv"
done
env | sed 's/=.*//' | LC_ALL=C sort >"\$ctl/devin-env-names"
if [ -f "\$ctl/devin-exit" ]; then
  exit "\$(cat "\$ctl/devin-exit")"
fi
exit 0
SH
chmod +x "$stub_bin/devin"

cat >"$stub_bin/gh" <<SH
#!/bin/sh
ctl="$ctl"
printf '%s\n' "\$*" >>"\$ctl/gh-calls"
mode="unknown"
if [ -f "\$ctl/gh-mode" ]; then
  mode="\$(cat "\$ctl/gh-mode")"
fi
case "\$mode" in
  PUBLIC) printf 'PUBLIC\n' ;;
  PRIVATE) printf 'PRIVATE\n' ;;
  lowercase) printf 'public\n' ;;
  garbled) printf 'public maybe\n' ;;
  hang) exec sleep 30 ;;
  error) printf 'gh: auth error\n' >&2; exit 1 ;;
  *) printf 'gh: no answer\n' >&2; exit 1 ;;
esac
SH
chmod +x "$stub_bin/gh"

reset_ctl() {
  rm -f "$ctl/devin-called" "$ctl/devin-argv" "$ctl/devin-env-names" \
    "$ctl/devin-exit" "$ctl/gh-calls" "$ctl/gh-mode"
}

set_gh_mode() {
  printf '%s\n' "$1" >"$ctl/gh-mode"
}

out=""
err=""
status=0
killed=0

run_bounded() {
  local bound="$1"
  shift
  local bound_pid bound_waited
  killed=0
  status=0
  "$@" >"$work_tmp/out" 2>"$work_tmp/err" &
  bound_pid=$!
  bound_waited=0
  while kill -0 "$bound_pid" 2>/dev/null; do
    if [ "$bound_waited" -ge "$bound" ]; then
      kill "$bound_pid" 2>/dev/null || true
      killed=1
      break
    fi
    sleep 1
    bound_waited=$((bound_waited + 1))
  done
  wait "$bound_pid" 2>/dev/null || status=$?
  out="$(cat "$work_tmp/out" 2>/dev/null || true)"
  err="$(cat "$work_tmp/err" 2>/dev/null || true)"
}

run_adapter() {
  run_bounded 20 bash "$adapter" "$@"
}

run_mutated() {
  local mutated_file="$1"
  shift
  run_bounded 20 bash "$mutated_file" "$@"
}

join_lines() {
  awk 'NR > 1 { printf " " } { printf "%s", $0 }' "$1"
}

expect_status() {
  if [ "$status" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "expected exit $2, got $status; out: $out err: $err"
  fi
}

expect_text() {
  case "$2" in
    *"$3"*) ok "$1" ;;
    *) bad "$1" "missing: $3" ;;
  esac
}

expect_no_text() {
  case "$2" in
    *"$3"*) bad "$1" "unexpected: $3" ;;
    *) ok "$1" ;;
  esac
}

expect_eq() {
  if [ "$2" = "$3" ]; then
    ok "$1"
  else
    bad "$1" "expected: $2; got: $3"
  fi
}

expect_devin_started() {
  if [ -f "$ctl/devin-called" ]; then
    ok "$1"
  else
    bad "$1" "devin was not started"
  fi
}

expect_devin_not_started() {
  if [ -f "$ctl/devin-called" ]; then
    bad "$1" "devin was started"
  else
    ok "$1"
  fi
}

git_c() {
  git -c user.name=t -c user.email=t@example.invalid "$@"
}

make_repo() {
  local repo_name="$1"
  local repo_url="$2"
  local repo_dir="$work_tmp/$repo_name"
  mkdir -p "$repo_dir"
  git -C "$repo_dir" init -q
  git -C "$repo_dir" symbolic-ref HEAD refs/heads/main
  printf 'x\n' >"$repo_dir/README.md"
  git -C "$repo_dir" add .
  git_c -C "$repo_dir" commit -q -m init
  if [ -n "$repo_url" ]; then
    git -C "$repo_dir" remote add origin "$repo_url"
  fi
}

make_repo public-repo "https://github.com/example-org/public-repo.git"
pub_repo="$work_tmp/public-repo"
make_repo private-repo "https://github.com/example-org/private-repo.git"
priv_repo="$work_tmp/private-repo"
make_repo no-remote-repo ""
norepo="$work_tmp/no-remote-repo"
make_repo foreign-repo "https://git.example.invalid/example-org/public-repo.git"
foreign_repo="$work_tmp/foreign-repo"

printf '== help and usage ==\n'
reset_ctl
run_adapter --help
expect_status "help exits 0" 0
expect_text "help mentions local-only" "$out" "local-only"
expect_text "help mentions local mode" "$out" "local mode"
expect_text "help mentions cloud" "$out" "--cloud"
expect_text "help mentions handoff" "$out" "/handoff"
expect_text "help mentions overage" "$out" "overage"
expect_devin_not_started "help starts nothing"
run_adapter -h
expect_status "-h exits 0" 0
run_bounded 20 env DEVIN_VISIBILITY_TIMEOUT=abc bash "$adapter" --worktree "$pub_repo"
expect_status "non-digit visibility timeout exits 2" 2
run_bounded 20 env DEVIN_VISIBILITY_TIMEOUT=0 bash "$adapter" --worktree "$pub_repo"
expect_status "zero visibility timeout exits 2" 2
expect_devin_not_started "timeout validation starts nothing"

printf '== local runs ==\n'
reset_ctl
set_gh_mode PUBLIC
run_adapter --worktree "$pub_repo" -- --model test --flag value
expect_status "public local run exits 0" 0
expect_devin_started "public local run starts devin"
expect_eq "devin args pass through unchanged" "--model test --flag value" \
  "$(join_lines "$ctl/devin-argv")"

reset_ctl
set_gh_mode PUBLIC
run_adapter --repo "$pub_repo" -- alias
expect_status "--repo alias exits 0" 0
expect_devin_started "--repo alias starts devin"

reset_ctl
set_gh_mode PUBLIC
printf '7\n' >"$ctl/devin-exit"
run_adapter --worktree "$pub_repo" -- prompt
expect_status "devin exit code is propagated" 7
expect_devin_started "devin started for exit propagation"

reset_ctl
set_gh_mode PRIVATE
run_adapter --worktree "$priv_repo" -- prompt
expect_status "private local run exits 0" 0
expect_devin_started "private local run starts devin locally"

reset_ctl
set_gh_mode PUBLIC
run_bounded 20 env DEVIN_CMD="$stub_bin/devin" bash "$adapter" --worktree "$pub_repo" -- hi
expect_status "DEVIN_CMD override exits 0" 0
expect_devin_started "DEVIN_CMD override starts the stub"

printf '== cloud and handoff guards ==\n'
reset_ctl
set_gh_mode PRIVATE
run_adapter --worktree "$priv_repo" -- --cloud
expect_status "private --cloud exits 2" 2
expect_text "private --cloud says not confirmed public" "$err" "not confirmed public"
expect_text "private --cloud points to local mode" "$err" "local mode"
expect_devin_not_started "private --cloud starts nothing"

reset_ctl
set_gh_mode PRIVATE
run_adapter --worktree "$priv_repo" -- --cloud=workspace
expect_status "private --cloud=... exits 2" 2
expect_text "private --cloud=... points to local mode" "$err" "local mode"
expect_devin_not_started "private --cloud=... starts nothing"

reset_ctl
set_gh_mode PRIVATE
run_adapter --worktree "$priv_repo" -- "/handoff"
expect_status "private /handoff exits 2" 2
expect_text "private /handoff says not confirmed public" "$err" "not confirmed public"
expect_text "private /handoff points to local mode" "$err" "local mode"
expect_devin_not_started "private /handoff starts nothing"

reset_ctl
set_gh_mode PRIVATE
run_adapter --worktree "$priv_repo" -- "please /handoff this task"
expect_status "private prompt with /handoff exits 2" 2
expect_text "private prompt handoff says not confirmed public" "$err" "not confirmed public"
expect_devin_not_started "private prompt handoff starts nothing"

reset_ctl
set_gh_mode PRIVATE
run_adapter --worktree "$priv_repo" -- "run /handoff."
expect_status "private punctuation handoff exits 2" 2
expect_devin_not_started "private punctuation handoff starts nothing"

reset_ctl
set_gh_mode PRIVATE
run_adapter --worktree "$priv_repo" -- cloud --session x
expect_status "private cloud subcommand exits 2" 2
expect_text "private cloud subcommand says not confirmed public" "$err" "not confirmed public"
expect_text "private cloud subcommand points to local mode" "$err" "local mode"
expect_devin_not_started "private cloud subcommand starts nothing"

reset_ctl
set_gh_mode PUBLIC
run_adapter --worktree "$pub_repo" -- --cloud
expect_status "public --cloud is allowed" 0
expect_devin_started "public --cloud starts devin"
expect_text "public cloud argv includes --cloud" "$(join_lines "$ctl/devin-argv")" "--cloud"

reset_ctl
set_gh_mode PUBLIC
run_adapter --worktree "$pub_repo" -- "/handoff"
expect_status "public /handoff is allowed" 0
expect_devin_started "public /handoff starts devin"

printf '== overage and on-demand guards ==\n'
for flag in --on-demand --on-demand=1 --ondemand --ondemand=true --ON-DEMAND \
  --overage --overage=5 --overages --allow-overage --enable-overage --OVERAGE=1 \
  --auto-reload --AUTO-RELOAD; do
  reset_ctl
  set_gh_mode PUBLIC
  run_adapter --worktree "$pub_repo" -- "$flag"
  expect_status "flag $flag exits 2" 2
  expect_text "flag $flag is named" "$err" "$flag"
  expect_text "flag $flag says billing is not allowed" "$err" "overage billing is not allowed"
  expect_devin_not_started "flag $flag starts nothing"
done

printf '== visibility fail-closed ==\n'
reset_ctl
set_gh_mode error
run_adapter --worktree "$pub_repo" -- --cloud
expect_status "visibility error refuses --cloud" 2
expect_text "visibility error says not confirmed public" "$err" "not confirmed public"
expect_devin_not_started "visibility error starts nothing"

reset_ctl
set_gh_mode error
run_adapter --worktree "$pub_repo" -- prompt
expect_status "local run is allowed when visibility lookup fails" 0
expect_devin_started "local run with visibility error starts devin"

reset_ctl
set_gh_mode garbled
run_adapter --worktree "$pub_repo" -- --cloud
expect_status "unexpected visibility refuses --cloud" 2
expect_devin_not_started "unexpected visibility starts nothing"

reset_ctl
set_gh_mode lowercase
run_adapter --worktree "$pub_repo" -- --cloud
expect_status "lowercase public refuses --cloud" 2
expect_devin_not_started "lowercase public starts nothing"

reset_ctl
set_gh_mode hang
run_bounded 20 env DEVIN_VISIBILITY_TIMEOUT=1 bash "$adapter" --worktree "$pub_repo" -- --cloud
expect_status "visibility timeout refuses --cloud" 2
expect_text "visibility timeout says not confirmed public" "$err" "not confirmed public"
expect_devin_not_started "visibility timeout starts nothing"
expect_eq "visibility timeout was bounded by the adapter" "0" "$killed"

reset_ctl
set_gh_mode PUBLIC
run_adapter --worktree "$norepo" -- --cloud
expect_status "no remote refuses --cloud" 2
expect_text "no remote says not confirmed public" "$err" "not confirmed public"
expect_devin_not_started "no remote starts nothing"
if [ -f "$ctl/gh-calls" ]; then
  bad "no remote makes no gh call" "gh was called"
else
  ok "no remote makes no gh call"
fi

reset_ctl
set_gh_mode PUBLIC
run_adapter --worktree "$foreign_repo" -- --cloud
expect_status "non-github remote refuses --cloud" 2
expect_devin_not_started "non-github remote starts nothing"

printf '== environment stripping ==\n'
reset_ctl
set_gh_mode PUBLIC
run_bounded 20 env PATH="$PATH" \
  GH_TOKEN=fake-gh-token GITHUB_TOKEN=fake-gh-token-2 \
  OPENAI_API_KEY=fake-openai-key ANTHROPIC_API_KEY=fake-anthropic-key \
  COMMAND_CODE_API_KEY=fake-commandcode-key MY_SECRET=fake-secret \
  bash "$adapter" --worktree "$pub_repo" -- hello
expect_status "env-stripped local run exits 0" 0
expect_devin_started "env-stripped run starts devin"
names="$(join_lines "$ctl/devin-env-names")"
for forbidden in GH_TOKEN GITHUB_TOKEN OPENAI_API_KEY ANTHROPIC_API_KEY \
  COMMAND_CODE_API_KEY MY_SECRET; do
  expect_no_text "child env omits $forbidden" "$names" "$forbidden"
done
expect_text "child env keeps PATH" "$names" "PATH"
expect_text "child env keeps HOME" "$names" "HOME"

printf '== mutation checks ==\n'
mutation_cloud="$work_tmp/adapter-no-cloud-guard"
sed 's/^  cloud_refusal=1$/  cloud_refusal=0/' "$adapter" >"$mutation_cloud"
if cmp -s "$adapter" "$mutation_cloud"; then
  bad "mutation cloud guard removal changes the adapter" "sed did not match"
else
  reset_ctl
  set_gh_mode PRIVATE
  run_mutated "$mutation_cloud" --worktree "$priv_repo" -- --cloud
  if [ "$status" -ne 2 ] && [ -f "$ctl/devin-called" ]; then
    ok "mutation: removing the cloud guard breaks the private --cloud expectation"
  else
    bad "mutation: removing the cloud guard breaks the private --cloud expectation" \
      "status=$status err=$err"
  fi
fi

mutation_overage="$work_tmp/adapter-no-overage-guard"
sed 's/^  if is_overage_flag.*$/  if false; then/' "$adapter" >"$mutation_overage"
if cmp -s "$adapter" "$mutation_overage"; then
  bad "mutation overage guard removal changes the adapter" "sed did not match"
else
  reset_ctl
  set_gh_mode PUBLIC
  run_mutated "$mutation_overage" --worktree "$pub_repo" -- --overage
  if [ "$status" -ne 2 ] && [ -f "$ctl/devin-called" ]; then
    ok "mutation: removing the overage guard breaks the overage expectation"
  else
    bad "mutation: removing the overage guard breaks the overage expectation" \
      "status=$status err=$err"
  fi
fi

mutation_failclosed="$work_tmp/adapter-no-fail-closed"
sed 's/^repo_public=0$/repo_public=1/' "$adapter" >"$mutation_failclosed"
if cmp -s "$adapter" "$mutation_failclosed"; then
  bad "mutation fail-closed removal changes the adapter" "sed did not match"
else
  reset_ctl
  set_gh_mode error
  run_mutated "$mutation_failclosed" --worktree "$pub_repo" -- --cloud
  if [ "$status" -ne 2 ] && [ -f "$ctl/devin-called" ]; then
    ok "mutation: removing fail-closed handling breaks the visibility-error expectation"
  else
    bad "mutation: removing fail-closed handling breaks the visibility-error expectation" \
      "status=$status err=$err"
  fi
fi

printf 'devin adapter tests: %s passed, %s failed\n' "$pass" "$fail"
if [ "$fail" -gt 0 ]; then
  exit 1
fi
exit 0
