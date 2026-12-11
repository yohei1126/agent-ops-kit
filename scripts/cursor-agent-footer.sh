#!/usr/bin/env bash
# Strip the pull request body markers, the footer block, and the redundant
# Co-authored-by trailer that Cursor cloud agents leave behind.
#
# The default is read-only: text comes in on stdin or from a file and the
# cleaned text goes to stdout. The only writes are the two explicit forms:
# the git `commit-msg` hook form edits the commit message file it is given,
# before the commit exists, and --pr with --apply updates one pull request
# body through gh. This script never rewrites commit history: it never
# pushes, rebases, amends, filters, or resets commits, and it never labels,
# comments on, marks ready, merges, or closes a pull request.
set -euo pipefail

script="cursor-agent-footer"

usage() {
  cat <<'USAGE'
Usage: scripts/cursor-agent-footer.sh [--file PATH] [--author-email EMAIL]
                                       [--check]
       scripts/cursor-agent-footer.sh MSGFILE [--author-email EMAIL]
                                       [--check]
       scripts/cursor-agent-footer.sh --commit-msg MSGFILE
                                       [--author-email EMAIL] [--check]
       scripts/cursor-agent-footer.sh --pr N --repo OWNER/REPO
                                       [--author-email EMAIL] [--check]
                                       [--apply]

Strip the markers, the footer block, and the redundant trailer that Cursor
cloud agents add to pull request bodies and commit messages.

Modes:
  stdin (default)  Reads the text from stdin and prints the cleaned text to
                   stdout. Nothing is written anywhere.
  --file PATH      Reads PATH and prints the cleaned text to stdout. The
                   file itself is never modified.
  MSGFILE          The git `commit-msg` hook form: the hook receives the
                   commit message file as its first argument, and the
                   message file is cleaned in place, before the commit
                   exists. --commit-msg MSGFILE is the same form spelled
                   out. Warning: a bare positional MSGFILE is edited in
                   place too, because the hook receives the message file
                   that way and the two cannot be told apart. To clean a file
                   to stdout without modifying it, use --file PATH.
                   When the author identity cannot be read there,
                   trailers are kept and a note is printed.
  --pr N with      Reads one pull request body with gh and prints the
  --repo S/R       cleaned body. Nothing is written to GitHub unless
                   --apply is also given.

Options:
  --check          Print each finding with its line number instead of
                   cleaning. Exits 1 when the text holds a body marker, a
                   footer block, or a trailer that names the author, 0
                   otherwise. Never writes.
  --apply          With --pr: update the pull request body. This is the
                   only flag that writes to GitHub.
  --author-email EMAIL   The author email for the trailer comparison.
                   Without it, trailers are kept and only reported. In the
                   hook form the author email comes from git var
                   GIT_AUTHOR_IDENT when this flag is absent.

What gets removed:
  - A line that is exactly the CURSOR_AGENT_PR_BODY_BEGIN or the
    CURSOR_AGENT_PR_BODY_END HTML comment, wherever it appears. Content
    between the markers is never touched, so an unbalanced marker only
    loses its own line.
  - A line that starts with a div and carries cursor.com links with
    cursor_ref=pr_footer: the cloud-agent footer block.
  - A Co-authored-by trailer in the last paragraph whose email matches the
    author email, ignoring letter case and a leading numeric prefix on a
    noreply address. A trailer naming someone else is kept, and a trailer
    outside the last paragraph is kept as body text.
  - When something is removed, blank lines left over at the start or the
    end collapse, and the result ends with exactly one newline. Text with
    none of the above comes out byte-for-byte unchanged, including
    intentional trailing content such as Closes #N.
  - In the hook form, comment lines and the scissors line stay intact.

Before --apply writes a pull request body, the body is read again and the
write is refused when it changed in between. The cleaned body goes to GitHub
through gh pr edit and a body file, never on the command line.

This script never rewrites commit history, never pushes, and never installs
itself as a hook. Install the hook by hand: copy or symlink it to
.git/hooks/commit-msg, or point core.hooksPath at a directory that holds
such a link. When a commit-msg hook already exists, do not overwrite it;
review it and call this script from it instead.

Exit codes: 0 cleaned, checked clean, dry run, or the pull request body was
updated (or needed no update), 1 --check found something, or --apply refused
because the body changed while it was being read, 2 usage error or missing
awk or jq, 3 gh is missing or a gh read or write failed.
USAGE
}

usage_error() {
  printf '%s: %s\n' "$script" "$1" >&2
  exit 2
}

# Report the cloud-agent artifacts in a text, one line per finding on
# stdout, plus note lines for trailers that could not be judged.
# Vars: aemail (author email; an empty value keeps trailers unjudged),
#       hookmode ("1" protects the lines that git's own cleanup removes
#       from a commit message).
scan_prog="$(cat <<'AWK'
function norm_email(e,   t) {
  t = tolower(e)
  if (match(t, "^[0-9][0-9]*" plre)) {
    t = substr(t, RLENGTH + 1)
  }
  return t
}
function strip_cr(s) {
  if (length(s) > 0 && substr(s, length(s)) == cr) {
    return substr(s, 1, length(s) - 1)
  }
  return s
}
function trim_ws(s) {
  sub("^" ws "+", "", s)
  sub(ws "+$", "", s)
  return s
}
function is_blank(s) { return trim_ws(strip_cr(s)) == "" }
function is_comment(s) { return substr(strip_cr(s), 1, 1) == "#" }
function marker_kind(s,   t) {
  t = trim_ws(strip_cr(s))
  if (t == "<!-- CURSOR_AGENT_PR_BODY_BEGIN -->") return "BEGIN"
  if (t == "<!-- CURSOR_AGENT_PR_BODY_END -->") return "END"
  return ""
}
function is_marker(s) { return marker_kind(s) != "" }
function is_footer(s,   t) {
  t = trim_ws(strip_cr(s))
  if (substr(t, 1, 4) != "<div") return 0
  if (index(t, "cursor_ref=pr_footer") == 0) return 0
  if (index(t, "cursor.com/agents/") > 0) return 1
  return index(t, "cursor.com/background-agent") > 0
}
function is_trailer(s) {
  return strip_cr(s) ~ ("^" ws "*Co-authored-by:")
}
function trailer_email(s,   t) {
  t = strip_cr(s)
  if (match(t, "<[^<>]*>")) {
    return substr(t, RSTART + 1, RLENGTH - 2)
  }
  return ""
}
function class_of(s) {
  if (is_blank(s)) return "blank"
  if (hookmode == "1" && is_comment(s)) return "comment"
  if (is_marker(s)) return "marker"
  if (is_footer(s)) return "footer"
  if (is_trailer(s)) return "trailer"
  return "text"
}
BEGIN {
  cr = sprintf("%c", 13)
  sp = sprintf("%c", 32)
  tb = sprintf("%c", 9)
  plre = sprintf("\\%c", 43)
  ws = sprintf("[%c%c]", sp, tb)
  n = 0
  if (aemail != "") aemail = norm_email(aemail)
}
{
  n++
  raw[n] = $0
}
END {
  if (n == 0) exit 0
  for (i = 1; i <= n; i++) cls[i] = class_of(raw[i])
  last = 0
  for (i = n; i >= 1; i--) {
    if (cls[i] == "blank") continue
    if (hookmode == "1" && cls[i] == "comment") continue
    last = i
    break
  }
  first = last
  while (first > 1) {
    if (cls[first - 1] == "blank") break
    if (hookmode == "1" && cls[first - 1] == "comment") break
    first--
  }
  for (i = 1; i <= n; i++) {
    if (cls[i] == "marker") {
      printf "line %d: cloud-agent body marker (%s)\n", i, marker_kind(raw[i])
      continue
    }
    if (cls[i] == "footer") {
      printf "line %d: cloud-agent footer block (cursor.com links with cursor_ref=pr_footer)\n", i
      continue
    }
    if (cls[i] != "trailer") continue
    if (first == 0 || i < first || i > last) continue
    if (aemail != "" && norm_email(trailer_email(raw[i])) == aemail) {
      printf "line %d: co-authored-by trailer names the author\n", i
    } else if (aemail == "") {
      printf "note: line %d: co-authored-by trailer present (kept; no author email to compare)\n", i
    }
  }
}
AWK
)"

# Print the cleaned text on stdout. The caller runs this only after the
# scan found something, so the pass-through path is a defensive fallback.
# Vars: aemail, hookmode, same meaning as in the scan program.
clean_prog="$(cat <<'AWK'
function norm_email(e,   t) {
  t = tolower(e)
  if (match(t, "^[0-9][0-9]*" plre)) {
    t = substr(t, RLENGTH + 1)
  }
  return t
}
function strip_cr(s) {
  if (length(s) > 0 && substr(s, length(s)) == cr) {
    return substr(s, 1, length(s) - 1)
  }
  return s
}
function trim_ws(s) {
  sub("^" ws "+", "", s)
  sub(ws "+$", "", s)
  return s
}
function is_blank(s) { return trim_ws(strip_cr(s)) == "" }
function is_comment(s) { return substr(strip_cr(s), 1, 1) == "#" }
function marker_kind(s,   t) {
  t = trim_ws(strip_cr(s))
  if (t == "<!-- CURSOR_AGENT_PR_BODY_BEGIN -->") return "BEGIN"
  if (t == "<!-- CURSOR_AGENT_PR_BODY_END -->") return "END"
  return ""
}
function is_marker(s) { return marker_kind(s) != "" }
function is_footer(s,   t) {
  t = trim_ws(strip_cr(s))
  if (substr(t, 1, 4) != "<div") return 0
  if (index(t, "cursor_ref=pr_footer") == 0) return 0
  if (index(t, "cursor.com/agents/") > 0) return 1
  return index(t, "cursor.com/background-agent") > 0
}
function is_trailer(s) {
  return strip_cr(s) ~ ("^" ws "*Co-authored-by:")
}
function trailer_email(s,   t) {
  t = strip_cr(s)
  if (match(t, "<[^<>]*>")) {
    return substr(t, RSTART + 1, RLENGTH - 2)
  }
  return ""
}
function class_of(s) {
  if (is_blank(s)) return "blank"
  if (hookmode == "1" && is_comment(s)) return "comment"
  if (is_marker(s)) return "marker"
  if (is_footer(s)) return "footer"
  if (is_trailer(s)) return "trailer"
  return "text"
}
BEGIN {
  cr = sprintf("%c", 13)
  sp = sprintf("%c", 32)
  tb = sprintf("%c", 9)
  plre = sprintf("\\%c", 43)
  ws = sprintf("[%c%c]", sp, tb)
  n = 0
  if (aemail != "") aemail = norm_email(aemail)
}
{
  n++
  raw[n] = $0
}
END {
  if (n == 0) exit 0
  for (i = 1; i <= n; i++) cls[i] = class_of(raw[i])
  last = 0
  for (i = n; i >= 1; i--) {
    if (cls[i] == "blank") continue
    if (hookmode == "1" && cls[i] == "comment") continue
    last = i
    break
  }
  first = last
  while (first > 1) {
    if (cls[first - 1] == "blank") break
    if (hookmode == "1" && cls[first - 1] == "comment") break
    first--
  }
  if (aemail != "" && last > 0) {
    for (i = first; i <= last; i++) {
      if (cls[i] == "trailer" && norm_email(trailer_email(raw[i])) == aemail) {
        cls[i] = "droptrailer"
      }
    }
  }
  want = 0
  for (i = 1; i <= n; i++) {
    if (cls[i] == "marker" || cls[i] == "footer" || cls[i] == "droptrailer") {
      want = 1
    }
  }
  if (want == 0) {
    for (i = 1; i <= n; i++) print raw[i]
    exit 0
  }
  k = 0
  for (i = 1; i <= n; i++) {
    if (cls[i] == "marker" || cls[i] == "footer" || cls[i] == "droptrailer") {
      continue
    }
    k++
    kl[k] = raw[i]
    kc[k] = cls[i]
  }
  if (k == 0) exit 0
  f0 = 0
  for (i = 1; i <= n; i++) {
    if (cls[i] == "blank") continue
    if (hookmode == "1" && cls[i] == "comment") continue
    f0 = i
    break
  }
  start = 1
  if (f0 > 0 && cls[f0] == "marker") {
    while (start <= k && kc[start] == "blank") start++
  }
  l0 = 0
  for (i = n; i >= 1; i--) {
    if (cls[i] == "blank") continue
    if (hookmode == "1" && cls[i] == "comment") continue
    l0 = i
    break
  }
  trim_tail = 0
  if (l0 > 0 && (cls[l0] == "marker" || cls[l0] == "footer" ||
                 cls[l0] == "droptrailer")) {
    trim_tail = 1
  }
  if (trim_tail == 1) {
    for (j = k; j >= start; j--) {
      if (kc[j] == "blank") {
        kdrop[j] = 1
        continue
      }
      if (hookmode == "1" && kc[j] == "comment") continue
      break
    }
    for (j = start; j <= k; j++) {
      if (kdrop[j] == 1) continue
      print kl[j]
    }
  } else {
    for (j = start; j <= k; j++) print kl[j]
  }
}
AWK
)"

file_arg=""
have_file=0
commit_msg_arg=""
have_commit_msg=0
pr_arg=""
have_pr=0
repo_arg=""
have_repo=0
apply=0
check=0
author_email=""
have_author_email=0
bare_positional=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --file)
      [ "$#" -ge 2 ] || usage_error "--file needs a path"
      file_arg="$2"
      have_file=1
      shift 2
      ;;
    --file=*)
      file_arg="${1#--file=}"
      have_file=1
      shift
      ;;
    --commit-msg)
      [ "$#" -ge 2 ] || usage_error "--commit-msg needs a path"
      commit_msg_arg="$2"
      have_commit_msg=1
      shift 2
      ;;
    --commit-msg=*)
      commit_msg_arg="${1#--commit-msg=}"
      have_commit_msg=1
      shift
      ;;
    --pr)
      [ "$#" -ge 2 ] || usage_error "--pr needs a number"
      pr_arg="$2"
      have_pr=1
      shift 2
      ;;
    --pr=*)
      pr_arg="${1#--pr=}"
      have_pr=1
      shift
      ;;
    --repo)
      [ "$#" -ge 2 ] || usage_error "--repo needs an owner/repo value"
      repo_arg="$2"
      have_repo=1
      shift 2
      ;;
    --repo=*)
      repo_arg="${1#--repo=}"
      have_repo=1
      shift
      ;;
    --author-email)
      [ "$#" -ge 2 ] || usage_error "--author-email needs an address"
      author_email="$2"
      have_author_email=1
      shift 2
      ;;
    --author-email=*)
      author_email="${1#--author-email=}"
      have_author_email=1
      shift
      ;;
    --apply)
      apply=1
      shift
      ;;
    --check)
      check=1
      shift
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        [ "$have_commit_msg" -eq 0 ] || usage_error "only one message file is allowed"
        commit_msg_arg="$1"
        have_commit_msg=1
        bare_positional=1
        shift
      done
      ;;
    -*)
      usage_error "unknown argument: $1"
      ;;
    *)
      [ "$have_commit_msg" -eq 0 ] || usage_error "only one message file is allowed"
      commit_msg_arg="$1"
      have_commit_msg=1
      bare_positional=1
      shift
      ;;
  esac
done

if [ "$have_file" -eq 1 ] && [ "$have_commit_msg" -eq 1 ]; then
  usage_error "--file and a commit message file cannot be combined"
fi
if [ "$have_pr" -eq 1 ]; then
  if [ "$have_file" -eq 1 ] || [ "$have_commit_msg" -eq 1 ]; then
    usage_error "--pr cannot be combined with text input"
  fi
  [ "$have_repo" -eq 1 ] || usage_error "--pr needs --repo OWNER/REPO"
else
  if [ "$have_repo" -eq 1 ]; then
    usage_error "--repo is only used with --pr"
  fi
  if [ "$apply" -eq 1 ]; then
    usage_error "--apply needs --pr"
  fi
fi
if [ "$apply" -eq 1 ] && [ "$check" -eq 1 ]; then
  usage_error "--apply and --check cannot be combined"
fi

if [ "$have_pr" -eq 1 ]; then
  case "$pr_arg" in
    ''|*[!0-9]*|0) usage_error "--pr must be a positive integer: $pr_arg" ;;
  esac
fi
if [ "$have_repo" -eq 1 ]; then
  if ! [[ "$repo_arg" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]]; then
    usage_error "--repo must be owner/repo: $repo_arg"
  fi
fi
if [ "$have_author_email" -eq 1 ]; then
  if ! [[ "$author_email" =~ ^[^[:space:]@]+@[^[:space:]@]+$ ]]; then
    usage_error "--author-email must be one address: $author_email"
  fi
fi

work_tmp=""
trap 'if [ -n "$work_tmp" ]; then rm -rf "$work_tmp" || :; fi' EXIT
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/cursor-agent-footer.XXXXXX")"

command -v awk >/dev/null 2>&1 || usage_error "awk is required"

scan_file="$work_tmp/scan.txt"
notes=""
findings=""
findings_count=0
hookmode=0

print_notes() {
  if [ -n "$notes" ]; then
    printf '%s\n' "$notes" >&2
  fi
}

print_findings() {
  if [ -n "$findings" ]; then
    printf '%s\n' "$findings"
  fi
}

# Scan one text file and fill notes, findings, and findings_count.
run_scan_on() {
  if ! awk -v aemail="${author_email:-}" -v hookmode="$hookmode" \
       "$scan_prog" "$1" > "$scan_file"; then
    printf '%s: the scan failed\n' "$script" >&2
    exit 2
  fi
  notes="$(grep '^note: ' "$scan_file" || true)"
  findings="$(grep -v '^note: ' "$scan_file" || true)"
  findings_count="$(grep -c -v '^note: ' "$scan_file" || true)"
}

# Pull request mode: read the body with gh, then print, check, or apply.
if [ "$have_pr" -eq 1 ]; then
  command -v gh >/dev/null 2>&1 || {
    printf '%s: gh is required on PATH\n' "$script" >&2
    exit 3
  }
  command -v jq >/dev/null 2>&1 || usage_error "jq is required"

  fetch_body() {
    local out="$1"
    local json
    if ! json="$(gh pr view "$pr_arg" --repo "$repo_arg" --json body \
      </dev/null 2>"$work_tmp/gh.err")"; then
      printf '%s: gh failed to read pull request %s in %s\n' \
        "$script" "$pr_arg" "$repo_arg" >&2
      cat "$work_tmp/gh.err" >&2
      exit 3
    fi
    if ! printf '%s\n' "$json" | jq -rj '.body // ""' > "$out" 2>/dev/null; then
      printf '%s: gh returned unusable JSON for pull request %s\n' \
        "$script" "$pr_arg" >&2
      exit 3
    fi
  }

  body_first="$work_tmp/body-first.txt"
  fetch_body "$body_first"
  run_scan_on "$body_first"

  if [ "$check" -eq 1 ]; then
    print_notes
    print_findings
    if [ "$findings_count" -eq 0 ]; then
      exit 0
    fi
    exit 1
  fi

  if [ "$findings_count" -eq 0 ]; then
    printf '%s: pull request %s body: nothing to clean\n' \
      "$script" "$pr_arg" >&2
    cat "$body_first"
    exit 0
  fi

  body_clean="$work_tmp/body-clean.txt"
  if ! awk -v aemail="${author_email:-}" -v hookmode="$hookmode" \
       "$clean_prog" "$body_first" > "$body_clean"; then
    printf '%s: the clean failed\n' "$script" >&2
    exit 2
  fi

  if [ "$apply" -eq 0 ]; then
    print_notes
    printf '%s: pull request %s body: %s finding(s); dry run, nothing written (pass --apply to update)\n' \
      "$script" "$pr_arg" "$findings_count" >&2
    cat "$body_clean"
    exit 0
  fi

  body_reread="$work_tmp/body-reread.txt"
  fetch_body "$body_reread"
  if ! cmp -s "$body_first" "$body_reread"; then
    printf '%s: the pull request %s body changed while it was being read; nothing was written, re-run the command\n' \
      "$script" "$pr_arg" >&2
    exit 1
  fi

  if cmp -s "$body_first" "$body_clean"; then
    printf '%s: pull request %s body unchanged after cleaning; nothing was written\n' \
      "$script" "$pr_arg" >&2
    exit 0
  fi

  if ! gh pr edit "$pr_arg" --repo "$repo_arg" --body-file "$body_clean" \
       </dev/null > "$work_tmp/edit.out" 2>"$work_tmp/edit.err"; then
    printf '%s: gh failed to update pull request %s in %s\n' \
      "$script" "$pr_arg" "$repo_arg" >&2
    cat "$work_tmp/edit.err" >&2
    exit 3
  fi
  printf '%s: pull request %s body updated (%s finding(s) removed)\n' \
    "$script" "$pr_arg" "$findings_count"
  exit 0
fi

# Text and hook modes.
if [ "$have_commit_msg" -eq 1 ]; then
  hookmode=1
  [ -f "$commit_msg_arg" ] ||
    usage_error "commit message file not found: $commit_msg_arg"
  [ -r "$commit_msg_arg" ] ||
    usage_error "commit message file is not readable: $commit_msg_arg"
  if [ "$have_author_email" -eq 0 ]; then
    if ident="$(git var GIT_AUTHOR_IDENT 2>/dev/null)"; then
      author_email="$(printf '%s\n' "$ident" |
        sed -n 's/.*<\(.*\)>.*/\1/p')"
    else
      printf '%s: cannot read the author identity; co-authored-by trailers are kept\n' \
        "$script" >&2
    fi
  fi
fi

scan_input=""
if [ "$have_file" -eq 1 ]; then
  [ -f "$file_arg" ] || usage_error "input file not found: $file_arg"
  [ -r "$file_arg" ] || usage_error "input file is not readable: $file_arg"
  scan_input="$file_arg"
elif [ "$have_commit_msg" -eq 1 ]; then
  scan_input="$commit_msg_arg"
else
  scan_input="$work_tmp/stdin.txt"
  cat > "$scan_input"
fi
run_scan_on "$scan_input"

if [ "$check" -eq 1 ]; then
  print_notes
  print_findings
  if [ "$findings_count" -eq 0 ]; then
    exit 0
  fi
  exit 1
fi

if [ "$findings_count" -eq 0 ]; then
  print_notes
  cat "$scan_input"
  exit 0
fi

if [ "$have_commit_msg" -eq 0 ]; then
  print_notes
  awk -v aemail="${author_email:-}" -v hookmode="$hookmode" \
    "$clean_prog" "$scan_input"
  exit 0
fi

clean_file="$work_tmp/clean-msg.txt"
if ! awk -v aemail="${author_email:-}" -v hookmode="$hookmode" \
     "$clean_prog" "$commit_msg_arg" > "$clean_file"; then
  printf '%s: the clean failed\n' "$script" >&2
  exit 2
fi
if cmp -s "$commit_msg_arg" "$clean_file"; then
  exit 0
fi
if [ "$bare_positional" -eq 1 ] && [ "${0##*/}" != "commit-msg" ]; then
  printf '%s: warning: %s is a bare positional argument, treated as a commit-msg hook message file and edited in place; use --file PATH to clean a file to stdout without modifying it\n' \
    "$script" "$commit_msg_arg" >&2
fi
mv -f "$clean_file" "$commit_msg_arg"
printf '%s: cleaned the commit message (%s finding(s) removed)\n' \
  "$script" "$findings_count" >&2
exit 0
