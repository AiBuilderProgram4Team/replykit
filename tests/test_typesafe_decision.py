import asyncio
import hashlib
import json
import unittest
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from decimal import Decimal, localcontext
from unittest.mock import AsyncMock

from evaluations.typesafe_decision import (
    OPERATIONS, execute_typesafe_choice, execute_typesafe_structured, typesafe_jev_pin,
)
from services.runtime.decision_gateway import DecisionAccountBudget, DecisionLease, DecisionOperation, DecisionSpendGrant
from services.runtime.harness import Authority, Budget
from starter.contracts import validate_payload
from starter.guards import ContextBinding


NOW = datetime(2026, 12, 9, tzinfo=timezone.utc)
REVISION = "jev-1.14.0"
QUESTION = {"kind": "choice", "question": "Which option fits?", "state": "SYNTHETIC",
            "options": ["Reply", "Clarify"]}
ANSWER = {"type": "choice", "choice": "option_02", "confidence": 0.7,
          "probabilities": {"option_01": 0.2, "option_02": 0.8}}
USAGE = {"input_tokens": 120, "output_tokens": 12}
SCORE = {"kind": "score", "question": "Is the context complete?", "state": "SYNTHETIC",
         "levels": ["Missing", "Partial", "Complete"]}
SCORE_ANSWER = {"type": "score", "score": 1.7, "confidence": 0.75,
                "legend": {"0": "Missing", "1": "Partial", "2": "Complete"},
                "probabilities": {"2": 0.8, "0": 0.1, "1": 0.1}}
NOUL = {"kind": "noul", "question": "Is the time confirmed?", "state": "SYNTHETIC",
        "criteria": {"true": "Time is explicit", "false": "No exact time"}}


class TypeSafeDecisionTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.pin = typesafe_jev_pin(REVISION)
        self.transport = AsyncMock(return_value=self.provider())
        self.account = DecisionAccountBudget("owner", Decimal("0.01"))
        self.authority = Authority(
            "owner", ContextBinding("contact", "session", 1, 0, False), "opt-in",
            NOW + timedelta(seconds=10), frozenset({self.pin.provider_id}), True, False,
        )
        self.raw = self.encode(QUESTION)
        self.lease = self.grant(self.raw)

    @staticmethod
    def encode(value):
        return json.dumps(value).encode()

    def provider(self, **changes):
        return self.encode({"model": REVISION, "answers": {"assessment": ANSWER}, "usage": USAGE, **changes})

    def grant(self, raw, *, maximum=Decimal("0.006"), budget=Budget()):
        digest = hashlib.sha256(raw).hexdigest()
        return DecisionLease(
            self.authority, self.pin, digest, budget, synthetic_approved=True,
            spend=DecisionSpendGrant(self.account, self.pin, digest, maximum),
        )

    async def decide(self, raw=None, **limits):
        result = await execute_typesafe_choice(
            self.raw if raw is None else raw, owner_id="owner", authorized_lease=lambda: self.lease,
            model_revision=REVISION, transport=self.transport, clock=lambda: NOW, **limits,
        )
        validate_payload("decision-result.schema.json", result)
        return result

    async def decide_structured(self, raw):
        result = await execute_typesafe_structured(
            raw, owner_id="owner", authorized_lease=lambda: self.lease,
            model_revision=REVISION, transport=self.transport, clock=lambda: NOW,
        )
        validate_payload("structured-decision-result.schema.json", result)
        return result

    async def test_versioned_choice_preserves_options_and_direct_wire_shape(self):
        self.assertEqual(OPERATIONS, {DecisionOperation.CHOICE})
        self.assertTrue(self.pin.is_cloud)
        self.assertEqual(self.pin.provider_id, "typesafe-system-one")
        result = await self.decide()
        self.assertEqual(result, {
            "status": "ok", "answer": "Clarify", "distribution": {"Reply": 0.2, "Clarify": 0.8},
            "provider": self.pin.provider_id, "model_revision": REVISION, "limitations": [],
        })
        self.transport.assert_awaited_once()
        endpoint, wire = self.transport.await_args.args
        self.assertEqual(endpoint, "https://api.typesafe.ai/v1/systemone")
        self.assertEqual(json.loads(wire), {
            "model": REVISION, "state": "SYNTHETIC",
            "questions": {"assessment": {"type": "choice", "instructions": QUESTION["question"],
                                         "criteria": {"option_01": "Reply", "option_02": "Clarify"}}},
        })

    def test_latest_preview_openrouter_names_and_whitespace_cannot_be_pins(self):
        for identifier in ("jev-latest", "jev-preview", "jev-1.14", "typesafe/jev-1.14-20261014", f"{REVISION}\n"):
            with self.subTest(identifier=identifier), self.assertRaises(ValueError):
                typesafe_jev_pin(identifier)
        self.assertEqual(typesafe_jev_pin("jev-1.13.0").model_revision, "jev-1.13.0")

    async def test_provider_scope_revision_digest_and_metered_spend_gate_dispatch(self):
        lease = self.lease
        for denial in (
            replace(lease, pin=replace(self.pin, provider_id="openrouter-jev")),
            replace(lease, pin=replace(self.pin, model_revision="jev-1.13.0")),
            replace(lease, authority=replace(self.authority, allow_cloud=False)),
            replace(lease, authority=replace(self.authority, restricted_data=True)),
            replace(lease, authority=replace(self.authority, allowed_providers=frozenset({"openrouter-jev"}))),
            replace(lease, synthetic_approved=False),
        ):
            with self.subTest(denial=denial):
                self.lease = denial
                self.assertEqual((await self.decide())["status"], "blocked")
        self.lease = replace(lease, spend=None)
        self.assertEqual((await self.decide())["limitations"], ["decision_cost_unbounded"])
        self.lease = self.grant(self.raw, maximum=None)
        self.assertEqual((await self.decide())["limitations"], ["decision_cost_unbounded"])
        self.lease = lease
        changed = self.encode({**QUESTION, "state": "OTHER"})
        self.assertEqual((await self.decide(changed))["status"], "blocked")
        self.transport.assert_not_awaited()
        self.assertEqual((await self.decide())["status"], "ok")
        self.assertEqual((await self.decide())["limitations"], ["decision_budget_exhausted"])
        self.lease = self.grant(changed)
        self.assertEqual((await self.decide(changed))["limitations"], ["decision_cost_budget_exhausted"])
        self.transport.assert_awaited_once()

    async def test_invalid_assets_and_unsupported_operations_do_not_spend(self):
        for request, reason in (
            ({**QUESTION, "kind": "score"}, "unsupported_decision"),
            ({**QUESTION, "kind": "batch"}, "unsupported_decision"),
            ({**QUESTION, "state": {"text": "SYNTHETIC"}}, "invalid_request"),
            ({**QUESTION, "assets": {"image": "SYNTHETIC"}}, "invalid_request"),
            ({**QUESTION, "options": [" ", "Clarify"]}, "invalid_request"),
        ):
            with self.subTest(request=request):
                raw = self.encode(request)
                self.lease = self.grant(raw)
                self.assertEqual((await self.decide(raw))["limitations"], [reason])
        self.lease = self.grant(self.raw, budget=Budget(max_request_bytes=len(self.raw)))
        self.assertEqual((await self.decide())["limitations"], ["request_too_large"])
        self.transport.assert_not_awaited()
        self.lease = self.grant(self.raw)
        self.assertEqual((await self.decide())["status"], "ok")

    async def test_zero_spend_cannot_dispatch_a_paid_choice(self):
        self.account = DecisionAccountBudget("owner", Decimal(0))
        self.lease = self.grant(self.raw, maximum=Decimal(0))

        result = await self.decide()

        self.assertEqual((result["status"], result["limitations"]),
                         ("blocked", ["decision_cost_budget_exhausted"]))
        self.transport.assert_not_awaited()

    async def test_validates_response_model_answer_identity_confidence_and_usage(self):
        for fields, reason in (
            ({"model": "jev-latest"}, "invalid_provider_result"),
            ({"model": "jev-1.13.0"}, "invalid_provider_result"),
            ({"answers": {"other": ANSWER}}, "invalid_provider_result"),
            ({"answers": {"assessment": {**ANSWER, "type": "noul"}}}, "invalid_provider_result"),
            ({"answers": {"assessment": {key: value for key, value in ANSWER.items() if key != "confidence"}}},
             "invalid_provider_result"),
            ({"answers": {"assessment": {**ANSWER, "confidence": True}}}, "invalid_provider_result"),
            ({"answers": {"assessment": {**ANSWER, "choice": "option_01"}}}, "invalid_provider_result"),
            ({"answers": {"assessment": {**ANSWER, "probabilities": {"option_01": 0.5, "option_02": 0.5}}}},
             "decision_ambiguous"),
            ({"usage": {**USAGE, "input_tokens": False}}, "invalid_provider_usage"),
            ({"usage": {**USAGE, "output_tokens": -1}}, "invalid_provider_usage"),
            ({"usage": {**USAGE, "input_tokens": 4097}}, "usage_limit_exceeded"),
            ({"usage": {**USAGE, "cost": 0}}, "invalid_provider_usage"),
        ):
            with self.subTest(fields=fields):
                self.lease = self.grant(self.raw, maximum=Decimal("0.0001"))
                self.transport.return_value = self.provider(**fields)
                result = await self.decide()
                self.assertEqual((result["status"], result["limitations"], result["answer"], result["distribution"]),
                                 ("abstain", [reason], None, {}))
        self.lease = self.grant(self.raw, maximum=Decimal("0.0001"))
        self.transport.return_value = self.provider().replace(b'"confidence": 0.7', b'"confidence": 1.00000000000001')
        self.assertEqual((await self.decide())["limitations"], ["invalid_provider_result"])
        self.lease = self.grant(self.raw, maximum=Decimal("0.0001"))
        self.transport.return_value = self.provider().replace(b'"model":', b'"model": "jev-1.13.0", "model":')
        self.assertEqual((await self.decide())["limitations"], ["invalid_provider_result"])
        self.lease = self.grant(self.raw, budget=Budget(max_response_bytes=40))
        self.assertEqual((await self.decide())["limitations"], ["response_too_large"])

    async def test_revocation_and_cancellation_do_not_release_reserved_spend(self):
        started, cancelled = asyncio.Event(), asyncio.Event()

        async def waits(_endpoint, _wire):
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
        self.lease = self.grant(self.raw)
        self.assertEqual((await self.decide())["limitations"], ["decision_cost_budget_exhausted"])
        self.transport.assert_awaited_once()

        async def revoked(_endpoint, _wire):
            self.lease = None
            return self.provider()

        self.transport.side_effect = revoked
        self.lease = self.grant(self.raw, maximum=Decimal("0.004"))
        self.assertEqual((await self.decide())["limitations"], ["decision_scope_denied"])
        self.assertEqual(self.transport.await_count, 2)

    async def test_structured_score_and_noul_use_the_pinned_direct_wire_and_typed_results(self):
        for request, provider_answer, expected_result, question in (
            (SCORE, SCORE_ANSWER, {"kind": "score", "score": 1.7, "probabilities": [0.1, 0.1, 0.8]},
             {"type": "score", "instructions": SCORE["question"], "criteria": SCORE["levels"]}),
            (NOUL, {"type": "noul", "noul": 0.25}, {"kind": "noul", "probability_true": 0.25},
             {"type": "noul", "instructions": NOUL["question"], "criteria": NOUL["criteria"]}),
        ):
            with self.subTest(kind=request["kind"]):
                raw = self.encode(request)
                self.lease = self.grant(raw, maximum=Decimal("0.004"))
                self.transport.return_value = self.provider(answers={"assessment": provider_answer})
                result = await self.decide_structured(raw)
                self.assertEqual((result["status"], result["answer"], result["model_revision"]),
                                 ("ok", expected_result, REVISION))
                endpoint, wire = self.transport.await_args.args
                self.assertEqual(endpoint, self.pin.endpoint)
                self.assertEqual(json.loads(wire), {
                    "model": REVISION, "state": "SYNTHETIC", "questions": {"assessment": question},
                })
        self.assertEqual(self.transport.await_count, 2)

    async def test_direct_numeric_rejects_wrong_type_missing_fields_and_inconsistent_scores(self):
        for request, answer in (
            (SCORE, {**SCORE_ANSWER, "type": "noul"}),
            (SCORE, {**SCORE_ANSWER, "score": 1}),
            (SCORE, {**SCORE_ANSWER, "legend": {"0": "Complete", "1": "Partial", "2": "Missing"}}),
            (SCORE, {key: value for key, value in SCORE_ANSWER.items() if key != "legend"}),
            (SCORE, {key: value for key, value in SCORE_ANSWER.items() if key != "confidence"}),
            (NOUL, {"type": "noul", "noul": -0.1}),
            (NOUL, {"type": "noul", "noul": 0.6, "confidence": 0.6}),
        ):
            with self.subTest(answer=answer):
                raw = self.encode(request)
                self.lease = self.grant(raw, maximum=Decimal("0.001"))
                self.transport.return_value = self.provider(answers={"assessment": answer})
                result = await self.decide_structured(raw)
                self.assertEqual((result["status"], result["limitations"], result["answer"]),
                                 ("abstain", ["invalid_provider_result"], None))

    async def test_direct_numeric_caps_normalized_response_bytes(self):
        raw = self.encode(NOUL)
        reply = json.dumps({
            "model": REVISION, "answers": {"assessment": {"type": "noul", "noul": 0.25}}, "usage": USAGE,
        }, separators=(",", ":")).encode()
        self.transport.return_value = reply
        self.lease = self.grant(raw, maximum=Decimal("0.004"), budget=Budget(max_response_bytes=len(reply)))
        result = await self.decide_structured(raw)
        self.assertEqual((result["status"], result["limitations"], result["answer"]),
                         ("abstain", ["response_too_large"], None))
        self.transport.assert_awaited_once()

        self.lease = self.grant(raw, maximum=Decimal("0.004"))
        self.assertEqual((await self.decide_structured(raw))["status"], "ok")

    async def test_score_validation_is_independent_of_ambient_decimal_precision(self):
        raw = self.encode(SCORE)
        for score, status in ((1.0, "abstain"), (1.09, "ok"), (1.095, "ok"), (1.0951, "abstain")):
            with self.subTest(score=score):
                self.lease = self.grant(raw, maximum=Decimal("0.002"))
                self.transport.return_value = self.provider(answers={"assessment": {
                    **SCORE_ANSWER, "score": score, "probabilities": {"0": 0.31, "1": 0.29, "2": 0.4},
                }})
                with localcontext() as ambient:
                    ambient.prec = 1
                    result = await self.decide_structured(raw)
                self.assertEqual(result["status"], status)
                if status == "abstain":
                    self.assertEqual(result["limitations"], ["invalid_provider_result"])

    async def test_direct_score_rubric_limit_and_unsupported_batch_do_not_dispatch(self):
        for request in ({**SCORE, "levels": [str(i) for i in range(11)]},
                        {"kind": "batch", "state": "SYNTHETIC", "questions": {}}):
            with self.subTest(request=request):
                raw = self.encode(request)
                self.lease = self.grant(raw)
                self.assertEqual((await self.decide_structured(raw))["limitations"], ["unsupported_decision"])
        self.transport.assert_not_awaited()

    async def test_numeric_and_choice_share_one_budget_and_exact_lease(self):
        raw = self.encode(NOUL)
        granted = self.grant(raw)
        self.lease = replace(granted, spend=None)
        self.assertEqual((await self.decide_structured(raw))["limitations"], ["decision_cost_unbounded"])
        self.lease = self.grant(raw, maximum=Decimal("0"))
        self.assertEqual((await self.decide_structured(raw))["limitations"], ["decision_cost_budget_exhausted"])
        self.lease = granted
        self.assertEqual((await self.decide_structured(self.encode(SCORE)))["limitations"], ["decision_scope_denied"])
        self.transport.assert_not_awaited()
        self.transport.return_value = self.provider(answers={"assessment": {"type": "noul", "noul": 0.25}})
        self.assertEqual((await self.decide_structured(raw))["status"], "ok")
        self.assertEqual((await self.decide_structured(raw))["limitations"], ["decision_budget_exhausted"])
        self.lease = self.grant(self.raw)
        self.assertEqual((await self.decide())["limitations"], ["decision_cost_budget_exhausted"])
        self.transport.assert_awaited_once()
