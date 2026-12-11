#!/usr/bin/env bash
# Fixture: every assertion compares the actual status to a constant or to a
# different variable. A comment such as [ "$rc" -eq "$rc" ] is ignored.
set -u
status=0
rc=0
expected=0
[ "$status" -eq 0 ] && echo one
[[ $rc == "$expected" ]] && echo two
test "${status}" = "${rc}" && echo three
if (( rc == expected )); then echo four; fi
expect_status "name" "$rc" 0
expect_status "name" "$status" "$expected"
