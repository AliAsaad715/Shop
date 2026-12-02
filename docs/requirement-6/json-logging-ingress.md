# R6-04: JSON logging and HTTP correlation ingress

Shop.Api and Shop.Worker write one JSON object per console line in Development and Production. The API's
explicit migrator and image importer use the same provider. Packages are centrally pinned:
`Serilog.Extensions.Logging` 10.0.0 and `Serilog.Sinks.Console` 6.1.1. Every host owns its provider/logger;
there is no global `Log.Logger`, replacement `ILoggerFactory`, or second plain-text console sink. Existing
`Logging:LogLevel` filters and test-host provider replacement continue to work.

## HTTP contract

For every request reaching the API middleware:

- Accept exactly one `X-Correlation-ID` containing 32 ASCII hexadecimal characters and at least one nonzero
  digit. Uppercase is accepted and normalized to lowercase. Whitespace, hyphens, commas, multiple values,
  non-ASCII characters, the all-zero ID and other lengths are invalid.
- Generate `Guid.NewGuid().ToString("N")` for missing or invalid values without rejecting the business request.
- Store the normalized ID in a scoped `CorrelationContext` and a dictionary-based `ILogger.BeginScope` around
  the entire downstream pipeline. Dispose the scope and clear the context on success, failure and cancellation.
- Register the response header through `OnStarting`, before exception handling can clear response headers.
  CORS exposes `X-Correlation-ID` to configured frontend origins. Existing `traceId` semantics remain unchanged.

For example:

```bash
curl -i -H 'X-Correlation-ID: BA872BED4E2A4FE7A2FC0684B40F7CDB' http://localhost:8080/api/v1/products
```

The API returns `X-Correlation-ID: ba872bed4e2a4fe7a2fc0684b40f7cdb`. An ID is a lookup key, not an
authentication credential. Requests rejected by Nginx or the HTTP server before reaching this middleware do
not acquire an API-generated header.

`OrderReceived` records ingress to `POST /api/v1/orders`, including rejected attempts. Every `/api` request
produces exactly one `HttpRequestCompleted` after the inner exception handler has chosen the final status.
The event includes a monotonic elapsed duration in milliseconds, HTTP method and route template when one exists.
Its outcome is `success`, `client_error` or `failure`. Disconnected/cancelled requests produce
`HttpRequestAborted`, rather than a completed success. `/health`, `/metrics`, docs, images, static files and
the non-API lookalike `/apiculture` are excluded from request-completion events, but still acquire an ingress ID.

## JSON allowlist

Example:

```json
{"timestamp":"2026-12-01T12:00:00.0000000Z","level":"Information","service":"api","instance":"api1","event":"OrderReceived","outcome":"received","correlation_id":"ba872bed4e2a4fe7a2fc0684b40f7cdb","source":"Shop.Api.Monitoring.RequestLoggingMiddleware","event_id":6002}
```

Every event has `timestamp` in UTC, `level`, `service`, `instance`, `event`, `outcome` and `correlation_id`.
Service is `api` or `worker`; API uses `INSTANCE_NAME` when configured, otherwise the machine name.
Workers use their machine/container hostname. Events outside an HTTP scope have `correlation_id: null`.

Only these additional fields can be serialized:

| Field | Source / constraint |
| --- | --- |
| `source`, `event_id` | Logger category and numeric .NET event ID; stable application names come from a fixed catalog |
| `method`, `route` | Known HTTP verb and matched route template; no raw path or query string |
| `status_code`, `duration_ms` | HTTP status 100-599 and finite, nonnegative elapsed milliseconds |
| `error_code`, `exception_type` | Known business code, validated five-character PostgreSQL SQLSTATE, and root exception type |
| `order_id`, `message_id`, `attempt` | Nonempty typed GUIDs and a nonnegative integer attempt |
| `client_ip`, `trace_id` | Existing R5 trusted-proxy audit: parsed IP address and validated W3C/Kestrel/GUID trace identifier |

The last two fields preserve R5's real-client partition proof. `client_ip` comes from the post-forwarding
`RemoteIpAddress`, not a raw client-supplied forwarding header. The formatter rejects invalid address/trace
values. Service and instance come from the host configuration and cannot be overwritten by log properties.

The formatter never renders message templates, formatted messages, exception messages/stacks/data, arbitrary
scope objects or unknown properties. Request bodies, raw queries, headers, credentials, cookies, JWTs,
connection strings and email contents therefore have no output field. Application failures carry safe codes
or exception types; PostgreSQL `53300` remains available for the existing connection-exhaustion proof.

Important existing operations have stable names: `HostListening`, `DatabaseInitializationStarted`,
`ModuleSeedingStarted`, `DatabaseInitializationCompleted`, `DatabaseInitializationFailed`,
`InvalidStartupArguments`, `ImageImportCompleted`, `ImageImportFailed`, `EmailCompleted`,
`EmailDuplicateIgnored`, `LoginRateLimitPartition` and `WarehouseReleaseRetryFailed`. Other events use
`ApplicationLog` or `FrameworkLog`, retaining their category, level and safe fields without free text.
R4/R5/R6 proof readers now use these JSON events. Historical `before` modes retain their legacy reader.

Recovery commands in the collection and R4 crash proof start only the existing API/worker containers.
`docker compose start` also traverses dependencies and can restart the exited migrator; the strict log check
requires exactly one initialization, preserving R5's explicit-initialization boundary during these proofs.

## Verify

Requires the SDK in `global.json` and Docker for the real-host/container tests:

```bash
dotnet build Shop.slnx -m:1 -nr:false
dotnet test tests/Shop.Api.IntegrationTests --no-build --filter 'FullyQualifiedName~CorrelationIngressTests|FullyQualifiedName~JsonLoggingTests|FullyQualifiedName~StructuredLoggingApiTests'
dotnet test tests/Shop.Api.IntegrationTests --no-build
dotnet test tests/Shop.Modules.Notifications.IntegrationTests --no-build
dotnet test tests/Shop.ArchitectureTests --no-build
bash tests/proof/requirement-6/baseline-checks.sh
bash tests/proof/requirement-6/collection-checks.sh
```

On PowerShell, select `C:\Program Files\Git\bin\bash.exe` explicitly. Run container-heavy suites sequentially
to avoid Redis/broker timeouts from local resource contention. Baseline/collection runners use disposable
projects and compare normal Shop container IDs/states before and after cleanup.

The new tests verify the header-validation matrix, error headers and final statuses, browser visibility,
20 deliberately overlapping requests across `await`, cancellation cleanup and background scopes. They parse
the actual formatter output and reject fake password/token/cookie markers, including exception text and
unknown structured properties. Three real `Program` hosts verify successful orders, invalid bearer tokens,
validation failures, mapped 500s and exclusion of health/scrapes. Migrator tests parse real process output as JSON.
The existing API CI job discovers this coverage.

The runtime Dockerfiles also install `libgssapi-krb5-2`. Npgsql 10's default GSSAPI probe otherwise writes
native loader errors directly to stderr, outside `ILogger`; see the
[Npgsql release notes](https://www.npgsql.org/doc/release-notes/10.0.html#cannot-load-library-libgssapi_krb5so2-when-kerberos-is-not-installed).
Installing the native dependency preserves encryption negotiation and keeps these non-JSON diagnostics out of
the deployed log stream. The observability CI job validates retained application output after the real Compose proof:

```bash
python3 tests/proof/requirement-6/check-json-logs.py artifacts/requirement-6/r6-03
```

This check requires logs from all three APIs, workers and the migrator, valid UTC timestamps, allowed fields,
nonzero normalized request IDs, startup events and at least 60 per-replica completion events. It rejects native
plain-text output as well as invalid application JSON, and saves `runtime-json.json` beside the Compose evidence.

R6-05 adds gRPC metadata propagation. R6-06 persists correlation in the outbox and scopes worker deliveries;
the worker's `EmailCompleted` event currently has a null correlation ID. R6-09 covers privacy across the full
chain, including Nginx access/error logs. This task does not claim that broader proxy privacy check has passed.

## Verified run: 1 December 2026

Source is the R6-04 working tree on R6-03 commit `027b14d`, with the unchanged warehouse gitlink
`73bef9102ce5572a15691feba1c1f3aad219ef3b`. SDK: `10.0.115`.

| Check | Result |
| --- | --- |
| Solution build | Zero warnings and errors |
| Full API integration suite | 166 passed, including 28 new correlation/JSON cases and real migrator process checks |
| Notifications integration suite | 60 passed |
| Architecture suite | 28 passed |
| R6-01 checked-in Docker baseline | Passed; one order reserved stock `100 -> 99`, published its outbox event and reached the worker and Mailpit |
| Baseline application output | 381 valid JSON lines; 63 completed API requests across all replicas; exactly one migrator initialization |
| R6-03 collection plus R4 compatibility | Four targets, real zero queue series, business samples, api2 recovery and durable history passed; a killed worker's message was recovered, and a duplicate produced no second email |
| Collection application output | 770 valid JSON lines; 63 completions, `EmailCompleted`, `EmailDuplicateIgnored`, and exactly one initialization despite recovery commands |
| R5 Compose regression | Passed, including failed-migrator gating, 300 distributed reads, order/email delivery, 6,973 k6 requests with 0% HTTP failures, repeated initialization preserving the catalog, and runtime restart without initialization |
| Static/negative checks | Affected Bash syntax, Python syntax, workflow YAML, whitespace and a negative control rejecting pre-fix native loader output passed |
| Cleanup | Disposable proof resources removed; normal `shop` container IDs/states matched before and after each proof |

Local evidence (ignored by Git):

- [Test counts](../../artifacts/requirement-6/r6-04/test-summary.json),
  [API TRX](../../artifacts/requirement-6/r6-04/r6-04-api-all.trx),
  [Notifications TRX](../../artifacts/requirement-6/r6-04/r6-04-notifications.trx),
  [Architecture TRX](../../artifacts/requirement-6/r6-04/r6-04-architecture.trx).
- [Baseline](../../artifacts/requirement-6/r6-04/baseline-final/20261201T183821Z-1605-9614/baseline.json)
  (`18:38:21Z` to `18:40:00Z`) and its
  [JSON check](../../artifacts/requirement-6/r6-04/baseline-final/20261201T183821Z-1605-9614/runtime-json.json).
- [Collection report](../../artifacts/requirement-6/r6-04/collection/20261201T184211Z-1904-13183/collection.json)
  (`18:42:11Z` to `18:44:53Z`),
  [R4 crash/duplicate proof](../../artifacts/requirement-6/r6-04/collection/20261201T184211Z-1904-13183/r4-crash-and-duplicate.txt)
  and [JSON check](../../artifacts/requirement-6/r6-04/collection/20261201T184211Z-1904-13183/runtime-json.json).
- [R5 Compose regression](../../artifacts/requirement-6/r6-04/r5-compose.txt). Its k6 Docker mount preserves Linux
  container paths on Git Bash, and catalog preservation compares database snapshots instead of rendered log text.

The ordinary Docker build initially encountered repeated NuGet `EOF` failures. A diagnostic run used 89 original
host-restored package archives, verified against their cached SHA-512 hashes, and an ignored local-feed adapter;
its [manifest](../../artifacts/requirement-6/r6-04/offline-transport/transport.json) records those inputs. The final
R6-01 run above used the checked-in runner and Dockerfiles with the populated build cache and native-dependency fix.
Collection uses its documented host-publish/runtime-stage build path. CI was configured but has not been run remotely.
