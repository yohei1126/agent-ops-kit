#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2154
set -u

implemented_check_ids="alpha-check beta-check"

case "$check_id" in
  alpha-check)
    run_alpha
    ;;
  beta-check)
    run_beta
    ;;
  all-offline|all)
    exit 2
    ;;
  *)
    exit 2
    ;;
esac
