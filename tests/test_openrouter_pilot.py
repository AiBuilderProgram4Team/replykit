import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import AsyncMock, patch

from evaluations.benchmark_protocol import load_frozen_benchmark
from evaluations.openrouter_pilot import plan, run_pilot


def openrouter_response() -> bytes:
    return json.dumps({
        "model": "openai/gpt-5.4-mini", "provider": "OpenAI",
        "usage": {"prompt_tokens": 260, "completion_tokens": 47, "cost": 0.0004075, "is_byok": False},
        "choices": [{"finish_reason": "stop", "message": {"content": json.dumps({
            "status": "ok", "candidates": [], "facts": [], "hypotheses": [], "limitations": [],
        })}}],
    }).encode()


class OpenRouterPilotTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.benchmark = load_frozen_benchmark()

    def test_plan_binds_one_seed_case_per_task_and_contains_no_prompt(self):
        report = plan(self.benchmark)
        self.assertEqual(report["freeze"], self.benchmark.digest)
        self.assertEqual(report["max_attempts"], 3)
        self.assertEqual(report["estimated_ceiling_usd"], "0.012672")
        self.assertEqual({(row["task"], row["split"]) for row in report["cases"]}, {
            ("reply", "dev"), ("understand", "smoke"), ("review", "dev"),
        })
        self.assertTrue(all(set(row) == {"case_id", "split", "task"} for row in report["cases"]))

    async def test_paid_attempt_is_reserved_before_call_and_unknown_spend_stops_batch(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "approval.started"
            with patch("evaluations.openrouter_pilot._post", new_callable=AsyncMock) as post:
                def fail_after_attempt(*_args):
                    self.assertTrue(marker.exists())
                    raise OSError("synthetic transport failure contains no usable usage")

                post.side_effect = fail_after_attempt
                report = await run_pilot(self.benchmark, key="sk-or-synthetic", marker=marker)
                self.assertEqual(post.await_count, 1)
                self.assertEqual(report["attempts"], 1)
                self.assertEqual(report["stop_reason"], "usage_unconfirmed")
                self.assertIsNone(report["total_cost_usd"])
                self.assertNotIn("synthetic transport failure", json.dumps(report))
                with self.assertRaises(ValueError):
                    await run_pilot(self.benchmark, key="sk-or-synthetic", marker=marker)
                self.assertEqual(post.await_count, 1)

    async def test_three_valid_usage_records_are_counted_even_for_abstention(self):
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "approval.started"
            with patch("evaluations.openrouter_pilot._post", new_callable=AsyncMock) as post:
                post.return_value = openrouter_response()
                report = await run_pilot(self.benchmark, key="sk-or-synthetic", marker=marker)
            self.assertEqual(report["attempts"], 3)
            self.assertEqual(report["total_cost_usd"], "0.0012225")
            self.assertEqual(report["usable_outputs"], 0)
            self.assertEqual(post.await_count, 3)
            for call in post.await_args_list:
                _, payload = call.args
                wire = json.loads(payload)
                self.assertEqual(wire["max_tokens"], 256)
                self.assertEqual(wire["provider"]["only"], ["openai"])
                self.assertIs(wire["provider"]["zdr"], True)
                self.assertIs(wire["provider"]["allow_fallbacks"], False)
                self.assertNotIn("variant", wire)
            self.assertFalse(report["release_evidence"])

    async def test_charge_above_estimate_is_recorded_and_stops_follow_up_calls(self):
        response = json.loads(openrouter_response())
        response["usage"]["cost"] = 0.007
        with tempfile.TemporaryDirectory() as directory:
            marker = Path(directory) / "approval.started"
            with patch("evaluations.openrouter_pilot._post", new_callable=AsyncMock) as post:
                post.return_value = json.dumps(response).encode()
                report = await run_pilot(self.benchmark, key="sk-or-synthetic", marker=marker)
            self.assertEqual(post.await_count, 1)
            self.assertEqual(report["stop_reason"], "pricing_above_estimate")
            self.assertEqual(report["total_cost_usd"], "0.007")
