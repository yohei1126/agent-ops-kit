#!/usr/bin/env bash
# commandcode-wrapper.sh: Mac launcher for the Command Code (Pro plan)
# adapter under scripts/agents/goat/. It verifies the stored login with one
# status call, then execs the adapter with --auth login, so no API key is
# needed, passed, or printed. The wrapper never starts a model run: every
# start of the agent binary goes through cc_run, which always leads with
# --no-auto-update, and the model run belongs to the adapter.
#
# The script is symlinked into the workstation bin folder, so the real
# script path is resolved through symlinks and the repository root is the
# parent of the script directory.
#
# Interface:
#   commandcode-wrapper.sh --check
#   commandcode-wrapper.sh --mode patch|review|write --model <id> [--] <args>
#   commandcode-wrapper.sh --help
#
# Everything after -- (or the first plain positional) is passed to the
# adapter unchanged. An unknown flag, a missing --mode or --model, a model
# id outside the pinned list, or a non-digit timeout prints a one-line
# reason and exits 2 before anything starts.
#
# A free model is the one exception to the pinned list. Which ids count
# is consumer config (free_models on an agent that uses the goat adapter
# in the agent config), never a kit default. Such a model is refused
# unless every remote of the target worktree is on github.com and GitHub
# reports each repository as PUBLIC; any other or unknown answer refuses,
# with exit 2 and nothing started. Pinned models skip that gate.
#
# The login status output goes to a private temp file that an EXIT trap
# removes; its content is never printed, and nothing from the environment
# is printed.
{ set +x; } 2>/dev/null
unset BASH_XTRACEFD
export -n SHELLOPS 2>/dev/null || true
set -euo pipefail
umask 077

# Resolve the real script path through symlinks; the repository root is
# the parent of the script directory.
script_path="$0"
link_hops=0
while [ -L "$script_path" ]; do
  link_hops=$((link_hops + 1))
  if [ "$link_hops" -gt 40 ]; then
    printf 'commandcode-wrapper: too many symlink levels resolving %s\n' "$0" >&2
    exit 2
  fi
  link_target="$(readlink "$script_path")"
  case "$link_target" in
    /*) script_path="$link_target" ;;
    *) script_path="$(dirname "$script_path")/$link_target" ;;
  esac
done
script_dir="$(cd "$(dirname "$script_path")" && pwd -P)"
repo_root="$(cd "$script_dir/.." && pwd -P)"

usage() {
  cat <<'EOF'
Usage:
  scripts/commandcode-wrapper.sh --check
  scripts/commandcode-wrapper.sh --mode patch|review|write --model <id> [--] <args>
  scripts/commandcode-wrapper.sh --help

Modes:
  --check
      Verify the Command Code (Pro plan) login with one status call and
      print "commandcode login: authenticated". No model run starts.
  --mode <patch|review|write>
      Verify the login, then start the adapter with --auth login. The
      adapter positionals are passed through unchanged:
        patch    <worktree> <brief-file> [check-id ...]
        review   <worktree> <brief-file> <result-file>
        write    <worktree> <brief-file> <scope> [<scope> ...]
      Everything after -- is positional: a value that looks like a flag
      after -- stays a value.
  -h | --help
      Print this help and exit.

Models:
  --model <id> is required and must be one of the pinned ids, exact and
  case sensitive:
    moonshotai/kimi-k3.1-pro
    deepseek/deepseek-v4-pro
    deepseek/deepseek-v4.1-flash
    google/gemini-4-argon
  Any other id, or any flag not listed here, exits 2 and starts nothing.
  The one exception is a free model id listed as free_models on a goat
  agent in the agent config (AGENT_OPS_KIT_CONFIG, default
  $HOME/.config/agent-ops-kit/agents.json). It runs only when every remote
  of the worktree is on github.com and GitHub reports each repository as
  PUBLIC; an unknown or non-public repository exits 2 and starts nothing.

Environment:
  GOAT_CMD
      Agent binary name or path (default: cmd). Passed through to the
      adapter unchanged.
  AGENT_OPS_KIT_CONFIG
      Agent config path, read only to look up free_models for an id that
      is not pinned.
  COMMANDCODE_STATUS_TIMEOUT
      Login status timeout in seconds, digits only (default: 30). A
      non-digit value exits 2.
  COMMAND_CODE_API_KEY
      Never required, never passed to a child process, never printed.

Exit codes:
  0    ok
  2    usage or validation (nothing is started)
  4    the login is not verified
  5    the login status check failed or timed out
  127  the agent binary or jq is missing

The login status output goes to a private temp file, is checked for the
authenticated flag only, and is never printed. No user name, email, or
token from the environment or the status output is ever printed.
EOF
}

die_usage() {
  printf 'commandcode-wrapper: %s\n' "$1" >&2
  printf 'Try --help.\n' >&2
  exit 2
}

# free_model_listed <id>: true when the agent config lists the id as a free
# model on an agent that uses the goat adapter. A missing or invalid config,
# a missing jq, or no match is false.
free_model_listed() {
  local want="$1"
  local cfg_path listed line
  command -v jq >/dev/null 2>&1 || return 1
  [ -r "$script_dir/lib/agent-config.sh" ] || return 1
  # shellcheck source-path=SCRIPTDIR
  # shellcheck source=lib/agent-config.sh
  . "$script_dir/lib/agent-config.sh"
  cfg_path="$(agent_config_path)"
  [ -f "$cfg_path" ] || return 1
  agent_config_load "$cfg_path" || return 1
  listed="$(agent_config_adapter_free_models goat)" || return 1
  while IFS= read -r line; do
    if [ -n "$line" ] && [ "$line" = "$want" ]; then
      return 0
    fi
  done <<EOF
$listed
EOF
  return 1
}

check=0
free_model=0
mode=""
model=""
positionals=()
positional_count=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --check)
      check=1
      shift
      ;;
    --mode)
      [ "$#" -ge 2 ] || die_usage "missing value for --mode"
      mode="$2"
      shift 2
      ;;
    --model)
      [ "$#" -ge 2 ] || die_usage "missing value for --model"
      model="$2"
      shift 2
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        positionals[positional_count]="$1"
        positional_count=$((positional_count + 1))
        shift
      done
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    -?*)
      die_usage "unknown flag: $1"
      ;;
    *)
      positionals[positional_count]="$1"
      positional_count=$((positional_count + 1))
      shift
      ;;
  esac
done

if [ "$check" = 1 ]; then
  if [ -n "$mode" ] || [ -n "$model" ] || [ "$positional_count" -gt 0 ]; then
    die_usage "--check takes no other arguments"
  fi
else
  case "$mode" in
    patch | review | write) ;;
    '') die_usage "missing --mode (or use --check)" ;;
    *) die_usage "unknown mode: $mode" ;;
  esac
  [ -n "$model" ] || die_usage "missing --model"
  case "$model" in
    moonshotai/kimi-k3.1-pro | deepseek/deepseek-v4-pro | deepseek/deepseek-v4.1-flash | google/gemini-4-argon) ;;
    *)
      if free_model_listed "$model"; then
        free_model=1
      else
        die_usage "model id is not pinned: $model"
      fi
      ;;
  esac
fi

status_timeout="${COMMANDCODE_STATUS_TIMEOUT:-30}"
case "$status_timeout" in
  '' | *[!0-9]*) die_usage "COMMANDCODE_STATUS_TIMEOUT must be digits only" ;;
esac
# timeout 0 means no limit, so the bound must be a positive integer.
case "$status_timeout" in
  *[!0]*) ;;
  *) die_usage "COMMANDCODE_STATUS_TIMEOUT must be at least 1" ;;
esac

goat_cmd="${GOAT_CMD:-cmd}"
if ! goat_bin="$(command -v "$goat_cmd" 2>/dev/null)"; then
  printf 'commandcode-wrapper: agent binary not found: %s\n' "$goat_cmd" >&2
  exit 127
fi
if ! command -v jq >/dev/null 2>&1; then
  printf 'commandcode-wrapper: jq is required\n' >&2
  exit 127
fi

timeout_cmd=""
if command -v timeout >/dev/null 2>&1; then
  timeout_cmd="$(command -v timeout)"
elif command -v gtimeout >/dev/null 2>&1; then
  timeout_cmd="$(command -v gtimeout)"
fi

status_out=""
# shellcheck disable=SC2317,SC2329 # invoked by the EXIT trap
cleanup() {
  if [ -n "$status_out" ]; then
    rm -f -- "$status_out"
  fi
}
trap cleanup EXIT
status_out="$(mktemp "${TMPDIR:-/tmp}/commandcode-status.XXXXXX")"

# cc_run is the only place this wrapper starts the agent binary, and
# --no-auto-update is always the first argument after the binary. The
# output goes to the status temp file and is never printed. The API key
# never reaches the child. The fallback polls and kills the child itself
# because not every workstation has timeout or gtimeout.
cc_run() {
  local cc_status=0
  local cc_pid=0
  local cc_waited=0
  if [ -n "$timeout_cmd" ]; then
    "$timeout_cmd" "$status_timeout" env -u COMMAND_CODE_API_KEY \
      "$goat_bin" --no-auto-update "$@" >"$status_out" 2>&1 || cc_status=$?
  else
    env -u COMMAND_CODE_API_KEY "$goat_bin" --no-auto-update "$@" \
      >"$status_out" 2>&1 &
    cc_pid=$!
    while :; do
      if ! kill -0 "$cc_pid" 2>/dev/null; then
        wait "$cc_pid" || cc_status=$?
        break
      fi
      if [ "$cc_waited" -ge "$status_timeout" ]; then
        kill "$cc_pid" 2>/dev/null || true
        sleep 1
        kill -9 "$cc_pid" 2>/dev/null || true
        wait "$cc_pid" 2>/dev/null || true
        cc_status=124
        break
      fi
      sleep 1
      cc_waited=$((cc_waited + 1))
    done
  fi
  return "$cc_status"
}

# login_check refuses unless the status output says authenticated is true.
# A failed, hung, or unparsable status call refuses too.
login_check() {
  if ! cc_run status --json; then
    printf 'commandcode-wrapper: the login status check failed or timed out\n' >&2
    exit 5
  fi
  if ! jq -e '.authenticated == true' "$status_out" >/dev/null 2>&1; then
    printf 'commandcode-wrapper: the Command Code (Pro plan) login is not verified; log in on this machine and re-run\n' >&2
    exit 4
  fi
}

if [ "$check" = 1 ]; then
  login_check
  printf 'commandcode login: authenticated\n'
  exit 0
fi

adapter="$repo_root/scripts/agents/goat/run"
if [ ! -f "$adapter" ]; then
  printf 'commandcode-wrapper: adapter not found: %s\n' "$adapter" >&2
  exit 127
fi

# repo_slug_from_url <url>: prints owner/name for a github.com remote url
# (https with optional credentials, ssh://, or scp-style); false for any
# other host or shape.
repo_slug_from_url() {
  local url="$1"
  local rest authority path owner name
  case "$url" in
    https://*) rest="${url#https://}" ;;
    ssh://*) rest="${url#ssh://}" ;;
    git@github.com:*) rest="github.com/${url#git@github.com:}" ;;
    *) return 1 ;;
  esac
  case "$rest" in
    */*) ;;
    *) return 1 ;;
  esac
  authority="${rest%%/*}"
  path="${rest#*/}"
  [ "${authority##*@}" = "github.com" ] || return 1
  path="${path%/}"
  path="${path%.git}"
  case "$path" in
    */*/* | */ | /* | '') return 1 ;;
    */*) ;;
    *) return 1 ;;
  esac
  owner="${path%%/*}"
  name="${path#*/}"
  [[ $owner =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || return 1
  [[ $name =~ ^[A-Za-z0-9._-]+$ ]] || return 1
  printf '%s/%s\n' "$owner" "$name"
}

# refuse_free_model <reason>: the repository is not confirmed public.
refuse_free_model() {
  printf 'commandcode-wrapper: the repository is not confirmed public (%s); the free model is refused: %s\n' "$1" "$model" >&2
  exit 2
}

# require_public_repo <worktree>: fails closed. Every fetch and push url of
# every remote must be a github.com repository that GitHub reports as
# exactly PUBLIC; anything missing, unparsable, or unknown refuses.
require_public_repo() {
  local wt="${1:-}"
  local remote url slug seen visibility gh_bin
  local remotes urls
  seen=" "
  if [ -z "$wt" ] || [ ! -d "$wt" ]; then
    refuse_free_model "no worktree to inspect"
  fi
  remotes="$(git -C "$wt" remote 2>/dev/null)" || refuse_free_model "not a git worktree"
  [ -n "$remotes" ] || refuse_free_model "the worktree has no remote"
  gh_bin="$(command -v gh 2>/dev/null)" || refuse_free_model "gh is not installed"
  while IFS= read -r remote; do
    [ -n "$remote" ] || continue
    urls="$(git -C "$wt" remote get-url --all "$remote" 2>/dev/null; git -C "$wt" remote get-url --push --all "$remote" 2>/dev/null)" ||
      refuse_free_model "a remote url could not be read"
    while IFS= read -r url; do
      [ -n "$url" ] || continue
      slug="$(repo_slug_from_url "$url")" || refuse_free_model "a remote is not a github.com repository"
      case "$seen" in
        *" $slug "*) continue ;;
      esac
      seen="$seen$slug "
      if [ -n "$timeout_cmd" ]; then
        visibility="$("$timeout_cmd" "$status_timeout" env -u COMMAND_CODE_API_KEY \
          GH_HOST=github.com GH_PROMPT_DISABLED=1 GH_PAGER=cat \
          "$gh_bin" repo view "$slug" --json visibility --jq .visibility </dev/null 2>/dev/null)" ||
          refuse_free_model "the visibility lookup failed for $slug"
      else
        visibility="$(env -u COMMAND_CODE_API_KEY \
          GH_HOST=github.com GH_PROMPT_DISABLED=1 GH_PAGER=cat \
          "$gh_bin" repo view "$slug" --json visibility --jq .visibility </dev/null 2>/dev/null)" ||
          refuse_free_model "the visibility lookup failed for $slug"
      fi
      [ "$visibility" = "PUBLIC" ] || refuse_free_model "$slug is not reported as PUBLIC"
    done <<EOF_URLS
$urls
EOF_URLS
  done <<EOF_REMOTES
$remotes
EOF_REMOTES
  [ "$seen" != " " ] || refuse_free_model "no remote url found"
}

if [ "$free_model" = 1 ]; then
  require_public_repo "${positionals[0]:-}"
fi

login_check
rm -f -- "$status_out"
status_out=""
if [ "$positional_count" -gt 0 ]; then
  set -- "${positionals[@]+"${positionals[@]}"}"
else
  set --
fi
if [ "${EVENT_STREAM_EMIT:-}" = "1" ] && [ -r "$repo_root/scripts/lib/event-emit.sh" ]; then
  # shellcheck source-path=SCRIPTDIR
  # shellcheck source=lib/event-emit.sh
  . "$repo_root/scripts/lib/event-emit.sh"
  cc_emit() {
    (
      unset COMMAND_CODE_API_KEY
      event_emit "$@"
    ) || true
  }
  emit_job="commandcode-wrapper-$(date -u +%Y%m%dT%H%M%SZ 2>/dev/null || printf '0')-$$"
  emit_start_s="$(date -u +%s 2>/dev/null || printf '0')"
  cc_emit job.started --actor commandcode-wrapper --agent commandcode \
    --job "$emit_job" --model "$model"
  cc_child_pid=""
  cc_caught_sig=""
  cc_trapped=0
  # shellcheck disable=SC2317,SC2329 # invoked by INT and TERM traps
  cc_forward_signal() {
    cc_caught_sig="$1"
    cc_trapped=1
    if [ -n "$cc_child_pid" ]; then
      kill -"$1" -"$cc_child_pid" 2>/dev/null || kill -"$1" "$cc_child_pid" 2>/dev/null || true
    fi
  }
  trap 'cc_forward_signal INT' INT
  trap 'cc_forward_signal TERM' TERM
  # Keep SIGINT unignored in the background child so forwarded INT reaches it.
  set -m 2>/dev/null || true
  env -u COMMAND_CODE_API_KEY "$adapter" --auth login \
    --mode "$mode" --model "$model" -- "$@" &
  cc_child_pid=$!
  set +m 2>/dev/null || true
  if [ -n "$cc_caught_sig" ]; then
    kill -"$cc_caught_sig" -"$cc_child_pid" 2>/dev/null || kill -"$cc_caught_sig" "$cc_child_pid" 2>/dev/null || true
  fi
  cc_run_rc=0
  while :; do
    cc_trapped=0
    cc_run_rc=0
    wait "$cc_child_pid" || cc_run_rc=$?
    if [ "$cc_trapped" -eq 1 ] && kill -0 "$cc_child_pid" 2>/dev/null; then
      continue
    fi
    break
  done
  trap - INT TERM
  emit_end_s="$(date -u +%s 2>/dev/null || printf '0')"
  emit_dur_s=$((emit_end_s - emit_start_s))
  if [ "$emit_dur_s" -lt 0 ]; then
    emit_dur_s=0
  fi
  if [ -n "$cc_caught_sig" ]; then
    cc_emit job.stopped --actor commandcode-wrapper --agent commandcode \
      --job "$emit_job" --model "$model" --outcome failed \
      --reason cancelled --duration-s "$emit_dur_s"
  elif [ "$cc_run_rc" -eq 0 ]; then
    cc_emit job.finished --actor commandcode-wrapper --agent commandcode \
      --job "$emit_job" --model "$model" --outcome ok --duration-s "$emit_dur_s"
  else
    case "$cc_run_rc" in
      4|5) emit_reason="auth" ;;
      124) emit_reason="timeout" ;;
      130|143) emit_reason="cancelled" ;;
      *) emit_reason="provider-error" ;;
    esac
    cc_emit job.stopped --actor commandcode-wrapper --agent commandcode \
      --job "$emit_job" --model "$model" --outcome failed \
      --reason "$emit_reason" --duration-s "$emit_dur_s"
  fi
  exit "$cc_run_rc"
fi
exec env -u COMMAND_CODE_API_KEY "$adapter" --auth login \
  --mode "$mode" --model "$model" -- "$@"
