#!/usr/bin/env bash
set -u
make_tool_path() { :; }
dest="$1"
make_tool_path "$dest" bash sh cat wc grep tr mktemp rm mkdir rmdir dirname
for cmd in bash sh cat mktemp rm mkdir; do
  command -v "$cmd" >/dev/null 2>&1 || :
done
