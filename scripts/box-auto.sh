#!/usr/bin/env bash
# Entry point for the box-auto triage and routing CLI.
# The Python module holds the deterministic gate and the Decisions API client.
set -euo pipefail
script_dir="$(cd "$(dirname "$0")" && pwd -P)"
exec python3 "$script_dir/box_auto.py" "$@"
