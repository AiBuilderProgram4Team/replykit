import json
import secrets
import unittest

import test_gateway
from services.runtime.communication_intelligence import API_VERSION, EXTERNAL_TOOL_TASKS
from services.runtime.external_agent_demo import create_demo_app
from starter.contracts import validate_payload


class ExternalAgentGatewayTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.token = secrets.token_urlsafe()
        self.headers = [
            (b"authorization", f"Bearer {self.token}".encode()),
            (b"content-type", b"application/json"),
        ]
        self.request = json.loads(test_gateway.FIXTURE.read_text(encoding="utf-8"))["request"]
        self.raw = self.wire("generate_reply", self.request)
        self.app = create_demo_app(self.token)

    def wire(self, operation, request):
        return json.dumps({"version": API_VERSION, "operation": operation, "request": request}).encode()

    async def send(self, *, path="/v1/communication", **options):
        return await test_gateway.GatewayTests.send(self, self.app, path=path, **options)

    async def test_discovery_and_three_exact_fixture_operations(self):
        status, data, _ = await self.send(path="/v1/communication/capabilities", method="GET")
        self.assertEqual(status, 200)
        self.assertEqual(data, {"version": API_VERSION, "operations": sorted(EXTERNAL_TOOL_TASKS)})
        for operation, task in EXTERNAL_TOOL_TASKS.items():
            status, data, _ = await self.send(body=self.wire(operation, {**self.request, "task": task}))
            self.assertEqual(status, 200)
            validate_payload("result.schema.json", data)
            self.assertEqual(data["request_id"], self.request["request_id"])

    async def test_rejects_anonymous_and_browser_origin_before_body(self):
        for headers, expected in ((self.headers[1:], 401), (self.headers + [(b"origin", b"https://example.test")], 403)):
            status, _, received = await self.send(headers=headers)
            self.assertEqual((status, received), (expected, 0))
        unauthenticated, _, _ = await self.send(path="/v1/communication/capabilities", method="GET", headers=[])
        self.assertEqual(unauthenticated, 401)

    async def test_nonfixture_capsule_and_unsupported_tool_are_rejected(self):
        changed = {**self.request, "intent": "Other synthetic intent"}
        for body, expected in (
            (self.wire("generate_reply", changed), (403, {"error": "policy_blocked"})),
            (self.wire("evaluate_outcome", self.request), (400, {"error": "unsupported_operation"})),
            (b'{"version":"1",' + self.raw[1:], (400, {"error": "invalid_request"})),
        ):
            status, data, _ = await self.send(body=body)
            self.assertEqual((status, data), expected)

    async def test_existing_gateway_does_not_enable_the_fixture_surface(self):
        from services.runtime.dev_gateway import create_dev_app

        status, _, _ = await test_gateway.GatewayTests.send(
            self, create_dev_app(self.token), path="/v1/communication/capabilities", method="GET",
        )
        self.assertEqual(status, 404)
