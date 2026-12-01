# R6-02: API request metrics

Shop.Api uses `prometheus-net.AspNetCore` **8.2.1**, pinned through central package management. Each host owns
one independent collector registry. There are no static shared counters or additional HTTP instrumentation.

## Metric contract

| Metric | Labels and values |
| --- | --- |
| `shop_api_requests_total` | One `status_class` label: `1xx`, `2xx`, `3xx`, `4xx`, `5xx`; all five series start at zero |
| `shop_api_request_duration_seconds` | Classic histogram in seconds; buckets `0.01`, `0.05`, `0.1`, `0.25`, `0.5`, `1`, `2.5`, `5`, `+Inf`; also exports `_count` and `_sum` |

The histogram has no application labels. Before the first business request its buckets, count and sum are zero;
initialization does not add a synthetic observation. `job="shop-api"` and the stable `replica` labels belong to
the [R6-03 scrape configuration](metric-collection.md), not the application. Request IDs, order IDs, raw paths
and query strings never become metric labels.

Only `/api` and its descendant paths are counted, using case-insensitive segment matching. This includes auth,
products, orders and API routing/validation/authentication/authorization errors. `/apiculture` is not an API path.
`/health`, `/metrics`, docs/OpenAPI, images, static files and SignalR are excluded.

The metrics middleware wraps `UseExceptionHandler()`. It times the inner pipeline with a monotonic stopwatch,
then records one counter increment and one duration observation when that pipeline returns. The final mapped
status decides the class: an exception mapped to `409` counts as `4xx`, while an unhandled application error
mapped to `500` counts as `5xx`. A failure that escapes the inner pipeline is not recorded as a completed success.
The duration measures server request processing, not the client's network transfer time.

## Scrape access

`GET /metrics` exports the host's registry without a customer JWT and is excluded from OpenAPI. Under Compose,
the private targets are `http://api1:8080/metrics`, `http://api2:8080/metrics`, `http://api3:8080/metrics`.
The APIs still publish no host ports. For a direct local `dotnet run`, use that API's own listening address.

Nginx returns `404` before proxying `/metrics`, case variants, trailing slashes and descendants. Query strings do
not bypass this rule. Access through the public Nginx URL is intentionally not the scrape path. R6-03 adds
Prometheus collection; Grafana, alerting, worker instrumentation and correlation propagation remain in their
subsequent tasks.

## Verification

The tests use the real `Program` through `WebApplicationFactory`, the existing R4-09 disposable Postgres/RabbitMQ
fixture and three independent hosts named api1-api3. Only the inventory dependency is controlled to generate
mapped failures. No failure-injection endpoint or switch is added to production.

```bash
dotnet test tests/Shop.Api.IntegrationTests --filter 'FullyQualifiedName~ApiMetricsTests|FullyQualifiedName~MetricsIngressTests'
```

Coverage:

- Every replica starts at zero, returns a real successful order and maps a controlled exception to Problem Details
  `500`; health/scrape requests on each replica leave `2xx=1`, `5xx=1`, histogram count `2`, and the original
  `X-Instance` header correct.
- A mapped concurrency failure (`409`), anonymous order (`401`), wrong role (`403`) and missing API path (`404`)
  contribute to traffic without inflating server failures.
- Repeated anonymous scrapes, health checks, static/docs/image/hub requests and a non-API lookalike leave both
  metrics unchanged. Metrics are absent from OpenAPI.
- Twenty concurrent product reads and two distinct missing-product IDs have exact final counts and bounded labels;
  the other replicas retain zero counters.
- A controlled 200 ms inventory wait verifies seconds, a single histogram observation and cumulative buckets.
- A disposable `nginx:1.30.7-alpine` container loads the production configuration, passes `nginx -t` and blocks
  metrics variants and POST. An ordinary API request returns `502` without upstreams, proving this is not a blanket 404.

The existing API integration CI job discovers these tests automatically. Docker is required for the application
hosts' database/broker fixture and the disposable Nginx container.

## Verified run: 29 November 2026

- Full solution build passed with **zero warnings and zero errors**.
- Focused metrics/ingress tests: **6 passed, 0 failed, 0 skipped**. The complete API integration suite, including
  those tests: **138 passed, 0 failed, 0 skipped**.
- The isolated Compose baseline passed all six original R6-01 checks from `20:52:00Z` to `20:54:03Z` (UTC), run
  `20261129T205200Z-472-19663`. Sixty successful product reads reached all three replicas (20 each). The real
  order reserved one unit (`100 -> 99`), published its outbox event and reached the worker and Mailpit. Queue and
  DLQ counters returned to zero.
- During that same deployment, direct private scrapes returned `200` and the matching `X-Instance` from api1-api3.
  Each exported the two metric families with the expected 16 samples. Nginx `/metrics` returned `404`.
- Disposable resources were removed, and existing `shop` container IDs/states matched before and after.

Local evidence: [verification summary](../../artifacts/requirement-6/r6-02/verification.json),
[focused test report](../../artifacts/requirement-6/r6-02/r6-02-metrics.trx),
[full API test report](../../artifacts/requirement-6/r6-02/r6-02-api-all.trx),
[Compose baseline](../../artifacts/requirement-6/r6-02/baseline-offline/20261129T205200Z-472-19663/baseline.json)
and [scrape access record](../../artifacts/requirement-6/r6-02/compose-scrapes/access.json).
Application source was the R6-02 working tree on top of R6-01 commit `c119ec7`; its status is saved in the baseline
provenance. Artifacts are ignored by Git.

**Docker build limitation.** Ordinary Docker restores encountered repeated NuGet `unexpected EOF` and download
timeouts, so the network-based baseline build did not complete. The successful Compose verification used a local
feed of the same 86 pinned package versions already available in the host's successful restore, including private
build dependencies such as Grpc.Tools. Ignored copies of the Dockerfiles changed only the restore source and
disabled the network-dependent NuGet audit for that local build; application sources, package versions and runtime
stages were retained. The [transport manifest](../../artifacts/requirement-6/r6-02/offline-transport/transport.json)
records package content metadata, archive hashes and recipe hashes. The tracked Dockerfiles and original
[R6-01 runner](../../tests/proof/requirement-6/baseline-checks.sh) remain unchanged. A standard image rebuild still
requires a working NuGet connection.
