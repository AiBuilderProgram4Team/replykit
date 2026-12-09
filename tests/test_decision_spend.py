import asyncio
import hashlib
import json
import unittest
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from decimal import Decimal
from unittest.mock import AsyncMock

from services.runtime.anyjev import AnyJevExperiment
from services.runtime.decision_gateway import (
    DecisionAccountBudget, DecisionLease, DecisionSpendGrant, anyjev_choice_route, execute_decision,
)
from services.runtime.harness import Authority
from starter.guards import ContextBinding


NOW = datetime(2026, 12, 9, tzinfo=timezone.utc)
ANSWER = {"answer": "clarify", "index": 1, "probs": {"respond": 0.1, "clarify": 0.9}}


class DecisionSpendTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.transport = AsyncMock(return_value=ANSWER)
        self.route = anyjev_choice_route(AnyJevExperiment("synthetic-tacit-v1", self.transport))
        self.authority = Authority(
            "owner", ContextBinding("contact", "session", 1, 0, False), "opt-in",
            NOW + timedelta(seconds=10), frozenset({self.route.pin.provider_id}), False, False,
        )
        self.account = DecisionAccountBudget("owner", Decimal("0.01"))

    def grant(self, state, maximum=Decimal("0.006"), *, kind="choice"):
        raw = json.dumps({
            "kind": kind, "question": "Respond or clarify?",
            "options": ["respond", "clarify"], "state": state,
        }).encode()
        digest = hashlib.sha256(raw).hexdigest()
        spend = DecisionSpendGrant(self.account, self.route.pin, digest, maximum)
        return raw, DecisionLease(
            self.authority, self.route.pin, digest, synthetic_approved=True, spend=spend,
        )

    async def decide(self, raw, lease):
        return await execute_decision(
            raw, owner_id="owner", authorized_lease=lambda: lease, route=self.route, clock=lambda: NOW,
        )

    async def assert_blocked(self, raw, lease, reason):
        result = await self.decide(raw, lease)
        self.assertEqual((result["status"], result["limitations"]), ("blocked", [reason]))

    async def test_grant_requires_a_maximum_bound_to_the_owner_request_and_pin(self):
        raw, lease = self.grant("synthetic", None)
        await self.assert_blocked(raw, lease, "decision_cost_unbounded")
        raw, lease = self.grant("synthetic")
        spends = (
            replace(lease.spend, account=DecisionAccountBudget("other", Decimal("0.01"))),
            replace(lease.spend, request_sha256="0" * 64),
            replace(lease.spend, pin=replace(self.route.pin, model_revision="different")),
        )
        for spend in spends:
            with self.subTest(spend=spend):
                await self.assert_blocked(raw, replace(lease, spend=spend), "decision_cost_scope_denied")
        self.transport.assert_not_awaited()
        self.assertEqual((await self.decide(raw, replace(lease, spend=None)))["status"], "ok")

    async def test_competing_exact_leases_share_one_account_ceiling(self):
        started, release = asyncio.Event(), asyncio.Event()

        async def held_transport(_path, _request):
            started.set()
            await release.wait()
            return ANSWER

        self.transport.side_effect = held_transport
        first = asyncio.create_task(self.decide(*self.grant("first")))
        try:
            await asyncio.wait_for(started.wait(), timeout=1)
            await self.assert_blocked(*self.grant("second"), "decision_cost_budget_exhausted")
        finally:
            release.set()
            result = await first
        self.assertEqual(result["status"], "ok")
        self.transport.assert_awaited_once()

    async def test_transport_errors_and_cancellation_still_consume_the_bound(self):
        self.transport.side_effect = OSError("synthetic transport failure")
        result = await self.decide(*self.grant("failed", Decimal("0.004")))
        self.assertEqual(result["limitations"], ["provider_unavailable"])
        started = asyncio.Event()

        async def held_transport(_path, _request):
            started.set()
            await asyncio.Future()

        self.transport.side_effect = held_transport
        cancelled = asyncio.create_task(self.decide(*self.grant("cancelled")))
        await asyncio.wait_for(started.wait(), timeout=1)
        cancelled.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await cancelled
        await self.assert_blocked(*self.grant("after"), "decision_cost_budget_exhausted")
        self.assertEqual(self.transport.await_count, 2)

    async def test_replay_and_unsupported_decision_do_not_spend_twice(self):
        raw, lease = self.grant("first", Decimal("0.004"))
        self.assertEqual((await self.decide(raw, lease))["status"], "ok")
        await self.assert_blocked(raw, lease, "decision_budget_exhausted")
        result = await self.decide(*self.grant("unsupported", kind="batch"))
        self.assertEqual(result["limitations"], ["unsupported_decision"])
        self.assertEqual((await self.decide(*self.grant("second")))["status"], "ok")
        await self.assert_blocked(*self.grant("third", Decimal("0.000000000001")), "decision_cost_budget_exhausted")
        self.assertEqual(self.transport.await_count, 2)

    def test_trusted_prices_must_be_finite_nonnegative_decimals(self):
        for invalid in (-1, 0.01, Decimal("NaN"), Decimal("-Infinity"), Decimal("-0.01")):
            with self.subTest(invalid=invalid):
                with self.assertRaises(ValueError):
                    DecisionAccountBudget("owner", invalid)
                with self.assertRaises(ValueError):
                    self.grant("synthetic", invalid)

    def test_trusted_prices_reject_values_outside_supported_monetary_precision(self):
        for amount in (Decimal("1e-13"), Decimal("1e-1000000000"), Decimal("1e+1000000000"),
                       Decimal("0e+1000000000"), Decimal("1000000000.000000000001")):
            with self.subTest(amount=amount):
                with self.assertRaises(ValueError):
                    self.grant("synthetic", amount)
                with self.assertRaises(ValueError):
                    DecisionAccountBudget("owner", amount)

    async def test_fractional_dollars_accumulate_without_rounding(self):
        self.account = DecisionAccountBudget("owner", Decimal("0.000000000003"))
        for state, amount in (("first", Decimal("1e-12")), ("second", Decimal("2e-12"))):
            self.assertEqual((await self.decide(*self.grant(state, amount)))["status"], "ok")
        await self.assert_blocked(*self.grant("third", Decimal("1e-12")), "decision_cost_budget_exhausted")
        self.assertEqual(self.transport.await_count, 2)
