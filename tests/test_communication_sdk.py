import json
import secrets
import threading
import unittest
from contextlib import suppress
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

from clients.communication.client import CommunicationClient, CommunicationHTTPError

FIXTURE = json.loads((Path(__file__).parent / "fixtures/contracts/execute.json").read_text())


class FixtureServer(ThreadingHTTPServer):
    def __init__(self):
        super().__init__(("127.0.0.1", 0), FixtureHandler)
        self.bearer = secrets.token_urlsafe(32)
        self.calls = []
        self.redirect = False
        self.hold_response = False
        self.discovery = {"version": "1", "operations": ["generate_reply"]}
        self.reply = json.dumps(FIXTURE["result"]).encode("utf-8")


class FixtureHandler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        self.record()
        if self.server.redirect:
            self.send_response(302)
            self.send_header("Location", "/outside-contract")
            self.end_headers()
            return
        self.respond(json.dumps(self.server.discovery).encode("utf-8"))

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["content-length"])))
        self.record(body)
        self.respond(self.server.reply)

    def record(self, body=None):
        authorized = self.headers.get("authorization") == "Bearer " + self.server.bearer
        self.server.calls.append((self.path, authorized, body))

    def respond(self, body):
        if not self.server.calls[-1][1]:
            self.send_response(401)
            body = b'{"error":"unauthorized"}'
        else:
            self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        if self.server.hold_response:
            self.wfile.write(body[:1])
            threading.Event().wait(0.5)
            body = body[1:]
        with suppress(ConnectionError):
            self.wfile.write(body)


class CommunicationClientTests(unittest.TestCase):
    def setUp(self):
        self.server = FixtureServer()
        self.worker = threading.Thread(target=self.server.serve_forever, args=(0.01,), daemon=True)
        self.worker.start()
        self.origin = f"http://127.0.0.1:{self.server.server_port}"
        self.client = CommunicationClient(self.origin, self.server.bearer)
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.worker.join, 2)
        self.addCleanup(self.server.shutdown)

    def test_discovery_and_invocation_replay_contract_with_bearer(self):
        self.assertEqual(self.client.discover(), ("generate_reply",))
        self.assertEqual(self.client.invoke("generate_reply", FIXTURE["request"]), FIXTURE["result"])
        self.assertEqual(self.server.calls, [
            ("/v1/communication/capabilities", True, None),
            ("/v1/communication", True, {
                "version": "1", "operation": "generate_reply", "request": FIXTURE["request"],
            }),
        ])

    def test_rejects_unsafe_origins_and_operations(self):
        for origin in ("http://localhost:99", "http://127.1:99", "https://127.0.0.1:99",
                       self.origin + "/x", self.origin + "?q=x", "http://host@127.0.0.1:99", ""):
            with self.subTest(origin=origin), self.assertRaises(ValueError):
                CommunicationClient(origin, self.server.bearer)
        with self.assertRaises(ValueError):
            CommunicationClient(self.origin, "short")
        with self.assertRaises(ValueError):
            self.client.invoke("evaluate_outcome", FIXTURE["request"])
        self.assertEqual(self.server.calls, [])

    def test_rejects_redirects_and_reports_auth_status(self):
        self.server.redirect = True
        with self.assertRaises(CommunicationHTTPError) as error:
            self.client.discover()
        self.assertEqual(error.exception.status, 302)
        self.assertEqual(len(self.server.calls), 1)

        self.server.redirect = False
        rejected = CommunicationClient(self.origin, secrets.token_urlsafe(32))
        with self.assertRaises(CommunicationHTTPError) as error:
            rejected.discover()
        self.assertEqual(error.exception.status, 401)

    def test_rejects_incompatible_discovery_and_oversized_json(self):
        for field, value in (("version", "2"), ("operations", ["unknown_operation"])):
            self.server.discovery = {"version": "1", "operations": ["generate_reply"], field: value}
            with self.subTest(field=field), self.assertRaises(ValueError):
                self.client.discover()

        oversized = json.dumps({"large": "x" * 65536}).encode("utf-8")
        self.server.reply = oversized
        with self.assertRaises(ValueError):
            self.client.invoke("generate_reply", FIXTURE["request"])
        calls = len(self.server.calls)
        with self.assertRaises(ValueError):
            self.client.invoke("generate_reply", {"large": "x" * 65536})
        self.assertEqual(len(self.server.calls), calls)

    def test_deadline_bounds_stalled_response_body(self):
        self.server.hold_response = True
        with patch("clients.communication.client.TIMEOUT_SECONDS", 0.1):
            with self.assertRaises(OSError):
                self.client.discover()
        self.assertEqual(len(self.server.calls), 1)

    def test_rejects_success_body_with_mismatched_or_invalid_binding(self):
        for field, value in (
            ("status", "blocked"),
            ("request_id", "different-request"),
            ("conversation_id", "different-conversation"),
            ("session_id", "different-session"),
            ("context_version", 5),
            ("draft_version", 1),
            ("draft_version", True),
            ("expires_at", "2026-01-01T12:05:00.000001Z"),
            ("expires_at", "2026-01-01T12:03:00Z"),
            ("expires_at", "2026-02-30T12:00:00Z"),
            ("expires_at", "2026-01-01T12:00:00"),
        ):
            self.server.reply = json.dumps({**FIXTURE["result"], field: value}).encode()
            with self.subTest(field=field, value=value), self.assertRaises(ValueError):
                self.client.invoke("generate_reply", FIXTURE["request"])
        for field in ("status", "request_id", "conversation_id", "session_id",
                      "context_version", "draft_version", "expires_at"):
            result = {key: value for key, value in FIXTURE["result"].items() if key != field}
            self.server.reply = json.dumps(result).encode()
            with self.subTest(missing=field), self.assertRaises(ValueError):
                self.client.invoke("generate_reply", FIXTURE["request"])
        request = {**FIXTURE["request"], "context": {**FIXTURE["request"]["context"], "draft_version": 1}}
        self.server.reply = json.dumps({**FIXTURE["result"], "draft_version": True}).encode()
        with self.assertRaises(ValueError):
            self.client.invoke("generate_reply", request)

    def test_accepts_bound_abstention_with_equivalent_offset_expiry(self):
        result = {**FIXTURE["result"], "status": "abstain", "candidates": [],
                  "expires_at": "2026-01-01T20:05:00+08:00"}
        self.server.reply = json.dumps(result).encode()
        self.assertEqual(self.client.invoke("generate_reply", FIXTURE["request"]), result)
