#!/usr/bin/env bash
# Hardened Git operations and NUL-delimited path checks for agent worktrees.
# Compatible with macOS bash 3.2 and Linux bash 5.

worktree_git_lib_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
# shellcheck source-path=SCRIPTDIR
# shellcheck source=forbidden-paths.sh
. "$worktree_git_lib_dir/forbidden-paths.sh"

worktree_git_usage() {
  cat <<'USAGE'
Usage: scripts/lib/worktree-git.sh --help

When sourced, this file provides:
  worktree_git WORKTREE [GIT-ARG ...]
  worktree_forbidden_paths NUL-LIST BASE-ERE [EXTRA-ERE]

worktree_git runs Git in WORKTREE with hooks, fsmonitor, the untracked cache,
external diff, and submodule recursion disabled. Path quoting is also disabled.
Additional Git options and the Git subcommand follow WORKTREE.

worktree_forbidden_paths reads a NUL-delimited path list, matches whole paths
against the base extended regular expression and then the optional extra one,
and prints matches. A newline cannot split a path into separate matches. If no
path matches, any path containing a control character prints a refusal reason.
An empty result means that the path list was accepted.
USAGE
}

worktree_git() {
  local worktree="$1"
  shift
  local -a git_args
  git_args=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -C | -c | --attr-source | --config-env | --git-dir | --list-cmds | --namespace | --super-prefix | --work-tree)
        git_args+=("$1")
        shift
        if [ "$#" -gt 0 ]; then
          git_args+=("$1")
          shift
        fi
        ;;
      diff)
        git_args+=("$1" --no-ext-diff)
        shift
        git_args+=("$@")
        break
        ;;
      -*)
        git_args+=("$1")
        shift
        ;;
      *)
        git_args+=("$@")
        break
        ;;
    esac
  done
  git -C "$worktree" -c core.hooksPath=/dev/null -c core.fsmonitor=false \
    -c core.untrackedCache=false -c diff.external= -c submodule.recurse=false \
    -c core.quotepath=off ${git_args[@]+"${git_args[@]}"}
}

worktree_paths_matching_ere() {
  local list_file="$1" path_re="$2" path
  while IFS= read -r -d '' path; do
    if [[ "$path" =~ $path_re ]]; then
      printf '%s\n' "$path"
    fi
  done <"$list_file"
}

worktree_forbidden_paths() {
  local list_file="$1" base_re="$2" extra_re="${3:-}" bad
  bad="$(worktree_paths_matching_ere "$list_file" "$base_re")"
  if [ -z "$bad" ] && [ -n "$extra_re" ]; then
    bad="$(worktree_paths_matching_ere "$list_file" "$extra_re")"
  fi
  if [ -z "$bad" ] && forbidden_paths_have_control_chars "$list_file"; then
    bad="a path with a control character"
  fi
  printf '%s' "$bad"
}

worktree_git_main() {
  case "${1:-}" in
    -h | --help)
      worktree_git_usage
      ;;
    *)
      worktree_git_usage >&2
      return 2
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  worktree_git_main "$@"
fi
