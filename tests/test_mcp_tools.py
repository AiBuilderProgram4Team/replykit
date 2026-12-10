import asyncio
import json
from datetime import datetime
from pathlib import Path
from unittest import IsolatedAsyncioTestCase

from jsonschema import Draft202012Validator

from services.runtime.harness import Authority, Budget, Failure, GENERATION_FIELDS, Provider, execute
from services.runtime.mcp_tools import MCPProtocolError, MCPTools
from starter.guards import ContextBinding


_FIXTURE = Path(__file__).parent / "fixtures" / "contracts" / "execute.json"
_VERSION = "io.modelcontextprotocol/protocolVersion"
_CAPABILITIES = "io.modelcontextprotocol/clientCapabilities"
_REPLY = "generate_reply"
_TASKS = {_REPLY: "reply", "evaluate_reply": "review", "understand_conversation": "understand"}


class MCPToolsTests(IsolatedAsyncioTestCase):
    def setUp(self):
        self.fixture = json.loads(_FIXTURE.read_text(encoding="utf-8"))
        self.allowed = frozenset({*_TASKS, "send_message"})
        self.calls = []
        self.result = self.fixture["result"]
        self.tools = self.adapter()

    def adapter(self, execute=None, **config):
        return MCPTools(execute or self.execute, lambda: self.allowed, _TASKS, **config)

    async def execute(self, name, request):
        self.calls.append((name, json.loads(request)))
        return self.result

    def params(self, **values):
        return json.dumps({"_meta": {_VERSION: "2026-07-28", _CAPABILITIES: {}}, **values}).encode()

    def call(self, *, name=_REPLY, request=None):
        return self.params(name=name, arguments={"request": self.fixture["request"] if request is None else request})

    async def test_discovery_lists_deterministic_granted_tools_with_contracts(self):
        reply = await self.tools.handle("tools/list", self.params())
        entries = reply["tools"]
        self.assertEqual(reply["resultType"], "complete")
        self.assertEqual([tool["name"] for tool in entries], ["evaluate_reply", _REPLY, "understand_conversation"])
        tool = entries[1]
        self.assertTrue(tool["annotations"]["readOnlyHint"])
        Draft202012Validator(tool["inputSchema"]).validate({"request": self.fixture["request"]})
        Draft202012Validator(tool["outputSchema"]).validate(self.fixture["result"])
        self.assertFalse(Draft202012Validator(tool["inputSchema"]).is_valid(
            {"request": {**self.fixture["request"], "task": "review"}}
        ))
        tool["inputSchema"]["properties"].clear()
        self.allowed = frozenset({_REPLY})
        next_reply = await self.tools.handle("tools/list", self.params())
        self.assertEqual([entry["name"] for entry in next_reply["tools"]], [_REPLY])
        self.assertIn("request", next_reply["tools"][0]["inputSchema"]["properties"])
        self.assertEqual(self.calls, [])

    async def test_discovery_obeys_the_outbound_budget(self):
        tools = self.adapter(budget=Budget(max_response_bytes=128))
        with self.assertRaises(MCPProtocolError):
            await tools.handle("tools/list", self.params())
        self.assertEqual(self.calls, [])

    async def test_requires_modern_metadata_on_each_request(self):
        await self.tools.handle("tools/list", self.params())
        for raw in (b"{}", self.params(_meta={_VERSION: "2026-07-28"}), self.params(
            _meta={_VERSION: "2026-07-28", _CAPABILITIES: []}
        )):
            with self.subTest(raw=raw), self.assertRaises(MCPProtocolError) as error:
                await self.tools.handle("tools/list", raw)
            self.assertEqual(error.exception.code, -32602)
        with self.assertRaises(MCPProtocolError) as unsupported:
            await self.tools.handle("tools/list", self.params(
                _meta={_VERSION: "2025-11-25", _CAPABILITIES: {}}
            ))
        self.assertEqual(unsupported.exception.code, -32022)
        self.assertEqual(unsupported.exception.data["supported"], ["2026-07-28"])
        self.assertEqual(self.calls, [])

    async def test_passes_only_bound_capsule_and_wraps_structured_result(self):
        raw = self.params(
            _meta={_VERSION: "2026-07-28", _CAPABILITIES: {}, "io.modelcontextprotocol/clientInfo": {
                "name": "UNTRUSTED CLAIM", "version": "1"
            }},
            name=_REPLY,
            arguments={"request": self.fixture["request"]},
        )
        result = await self.tools.handle("tools/call", raw)
        self.assertEqual(self.calls, [(_REPLY, self.fixture["request"])])
        self.assertEqual(result["resultType"], "complete")
        self.assertFalse(result["isError"])
        self.assertEqual(result["structuredContent"], self.fixture["result"])
        self.assertNotIn("UNTRUSTED CLAIM", str(result))
        result["structuredContent"]["facts"].append("CLIENT CHANGE")
        self.assertNotIn("CLIENT CHANGE", self.fixture["result"]["facts"])

    async def test_replays_synthetic_reply_on_the_existing_runtime(self):
        request, expected = self.fixture["request"], self.fixture["result"]
        context = request["context"]
        scope = Authority(
            "synthetic-owner",
            ContextBinding(
                context["conversation_id"], context["session_id"], context["version"],
                context["draft_version"], context["recipient_verified"],
            ),
            request["policy"]["consent_version"], datetime.fromisoformat(request["expires_at"]),
            frozenset({"synthetic"}), False, False,
        )
        observed = []

        async def generate(prompt):
            observed.append(prompt.task)
            return json.dumps({field: expected[field] for field in GENERATION_FIELDS}).encode()

        async def run_runtime(_name, capsule):
            return await execute(
                capsule, owner_id=scope.owner_id, authorized_scope=lambda: scope,
                provider=Provider("synthetic", expected["model_revision"], generate),
                clock=lambda: datetime.fromisoformat(context["observed_at"]),
            )

        reply = await self.adapter(run_runtime).handle("tools/call", self.call())
        self.assertEqual(observed, ["reply"])
        self.assertEqual(reply["structuredContent"], expected)

    async def test_rejects_unavailable_tools_and_non_tool_methods(self):
        self.allowed = frozenset({_REPLY})
        for name in ("understand_conversation", "send_message", "Generate_Reply"):
            with self.subTest(name=name), self.assertRaises(MCPProtocolError) as error:
                await self.tools.handle("tools/call", self.call(name=name))
            self.assertEqual(error.exception.code, -32602)
            self.assertNotIn(name, str(error.exception))
        with self.assertRaises(MCPProtocolError) as error:
            await self.tools.handle("resources/read", self.params())
        self.assertEqual(error.exception.code, -32601)
        self.assertEqual(self.calls, [])

    async def test_revoke_hides_an_inflight_result_and_later_calls(self):
        async def revoke_in_flight(name, request):
            result = await self.execute(name, request)
            self.allowed = frozenset()
            return result

        tools = self.adapter(revoke_in_flight)
        denied = await tools.handle("tools/call", self.call())
        self.assertTrue(denied["isError"])
        self.assertNotIn("structuredContent", denied)
        self.assertEqual((await tools.handle("tools/list", self.params()))["tools"], [])
        with self.assertRaises(MCPProtocolError):
            await tools.handle("tools/call", self.call())
        self.assertEqual(len(self.calls), 1)

    async def test_rejects_malformed_capsules_and_reserved_arguments_before_dispatch(self):
        request = self.fixture["request"]
        for raw in (
            self.call(request={}),
            self.call(request={**self.fixture["request"], "task": "understand"}),
            self.call(request={**self.fixture["request"], "owner_id": "UNTRUSTED"}),
            self.call(request={**request, "policy": {**request["policy"], "allow_cloud": True}}),
            self.params(name=_REPLY, arguments={"request": self.fixture["request"], "provider": "UNTRUSTED"}),
        ):
            with self.subTest(raw=raw):
                reply = await self.tools.handle("tools/call", raw)
                self.assertTrue(reply["isError"])
                self.assertNotIn("UNTRUSTED", str(reply))
        self.assertEqual(self.calls, [])

    async def test_rejects_invalid_json_and_oversized_inputs(self):
        for raw in (
            b'{"name":"first","name":"second"}',
            b'{"_meta":{"io.modelcontextprotocol/clientCapabilities":{"bad":NaN}}}',
            b'{"x":' + b'[' * 2400 + b']' * 2400 + b'}',
            b" " * 65537,
        ):
            with self.assertRaises(MCPProtocolError):
                await self.tools.handle("tools/call", raw)
        self.assertEqual(self.calls, [])

    async def test_invalid_output_runtime_errors_and_oversize_are_sanitized(self):
        bounded = self.adapter(budget=Budget(max_response_bytes=128))
        for tools, result in (
            (self.tools, Failure.POLICY_BLOCKED),
            (self.tools, {"secret": "PRIVATE"}),
            (self.tools, {**self.fixture["result"], "conversation_id": "PRIVATE"}),
            (self.tools, {**self.fixture["result"], "status": "error", "facts": ["PRIVATE"]}),
            (bounded, {**self.fixture["result"], "facts": ["PRIVATE" * 200]}),
        ):
            self.result = result
            reply = await tools.handle("tools/call", self.call())
            self.assertTrue(reply["isError"])
            self.assertNotIn("PRIVATE", str(reply))
            self.assertNotIn("structuredContent", reply)

    async def test_callback_exception_and_timeout_are_sanitized_and_cancellation_propagates(self):
        async def broken(*_):
            raise RuntimeError("PRIVATE")
        async def cancelled(*_):
            raise asyncio.CancelledError()
        async def unresponsive(*_):
            await asyncio.Future()
        denied = await self.adapter(broken).handle("tools/call", self.call())
        self.assertTrue(denied["isError"])
        self.assertNotIn("PRIVATE", str(denied))
        with self.assertRaises(asyncio.CancelledError):
            await self.adapter(cancelled).handle("tools/call", self.call())
        timeout = await self.adapter(
            unresponsive, budget=Budget(timeout_seconds=0.01)
        ).handle("tools/call", self.call())
        self.assertTrue(timeout["isError"])
