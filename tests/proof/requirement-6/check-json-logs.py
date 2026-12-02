"""Validate actual application output retained by an isolated R6 Compose proof (stdlib only)."""

import argparse
import collections
import datetime
import json
import pathlib
import re


CORE = set("timestamp level service instance event outcome correlation_id".split())
ALLOWED = CORE | set(
    "source event_id method route status_code duration_ms error_code exception_type "
    "order_id message_id attempt client_ip trace_id correlation_origin".split()
)
INVENTORY_ALLOWED = CORE | set("method code error_code order_id product_id duration_ms delay_ms grace_ms".split())
PREFIX = re.compile(r"^(api[123]|worker|migrator|inventory)-\d+\s*\|\s*\S+Z\s+(.*)$")


def check(run: pathlib.Path, include_inventory: bool = False, inventory_success_only: bool = False,
          log_path: pathlib.Path | None = None) -> dict:
    services = collections.Counter()
    names = collections.Counter()
    completed = []
    for number, line in enumerate((log_path or run / "compose.log").read_text(encoding="utf-8-sig").splitlines(), 1):
        match = PREFIX.match(line)
        if not match or not match[2].strip():
            continue
        service, payload = match.groups()
        if service == "inventory" and not include_inventory:
            continue
        try:
            event = json.loads(payload)
        except ValueError:
            raise ValueError(f"Non-JSON application output from {service} at compose.log:{number}") from None
        allowed = INVENTORY_ALLOWED if service == "inventory" else ALLOWED
        if not isinstance(event, dict) or not CORE <= event.keys() or event.keys() - allowed:
            raise ValueError(f"Invalid event fields at compose.log:{number}")
        instant = datetime.datetime.fromisoformat(event["timestamp"].replace("Z", "+00:00"))
        if instant.utcoffset() != datetime.timedelta(0):
            raise ValueError(f"Non-UTC timestamp at compose.log:{number}")
        cid = event["correlation_id"]
        if cid is not None and (not isinstance(cid, str) or not re.fullmatch("[0-9a-f]{32}", cid) or int(cid, 16) == 0):
            raise ValueError(f"Invalid correlation ID at compose.log:{number}")
        expected_service = service if service in ("worker", "inventory") else "api"
        if "correlation_origin" in event and event["correlation_origin"] not in (
            "request", "background", "legacy_outbox", "legacy_message", "generated"
        ):
            raise ValueError(f"Invalid correlation origin at compose.log:{number}")
        if event["service"] != expected_service:
            raise ValueError(f"Incorrect service identity at compose.log:{number}")
        if not isinstance(event["instance"], str) or not event["instance"]:
            raise ValueError(f"Missing instance at compose.log:{number}")
        services[service] += 1
        names[event["event"]] += 1
        if event["event"] == "HttpRequestCompleted":
            if cid is None or not isinstance(event.get("duration_ms"), (int, float)) or event["duration_ms"] < 0:
                raise ValueError(f"Incomplete HTTP event at compose.log:{number}")
            completed.append(event)
    if not all(services[name] > 0 for name in ("api1", "api2", "api3", "worker", "migrator")):
        raise ValueError("Missing application service output")
    if include_inventory and services["inventory"] == 0:
        raise ValueError("Missing actual Go warehouse output")
    if include_inventory and names["InventoryReserved"] == 0:
        raise ValueError("Missing raw Go reservation success output")
    if include_inventory and not inventory_success_only and not all(names[name] > 0 for name in ("InventoryReservationRejected", "InventoryCallFailed")):
        raise ValueError("Missing raw Go success, refusal or failure output")
    if names["HostListening"] < 3 or names["DatabaseInitializationCompleted"] != 1 or names["DatabaseInitializationStarted"] != 1:
        raise ValueError("Expected three listener events and exactly one migrator initialization")
    if len(completed) < 60 or {event["instance"] for event in completed} != {"api1", "api2", "api3"}:
        raise ValueError("Missing per-replica HTTP completion evidence")
    return dict(status="passed", application_lines=sum(services.values()), services=dict(services),
                events=dict(names), completed_requests=len(completed), all_json=True, allowlist=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("results", type=pathlib.Path, help="A run directory or its results parent")
    inventory = parser.add_mutually_exclusive_group()
    inventory.add_argument("--include-inventory", action="store_true", help="Enforce Go JSON plus success, refusal and failure scenarios (R6-05)")
    inventory.add_argument("--inventory-success-only", action="store_true", help="Enforce Go JSON and reservation success without requiring R6-05 failure injection (R6-06)")
    args = parser.parse_args()
    run = args.results
    if not (run / "compose.log").is_file():
        candidates = sorted(path.parent for path in run.glob("*/compose.log"))
        if not candidates:
            parser.exit(1, "No retained Compose log found\n")
        run = candidates[-1]
    try:
        report = check(run, args.include_inventory or args.inventory_success_only, args.inventory_success_only)
    except (ValueError, KeyError, TypeError, OSError) as error:
        parser.exit(1, f"FAILED: {error}\n")
    (run / "runtime-json.json").write_text(json.dumps(report, indent=2), encoding="utf-8")
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
