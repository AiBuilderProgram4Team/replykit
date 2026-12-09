import asyncio
import json
import secrets
import unittest
from datetime import datetime, timezone
from uuid import uuid4

from services.runtime.harness import GENERATION_FIELDS, Provider
from services.runtime.model_demo import create_demo_app, load_demo_exchange
from starter.contracts import validate_payload


class ModelDemoTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.token = secrets.token_urlsafe()
        self.request_id = str(uuid4()).upper()
        self.body = json.dumps({"request_id": self.request_id}).encode()
        self.headers = [
            (b"authorization", f"Bearer {self.token}".encode()),
            (b"content-type", b"application/json"),
        ]

    async def post(self, app, *, body=None, headers=None, client="127.0.0.1", disconnect=None):
        payload = self.body if body is None else body
        response = []
        received = 0

        async def receive():
            nonlocal received
            received += 1
            if received == 1:
                return {"type": "http.request", "body": payload, "more_body": False}
            if disconnect is not None:
                await disconnect.wait()
                return {"type": "http.disconnect"}
            await asyncio.Future()

        async def send(message):
            response.append(message)

        await app({
            "type": "http",
            "asgi": {"version": "3.0"},
            "http_version": "1.1",
            "method": "POST",
            "scheme": "http",
            "path": "/demo/reply",
            "raw_path": b"/demo/reply",
            "query_string": b"",
            "headers": self.headers if headers is None else headers,
            "client": (client, 12345),
            "server": ("127.0.0.1", 8765),
        }, receive, send)
        head, body = response
        return head["status"], json.loads(body["body"]), dict(head["headers"]), received

    async def test_reply_is_bound_to_client_id_and_server_fixture(self):
        app = create_demo_app(self.token)
        status, result, headers, _ = await self.post(app)
        self.assertEqual(status, 200)
        validate_payload("result.schema.json", result)
        self.assertEqual(result["request_id"], self.request_id)
        self.assertEqual(result["conversation_id"], "synthetic-conversation-1")
        self.assertEqual(result["session_id"], "synthetic-session-1")
        self.assertEqual((result["context_version"], result["draft_version"]), (4, 2))
        self.assertEqual(result["model_revision"], "synthetic-gateway-v1")
        self.assertEqual(result["status"], "ok")
        self.assertGreaterEqual(len({item["strategy"] for item in result["candidates"]}), 2)
        self.assertGreater(datetime.fromisoformat(result["expires_at"]), datetime.now(timezone.utc))
        self.assertEqual(headers[b"cache-control"], b"no-store")

    async def test_demo_rejects_untrusted_request_before_provider(self):
        calls = []

        async def generate(prompt):
            calls.append(prompt)
            raise AssertionError("invalid request reached provider")

        app = create_demo_app(self.token, provider=Provider("stub", "stub-v1", generate))
        for kwargs, expected in (
            ({"headers": self.headers[1:]}, (401, "unauthorized")),
            ({"client": "192.0.2.1"}, (403, "policy_blocked")),
            ({"body": b'{"request_id":"not-a-uuid"}'}, (400, "invalid_request")),
            ({"body": json.dumps({"request_id": self.request_id, "chat": "untrusted"}).encode()},
             (400, "invalid_request")),
            ({"body": b'{"request_id": "one", "request_id": "' + self.request_id.encode() + b'"}'},
             (400, "invalid_request")),
            ({"body": b" " * 129}, (429, "request_too_large")),
        ):
            with self.subTest(**kwargs):
                status, result, _, received = await self.post(app, **kwargs)
                self.assertEqual((status, result), (expected[0], {"error": expected[1]}))
                if "headers" in kwargs or "client" in kwargs:
                    self.assertEqual(received, 0)
        self.assertEqual(calls, [])

    async def test_cloud_requires_separate_trusted_authorization(self):
        calls = []

        async def generate(prompt):
            calls.append(prompt)
            raise RuntimeError("synthetic upstream error detail")

        provider = Provider("stub", "stub-v1", generate, is_cloud=True)
        for callback in (None, lambda: False, lambda: "true"):
            status, result, _, _ = await self.post(
                create_demo_app(self.token, provider=provider, cloud_authorized=callback),
            )
            self.assertEqual((status, result), (403, {"error": "policy_blocked"}))
        self.assertEqual(calls, [])

        app = create_demo_app(self.token, provider=provider, cloud_authorized=lambda: True)
        status, result, _, _ = await self.post(app)
        self.assertEqual((status, result), (503, {"error": "provider_unavailable"}))
        self.assertEqual(len(calls), 1)
        prompt = calls[0]
        self.assertEqual((prompt.task, prompt.intent), ("reply", "Confirm the practice time."))
        self.assertEqual(prompt.context["draft"], "")
        self.assertEqual([item["id"] for item in prompt.context["messages"]], ["synthetic-message-1"])

    async def test_revoked_cloud_authorization_discards_generated_reply(self):
        started, complete = asyncio.Event(), asyncio.Event()
        authorized = True

        async def generate(_prompt):
            started.set()
            await complete.wait()
            fixture_result = load_demo_exchange()["result"]
            return json.dumps({key: fixture_result[key] for key in GENERATION_FIELDS}).encode()

        app = create_demo_app(
            self.token,
            provider=Provider("stub", "stub-v1", generate, is_cloud=True),
            cloud_authorized=lambda: authorized,
        )
        pending = asyncio.create_task(self.post(app))
        try:
            await asyncio.wait_for(started.wait(), 1)
        finally:
            authorized = False
            complete.set()
            status, result, _, _ = await asyncio.wait_for(pending, 1)
        self.assertEqual((status, result), (403, {"error": "policy_blocked"}))

    async def test_disconnect_cancels_provider_and_releases_capacity(self):
        started, disconnect, cancelled = (asyncio.Event() for _ in range(3))

        async def generate(_prompt):
            started.set()
            try:
                await asyncio.Future()
            finally:
                cancelled.set()

        app = create_demo_app(self.token, provider=Provider("stub", "stub-v1", generate))
        pending = asyncio.create_task(self.post(app, disconnect=disconnect))
        try:
            await asyncio.wait_for(started.wait(), 1)
            status, result, _, received = await self.post(app)
            self.assertEqual((status, result, received), (429, {"error": "busy"}, 0))
        finally:
            disconnect.set()
            await asyncio.wait_for(pending, 1)
        await asyncio.wait_for(cancelled.wait(), 1)
