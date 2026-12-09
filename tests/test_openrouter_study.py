import asyncio
import hashlib
import json
import tempfile
import unittest
from contextlib import redirect_stdout
from dataclasses import replace
from decimal import Decimal
from io import StringIO
from pathlib import Path
from unittest.mock import AsyncMock, patch
from uuid import uuid4

from evaluations.benchmark_protocol import BenchmarkError, load_frozen_benchmark
from evaluations.benchmark_calibration import prepare_calibration
from evaluations.benchmark_report import build_report
from evaluations.benchmark_review import prepare_review
from evaluations.openrouter_study import SpendLedger, _capture, _capture_decision_probe, _key_limit, decision_probe_plan, main, study_plan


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

    def test_both_plans_bind_the_shared_reservation_and_analysis_sources(self):
        benchmark = load_frozen_benchmark()
        original = study_plan(benchmark, "dev"), decision_probe_plan(benchmark)
        read = Path.read_bytes

        for name in ("openrouter_pilot.py", "confirmation_size.py"):
            def changed(path):
                content = read(path)
                return content + b"\n" if path.name == name else content

            with self.subTest(name=name), patch.object(Path, "read_bytes", changed):
                revised = study_plan(benchmark, "dev"), decision_probe_plan(benchmark)
            for previous, updated in zip(original, revised, strict=True):
                self.assertNotEqual(previous["digest"], updated["digest"])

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
        with self.assertRaises(ValueError):
            ledger.begin("decision")
        ledger.start_stage("S01", "C")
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

    def test_cli_keeps_unknown_attempt_private_and_does_not_continue_dispatch(self):
        benchmark = load_frozen_benchmark()
        plan = study_plan(benchmark, "dev")
        limit = {"limit": Decimal("0.04"), "limit_remaining": Decimal("0.04"), "limit_reset": None,
                 "is_free_tier": False, "is_management_key": False, "include_byok_in_limit": True}
        module = "evaluations.openrouter_study"
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            output = root / "output"
            argv = ["run", "dev", str(output), "--approval-id", str(uuid4()), "--approved-plan-digest", plan["digest"],
                    "--max-usd", "0.04", "--retention-confirmed", "--skill-preview-approved"]
            stdout = StringIO()
            with (patch(f"{module}._ROOT", root), patch(f"{module}.study_plan", return_value=plan),
                  patch("sys.argv", ["openrouter_study", *argv]),
                  patch(f"{module}.configured_study_key", return_value="sk-or-fixture"),
                  patch(f"{module}._read_key_details", return_value=limit),
                  patch(f"{module}._post", new_callable=AsyncMock, side_effect=ValueError("fixture unavailable")) as post,
                  redirect_stdout(stdout)):
                self.assertEqual(main(), 1)
            self.assertEqual(post.await_count, 1)
            public = json.loads(stdout.getvalue())
            self.assertIsNone(public["confirmed_total_usd"])
            self.assertEqual(public["stop_reason"], "usage_unconfirmed")
            self.assertNotIn("S01", stdout.getvalue())
            self.assertNotIn("unconfirmed_attempt", public)
            self.assertNotIn("receipts", public)

            names = ("responses", "decisions", "operations")
            artifacts = {name: (output / f"{name}.json").read_bytes() for name in names}
        self.assertEqual(json.loads(artifacts["operations"])["unconfirmed_attempt"],
                         {"case_id": "S01", "stage": "A", "kind": "generation"})
        combined = build_report(benchmark, *(artifacts[name] for name in names), seed="4" * 64, verified_digests={
            name: hashlib.sha256(raw).hexdigest() for name, raw in artifacts.items()
        })
        self.assertEqual(combined["billing"]["by_stage_and_task"], [
            {"stage": "A", "task": "reply", "kind": "generation", "attempts": 1, "receipts": 0,
             "unconfirmed_attempts": 1, "known_cost_usd": "0", "confirmed_cost_usd": None},
        ])


class BudgetedCaptureTests(unittest.IsolatedAsyncioTestCase):
    async def test_decision_probe_rejects_modified_frozen_case_before_transport(self):
        benchmark = load_frozen_benchmark()
        plan = decision_probe_plan(benchmark)
        altered = replace(benchmark, cases=tuple(
            replace(case, intent="fixture altered after freeze") if case.case_id == "S01" else case
            for case in benchmark.cases
        ))
        with tempfile.TemporaryDirectory() as directory:
            with patch("evaluations.openrouter_study._post", new_callable=AsyncMock) as post:
                with self.assertRaises(BenchmarkError):
                    await _capture_decision_probe(
                        altered, plan, "sk-or-fixture", SpendLedger(Decimal("0.01"), plan["max_attempts"]), Path(directory),
                    )
            post.assert_not_awaited()

    async def test_missing_decisions_billing_flag_stops_after_first_decision(self):
        async def transport(_key, _body, *, path="/api/v1/chat/completions"):
            if path == "/api/alpha/decisions":
                return json.dumps({"id": "gen-dec-1-unavailable", "model": "typesafe/jev-1.14", "provider": "TypeSafe", "answers": {"assessment": {
                    "type": "choice", "choice": "option_01", "probabilities": {"option_01": 0.8, "option_02": 0.2},
                }}, "usage": {"input_tokens": 250, "output_tokens": 50, "cost": 0.0000105}}).encode()
            content = {"status": "abstain", "candidates": [], "facts": [], "hypotheses": [], "limitations": ["fixture"]}
            return json.dumps({"model": "openai/gpt-5.4-mini", "provider": "OpenAI", "choices": [
                {"finish_reason": "stop", "message": {"content": json.dumps(content)}},
            ], "usage": {"prompt_tokens": 200, "completion_tokens": 100, "cost": 0.0006, "is_byok": False}}).encode()

        benchmark = load_frozen_benchmark()
        plan = study_plan(benchmark, "dev")
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            with (patch("evaluations.openrouter_study._post", new_callable=AsyncMock, side_effect=transport) as post,
                  patch("evaluations.openrouter_study.get_decision_billing", new_callable=AsyncMock,
                        side_effect=ValueError("fixture record unavailable")) as lookup):
                report = await _capture(benchmark, plan, "sk-or-fixture", SpendLedger(Decimal("0.04"), plan["max_attempts"]), output)
            self.assertEqual(post.await_count, 3)
            lookup.assert_awaited_once_with("sk-or-fixture", "gen-dec-1-unavailable")
            self.assertIsNone(report["confirmed_total_usd"])
            self.assertEqual(report["stop_reason"], "usage_unconfirmed")
            self.assertEqual(report["unconfirmed_attempt"], {"kind": "decision", "case_id": "S01", "stage": "C"})
            self.assertEqual({row["kind"] for row in report["receipts"]}, {"generation"})
            self.assertTrue(all(row["result"] is None for row in json.loads((output / "decisions.json").read_bytes())["observations"]))
            names = ("responses", "decisions", "operations")
            artifacts = {name: (output / f"{name}.json").read_bytes() for name in names}

        combined = build_report(benchmark, *(artifacts[name] for name in names), seed="4" * 64, verified_digests={
            name: hashlib.sha256(raw).hexdigest() for name, raw in artifacts.items()
        })
        self.assertEqual(combined["billing"]["known_total_usd"], "0.0012")
        decision_bucket = next(row for row in combined["billing"]["by_stage_and_task"] if row["kind"] == "decision")
        self.assertEqual(decision_bucket["unconfirmed_attempts"], 1)
        self.assertIsNone(decision_bucket["confirmed_cost_usd"])

    async def test_receipt_stays_bound_to_its_task_after_collection_advances(self):
        ledger = SpendLedger(Decimal("0.02"), {"generation": 1, "decision": 1})
        may_begin = asyncio.Event()

        async def late_bookkeeping():
            await may_begin.wait()
            ledger.begin("decision")
            ledger.finish("decision", Decimal("0.00001"), model="decision-v1", input_tokens=250, output_tokens=5)

        ledger.start_stage("S01", "C")
        waiting = asyncio.create_task(late_bookkeeping())
        ledger.start_stage("S01", "D")
        may_begin.set()
        await waiting
        receipt, = ledger.report()["receipts"]
        self.assertEqual((receipt["case_id"], receipt["stage"]), ("S01", "C"))

    async def test_collects_exact_review_files_and_reconciles_both_slots(self):
        missing_flags = []

        async def transport(_key, body, *, path="/api/v1/chat/completions"):
            wire = json.loads(body)
            if path == "/api/alpha/decisions":
                self.assertEqual(wire["provider"]["only"], ["typesafe/zdr"])
                criteria = wire["questions"]["assessment"]["criteria"]
                winner = next(index for index, label in criteria.items() if label == "respond")
                receipt_id = None
                usage = {"input_tokens": 250, "output_tokens": 50, "cost": 0.0000105}
                if winner == "option_01":
                    receipt_id = f"gen-dec-{len(missing_flags) + 1}-fixture"
                    missing_flags.append(receipt_id)
                else:
                    usage["is_byok"] = False
                return json.dumps({"id": receipt_id, "model": "typesafe/jev-1.14", "provider": "TypeSafe", "answers": {"assessment": {
                    "type": "choice", "choice": winner,
                    "probabilities": {index: 0.8 if index == winner else 0.2 for index in criteria}, "confidence": .8,
                }}, "usage": usage}).encode()
            self.assertEqual(wire["provider"]["only"], ["openai"])
            candidates = [{"intent": "intent", "strategy": strategy, "style": "brief", "text": strategy,
                           "tradeoff": "tradeoff", "evidence_refs": ["message-1"]}
                          for strategy in ("acknowledge", "clarify")]
            content = {"status": "ok", "candidates": candidates, "facts": [], "hypotheses": [], "limitations": []}
            return json.dumps({"model": "openai/gpt-5.4-mini", "provider": "OpenAI", "choices": [
                {"finish_reason": "stop", "message": {"content": json.dumps(content)}},
            ], "usage": {"prompt_tokens": 200, "completion_tokens": 100, "cost": 0.0006, "is_byok": False}}).encode()

        async def billing(_key, receipt_id):
            self.assertIn(receipt_id, missing_flags)
            return json.dumps({"data": {
                "id": receipt_id, "model": "typesafe/jev-1.14", "provider_name": "TypeSafe",
                "api_type": "decisions", "total_cost": 0.0000105, "is_byok": False,
            }}).encode()

        benchmark = load_frozen_benchmark()
        plan = study_plan(benchmark, "dev")
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            with (patch("evaluations.openrouter_study._post", new_callable=AsyncMock, side_effect=transport) as post,
                  patch("evaluations.openrouter_study.get_decision_billing", new_callable=AsyncMock,
                        side_effect=billing) as lookup):
                report = await _capture(benchmark, plan, "sk-or-synthetic", SpendLedger(Decimal("0.04"), plan["max_attempts"]), output)
            self.assertEqual(report["attempts"], {"generation": 8, "decision": 4})
            self.assertEqual(Decimal(report["confirmed_total_usd"]), Decimal("0.004842"))
            self.assertEqual(len(report["receipts"]), 12)
            self.assertEqual({row["served_model"] for row in report["receipts"]}, {"openai/gpt-5.4-mini", "typesafe/jev-1.14"})
            self.assertFalse(report["release_evidence"])
            self.assertEqual(post.await_count, 12)
            self.assertEqual(lookup.await_count, 2)
            seed = "a" * 64
            prepare_review(benchmark, (output / "responses.json").read_bytes(), seed=seed,
                           verified_artifact_digest=report["response_artifact_digest"])
            prepare_calibration(benchmark, (output / "decisions.json").read_bytes(), seed=seed,
                                verified_artifact_digest=report["decision_artifact_digest"])
            names = ("responses", "decisions", "operations")
            artifacts = {name: (output / f"{name}.json").read_bytes() for name in names}
            combined = build_report(benchmark, *(artifacts[name] for name in names), seed=seed, verified_digests={
                name: hashlib.sha256(raw).hexdigest() for name, raw in artifacts.items()
            })
            first_study_decision = next(call for call in post.await_args_list if call.kwargs.get("path") == "/api/alpha/decisions")

        probe_plan = decision_probe_plan(benchmark)
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            with (patch("evaluations.openrouter_study._post", new_callable=AsyncMock, side_effect=transport) as probe_post,
                  patch("evaluations.openrouter_study.get_decision_billing", new_callable=AsyncMock, side_effect=billing)):
                probe = await _capture_decision_probe(
                    benchmark, probe_plan, "sk-or-synthetic", SpendLedger(Decimal("0.04"), probe_plan["max_attempts"]), output,
                )
            probe_post.assert_awaited_once()
            self.assertEqual(probe_post.await_args, first_study_decision)
            self.assertTrue(probe["decision_accepted"])
            self.assertFalse(probe["release_evidence"])

        costs = {(row["stage"], row["task"], row["kind"]): Decimal(row["confirmed_cost_usd"])
                 for row in combined["billing"]["by_stage_and_task"]}
        self.assertEqual(costs["C", "reply", "decision"], Decimal("0.0000105"))
        self.assertEqual(costs["decision-reversed", "reply", "decision"], Decimal("0.0000105"))
        self.assertEqual(costs["D", "reply", "generation"], Decimal("0.0006"))
        self.assertNotIn(("D", "reply", "decision"), costs)
        self.assertEqual(sum(costs.values()), Decimal("0.004842"))
        self.assertNotIn("S01", json.dumps(combined))
