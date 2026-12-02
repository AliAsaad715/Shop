"""Validate and package R6-10 evidence. Python stdlib only; fixed safe errors, no raw secret output."""
import collections
import datetime as dt
import hashlib
import html
import importlib.util
import json
import math
import pathlib
import shutil
import struct
import subprocess
import sys
import zipfile

ROOT = pathlib.Path(__file__).resolve().parents[3]
EXPECTED_EVENTS = {"OrderReceived", "HttpRequestCompleted", "InventoryReserved", "OutboxPublished", "EmailCompleted"}
SCREENSHOTS = {"main": ("replica-down", "dashboard-load", "queue-full", "queue-recovered"),
               "errors": ("api-errors", "api-errors-recovered")}


class EvidenceError(ValueError):
    pass


def require(condition, reason):
    if not condition:
        raise EvidenceError(reason)


def read(path):
    return json.loads(pathlib.Path(path).read_text(encoding="utf-8-sig"))


def write(path, value):
    pathlib.Path(path).write_text(json.dumps(value, indent=2), encoding="utf-8")


def epoch(value):
    return dt.datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp() * 1000


def git(*args):
    return subprocess.check_output(["git", *args], cwd=ROOT).decode("utf-8", errors="replace").strip()


def current_source():
    paths = subprocess.check_output(["git", "ls-files", "-z", "--cached", "--others", "--exclude-standard"], cwd=ROOT)
    digest = hashlib.sha256()
    for name in sorted(set(paths.decode("utf-8").split("\0")) - {""}):
        path = ROOT / name
        digest.update(name.encode("utf-8") + b"\0")
        if path.is_file():
            digest.update(hashlib.sha256(path.read_bytes()).digest())
        elif not path.exists():
            digest.update(b"deleted")
    return dict(shop_commit=git("rev-parse", "HEAD"), warehouse_commit=git("-C", "warehouse", "rev-parse", "HEAD"),
                tree_sha256=digest.hexdigest(), worktree_status=git("status", "--porcelain"))


def event_times(directory):
    events = [json.loads(line) for line in (directory / "phase-events.jsonl").read_text().splitlines()]
    require(len({x["name"] for x in events}) == len(events), "Duplicated phase timing")
    for event in events:
        require(abs(epoch(event["at"]) - event["epoch_ms"]) < 1100, "Inconsistent UTC timing")
    return {x["name"]: x["epoch_ms"] for x in events}


def traffic(directory, mode):
    data = read(directory / f"k6-{mode}.json")
    metrics = data["metrics"]
    require(data["mode"] == mode and metrics["expected_status"]["values"]["rate"] == 1, "Unexpected HTTP outcome")
    require(metrics["http_req_failed"]["values"]["rate"] == 0, "Unexpected HTTP transport failure")
    points = []
    with (directory / f"k6-{mode}-samples.jsonl").open(encoding="utf-8") as samples:
        for line in samples:
            sample = json.loads(line)
            if sample.get("type") == "Point" and sample.get("metric") == "requests_by_instance":
                point = sample["data"]
                require(point["value"] == 1 and point["tags"]["replica"] in ("api1", "api2", "api3"), "Unknown response instance")
                points.append(point)
    total = int(metrics["http_reqs"]["values"]["count"])
    require(total == len(points), "Missing per-response instance samples")
    counts = collections.Counter(x["tags"]["replica"] for x in points)
    require(set(counts) == {"api1", "api2", "api3"}, "Missing traffic on a replica")
    success = int(metrics.get("orders_201", {}).get("values", {}).get("count", 0))
    failed = int(metrics.get("orders_503", {}).get("values", {}).get("count", 0))
    reads = int(metrics.get("product_reads", {}).get("values", {}).get("count", 0))
    duration = data["state"]["testRunDurationMs"]
    if mode == "mixed":
        require(duration >= 360000 and total >= 500 and reads > 0 and success > 0 and failed == 0, "Mixed load acceptance failed")
        require(reads + success == total and success == (total + 19) // 20, "Mixed workload ratio changed")
        require(metrics.get("dropped_iterations", {}).get("values", {}).get("count", 0) == 0, "Load iterations were dropped")
        require(max(epoch(x["time"]) for x in points) - min(epoch(x["time"]) for x in points) >= 360000,
                "Mixed request samples span less than six minutes")
    elif mode == "fault":
        require(duration >= 179000 and total >= 100 and success + failed == total and failed == total // 4,
                "Controlled error workload acceptance failed")
    else:
        require(duration >= 359000 and total >= 100 and success == total and failed == 0, "Healthy recovery acceptance failed")
    return dict(requests=total, reads_200=reads, orders_201=success, orders_503=failed,
                duration_ms=duration, by_instance=dict(counts)), points


def held_for_minute(response, start, end):
    require(response["status"] == "success", "Error predicate query failed")
    for series in response["data"]["result"]:
        beginning = previous = None
        for timestamp, value in series["values"]:
            timestamp *= 1000
            if not (start <= timestamp <= end and float(value) > .05):
                beginning = previous = None
                continue
            if previous is None or timestamp - previous > 16000:
                beginning = timestamp
            previous = timestamp
            if timestamp - beginning >= 60000:
                return True
    return False


def validate_phase(directory, name, image_set):
    baseline = read(directory / "baseline.json")
    require(baseline["status"] == "passed" and baseline["cleanup_completed"], "Phase or resource cleanup failed")
    require(read(directory / "build-images.json") == image_set, "Different builds were used")
    require(read(directory / "shop-before.json") == read(directory / "shop-after.json"), "Existing deployment changed")
    privacy = read(directory / "privacy.json")
    require(privacy["status"] == "passed" and privacy["raw_scan"] and privacy["match_count"] == 0
            and len(privacy["cases"]) == 6 and {x["name"] for x in privacy["cases"]} == {
                "success", "validation_failure", "authentication_failure", "exception_failure", "recovered_success", "proxy_failure"}
            and privacy["scanned_lines"] > 0 and privacy["application_json"]["all_json"], "Privacy acceptance failed")
    require(baseline["provenance"]["shop_commit"] == image_set["source"]["shop_commit"] and
            baseline["provenance"]["warehouse_commit"] == image_set["source"]["warehouse_commit"], "Source provenance mismatch")
    services = read(directory / "services.json")
    roles = {"api1": "api", "api2": "api", "api3": "api", "migrator": "api", "worker": "worker",
             "inventory": "inventory", "alert-receiver": "support", "inventory-stub": "support"}
    for service, role in roles.items():
        instances = [x for x in services if x["service"] == service]
        require(len(instances) == (3 if service == "worker" else 1), "Missing runtime build evidence")
        require(all(x["image_id"] == image_set["images"][role]["id"] for x in instances), "Runtime image ID mismatch")
    times = event_times(directory)
    screenshots = []
    for screenshot in SCREENSHOTS[name]:
        png = directory / "screenshots" / (screenshot + ".png")
        meta = read(png.with_suffix(".json"))
        header = png.read_bytes()[:24]
        require(header[:8] == b"\x89PNG\r\n\x1a\n" and png.stat().st_size >= 20000, "Missing or invalid screenshot")
        width, height = struct.unpack(">II", header[16:24])
        require(width == 1920 and height >= 600 and meta["status"] == "passed" and
                meta["dashboard_uid"] == "shop-r6-monitoring" and len(meta["panel_titles"]) == 4 and
                meta["units"] == ["short", "s", "percent", "short"] and
                meta["replica_legend"] == ["api1", "api2", "api3"], "Dashboard rendering evidence failed")
        require(len(meta["samples"]) == 5, "Missing dashboard query evidence")
        for index, sample in enumerate(meta["samples"]):
            response = sample["response"]
            require(response["status"] == "success" and len(response["data"]["result"]) > 0 and
                    all(math.isfinite(float(x["value"][1])) and float(x["value"][1]) >= 0 for x in response["data"]["result"]),
                    "Dashboard query is empty or non-finite")
            if index < 2:
                require(sorted(x["metric"]["replica"] for x in response["data"]["result"]) == ["api1", "api2", "api3"],
                        "Dashboard query lost a replica")
        percent = float(meta["samples"][2]["response"]["data"]["result"][0]["value"][1])
        require(percent == meta["error_percent"] and (percent > 5 if screenshot == "api-errors" else percent == 0),
                "Dashboard error percentage does not match the scenario")
        if screenshot in ("queue-full", "queue-recovered"):
            ready = float(meta["samples"][3]["response"]["data"]["result"][0]["value"][1])
            unacked = float(meta["samples"][4]["response"]["data"]["result"][0]["value"][1])
            require(ready == (30 if screenshot == "queue-full" else 0) and unacked == 0, "Dashboard queue values do not match the scenario")
            require(meta["rendered_queue"] == {"ready": ready, "unacked": 0}, "Rendered queue legend is stale")
        require(epoch(baseline["started_at"]) <= meta["from_ms"] < meta["to_ms"] <= epoch(meta["captured_at"])
                <= epoch(baseline["finished_at"]) + 1000, "Screenshot time range does not match the run")
        screenshots.append(dict(file=f"{name}/screenshots/{screenshot}.png", from_ms=meta["from_ms"], to_ms=meta["to_ms"]))
    notifications = read(directory / "receiver-final.json")
    alert_names = ("ApiReplicaDown", "EmailQueueFull") if name == "main" else ("ApiHighErrorRate",)
    for alert_name in alert_names:
        for status in ("firing", "resolved"):
            matching = [(record, alert) for record in notifications for alert in record["alerts"]
                        if alert["labels"]["alertname"] == alert_name and alert["status"] == status]
            require(len(matching) > 0, "Missing alert notification or recovery")
            for record, alert in matching:
                require(epoch(baseline["started_at"]) <= epoch(record["received_at"]) <= epoch(baseline["finished_at"]) + 1000,
                        "Notification belongs to another time range")
                require(alert["annotations"]["threshold"] and alert["annotations"]["first_check"], "Notification lacks guidance")
                if alert_name == "ApiReplicaDown":
                    require(alert["labels"].get("replica") == "api2", "Down notification identified another replica")
    if name == "main":
        summary, points = traffic(directory / "traffic", "mixed")
        down = [x for x in points if times["api2_down_observed"] <= epoch(x["time"]) < times["api2_restart_requested"]]
        back = [x for x in points if times["api2_recovered"] <= epoch(x["time"]) <= times["load_finished"]]
        down_counts = collections.Counter(x["tags"]["replica"] for x in down)
        back_counts = collections.Counter(x["tags"]["replica"] for x in back)
        require(down_counts["api1"] > 0 and down_counts["api3"] > 0 and down_counts["api2"] == 0,
                "No independent successful traffic during api2 loss")
        require(back_counts["api2"] > 0, "No independent returning api2 traffic")
        capture = read(directory / "screenshots/dashboard-load.json")
        require(capture["to_ms"] - times["load_started"] >= 360000 and
                epoch(capture["captured_at"]) < times["load_finished"], "Screenshot was not taken during six-minute load")
        full = read(directory / "queue-full.json")
        drained = read(directory / "queue-drained.json")
        require(full["messages_ready"] == 30 and full["messages_unacknowledged"] == 0 and full["consumers"] == 0
                and full["effective_policy_definition"]["max-length"] == 30, "Queue did not reach its actual capacity")
        require(drained["messages_ready"] == drained["messages_unacknowledged"] == 0 and drained["consumers"] == 3,
                "Queue did not recover")
        timeline = read(directory / "order-timeline.json")
        identity = read(directory / "timeline-identity.json")
        require(EXPECTED_EVENTS <= {x["event"] for x in timeline} and len(identity["correlation_id"]) == 32
                and all(x["correlation_id"] == identity["correlation_id"] for x in timeline), "Incomplete correlated order timeline")
        for event_name in EXPECTED_EVENTS:
            require(any(x["event"] == event_name and x["outcome"] == ("received" if event_name == "OrderReceived" else "success")
                        for x in timeline), "Missing successful business outcome")
        require(any(x["event"] == "HttpRequestCompleted" and x.get("status_code") == 201 for x in timeline),
                "Timeline lacks the actual successful HTTP completion")
        require(all(x["order_id"] == identity["order_id"] for x in timeline if "order_id" in x), "Timeline order ID mismatch")
        published = {x["message_id"] for x in timeline if x["event"] == "OutboxPublished"}
        delivered = {x["message_id"] for x in timeline if x["event"] == "EmailCompleted"}
        workers = {x["instance"] for x in timeline if x["event"] == "EmailCompleted"}
        require(published == delivered == {identity["message_id"]} and workers <= set(identity["worker_instances"]),
                "Outbox/worker message identity mismatch")
        summary.update(during_api2_loss=dict(down_counts), after_api2_recovery=dict(back_counts), timeline=identity)
    else:
        fault, _ = traffic(directory / "traffic", "fault")
        healthy, _ = traffic(directory / "traffic", "healthy")
        counts = read(directory / "stub-error-counts.json")
        require(counts["unique_orders"] == fault["requests"] and counts["logical_failures"] == fault["orders_503"]
                and counts["rpc_attempts"] > counts["unique_orders"], "Logical failures changed across RPC retries")
        require(held_for_minute(read(directory / "error-predicate-range.json"), times["fault_started"], times["fault_finished"]),
                "Error predicate was not held under real traffic for one minute")
        require(float(read(directory / "error-share-recovered.json")["data"]["result"][0]["value"][1]) == 0,
                "Rolling error window did not clear")
        summary = dict(fault=fault, recovery=healthy)
    return dict(status="passed", started_at=baseline["started_at"], finished_at=baseline["finished_at"],
                timings=times, privacy_scanned_lines=privacy["scanned_lines"], privacy_cases=[x["name"] for x in privacy["cases"]],
                screenshots=screenshots, traffic=summary, notification_records=len(notifications))


def validate(directory):
    images = read(directory / "main/build-images.json")
    phases = {name: validate_phase(directory / name, name, images) for name in ("main", "errors")}
    require(epoch(phases["main"]["finished_at"]) <= epoch(phases["errors"]["started_at"]), "Projects did not run sequentially")
    require(read(directory / "shop-before.json") == read(directory / "shop-after.json"), "Existing deployment changed")
    return dict(schema_version=1, status="passed", run_id=directory.name, source=images["source"], images=images["images"],
                started_at=phases["main"]["started_at"], finished_at=phases["errors"]["finished_at"], phases=phases)


def publish(work, results):
    # Called only after the combined raw application/proxy scan passed. Scan load output before publishing too.
    spec = importlib.util.spec_from_file_location("privacy", ROOT / "tests/proof/requirement-6/check-log-privacy.py")
    privacy = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(privacy)
    secrets = read(work / "privacy-secrets.json")
    files = list((work / "traffic").glob("k6-*"))
    files += [work / name for name in ("order-timeline.json", "timeline-identity.json") if (work / name).exists()]
    for file in files:
        require(not any(privacy.scan_probes(file.read_text(encoding="utf-8-sig"), secrets).values()), "Sensitive data in evidence output")
    for file in files:
        target = results / "traffic" / file.name if file.parent.name == "traffic" else results / file.name
        target.parent.mkdir(exist_ok=True)
        shutil.copyfile(file, target)


def package(directory):
    report = validate(directory)
    screenshot_entries = [shot for phase in report["phases"].values() for shot in phase["screenshots"]]
    gallery = "".join(f'<figure><a href="{html.escape(x["file"])}"><img src="{html.escape(x["file"])}" alt="Grafana evidence"></a>'
                      f'<figcaption>{html.escape(x["file"])}</figcaption></figure>' for x in screenshot_entries)
    main = report["phases"]["main"]["traffic"]
    errors = report["phases"]["errors"]["traffic"]
    raw_lines = sum(x["privacy_scanned_lines"] for x in report["phases"].values())
    rows = [
        ("Mixed traffic", f'{main["requests"]} requests / 7 minutes; {main["reads_200"]} reads and {main["orders_201"]} orders'),
        ("Replica loss and recovery", f'api1/api3 continued; {main["after_api2_recovery"]["api2"]} returning api2 responses'),
        ("Email queue", "30 ready / 0 unacked at actual capacity; drained to zero with three workers"),
        ("Controlled API faults", f'{errors["fault"]["orders_201"]} HTTP 201 and {errors["fault"]["orders_503"]} HTTP 503; held predicate and firing notification'),
        ("Healthy recovery", f'{errors["recovery"]["orders_201"]} successful orders / 6 minutes; rolling 5xx share returned to zero'),
        ("Notifications", "All three alert firing/resolved pairs delivered"),
        ("Order timeline", "Response correlation joins API, actual Go, confirmed outbox and the email worker"),
        ("Raw log privacy", f'{raw_lines:,} raw lines; zero probe matches; six correlated cases in each project'),
        ("Isolation and cleanup", "Exact image IDs reused; owned resources removed; existing shop IDs/states preserved"),
    ]
    checks = "".join(f'<tr><th scope="row">{html.escape(name)}</th><td>{html.escape(value)}</td><td class="pass">PASS</td></tr>'
                     for name, value in rows)
    body = ('<!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width">'
            '<title>Shop R6-10 acceptance proof</title><style>body{font:16px system-ui;max-width:1200px;margin:2rem auto;padding:1rem;'
            'background:#111827;color:#e5e7eb}a{color:#93c5fd}img{width:100%;height:auto}pre{white-space:pre-wrap;overflow-wrap:anywhere;'
            'background:#1f2937;padding:1rem}figure{margin:2rem 0}h1,.pass{color:#86efac}table{width:100%;border-collapse:collapse;'
            'margin:2rem 0}th,td{text-align:left;padding:.8rem;border-bottom:1px solid #374151}th{width:23%}'
            'details{margin:1rem 0}summary{cursor:pointer;color:#93c5fd}figcaption{padding:.5rem 0;color:#9ca3af}'
            '@media(max-width:650px){body{padding:.7rem}th,td{font-size:.85rem;padding:.5rem}}</style>'
            f'<h1>R6-10 acceptance: PASSED</h1><p>Run {html.escape(directory.name)}</p>'
            f'<p>UTC: {html.escape(report["started_at"])} — {html.escape(report["finished_at"])}</p>'
            '<p><a href="acceptance.json">Machine-readable acceptance and file hashes</a> · '
            '<a href="main/order-timeline.json">Order timeline</a> · <a href="main/privacy.json">Privacy scan</a></p>'
            f'<table><thead><tr><th>Acceptance check</th><th>Observed evidence</th><th>Result</th></tr></thead><tbody>{checks}</tbody></table>'
            f'<details><summary>Build identity, UTC timings and detailed counts</summary><pre>{html.escape(json.dumps(report, indent=2))}</pre></details>'
            f'<h2>Actual Grafana screenshots</h2>{gallery}</html>')
    (directory / "index.html").write_text(body, encoding="utf-8")
    files = sorted(path for path in directory.rglob("*") if path.is_file() and path.name not in ("acceptance.json", "evidence.zip"))
    report["files"] = {p.relative_to(directory).as_posix(): {"sha256": hashlib.sha256(p.read_bytes()).hexdigest(), "bytes": p.stat().st_size}
                       for p in files}
    write(directory / "acceptance.json", report)
    with zipfile.ZipFile(directory / "evidence.zip", "w", zipfile.ZIP_DEFLATED) as archive:
        for path in [*files, directory / "acceptance.json"]:
            archive.write(path, path.relative_to(directory).as_posix())
    return report


def validate_packaged(directory):
    fresh = validate(directory)
    saved = read(directory / "acceptance.json")
    for key in ("schema_version", "status", "run_id", "source", "images", "started_at", "finished_at", "phases"):
        require(saved[key] == fresh[key], "Packaged acceptance no longer matches its evidence")
    expected = set(saved["files"])
    actual = {p.relative_to(directory).as_posix() for p in directory.rglob("*") if p.is_file()
              and p.name not in ("acceptance.json", "evidence.zip")}
    require(expected == actual, "Packaged evidence file list changed")
    for name, metadata in saved["files"].items():
        path = (directory / name).resolve()
        require(path.is_relative_to(directory.resolve()) and path.stat().st_size == metadata["bytes"] and
                hashlib.sha256(path.read_bytes()).hexdigest() == metadata["sha256"], "Packaged evidence hash mismatch")
    with zipfile.ZipFile(directory / "evidence.zip") as archive:
        require(set(archive.namelist()) == expected | {"acceptance.json"}, "Archive evidence file list changed")
        for name, metadata in saved["files"].items():
            require(hashlib.sha256(archive.read(name)).hexdigest() == metadata["sha256"], "Archive evidence hash mismatch")
        require(archive.read("acceptance.json") == (directory / "acceptance.json").read_bytes(), "Archive manifest changed")


def remove_private(work):
    # Exact known files only. Build outputs remain for diagnosis; never recursively delete a computed workspace.
    for name in ("capture-config.json", "browser-capture.txt", "apis-before-recreate.log", "issued-tokens.jsonl",
                 "order-timeline.json", "timeline-identity.json", "timeline-lines.jsonl", "worker-instances.json"):
        (work / name).unlink(missing_ok=True)
    for path in (work / "traffic").glob("k6-*"):
        if path.is_file():
            path.unlink()
    if (work / "traffic").is_dir():
        (work / "traffic").rmdir()


def main():
    command, *args = sys.argv[1:]
    paths = [pathlib.Path(x) for x in args]
    try:
        if command == "stamp-source":
            data = read(paths[0]); data["source"] = current_source(); write(paths[0], data)
        elif command == "verify-source":
            require(read(paths[0])["source"] == current_source(), "Shared build source changed")
        elif command == "publish":
            publish(*paths)
        elif command == "remove-private":
            remove_private(paths[0])
        elif command == "package":
            package(paths[0]); print("R6-10 acceptance and evidence archive: passed")
        elif command == "validate":
            validate_packaged(paths[0]); print("R6-10 evidence validation: passed")
        else:
            raise EvidenceError("Unknown report command")
    except (ValueError, KeyError, TypeError, OSError, subprocess.SubprocessError, zipfile.BadZipFile):
        if command == "package":
            write(paths[0] / "acceptance.json", dict(schema_version=1, status="failed", reason="Missing, inconsistent or failed acceptance evidence"))
        print("FAILED: missing, inconsistent, private or unsuccessful acceptance evidence", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
