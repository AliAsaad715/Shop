# R6-06/R6-07 review and R6-08 implementation plan

Base: Shop `d169cb4` (merged PR 69), with the clean Inventory gitlink `ab61d85`.
Scope: review/fix correlation and the provisioned dashboard, then implement alerts, routing, a local test
receiver and repeatable verification. No questions or changes to the existing developer deployment are needed.

## Review findings and corrections

1. **R6-06, durable legacy metadata:** a legacy row committed by an older writer after the preparation UPDATE
   can enter the subsequent claim SELECT with NULL metadata. `EnsureCorrelation()` then creates its metadata
   inside the publication transaction, after which publishing precedes persistence. A PostgreSQL interceptor
   test reproduces this failure against the merged code. Claim only rows with prepared correlation metadata;
   a late legacy row waits for the next preparation pass. Preserve SKIP LOCKED, batching and stable message IDs.
2. **R6-06, failure diagnosis:** success rows have an OutboxPublished scope, while failed publication has no
   corresponding per-message correlation event. Scope every result and emit safe OutboxPublishFailed with the
   stored correlation/message ID and attempt. Retain the publisher's parallel batch confirms.
3. **R6-07, current error percentage:** the stat panel uses a range query plus lastNotNull. An idle window can
   retain an earlier finite value. Use an instant query and exclude zero-volume results so the current value is
   N/A. Test actual zero traffic with live zero-valued counters before generating load, not only an empty future
   query. Preserve the four panels, seconds/percent/message units and replica legends.

Existing strengths retained: additive nullable migration, deterministic legacy fallback, AMQP correlation on
both destinations, per-delivery scopes, redelivery/DLQ metadata and message-ID deduplication; Git-provisioned
Grafana with stable UIDs, private Prometheus queries and localhost-only UI.

## R6-08 decisions

- Keep `prom/prometheus:v3.16.0`, `grafana/grafana:13.3.2` and 15-second scrape/evaluation intervals.
  Add pinned `prom/alertmanager:v0.35.1` with persistent storage, localhost-only UI, group_wait 5s,
  group_interval 15s, repeat_interval 4h and send_resolved enabled.
- Active normal rules: EmailQueueBacklogHigh (ready >= 30 for 1m), ApiHighErrorRate (>5% 5xx AND at least
  100 completed requests in 5m, held 1m), ApiReplicaDown (up=0 for 45s). Keep all three static API targets.
- The normal queue stays unbounded. Budget its operational backlog threshold using a conservative measured
  Mailpit drain budget of at least one message/second and 30 seconds tolerated wait (30 messages); record the
  observed drain rate in the isolated proof and document retuning for real SMTP.
- The isolated observability-demo proof substitutes EmailQueueFull (ready >= 30 for 1m) and sets an actual
  30-ready-message RabbitMQ policy only in its owned disposable project. Never change the regular shop queue.
- Route alerts to a private, persistent local test receiver. Payloads retain alert name, replica/queue, threshold,
  first check, UTC receive time and firing/resolved status. Use a small .NET 10 support image with a receiver mode
  and a separately enabled demo-only inventory stub mode; reuse existing pinned gRPC packages and runtime.
- The stub assigns each logical order a stable success/failure outcome across RPC retries. An explicit control
  endpoint sets a 25% failure share and resets counters for independent k6 HTTP status checks. Default APIs keep
  the real Go warehouse; only the isolated proof switches their address to the profile's stub.

## Verification and delivery

1. Run regression tests for a legacy row arriving between preparation and claim, mixed failed/confirmed scopes,
   concurrent relays, delayed publish, redelivery, DLQ replay and deduplication. Re-run real R6-06 correlation.
2. Validate Grafana provisioning and the live zero-traffic/current-traffic query behavior, all panel queries,
   units/legends and recovery after recreation. Retain the existing R6-03 scrape/persistence checks.
3. Add promtool tests for boundaries, pending/hold periods, firing, recovery, low/zero traffic, counter resets,
   exact 5%, exact queue capacity and named-replica failure. Validate Prometheus and Alertmanager configs.
4. Run an owned Compose project: fill the empty capped queue with exactly 30 email-producing orders while
   workers are stopped; observe EmailQueueFull firing and delivery, resume workers and verify drain/recovery.
   Stop api2 under traffic; verify successful ingress, named firing/recovery and returned traffic. Use the stub
   and k6 for sustained, measured API failures; restore healthy responses and wait for the real 5m window to clear.
5. Require firing AND resolved webhook records for all three alerts, valid application JSON, bounded waits,
   cleanup and identical pre/post IDs/states for the existing shop stack. Save UTC evidence under
   artifacts/requirement-6/r6-08, extend CI, and document commands/results and rollout defaults.

This completes R6-08's rules and notification proof. The six-minute presentation/screenshot and the
requirement-wide proxy-secret scan remain the separately scheduled R6-10 and R6-09 tasks.

References: [alert rules](https://prometheus.io/docs/prometheus/latest/configuration/alerting_rules/),
[rule tests](https://prometheus.io/docs/prometheus/latest/configuration/unit_testing_rules/),
[Alertmanager routing](https://prometheus.io/docs/alerting/latest/configuration/),
[instant Grafana queries](https://grafana.com/docs/grafana/latest/datasources/prometheus/query-editor/),
[Alertmanager release](https://github.com/prometheus/alertmanager/releases/tag/v0.35.1).

## Execution status

Completed and verified locally on 2026-12-02: all three review findings fixed, R6-08 implemented, 393 .NET tests
and 16 rule/dashboard scenarios passed, plus successful real R6-06/R6-07/R6-08 proofs. See
[the verification report](review-and-alerts-results.md) for run IDs, measured results, commands and evidence paths.
