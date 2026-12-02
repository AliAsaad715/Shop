#!/usr/bin/env bash
set -Eeuo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../../.."
ROOT=$PWD
RESULTS=${RESULTS_DIR:-"$ROOT/artifacts/requirement-6/r6-08/rule-tests"}
mkdir -p "$RESULTS"
RESULTS=$(cd "$RESULTS" && pwd -P)
docker() { MSYS_NO_PATHCONV=1 command docker "$@"; }
native_path() { case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) cygpath -m "$1" ;; *) printf '%s\n' "$1" ;; esac; }
PYTHON_BIN=${PYTHON_BIN:-python3}
"$PYTHON_BIN" tests/proof/requirement-6/generate-rule-tests.py "$(native_path "$RESULTS")"
docker run --rm --entrypoint /bin/promtool \
  --mount "type=bind,source=$(native_path "$ROOT/deploy/observability"),target=/etc/prometheus,readonly" \
  prom/prometheus:v3.16.0 check config /etc/prometheus/prometheus.yml >"$RESULTS/prometheus-config.txt" 2>&1
docker run --rm --entrypoint /bin/promtool \
  --mount "type=bind,source=$(native_path "$ROOT/deploy/observability/rules"),target=/etc/prometheus/rules,readonly" \
  --mount "type=bind,source=$(native_path "$RESULTS"),target=/tests,readonly" \
  prom/prometheus:v3.16.0 test rules /tests/alerts.test.json >"$RESULTS/promtool-tests.txt" 2>&1
docker run --rm --entrypoint /bin/amtool \
  --mount "type=bind,source=$(native_path "$ROOT/deploy/observability/alertmanager.yml"),target=/etc/alertmanager/alertmanager.yml,readonly" \
  prom/alertmanager:v0.35.1 check-config /etc/alertmanager/alertmanager.yml >"$RESULTS/alertmanager-config.txt" 2>&1
printf 'Prometheus configuration, rule scenarios and Alertmanager configuration passed.\n'
