#!/usr/bin/env bash
set -u
work_tmp="$(mktemp -d)"
plain_tmp="$(mktemp)"
physical_tmp="$(cd "$(mktemp -d)" && pwd -P)"
legacy_tmp="$(mktemp -d -t legacy)"
mktemp -d >/dev/null
trap 'rm -rf "$work_tmp" "$physical_tmp" "$legacy_tmp" "$plain_tmp"' EXIT
