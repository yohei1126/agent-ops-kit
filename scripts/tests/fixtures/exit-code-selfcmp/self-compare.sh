#!/usr/bin/env bash
# Fixture: every assertion below compares a variable to itself.
set -u
status=0
rc=0
[ "$status" -eq "$status" ] && echo one
[[ $rc == $rc ]] && echo two
test "${status}" = "${status}" && echo three
if (( rc == rc )); then echo four; fi
expect_status "name" "$rc" "$rc"
