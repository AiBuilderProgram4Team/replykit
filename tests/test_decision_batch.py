import hashlib
import json
import unittest
from datetime import datetime, timedelta, timezone
from decimal import Decimal
from unittest.mock import AsyncMock

from evaluations.structured_decision import OPENROUTER_JEV_PIN, execute_structured_decision
from services.runtime.decision_gateway import DecisionAccountBudget, DecisionLease, DecisionSpendGrant
from services.runtime.harness import Authority
from starter.contracts import validate_payload
from starter.guards import ContextBinding


NOW = datetime(2026, 12, 9, tzinfo=timezone.utc)
PIN = OPENROUTER_JEV_PIN
QUESTIONS = {
    "strategy": {"kind": "choice", "question": "What should the speaker do?", "options": ["Reply", "Clarify"]},
    "grounding": {"kind": "score", "question": "How complete is the context?", "levels": ["Low", "High"]},
    "timing": {"kind": "noul", "question": "Is the meeting time explicit?"},
}
BATCH = {"kind": "batch", "state": "SYNTHETIC", "questions": QUESTIONS}
ANSWERS = {
    "timing": {"type": "noul", "noul": 0.25},
    "grounding": {"type": "score", "score": 0.7, "probabilities": {"1": 0.7, "0": 0.3}},
    "strategy": {"type": "choice", "choice": "option_02", "probabilities": {"option_02": 0.8, "option_01": 0.2}},
}
USAGE = {"input_tokens": 475, "output_tokens": 74, "cost": 0.00001995, "is_byok": False}


class DecisionBatchTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.transport = AsyncMock()
        self.authority = Authority(
            "owner", ContextBinding("contact", "session", 1, 0, False), "opt-in",
            NOW + timedelta(seconds=10), frozenset({PIN.provider_id}), True, False,
        )
        self.account = DecisionAccountBudget("owner", Decimal("0.00005"))

    def grant(self, raw, maximum=Decimal("0.000022"), *, metered=True):
        digest = hashlib.sha256(raw).hexdigest()
        spend = DecisionSpendGrant(self.account, PIN, digest, maximum) if metered else None
        return DecisionLease(self.authority, PIN, digest, synthetic_approved=True, spend=spend)

    async def decide(self, request=BATCH, *, lease=None, **limits):
        raw = request if isinstance(request, bytes) else json.dumps(request).encode()
        approved = self.grant(raw) if lease is None else lease
        return await execute_structured_decision(
            raw, owner_id="owner", authorized_lease=lambda: approved, transport=self.transport,
            clock=lambda: NOW, **limits,
        )

    @staticmethod
    def provider(**changes):
        return json.dumps({
            "model": PIN.model_revision, "provider": "TypeSafe", "answers": ANSWERS, "usage": USAGE, **changes,
        }).encode()

    async def test_mixed_same_state_batch_submits_once_and_preserves_question_identity(self):
        self.transport.return_value = self.provider()
        result = await self.decide()
        self.assertEqual(result["status"], "ok")
        self.assertEqual(result["model_revision"], PIN.model_revision)
        self.assertEqual(result["answer"], [
            {"id": "strategy", "answer": {"kind": "choice", "choice": "Clarify",
                                          "distribution": {"Reply": 0.2, "Clarify": 0.8}}},
            {"id": "grounding", "answer": {"kind": "score", "score": 0.7, "probabilities": [0.3, 0.7]}},
            {"id": "timing", "answer": {"kind": "noul", "probability_true": 0.25}},
        ])
        validate_payload("batch-decision-result.schema.json", result)
        self.transport.assert_awaited_once()
        path, wire = self.transport.await_args.args
        payload = json.loads(wire)
        self.assertEqual(path, "/api/alpha/decisions")
        self.assertEqual(payload["state"], BATCH["state"])
        self.assertEqual(payload["model"], PIN.model_revision)
        self.assertEqual(payload["questions"], {
            "strategy": {"type": "choice", "instructions": QUESTIONS["strategy"]["question"],
                         "criteria": {"option_01": "Reply", "option_02": "Clarify"}},
            "grounding": {"type": "score", "instructions": QUESTIONS["grounding"]["question"],
                          "criteria": ["Low", "High"]},
            "timing": {"type": "noul", "instructions": QUESTIONS["timing"]["question"]},
        })
        self.assertEqual(payload["provider"]["only"], ["typesafe/zdr"])
        self.assertTrue(payload["provider"]["zdr"])
        self.assertFalse(payload["provider"]["allow_fallbacks"])
        self.assertEqual(payload["provider"]["data_collection"], "deny")

    async def test_invalid_keys_count_scope_or_type_never_dispatch(self):
        for questions in (
            {},
            {"a": QUESTIONS["timing"]},
            {f"item{i}": QUESTIONS["timing"] for i in range(9)},
            {**QUESTIONS, "unsafe id": QUESTIONS["timing"]},
            {**QUESTIONS, "unsafe\n": QUESTIONS["timing"]},
            {**QUESTIONS, "timing": {**QUESTIONS["timing"], "state": "OTHER"}},
            {**QUESTIONS, "strategy": {**QUESTIONS["strategy"], "options": ["Same", "Same"]}},
            {**QUESTIONS, "timing": {**QUESTIONS["timing"], "kind": "batch", "questions": QUESTIONS}},
        ):
            with self.subTest(questions=questions):
                result = await self.decide({**BATCH, "questions": questions})
                self.assertEqual(result["limitations"], ["invalid_request"])
        duplicate = json.dumps(BATCH).replace('"strategy": {', '"strategy": {}, "strategy": {').encode()
        self.assertEqual((await self.decide(duplicate))["limitations"], ["invalid_request"])
        self.transport.assert_not_awaited()

    async def test_scope_cost_and_replay_are_enforced_before_dispatch(self):
        self.transport.return_value = self.provider()
        first = json.dumps(BATCH).encode()
        lease = self.grant(first)
        self.assertEqual((await self.decide(first, lease=self.grant(first, metered=False)))["limitations"],
                         ["decision_cost_unbounded"])
        self.assertEqual((await self.decide(first, lease=self.grant(first, maximum=None)))["limitations"],
                         ["decision_cost_unbounded"])
        self.assertEqual((await self.decide({**BATCH, "state": "OTHER"}, lease=lease))["status"], "blocked")
        self.transport.assert_not_awaited()
        self.assertEqual((await self.decide(first, lease=lease))["status"], "ok")
        self.assertEqual((await self.decide(first, lease=lease))["limitations"], ["decision_budget_exhausted"])
        self.assertEqual((await self.decide({**BATCH, "state": "SECOND"}))["status"], "ok")
        self.assertEqual((await self.decide({**BATCH, "state": "THIRD"}))["limitations"],
                         ["decision_cost_budget_exhausted"])
        self.assertEqual(self.transport.await_count, 2)

    async def test_bad_question_or_aggregate_usage_abstains_without_partial_results(self):
        for fields, reason in (
            ({"answers": {"timing": ANSWERS["timing"]}}, "invalid_provider_result"),
            ({"answers": {**ANSWERS, "extra": ANSWERS["timing"]}}, "invalid_provider_result"),
            ({"answers": {**ANSWERS, "timing": ANSWERS["grounding"]}}, "invalid_provider_result"),
            ({"answers": {**ANSWERS, "timing": {**ANSWERS["timing"], "noul": 1.1}}}, "invalid_provider_result"),
            ({"answers": {**ANSWERS, "timing": {"type": "refusal"}}}, "provider_refused"),
            ({"answers": {**ANSWERS, "strategy": {**ANSWERS["strategy"],
                                        "probabilities": {"option_02": 0.5, "option_01": 0.5}}}}, "decision_ambiguous"),
            ({"usage": {**USAGE, "is_byok": True}}, "invalid_provider_usage"),
            ({"usage": {**USAGE, "output_tokens": 1025}}, "usage_limit_exceeded"),
            ({"model": "typesafe/jev-1.14"}, "invalid_provider_result"),
        ):
            with self.subTest(fields=fields):
                self.account = DecisionAccountBudget("owner", Decimal("0.01"))
                self.transport.return_value = self.provider(**fields)
                result = await self.decide()
                self.assertEqual((result["status"], result["limitations"], result["answer"]),
                                 ("abstain", [reason], None))
                validate_payload("batch-decision-result.schema.json", result)
        duplicate = self.provider().replace(b'"timing": {', b'"timing": {}, "timing": {')
        self.transport.return_value = duplicate
        self.assertEqual((await self.decide())["limitations"], ["invalid_provider_result"])

    async def test_aggregate_reported_cost_must_fit_the_granted_ceiling(self):
        self.transport.return_value = self.provider()
        raw = json.dumps(BATCH).encode()
        result = await self.decide(raw, lease=self.grant(raw, Decimal("0.00001")))
        self.assertEqual((result["status"], result["answer"], result["limitations"]),
                         ("abstain", None, ["usage_limit_exceeded"]))
        self.transport.assert_awaited_once()

    async def test_zero_spend_cannot_dispatch_a_paid_batch(self):
        self.account = DecisionAccountBudget("owner", Decimal(0))
        self.transport.return_value = self.provider()
        raw = json.dumps(BATCH).encode()

        result = await self.decide(raw, lease=self.grant(raw, Decimal(0)))

        self.assertEqual((result["status"], result["limitations"]),
                         ("blocked", ["decision_cost_budget_exhausted"]))
        self.transport.assert_not_awaited()
