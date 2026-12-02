# R6-08: alert rules and notification delivery

Prometheus evaluates rules independently of Grafana, every 15 seconds, using the existing 15-second scrapes.
`prom/alertmanager:v0.35.1` groups and sends firing/recovery notifications to the private local test receiver.
The checked-in support application uses the existing .NET 10 SDK/runtime and pinned gRPC packages; normal APIs
continue to call the real Go warehouse. Its inventory-stub service is behind the `observability-demo` profile.

## Normal deployment

```bash
docker compose up -d --build --wait
```

Alertmanager is at http://localhost:9093. The local receiver exposes health and the latest persisted webhook
records at http://localhost:9094/health and http://localhost:9094/events. Both bind to localhost. Prometheus sends
over the private network to alertmanager:9093, which posts to alert-receiver:8080/alerts. Change the receiver route
in deploy/observability/alertmanager.yml to connect a real paging integration. The shipped receiver is a test
recording sink, not an external email/Slack integration. No external messages are sent by the proof.

Alertmanager's group_wait is 5s, group_interval 15s and repeat_interval 4h. send_resolved is true. Groups are
separated by alert name, replica, queue and vhost. Records include UTC receipt time, firing/resolved status,
labels, summary, threshold and first_check. Unknown fields are discarded, body size is bounded, and requests
without the expected alert identity/annotations are rejected. Named volumes retain Alertmanager state and
receiver records after container recreation. The viewer returns the latest 1000 records.

## Active rules and operational defaults

| Rule | Condition | Hold |
| --- | --- | --- |
| EmailQueueBacklogHigh | At least 30 ready messages in email.order-confirmation, vhost / | 1m |
| ApiHighErrorRate | More than 5% completed API requests are 5xx AND at least 100 completed requests in 5m | 1m |
| ApiReplicaDown | up{job="shop-api"} equals zero; replica label retained | 45s |

The normal email queue remains unbounded; backlog is an operational threshold, not a full-capacity claim.
The conservative local budget is one email/second with 30 seconds tolerated wait, producing a threshold of 30.
The proof measures the real three-worker Mailpit drain rate and requires it to meet that budget. Tune the
budget against the actual SMTP provider's measured throughput and tolerated delay before deployment.
Ready messages are the threshold's unit; unacked messages remain a separate dashboard series.

Low/zero traffic cannot trigger ApiHighErrorRate. Exactly 5% does not fire; 4xx count in the denominator only.
The counter functions handle resets. Static api1/api2/api3 targets remain configured when containers stop;
Nginx can continue serving traffic while the named lost replica alerts. Correlation/order IDs never become labels.

## Isolated full-capacity demo and verification

```bash
bash tests/proof/requirement-6/alert-rule-checks.sh
bash tests/proof/requirement-6/alerts-checks.sh
python3 tests/proof/requirement-6/check-json-logs.py --inventory-success-only artifacts/requirement-6/r6-08
```

On Windows, invoke `C:\Program Files\Git\bin\bash.exe` explicitly. The rule-test helper accepts `PYTHON_BIN`
when python3 is not on PATH, for example `PYTHON_BIN=python bash tests/proof/requirement-6/alert-rule-checks.sh`.
Prerequisites: Docker Linux engine, the SDK selected by global.json, Python (stdlib only), Bash, curl, jq and Git.
No host Go SDK is required for the container proof. Existing pinned images are reused, including k6:2.3.0.

The promtool runner validates configs and 16 scenarios, including low/zero traffic, 99/100 requests, exact 5%,
pending/hold times, queue boundaries and drain, counter resets, named-replica recovery and actual dashboard
zero/healthy/error expressions. amtool validates routing and the receiver configuration.

The live runner uses a unique shop-r6-08-* project, random host ports, a private subnet (default 172.30.62.0/24),
fresh databases/volumes and Mailpit. It reuses the full R6-01 baseline and a real Go reservation/email first.
The temporary Prometheus config loads EmailQueueFull instead of EmailQueueBacklogHigh; it installs a real
max-length=30 policy only on that run's email queue. It stops all workers, submits exactly 30 real orders,
waits for the held alert's webhook, resumes workers and records measured drain plus recovery. Receiver
recreation must retain the firing/recovery records.

Next, k6 reads continue for three minutes while api2 stops and rejoins. The proof requires the named firing and
resolved notifications, three static targets, successful ingress, per-instance k6 counts and returned api2 traffic.
It then switches only this run's APIs to the profile's controlled stub. Each logical order's decision survives
gRPC retries. k6 submits 160 orders and must observe 120 HTTP 201 and 40 HTTP 503 responses. Prometheus must
fire the real five-minute/one-minute error rule with >=100 requests and >5% 5xx. Healthy responses are restored
and real successful orders continue for six minutes until the error window clears and recovery is delivered.
The original alert windows, hold durations and scrape/evaluation cadence are never shortened for this proof.

The existing shop deployment is only inspected before/after; its IDs/states must match. Only owned project
resources are changed or deleted. JWT scratch files are removed, runtime secrets are redacted from captured
logs, and API logs from before recreation are retained. R6-09 remains the separate requirement-wide privacy proof.
Override ALERT_NETWORK_SUBNET if the default overlaps another network.

## Evidence and CI

Each UTC run under artifacts/requirement-6/r6-08/ retains baseline checks, loaded rule names, initial/final queue
states and capacity, measured drain, notification-<alert>-<status>.json, receiver persistence, all webhook records,
actual k6 summaries and stub logical/retry counts, error ratio/volume samples, static target states, application
logs, cleanup and existing-stack preservation. alerts.json combines notification and measured-load evidence.
The workflow's alerts job runs rule tests, the complete live proof and actual .NET/Go JSON validation, uploading
failure evidence too. The full live scenario takes roughly 12-15 minutes plus image builds/downloads.

References: [rules](https://prometheus.io/docs/prometheus/latest/configuration/alerting_rules/),
[unit tests](https://prometheus.io/docs/prometheus/latest/configuration/unit_testing_rules/),
[Alertmanager routing](https://prometheus.io/docs/alerting/latest/configuration/),
[release](https://github.com/prometheus/alertmanager/releases/tag/v0.35.1).
