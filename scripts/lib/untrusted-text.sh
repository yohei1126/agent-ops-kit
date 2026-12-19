#!/usr/bin/env bash
# Format untrusted text for commit and pull request bodies.
# Compatible with macOS bash 3.2 and Linux bash 5.

untrusted_text_usage() {
  cat <<'USAGE'
Usage: scripts/lib/untrusted-text.sh indent
       scripts/lib/untrusted-text.sh --help

indent reads standard input and prefixes every line with four spaces, including
blank lines and a final line without a newline. This makes the complete input an
indented code block. Backtick and tilde fence markers therefore cannot open or
close a fenced code block, including after blank lines.

When sourced, this file provides untrusted_text_indent, which reads standard
input and writes the same indented form.
USAGE
}

untrusted_text_indent() {
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    printf '    %s\n' "$line"
  done
}

untrusted_text_main() {
  case "${1:-}" in
    indent)
      shift
      if [ "$#" -ne 0 ]; then
        printf 'untrusted-text: indent takes no arguments\n' >&2
        untrusted_text_usage >&2
        return 2
      fi
      untrusted_text_indent
      ;;
    -h | --help)
      untrusted_text_usage
      ;;
    *)
      untrusted_text_usage >&2
      return 2
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  untrusted_text_main "$@"
fi
