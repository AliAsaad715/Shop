# Requirement 6 proof kit

## R6-10: complete automatic acceptance package

Run `bash tests/proof/requirement-6/acceptance-checks.sh`. It builds once and runs sequential isolated projects
for seven-minute mixed traffic, real Grafana screenshots, replica/queue/error alert firing and recovery,
a real Go-to-email order timeline and R6-09 raw log privacy. It produces an offline HTML/JSON/ZIP package.
See [acceptance setup, checks and evidence](../../../docs/requirement-6/acceptance.md).
The [verification results](../../../docs/requirement-6/acceptance-results.md) record the completed run and measured counts.
The CI artifact is `requirement-6-acceptance`.

## R6-08: real alerting and notifications

Run `bash tests/proof/requirement-6/alert-rule-checks.sh` for promtool/amtool validation and
`bash tests/proof/requirement-6/alerts-checks.sh` for the isolated queue, replica and API-error firing/recovery
proof. Then run the JSON checker with `--inventory-success-only artifacts/requirement-6/r6-08`.
See [alert rules, defaults and verification](../../../docs/requirement-6/alerts.md) and the
[R6-06/R6-07 review and execution plan](../../../docs/requirement-6/review-and-alerts-plan.md).
The [verification report](../../../docs/requirement-6/review-and-alerts-results.md) records the completed local runs.

## R6-06 and R6-07

```bash
bash tests/proof/requirement-6/outbox-correlation-checks.sh
bash tests/proof/requirement-6/dashboard-checks.sh
```

Both reuse disposable R6 stacks and publish timestamped evidence without changing the developer's stack. The first
records a complete order timeline and broker-outage recovery. The second runs the existing collection checks plus
real Grafana provisioning, all panel queries, no-traffic semantics and dashboard recovery after recreation.
Artifacts: artifacts/requirement-6/r6-06/ and r6-07/. See
[outbox correlation](../../../docs/requirement-6/outbox-correlation.md) and
[Grafana](../../../docs/requirement-6/grafana-dashboard.md) for contracts, integration tests and startup instructions.

## R6-05: HTTP to Go correlation

Run `bash tests/proof/requirement-6/grpc-correlation-checks.sh`, then
`python3 tests/proof/requirement-6/check-json-logs.py --include-inventory artifacts/requirement-6/r6-05`.
From PowerShell use `& 'C:\Program Files\Git\bin\bash.exe' tests/proof/requirement-6/grpc-correlation-checks.sh`.

Requires the repository's .NET SDK, Docker, initialized submodules, Bash, curl and jq. The runner reuses every
R6-01 baseline assertion and adds real Go reservation success, business refusal and deadline correlation checks.
Results are retained under `artifacts/requirement-6/r6-05/`; the regular stack is preserved. See the
[correlation contract and verification](../../../docs/requirement-6/grpc-correlation.md) for field rules, tests,
development source handling and coordinated Inventory/Shop delivery.

## R6-01: baseline the running R5 stack

Run from Linux, WSL with Docker integration, or Git Bash on Windows. Required: Docker Engine in Linux-container
mode, Docker Compose v2+, Git, Bash 4+, curl and jq. The Dockerfiles build .NET and Go inside containers; a host
.NET or Go SDK is not required. Initialize the pinned warehouse first:

```bash
git submodule update --init warehouse
bash tests/proof/requirement-6/baseline-checks.sh
```

From Windows PowerShell, select Git Bash explicitly; plain `bash` can resolve to the Windows/WSL launcher:

```powershell
& 'C:\Program Files\Git\bin\bash.exe' tests/proof/requirement-6/baseline-checks.sh
```

The runner builds the repository's API, worker and warehouse Dockerfiles and extends the existing `compose.yaml`
with run-specific image names. It starts three APIs and three workers, Nginx, the explicit migrator, PostgreSQL,
Redis, RabbitMQ, SeaweedFS, the warehouse and its database, and Mailpit. Read routing stays off; the optional
database replica and tools profile stay off. An empty env file and explicit demo settings prevent the developer's
`.env`, SMTP account or Compose profiles from changing the run. Mail always goes to Mailpit.

Every run uses a unique `shop-r6-01-*` project, images, network and volumes, plus automatically assigned host ports.
The default API trust/network subnet is `172.30.60.0/24`. If Docker reports overlap with another network, choose
an unused subnet and rerun:

```bash
BASELINE_NETWORK_SUBNET=172.30.61.0/24 bash tests/proof/requirement-6/baseline-checks.sh
```

The runner captures the existing `shop` container IDs/states before starting and after cleanup. It never targets
that project with start, stop, migration or deletion commands. On success, failure or interruption it collects
diagnostics before removing only this run's containers, volumes, networks and application image tags. Shared
base images and the developer's stack remain in place. If Docker itself stops during cleanup, `cleanup.txt`
identifies the failure; the report retains the exact disposable project name for recovery.

### Completion checks

1. The warehouse checkout matches Shop's pinned gitlink and has no local changes. The migrator exits successfully
   before all three API replicas and all three workers start. The API replicas publish no host ports.
2. Direct `/health` probes return `200`, `Healthy`, and the matching `X-Instance` on each API. Through Nginx,
   `/health` is Healthy, `/docs` returns `200`, and sixty product reads include all three replica names. Equal
   shares are not required by least connections; these reads are a baseline smoke check, not a load benchmark.
3. Six application broker connections identify the active vhost. The live durable quorum email queue has three
   manual-ACK consumers, prefetch one, delivery limit four, reject-publish overflow and at-least-once dead lettering.
   The runner records ordinary and operator policies, effective policy values, message and byte capacity, and
   before/after ready and unacknowledged counters. Missing statistics are not treated as zero.
4. One new customer places one order through Nginx for one seeded Cotton T-Shirt. The response is `201`.
   The warehouse reservation uses that order ID, contains exactly one unit, and available stock decreases by one.
   A successful gRPC Reserve log carries the same order ID.
5. That order's single `order.placed` outbox row is published and its message ID is recorded in
   `notifications.processed_messages`. Mailpit receives one confirmation for the unique recipient with the expected
   order subject. A worker container logs successful confirmation of that order. The email queue drains and the
   DLQ remains empty. Async completion checks poll for up to sixty seconds; Compose readiness allows 300 seconds
   after image building.

The runner exits `0` only if every check, project cleanup and existing-stack preservation check passes. Otherwise
it exits `1` with the failed stage and reason. Docker unavailability is a failed prerequisite, never a skipped pass.

### Evidence

Each run creates `artifacts/requirement-6/r6-01/<UTC-run-id>/`. Set `RESULTS_DIR` to change the parent folder;
the run ID is always appended, so previous evidence is retained. Paths with spaces are supported.

| Artifact | Purpose |
| --- | --- |
| `baseline.json`, `summary.txt`, `checks.jsonl` | Overall result, reason, UTC range, individual checks and consolidated evidence |
| `provenance.json`, `images.json`, `compose-shape.json` | Shop/warehouse commits, dirty-worktree description, Engine/Compose versions, image IDs/digests and configuration shape |
| `services.json`, `replicas.json`, `distribution.json` | Container state/start order, private API health and per-replica read counts |
| `rabbitmq.json`, `connections.json`, `policies.json`, `operator-policies.json`, `consumers.json` | Active vhost, queue arguments/effective limits, consumer settings and before/after queue state |
| `order.json`, `reservation.json`, `outbox.json`, `inventory-reserve.jsonl`, `worker-delivery.json`, `mailpit.json` | One order's existing database and log evidence through to Mailpit |
| `shop-before.json`, `shop-after.json`, `build.log`, `startup.txt`, `compose.log`, `cleanup.txt` | Environment preservation and build/runtime/cleanup diagnostics, including failed runs |

Artifacts are ignored by Git. Authentication responses, JWTs, credentials, full container environments and full
resolved Compose configuration are not saved. Runtime logs redact the run's generated signing/storage secrets,
customer password and access token. Mail evidence contains message metadata, not email content. R6-09 adds the
separate requirement-wide privacy proof.

The report distinguishes **delivery limit** from **queue capacity**. Four failed redeliveries do not mean a
four-message queue. Inspect queue arguments and effective policies for actual capacity, as described in
[RabbitMQ's queue length documentation](https://www.rabbitmq.com/docs/maxlength). R6-01 does not install a
30-message demo limit or derive a production alert threshold from one order.

See [the baseline handoff](../../../docs/requirement-6/baseline.md) for the latest verified run and inputs to later tasks.

## R6-02: API request metrics

The [metrics contract and test coverage](../../../docs/requirement-6/api-metrics.md) document the counter,
duration histogram, API-only scope and private scrape endpoint. Run the focused real-host/container checks with:

```bash
dotnet test tests/Shop.Api.IntegrationTests --filter 'FullyQualifiedName~ApiMetricsTests|FullyQualifiedName~MetricsIngressTests' \
  --logger 'trx;LogFileName=r6-02-metrics.trx' --results-directory artifacts/requirement-6/r6-02
```

Requires the .NET SDK from `global.json` and Docker. The tests reuse the existing isolated database/broker fixture,
create three real API hosts and start a disposable `nginx:1.30.7-alpine` container for ingress checks. The full API
integration suite also runs these tests. Re-run `baseline-checks.sh` after the change to verify the real Compose
order/inventory/outbox/email path; its six original completion checks retain their R6-01 meaning.

The current R6-02 verification record includes a local package-feed build workaround for Docker NuGet download
failures. See the metrics document for the exact result and build limitation; production Dockerfiles are unchanged.

## R6-03: Prometheus collection

The [collection contract](../../../docs/requirement-6/metric-collection.md) documents the pinned Prometheus image,
default Compose service, four scrape targets, private exporters and persistent storage. Run:

```bash
bash tests/proof/requirement-6/collection-checks.sh
```

From Windows PowerShell:

```powershell
& 'C:\Program Files\Git\bin\bash.exe' tests/proof/requirement-6/collection-checks.sh
```

Requires Docker Engine in Linux-container mode, Compose v2+, Bash 4+, Git, curl, jq, the SDK selected by
`global.json`, and the initialized, clean warehouse at Shop's pinned commit. The runner publishes Shop.Api
and Shop.Worker on the host, builds their checked-in Dockerfile runtime stages, and builds the warehouse from
its Dockerfile. The tracked application Dockerfiles are unchanged. Network access is needed for uncached
packages and images.

The isolated project starts the default deployment, including three API replicas and three workers, using
Mailpit, its own volume/network/image names and automatically assigned host ports. It does not inherit `.env`,
SMTP credentials or Compose profiles. Set `COLLECTION_NETWORK_SUBNET` if `172.30.61.0/24` overlaps another
Docker network. `RESULTS_DIR` changes the output parent; every run appends a unique UTC run ID.

Completion requires:

1. Valid `promtool` and Compose configuration, a collector with no profile or target dependencies, a loopback-only
   UI and no public API or broker exporter port. The isolated stack is Healthy; all six application connections use `/`.
2. Exactly four healthy scrape targets within 90 seconds, correct job/replica labels and the expected direct URLs.
   Both ready and unacknowledged series for `email.order-confirmation` must exist with real `0` values.
3. Sixty successful product reads reach every replica. Each replica's `2xx` counter and duration histogram count
   become positive and all nine classic histogram buckets are collected. Nginx `/metrics` returns `404`.
4. Stopping api2 changes its `up` to `0` while the other APIs and broker remain at `1`; its static target stays
   present. Restarting api2 restores `up=1` with its original labels.
5. Recreating the Prometheus container preserves the named volume and the exact samples queried at a saved
   historical timestamp. All four targets become healthy again.
6. Cleanup removes only the run's containers, volumes, network and application image tags. The pre-existing
   `shop` container IDs/states must match the initial snapshot.

Evidence is saved in `artifacts/requirement-6/r6-03/<UTC-run-id>/`:

| Artifact | Purpose |
| --- | --- |
| `collection.json`, `summary.txt`, `checks.jsonl` | Consolidated result, failure reason, checks, UTC range and cleanup status |
| `provenance.json`, `images.json`, `prometheus.yml`, `promtool.txt`, `compose-shape.json` | Source/SDK/image identity, validated scrape configuration and safe Compose shape |
| `services.json`, `connections.json`, `distribution.json` | Deployment layout, live vhost and per-replica read counts |
| `targets-initial.json`, `targets-down.json`, `up-*.json`, `broker-up-*.json` | Live targets and availability before/during/after the outage and collector recreation |
| `queue.json`, `queue-ready.json`, `queue-unacked.json`, `counters.json`, `histogram-*.json` | Named queue series and ingested application samples |
| `history-before.json`, `history-after.json`, `persistence.json` | Historical query timestamp/results and collector/volume identity |
| `publish-*.txt`, `*.runtime.Dockerfile`, `build-*.txt`, `startup.txt`, `compose.log`, `cleanup.txt`, `shop-*.json` | Build/runtime/cleanup diagnostics and existing-stack preservation |

The runner exits `0` only after all checks and cleanup pass. Failure or interruption captures diagnostics before
removing the run's project. Artifacts are ignored by Git; full environments, authentication responses and resolved
Compose secrets are not saved. Runtime logs redact the generated signing/storage secrets. Temporary configuration
and response files are removed; the printed scratch folder retains only publish outputs for diagnosis.

The observability workflow performs the same real proof and uploads evidence for 14 days. The R5 full-stack
runners and `baseline-checks.sh` now set `PROMETHEUS_PORT=0` so they can coexist with a regular collector on `9090`.

## R6-04: JSON logging and correlation ingress

See [the logging contract](../../../docs/requirement-6/json-logging-ingress.md) for accepted IDs, response headers,
scope lifetime, safe fields and stable event names. Run the focused checks with:

```bash
dotnet test tests/Shop.Api.IntegrationTests --filter 'FullyQualifiedName~CorrelationIngressTests|FullyQualifiedName~JsonLoggingTests|FullyQualifiedName~StructuredLoggingApiTests' \
  --logger 'trx;LogFileName=r6-04-focused.trx' --results-directory artifacts/requirement-6/r6-04
```

The full API suite also exercises migrator/importer JSON process output and existing security/metrics tests.
Run Notifications and Architecture tests and the R6-01/R6-03 Compose proofs as described in the logging contract.
Run heavy Docker proofs sequentially. The baseline's worker success evidence now selects `EmailCompleted` and
`order_id` from JSON; old free-text matches no longer establish delivery. R4 deduplication and R5 readiness,
initialization, trusted-proxy and connection-exhaustion checks also read stable events/typed fields.

To inspect application events in a running stack, use `docker compose logs --no-log-prefix --no-color api1 api2 api3 worker`.
Compose's normal display prefixes and `--timestamps` are transport decoration; the application payload is one JSON
object per line. End-to-end ID propagation and the complete application/proxy privacy proof remain in R6-05/06/09.

After the collection proof, validate its retained .NET container output with Python 3 (stdlib only):

```bash
python3 tests/proof/requirement-6/check-json-logs.py artifacts/requirement-6/r6-03
```

This also runs in observability CI. It requires each application service and real per-replica HTTP events,
checks the allowlist/IDs/UTC timestamps, and rejects non-JSON native diagnostics. API/worker runtime images
include the GSSAPI dependency needed to avoid Npgsql's native missing-library messages.
