#!/usr/bin/env bash
# Unsafe-code scan for scripts/rust-verify.sh. Sourced, never run on its own.
# Skips target/, .git/, and .agent-ops-kit/ (the workflow's own checkout).
# Heuristic and line based: a trailing // comment is ignored, block comments and
# string literals are not parsed, so a line that mentions the word unsafe in a
# string fails closed and needs rewording.
set -u

# rust_unsafe_scan DIR POLICY
# forbid: any unsafe keyword in code fails.
# document: each unsafe keyword needs SAFETY: or # Safety on the same line or
# within the three lines above it.
# Prints one line per finding and returns 1 when there is any.
rust_unsafe_scan() {
  local dir="$1"
  local policy="$2"
  local file bad=0 out

  while IFS= read -r file; do
    [ -n "$file" ] || continue
    out="$(awk -v policy="$policy" '
      FNR == 1 { p1 = ""; p2 = ""; p3 = "" }
      {
        line = $0
        code = line
        sub(/\/\/.*$/, "", code)
        if (code ~ /(^|[^A-Za-z0-9_])unsafe([^A-Za-z0-9_]|$)/) {
          if (policy == "forbid") {
            printf "%s:%d: unsafe code is not allowed\n", FILENAME, FNR
          } else if (line !~ /SAFETY:|# Safety/ && p1 !~ /SAFETY:|# Safety/ \
                     && p2 !~ /SAFETY:|# Safety/ && p3 !~ /SAFETY:|# Safety/) {
            printf "%s:%d: unsafe without a SAFETY: comment\n", FILENAME, FNR
          }
        }
        p3 = p2; p2 = p1; p1 = line
      }
    ' "$file")"
    if [ -n "$out" ]; then
      printf '%s\n' "$out" >&2
      bad=1
    fi
  done <<EOF
$(find "$dir" \( -name target -o -name .git -o -name .agent-ops-kit \) -prune -o -type f -name '*.rs' -print | sort)
EOF
  return "$bad"
}
