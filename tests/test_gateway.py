import asyncio
import json
import secrets
import unittest
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from pathlib import Path

from services.runtime.gateway import create_app
from services.runtime.harness import Authority, Budget, Provider
from starter.contracts import validate_payload
from starter.guards import ContextBinding


FIXTURE = Path(__file__).parent / "fixtures" / "contracts" / "execute.json"
CLOCK = datetime(2026, 1, 1, 12, 4, 15, tzinfo=timezone.utc)


class GatewayTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.token = secrets.token_urlsafe()
        self.headers = [
            (b"authorization", f"Bearer {self.token}".encode()),
            (b"content-type", b"application/json"),
        ]
        exchange = json.loads(FIXTURE.read_text(encoding="utf-8"))
        self.raw = json.dumps(exchange["request"]).encode()
        self.output = {
            key: exchange["result"][key]
            for key in ("status", "candidates", "facts", "hypotheses", "limitations")
        }
        self.calls = 0
        self.authority = Authority(
            "synthetic-owner",
            ContextBinding("synthetic-conversation-1", "synthetic-session-1", 4, 2, False),
            "synthetic-consent-1",
            CLOCK + timedelta(minutes=1),
            frozenset({"synthetic"}),
            False,
            False,
        )
        self.provider = Provider("synthetic", "synthetic-gateway-v1", self.generate)

    async def generate(self, _prompt):
        self.calls += 1
        return json.dumps(self.output).encode()

    def app(self, *, budget=Budget()):
        return create_app(
            bearer_token=self.token,
            owner_id="synthetic-owner",
            authorized_scope=lambda: self.authority,
            provider=self.provider,
            budget=budget,
            clock=lambda: CLOCK,
        )

    async def send(self, app, *, body=None, headers=None, disconnect=None, receive_body=None):
        emitted = []
        body = self.raw if body is None else body
        chunks = [body] if isinstance(body, bytes) else body
        received = 0

        async def receive():
            nonlocal received
            if received < len(chunks):
                if receive_body is not None:
                    await receive_body.wait()
                chunk = chunks[received]
                received += 1
                return {"type": "http.request", "body": chunk, "more_body": received < len(chunks)}
            if disconnect is not None:
                await disconnect.wait()
                return {"type": "http.disconnect"}
            await asyncio.Future()

        async def emit(message):
            emitted.append(message)

        await app({
            "type": "http",
            "asgi": {"version": "3.0"},
            "http_version": "1.1",
            "method": "POST",
            "scheme": "http",
            "path": "/v1/execute",
            "raw_path": b"/v1/execute",
            "query_string": b"",
            "headers": self.headers if headers is None else headers,
            "client": ("127.0.0.1", 12345),
            "server": ("127.0.0.1", 8000),
        }, receive, emit)
        head, body = emitted
        return head["status"], json.loads(body["body"]), received

    async def test_rejects_unauthenticated_request_without_reading_body(self):
        status, result, received = await self.send(
            self.app(), headers=[(b"content-type", b"application/json")]
        )
        self.assertEqual((status, received, self.calls), (401, 0, 0))
        self.assertEqual(result, {"error": "unauthorized"})

    async def test_unambiguous_auth_header_required(self):
        for headers in (
            [(b"authorization", b"Bearer SYNTHETIC_SENTINEL")],
            self.headers + [(b"authorization", b"Bearer SYNTHETIC_SENTINEL")],
        ):
            status, result, received = await self.send(self.app(), headers=headers)
            self.assertEqual((status, received, self.calls), (401, 0, 0))
            self.assertNotIn("SYNTHETIC_SENTINEL", str(result))

    async def test_executes_valid_synthetic_request(self):
        status, result, _ = await self.send(self.app())
        self.assertEqual(status, 200)
        validate_payload("result.schema.json", result)
        self.assertEqual((result["status"], self.calls), ("ok", 1))

    async def test_malformed_and_oversized_are_sanitized(self):
        app = self.app(budget=Budget(max_request_bytes=32))
        for body, status, error in (
            (b'{"SYNTHETIC_SENTINEL":', 400, "invalid_request"),
            ([b"x" * 20, b"y" * 20, b"z" * 20], 429, "request_too_large"),
        ):
            with self.subTest(status=status):
                got, result, received = await self.send(app, body=body)
                self.assertEqual((got, result), (status, {"error": error}))
                self.assertLessEqual(received, 2)
        self.assertEqual(self.calls, 0)

    async def test_rejects_unverified_cloud_provider_despite_policy_opt_in(self):
        self.provider = replace(self.provider, is_cloud=True)
        self.authority = replace(self.authority, allow_cloud=True)
        request = json.loads(self.raw)
        request["policy"]["allow_cloud"] = True
        status, result, _ = await self.send(self.app(), body=json.dumps(request).encode())
        self.assertEqual((status, result, self.calls), (403, {"error": "policy_blocked"}, 0))

    async def test_concurrency_rejection_and_disconnect_release_capacity(self):
        started = asyncio.Event()
        released = asyncio.Event()
        disconnect = asyncio.Event()
        old_generate = self.provider.generate

        async def hold(prompt):
            if started.is_set():
                return await old_generate(prompt)
            started.set()
            try:
                await asyncio.Future()
            finally:
                released.set()

        self.provider = replace(self.provider, generate=hold)
        app = self.app()
        first = asyncio.create_task(self.send(app, disconnect=disconnect))
        try:
            await asyncio.wait_for(started.wait(), 1)
            status, result, received = await self.send(app)
            self.assertEqual((status, result, received), (429, {"error": "busy"}, 0))
        finally:
            disconnect.set()
            await asyncio.wait_for(first, 1)
        await asyncio.wait_for(released.wait(), 1)
        status, result, _ = await self.send(app)
        self.assertEqual((status, result["status"], self.calls), (200, "ok", 1))

    async def test_slow_body_consumes_request_budget_and_releases_capacity(self):
        app = self.app(budget=Budget(timeout_seconds=0.08))
        stalled = asyncio.Event()
        status, result, received = await self.send(app, receive_body=stalled)
        self.assertEqual((status, result, received, self.calls), (429, {"error": "timeout"}, 0, 0))
        status, result, _ = await self.send(app)
        self.assertEqual((status, result["status"], self.calls), (200, "ok", 1))

    async def test_provider_unavailable_uses_sanitized_503(self):
        async def unavailable(_prompt):
            self.calls += 1
            raise RuntimeError("SYNTHETIC_PROVIDER_SENTINEL")

        self.provider = replace(self.provider, generate=unavailable)
        status, result, _ = await self.send(self.app())
        self.assertEqual(status, 503)
        self.assertEqual(result, {"error": "provider_unavailable"})
        self.assertEqual(self.calls, 1)

    async def test_disconnect_does_not_admit_more_work_while_transport_is_still_active(self):
        started = asyncio.Event()
        cancelled = asyncio.Event()
        allow_cleanup = asyncio.Event()
        finished = asyncio.Event()
        disconnect = asyncio.Event()
        generate = self.provider.generate

        async def slow_cleanup(prompt):
            if started.is_set():
                return await generate(prompt)
            started.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                cancelled.set()
                await allow_cleanup.wait()
            finally:
                finished.set()
            return json.dumps(self.output).encode()

        self.provider = replace(self.provider, generate=slow_cleanup)
        app = self.app()
        first = asyncio.create_task(self.send(app, disconnect=disconnect))
        try:
            await asyncio.wait_for(started.wait(), 1)
            disconnect.set()
            await asyncio.wait_for(first, 1)
            await asyncio.wait_for(cancelled.wait(), 1)
            status, result, received = await self.send(app)
            self.assertFalse(finished.is_set())
            self.assertEqual(status, 429)
            self.assertEqual((result, received), ({"error": "busy"}, 0))
        finally:
            allow_cleanup.set()
            await asyncio.wait_for(finished.wait(), 1)
        status, result, _ = await self.send(app)
        self.assertEqual((status, result["status"], self.calls), (200, "ok", 1))
