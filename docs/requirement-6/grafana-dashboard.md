# R6-07: provisioned Grafana dashboard

Compose runs pinned `grafana/grafana:13.3.2`. The data source, provider and four-panel dashboard live under
deploy/observability/grafana/ and mount read-only. No UI import or manual data-source creation is needed. The
dashboard UID is `shop-r6-monitoring`, folder `Shop`, data-source UID `shop-prometheus`. Grafana queries
http://prometheus:9090 over the private Compose network, not through Nginx.

## Start and open

```bash
# Existing app setup still needs JWT_SIGNING_KEY and S3_SECRET_KEY in .env.
docker compose up -d --build --wait
```

Open http://localhost:3000/d/shop-r6-monitoring. .env.example exposes GRAFANA_PORT, GRAFANA_ADMIN_USER and
GRAFANA_ADMIN_PASSWORD; demo defaults: `admin` / `Shop-Grafana-Local-123!`. Change these outside a local demo.
The UI binds localhost only, with anonymous access/sign-up disabled. grafana-data retains the database; changing
a bootstrap password variable does not reset an existing account. Use Grafana's password-management procedure.

Git is authoritative (allowUiUpdates: false). Edit the checked-in JSON to change the dashboard. Stable UIDs
preserve its URL on recreation. It uses UTC, defaults to the last 15 minutes and refreshes every 15 seconds.
The monitoring service does not depend on API readiness.

## Four panels

| Panel | Expression and display |
| --- | --- |
| Requests per replica | sum by replica of increase(shop_api_requests_total[5m]); requests in a moving five-minute window; api1/api2/api3 legend |
| Response time p95 | histogram_quantile(0.95, sum by replica,le of rate(shop_api_request_duration_seconds_bucket[5m])); seconds; three replica series |
| API server errors | 100 * sum(rate(5xx[5m])) / sum(rate(all completed API requests[5m])); percent from 0 to 100 |
| Email queue | RabbitMQ detailed ready and unacked for email.order-confirmation, vhost /; separate message-count lines |

The JSON contains the exact job/queue selectors from the plan. No traffic has an undefined error ratio, displayed
as N/A, not a synthetic zero. Healthy traffic produces 0%. A 4xx contributes only to the denominator. Edge-only
Nginx failures are outside the API counter; compare k6. Empty queue series must actually exist at zero; a missing
scrape is not replaced with zero. Ready plus unacked gives total depth.
The errors stat uses an instant query and a positive-volume filter. A historical finite value is never reused
by lastNotNull when the current five-minute window has no traffic. The other three panels retain range queries.

Wait for two scrapes after business traffic before interpreting rates/p95. Prometheus increase estimates between
scrapes, so counts need not equal k6's exact X-Instance counts. The queue selector matches R6-03's default-vhost
scrape; update both if deploying another vhost. This task does not add R6-08 alerts or claim the six-minute R6-10
acceptance run has been completed.

## Verification

```bash
bash tests/proof/requirement-6/dashboard-checks.sh
```

This extends R6-03's disposable deployment and its 60-request, empty queue, replica-down and Prometheus-persistence
checks. It verifies a fresh provisioned dashboard using Grafana's authenticated API, evaluates the expressions
read FROM that dashboard through Grafana's data-source proxy against real Prometheus, and checks units, three
replica series, healthy zero, empty queue, no-traffic semantics, localhost binding and the dashboard UID after
Grafana recreation. Results: `artifacts/requirement-6/r6-07/<run>/`, CI artifact `requirement-6-dashboard`.
Existing disposable Compose proofs assign Grafana port 0 to avoid the developer's fixed port 3000.

Before generating business requests, the proof waits for real zero-valued rate series from all three APIs and
queries the current errors expression through Grafana. It requires an empty result representing N/A, then
checks healthy 0% after load. The future/absent-scrape case remains a separate check. This avoids treating a
missing scrape as proof of real idle behavior.

The proof verifies provisioning and data via HTTP. Open the dashboard under load for a visual presentation.
References: [provisioning](https://grafana.com/docs/grafana/latest/administration/provisioning/),
[Prometheus data source](https://grafana.com/docs/grafana/latest/datasources/prometheus/configure/),
[pinned release](https://github.com/grafana/grafana/releases/tag/v13.3.2).
