# R6-06/R6-07 review and R6-08 verification

Verified locally on 2026-12-02, from main `d169cb4`, on
`feature/r6-08-alerts-and-observability-fixes`. [Full execution plan](review-and-alerts-plan.md).

## Review findings fixed

| Area | Finding | Correction and evidence |
| --- | --- | --- |
| R6-06, high | An older writer can commit a NULL-correlation row between metadata preparation and claiming. Publishing it would precede the durable fallback. | Claim only prepared rows. A deterministic PostgreSQL interceptor regression failed against the merged implementation and passes after the fix; the next pass commits the fallback before publishing. |
| R6-06, medium | Failed publication results had no corresponding message-specific correlation event. | Give each result its own stored-ID scope and emit OutboxPublishFailed with ID, attempt and outcome; never emit the publisher's private failure text. Mixed-outcome JSON assertions and a real broker-outage proof pass. |
| R6-07, medium | A range stat with lastNotNull can retain historical error percentages when the current window is idle. | Use an instant expression with a positive-volume filter. Test live zero-valued rate series before traffic, healthy zero after traffic, and absent scrapes separately. |

The original migration, confirmed publication, consumer scopes, message-ID deduplication, retry/DLQ handling,
four provisioned panels and stable datasource/dashboard UIDs remain covered by the existing integration suites.
The dashboard proof's summary now prints its actual requirement ID rather than always R6-03.

## R6-08 delivered

Normal Compose runs Prometheus rules, Alertmanager and a durable local webhook receiver independently of
Grafana. It enables EmailQueueBacklogHigh, ApiHighErrorRate and ApiReplicaDown. The isolated demo substitutes
EmailQueueFull and installs an actual 30-ready-message capacity only in its owned project. The demo-only
inventory stub keeps each order's outcome stable across real RPC retries. See [defaults, rules and commands](alerts.md).
CI now runs rule validation, the live firing/recovery proof and application JSON validation, retaining failure evidence.

## Automated checks

| Check | Result |
| --- | --- |
| Full solution build | 0 warnings, 0 errors |
| Orders integration | 53 passed |
| Messaging integration | 34 passed |
| Notifications integration | 61 passed |
| API integration | 167 passed |
| Orders unit tests | 50 passed |
| Architecture | 28 passed |
| Total .NET tests above | 393 passed, 0 skipped |
| promtool rule/dashboard scenarios | 16 passed; Prometheus/amtool config checks passed |
| Support application's actual multi-stage Dockerfile | Built successfully |
| Disposable receiver contract check | 6 passed: malformed/empty input, optional null labels, field filtering, identity and restart persistence |
| Bash, Python, dashboard JSON and Git whitespace checks | Passed |

Test evidence is under `artifacts/requirement-6/r6-08/tests/` and `rule-tests/`. The deliberately failing
`r6-06-review-before.trx` is the reproduction of the original bug, not an unresolved final failure.

## Live proofs

| Proof | UTC run ID | Result |
| --- | --- | --- |
| R6-06 | 20261202T164345Z-603-30583 | Original HTTP ID across Go, committed outbox, broker outage/recovery and successful email; 939 valid JSON lines |
| R6-07 | 20261202T164659Z-30-24588 | Real idle N/A; 60 completed requests across three replicas; all five panel expressions; target recovery, historical samples and Grafana provisioning survive recreation; 1,357 valid JSON lines |
| R6-08 | 20261202T162746Z-1927-4725 | All three alert firing/recovery pairs received, persisted and verified; 19,097 valid JSON lines, including 1,300 completed requests |

Detailed evidence is in `artifacts/requirement-6/r6-06/<run>/`, `r6-07/<run>/` and `r6-08/<run>/`.
Every successful run reports cleanup completed and identical existing shop container IDs/states before/after.
The first Grafana attempt encountered a registry TLS download timeout; the same pinned image was downloaded
and the complete proof reran successfully.

Measured R6-08 evidence:

- Exactly 30 real orders filled the capped queue with zero consumers/unacked deliveries. Three workers drained
  it in 9.633s, about 3.11 messages/s, above the conservative 1 message/s budget used for the normal backlog rule.
- k6 made 347 successful reads while api2 stopped and recovered; all three replicas received traffic, including
  66 requests served by api2. Its named target remained visible and both notifications identified api2.
- Fault traffic: 160 orders, 120 HTTP 201 and 40 HTTP 503; the stub recorded 240 RPC attempts for those 160 logical
  orders. At firing, Prometheus measured about 9.19% 5xx across the rolling aggregate and a volume above 100.
- Recovery traffic: 693 HTTP 201 over six minutes, no unexpected responses; the rolling 5xx ratio ended at zero.
- Exactly six webhook records captured firing and resolved for EmailQueueFull, ApiReplicaDown and ApiHighErrorRate,
  with thresholds and first checks. Receiver recreation retained the earlier queue records.

These are local results; the updated GitHub workflow will execute when the branch is pushed/opened as a PR.
R6-09's full privacy proof and R6-10's presentation/screenshots remain separate tasks.
