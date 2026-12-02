# R6-06: correlation through the outbox and email worker

This builds on R6-04/R6-05. The HTTP correlation ID survives a completed request, another API replica's relay,
RabbitMQ redelivery and DLQ replay. It is envelope metadata: public event JSON and the deduplication message ID
are unchanged. Several messages may share one correlation ID; only MessageId controls deduplication.

## Save, publish and consume

OrdersDbContext reads the scoped CorrelationContext when it builds event rows. The order and its outbox metadata
commit in the same SaveChanges transaction. Non-HTTP writes get a new ID marked `background`. A later relay scope
reads the stored ID, not an ambient background-process ID. OutgoingMessage carries optional metadata; the publisher
writes normalized AMQP CorrelationId and the bounded `x-correlation-origin` header on both physical destinations.
It retains MessageId. After broker confirmation, the relay emits OutboxPublished in that row's own scope. This
means broker-confirmed, not committed to PostgreSQL: a later commit failure can still cause republishing.

QueueConsumer opens a separate asynchronous log scope for each delivery with correlation_id, correlation_origin,
message_id and attempt, disposing it after success or failure. The existing email handler emits EmailCompleted
after sending and recording its inbox row; recorded repeats emit EmailDuplicateIgnored. Requeue and DLQ shovel
retain the AMQP properties. IDs never become metric labels.

## Compatible rollout

Run the normal explicit migrator before the new hosts. AddOutboxCorrelation adds nullable correlation_id and
correlation_origin columns, accepting older writers and already-waiting rows without rewriting event payloads.
Before a relay's publication transaction, a bounded SKIP LOCKED SQL statement fills pending legacy rows with
their immutable row ID in N format and origin `legacy_outbox`. That statement commits BEFORE any publish, so
the fallback is visible from another connection and cannot change if the publisher or its later transaction fails.
The normal publication transaction retains its existing SKIP LOCKED behavior.
Its claim also excludes NULL correlation metadata. A legacy writer can insert a row after the preparation
statement commits; that row waits for the next preparation pass instead of being published before its metadata
is durable. A PostgreSQL interceptor regression test reproduces this boundary precisely. Both successful and
failed results now have individual stored-ID scopes, using OutboxPublished or OutboxPublishFailed respectively;
the publisher retains its parallel batch-confirm behavior.

An old wire delivery with missing/invalid correlation uses its nonzero message GUID in N format and origin
`legacy_message`, stable across retries/restarts. A delivery without a usable message ID gets origin `generated`;
the email handler still rejects a missing deduplication ID. Origins are allowlisted by the JSON formatter; raw
headers/arbitrary strings are not rendered. The SMTP acceptance/inbox-recording crash window in ADR 0001 remains:
this adds diagnosis, not exactly-once mail or a new retry/DLQ policy.

## Verification

```bash
dotnet test tests/Shop.Modules.Orders.UnitTests
dotnet test tests/Shop.Modules.Orders.IntegrationTests --filter FullyQualifiedName~OutboxCorrelationTests
dotnet test tests/Shop.Messaging.IntegrationTests
dotnet test tests/Shop.Modules.Notifications.IntegrationTests --filter FullyQualifiedName~EachDeliveryLogsItsOwnCorrelation
dotnet test tests/Shop.Api.IntegrationTests --filter FullyQualifiedName~AnHttpOrderReturns201WhileRabbitMqIsDown
bash tests/proof/requirement-6/outbox-correlation-checks.sh
```

Tests cover concurrent callers published by separate scopes, failed publish/retry, durable legacy metadata before
publication, both destinations, legacy wire delivery, redelivery, DLQ replay and worker JSON scopes. Two distinct
messages sharing an ID guard against correlation-based deduplication. The real HTTP outage test checks the stored
and AMQP IDs against the caller's original ID.

The Compose proof reuses R6-01's disposable stack. It saves order-timeline.json across HTTP, the Go warehouse,
confirmed outbox publish and successful email. It stops RabbitMQ, saves a second order, verifies its waiting row,
then recovers the broker and saves delayed-timeline.json. Artifacts: `artifacts/requirement-6/r6-06/<run>/`.

For a manual lookup, set CID to the returned X-Correlation-ID and run:

```bash
docker compose logs --no-color --no-log-prefix api1 api2 api3 inventory worker |
  jq -sc --arg id "$CID" 'map(select(.correlation_id == $id)) | sort_by(.timestamp)'
```

Find OrderReceived, InventoryReserved, OutboxPublished and EmailCompleted, the worker instance and matching
outbox/worker message IDs. A marked legacy fallback does not recover an old caller's missing HTTP ID.
