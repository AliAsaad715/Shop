"""Negative controls for the raw-log privacy gate; no Docker or third-party packages."""

import copy
import importlib.util
import json
import pathlib
import unittest
from unittest.mock import MagicMock
import urllib.parse

spec = importlib.util.spec_from_file_location("privacy", pathlib.Path(__file__).with_name("check-log-privacy.py"))
privacy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(privacy)


class LogPrivacyTests(unittest.TestCase):
    def setUp(self):
        self.log = MagicMock(spec=pathlib.Path)
        self.secrets = {key: "R609-" + key + "-unique-fake-secret!" for key in
                        ("password", "token", "cookie", "issued_jwt", "login_jwt")}
        self.lines = []
        self.cases = []
        for index, (name, status) in enumerate(privacy.CASES.items(), 1):
            case = dict(name=name, status=status, correlation_id=f"{index:032x}", method="POST",
                        route="/api/v1/auth/login" if name == "success" else "/api/v1/orders")
            self.cases.append(case)
            if name == "proxy_failure":
                case.update(route="/health", method="GET")
            else:
                self.event("api1", "HttpRequestCompleted", correlation_id=case["correlation_id"],
                           status_code=status, duration_ms=1.5,
                           route=case["route"].replace("/api/v1/", "/api/v{version:apiVersion}/"))
            self.lines.append('nginx-1 | 2026-12-02T10:00:00Z [date] 127.0.0.1 "' + case["method"] + ' '
                              + case["route"] + ' HTTP/1.1" ' + str(status) + ' upstream=172.30.60.10:8080 correlation=' + case["correlation_id"])
            if status == 500:
                self.event("api1", "RequestFailed", correlation_id=case["correlation_id"],
                           exception_type="Npgsql.PostgresException", error_code="P0001")
        for index in range(60):
            self.event(f"api{index % 3 + 1}", "HttpRequestCompleted", correlation_id=f"{index + 100:032x}",
                       duration_ms=1, status_code=200)
        for service in ("api1", "api2", "api3"):
            self.event(service, "HostListening")
        self.event("migrator", "DatabaseInitializationStarted")
        self.event("migrator", "DatabaseInitializationCompleted")
        self.event("worker", "EmailCompleted")
        self.event("inventory", "InventoryReserved")
        self.lines.append("rabbitmq-1 | 2026-12-02T10:00:00Z broker ready")

    def event(self, service, name, **fields):
        value = dict(timestamp="2026-12-02T10:00:00Z", level="Information", service=(
            service if service in ("worker", "inventory") else "api"), instance=service,
            event=name, outcome="info", correlation_id=None)
        value.update(fields)
        self.lines.append(f"{service}-1 | 2026-12-02T10:00:00Z " + json.dumps(value))

    def scan(self):
        raw = "\n".join(self.lines)
        self.log.read_text.return_value = raw
        self.log.stat.return_value.st_size = len(raw.encode("utf-8"))
        return privacy.check(self.log, self.secrets, self.cases)

    def test_complete_clean_evidence_passes_with_nonzero_counts(self):
        report = self.scan()
        self.assertEqual("passed", report["status"])
        self.assertEqual(0, report["match_count"])
        self.assertGreater(report["application_json"]["application_lines"], 60)
        self.assertEqual(6, len(report["cases"]))

    def test_any_probe_in_any_raw_stream_is_detected_without_echoing_it(self):
        for key, value in self.secrets.items():
            for source in ("api1", "nginx", "rabbitmq", "worker", "postgres"):
                with self.subTest(key=key, source=source):
                    self.lines.append(f"{source}-1 | 2026-12-02T10:00:00Z " + value)
                    report = self.scan()
                    self.assertEqual("failed", report["status"])
                    self.assertGreater(report["match_count"], 0)
                    self.assertNotIn(value, json.dumps(report))
                    self.lines.pop()

    def test_encoded_query_canary_is_detected(self):
        self.lines.append("unprefixed stderr: " + urllib.parse.quote(self.secrets["password"], safe=""))
        self.assertEqual("failed", self.scan()["status"])

    def test_json_escaped_canary_is_detected(self):
        self.secrets["cookie"] += '"\\'
        self.lines.append(json.dumps(dict(cookie=self.secrets["cookie"])))
        self.assertEqual("failed", self.scan()["status"])

    def test_empty_or_partial_log_cannot_pass(self):
        self.lines = []
        with self.assertRaises(ValueError):
            self.scan()

    def test_invalid_application_json_cannot_pass(self):
        self.lines.append("api2-1 | 2026-12-02T10:00:00Z not-json")
        with self.assertRaises(ValueError):
            self.scan()

    def test_unknown_application_field_cannot_pass(self):
        self.event("worker", "EmailCompleted", body="not-allowed")
        with self.assertRaises(ValueError):
            self.scan()

    def test_missing_proxy_or_broker_cannot_pass(self):
        original = self.lines[:]
        for source in ("nginx", "rabbitmq"):
            with self.subTest(source=source):
                self.lines = [line for line in original if not line.startswith(source + "-")]
                with self.assertRaises(ValueError):
                    self.scan()

    def test_missing_or_wrong_status_case_cannot_pass(self):
        self.cases.pop()
        with self.assertRaises(ValueError):
            self.scan()

    def test_proxy_timeout_is_a_valid_upstream_failure_but_success_is_not(self):
        self.cases[-1]["status"] = 504
        self.lines = [line.replace('HTTP/1.1" 502 ', 'HTTP/1.1" 504 ') for line in self.lines]
        self.assertEqual("passed", self.scan()["status"])
        self.cases[-1]["status"] = 200
        with self.assertRaises(ValueError):
            self.scan()

    def test_missing_correlated_event_cannot_pass(self):
        self.cases[0]["correlation_id"] = "f" * 32
        with self.assertRaises(ValueError):
            self.scan()

    def test_query_bearing_proxy_completion_cannot_pass(self):
        self.lines = [line.replace('auth/login HTTP/', 'auth/login?unexpected=1 HTTP/') for line in self.lines]
        with self.assertRaises(ValueError):
            self.scan()

    def test_exception_without_safe_diagnostics_cannot_pass(self):
        self.lines = [line for line in self.lines if '"event": "RequestFailed"' not in line]
        with self.assertRaises(ValueError):
            self.scan()

    def test_missing_or_reused_probe_cannot_pass(self):
        original = copy.copy(self.secrets)
        del self.secrets["issued_jwt"]
        with self.assertRaises(ValueError):
            self.scan()
        self.secrets = original
        self.secrets["password"] = self.secrets["cookie"]
        with self.assertRaises(ValueError):
            self.scan()


if __name__ == "__main__":
    unittest.main()
