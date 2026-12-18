#!/usr/bin/env bash
set -u
items=()
items=(one "two words")
printf '%s\n' "${items[@]+"${items[@]}"}"
printf '%s\n' "${#items[@]}"
# ${commented[@]} is ignored
