#!/usr/bin/env bash
set -u
work_tmp="$(mktemp -d "${TMPDIR:-/tmp}/fixture.XXXXXX")"
repo_tmp="$(mktemp -d "$work_tmp/repo.XXXXXX")"
file_tmp="$(mktemp "$work_tmp/file.XXXXXX")"
physical_tmp="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/fixture-physical.XXXXXX")" && pwd -P)"
printf '%s\n%s\n%s\n' "$repo_tmp" "$file_tmp" "$physical_tmp" >/dev/null
