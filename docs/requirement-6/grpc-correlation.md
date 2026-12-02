# R6-05: Shop to Inventory correlation

Shop's scoped inventory adapter snapshots `CorrelationContext.Id` into a fresh gRPC metadata collection
under `x-correlation-id` for GetStock, Reserve and Release. The channel's existing three-attempt UNAVAILABLE
retry policy reuses the same call options and ID. Deadlines, cancellation, reservation semantics and protobuf
contracts are unchanged. A background scope without an ID sends no correlation metadata.

The Go unary interceptor runs outside call logging, panic recovery and the demo delay. Exactly one nonzero
32-character ASCII hex value is accepted and normalized to lowercase. Missing, empty, zero, invalid or repeated
metadata produces a fresh cryptographically random ID for that call and preserves compatibility with direct
clients. The ID is stored under a private context key, never in global mutable state. Health checks do not
receive a business correlation ID and retain debug-level logging.

## Warehouse JSON contract

The warehouse's `slog.Handler` emits one JSON object per application log line with UTC `timestamp`, .NET-style
`level`, fixed `service: inventory`, the OS hostname as `instance`, a stable `event`, `correlation_id` and `outcome`.
Logs outside a business RPC have a null correlation ID. Context-aware storage errors use the same handler.

| Event | Meaning |
| --- | --- |
| `InventoryReserved` | Reserve returned `reserved=true`; outcome `success` |
| `InventoryReservationRejected` | Reserve returned `reserved=false`, even though gRPC code is `OK`; outcome `failure` |
| `InventoryCallFailed` | RPC error, validation failure, cancellation or deadline; safe gRPC code |
| `InventoryCallCompleted` | Successful GetStock or Release |
| `InventoryHandlerPanicked` | Contained handler panic; safe `HandlerPanic` code, no panic value or stack |

The flat allowlist also permits known RPC `method`, gRPC `code`/safe `error_code`, validated nonzero UUID
`order_id`/`product_id`, finite nonnegative `duration_ms` and nonnegative integer `delay_ms`/`grace_ms`.
Arbitrary messages, attributes, errors, LogValuers and groups are never rendered. Attributes cannot override
service, instance, event or request correlation. Startup, health and shutdown use stable events too. Existing
R6-01 method/code selectors remain compatible.

## Verification

Run the client tests and Go tests with the SDK versions in `global.json` and `warehouse/go.mod`. Docker's Linux
engine is required for the PostgreSQL tests and the Compose proof; a missing engine is a failed prerequisite.

```powershell
dotnet test tests/Shop.Modules.Products.UnitTests
Push-Location warehouse
go test ./...
go test -race -count=1 ./...
go vet ./...
Pop-Location
& 'C:\Program Files\Git\bin\bash.exe' tests/proof/requirement-6/grpc-correlation-checks.sh
python tests/proof/requirement-6/check-json-logs.py --include-inventory artifacts/requirement-6/r6-05
```

The proof reuses all six R6-01 assertions in a new `shop-r6-05-*` Compose project, using Mailpit, independent
networks/volumes and random published ports. It publishes .NET with the host SDK and builds the exact checked-in
Dockerfile runtime stages; Go builds with its checked-in Dockerfile. The regular `shop` stack is preserved and
the disposable project is removed on success or failure. The default subnet is `172.30.60.0/24`; override
`BASELINE_NETWORK_SUBNET` if needed. No new images or package versions are required by the implementation.

Three different caller IDs must match the HTTP response, API ingress/completion and Go Reserve logs:
HTTP 201, a deterministic stock refusal returning 409, and a 5000 ms warehouse delay returning 504. Failed
requests must leave no saved order or reserved stock. The delay recreates only this run's warehouse; its health
checks remain responsive. The success case still reaches the outbox, worker and Mailpit through the baseline.
Correlation through those asynchronous boundaries belongs to R6-06.

Each UTC run under `artifacts/requirement-6/r6-05/` retains `baseline.json`, `correlation.json`, three scenario
reports, `correlation-timeline.jsonl`, source provenance, Compose logs, and stack preservation/cleanup results.
The JSON checker adds `runtime-json.json` and rejects non-JSON application lines or fields outside each service's
allowlist, including actual warehouse output. The warehouse log is captured before its controlled recreation
and retained alongside the replacement container's output, so success and refusal remain covered by the raw
JSON check. The checker requires all three Go outcome events. CI runs both test suites, race/vet and the real
Compose proof.

The default proof requires a clean warehouse matching Shop's committed gitlink. During implementation only,
`R6_ALLOW_WORKTREE_SOURCE=true` permits the R6-05 runner to build the current warehouse worktree and records
both repositories' actual revisions and dirty state; this option is disabled in CI. The same runner's normal
R6-01 mode always enforces the pinned clean warehouse. Host publish output remains in the reported temporary
scratch folder; credential-bearing scratch files are removed by cleanup.

## Local verification: 2026-12-02

- Products client suite: **30 passed**, including metadata on all methods, stable retry headers and 20
  overlapping scopes. Full API integration suite: **166 passed**. TRX files are in the R6-05 `tests/` folder.
- Inventory `go test ./...`, `go test -race -count=1 ./...` and `go vet ./...`: passed, including real PostgreSQL
  integration cases. Shell syntax, Python syntax and Git whitespace checks passed.
- Implementation verification run: **20261202T110547Z-326-17268**, from **11:05:47Z to 11:07:37Z**.
  Inventory revision: `ab61d858c460e5d512396d7169082b84aaa40f85`.
  Shop's candidate worktree was tested with `R6_ALLOW_WORKTREE_SOURCE=true`; the Inventory worktree was clean.
- All baseline runtime assertions passed, including delivery through the outbox, worker and Mailpit.
  All **461** retained application lines passed the JSON/allowlist check, including **11** Go lines across both
  container lifetimes. Three APIs produced **65** HTTP completion events; the migrator initialized once.
- Disposable project cleanup succeeded. Existing `shop` container IDs and states matched before/after.

| Scenario | HTTP | Caller correlation ID | Go event |
| --- | --- | --- | --- |
| Reservation succeeds | 201 | `063bf43337ea21c90e5bf9bee396b483` | `InventoryReserved` |
| Stock unavailable | 409 | `9b2134ca46a013f6b0c5b4b993a2a92e` | `InventoryReservationRejected` |
| Warehouse deadline | 504 | `16f12005683662f935f88f2cb294b758` | `InventoryCallFailed` |

Local evidence: `artifacts/requirement-6/r6-05/20261202T110547Z-326-17268/`.
The CI job is configured; these results describe the local run.

## CI queue-readiness follow-up: 2026-12-02

CI run `46870454687` reached the queue check with three entries in `consumers.json`, while the sampled
queue response still reported `consumers: 0`. Its declaration arguments were all correct. The initial
queue/DLQ readiness poll now also requires the queue's own consumer statistic to reach three within the
existing 60-second deadline. Missing or persistently incorrect values fail; declaration checks, measured
empty counters, manual ACK and prefetch-one checks remain required. Declaration failures now name the
type/durability/dead-letter check and its evidence file separately from readiness timeouts.

Nine local regression checks replayed the actual failed CI snapshot, delayed convergence, persistent/missing
counts, nonempty queues, unacknowledged DLQ deliveries and a real declaration mismatch. All passed.
The full isolated proof `20261202T113226Z-768-10672` passed from **11:32:26Z to 11:34:01Z**, including HTTP
201/409/504 and all **474** retained application JSON lines. The measured initial consumer count was three,
cleanup succeeded and existing `shop` container IDs/states were unchanged. This run enforced the normal
clean, pinned warehouse prerequisite; application and Inventory code were unchanged by the fix.

## Repository coordination

Warehouse changes belong to `AliAsaad715/Inventory` through Shop's `warehouse` submodule. Commit Inventory
first and update Shop's gitlink to that exact revision. Publish the Inventory commit before publishing a Shop
branch that references it so CI can initialize the submodule. The separate sibling Inventory checkout is not
part of this change. There are no migrations, module-path changes or generated contract changes.
