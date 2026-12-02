#!/usr/bin/env bash
# R6-06 reuses R6-01's disposable stack and real HTTP -> Go -> outbox -> RabbitMQ -> worker -> Mailpit.
set -Eeuo pipefail
export R6_OUTBOX_CORRELATION_PROOF=true BASELINE_USE_HOST_PUBLISH=true
exec bash "$(dirname "${BASH_SOURCE[0]}")/baseline-checks.sh" "$@"
