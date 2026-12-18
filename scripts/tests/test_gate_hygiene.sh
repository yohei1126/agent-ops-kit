#!/usr/bin/env bash
# Tests for dev-loop-gate hygiene:
# 1. Every --check dispatch branch matches implemented_check_ids (and GATES.md).
# 2. set -u shell scripts guard empty array expansions.
# Bash 3.2 compatible. No network, no secrets.
set -u

script_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$script_dir/../.." && pwd)"
gate="$repo_root/scripts/dev-loop-gate.sh"
gates_md="$repo_root/templates/dev-loop/GATES.md"
fixtures="$script_dir/fixtures/gate-hygiene"

pass=0
fail=0

ok() {
  pass=$((pass + 1))
  printf 'PASS %s\n' "$1"
}

bad() {
  fail=$((fail + 1))
  printf 'FAIL %s: %s\n' "$1" "$2"
}

expect_status() { # NAME EXPECTED ACTUAL OUTPUT
  if [ "$3" -eq "$2" ]; then
    ok "$1"
  else
    bad "$1" "expected status $2, got $3; output: $4"
  fi
}

expect_contains() { # NAME TEXT NEEDLE
  case "$2" in
    *"$3"*) ok "$1" ;;
    *) bad "$1" "output missing [$3]: $2" ;;
  esac
}

expect_not_contains() { # NAME TEXT NEEDLE
  case "$2" in
    *"$3"*) bad "$1" "output should not contain [$3]: $2" ;;
    *) ok "$1" ;;
  esac
}

expect_empty() { # NAME TEXT
  if [ -z "$2" ]; then
    ok "$1"
  else
    bad "$1" "expected no output, got: $2"
  fi
}

implemented_ids_of() {
  local gate_file="$1"
  awk '
    /^[[:space:]]*implemented_check_ids="/ {
      line=$0
      sub(/^[^"]*"/, "", line)
      sub(/".*$/, "", line)
      n=split(line, parts, /[[:space:]]+/)
      for (i=1; i<=n; i++) if (parts[i] != "") print parts[i]
      found=1
      exit
    }
    END { if (!found) exit 1 }
  ' "$gate_file"
}

dispatch_ids_of() {
  local gate_file="$1"
  awk '
    /^[[:space:]]*case[[:space:]]+"\$check_id"[[:space:]]+in[[:space:]]*$/ {
      in_case=1
      count=0
      next
    }
    in_case && /^[[:space:]]*esac([[:space:]]|$)/ {
      in_case=0
      next
    }
    in_case && /^[[:space:]]*[A-Za-z0-9_*|-]+\)/ {
      line=$0
      sub(/^[[:space:]]*/, "", line)
      sub(/\).*/, "", line)
      n=split(line, parts, "|")
      for (i=1; i<=n; i++) {
        gsub(/[[:space:]]/, "", parts[i])
        if (parts[i] != "") labels[++count]=parts[i]
      }
    }
    END {
      for (i=1; i<=count; i++) print labels[i]
    }
  ' "$gate_file"
}

early_dispatch_ids_of() {
  local gate_file="$1"
  awk '
    /^[[:space:]]*if[[:space:]]+\[[[:space:]]+"\$check_id"[[:space:]]+=[[:space:]]+"[^"]+"[[:space:]]+\];[[:space:]]+then[[:space:]]*$/ {
      n=split($0, parts, "\"")
      if (n >= 4) print parts[4]
    }
  ' "$gate_file"
}

gates_md_ids_of() {
  local md_file="$1"
  awk '
    /implemented ids are/ { capture=1 }
    capture {
      line=$0
      while (match(line, /`[^`]+`/)) {
        token=substr(line, RSTART+1, RLENGTH-2)
        rest=substr(line, RSTART+RLENGTH)
        if (token ~ /^[a-z0-9][a-z0-9-]*$/) print token
        if (rest ~ /^\./) capture=0
        line=rest
      }
    }
  ' "$md_file"
}

has_line() { # NEWLINE_SEPARATED_LIST NEEDLE
  printf '%s\n' "$1" | grep -Fxq -- "$2"
}

check_gate_id_drift() {
  local gate_file="$1"
  local md_file="${2:-}"
  local implemented branches early gates_ids id status=0

  if [ ! -f "$gate_file" ]; then
    printf 'gate-id-drift: not a file: %s\n' "$gate_file" >&2
    return 2
  fi

  if ! implemented="$(implemented_ids_of "$gate_file")"; then
    printf 'gate-id-drift: %s: no implemented_check_ids list found\n' "$gate_file" >&2
    return 2
  fi

  branches="$(dispatch_ids_of "$gate_file")"
  early="$(early_dispatch_ids_of "$gate_file")"
  if [ -n "$early" ]; then
    if [ -n "$branches" ]; then
      branches="$branches
$early"
    else
      branches="$early"
    fi
  fi

  while IFS= read -r id; do
    [ -n "$id" ] || continue
    case "$id" in
      '*'|all-offline|all) continue ;;
    esac
    if ! has_line "$implemented" "$id"; then
      printf 'gate-id-drift: --check branch %s in %s is missing from implemented_check_ids\n' "$id" "$gate_file" >&2
      status=1
    fi
  done <<EOF_BRANCHES
$branches
EOF_BRANCHES

  while IFS= read -r id; do
    [ -n "$id" ] || continue
    if ! has_line "$branches" "$id"; then
      printf 'gate-id-drift: implemented_check_ids lists %s but %s has no --check branch\n' "$id" "$gate_file" >&2
      status=1
    fi
  done <<EOF_IMPLEMENTED
$implemented
EOF_IMPLEMENTED

  if [ -n "$md_file" ]; then
    if [ ! -f "$md_file" ]; then
      printf 'gate-id-drift: not a file: %s\n' "$md_file" >&2
      return 2
    fi
    gates_ids="$(gates_md_ids_of "$md_file")"
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      if ! has_line "$gates_ids" "$id"; then
        printf 'gate-id-drift: %s is missing implemented id %s\n' "$md_file" "$id" >&2
        status=1
      fi
    done <<EOF_IMPLEMENTED_MD
$implemented
EOF_IMPLEMENTED_MD
    while IFS= read -r id; do
      [ -n "$id" ] || continue
      if ! has_line "$implemented" "$id"; then
        printf 'gate-id-drift: %s lists id %s not in implemented_check_ids\n' "$md_file" "$id" >&2
        status=1
      fi
    done <<EOF_GATES_MD
$gates_ids
EOF_GATES_MD
  fi

  return "$status"
}

scan_array_file() {
  local file="$1"

  if [ ! -f "$file" ]; then
    printf 'gate-array-lint: not a file: %s\n' "$file" >&2
    return 2
  fi

  awk -v file="$file" '
    BEGIN {
      sq = "\047"
      array_re = "\\$\\{[A-Za-z_][A-Za-z0-9_]*\\[[@*]\\]\\}"
      guard_re = "\\$\\{[A-Za-z_][A-Za-z0-9_]*\\[[@*]\\][+]\"?\\$\\{[A-Za-z_][A-Za-z0-9_]*\\[[@*]\\]\\}\"?\\}"
      length_re = "\\$\\{#[A-Za-z_][A-Za-z0-9_]*\\[[@*]\\]\\}"
      set_u_re = "(^|[;[:space:]])set[[:space:]]+-[A-Za-z]*u[A-Za-z]*([[:space:]]|;|$)|(^|[;[:space:]])set[[:space:]]+-o[[:space:]]+nounset"
    }
    function without_single_quotes(text,   i, c, out) {
      out = ""
      for (i = 1; i <= length(text); i++) {
        c = substr(text, i, 1)
        if (in_single) {
          if (c == sq) {
            in_single = 0
          }
          continue
        }
        if (c == "\\") {
          out = out c
          if (i < length(text)) {
            i++
            out = out substr(text, i, 1)
          }
          continue
        }
        if (c == sq && (i == 1 || substr(text, i - 1, 1) !~ /[[:alnum:]_]/)) {
          in_single = 1
          continue
        }
        out = out c
      }
      return out
    }
    {
      line = without_single_quotes($0)
      if (line ~ /^[[:space:]]*(#|$)/) {
        lines[NR] = ""
        next
      }
      if (line ~ set_u_re) {
        uses_set_u = 1
      }
      lines[NR] = line
    }
    END {
      if (!uses_set_u) {
        exit 0
      }
      for (lineno = 1; lineno <= NR; lineno++) {
        remaining = lines[lineno]
        gsub(guard_re, "", remaining)
        gsub(length_re, "", remaining)
        while (match(remaining, array_re)) {
          token = substr(remaining, RSTART, RLENGTH)
          body = substr(token, 3, length(token) - 3)
          name = body
          sub(/\[[@*]\]$/, "", name)
          kind = substr(body, index(body, "[") + 1, 1)
          safe = sprintf("${%s[%s]+\"${%s[%s]}\"}", name, kind, name, kind)
          printf "%s:%d: unguarded array expansion %s; use %s (the ${arr[@]+\"${arr[@]}\"} idiom)\n", file, lineno, token, safe
          hits++
          remaining = substr(remaining, RSTART + RLENGTH)
        }
      }
      exit(hits ? 1 : 0)
    }
  ' "$file"
}

scan_array_tree() {
  local dir="$1"
  local status=0 file
  if [ ! -d "$dir" ]; then
    printf 'gate-array-lint: not a directory: %s\n' "$dir" >&2
    return 2
  fi
  while IFS= read -r file; do
    [ -n "$file" ] || continue
    scan_array_file "$file" || status=1
  done <<EOF_FILES
$(find "$dir" -type f -name '*.sh' | sort)
EOF_FILES
  return "$status"
}

printf '== repository gate ID drift ==\n'
out="$(check_gate_id_drift "$gate" "$gates_md" 2>&1)"
status=$?
expect_status "1: repository gate IDs match implemented list and GATES.md" 0 "$status" "$out"
expect_empty "1: no gate ID drift output" "$out"

printf '== repository set -u array guard lint ==\n'
out="$(scan_array_tree "$repo_root/scripts" 2>&1)"
status=$?
expect_status "2: repository shell scripts guard empty arrays" 0 "$status" "$out"
expect_empty "2: no unguarded array output" "$out"

printf '== fixture gate ID drift ==\n'
out="$(check_gate_id_drift "$fixtures/gate-clean.sh" 2>&1)"
status=$?
expect_status "3: clean fixture gate passes" 0 "$status" "$out"
expect_empty "3: clean fixture gate has no output" "$out"

out="$(check_gate_id_drift "$fixtures/gate-branch-extra.sh" 2>&1)"
status=$?
expect_status "4: dispatch branch absent from list fails" 1 "$status" "$out"
expect_contains "4: failure names the missing ID" "$out" "gamma-check"

out="$(check_gate_id_drift "$fixtures/gate-list-extra.sh" 2>&1)"
status=$?
expect_status "5: listed ID with no branch fails" 1 "$status" "$out"
expect_contains "5: failure names the ID with no branch" "$out" "beta-check"

out="$(check_gate_id_drift "$fixtures/gate-clean.sh" "$fixtures/gates-drift.md" 2>&1)"
status=$?
expect_status "6: GATES.md drift fails" 1 "$status" "$out"
expect_contains "6: GATES.md failure names the missing ID" "$out" "beta-check"

printf '== fixture array guard lint ==\n'
out="$(scan_array_file "$fixtures/array-clean.sh" 2>&1)"
status=$?
expect_status "7: clean array fixture passes" 0 "$status" "$out"
expect_empty "7: clean array fixture has no output" "$out"

out="$(scan_array_file "$fixtures/array-unguarded.txt" 2>&1)"
status=$?
expect_status "8: unguarded array fixture fails" 1 "$status" "$out"
expect_contains "8: failure names file and line" "$out" "$fixtures/array-unguarded.txt:5:"
expect_contains "8: failure names second file line" "$out" "$fixtures/array-unguarded.txt:6:"
# shellcheck disable=SC2016
expect_contains "8: failure names safe idiom" "$out" '${arr[@]+"${arr[@]}"}'
# shellcheck disable=SC2016
expect_contains "8: failure names actual safe form" "$out" '${items[@]+"${items[@]}"}'
expect_not_contains "8: guarded form is not flagged" "$out" "$fixtures/array-unguarded.txt:7:"
expect_not_contains "8: length form is not flagged" "$out" "$fixtures/array-unguarded.txt:8:"
expect_not_contains "8: comment is not flagged" "$out" "$fixtures/array-unguarded.txt:9:"

out="$(scan_array_file "$fixtures/array-no-set-u.txt" 2>&1)"
status=$?
expect_status "9: file without set -u passes" 0 "$status" "$out"
expect_empty "9: file without set -u has no output" "$out"

printf '\n%d passed, %d failed\n' "$pass" "$fail"
if [ "$fail" -ne 0 ]; then
  exit 1
fi
exit 0
