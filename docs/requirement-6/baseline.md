# R6-01: R5 runtime baseline

R6-01 establishes the existing deployment before API metrics, metric collection, JSON logging and correlation
propagation are added. The reference is Requirement-6-Monitoring.pdf, page 5. The proof uses a disposable copy
of the R5 Compose deployment, with three API replicas, three email workers and Mailpit.

## Reproduce

Use the [Requirement 6 proof kit](../../tests/proof/requirement-6/README.md). Run:

```bash
bash tests/proof/requirement-6/baseline-checks.sh
```

The runner verifies the live configuration and one real order. It saves timestamped evidence under
`artifacts/requirement-6/r6-01/` and cleans up its own project. A nonzero exit code means the baseline is incomplete;
historical reports and source configuration are not substitutes for a successful runtime check.

## Verification record

**Passed on 29 November 2026**, from `18:40:27Z` to `18:41:29Z` (UTC). Run ID:
`20261129T184027Z-441-15475`. This run also exercised a results path containing spaces under Windows Git Bash.

- Shop application source: `8a4b78524929eee2fdbc48f0253c44a85c10ba80`, with the R6-01 proof additions in the
  working tree (recorded in `provenance.json`). Warehouse: `73bef9102ce5572a15691feba1c1f3aad219ef3b`, matching
  the pinned submodule, with no local changes. Docker Engine `29.9.3`, Compose `5.7.0`.
- Local evidence: [consolidated report](<../../artifacts/requirement-6/r6-01/windows path checks/20261129T184027Z-441-15475/baseline.json>)
  and [run summary](<../../artifacts/requirement-6/r6-01/windows path checks/20261129T184027Z-441-15475/summary.txt>).
  These generated artifacts are ignored by Git; use the runner to reproduce them in another checkout.

| Check | Observed result |
| --- | --- |
| Initialization | Migrator exited `0` before all three APIs and three workers started |
| API readiness | Each private replica returned `200`, `Healthy` and its matching `X-Instance`; Nginx `/health` and `/docs` passed |
| Product reads through Nginx | 60 successful reads: api1 = 20, api2 = 20, api3 = 20; equal shares are an observation, not an acceptance rule |
| Active broker vhost | `/`, shared by all six application connections |
| Email queue | `email.order-confirmation`, durable quorum, three manual-ACK consumers with prefetch `1` |
| Delivery/dead lettering | Delivery limit `4`, `reject-publish`, `at-least-once`, DLX `shop.dlx`, routing key `email.order-confirmation` |
| Capacity/policies | No message-count or byte limit; ordinary/operator policy lists empty; effective policy definition empty |
| Queue counters | Email ready/unacknowledged and DLQ ready/unacknowledged were all `0` before and after the order |
| Stock reservation | One Cotton T-Shirt reserved for the returned order ID; available stock `100 -> 99`; matching successful Reserve log |
| Outbox and worker | One `order.placed` row published on its first attempt; its message ID recorded in `notifications.processed_messages` |
| Mail delivery | Exactly one matching confirmation in Mailpit; successful worker log identifies worker-2 |
| Isolation/cleanup | Disposable project/images/volumes/networks removed; existing `shop` container IDs and states matched before and after |

Order ID: `01a2289c-89f5-7c3c-9f7f-28eae9c15c88`. Outbox/message ID:
`01a2289c-8ab1-790b-970d-34a8d0b386ab`. Delivery container:
`shop-r6-01-20261129t184027z-441-15475-worker-2`.

Additional validation passed: Bash syntax; valid JSON/JSONL throughout the successful run; consolidated evidence
assertions; and a deliberately unavailable Docker endpoint returning exit `1` with a failed-prerequisite report
without creating a Compose project. The successful runner exited `0` after cleanup.

## Handoff to subsequent tasks

- **R6-02 / R6-03:** API targets are `api1:8080`, `api2:8080`, `api3:8080` inside the Compose network. `X-Instance`
  identifies the responding replica. Keep the three counters separate when adding metrics and scrape targets.
- **R6-03 / R6-08:** Use the live vhost and effective capacity in `rabbitmq.json`, not an assumption about `/` or
  the retry count. Keep ready and unacknowledged messages distinct. Apply any future 30-message demo capacity
  only to the isolated alert scenario.
- **R6-04 / R6-05 / R6-06:** This proof joins current order IDs, warehouse reservation/logs, the outbox message ID,
  processed-message record and worker confirmation. It does not claim the future correlation-ID/log contract.
- **R6-07 / R6-10:** The sixty reads and one order establish functionality. Load screenshots, alert firing/recovery
  and capacity/drain-rate measurements belong to the later monitoring proof.

No product API, protobuf contract, production queue argument or database schema changes are needed for R6-01.
