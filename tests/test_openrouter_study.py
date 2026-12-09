import json
import tempfile
import unittest
from decimal import Decimal
from pathlib import Path
from unittest.mock import AsyncMock, patch

from evaluations.benchmark_protocol import load_frozen_benchmark
from evaluations.benchmark_calibration import prepare_calibration
from evaluations.benchmark_review import prepare_review
from evaluations.openrouter_study import SpendLedger, _capture, _key_limit, study_plan


class OpenRouterStudyTests(unittest.TestCase):
    def test_plan_counts_single_primary_and_one_reversed_decision_per_case(self):
        plan = study_plan(load_frozen_benchmark(), "holdout")
        self.assertEqual(plan["cases"], 8)
        self.assertEqual(plan["max_attempts"], {"generation": 32, "decision": 16})
        self.assertEqual(Decimal(plan["estimated_ceiling_usd"]), Decimal("0.137920512"))
        self.assertEqual(len(plan["digest"]), 64)

    def test_plan_changes_if_an_execution_schema_changes(self):
        benchmark = load_frozen_benchmark()
        agreed = study_plan(benchmark, "dev")
        read = Path.read_bytes

        def changed(path):
            data = read(path)
            return data + b"\n" if path.name == "result.schema.json" else data

        with patch.object(Path, "read_bytes", changed):
            self.assertNotEqual(study_plan(benchmark, "dev")["digest"], agreed["digest"])

    def test_key_needs_a_nonresetting_finite_ceiling_inside_approval(self):
        expected = {"limit": Decimal("0.15"), "limit_remaining": Decimal("0.15"), "limit_reset": None,
                    "is_free_tier": False, "is_management_key": False, "include_byok_in_limit": True}
        for modification in ({"limit": None}, {"limit": 10}, {"limit_remaining": 0}, {"limit_reset": "daily"},
                             {"include_byok_in_limit": False}):
            with self.subTest(modification=modification), self.assertRaises(ValueError):
                _key_limit(expected | modification, estimate=Decimal("0.1379"), approval=Decimal("0.16"))
        self.assertEqual(_key_limit(expected, estimate=Decimal("0.1379"), approval=Decimal("0.16")), Decimal("0.15"))

    def test_unconfirmed_or_excessive_charge_disables_follow_up(self):
        ledger = SpendLedger(Decimal("0.02"), {"generation": 3, "decision": 2})
        ledger.begin("decision")
        self.assertFalse(ledger.available())
        self.assertIsNone(ledger.report()["confirmed_total_usd"])
        with self.assertRaises(ValueError):
            ledger.begin("generation")
        ledger.finish("decision", Decimal("0.00001"), model="decision-v1", input_tokens=250, output_tokens=50)
        self.assertTrue(ledger.available())
        ledger.begin("generation")
        ledger.finish("generation", Decimal("0.009"), model="generation-v1", input_tokens=200, output_tokens=100)
        self.assertFalse(ledger.available())
        self.assertEqual(ledger.report()["confirmed_total_usd"], "0.00901")


class BudgetedCaptureTests(unittest.IsolatedAsyncioTestCase):
    async def test_collects_exact_review_files_and_reconciles_both_slots(self):
        async def transport(_key, body, *, path="/api/v1/chat/completions"):
            wire = json.loads(body)
            if path == "/api/alpha/decisions":
                self.assertEqual(wire["provider"]["only"], ["typesafe/zdr"])
                criteria = wire["questions"]["assessment"]["criteria"]
                winner = next(index for index, label in criteria.items() if label == "respond")
                return json.dumps({"model": "typesafe/jev-1.14", "provider": "TypeSafe", "answers": {"assessment": {
                    "type": "choice", "choice": winner,
                    "probabilities": {index: 0.8 if index == winner else 0.2 for index in criteria}, "confidence": .8,
                }}, "usage": {"input_tokens": 250, "output_tokens": 50, "cost": 0.0000105, "is_byok": False}}).encode()
            self.assertEqual(wire["provider"]["only"], ["openai"])
            candidates = [{"intent": "intent", "strategy": strategy, "style": "brief", "text": strategy,
                           "tradeoff": "tradeoff", "evidence_refs": ["message-1"]}
                          for strategy in ("acknowledge", "clarify")]
            content = {"status": "ok", "candidates": candidates, "facts": [], "hypotheses": [], "limitations": []}
            return json.dumps({"model": "openai/gpt-5.4-mini", "provider": "OpenAI", "choices": [
                {"finish_reason": "stop", "message": {"content": json.dumps(content)}},
            ], "usage": {"prompt_tokens": 200, "completion_tokens": 100, "cost": 0.0006, "is_byok": False}}).encode()

        benchmark = load_frozen_benchmark()
        plan = study_plan(benchmark, "dev")
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            with patch("evaluations.openrouter_study._post", new_callable=AsyncMock) as post:
                post.side_effect = transport
                report = await _capture(benchmark, plan, "sk-or-synthetic", SpendLedger(Decimal("0.04"), plan["max_attempts"]), output)
            self.assertEqual(report["attempts"], {"generation": 8, "decision": 4})
            self.assertEqual(Decimal(report["confirmed_total_usd"]), Decimal("0.004842"))
            self.assertEqual(len(report["receipts"]), 12)
            self.assertEqual({row["served_model"] for row in report["receipts"]}, {"openai/gpt-5.4-mini", "typesafe/jev-1.14"})
            self.assertFalse(report["release_evidence"])
            self.assertEqual(post.await_count, 12)
            seed = "a" * 64
            prepare_review(benchmark, (output / "responses.json").read_bytes(), seed=seed,
                           verified_artifact_digest=report["response_artifact_digest"])
            prepare_calibration(benchmark, (output / "decisions.json").read_bytes(), seed=seed,
                                verified_artifact_digest=report["decision_artifact_digest"])
