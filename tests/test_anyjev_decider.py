import json
import unittest
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from hashlib import sha256
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

from services.runtime.anyjev_decider import ANYJEV_DECIDER_CAPABILITIES, execute_anyjev_decider_batch
from services.runtime.decision_gateway import DecisionLease, DecisionOperation
from services.runtime.harness import Authority, Budget
from starter.contracts import validate_payload
from starter.guards import ContextBinding


NOW = datetime(2026, 12, 9, tzinfo=timezone.utc)
PIN = ANYJEV_DECIDER_CAPABILITIES.pin
STATE = "SYNTHETIC: Fictitious reply exercise"
QUESTIONS = {
    "route": {"kind": "choice", "question": "Which fits?", "options": ["clarify", "confirm"]},
    "grounding": {"kind": "score", "question": "Is evidence sufficient?", "levels": ["low", "high"]},
    "has_time": {"kind": "noul", "question": "Is the time explicit?"},
}
ANSWERS = {
    "route": {"kind": "choice", "level": "L0", "answer": "confirm", "confidence": 0.75,
              "distribution": {"confirm": 0.75, "clarify": 0.25}},
    "grounding": {"kind": "score", "level": "L0", "answer": 0.75, "value": 0.75,
                  "confidence": 0.75, "distribution": {"high": 0.75, "low": 0.25}},
    "has_time": {"kind": "noul", "level": "L0", "answer": False, "confidence": 0.75, "probability": 0.25},
}


class AnyJevDeciderTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.authority = Authority(
            "owner", ContextBinding("chat", "session", 1, 0, False), "synthetic",
            NOW + timedelta(seconds=15), frozenset({PIN.provider_id}), False, False,
        )
        self.factory = Mock()
        self.fixture = AsyncMock()
        self.respond()

    def respond(self, questions=ANSWERS, level="L0"):
        self.fixture.return_value = SimpleNamespace(to_dict=lambda: {"level": level, "questions": questions})

    async def execute(self, *, request=None, mutate=None, budget=Budget()):
        request = request if request is not None else {"kind": "batch", "state": STATE, "questions": QUESTIONS}
        raw = json.dumps(request).encode()
        self.lease = DecisionLease(self.authority, PIN, sha256(raw).hexdigest(), budget, synthetic_approved=True)
        if mutate:
            self.lease = mutate(self.lease)
        result = await execute_anyjev_decider_batch(
            raw, owner_id="owner", authorized_lease=lambda: self.lease,
            question_factory=self.factory, decide=self.fixture, clock=lambda: NOW,
        )
        validate_payload("batch-decision-result.schema.json", result)
        return result

    async def test_pinned_decider_invokes_exact_upstream_factories_and_preserves_request_order(self):
        self.assertEqual(ANYJEV_DECIDER_CAPABILITIES.operations, frozenset({DecisionOperation.BATCH}))
        self.assertFalse(PIN.is_cloud)
        self.assertIn("1ffa57b5287572cd173e1dc83d8a8f2e8dedca00", PIN.endpoint)
        self.respond(dict(reversed(list(ANSWERS.items()))))
        result = await self.execute()
        self.factory.choice.assert_called_once_with("Which fits?", ["clarify", "confirm"], name="route")
        self.factory.score.assert_called_once_with("Is evidence sufficient?", levels=["low", "high"], name="grounding")
        self.factory.noul.assert_called_once_with("Is the time explicit?", name="has_time")
        self.fixture.assert_awaited_once_with(
            STATE, [self.factory.choice.return_value, self.factory.score.return_value, self.factory.noul.return_value],
            level="L0", require="L0",
        )
        self.assertEqual(result["status"], "ok")
        self.assertEqual(result["answer"], [
            {"id": "route", "answer": {"kind": "choice", "choice": "confirm",
                                      "distribution": {"clarify": 0.25, "confirm": 0.75}}},
            {"id": "grounding", "answer": {"kind": "score", "score": 0.75, "probabilities": [0.25, 0.75]}},
            {"id": "has_time", "answer": {"kind": "noul", "probability_true": 0.25}},
        ])

    async def test_missing_approval_wrong_pin_and_unsupported_shapes_never_construct_questions(self):
        for mutate in (
            lambda lease: replace(lease, synthetic_approved=False),
            lambda lease: replace(lease, pin=replace(lease.pin, model_revision="synthetic-other")),
            lambda lease: replace(lease, request_sha256="invalid"),
        ):
            self.assertEqual((await self.execute(mutate=mutate))["status"], "blocked")
        for questions in (
            {**QUESTIONS, "has_time": {**QUESTIONS["has_time"], "criteria": {"true": "yes", "false": "no"}}},
            {**QUESTIONS, "grounding": {**QUESTIONS["grounding"], "levels": [str(i) for i in range(11)]}},
        ):
            result = await self.execute(request={"kind": "batch", "state": STATE, "questions": questions})
            self.assertEqual((result["status"], result["limitations"]), ("abstain", ["unsupported_decision"]))
        self.assertEqual((await self.execute(request={"kind": "score"}))["limitations"], ["unsupported_decision"])
        self.assertEqual(self.factory.mock_calls, [])
        self.fixture.assert_not_awaited()

    async def test_inconsistent_missing_uncalibrated_or_tied_result_withholds_whole_batch(self):
        for key, changes in (
            ("route", {"level": "raw"}),
            ("route", {"answer": "SYNTHETIC_PRIVATE_SENTINEL"}),
            ("route", {"confidence": 0.5, "distribution": {"clarify": 0.5, "confirm": 0.5}}),
            ("grounding", {"answer": 0.25, "value": 0.25}),
            ("grounding", {"distribution": {"low": 0.7, "high": 0.8}}),
            ("has_time", {"probability": True}),
            ("has_time", {"answer": True}),
        ):
            with self.subTest(key=key, fields=changes.keys()):
                self.respond({**ANSWERS, key: {**ANSWERS[key], **changes}})
                result = await self.execute()
                self.assertEqual((result["status"], result["answer"]), ("abstain", None))
                self.assertNotIn("SYNTHETIC_PRIVATE_SENTINEL", str(result))
        self.respond({key: ANSWERS[key] for key in ("route", "grounding")})
        self.assertEqual((await self.execute())["limitations"], ["invalid_provider_result"])
        self.respond(level="raw")
        self.assertEqual((await self.execute())["limitations"], ["invalid_provider_result"])

    async def test_response_budget_and_scope_revocation_prevent_publication(self):
        self.assertEqual((await self.execute(budget=Budget(max_response_bytes=128)))["limitations"],
                         ["response_too_large"])

        async def revoke(*args, **kwargs):
            self.lease = None
            return self.fixture.return_value

        self.fixture.side_effect = revoke
        self.assertEqual((await self.execute())["status"], "blocked")
