import json
import unittest

from evaluations.benchmark_collect import capture_rehearsal
from evaluations.benchmark_calibration import prepare_calibration
from evaluations.benchmark_protocol import BenchmarkError, load_frozen_benchmark
from evaluations.benchmark_review import prepare_review


class CaptureRehearsalTests(unittest.IsolatedAsyncioTestCase):
    async def test_review_artifacts_bind_real_harness_results_and_keep_outcomes_separate(self):
        benchmark = load_frozen_benchmark()
        capture, summary = await capture_rehearsal(benchmark, split="smoke")
        bundle = json.loads(capture.responses)
        self.assertEqual(bundle["origin"], "synthetic_rehearsal")
        self.assertEqual(len(bundle["responses"]), 16)
        generated = [row for row in bundle["responses"] if row["result"] is not None]
        self.assertEqual(len(generated), 8)
        self.assertEqual({row["case_id"] for row in generated}, {"S03", "S06"})
        self.assertEqual({row["result"]["status"] for row in generated}, {"ok", "abstain"})
        self.assertEqual(summary["external_model_calls"], 0)
        self.assertEqual(summary["fixture_generation_calls"], 6)
        self.assertEqual(summary["fixture_decision_calls"], 4)
        self.assertFalse(summary["release_evidence"])

        review = prepare_review(benchmark, capture.responses, seed="a" * 64)
        calibration = prepare_calibration(benchmark, capture.calibration, seed="a" * 64)
        self.assertEqual(len(calibration.packet()["cases"]), 2)
        first_pass = review.packet(0)["assignments"]
        self.assertEqual(sum(row["rateable"] for row in first_pass), 12)
        self.assertEqual(sum(not row["rateable"] for row in first_pass), 12)
        self.assertTrue(all(row["intent"] for row in first_pass if row["task"] == "understand"))

    async def test_rehearsal_refuses_protected_partition(self):
        with self.assertRaises(BenchmarkError):
            await capture_rehearsal(load_frozen_benchmark(), split="holdout")
