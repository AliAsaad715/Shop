#!/usr/bin/env bash
# R6-05 extends all six R6-01 checks with actual HTTP -> Go correlation evidence.
set -Eeuo pipefail
export R6_GRPC_CORRELATION_PROOF=true BASELINE_USE_HOST_PUBLISH=true
exec bash "$(dirname "${BASH_SOURCE[0]}")/baseline-checks.sh" "$@"
