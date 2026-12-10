import asyncio
import json
import unittest
from copy import deepcopy
from dataclasses import replace
from datetime import timedelta

from services.runtime.communication_intelligence import (
    API_VERSION, EXTERNAL_TOOL_TASKS, ExternalFailure, execute_external,
)
from services.runtime.external_agent_permissions import (
    ExternalAgentGrant, ExternalAgentIdentity, ExternalTool, fingerprint_context,
)
from services.runtime.harness import Authority, Budget, Failure, Provider, execute
from starter.guards import ContextBinding
from test_runtime import FIXTURE, NOW, OUTPUT_FIELDS, OWNER, wire


class CommunicationIntelligenceTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        exchange = json.loads(FIXTURE.read_text(encoding="utf-8"))
        self.request = exchange["request"]
        self.output = {field: exchange["result"][field] for field in OUTPUT_FIELDS}
        self.binding = ContextBinding("synthetic-conversation-1", "synthetic-session-1", 4, 2, False)
        self.scope = Authority(OWNER, self.binding, "synthetic-consent-1", NOW + timedelta(minutes=1),
                               frozenset({"synthetic"}), False, False)
        self.calls = []
        self.provider = Provider("synthetic", "synthetic-revision-1", self.generate)
        self.identity = ExternalAgentIdentity(OWNER, "synthetic-agent")
        self.contact = "synthetic-contact"
        self.grant = ExternalAgentGrant(
            self.identity, self.contact, self.binding, self.scope.consent_version,
            NOW + timedelta(seconds=15), frozenset({ExternalTool.GENERATE_REPLY}), frozenset({"synthetic"}),
            context_digest=fingerprint_context(self.request["context"]),
        )

    async def generate(self, prompt):
        self.calls.append(prompt)
        return wire(self.output)

    async def invoke(self, *, operation=ExternalTool.GENERATE_REPLY, request=None, **arguments):
        wrapper = {"version": API_VERSION, "operation": operation, "request": request or self.request}
        options = {
            "identity": self.identity, "contact_id": self.contact,
            "grant_reader": lambda: self.grant, "authority_reader": lambda: self.scope,
            "provider": self.provider, "clock": lambda: NOW,
        }
        raw = arguments.pop("raw", None)
        return await execute_external(raw if raw is not None else wire(wrapper), **(options | arguments))

    async def test_reuses_runtime_result_and_earlier_grant_expiry(self):
        self.request["expires_at"] = "2026-01-01T12:20:00Z"
        result = await self.invoke()
        runtime = await execute(
            wire(self.request), owner_id=OWNER, provider=self.provider, clock=lambda: NOW,
            authorized_scope=lambda: replace(self.scope, expires_at=self.grant.expires_at),
        )
        self.assertEqual(result, runtime)
        self.assertEqual(result["expires_at"], "2026-01-01T12:04:30Z")
        self.assertEqual([call.task for call in self.calls], ["reply", "reply"])

    async def test_three_permissions_map_to_the_exact_runtime_actions(self):
        self.grant = replace(self.grant, tools=frozenset(EXTERNAL_TOOL_TASKS))
        for operation, task in EXTERNAL_TOOL_TASKS.items():
            result = await self.invoke(operation=operation, request={**self.request, "task": task})
            self.assertEqual(result["status"], "ok")
        self.assertEqual([call.task for call in self.calls], list(EXTERNAL_TOOL_TASKS.values()))

    async def test_wrong_tool_and_payload_identity_do_not_dispatch(self):
        self.assertEqual(await self.invoke(operation=ExternalTool.UNDERSTAND_CONVERSATION), Failure.INVALID_REQUEST)
        wrapper = {"version": API_VERSION, "operation": "generate_reply", "request": self.request}
        for bad in (wrapper | {"contact_id": self.contact}, wrapper | {"version": "2"}):
            self.assertEqual(await self.invoke(raw=wire(bad)), Failure.INVALID_REQUEST)
        duplicated = b'{"version":"2",' + wire(wrapper)[1:]
        self.assertEqual(await self.invoke(raw=duplicated), Failure.INVALID_REQUEST)
        self.assertEqual(await self.invoke(raw=wire(wrapper), budget=Budget(max_request_bytes=32)), Failure.REQUEST_TOO_LARGE)
        self.assertEqual(self.calls, [])

    async def test_reserved_operations_and_unapproved_scopes_do_not_dispatch(self):
        for operation in (ExternalTool.COMPARE_STRATEGIES, ExternalTool.EVALUATE_OUTCOME,
                          ExternalTool.GET_COMMUNICATION_PREFERENCES):
            self.assertEqual(await self.invoke(operation=operation), ExternalFailure.UNSUPPORTED_OPERATION)
        denied = (
            {"contact_id": "other-contact"}, {"identity": replace(self.identity, agent_id="other-agent")},
            {"provider": replace(self.provider, is_cloud=True)}, {"grant_reader": lambda: None},
            {"clock": lambda: self.grant.expires_at},
        )
        for options in denied:
            self.assertEqual(await self.invoke(**options), Failure.POLICY_BLOCKED)
        self.assertEqual(self.calls, [])

    async def test_reusing_scope_labels_cannot_replace_the_approved_context(self):
        for field in ("draft", "message"):
            altered = deepcopy(self.request)
            if field == "draft":
                altered["context"]["draft"] = "Different synthetic draft"
            else:
                altered["context"]["messages"][0]["text"] = "Different synthetic conversation"
            self.assertEqual(await self.invoke(request=altered), Failure.POLICY_BLOCKED)
        self.assertEqual(self.calls, [])

    async def test_revocation_and_replacement_during_execution_block_delivery(self):
        original = self.grant
        reissued = ExternalAgentGrant(
            original.identity, original.contact_id, original.binding, original.consent_version,
            original.expires_at, original.tools, original.local_providers, context_digest=original.context_digest,
        )
        for next_grant in (None, reissued, replace(original, tools=original.tools | {ExternalTool.EVALUATE_REPLY})):
            self.grant = original

            async def generate(prompt):
                self.grant = next_grant
                return await self.generate(prompt)

            result = await self.invoke(provider=replace(self.provider, generate=generate))
            self.assertEqual(result, Failure.POLICY_BLOCKED)
        self.assertEqual(len(self.calls), 3)

    async def test_cancelling_the_invocation_propagates_to_the_provider(self):
        started = asyncio.Event()
        cancelled = asyncio.Event()

        async def generate(_prompt):
            started.set()
            try:
                await asyncio.Future()
            finally:
                cancelled.set()

        running = asyncio.create_task(self.invoke(provider=replace(self.provider, generate=generate)))
        await asyncio.wait_for(started.wait(), timeout=1)
        running.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await running
        await asyncio.wait_for(cancelled.wait(), timeout=1)
