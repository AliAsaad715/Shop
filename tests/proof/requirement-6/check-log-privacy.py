"""R6-09: fail closed on raw Compose logs, without printing secret values or matching lines."""

import collections
import importlib.util
import json
import pathlib
import re
import sys
import urllib.parse

spec = importlib.util.spec_from_file_location("json_logs", pathlib.Path(__file__).with_name("check-json-logs.py"))
json_logs = importlib.util.module_from_spec(spec)
spec.loader.exec_module(json_logs)
CASES = {"success": 200, "validation_failure": 422, "authentication_failure": 401,
         "exception_failure": 500, "recovered_success": 201, "proxy_failure": 502}
PREFIX = re.compile(r"^(\S+)-\d+\s*\|\s*\S+Z\s+(.*)$")


class EvidenceError(ValueError):
    """Only fixed validation messages may be included in the public report."""


def scan_probes(raw: str, secrets: dict) -> dict:
    decoded = urllib.parse.unquote(raw)
    return {key: sum(raw.count(probe) for probe in {value, urllib.parse.quote(value, safe=""),
                    json.dumps(value, ensure_ascii=True)[1:-1]})
            + (decoded.count(value) if value not in raw else 0) for key, value in secrets.items()}


def check(log: pathlib.Path, secrets: dict, cases: list) -> dict:
    if not {"password", "token", "cookie", "issued_jwt", "login_jwt"} <= secrets.keys() or any(
        not isinstance(value, str) or len(value) < 12 for value in secrets.values()
    ):
        raise EvidenceError("Missing/non-unique privacy probes or issued tokens")
    if len({secrets[key] for key in ("password", "token", "cookie")}) != 3:
        raise EvidenceError("Canaries must be distinct")
    raw = log.read_text(encoding="utf-8-sig")
    # Inspect literal, percent-encoded and JSON-escaped values. No replacement/redaction before this step.
    matches = scan_probes(raw, secrets)
    if any(matches.values()):
        return {"status": "failed", "reason": "Sensitive probes found in raw logs", "matches": matches,
                "match_count": sum(matches.values()), "scanned_lines": len(raw.splitlines()), "raw_scan": True}
    try:
        runtime = json_logs.check(log.parent, include_inventory=True, inventory_success_only=True, log_path=log)
    except (ValueError, KeyError, TypeError):
        raise EvidenceError("Application JSON contract failed") from None
    services = collections.Counter()
    events = []
    proxy = []
    for line in raw.splitlines():
        match = PREFIX.match(line)
        if not match:
            continue
        service, payload = match.groups()
        services[service] += 1
        if service.startswith("api"):
            events.append(json.loads(payload))
        elif service == "nginx":
            proxy.append(payload)
    required = {"api1", "api2", "api3", "worker", "migrator", "inventory", "rabbitmq", "nginx"}
    if not required <= services.keys():
        raise EvidenceError("Missing application, broker or proxy log sources")
    if len(cases) != len(CASES) or {case["name"] for case in cases} != CASES.keys() or any(
        case["status"] != CASES[case["name"]] and not (case["name"] == "proxy_failure" and case["status"] == 504)
        for case in cases
    ):
        raise EvidenceError("Missing/incorrect HTTP privacy cases")
    if len({case["correlation_id"] for case in cases}) != len(CASES):
        raise EvidenceError("Privacy cases reused a correlation ID")
    for case in cases:
        completed = [event for event in events if event["event"] == "HttpRequestCompleted"
                     and event["correlation_id"] == case["correlation_id"]]
        if case["name"] == "proxy_failure":
            if completed or case["route"] != "/health" or case["method"] != "GET":
                raise EvidenceError("Proxy failure must happen before reaching an application")
        else:
            if len(completed) != 1 or completed[0].get("status_code") != case["status"]:
                raise EvidenceError("Missing exact correlated HTTP completion for " + case["name"])
            # Application logs retain the safe route TEMPLATE, including the API-version parameter.
            if completed[0].get("route") != case["route"].replace("/api/v1/", "/api/v{version:apiVersion}/"):
                raise EvidenceError("Unexpected HTTP route for " + case["name"])
        pattern = re.compile(r'"' + re.escape(case["method"] + " " + case["route"]) + r' HTTP/[^" ]+" ' + str(case["status"]) + r' upstream=')
        if not any(pattern.search(line) and line.endswith("correlation=" + case["correlation_id"]) for line in proxy):
            raise EvidenceError("Missing query-free proxy completion for " + case["name"])
        if case["name"] == "exception_failure" and not any(
            event["event"] == "RequestFailed" and event["correlation_id"] == case["correlation_id"]
            and event.get("exception_type") and event.get("error_code") for event in events
        ):
            raise EvidenceError("Missing useful safe exception diagnostics")
    return {"status": "passed", "match_count": 0, "matches": matches, "raw_scan": True,
            "scanned_lines": len(raw.splitlines()), "scanned_bytes": log.stat().st_size,
            "sources": dict(services), "cases": cases, "application_json": runtime}


def main() -> None:
    log, secret_file, case_file, output = map(pathlib.Path, sys.argv[1:])
    try:
        report = check(log, json.loads(secret_file.read_text()), json.loads(case_file.read_text()))
    except EvidenceError as error:
        report = {"status": "failed", "reason": str(error), "raw_scan": True}
    except (ValueError, KeyError, TypeError, OSError):
        # Do not echo parsing exceptions: they may contain the offending secret-bearing line/value.
        report = {"status": "failed", "reason": "Missing/invalid privacy evidence or application JSON", "raw_scan": True}
    output.write_text(json.dumps(report, indent=2), encoding="utf-8")
    print(json.dumps(report))
    sys.exit(0 if report["status"] == "passed" else 1)


if __name__ == "__main__":
    main()
