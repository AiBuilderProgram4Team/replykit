import asyncio
import json
import unittest
from decimal import Decimal
from unittest.mock import AsyncMock

from evaluations.benchmark_protocol import load_frozen_benchmark
from evaluations.benchmark_variants import GenerationPort, run_variant
from evaluations.openrouter_decision import DecisionUsage, openrouter_decision_port
from services.runtime.harness import Budget
from starter.contracts import validate_payload


REQUEST = {
    "kind": "choice",
    "question": "Can the conversation be answered as written?",
    "options": ["respond", "clarify"],
    "state": "Candidate prompt from a frozen synthetic conversation.",
}


def answer(choice: str = "option_02", **changes) -> bytes:
    return json.dumps({
        "id": "fixture-generation",
        "model": "typesafe/jev-1.14-20261014",
        "provider": "TypeSafe",
        "answers": {"assessment": {
            "type": "choice", "choice": choice,
            "probabilities": {"option_02": 0.85, "option_01": 0.15}, "confidence": 0.85,
        }},
        "usage": {"input_tokens": 475, "output_tokens": 74, "cost": 0.00001995, "is_byok": False},
        **changes,
    }).encode()


class OpenRouterDecisionTests(unittest.IsolatedAsyncioTestCase):
    async def test_choice_round_trip_preserves_semantic_order_and_records_safe_usage(self):
        transport = AsyncMock(return_value=answer())
        observed = []
        port = openrouter_decision_port(transport, authorize=lambda: True, record_usage=observed.append)

        result = await port.decide(REQUEST)
        validate_payload("decision-result.schema.json", result)
        self.assertTrue(port.is_cloud)
        self.assertEqual(result["status"], "ok")
        self.assertEqual(result["provider"], port.provider_id)
        self.assertEqual(result["model_revision"], port.model_revision)
        self.assertEqual(result["answer"], "clarify")
        self.assertEqual(list(result["distribution"].items()), [("respond", 0.15), ("clarify", 0.85)])
        self.assertEqual(observed, [DecisionUsage("typesafe/jev-1.14-20261014", 475, 74, Decimal("0.00001995"))])
        transport.assert_awaited_once()
        path, raw = transport.await_args.args
        self.assertEqual(path, "/api/alpha/decisions")
        wire = json.loads(raw)
        self.assertEqual(set(wire), {"model", "state", "questions", "provider"})
        self.assertEqual(wire["model"], "typesafe/jev-1.14")
        self.assertEqual(wire["state"], REQUEST["state"])
        question = wire["questions"]["assessment"]
        self.assertEqual(question["type"], "choice")
        self.assertEqual(question["instructions"], REQUEST["question"])
        self.assertEqual(list(question["criteria"].items()), [("option_01", "respond"), ("option_02", "clarify")])
        self.assertEqual(wire["provider"], {
            "only": ["typesafe/zdr"], "order": ["typesafe/zdr"], "zdr": True,
            "data_collection": "deny", "allow_fallbacks": False,
            "max_price": {"prompt": "0.042", "completion": "0", "request": "0"},
        })

        rotated = await port.decide({**REQUEST, "options": ["clarify", "respond"]})
        self.assertEqual(rotated["answer"], "respond")
        self.assertEqual(list(rotated["distribution"].items()), [("clarify", 0.15), ("respond", 0.85)])

    async def test_approval_and_choice_contract_fail_before_transport(self):
        transport = AsyncMock(return_value=answer())
        port = openrouter_decision_port(transport)
        self.assertEqual((await port.decide(REQUEST))["status"], "blocked")
        port = openrouter_decision_port(transport, authorize=lambda: 1)
        self.assertEqual((await port.decide(REQUEST))["status"], "blocked")
        port = openrouter_decision_port(transport, authorize=lambda: True)
        for payload in (
            {**REQUEST, "kind": "score"},
            {**REQUEST, "state": [{"type": "image_url"}]},
            {**REQUEST, "tools": []},
            {**REQUEST, "options": ["respond", "respond"]},
            {**REQUEST, "options": ["respond", " "]},
            {**REQUEST, "state": "x" * 65_537},
        ):
            self.assertNotEqual((await port.decide(payload))["status"], "ok")
        transport.assert_not_awaited()

    async def test_unexpected_model_provider_choice_and_probabilities_cannot_pass(self):
        invalid = (
            answer(model="typesafe/jev-latest"),
            answer(model="typesafe/jev-1.14-20261015"),
            answer(provider="Other Provider"),
            answer(provider=None),
            answer(choice="not-presented"),
            answer(choice="option_01"),
            answer(annotations=[{"type": "url_citation"}]),
            answer(answers={"assessment": {"type": "choice", "choice": "option_01"}}),
            answer(answers={"assessment": {
                "type": "choice", "choice": "option_01", "probabilities": {"option_01": True, "option_02": 0},
            }}),
            answer(answers={"assessment": {
                "type": "choice", "choice": "option_01", "probabilities": {"option_01": 0.5, "option_02": 0.1},
            }}),
            answer().replace(b'"option_01": 0.15', b'"option_01": 0.15, "option_01": 0.15'),
            answer().replace(b'"cost": 1.995e-05', b'"cost": 1e99999999999999999999999999'),
        )
        for reply in invalid:
            transport = AsyncMock(return_value=reply)
            port = openrouter_decision_port(transport, authorize=lambda: True)
            result = await port.decide(REQUEST)
            validate_payload("decision-result.schema.json", result)
            self.assertEqual(result["status"], "abstain")
            self.assertIsNone(result["answer"])
            self.assertEqual(result["distribution"], {})
            transport.assert_awaited_once()

    async def test_refusal_and_postflight_limits_record_reported_usage(self):
        observed = []
        refusing = answer(answers={"assessment": {"type": "refusal"}})
        overcharged = answer(usage={"input_tokens": 475, "output_tokens": 74, "cost": 0.01})
        transport = AsyncMock(side_effect=[refusing, overcharged, answer(usage={"input_tokens": 475, "output_tokens": True})])
        port = openrouter_decision_port(transport, authorize=lambda: True, record_usage=observed.append)
        self.assertEqual((await port.decide(REQUEST))["limitations"], ["provider_refused"])
        self.assertEqual((await port.decide(REQUEST))["limitations"], ["usage_limit_exceeded"])
        self.assertEqual((await port.decide(REQUEST))["limitations"], ["invalid_provider_usage"])
        self.assertEqual([row.cost_credits for row in observed], [Decimal("0.00001995"), Decimal("0.01")])

    async def test_unavailable_timeout_and_revocation_do_not_retry_or_release_a_decision(self):
        unavailable = AsyncMock(side_effect=OSError("unexpected upstream payload"))
        port = openrouter_decision_port(unavailable, authorize=lambda: True)
        self.assertEqual((await port.decide(REQUEST))["limitations"], ["provider_unavailable"])
        unavailable.assert_awaited_once()

        cancelled = asyncio.Event()

        async def slow(_path, _wire):
            try:
                await asyncio.sleep(1)
            finally:
                cancelled.set()

        port = openrouter_decision_port(slow, authorize=lambda: True, budget=Budget(timeout_seconds=0.02))
        self.assertEqual((await port.decide(REQUEST))["limitations"], ["provider_unavailable"])
        await asyncio.wait_for(cancelled.wait(), timeout=1)

        authorized = True

        async def revoke(_path, _wire):
            nonlocal authorized
            authorized = False
            return answer()

        port = openrouter_decision_port(revoke, authorize=lambda: authorized)
        self.assertEqual((await port.decide(REQUEST))["status"], "blocked")

    async def test_offline_reply_router_uses_choice_with_explicit_cloud_port_approval(self):
        transport = AsyncMock(return_value=answer())
        generator = AsyncMock()
        generation_port = GenerationPort("fixture", "fixture-1", generator)
        decision = openrouter_decision_port(transport, authorize=lambda: True)
        benchmark = load_frozen_benchmark()

        blocked = await run_variant(benchmark, "S01", "D", generation=generation_port, decision=decision)
        self.assertEqual(blocked.limitation, "decision_not_authorized")
        transport.assert_not_awaited()

        result = await run_variant(benchmark, "S01", "D", generation=generation_port, decision=decision,
                                   authorize=lambda provider: provider == decision.provider_id)
        self.assertEqual(result.status, "abstain")
        self.assertEqual(result.limitation, "context_needs_clarification")
        self.assertEqual(result.decision["answer"], "clarify")
        self.assertEqual(result.result["model_revision"], decision.model_revision)
        generator.assert_not_awaited()
        transport.assert_awaited_once()
