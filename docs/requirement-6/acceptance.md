# R6-10: automatic acceptance evidence

See [the verified local run and measured outcomes](acceptance-results.md) for completed evidence.

Run the page-6 interview proof with a single command:

```bash
bash tests/proof/requirement-6/acceptance-checks.sh
```

Prerequisites: Docker Linux Engine/Compose, the .NET SDK selected by global.json, Node.js 24+, npm, Git,
Bash, curl, jq and Python 3.10+. On Windows use Git Bash explicitly from PowerShell:

```powershell
& 'C:\Program Files\Git\bin\bash.exe' tests/proof/requirement-6/acceptance-checks.sh
```

The runner selects a real Python executable, skipping Windows Store aliases; PYTHON_BIN can select one explicitly.
It installs the separate proof-only Playwright 1.65.2 lockfile and matching Chromium into the usual browser cache.
Linux CI prepares browser system dependencies with `npx playwright install --with-deps --no-shell chromium` first.
Capture uses full Chromium's headless mode, avoiding an additional headless-shell download.
The API/worker images contain no browser dependency. Existing Compose image versions and alert durations stay in use.

## What runs

1. A unique master run builds API, worker, Go Inventory and the existing alert-support application once.
   A source fingerprint covers tracked and non-ignored untracked source; the shared image manifest records
   actual SHA-256 Docker image IDs. The second project rejects a changed source or image ID.
2. The main isolated R5 deployment proves the real HTTP/Go/outbox/RabbitMQ/Mailpit baseline and starts Grafana,
   Prometheus, Alertmanager and the local webhook receiver. Three static API targets must be healthy.
3. k6 runs through Nginx for seven minutes at two requests/second: 95% product reads and 5% authenticated
   email-producing orders (normally 840 requests, including 42 orders). This leaves enough of the real demo
   stock for the thirty-order queue scenario. No test fixture increases production or shared stock.
4. api2 stops after the first minute. The runner requires its firing notification while traffic continues,
   starts the same container without rerunning the migrator, and requires recovery. Timestamped X-Instance
   samples independently prove traffic on api1/api3 during loss and returning api2 traffic after recovery.
5. Real Grafana screenshots capture replica loss and at least six minutes of continuing load. The private
   browser session authenticates locally, verifies the provisioned dashboard and five live expressions,
   checks four rendered panels/three replica legends, and saves PNGs plus query/time metadata. The viewport
   is 1920x1080 and the dashboard URL uses fixed epoch-millisecond from/to bounds in UTC.
   Full/drained queue screenshots must match the actual rendered Ready/Unacked legend too. The drained
   capture waits for two fresh scrapes, then uses bounded retries with new time bounds if a range-grid point is stale.
6. Only the owned demo email queue has a real max-length=30 policy. After the mixed-load mail drains,
   all workers stop, exactly thirty real orders fill it, EmailQueueFull fires, and three restarted workers
   drain it to zero. Firing/recovery webhooks and full/drained snapshots are required.
7. A new successful order supplies its generated X-Correlation-ID in the response. The filtered timeline
   requires OrderReceived, InventoryReserved, OutboxPublished and EmailCompleted with business outcomes,
   one correlation ID, matching message IDs and an actual worker hostname.
8. All six R6-09 success/failure cases run against this same build, followed by the raw privacy gate.
   The main project is removed before the second project starts, keeping memory use bounded.
9. The second project reuses exactly the recorded images. It first proves a real Go baseline, then switches
   only its API configuration to the existing demo-only stub. Three minutes of orders yield a measured
   one-in-four logical failure share, stable through gRPC retries. A range query must show the original
   >5% 5xx/100-request predicate held for at least sixty seconds and a firing webhook must arrive during load.
10. Six minutes of successful orders follow. The rolling five-minute error share must end at zero and the
    resolved webhook must be delivered. R6-09 runs again on this project before any retained raw log is published.

The complete sequence usually takes 25-35 minutes after downloads/builds. Configurations needed by unprivileged
containers are readable; credential files stay private. The default isolated subnet is 172.30.63.0/24 and projects
run sequentially; override ACCEPTANCE_NETWORK_SUBNET if it overlaps another network. RESULTS_DIR changes the
parent evidence directory. Windows paths and native jq line endings use the existing Git Bash conventions.

## Acceptance package

Results are under `artifacts/requirement-6/r6-10/<UTC-run-id>/`:

- `index.html`: an offline report with screenshots, counts, UTC ranges and evidence links.
- `acceptance.json`: schema version 1, overall status, source/build identity, phase outcomes and file SHA-256 hashes.
- `evidence.zip`: the validated shareable package, including the report and all required safe evidence.
- `main/` and `errors/`: exact-build manifests, actual runtime image IDs, per-phase UTC markers, k6 summaries and
  timestamped per-response samples, real screenshots/query results, queue and notification records, raw-scan
  counts/case names, baseline/cleanup evidence and retained application/proxy JSON logs after the privacy gate.
- `main/order-timeline.json` and `timeline-identity.json`: the sorted real order events and join identities.

Each screenshot's from/to interval, sample times and notification receipt times must lie within its own run.
The error scenario is a separate fresh project/metric window, not a combination of artifacts from older runs.
The gate requires at least 500 mixed requests over six minutes, zero unexpected HTTP failures/dropped iterations,
the three firing/resolved alert pairs, real screenshots, a complete timeline, zero secret matches and successful cleanup.

All issued API tokens, canaries, signing/storage keys and the temporary Grafana password are checked before
application/proxy logs or private load output become evidence. Logs from before API recreation are combined
raw for this decision. Browser credentials, traces, HAR files and storage-state files are never published.
Failed private logs are deleted; failure uploads contain fixed safe diagnostic reports and previously validated screenshots.
Cleanup deletes only resources owned by the run, then compares the existing shop container IDs/states before/after.

Revalidate a completed directory with:

```bash
python3 tests/proof/requirement-6/acceptance-report.py validate artifacts/requirement-6/r6-10/<run>
```

The existing standalone R6-06/R6-07/R6-08/R6-09 commands continue to work. CI job `acceptance-proof` runs negative
controls, rule tests and the full runner, then uploads `requirement-6-acceptance`, including safe failed-run reports,
with a sixty-minute deadline and fourteen-day retention.

References: [Playwright 1.65.2](https://github.com/microsoft/playwright/releases/tag/v1.65.2),
[browser installation](https://playwright.dev/docs/browsers),
[Grafana time URL parameters](https://grafana.com/docs/grafana/latest/visualizations/dashboards/build-dashboards/create-dashboard-url-variables/).
