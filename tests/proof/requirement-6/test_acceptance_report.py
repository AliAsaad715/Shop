"""Independent negative controls for the acceptance gate. Synthetic records are never live proof evidence."""
import copy
import datetime as dt
import importlib.util
import json
import pathlib
import random
import struct
import tempfile
import unittest
import zlib

spec = importlib.util.spec_from_file_location("acceptance", pathlib.Path(__file__).with_name("acceptance-report.py"))
acceptance = importlib.util.module_from_spec(spec)
spec.loader.exec_module(acceptance)


def iso(ms):
    return dt.datetime.fromtimestamp(ms / 1000, dt.timezone.utc).isoformat()


def save(path, value):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(value), encoding="utf-8")


class AcceptanceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        rng = random.Random(12)
        raw = b"".join(b"\0" + (rng.randbytes(5760) if row < 10 else bytes(5760)) for row in range(1080))
        def chunk(name, value):
            return struct.pack(">I", len(value)) + name + value + struct.pack(">I", zlib.crc32(name + value))
        cls.png = (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 1920, 1080, 8, 2, 0, 0, 0))
                   + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))

    def setUp(self):
        temporary_root = acceptance.ROOT / "artifacts/requirement-6/r6-10/unit-temp"
        temporary_root.mkdir(parents=True, exist_ok=True)
        self.temp = tempfile.TemporaryDirectory(prefix="shop-r6-10-unit-", dir=temporary_root)
        self.root = pathlib.Path(self.temp.name).resolve()
        assert self.root.parent == temporary_root.resolve() and self.root.name.startswith("shop-r6-10-unit-")
        self.addCleanup(self.temp.cleanup)
        self.start = 1796205600000
        self.images = dict(source=dict(shop_commit="fixture-commit", warehouse_commit="fixture-inventory", tree_sha256="fixture"),
                           images={role: dict(tag="fixture-" + role, id="sha256:" + str(index) * 64)
                                   for index, role in enumerate(("api", "worker", "inventory", "support"), 1)})
        save(self.root / "shop-before.json", [])
        save(self.root / "shop-after.json", [])
        for name, offset in (("main", 0), ("errors", 930000)):
            directory = self.root / name
            start = self.start + offset
            self.make_phase(directory, name, start)

    def change(self, relative, update):
        path = self.root / relative
        value = json.loads(path.read_text())
        update(value)
        save(path, value)

    def make_phase(self, directory, name, start):
        finish = start + (900000 if name == "main" else 800000)
        save(directory / "baseline.json", dict(status="passed", cleanup_completed=True, started_at=iso(start), finished_at=iso(finish),
             provenance={key: self.images["source"][key] for key in ("shop_commit", "warehouse_commit")}))
        save(directory / "build-images.json", self.images)
        save(directory / "shop-before.json", [])
        save(directory / "shop-after.json", [])
        save(directory / "privacy.json", dict(status="passed", raw_scan=True, match_count=0, scanned_lines=1000,
             application_json=dict(all_json=True), cases=[dict(name=x) for x in
             ("success", "validation_failure", "authentication_failure", "exception_failure", "recovered_success", "proxy_failure")]))
        roles = dict(api1="api", api2="api", api3="api", migrator="api", worker="worker", inventory="inventory",
                     **{"alert-receiver": "support", "inventory-stub": "support"})
        save(directory / "services.json", [dict(service=service, image_id=self.images["images"][role]["id"])
             for service, role in roles.items() for _ in range(3 if service == "worker" else 1)])
        if name == "main":
            times = dict(load_started=start + 120000, api2_down_observed=start + 190000,
                         api2_restart_requested=start + 260000, api2_recovered=start + 280000,
                         load_finished=start + 540000)
            self.make_traffic(directory, "mixed", times["load_started"], 840, 420000, times)
            save(directory / "queue-full.json", dict(messages_ready=30, messages_unacknowledged=0, consumers=0,
                 effective_policy_definition={"max-length": 30}))
            save(directory / "queue-drained.json", dict(messages_ready=0, messages_unacknowledged=0, consumers=3))
            save(directory / "order-timeline.json", [dict(event=x, correlation_id="a" * 32,
                 outcome="received" if x == "OrderReceived" else "success", message_id="fixture-message", instance="fixture-worker",
                 status_code=201, order_id="fixture-order")
                 for x in ("OrderReceived", "InventoryReserved", "OutboxPublished", "HttpRequestCompleted", "EmailCompleted")])
            save(directory / "timeline-identity.json", dict(correlation_id="a" * 32, order_id="fixture-order", message_id="fixture-message", worker_instances=["fixture-worker"]))
            alerts = ("ApiReplicaDown", "EmailQueueFull")
        else:
            times = dict(fault_started=start + 120000, fault_finished=start + 300000)
            self.make_traffic(directory, "fault", times["fault_started"], 120, 180000)
            self.make_traffic(directory, "healthy", start + 300000, 120, 360000)
            save(directory / "stub-error-counts.json", dict(unique_orders=120, logical_failures=30, rpc_attempts=180))
            save(directory / "error-predicate-range.json", dict(status="success", data=dict(result=[dict(values=[
                 [(start + 200000 + 15000 * i) / 1000, "0.25"] for i in range(5)])])))
            save(directory / "error-share-recovered.json", dict(data=dict(result=[dict(value=[finish / 1000, "0"])])))
            alerts = ("ApiHighErrorRate",)
        (directory / "phase-events.jsonl").write_text("\n".join(json.dumps(dict(name=key, at=iso(value), epoch_ms=value))
             for key, value in times.items()), encoding="utf-8")
        for screenshot in acceptance.SCREENSHOTS[name]:
            to = start + (490000 if screenshot == "dashboard-load" else 670000)
            path = directory / "screenshots" / (screenshot + ".png")
            path.parent.mkdir(exist_ok=True)
            path.write_bytes(self.png)
            percent = 10 if screenshot == "api-errors" else 0
            sample_vectors = [[dict(metric=dict(replica=r), value=[to / 1000, "1"]) for r in ("api1", "api2", "api3")]
                              for _ in range(2)]
            sample_vectors += [[dict(metric={}, value=[to / 1000, str(value)])]
                               for value in (percent, 30 if screenshot == "queue-full" else 0, 0)]
            samples = [dict(response=dict(status="success", data=dict(result=vector))) for vector in sample_vectors]
            save(path.with_suffix(".json"), dict(status="passed", dashboard_uid="shop-r6-monitoring", from_ms=start + 120000,
                 to_ms=to, captured_at=iso(to + 1000), panel_titles=["a", "b", "c", "d"],
                 units=["short", "s", "percent", "short"], replica_legend=["api1", "api2", "api3"], samples=samples, error_percent=percent,
                 rendered_queue=dict(ready=30 if screenshot == "queue-full" else 0, unacked=0)))
        save(directory / "receiver-final.json", [dict(received_at=iso(start + 350000), alerts=[dict(status=status,
             labels=dict(alertname=alert, replica="api2"), annotations=dict(threshold="fixture threshold", first_check="fixture check"))])
             for alert in alerts for status in ("firing", "resolved")])

    def make_traffic(self, directory, mode, start, count, duration, times=None):
        success = (count + 19) // 20 if mode == "mixed" else count - count // 4 if mode == "fault" else count
        failed = count // 4 if mode == "fault" else 0
        reads = count - success if mode == "mixed" else 0
        metrics = {key: dict(values=value) for key, value in dict(expected_status=dict(rate=1), http_req_failed=dict(rate=0),
            http_reqs=dict(count=count), orders_201=dict(count=success), orders_503=dict(count=failed),
            product_reads=dict(count=reads), dropped_iterations=dict(count=0)).items()}
        save(directory / "traffic" / f"k6-{mode}.json", dict(mode=mode, state=dict(testRunDurationMs=duration), metrics=metrics))
        points = []
        for i in range(count):
            timestamp = start + i * duration / count
            replica = "api" + str(i % 3 + 1)
            if times and times["api2_down_observed"] <= timestamp < times["api2_restart_requested"]:
                replica = "api1" if i % 2 else "api3"
            points.append(dict(type="Point", metric="requests_by_instance", data=dict(value=1, time=iso(timestamp), tags=dict(replica=replica))))
        (directory / "traffic" / f"k6-{mode}-samples.jsonl").write_text("\n".join(map(json.dumps, points)), encoding="utf-8")

    def test_complete_independent_fixture_passes_and_packages_offline_report(self):
        report = acceptance.package(self.root)
        self.assertEqual("passed", report["status"])
        self.assertEqual(840, report["phases"]["main"]["traffic"]["requests"])
        self.assertTrue((self.root / "evidence.zip").is_file())
        self.assertIn("main/order-timeline.json", report["files"])
        acceptance.validate_packaged(self.root)

    def test_tampering_with_a_packaged_report_file_cannot_pass(self):
        acceptance.package(self.root)
        (self.root / "index.html").write_text("changed after packaging")
        with self.assertRaises(ValueError): acceptance.validate_packaged(self.root)

    def test_stale_or_replaced_archive_cannot_pass(self):
        acceptance.package(self.root)
        import zipfile
        with zipfile.ZipFile(self.root / "evidence.zip", "w") as archive:
            archive.writestr("unrelated.txt", "fixture")
        with self.assertRaises(ValueError): acceptance.validate_packaged(self.root)

    def test_missing_screenshot_cannot_pass(self):
        (self.root / "main/screenshots/dashboard-load.png").unlink()
        with self.assertRaises((ValueError, OSError)): acceptance.validate(self.root)

    def test_instant_zero_does_not_override_a_stale_rendered_queue_legend(self):
        self.change("main/screenshots/queue-recovered.json", lambda value: value.update(rendered_queue=dict(ready=30, unacked=0)))
        with self.assertRaises(ValueError): acceptance.validate(self.root)

    def test_different_build_or_runtime_image_cannot_pass(self):
        self.change("errors/build-images.json", lambda value: value["images"]["api"].update(id="wrong"))
        with self.assertRaises(ValueError): acceptance.validate(self.root)

    def test_missing_runtime_role_cannot_pass(self):
        self.change("main/services.json", lambda value: value.pop())
        with self.assertRaises(ValueError): acceptance.validate(self.root)

    def test_wrong_actual_runtime_image_cannot_pass(self):
        self.change("main/services.json", lambda value: value[0].update(image_id="wrong-runtime-image"))
        with self.assertRaises(ValueError): acceptance.validate(self.root)

    def test_failed_phase_cleanup_cannot_pass(self):
        self.change("main/baseline.json", lambda value: value.update(cleanup_completed=False))
        with self.assertRaises(ValueError): acceptance.validate(self.root)

    def test_empty_or_nan_snapshot_data_cannot_pass(self):
        original = acceptance.read(self.root / "main/screenshots/dashboard-load.json")
        for empty in (True, False):
            value = copy.deepcopy(original)
            if empty: value["samples"][0]["response"]["data"]["result"] = []
            else: value["samples"][0]["response"]["data"]["result"][0]["value"][1] = "NaN"
            save(self.root / "main/screenshots/dashboard-load.json", value)
            with self.assertRaises(ValueError): acceptance.validate(self.root)

    def test_nonzero_final_rolling_error_share_cannot_pass(self):
        self.change("errors/error-share-recovered.json", lambda value: value["data"]["result"][0]["value"].__setitem__(1, "0.01"))
        with self.assertRaises(ValueError): acceptance.validate(self.root)

    def test_one_secret_match_cannot_pass(self):
        self.change("main/privacy.json", lambda value: value.update(match_count=1))
        with self.assertRaises(ValueError): acceptance.validate(self.root)

    def test_wrong_privacy_cases_cannot_pass(self):
        self.change("main/privacy.json", lambda value: value["cases"][0].update(name="unrelated"))
        with self.assertRaises(ValueError): acceptance.validate(self.root)

    def test_screenshot_outside_run_or_after_load_cannot_pass(self):
        self.change("main/screenshots/dashboard-load.json", lambda value: value.update(captured_at=iso(self.start + 850000)))
        with self.assertRaises(ValueError): acceptance.validate(self.root)

    def test_missing_recovery_cannot_pass(self):
        self.change("main/receiver-final.json", lambda value: value.pop())
        with self.assertRaises(ValueError): acceptance.validate(self.root)

    def test_missing_or_different_timeline_correlation_cannot_pass(self):
        self.change("main/order-timeline.json", lambda value: value[-1].update(correlation_id="b" * 32))
        with self.assertRaises(ValueError): acceptance.validate(self.root)

    def test_wrong_worker_message_id_cannot_pass(self):
        self.change("main/order-timeline.json", lambda value: value[-1].update(message_id="other"))
        with self.assertRaises(ValueError): acceptance.validate(self.root)

    def test_dropped_iterations_cannot_pass(self):
        self.change("main/traffic/k6-mixed.json", lambda value: value["metrics"]["dropped_iterations"]["values"].update(count=1))
        with self.assertRaises(ValueError): acceptance.validate(self.root)

    def test_old_aggregate_api2_counts_do_not_prove_returning_traffic(self):
        path = self.root / "main/traffic/k6-mixed-samples.jsonl"
        points = [json.loads(line) for line in path.read_text().splitlines()]
        for point in points:
            if acceptance.epoch(point["data"]["time"]) >= self.start + 280000 and point["data"]["tags"]["replica"] == "api2":
                point["data"]["tags"]["replica"] = "api1"
        path.write_text("\n".join(map(json.dumps, points)))
        with self.assertRaises(ValueError): acceptance.validate(self.root)

    def test_short_error_predicate_or_nonzero_recovery_cannot_pass(self):
        self.change("errors/error-predicate-range.json", lambda value: value["data"]["result"][0]["values"].pop())
        with self.assertRaises(ValueError): acceptance.validate(self.root)

    def test_changed_existing_stack_or_failed_cleanup_cannot_pass(self):
        save(self.root / "shop-after.json", [dict(id="changed")])
        with self.assertRaises(ValueError): acceptance.validate(self.root)


if __name__ == "__main__":
    unittest.main()
