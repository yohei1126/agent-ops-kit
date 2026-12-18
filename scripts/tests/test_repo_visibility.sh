#!/usr/bin/env bash
# Tests for scripts/lib/repo-visibility.sh and the opencode free-model guard.
# No test touches the network: a fake gh sits first on PATH and a fake
# opencode binary records any launch. Bash 3.2 compatible.
# shellcheck disable=SC2016 # literal fake scripts and single-quoted bash -c
set -u

repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
helper="$repo_root/scripts/lib/repo-visibility.sh"
run="$repo_root/scripts/agents/opencode/run"

pass=0
fail=0
work_tmp="$(cd "$(mktemp -d /tmp/test_repo_visibility.XXXXXX)" && pwd -P)"
trap 'rm -rf "$work_tmp"' EXIT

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
    bad "$1" "expected exit $2, got $status; out: $out err: $err"
  fi
}

expect_nonzero() {
  if [ "$status" -ne 0 ]; then
    ok "$1"
  else
    bad "$1" "expected non-zero exit, got 0; out: $out err: $err"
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

ctl="$work_tmp/ctl"
fake_bin="$work_tmp/bin"
mkdir -p "$ctl" "$fake_bin"
out_path="$work_tmp/out"
err_path="$work_tmp/err"
out=""
err=""
status=0

cat >"$fake_bin/gh" <<SH
#!/bin/sh
printf '%s\n' "\$*" >>"$ctl/gh-log"
printf '%s\n' "\${COMMAND_CODE_API_KEY:-unset}" >>"$ctl/gh-key-log"
mode="\$(cat "$ctl/gh-mode" 2>/dev/null || printf public)"
case "\$mode" in
  public) printf 'PUBLIC\n' ;;
  private) printf 'PRIVATE\n' ;;
  internal) printf 'INTERNAL\n' ;;
  lower) printf 'public\n' ;;
  unexpected) printf '{"visibility":"PUBLIC"}\n' ;;
  empty) ;;
  exit-with-public) printf 'PUBLIC\n'; exit 1 ;;
  auth)
    printf 'error: authentication required\n' >&2
    printf 'token-value\n'
    exit 1
    ;;
  hang) exec sleep 30 ;;
  *) exit 1 ;;
esac
exit 0
SH
chmod +x "$fake_bin/gh"

cat >"$fake_bin/opencode" <<SH
#!/bin/sh
printf '%s\n' "\$*" >>"$ctl/opencode-log"
pwd -P >"$ctl/opencode-cwd"
env | sed 's/=.*//' | LC_ALL=C sort >"$ctl/opencode-env"
exit 0
SH
chmod +x "$fake_bin/opencode"

set_gh_mode() {
  printf '%s\n' "$1" >"$ctl/gh-mode"
}

reset_ctl() {
  rm -f "$ctl/gh-log" "$ctl/gh-key-log" "$ctl/opencode-log" \
    "$ctl/opencode-cwd" "$ctl/opencode-env"
}

opencode_called() {
  [ -f "$ctl/opencode-log" ]
}

run_cmd() {
  out=""
  err=""
  status=0
  "$@" >"$out_path" 2>"$err_path"
  status=$?
  out="$(cat "$out_path")"
  err="$(cat "$err_path")"
}

call_helper() {
  local slug="$1"
  local timeout="${2:-10}"
  local rc=0
  local output=""
  output="$(PATH="$fake_bin:$PATH" REPO_VISIBILITY_TIMEOUT="$timeout" \
    bash -c '. "$1"; repo_visibility_is_public "$2"' _ "$helper" "$slug" \
    2>"$err_path")" || rc=$?
  status="$rc"
  out="$output"
  err="$(cat "$err_path")"
}

test_config="$work_tmp/no-such-config.json"
visibility_timeout=10

run_opencode() {
  out=""
  err=""
  status=0
  PATH="$fake_bin:$PATH" \
    OPENCODE_CMD="$fake_bin/opencode" \
    AGENT_OPS_KIT_CONFIG="$test_config" \
    REPO_VISIBILITY_TIMEOUT="$visibility_timeout" \
    SECRET_TOKEN="do-not-pass" \
    COMMAND_CODE_API_KEY="do-not-pass-key" \
    "$run" "$@" >"$out_path" 2>"$err_path"
  status=$?
  out="$(cat "$out_path")"
  err="$(cat "$err_path")"
}

git_c() {
  git -c user.name=t -c user.email=t@example.invalid "$@"
}

make_wt() {
  local name="$1"
  local url="$2"
  local main="$work_tmp/$name-main"
  mkdir -p "$main"
  git -C "$main" init -q -b main 2>/dev/null || {
    git -C "$main" init -q
    git -C "$main" symbolic-ref HEAD refs/heads/main
  }
  printf 'one\n' >"$main/file.txt"
  git -C "$main" add .
  git_c -C "$main" commit -q -m init
  if [ -n "$url" ]; then
    git -C "$main" remote add origin "$url"
  fi
  git -C "$main" worktree add -q -b feat/topic "$work_tmp/$name-wt"
}

make_wt pub "https://github.com/example-org/public-repo.git"
make_wt priv "https://github.com/example-org/private-repo.git"
public_wt="$work_tmp/pub-wt"
private_wt="$work_tmp/priv-wt"

printf '== helper: sourced function ==\n'
set_gh_mode public
call_helper example-org/public-repo
expect_status "1: PUBLIC returns 0" 0
expect_eq "1: helper keeps stdout clean" "" "$out"

for vis_case in private internal lower unexpected empty; do
  set_gh_mode "$vis_case"
  call_helper example-org/public-repo
  expect_nonzero "2: $vis_case output is non-public"
  expect_eq "2: $vis_case leaves stdout clean" "" "$out"
done

set_gh_mode exit-with-public
call_helper example-org/public-repo
expect_nonzero "3: a non-zero exit is non-public even with PUBLIC on stdout"
expect_eq "3: a non-zero exit leaves stdout clean" "" "$out"

set_gh_mode auth
call_helper example-org/public-repo
expect_nonzero "4: an auth error is non-public"
expect_eq "4: an auth error leaves stdout clean" "" "$out"
expect_no_text "4: an auth error does not print a token" "$out$err" "token-value"

set_gh_mode hang
timeout_start="$(date +%s)"
call_helper example-org/public-repo 1
timeout_elapsed=$(( $(date +%s) - timeout_start ))
expect_nonzero "5: a timeout is non-public"
expect_eq "5: a timeout leaves stdout clean" "" "$out"
if [ "$timeout_elapsed" -le 15 ]; then
  ok "5: a timeout returns within 15 seconds"
else
  bad "5: a timeout returns within 15 seconds" "took ${timeout_elapsed}s"
fi

printf '== helper: direct invocation ==\n'
set_gh_mode public
run_cmd env PATH="$fake_bin:$PATH" REPO_VISIBILITY_TIMEOUT=10 "$helper" --help
expect_status "6: --help exits 0" 0
expect_text "6: --help prints usage" "$out" "Usage:"
run_cmd env PATH="$fake_bin:$PATH" REPO_VISIBILITY_TIMEOUT=10 "$helper" -h
expect_status "6: -h exits 0" 0
expect_text "6: -h prints usage" "$out" "Usage:"
run_cmd env PATH="$fake_bin:$PATH" REPO_VISIBILITY_TIMEOUT=10 "$helper" example-org/public-repo
expect_status "6: direct PUBLIC exits 0" 0
expect_eq "6: direct PUBLIC keeps stdout clean" "" "$out"
set_gh_mode private
run_cmd env PATH="$fake_bin:$PATH" REPO_VISIBILITY_TIMEOUT=10 "$helper" example-org/private-repo
expect_status "6: direct non-public exits 1" 1
expect_eq "6: direct non-public keeps stdout clean" "" "$out"
expect_text "6: direct non-public explains the refusal" "$err" "not confirmed public"
run_cmd env PATH="$fake_bin:$PATH" "$helper" --bogus
expect_status "6: an unknown direct flag exits 2" 2
run_cmd env PATH="$fake_bin:$PATH" "$helper"
expect_status "6: missing direct argument exits 2" 2

printf '== opencode free-model guard ==\n'
free_cfg="$work_tmp/agents.json"
cat >"$free_cfg" <<'JSON'
{
  "schema_version": 1,
  "agents": {
    "oc": {
      "adapter": "opencode",
      "display": "OpenCode",
      "provider": "Test",
      "who_can_launch": "bot",
      "provisioned": true,
      "overages": "never",
      "free_models": ["example/config-free-model"]
    }
  },
  "lanes": {}
}
JSON
free_model="example/model:free"

reset_ctl
set_gh_mode private
test_config="$work_tmp/no-such-config.json"
run_opencode --model "$free_model" --worktree "$private_wt" -- "prompt"
expect_status "7: a :free model on a private repository exits 2" 2
expect_text "7: the refusal names the allowed alternative lane" "$err" "Command Code Pro lane"
expect_text "7: the refusal names a non-free lane" "$err" "non-free"
if opencode_called; then
  bad "7: a refused :free model starts nothing" "opencode was called"
else
  ok "7: a refused :free model starts nothing"
fi

reset_ctl
set_gh_mode private
test_config="$work_tmp/no-such-config.json"
run_opencode --model "$free_model"
expect_status "7: a :free model with no worktree exits 2" 2
expect_text "7: the no-worktree refusal names the allowed alternative lane" "$err" "Command Code Pro lane"
if opencode_called; then
  bad "7: a no-worktree refusal starts nothing" "opencode was called"
else
  ok "7: a no-worktree refusal starts nothing"
fi

reset_ctl
set_gh_mode public
run_opencode --model "$free_model" --worktree "$public_wt" -- "prompt"
expect_status "8: a :free model on a public repository exits 0" 0
if opencode_called; then
  ok "8: an allowed :free model starts opencode"
else
  bad "8: an allowed :free model starts opencode" "opencode was not called"
fi
expect_eq "8: opencode runs in the worktree" "$public_wt" "$(cat "$ctl/opencode-cwd" 2>/dev/null || true)"
expect_text "8: opencode receives the model" "$(cat "$ctl/opencode-log" 2>/dev/null || true)" "--model $free_model"
if grep -qE 'SECRET_TOKEN|COMMAND_CODE_API_KEY|AGENT_OPS_KIT_CONFIG' "$ctl/opencode-env" 2>/dev/null; then
  bad "8: secret environment variables are stripped" "a secret variable reached opencode"
else
  ok "8: secret environment variables are stripped"
fi
if grep -qx 'PATH' "$ctl/opencode-env" 2>/dev/null; then
  ok "8: PATH reaches opencode"
else
  bad "8: PATH reaches opencode" "PATH is missing"
fi

reset_ctl
set_gh_mode private
test_config="$free_cfg"
run_opencode --model example/config-free-model --worktree "$private_wt" -- "prompt"
expect_status "9: a config-listed free model on a private repository exits 2" 2
expect_text "9: config-listed refusal names the alternative lane" "$err" "Command Code Pro lane"
if opencode_called; then
  bad "9: a refused config-listed model starts nothing" "opencode was called"
else
  ok "9: a refused config-listed model starts nothing"
fi

reset_ctl
set_gh_mode public
test_config="$free_cfg"
run_opencode example/config-free-model "$public_wt" -- "prompt"
expect_status "9: a config-listed free model on a public repository exits 0" 0
if opencode_called; then
  ok "9: an allowed config-listed model starts opencode"
else
  bad "9: an allowed config-listed model starts opencode" "opencode was not called"
fi

reset_ctl
set_gh_mode private
test_config="$work_tmp/no-such-config.json"
run_opencode --model example/paid-model --worktree "$private_wt" -- "prompt"
expect_status "10: a non-free model on a private repository exits 0" 0
if opencode_called; then
  ok "10: a non-free model starts opencode"
else
  bad "10: a non-free model starts opencode" "opencode was not called"
fi

reset_ctl
set_gh_mode exit-with-public
run_opencode --model "$free_model" --worktree "$public_wt" -- "prompt"
expect_status "11: a failed lookup refuses the free model" 2
if opencode_called; then
  bad "11: a failed lookup starts nothing" "opencode was called"
else
  ok "11: a failed lookup starts nothing"
fi

reset_ctl
set_gh_mode public
run_opencode --help
expect_status "12: opencode --help exits 0" 0
expect_text "12: opencode help prints usage" "$out" "Usage:"

printf '== mutation: guard removal ==\n'
mut_kit="$work_tmp/mut-kit"
mkdir -p "$mut_kit/scripts"
cp -R "$repo_root/scripts/lib" "$mut_kit/scripts/lib"
mkdir -p "$mut_kit/scripts/agents/opencode"
sed 's/^  require_public_repo "\$worktree"$/  :/' \
  "$run" >"$mut_kit/scripts/agents/opencode/run"
chmod +x "$mut_kit/scripts/agents/opencode/run"
if grep -q 'require_public_repo "\$worktree"' "$mut_kit/scripts/agents/opencode/run"; then
  bad "13: the mutation removes the guard call" "still present"
else
  ok "13: the mutation removes the guard call"
fi
reset_ctl
set_gh_mode private
test_config="$work_tmp/no-such-config.json"
mut_run="$mut_kit/scripts/agents/opencode/run"
out=""
err=""
status=0
PATH="$fake_bin:$PATH" \
  OPENCODE_CMD="$fake_bin/opencode" \
  AGENT_OPS_KIT_CONFIG="$test_config" \
  SECRET_TOKEN="do-not-pass" \
  COMMAND_CODE_API_KEY="do-not-pass-key" \
  "$mut_run" --model "$free_model" --worktree "$private_wt" -- "prompt" \
  >"$out_path" 2>"$err_path"
status=$?
out="$(cat "$out_path")"
err="$(cat "$err_path")"
expect_status "13: removing the guard lets the free model run" 0
if opencode_called; then
  ok "13: the mutated script starts opencode"
else
  bad "13: the mutated script starts opencode" "opencode was not called"
fi

printf 'repo visibility tests: %s passed, %s failed\n' "$pass" "$fail"
if [ "$fail" -gt 0 ]; then
  exit 1
fi
exit 0
