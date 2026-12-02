# R6-09 — Log privacy

R6-09 exercises the real deployment, then scans **raw stdout and stderr before artifact redaction**.
It also strengthens the existing three-host API test with distinct password/token/cookie canaries,
actual issued JWTs and an exception containing a fake connection string and the canaries.

## Source policy

- The existing .NET JSON formatter emits an allowlist of fields. It excludes rendered messages,
  exception text, bodies, raw queries, headers, cookies, credentials and email content.
  The test requires useful completion events, safe exception types/error codes and correlation IDs.
- Nginx uses `$request_method $uri $server_protocol`. It no longer stores the request line or
  any query parameter; this also handles unknown/repeated `access_token` parameters. Arbitrary correlation headers are rejected at the log boundary.
- Nginx request error messages cannot use a custom safe format and may contain the original
  request/query/headers. The server sends these to `/dev/null`; status, upstream addresses,
  upstream status, timing and a validated 32-hex request correlation ID remain in access logs. Main-context startup/configuration errors
  remain on stderr. This deliberately trades detailed per-request Nginx error text for privacy.
- Go, worker, migrator, framework and RabbitMQ output is included in the raw scan. Every .NET/Go
  application line must also pass the existing JSON/field/correlation validation.

## Run

Prerequisites: Docker Engine with Compose v2 (Linux containers), .NET from `global.json`, Git,
Bash, curl, jq and Python 3.10+. On Windows use Git Bash. The runner selects a real `python3` or `python`,
skips Windows Store aliases, and accepts `PYTHON_BIN` to choose an executable explicitly.

```bash
git submodule update --init warehouse
python3 -m unittest discover -s tests/proof/requirement-6 -p 'test_log_privacy.py' -v
dotnet test tests/Shop.Api.IntegrationTests -m:1 -nr:false \
  --filter 'FullyQualifiedName~StructuredLoggingApiTests|FullyQualifiedName~JsonLoggingTests'
bash tests/proof/requirement-6/log-privacy-checks.sh
```

The proof reuses R6's random named Compose project, three API replicas, three workers, random host
ports, separate databases/vhost and Mailpit. It first completes the real HTTP → warehouse → outbox
→ RabbitMQ → email baseline. It never injects failures into an existing deployment.

| Case | Expected HTTP | Exercise |
| --- | --- | --- |
| `success` | 200 | Actual login with the canary password |
| `validation_failure` | 422 | Invalid registration, canary in body |
| `authentication_failure` | 401 | Order with fake bearer token |
| `exception_failure` | 500 | Order insert rejected by a temporary database trigger |
| `recovered_success` | 201 | Order after removing the trigger |
| `proxy_failure` | 502/504 | All three owned API containers stopped, then restarted |

All six requests include fake password/token/cookie query values, a cookie, a secret header and
distinct valid correlation IDs. Authenticated orders use an actual test JWT. The scanner checks
both issued login JWTs as well. The trigger uses a constant safe message; the API integration test
separately verifies that secret-bearing exception messages never reach logs. No production failure
endpoint or dependency is added.

## Evidence and pass conditions

CI job `log-privacy` in `observability.yml` uploads `requirement-6-log-privacy`.
Local runs write `artifacts/requirement-6/r6-09/<run>/`:

- `privacy.json`: zero matches per probe, total scanned lines/bytes, source counts, case names,
  timestamps/correlations/statuses and application JSON validation.
- `privacy-cases.json`: actual HTTP cases, with one matching application completion per API case and a
  query-free Nginx access entry with the same validated correlation ID required for each case (the proxy failure never reaches an API).
- `baseline.json`, provenance, order/worker/queue evidence and `summary.txt`: same isolated build
  and deployment, including cleanup and unchanged existing `shop` containers.
- `compose.log`: retained only after the raw scan passes; ordinary baseline credential redaction
  occurs **after** the privacy decision. A failing raw log or probe manifest is never uploaded.

Missing sources/cases/events, malformed JSON and a single literal/URL-encoded/JSON-escaped probe
all fail the gate. Fourteen scanner tests include injected-leak negative controls across app,
proxy, worker, broker, arbitrary stderr and database lines. Probes and matching lines are never
printed in failure reports. The private raw snapshot and manifest are deleted during cleanup.

The evidence proves these exercised paths, rather than claiming that a finite canary test can
detect every possible secret. Keep credentials out of URL paths and static log category names.

The older R5 Nginx/browser demo now carries fixed probe enums in valid correlation IDs instead
of relying on query strings appearing in production logs. Its local log reader decodes only those
fixed IDs; it never restores raw request data.
