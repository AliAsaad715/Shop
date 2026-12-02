#!/usr/bin/env bash
set -Eeuo pipefail
export R6_ALERT_PROOF=true BASELINE_USE_HOST_PUBLISH=true
export BASELINE_NETWORK_SUBNET=${ALERT_NETWORK_SUBNET:-172.30.62.0/24}
exec bash "$(dirname "${BASH_SOURCE[0]}")/baseline-checks.sh" "$@"
