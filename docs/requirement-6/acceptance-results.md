# R6-10 verification results

The complete local acceptance run **passed** on 2026-12-02, from **20:24:51Z to 20:49:49Z**.
Run ID: `20261202T202432Z-245-13962`.

Open the [offline HTML report](../../artifacts/requirement-6/r6-10/20261202T202432Z-245-13962/index.html),
[acceptance manifest](../../artifacts/requirement-6/r6-10/20261202T202432Z-245-13962/acceptance.json),
or [shareable evidence ZIP](../../artifacts/requirement-6/r6-10/20261202T202432Z-245-13962/evidence.zip).
These are generated local artifacts, excluded from Git; CI produces a fresh package named `requirement-6-acceptance`.

## Measured outcomes

| Acceptance check | Observed result |
| --- | --- |
| Mixed Nginx traffic | 841 requests in 420.03 seconds: 798 product reads and 43 email-producing orders; no unexpected outcomes or dropped iterations |
| Actual response instances | api1: 307; api2: 224; api3: 310 |
| api2 stopped under load | 73 successful responses from api1 and 74 from api3 while the target was down; none from api2 |
| api2 returned to service | 177 responses from each replica after recovery, including api2; named firing and resolved notifications delivered |
| Real email queue capacity | Exactly 30 real orders, 30 ready / 0 unacked / 0 consumers; EmailQueueFull fired after its original one-minute hold |
| Queue recovery | Three workers drained ready and in-flight messages to zero; resolved notification and the rendered Ready=0 / Unacked=0 legend verified |
| Controlled error workload | 325 orders in 180.11 seconds: 244 HTTP 201 and 81 expected HTTP 503; 487 RPC attempts preserve the same 81 logical failures across retries |
| Error condition and recovery | Original >5% 5xx and >=100 requests/5m predicate held for at least 60 seconds; firing delivered; 700 subsequent orders all returned 201 over 360.00 seconds, and the rolling error share reached zero |
| Alert delivery | Six webhook records covering all three firing/resolved pairs; threshold and first-check guidance present |
| Real Grafana captures | Six 1920x1080 PNGs reviewed visually; all four panels, named replicas, units and fixed UTC ranges verified |
| Correlated order | Generated response ID joins HTTP 201, real Go Inventory, confirmed outbox publication and successful email completion; order/message IDs and worker hostname match |
| Raw log privacy | 11,433 main-project lines + 23,836 error-project lines = 35,269 raw lines; zero probe matches; all application lines valid JSON; six R6-09 cases passed in each project |
| Build and cleanup | Both sequential projects used the same four image IDs; owned containers, volumes, networks and image tags were removed; existing shop container IDs/states match the initial snapshot |

The order timeline uses correlation ID `a8a83f0b56c84b2f9332112550e9fbae`,
order ID `01a2387a-0912-7f1b-a596-0ab6f0158926`, and message ID `01a2387a-095b-7e23-9ace-6241f34dc70c`.
Its complete events and actual worker identities are in `main/order-timeline.json` and `main/timeline-identity.json`.

The build manifest records Shop base commit `4f973b9` plus the uncommitted source fingerprint,
and clean pinned warehouse commit `ab61d858c460e5d512396d7169082b84aaa40f85`.
Application and warehouse source were unchanged by R6-10; the work adds proof automation, CI and documentation.
This results document was finalized after the build and is not part of that earlier source fingerprint.

## Additional checks

- 35 Python privacy/acceptance tests passed, including missing evidence, stale recovery legend, changed image IDs,
  absent recovery, dropped iterations, secret matches, changed deployment, tampered hashes and stale ZIP controls.
- Four real Chromium DOM tests passed for full/drained queue legends, stale rendered values and invalid/in-flight values.
- All 16 promtool alert scenarios, Prometheus/Alertmanager configuration checks, Bash syntax and browser script syntax passed.
- Seven focused .NET API privacy tests passed during the R6-09 review.
- The standalone R6-09 run `20261202T194324Z-866-12629` passed all six cases and scanned 1,484 raw lines with zero matches.
- The completed acceptance directory passed independent validation of its evidence, every SHA-256 file hash and every ZIP member.

Revalidate the completed package from the repository root:

```bash
python3 tests/proof/requirement-6/acceptance-report.py validate artifacts/requirement-6/r6-10/20261202T202432Z-245-13962
```

The GitHub Actions job is configured but has not been executed for these local, unpushed changes.
The existing shop deployment had stopped API containers before this proof; the runner preserved those original states.
Its acceptance claims concern the two isolated deployments recorded in the package.

## Issues found and corrected

Windows native jq interpreted an HTTP `/api/...` argument as a Git installation path through MSYS conversion.
The privacy-case invocation now disables conversion for that route argument, while host file paths keep their normal conversion.
The standalone privacy rerun and both acceptance projects passed after the fix.

The earlier acceptance attempt `20261202T194553Z-476-25505` was rejected by visual review:
its instant queue reading was zero while the plotted recovery legend still showed 30. Its status is marked failed
and its shareable ZIP was removed; original observations remain for diagnosis.
The capture helper now reads the actual Grafana Ready/Unacked legend, waits for fresh recovery samples,
and uses bounded retries with new fixed time ranges. The accepted fresh run visibly shows the queue falling from 30 to zero,
and a regression rejects the instant-zero/rendered-30 mismatch.
