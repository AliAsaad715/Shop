# R6-03: Prometheus metric collection

The default Compose deployment includes `prom/prometheus:v3.16.0`. It scrapes the three API replicas directly
and the existing RabbitMQ Prometheus plugin. Application metrics retain the R6-02 contract; no application,
warehouse, database schema, queue capacity or delivery settings change.

## Run

After configuring `.env` as described in the root README:

```bash
docker pull prom/prometheus:v3.16.0
docker compose up -d --build --wait
```

Open `http://localhost:9090/targets`. `PROMETHEUS_PORT` defaults to `9090`; Compose binds the UI/API to
`127.0.0.1`. The collector starts without waiting for any scrape target and has no Compose profile. Its
health check calls `/-/ready`, so a stopped API appears as a down target while Prometheus remains ready.

Samples live in the `prometheus-data` named volume at `/prometheus`, with a 15-day retention period. A normal
container recreation preserves this volume. `docker compose down --volumes` deletes it along with other
deployment data; use ordinary `docker compose down` when retaining data.

The scrape configuration is mounted read-only from
[`deploy/observability/prometheus.yml`](../../deploy/observability/prometheus.yml). After editing it, validate
and recreate only the collector:

```bash
docker compose run --rm --no-deps --entrypoint /bin/promtool prometheus check config /etc/prometheus/prometheus.yml
docker compose up -d --no-deps --force-recreate --wait prometheus
```

## Collection contract

The scrape and evaluation intervals are 15 seconds, with a 5-second scrape timeout. There are exactly two
jobs and four static targets:

| Job | Target | Path / parameters | Added label |
| --- | --- | --- | --- |
| `shop-api` | `api1:8080` | `/metrics` | `replica="api1"` |
| `shop-api` | `api2:8080` | `/metrics` | `replica="api2"` |
| `shop-api` | `api3:8080` | `/metrics` | `replica="api3"` |
| `rabbitmq` | `rabbitmq:15692` | `/metrics/detailed?family=queue_coarse_metrics&vhost=%2F` | No replica label |

Prometheus supplies `job`, `instance` and the configured API `replica` labels. Stopping api2 keeps the static
`api2:8080` target and reports `up=0`; starting it again restores `up=1` under the same labels. Scrapes bypass
Nginx. API ports and RabbitMQ port `15692` remain private, and Nginx continues to return `404` for `/metrics`.

The broker's already-enabled plugin exposes per-queue metrics through the detailed endpoint. `queue_coarse_metrics`
selects the ready and unacknowledged message counts without enabling global per-object collection. The live
application vhost is `/`; the proof checks all six API/worker connections against that value. If deployment
configuration later changes the vhost, update the scrape filter and proof together.

Try these expressions in the Prometheus query UI:

```promql
up{job="shop-api"}
up{job="rabbitmq"}
shop_api_requests_total{job="shop-api",status_class="2xx"}
shop_api_request_duration_seconds_count{job="shop-api"}
shop_api_request_duration_seconds_bucket{job="shop-api"}
rabbitmq_detailed_queue_messages_ready{job="rabbitmq",vhost="/",queue="email.order-confirmation"}
rabbitmq_detailed_queue_messages_unacked{job="rabbitmq",vhost="/",queue="email.order-confirmation"}
```

Both named queue series must exist even when their values are `0`. An absent series fails the proof; it is
never replaced with a synthetic zero. These counters measure queue state, not queue capacity or delivery limit.
Dashboards and alert rules belong to the subsequent requirement tasks.

## Reproduce the proof

```bash
bash tests/proof/requirement-6/collection-checks.sh
```

On Windows PowerShell, select Git Bash explicitly:

```powershell
& 'C:\Program Files\Git\bin\bash.exe' tests/proof/requirement-6/collection-checks.sh
```

Requires Docker in Linux-container mode, Compose v2+, Bash 4+, Git, curl, jq, the .NET SDK selected by
`global.json`, and the initialized, clean, pinned warehouse submodule. The runner publishes the current API
and worker source on the host and builds their checked-in Dockerfile runtime stages from those outputs.
The warehouse uses its unchanged Dockerfile. This avoids repeating SDK-container NuGet transport failures
while still exercising the deployed source; normal `docker compose up --build` uses the original Dockerfiles.

Each run uses its own `shop-r6-03-*` project, images, network, volumes and random host ports. Its explicit
environment uses Mailpit and ignores the developer's `.env`, SMTP account and Compose profiles. The default
subnet is `172.30.61.0/24`; set `COLLECTION_NETWORK_SUBNET` to an unused subnet if it overlaps another network.
The existing R5 and R6-01 full-stack runners also assign Prometheus a random port to avoid host-port collisions.

The runner validates Compose and `promtool`, waits for four healthy targets, requires real zero-valued named
queue series, and sends 60 product reads through Nginx. It checks per-replica counter/histogram ingestion,
stops api2, observes only its `up` value fall to zero, restarts it, then recreates Prometheus on the same volume.
A query at the saved pre-recreation timestamp must return the same historical samples. No collector is given
a dependency on the monitored applications.

The [proof kit](../../tests/proof/requirement-6/README.md#r6-03-prometheus-collection) describes artifacts and
cleanup. The [observability workflow](../../.github/workflows/observability.yml) runs the proof in CI and uploads
evidence even when it fails. A local passing run does not imply that GitHub Actions has run.

## Verified run: 1 December 2026

The runner passed from `12:11:02Z` to `12:12:51Z` (UTC), run ID `20261201T121102Z-188-24990`.
Source was the R6-03 working tree on R6-02 commit `d9e70e6`, with warehouse
`73bef9102ce5572a15691feba1c1f3aad219ef3b`, .NET SDK `10.0.115`, and the pulled Prometheus image digest
`sha256:e04987641b57704f408e31f6373ba4138ecf27cb4a165d24aabb6c38fddd0f06`.

| Check | Observed result |
| --- | --- |
| Configuration and deployment | `promtool` and Compose validation passed; three private APIs, three workers and a successful migrator |
| Targets | Exactly four healthy targets; stable API replica labels and the detailed broker endpoint with vhost `/` |
| Empty named queue | Both ready and unacknowledged message series existed with value `0` |
| Business metrics | All 60 product reads returned `200`; api1/api2/api3 received 20 each; counters, histogram counts and nine buckets per replica were ingested |
| Exporter boundary | APIs and broker port `15692` had no host bindings; Prometheus was loopback-only; Nginx `/metrics` returned `404` |
| API outage/recovery | api2 remained a target with `up=0` while the other APIs and broker stayed at `1`; restarting api2 restored its original labels and `up=1` |
| Durable history | A new Prometheus container mounted the same named volume and returned identical samples at timestamp `1796127157.803`; all targets recovered |
| Cleanup/isolation | Run containers, volumes, network and application image tags were removed; existing `shop` container IDs/states matched |

Local evidence: [consolidated report](../../artifacts/requirement-6/r6-03/20261201T121102Z-188-24990/collection.json)
and [summary](../../artifacts/requirement-6/r6-03/20261201T121102Z-188-24990/summary.txt). Artifacts are ignored by
Git and can be reproduced with the runner. This verifies collection and recovery; it does not claim a load benchmark
or completion of the later dashboard/alert/logging tasks.

Additional validation passed: syntax checks for the collection, baseline and two R5 full-stack Bash runners;
`git diff --check`; all 28 JSON evidence files and 68 JSONL records parsed successfully. With Docker deliberately
unavailable, the runner exited `1` and saved a failed-prerequisite report without creating deployment resources.
