import asyncio
import hashlib
import json
import unittest
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from decimal import localcontext
from unittest.mock import AsyncMock

from evaluations.structured_decision import (
    OPENROUTER_JEV_PIN,
    execute_structured_decision,
)
from services.runtime.decision_gateway import DecisionLease
from services.runtime.harness import Authority, Budget
from starter.contracts import validate_payload
from starter.guards import ContextBinding


NOW = datetime(2026, 12, 9, tzinfo=timezone.utc)
PINNED_MODEL = "typesafe/jev-1.14-20261014"
SCORE = {"kind": "score", "question": "How complete is the selected context?",
         "levels": ["Missing", "Partial", "Grounded"], "state": "SYNTHETIC"}
NOUL = {"kind": "noul", "question": "Does the selected context identify the meeting time?",
        "criteria": {"true": "An explicit time appears", "false": "No explicit time appears"},
        "state": "SYNTHETIC"}
SCORE_ANSWER = {"type": "score", "score": 1.6, "probabilities": {"2": 0.7, "0": 0.1, "1": 0.2},
                "legend": {"0": "Missing", "1": "Partial", "2": "Grounded"}, "confidence": 0.75}
USAGE = {"input_tokens": 475, "output_tokens": 74, "cost": 0.00001995, "is_byok": False}


class StructuredDecisionTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.authority = Authority(
            "owner", ContextBinding("contact", "session", 1, 0, False), "opt-in",
            NOW + timedelta(seconds=10), frozenset({"openrouter-jev"}), True, False,
        )
        self.transport = AsyncMock()
        self.lease = self.grant(SCORE)

    @staticmethod
    def encode(value):
        return json.dumps(value).encode()

    def grant(self, request, budget=Budget()):
        return DecisionLease(
            self.authority, OPENROUTER_JEV_PIN, hashlib.sha256(self.encode(request)).hexdigest(),
            budget, synthetic_approved=True,
        )

    def provider(self, answer, **changes):
        return self.encode({"model": PINNED_MODEL, "provider": "TypeSafe",
                            "answers": {"assessment": answer}, "usage": USAGE, **changes})

    async def decide(self, request=SCORE):
        result = await execute_structured_decision(
            self.encode(request), owner_id="owner", authorized_lease=lambda: self.lease,
            transport=self.transport, clock=lambda: NOW,
        )
        validate_payload("structured-decision-result.schema.json", result)
        return result

    async def test_score_pins_wire_and_preserves_ordered_numeric_buckets(self):
        self.transport.return_value = self.provider(SCORE_ANSWER)
        result = await self.decide()
        self.assertEqual(result["status"], "ok")
        self.assertEqual(result["answer"], {"kind": "score", "score": 1.6, "probabilities": [0.1, 0.2, 0.7]})
        self.assertEqual(result["model_revision"], PINNED_MODEL)
        self.transport.assert_awaited_once()
        path, wire = self.transport.await_args.args
        payload = json.loads(wire)
        self.assertEqual(path, "/api/alpha/decisions")
        self.assertEqual(payload["model"], PINNED_MODEL)
        self.assertEqual(payload["questions"], {"assessment": {
            "type": "score", "instructions": SCORE["question"], "criteria": SCORE["levels"],
        }})
        self.assertEqual(payload["provider"]["only"], ["typesafe/zdr"])
        self.assertTrue(payload["provider"]["zdr"])
        self.assertFalse(payload["provider"]["allow_fallbacks"])
        self.assertEqual(payload["provider"]["data_collection"], "deny")

    async def test_noul_preserves_probability_of_the_stated_condition(self):
        self.lease = self.grant(NOUL)
        self.transport.return_value = self.provider({"type": "noul", "noul": 0.21, "confidence": 0.57})
        result = await self.decide(NOUL)
        self.assertEqual(result["answer"], {"kind": "noul", "probability_true": 0.21})
        self.assertEqual(json.loads(self.transport.await_args.args[1])["questions"]["assessment"], {
            "type": "noul", "instructions": NOUL["question"], "criteria": NOUL["criteria"],
        })

        without_criteria = {key: value for key, value in NOUL.items() if key != "criteria"}
        self.lease = self.grant(without_criteria)
        self.assertEqual((await self.decide(without_criteria))["status"], "ok")
        self.assertNotIn("criteria", json.loads(self.transport.await_args.args[1])["questions"]["assessment"])

    async def test_out_of_bounds_probabilities_mismatched_buckets_and_refusal_abstain(self):
        malformed_scores = (
            {**SCORE_ANSWER, "score": -0.1}, {**SCORE_ANSWER, "score": 2.01},
            {**SCORE_ANSWER, "score": True}, {**SCORE_ANSWER, "confidence": True},
            {**SCORE_ANSWER, "score": 0.1},
            {**SCORE_ANSWER, "probabilities": {"0": 0.4, "1": 0.6, "3": 0}},
            {**SCORE_ANSWER, "probabilities": {"0": 0.4, "1": 0.6, "2": 0.1}},
            {**SCORE_ANSWER, "legend": {"0": "Grounded", "1": "Partial", "2": "Missing"}},
            {"type": "noul", "noul": 0.5}, {"type": "refusal"},
        )
        for answer in malformed_scores:
            with self.subTest(answer=answer):
                self.lease = self.grant(SCORE)
                self.transport.return_value = self.provider(answer)
                result = await self.decide()
                self.assertEqual(result["status"], "abstain")
                self.assertIsNone(result["answer"])
        for value in (-0.01, 1.01, True, "0.2"):
            with self.subTest(value=value):
                self.lease = self.grant(NOUL)
                self.transport.return_value = self.provider({"type": "noul", "noul": value})
                self.assertEqual((await self.decide(NOUL))["status"], "abstain")

    async def test_exact_served_revision_and_managed_billing_are_required(self):
        failures = (
            {"model": "typesafe/jev-1.14"},
            {"provider": "Unapproved"},
            {"usage": {**USAGE, "is_byok": True}},
            {"usage": {**USAGE, "is_byok": 0}},
            {"usage": {key: value for key, value in USAGE.items() if key != "is_byok"}},
            {"usage": {**USAGE, "cost": 0.01}},
            {"usage": {**USAGE, "input_tokens": 4097}},
            {"annotations": [{"type": "url_citation", "url": "SYNTHETIC"}]},
        )
        for changes in failures:
            with self.subTest(changes=changes):
                self.lease = self.grant(SCORE)
                self.transport.return_value = self.provider(SCORE_ANSWER, **changes)
                result = await self.decide()
                self.assertEqual(result["status"], "abstain")
                self.assertIsNone(result["answer"])
        self.assertEqual(self.transport.await_count, len(failures))

    async def test_rate_limit_is_independent_of_ambient_decimal_precision(self):
        self.lease = self.grant(NOUL)
        answer = {"type": "noul", "noul": 0.25}
        self.transport.return_value = self.provider(answer, usage={**USAGE, "cost": 0.00002})
        with localcontext() as ambient:
            ambient.prec = 1
            result = await self.decide(NOUL)
        self.assertEqual((result["status"], result["limitations"]), ("abstain", ["usage_limit_exceeded"]))

    async def test_existing_lease_rejects_wrong_scope_missing_approval_and_replays(self):
        self.transport.return_value = self.provider(SCORE_ANSWER)
        self.assertEqual((await self.decide({**SCORE, "state": "different"}))["status"], "blocked")
        self.lease = replace(self.lease, synthetic_approved=False)
        self.assertEqual((await self.decide())["status"], "blocked")
        self.transport.assert_not_awaited()

        self.lease = self.grant(SCORE)
        self.assertEqual((await self.decide())["status"], "ok")
        result = await self.decide()
        self.assertEqual((result["status"], result["limitations"]), ("blocked", ["decision_budget_exhausted"]))
        self.transport.assert_awaited_once()

    async def test_revocation_and_call_cancellation_prevent_publication(self):
        async def revoked(_, __):
            self.lease = None
            return self.provider(SCORE_ANSWER)

        self.transport.side_effect = revoked
        self.assertEqual((await self.decide())["status"], "blocked")
        self.lease = self.grant(SCORE)
        started, cancelled = asyncio.Event(), asyncio.Event()

        async def waits(_, __):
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
        self.assertEqual((await self.decide())["limitations"], ["decision_budget_exhausted"])

    async def test_malformed_contract_and_generated_wire_over_budget_do_not_dispatch(self):
        for request in (
            {**SCORE, "levels": ["Same", "Same"]}, {**SCORE, "levels": ["Only"]},
            {**NOUL, "criteria": {"true": "Only one side"}},
            {**NOUL, "state": [{"type": "image_url", "url": "SYNTHETIC"}]},
            {**SCORE, "tools": [{"name": "SYNTHETIC"}]},
        ):
            with self.subTest(request=request):
                self.lease = self.grant(request)
                self.assertEqual((await self.decide(request))["limitations"], ["invalid_request"])
        self.lease = self.grant(SCORE, Budget(max_request_bytes=len(self.encode(SCORE))))
        self.assertEqual((await self.decide())["limitations"], ["request_too_large"])
        self.transport.assert_not_awaited()
