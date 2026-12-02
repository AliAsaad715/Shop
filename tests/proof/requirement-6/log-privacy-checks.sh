#!/usr/bin/env bash
# R6-09 uses the same isolated three-API/three-worker deployment and real order baseline.
set -Eeuo pipefail
export R6_PRIVACY_PROOF=true BASELINE_USE_HOST_PUBLISH=true
exec bash "$(dirname "${BASH_SOURCE[0]}")/baseline-checks.sh"
