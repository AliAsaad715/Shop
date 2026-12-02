#!/usr/bin/env bash
# R6-07: provision and query the real dashboard in R6-03's isolated deployment.
set -Eeuo pipefail
export R6_DASHBOARD_PROOF=true
exec bash "$(dirname "${BASH_SOURCE[0]}")/collection-checks.sh" "$@"
