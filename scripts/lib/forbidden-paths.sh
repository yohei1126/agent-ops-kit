# shellcheck shell=bash
# forbidden-paths.sh: shared NUL-delimited path-list matching helpers.
# Compatible with macOS bash 3.2 and Linux bash 5.

# Print the newline-decoded paths in a NUL-delimited path list that match an
# extended regular expression. This deliberately preserves the historical
# newline-list matching behavior used by callers; use
# forbidden_paths_have_control_chars as well when a path may itself contain a
# newline or another control character.
forbidden_paths_matching_ere() {
  # <NUL-delimited path list file> <extended regular expression>
  tr '\0' '\n' <"$1" | grep -E -e "$2" || true
}

# Return success when the NUL-delimited path list contains any control
# character other than the NUL delimiters themselves.
forbidden_paths_have_control_chars() {
  # <NUL-delimited path list file>
  [ "$(tr -d '\0' <"$1" | tr -dc '[:cntrl:]' | wc -c | tr -d ' ')" != 0 ]
}
