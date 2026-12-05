#!/usr/bin/env bash
# Report git worktrees whose pull request is merged or closed, with the size
# of their Rust `target` directory and paste-ready cleanup commands.
#
# This script is print-only by design. It never deletes, removes, cleans, or
# modifies anything: no rm, no cargo clean, no git worktree remove, no
# git worktree prune, no git clean, no git checkout, no git reset, and no
# flag that deletes. It only reads and prints. Only the maintainer runs the
# commands it prints.
set -euo pipefail

script="worktree-cleanup-report"

usage() {
  cat <<'USAGE'
Usage: scripts/worktree-cleanup-report.sh --worktree PATH [--repo OWNER/REPO]
                                          [--format table|tsv]
       scripts/worktree-cleanup-report.sh --root DIR [--repo OWNER/REPO]
                                         [--format table|tsv]

Report git worktrees whose work is finished and the disk they can give back.
Nothing is deleted by this script. It prints the commands for the maintainer
to paste, with every path shell-quoted.

Modes (exactly one is required):
  --worktree PATH  Report one worktree. A launcher or a collector can call
                   this when a run ends: it exits 0 even when gh is missing
                   or a gh call fails, and the row then shows the reason.
  --root DIR       Find every worktree under DIR: directories whose .git is
                   a file that points at a parent clone's worktrees, plus
                   each entry of a clone's `git worktree list` that sits
                   under DIR. Report each and total the reclaimable size.

Options:
  --repo OWNER/REPO  Repository for the pull request lookup. Default:
                     derived from the worktree's origin remote.
  --format FORMAT    table (default) or tsv. A tsv row is
                     path, branch, owner/repo, pull request, ready or
                     not-ready, reason (or -), target_kb, cargo command,
                     remove command. In --root mode the last line starts with
                     total and carries found, ready, and the summed target_kb.
  -h, --help         Print this help and exit.

A worktree is ready for cleanup only when its checked-out branch has no open
pull request, its newest merged or closed pull request recorded exactly the
current HEAD as its head (so nothing is unpushed and the branch name was not
reused), and its tree has no uncommitted or untracked change. Only github.com
origins are read; pass --repo for any other remote. Anything else is not
ready, the row names the reason, and it prints no commands. Reasons: open pull
request, draft pull request, no pull request, dirty tree, head differs from
pull request, detached head, main working tree, no origin remote, unusable
origin remote, gh unavailable, gh failure, not a git work tree.

Example rows, printed for the maintainer to paste:
  $ ( cd '/lane/worktree' && cargo clean )
  $ git -C '/lane/clone' worktree remove '/lane/worktree'

This script is print-only by design. It never runs rm, cargo clean, git
worktree remove, git worktree prune, git clean, git checkout, git reset, or
any other command that modifies files or git state. It only reads: git
status, git rev-parse, git symbolic-ref, git worktree list, git remote
get-url, find, du, and gh pr list. There is no flag that deletes.
It prints no tokens or environment values.

Exit codes: 0 a report was produced (even when nothing is ready, gh is
unavailable, or a gh call fails), 2 usage error, missing git or jq, or a
path that is not a directory or not a git work tree.
USAGE
}

usage_error() {
  printf '%s: %s\n' "$script" "$1" >&2
  exit 2
}

# Shell-quote $1 so a printed command stays paste-ready for paths with
# spaces, quotes, or other shell metacharacters.
shq() {
  local out=""
  local rest="$1"
  local chunk

  while :; do
    case "$rest" in
      *\'*)
        chunk="${rest%%\'*}"
        out="$out$chunk'\\''"
        rest="${rest#*\'}"
        ;;
      *)
        out="$out$rest"
        break
        ;;
    esac
  done
  printf "'%s'" "$out"
}

# Render whole kilobytes the same way on macOS and Linux.
human_kb() {
  local kb="$1"

  case "$kb" in
    ''|*[!0-9]*) kb=0 ;;
  esac
  if [ "$kb" -ge 1048576 ]; then
    printf '%d.%d GB' $((kb / 1048576)) $(( (kb % 1048576) * 10 / 1048576 ))
  elif [ "$kb" -ge 1024 ]; then
    printf '%d.%d MB' $((kb / 1024)) $(( (kb % 1024) * 10 / 1024 ))
  else
    printf '%d KB' "$kb"
  fi
}

# Print OWNER/REPO from a git remote URL, or nothing when the URL does not
# hold an owner/repo pair.
repo_from_url() {
  local rest="$1"
  local owner_path owner name

  # Only github.com remotes are read; gh would query its default host for
  # any other URL. Use --repo for anything else.
  case "$rest" in
    https://github.com/*|http://github.com/*|ssh://git@github.com/*|\
    git@github.com:*|ssh://github.com/*|git://github.com/*) ;;
    *) return 0 ;;
  esac
  case "$rest" in
    *://*) rest="${rest#*://}" ;;
  esac
  case "$rest" in
    *@*) rest="${rest#*@}" ;;
  esac
  case "$rest" in
    github.com/*) rest="${rest#github.com/}" ;;
    github.com:*) rest="${rest#github.com:}" ;;
  esac
  rest="${rest%/}"
  case "$rest" in
    *.git) rest="${rest%.git}" ;;
  esac
  case "$rest" in
    */*)
      owner_path="${rest%/*}"
      owner="${owner_path##*/}"
      name="${rest##*/}"
      printf '%s/%s' "$owner" "$name"
      ;;
  esac
}

worktree_arg=""
root_arg=""
repo_override=""
have_repo_override=0
format="table"
have_worktree=0
have_root=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --worktree)
      if [ "$#" -lt 2 ]; then
        usage_error "--worktree needs a path"
      fi
      worktree_arg="$2"
      have_worktree=1
      shift 2
      ;;
    --worktree=*)
      worktree_arg="${1#--worktree=}"
      have_worktree=1
      shift
      ;;
    --root)
      if [ "$#" -lt 2 ]; then
        usage_error "--root needs a directory"
      fi
      root_arg="$2"
      have_root=1
      shift 2
      ;;
    --root=*)
      root_arg="${1#--root=}"
      have_root=1
      shift
      ;;
    --repo)
      if [ "$#" -lt 2 ]; then
        usage_error "--repo needs an owner/repo value"
      fi
      repo_override="$2"
      have_repo_override=1
      shift 2
      ;;
    --repo=*)
      repo_override="${1#--repo=}"
      have_repo_override=1
      shift
      ;;
    --format)
      if [ "$#" -lt 2 ]; then
        usage_error "--format needs table or tsv"
      fi
      format="$2"
      shift 2
      ;;
    --format=*)
      format="${1#--format=}"
      shift
      ;;
    *)
      usage_error "unknown argument: $1"
      ;;
  esac
done

if [ "$have_worktree" -eq 1 ] && [ "$have_root" -eq 1 ]; then
  usage_error "--worktree and --root cannot be combined"
fi
if [ "$have_worktree" -eq 0 ] && [ "$have_root" -eq 0 ]; then
  usage_error "one of --worktree or --root is required"
fi

case "$format" in
  table|tsv) ;;
  *) usage_error "--format must be table or tsv: $format" ;;
esac

if [ "$have_repo_override" -eq 1 ]; then
  if ! [[ "$repo_override" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    usage_error "--repo must be owner/repo: $repo_override"
  fi
fi

if ! command -v git >/dev/null 2>&1; then
  usage_error "git is required"
fi
if ! command -v jq >/dev/null 2>&1; then
  usage_error "jq is required"
fi

pr_fields_jq="$(cat <<'JQ'
def fields: [((.number // 0) | tostring), (.state // ""),
             ((.isDraft // false) | tostring), (.url // ""),
             (.headRefOid // "")] | @tsv;
if type != "array" then "INVALID"
elif length >= 100 then "INVALID"
elif length == 0 then "NONE"
else
  ([.[] | select(.state == "OPEN")][0]) as $open
  | if $open != null then ($open | fields)
    else (sort_by(.number // 0) | last) | fields
    end
end
JQ
)"

gh_missing_noted=0
r_path=""
r_branch="-"
r_repo="-"
r_pr="-"
r_state="not-ready"
r_reason=""
r_target_kb=0
r_target_h="none"
r_cargo=""
r_remove=""

# Inspect one worktree and fill the r_* globals. A ready worktree also gets
# its two paste-ready commands. Every check is a read.
report_one() {
  local wt="$1"
  local top_dir gd ref st origin_url gh_json pr_line
  local pr_num pr_state pr_draft pr_url pr_head head_sha common_dir parent_dir

  r_path="$wt"
  r_branch="-"
  r_repo="-"
  r_pr="-"
  r_state="not-ready"
  r_reason=""
  r_target_kb=0
  r_target_h="none"
  r_cargo=""
  r_remove=""

  if [ -d "$wt/target" ]; then
    du_line="$(du -sk "$wt/target" 2>/dev/null)" || du_line=""
    r_target_kb="${du_line%%[!0-9]*}"
    case "$r_target_kb" in
      ''|*[!0-9]*) r_target_kb=0 ;;
    esac
    r_target_h="$(human_kb "$r_target_kb")"
  fi

  if ! top_dir="$(git --no-optional-locks -C "$wt" rev-parse --show-toplevel 2>/dev/null)"; then
    top_dir=""
  fi
  if [ -z "$top_dir" ]; then
    r_reason="not a git work tree"
    return 0
  fi

  gd="$(git --no-optional-locks -C "$wt" rev-parse --path-format=absolute --git-dir 2>/dev/null)" || gd=""
  common_dir="$(git --no-optional-locks -C "$wt" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || common_dir=""
  if [ -z "$gd" ] || [ -z "$common_dir" ]; then
    gd="$(cd -- "$wt" && git --no-optional-locks rev-parse --git-dir 2>/dev/null)" || gd=""
    common_dir="$(cd -- "$wt" && git --no-optional-locks rev-parse --git-common-dir 2>/dev/null)" || common_dir=""
    case "$gd" in /*) ;; *) gd="$wt/$gd" ;; esac
    case "$common_dir" in /*) ;; *) common_dir="$wt/$common_dir" ;; esac
  fi
  gd="$(cd -- "$gd" 2>/dev/null && pwd -P)" || gd=""
  common_dir="$(cd -- "$common_dir" 2>/dev/null && pwd -P)" || common_dir=""
  if [ -z "$gd" ] || [ -z "$common_dir" ] || [ "$gd" = "$common_dir" ]; then
    # The main working tree of a clone; git refuses to remove it.
    if ref="$(git --no-optional-locks -C "$wt" symbolic-ref -q HEAD 2>/dev/null)" &&
       [ -n "$ref" ]; then
      r_branch="${ref#refs/heads/}"
    fi
    r_reason="main working tree"
    return 0
  fi

  if ! ref="$(git --no-optional-locks -C "$wt" symbolic-ref -q HEAD 2>/dev/null)" ||
     [ -z "$ref" ]; then
    r_reason="detached head"
    return 0
  fi
  r_branch="${ref#refs/heads/}"

  if ! st="$(git --no-optional-locks -C "$wt" status --porcelain --untracked-files=all --ignore-submodules=none 2>/dev/null)"; then
    st="unreadable"
  fi
  if [ -n "$st" ]; then
    r_reason="dirty tree"
    return 0
  fi

  if [ "$have_repo_override" -eq 1 ]; then
    r_repo="$repo_override"
  else
    if ! origin_url="$(git --no-optional-locks -C "$wt" remote get-url origin 2>/dev/null)"; then
      origin_url=""
    fi
    if [ -z "$origin_url" ]; then
      r_reason="no origin remote"
      return 0
    fi
    r_repo="$(repo_from_url "$origin_url")"
    if [ -z "$r_repo" ] ||
       ! [[ "$r_repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
      r_repo="-"
      r_reason="unusable origin remote"
      return 0
    fi
  fi

  if ! command -v gh >/dev/null 2>&1; then
    if [ "$gh_missing_noted" -eq 0 ]; then
      printf '%s: gh is unavailable on PATH, reporting the pull request state as not ready\n' \
        "$script" >&2
      gh_missing_noted=1
    fi
    r_reason="gh unavailable"
    return 0
  fi

  if ! gh_json="$(gh pr list --repo "$r_repo" --head "$r_branch" --state all --limit 100 \
    --json number,state,isDraft,url,headRefOid </dev/null 2>/dev/null)"; then
    printf '%s: gh failed for %s (branch %s)\n' "$script" "$r_repo" "$r_branch" >&2
    r_reason="gh failure"
    return 0
  fi
  if [ -z "$gh_json" ]; then
    printf '%s: gh returned nothing for %s (branch %s)\n' \
      "$script" "$r_repo" "$r_branch" >&2
    r_reason="gh failure"
    return 0
  fi

  head_sha="$(git --no-optional-locks -C "$wt" rev-parse HEAD 2>/dev/null)" ||
    head_sha=""
  pr_line="$(printf '%s' "$gh_json" | jq -r --arg head "$head_sha" "$pr_fields_jq" 2>/dev/null)" ||
    pr_line="INVALID"
  case "$pr_line" in
    INVALID)
      printf '%s: gh returned unusable JSON for %s (branch %s)\n' \
        "$script" "$r_repo" "$r_branch" >&2
      r_reason="gh failure"
      return 0
      ;;
    NONE)
      r_reason="no pull request"
      return 0
      ;;
  esac
  pr_num=""
  pr_state=""
  pr_draft=""
  pr_url=""
  pr_head=""
  IFS=$'\t' read -r pr_num pr_state pr_draft pr_url pr_head <<EOF
$pr_line
EOF
  if [ -n "$pr_url" ]; then
    r_pr="#$pr_num $pr_state $pr_url"
  else
    r_pr="#$pr_num $pr_state"
  fi

  case "$pr_state" in
    MERGED|CLOSED) ;;
    OPEN)
      if [ "$pr_draft" = "true" ]; then
        r_reason="draft pull request"
      else
        r_reason="open pull request"
      fi
      return 0
      ;;
    *)
      r_reason="gh failure"
      return 0
      ;;
  esac

  # Ready only when HEAD is exactly the head the pull request recorded. A
  # different HEAD means local commits that were never pushed, or a branch
  # name that was reused after this pull request ended.
  if [ -z "$pr_head" ] || [ -z "$head_sha" ] || [ "$head_sha" != "$pr_head" ]; then
    r_reason="head differs from pull request"
    return 0
  fi

  case "$common_dir" in
    */.git) parent_dir="$(dirname "$common_dir")" ;;
    *) parent_dir="$common_dir" ;;
  esac

  r_state="ready"
  r_cargo="( cd $(shq "$wt") && cargo clean )"
  r_remove="git -C $(shq "$parent_dir") worktree remove $(shq "$wt")"
  return 0
}

print_row_table() {
  if [ -n "${1:-}" ]; then
    printf '%s %s\n' "$1" "$r_path"
  else
    printf 'worktree: %s\n' "$r_path"
  fi
  printf '  branch:        %s\n' "$r_branch"
  if [ "$r_repo" != "-" ]; then
    printf '  repo:          %s\n' "$r_repo"
  fi
  if [ "$r_pr" != "-" ]; then
    printf '  pull request:  %s\n' "$r_pr"
  fi
  printf '  target size:   %s\n' "$r_target_h"
  if [ "$r_state" = "ready" ]; then
    printf '  state:         ready for cleanup\n'
    printf '  cleanup:\n'
    printf '    %s\n' "$r_cargo"
    printf '    %s\n' "$r_remove"
  else
    printf '  state:         not ready: %s\n' "$r_reason"
  fi
}

print_row_tsv() {
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$r_path" "$r_branch" "$r_repo" "$r_pr" "$r_state" \
    "${r_reason:--}" "$r_target_kb" "$r_cargo" "$r_remove"
}

if [ "$have_worktree" -eq 1 ]; then
  wt_phys="$(cd -- "$worktree_arg" 2>/dev/null && pwd -P)" ||
    usage_error "worktree directory not found: $worktree_arg"
  wt_top="$(git --no-optional-locks -C "$wt_phys" rev-parse --show-toplevel 2>/dev/null)" ||
    usage_error "not a git work tree: $worktree_arg"
  report_one "$wt_top"
  if [ "$format" = "tsv" ]; then
    print_row_tsv
  else
    print_row_table ""
  fi
  exit 0
fi

root_phys="$(cd -- "$root_arg" 2>/dev/null && pwd -P)" ||
  usage_error "root directory not found: $root_arg"

if ! git_entries="$(find "$root_phys" \( -name .git -type d -print -prune \) \
  -o \( -name .git -type f -print \) 2>/dev/null)"; then
  usage_error "cannot scan the root directory: $root_arg"
fi

candidates=""

add_candidate() {
  local phys
  if phys="$(cd -- "$1" 2>/dev/null && pwd -P)"; then
    candidates="$candidates$phys"$'\n'
  else
    candidates="$candidates$1"$'\n'
  fi
}

while IFS= read -r entry; do
  [ -n "$entry" ] || continue
  dir="$(dirname "$entry")"
  if [ -f "$entry" ]; then
    # A linked worktree: its .git file points at the parent clone's
    # worktrees directory. Anything else (a submodule) is not a worktree.
    gitdir_line=""
    IFS= read -r gitdir_line < "$entry" || true
    case "$gitdir_line" in
      "gitdir: "*)
        gtarget="${gitdir_line#gitdir: }"
        case "$gtarget" in
          /*) ;;
          *) gtarget="$dir/$gtarget" ;;
        esac
        case "$gtarget" in
          */worktrees/*) add_candidate "$dir" ;;
        esac
        ;;
    esac
  else
    # A clone's own main working tree, plus every worktree it lists that
    # still sits under the root.
    add_candidate "$dir"
    wl="$(git --no-optional-locks -C "$dir" worktree list --porcelain 2>/dev/null)" ||
      wl=""
    while IFS= read -r wline; do
      case "$wline" in
        "worktree "*) ;;
        *) continue ;;
      esac
      wpath="${wline#worktree }"
      case "$wpath" in
        "$root_phys"|"$root_phys"/*) add_candidate "$wpath" ;;
      esac
    done <<EOF
$wl
EOF
  fi
done <<EOF
$git_entries
EOF

worktrees="$(printf '%s' "$candidates" | LC_ALL=C sort -u)"

if [ "$format" = "table" ]; then
  printf 'worktrees under %s\n\n' "$root_phys"
fi

found_count=0
ready_count=0
ready_kb=0
row_index=0

while IFS= read -r wt; do
  [ -n "$wt" ] || continue
  found_count=$((found_count + 1))
  row_index=$((row_index + 1))
  report_one "$wt"
  if [ "$r_state" = "ready" ]; then
    ready_count=$((ready_count + 1))
    ready_kb=$((ready_kb + r_target_kb))
  fi
  if [ "$format" = "tsv" ]; then
    print_row_tsv
  else
    if [ "$row_index" -gt 1 ]; then
      printf '\n'
    fi
    print_row_table "$row_index."
  fi
done <<EOF
$worktrees
EOF

if [ "$found_count" -gt 0 ] && [ "$format" = "table" ]; then
  printf '\n'
fi
if [ "$format" = "tsv" ]; then
  printf 'total\t%s\t%s\t%s\n' "$found_count" "$ready_count" "$ready_kb"
else
  printf 'found %s worktrees, %s ready for cleanup\n' "$found_count" "$ready_count"
  printf 'reclaimable target size (ready worktrees): %s\n' "$(human_kb "$ready_kb")"
fi
exit 0
