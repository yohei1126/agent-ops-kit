#!/usr/bin/env bash
# child-env named check for scripts/dev-loop-gate.sh.
# Sourced by the gate script, never run on its own. It expects row(), repo,
# and strict from the caller.
#
# Fails when a tracked shell script runs curl with a credential and without -q
# as the first curl argument. A credential is an authorization or API-key
# header, a token, key, secret, or password word, a user option, or a curl
# config file (-K or --config), which can carry the credential indirectly.
# Without -q, curl reads the user's ~/.curlrc first, which can add or change
# what a token-bearing request sends.
set -u

repo="${repo:-}"
strict="${strict:-0}"

child_env_hits=0

# child_env_curl_hits <path>
# Prints the first line number of every logical line (backslash continuations
# joined) that runs a credential-carrying curl without -q or --disable as the
# first argument.
child_env_curl_hits() {
  LC_ALL=C awk '
    function flush(   seg, rest, first, low, cred) {
      if (buf == "") return
      line = buf
      buf = ""
      if (line ~ /^[ \t]*#/) return
      rest = line
      while (match(rest, /(^|[^A-Za-z0-9_.\/-])curl[ \t]+[-"$'"'"']/)) {
        seg = substr(rest, RSTART + RLENGTH - 1)
        rest = substr(rest, RSTART + RLENGTH)
        first = seg
        sub(/[ \t].*$/, "", first)
        low = tolower(seg)
        cred = (low ~ /authorization|bearer|api[-_]?key|token|secret|password|passwd/) ||
          (seg ~ /(^|[ \t])(-K|--config|-u|--user|--oauth2-bearer)([ \t=]|$)/)
        if (cred && first != "-q" && first != "--disable") {
          print start
          return
        }
      }
    }
    {
      if (buf == "") start = NR
      cur = $0
      if (cur ~ /\\[ \t]*$/) {
        sub(/\\[ \t]*$/, "", cur)
        buf = buf cur " "
        next
      }
      buf = buf cur
      flush()
    }
    END { flush() }
  ' "$1"
}

run_child_env() {
  local checked=0
  local path lineno state

  child_env_hits=0

  row Gate Name Status Action
  row ---- ------------------------------ ------ ------

  while IFS= read -r -d '' path; do
    [ -f "$repo/$path" ] || continue
    case "$path" in
      *.sh) ;;
      *)
        if ! head -n 1 "$repo/$path" 2>/dev/null | grep -Eq '^#!.*(bash|/sh)([[:space:]]|$)'; then
          continue
        fi
        ;;
    esac
    checked=$((checked + 1))
    while IFS= read -r lineno; do
      [ -n "$lineno" ] || continue
      row CE "$path:$lineno" FAIL "curl carries a credential without -q as its first argument; add -q so ~/.curlrc cannot change the request"
      child_env_hits=$((child_env_hits + 1))
    done < <(child_env_curl_hits "$repo/$path")
  done < <(git -C "$repo" ls-files -z)

  if [ "$child_env_hits" -gt 0 ]; then
    state=FAIL
  else
    state=PASS
  fi
  row CE child-env "$state" "$checked scripts, $child_env_hits hits"

  if [ "$child_env_hits" -gt 0 ] && [ "$strict" = 1 ]; then
    return 1
  fi
  return 0
}
