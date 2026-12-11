import asyncio
import hashlib
import json
import unittest
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from unittest.mock import AsyncMock

from evaluations.decision_routes import openrouter_jev_choice_route
from evaluations.openrouter_decision import openrouter_decision_port
from services.runtime.anyjev import AnyJevExperiment
from services.runtime.decision_gateway import (
    DecisionLease,
    DecisionOperation,
    anyjev_choice_route,
    execute_decision,
)
from services.runtime.harness import Authority, Budget
from starter.contracts import validate_payload
from starter.guards import ContextBinding


NOW = datetime(2026, 12, 9, tzinfo=timezone.utc)
REQUEST = {"kind": "choice", "question": "Respond or clarify?",
           "options": ["respond", "clarify"], "state": "SYNTHETIC"}


class DecisionGatewayTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.transport = AsyncMock(return_value={
            "answer": "clarify", "index": 1, "probs": {"respond": 0.1, "clarify": 0.9},
        })
        self.route = anyjev_choice_route(AnyJevExperiment("synthetic-tacit-v1", self.transport))
        self.authority = Authority(
            "owner", ContextBinding("contact", "session", 1, 0, False), "opt-in",
            NOW + timedelta(seconds=10), frozenset({"anyjev-experiment"}), False, False,
        )
        self.lease = self.grant(REQUEST)

    def grant(self, request, budget=Budget()):
        return DecisionLease(
            self.authority, self.route.pin, hashlib.sha256(self.encode(request)).hexdigest(),
            budget, synthetic_approved=True,
        )

    @staticmethod
    def encode(request):
        return json.dumps(request, ensure_ascii=False).encode()

    async def decide(self, request=REQUEST, *, route=None, owner_id="owner", clock=lambda: NOW):
        result = await execute_decision(
            self.encode(request), owner_id=owner_id, authorized_lease=lambda: self.lease,
            route=self.route if route is None else route, clock=clock,
        )
        validate_payload("decision-result.schema.json", result)
        return result

    async def test_discovers_only_verified_choice_and_preserves_option_identity(self):
        self.assertEqual(self.route.operations, frozenset({DecisionOperation.CHOICE}))
        result = await self.decide()
        self.assertEqual((result["status"], result["answer"]), ("ok", "clarify"))
        self.assertEqual(result["distribution"], {"respond": 0.1, "clarify": 0.9})
        self.assertEqual(result["model_revision"], "synthetic-tacit-v1")
        self.transport.assert_awaited_once_with("/v1/decide", REQUEST)
        wrong_order = {**REQUEST, "options": ["clarify", "respond"]}
        self.lease = self.grant(wrong_order)
        result = await self.decide(wrong_order)
        self.assertEqual((result["status"], result["answer"]), ("abstain", None))
        self.assertEqual(result["distribution"], {})

    async def test_unverified_operations_never_dispatch_or_fall_back(self):
        for operation in ("score", "noul", "batch", "structured_evaluation", "yes_no"):
            with self.subTest(operation=operation):
                request = {**REQUEST, "kind": operation}
                self.lease = self.grant(request)
                result = await self.decide(request)
                self.assertEqual((result["status"], result["limitations"]), ("abstain", ["unsupported_decision"]))
        self.transport.assert_not_awaited()

    async def test_one_lease_can_reserve_only_one_concurrent_or_retried_dispatch(self):
        started, release = asyncio.Event(), asyncio.Event()

        async def waits(path, payload):
            started.set()
            await release.wait()
            return {"answer": "clarify", "index": 1, "probs": {"respond": 0.1, "clarify": 0.9}}

        self.transport.side_effect = waits
        first = asyncio.create_task(self.decide())
        await asyncio.wait_for(started.wait(), timeout=1)
        try:
            competing = await asyncio.wait_for(self.decide(), timeout=0.1)
        finally:
            release.set()
            original = await first
        self.assertEqual(original["status"], "ok")
        self.assertEqual((competing["status"], competing["limitations"]), ("blocked", ["decision_budget_exhausted"]))
        self.lease = replace(self.lease)
        self.assertEqual((await self.decide())["limitations"], ["decision_budget_exhausted"])
        self.transport.assert_awaited_once()

    async def test_exact_lease_pins_authorized_input_route_owner_and_privacy(self):
        wrong_revision = replace(self.route, pin=replace(self.route.pin, model_revision="new-model"))
        wrong_endpoint = replace(self.route, pin=replace(self.route.pin, endpoint="/elsewhere"))
        self.assertEqual((await self.decide(route=wrong_revision))["status"], "blocked")
        self.assertEqual((await self.decide(route=wrong_endpoint))["status"], "blocked")
        self.assertEqual((await self.decide({**REQUEST, "state": "different"}))["status"], "blocked")
        self.assertEqual((await self.decide(owner_id="different"))["status"], "blocked")
        self.assertEqual((await self.decide(clock=lambda: NOW + timedelta(seconds=10)))["status"], "blocked")
        cloud_route = replace(self.route, pin=replace(self.route.pin, is_cloud=True))
        self.assertEqual((await self.decide(route=cloud_route))["status"], "blocked")
        self.lease = replace(self.lease, synthetic_approved=False)
        self.assertEqual((await self.decide())["status"], "blocked")
        self.lease = self.grant(REQUEST)
        self.lease = replace(self.lease, authority=replace(self.authority, restricted_data=True))
        self.assertEqual((await self.decide())["status"], "blocked")
        self.transport.assert_not_awaited()

    async def test_revocation_race_and_equal_top_probabilities_abstain(self):
        self.transport.return_value = {
            "answer": "respond", "index": 0, "probs": {"respond": 0.5, "clarify": 0.5},
        }
        result = await self.decide()
        self.assertEqual((result["status"], result["limitations"]), ("abstain", ["decision_ambiguous"]))

        async def revoked_during_dispatch(path, payload):
            self.lease = None
            return {"answer": "clarify", "index": 1, "probs": {"respond": 0.1, "clarify": 0.9}}

        self.lease = self.grant(REQUEST)
        self.transport.side_effect = revoked_during_dispatch
        result = await self.decide()
        self.assertEqual((result["status"], result["answer"], result["distribution"]), ("blocked", None, {}))

    async def test_unavailable_clock_denies_without_reserving_dispatch(self):
        def unavailable():
            raise RuntimeError("SYNTHETIC clock failure")

        result = await self.decide(clock=unavailable)
        self.assertEqual((result["status"], result["limitations"]), ("blocked", ["decision_scope_denied"]))
        self.transport.assert_not_awaited()
        self.assertEqual((await self.decide())["status"], "ok")
        self.transport.assert_awaited_once()

    async def test_clock_failure_after_dispatch_withholds_the_result(self):
        available = True

        def unstable():
            if not available:
                raise RuntimeError("SYNTHETIC clock failure")
            return NOW

        async def loses_clock(_path, _payload):
            nonlocal available
            available = False
            return {"answer": "clarify", "index": 1, "probs": {"respond": 0.1, "clarify": 0.9}}

        self.transport.side_effect = loses_clock
        result = await self.decide(clock=unstable)
        self.assertEqual((result["status"], result["limitations"]), ("blocked", ["decision_scope_denied"]))
        self.assertEqual((result["answer"], result["distribution"]), (None, {}))
        available = True
        self.assertEqual((await self.decide(clock=unstable))["limitations"], ["decision_budget_exhausted"])
        self.transport.assert_awaited_once()

    async def test_request_limit_and_cancelled_transport(self):
        self.lease = self.grant(REQUEST, Budget(max_request_bytes=24))
        self.assertEqual((await self.decide())["limitations"], ["request_too_large"])
        self.transport.assert_not_awaited()
        self.lease = self.grant(REQUEST, Budget(timeout_seconds=0.2))
        started, cancelled = asyncio.Event(), asyncio.Event()

        async def waits(path, payload):
            started.set()
            try:
                await asyncio.Future()
            finally:
                cancelled.set()

        self.transport.side_effect = waits
        task = asyncio.create_task(self.decide())
        await asyncio.wait_for(started.wait(), timeout=1)
        result = await asyncio.wait_for(task, timeout=1)
        self.assertTrue(started.is_set())
        self.assertEqual(result["limitations"], ["decision_timeout"])
        await asyncio.wait_for(cancelled.wait(), timeout=1)
        self.transport.assert_awaited_once()

    async def test_caller_cancellation_releases_transport(self):
        started, cancelled = asyncio.Event(), asyncio.Event()

        async def waits(path, payload):
            started.set()
            try:
                await asyncio.Future()
            finally:
                cancelled.set()

        self.transport.side_effect = waits
        task = asyncio.create_task(self.decide())
        await asyncio.wait_for(started.wait(), timeout=1)
        task.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await task
        await asyncio.wait_for(cancelled.wait(), timeout=1)
        self.transport.assert_awaited_once()

    async def test_published_result_ignores_untrusted_explanation_and_bounds_bytes(self):
        async def fake(_):
            return {"status": "ok", "answer": "respond", "distribution": {"respond": 0.9, "clarify": 0.1},
                    "provider": "anyjev-experiment", "model_revision": "synthetic-tacit-v1",
                    "limitations": ["SYNTHETIC PRIVATE SENTINEL"]}

        route = replace(self.route, _dispatch=fake)
        result = await self.decide(route=route)
        self.assertEqual(result["limitations"], [])
        self.lease = self.grant(REQUEST, Budget(max_response_bytes=190))
        self.assertEqual((await self.decide(route=route))["limitations"], ["response_too_large"])

    async def test_openrouter_jev_requires_cloud_scope_and_retains_explicit_pin(self):
        post = AsyncMock(return_value=json.dumps({
            "model": "typesafe/jev-1.14-20261014", "provider": "TypeSafe",
            "answers": {"assessment": {"type": "choice", "choice": "option_02",
                                       "probabilities": {"option_01": 0.1, "option_02": 0.9}}},
            "usage": {"input_tokens": 475, "output_tokens": 74, "cost": 0.00001995, "is_byok": False},
        }).encode())
        self.route = openrouter_jev_choice_route(openrouter_decision_port(post, authorize=lambda: True))
        self.authority = replace(self.authority, allowed_providers=frozenset({"openrouter-jev"}))
        self.lease = self.grant(REQUEST)
        self.assertEqual((await self.decide())["status"], "blocked")
        post.assert_not_awaited()

        self.authority = replace(self.authority, allow_cloud=True)
        self.lease = self.grant(REQUEST)
        result = await self.decide()
        self.assertEqual((result["status"], result["answer"]), ("ok", "clarify"))
        self.assertEqual((result["provider"], result["model_revision"]), ("openrouter-jev", "typesafe/jev-1.14"))
        post.assert_awaited_once()
        path, wire = post.await_args.args
        settings = json.loads(wire)["provider"]
        self.assertEqual(path, "/api/alpha/decisions")
        self.assertEqual(settings["only"], ["typesafe/zdr"])
        self.assertFalse(settings["allow_fallbacks"])

    async def test_unknown_privacy_classification_and_non_boolean_cloud_grants_deny_dispatch(self):
        cloud_route = replace(self.route, pin=replace(self.route.pin, is_cloud=True))
        for flags in ({"allow_cloud": "true"}, {"allow_cloud": True, "restricted_data": None}):
            with self.subTest(flags=flags):
                self.lease = replace(
                    self.lease, pin=cloud_route.pin, authority=replace(self.authority, **flags),
                )
                self.assertEqual((await self.decide(route=cloud_route))["status"], "blocked")
        self.transport.assert_not_awaited()

    def test_incompatible_openrouter_ports_cannot_advertise_pinned_jev(self):
        port = openrouter_decision_port(AsyncMock(), authorize=lambda: True)
        for changed in (replace(port, model_revision="new-model"), replace(port, is_cloud=False)):
            with self.subTest(changed=changed), self.assertRaises(ValueError):
                openrouter_jev_choice_route(changed)
