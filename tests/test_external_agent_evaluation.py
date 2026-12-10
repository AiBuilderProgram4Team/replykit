import io
import itertools
import json
import unittest
from collections import Counter
from contextlib import redirect_stdout
from dataclasses import asdict, replace

from evaluations.benchmark_protocol import BenchmarkError, assign_pairs, load_frozen_benchmark
from evaluations.external_agent_evaluation import main, rehearse


class ExternalAgentEvaluationTests(unittest.TestCase):
    def setUp(self):
        self.benchmark = load_frozen_benchmark()

    def test_opt_in_arms_keep_the_existing_pair_protocol(self):
        case = self.benchmark.cases[:1]
        legacy = assign_pairs(case, seed="test-run", benchmark_digest=self.benchmark.digest)
        self.assertEqual(len(legacy), 12)
        arms = ("native", "prompt", "skills", "core", "standalone")
        pairs = assign_pairs(case, seed="test-run", benchmark_digest=self.benchmark.digest, variants=arms)
        self.assertEqual(
            Counter((pair.left_variant, pair.right_variant) for pair in pairs),
            Counter(itertools.permutations(arms, 2)),
        )
        self.assertTrue(all(
            set(asdict(pair.for_judge())) == {"assignment_id", "case_id", "left_response_id", "right_response_id"}
            for pair in pairs
        ))
        for invalid in (("native",), ("native", "native"), ("native", "uñ"), "abc"):
            with self.subTest(invalid=invalid), self.assertRaises(BenchmarkError):
                assign_pairs(case, seed="test-run", benchmark_digest=self.benchmark.digest, variants=invalid)

    def test_rehearsal_schedules_five_arms_and_paired_ablations(self):
        report = rehearse(self.benchmark)
        self.assertEqual(report, rehearse(self.benchmark))
        self.assertEqual(report["origin"], "synthetic_rehearsal")
        self.assertEqual(report["case_splits"], {"smoke": 4, "dev": 3})
        self.assertEqual(report["comparison"]["case_count"], 7)
        self.assertEqual(report["comparison"]["arm_pair_count"], 10)
        self.assertEqual(report["comparison"]["presentation_count"], 140)
        self.assertEqual(report["comparison"]["pass_counts"], {0: 70, 1: 70})
        self.assertEqual(
            set(report["ablations"]),
            {"relationship_model", "outcome_learning", "decision_engine", "skill_evolution"},
        )
        self.assertTrue(all(
            row["presentation_count"] == 14 and row["pass_counts"] == {0: 7, 1: 7}
            for row in report["ablations"].values()
        ))
        self.assertEqual(report["model_calls"], 0)
        self.assertEqual(report["human_labels"], 0)
        self.assertFalse(report["release_evidence"])
        self.assertFalse(report["privacy_accepted"])
        self.assertEqual(
            set(report["measured"]),
            {"intent_alignment", "context_grounding", "strategy_diversity", "per_contact_personalization",
             "outcome_evaluation_quality", "longitudinal_learning_improvement", "privacy_compliance",
             "latency", "cost", "ux_friction"},
        )
        self.assertTrue(all(value is None for value in report["measured"].values()))
        output = json.dumps(report)
        for case in self.benchmark.cases:
            self.assertNotIn(case.contact_id, output)
            self.assertNotIn(case.scenario_id, output)
            for _, message in case.messages:
                self.assertNotIn(message, output)

    def test_rehearsal_requires_sealed_development_cases(self):
        held_out = tuple(case for case in self.benchmark.cases if case.split == "holdout")
        with self.assertRaisesRegex(BenchmarkError, "development"):
            rehearse(replace(self.benchmark, cases=held_out))

    def test_cli_keeps_measured_study_blocked(self):
        with redirect_stdout(buffer := io.StringIO()):
            status = main(["check-ready"])
        report = json.loads(buffer.getvalue())
        self.assertEqual(status, 1)
        self.assertEqual(report["status"], "blocked")
        self.assertIn("independent_blinded_human_ratings", report["missing"])
        self.assertFalse(report["release_evidence"])


if __name__ == "__main__":
    unittest.main()
