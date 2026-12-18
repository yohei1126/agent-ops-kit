#!/usr/bin/env bash
set -u

script_dir="$(cd "$(dirname "$0")" && pwd)"

if [ "$#" -eq 0 ]; then
  set -- "$script_dir"/*.sh "$script_dir"/fixtures/gate-hygiene/*.sh
fi

mktemp_opt_re='([[:space:]]+-[[:alnum:]-]+)*'
mktemp_redir_re='([[:space:]]+[0-9]*[<>][^[:space:];|)]+)*'
bare_subst_re='[$]\([[:space:]]*mktemp'"${mktemp_opt_re}${mktemp_redir_re}"'[[:space:]]*\)'
bare_cmd_re="(^|[;&|(][;&|]?)[[:space:]]*mktemp${mktemp_opt_re}${mktemp_redir_re}[[:space:]]*($|[;&|)])"
t_subst_re='[$]\([[:space:]]*mktemp'"${mktemp_opt_re}"'[[:space:]]+-t([[:space:]]|\))'
t_cmd_re="(^|[;&|(][;&|]?)[[:space:]]*mktemp${mktemp_opt_re}[[:space:]]+-t([[:space:]]|$|[;&|)])"

hits=0
checked=0

scan_file() {
  local file="$1"
  local lineno=0
  local line

  while IFS= read -r line || [ -n "$line" ]; do
    lineno=$((lineno + 1))
    case "$line" in
      *mktemp*) ;;
      *) continue ;;
    esac
    if [[ $line =~ ^[[:space:]]*# ]]; then
      continue
    fi
    if [[ $line =~ $bare_subst_re ]] || [[ $line =~ $bare_cmd_re ]] ||
      [[ $line =~ $t_subst_re ]] || [[ $line =~ $t_cmd_re ]]; then
      printf "%s:%d: bare mktemp invocation; use mktemp -d \"\${TMPDIR:-/tmp}/<name>.XXXXXX\" with an explicit template\n" "$file" "$lineno"
      hits=$((hits + 1))
    fi
  done < "$file"
}

for file in "$@"; do
  if [ ! -f "$file" ]; then
    printf 'check_test_tmpdir: not a file: %s\n' "$file" >&2
    exit 2
  fi
  checked=$((checked + 1))
  scan_file "$file"
done

printf 'test-tmpdir: %d files, %d hits\n' "$checked" "$hits"
if [ "$hits" -ne 0 ]; then
  exit 1
fi
exit 0
