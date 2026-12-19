#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2154
implemented_check_ids="alpha-check"

case "$check_id" in
  alpha-check)
    run_alpha
    ;;
  gamma-check)
    run_gamma
    ;;
  all-offline|all)
    exit 2
    ;;
  *)
    exit 2
    ;;
esac
