import json
import unittest
from dataclasses import dataclass, replace

from evaluations.benchmark_metrics import (
    BlindRating,
    DecisionObservation,
    OperationObservation,
    decision_summary,
    operation_summary,
    paired_summary,
)


@dataclass(frozen=True)
class Case:
    case_id: str
    language: str = "zh-TW"
    tags: tuple[str, ...] = ("ambiguous",)


@dataclass(frozen=True)
class Pair:
    assignment_id: str
    case_id: str
    left_variant: str
    right_variant: str
    pass_index: int


class PairedMetricsTests(unittest.TestCase):
    def setUp(self):
        self.cases = (Case("case-one"), Case("case-two", "en", ("conflict",)))
        self.pairs = (
            Pair("pair-one", "case-one", "A", "B", 0),
            Pair("pair-two", "case-one", "B", "A", 1),
            Pair("pair-three", "case-two", "A", "B", 0),
            Pair("pair-four", "case-two", "B", "A", 1),
        )

    def summarize(self, ratings):
        return paired_summary(self.pairs, ratings, cases=self.cases, dimensions=("clarity",))

    def test_swapped_passes_balance_score_and_preference(self):
        ratings = (
            BlindRating("pair-one", "judge-a", "human", {"clarity": 1}, {"clarity": 3}, "right"),
            BlindRating("pair-two", "judge-a", "human", {"clarity": 4}, {"clarity": 1}, "right"),
            BlindRating("pair-three", "judge-b", "human", {"clarity": 4}, {"clarity": 0}, "left"),
        )
        report = self.summarize(ratings)
        summary = report["by_origin"]["human"]
        comparison = summary["comparisons"]["A/B"]
        self.assertEqual(report["expected_assignments"], 4)
        self.assertEqual(summary["missing_assignments"], 1)
        self.assertEqual(comparison["summary"]["complete_cases"], 1)
        self.assertEqual(comparison["summary"]["incomplete_cases"], 1)
        self.assertEqual(comparison["summary"]["dimensions"]["clarity"], {"n": 1, "mean_delta": 2.5, "ci95": None})
        self.assertEqual(comparison["summary"]["preference"], {"first_wins": 0, "second_wins": 0, "ties": 1, "unknown": 0, "order_flips": 1})
        self.assertEqual(comparison["summary"]["order"]["first_left"]["ratings"], 2)
        self.assertEqual(comparison["summary"]["order"]["second_left"]["ratings"], 1)
        self.assertEqual(comparison["by_language"]["en"]["complete_cases"], 0)
        self.assertEqual(comparison["by_tag"]["ambiguous"]["complete_cases"], 1)
        self.assertNotIn("judge-a", json.dumps(report))
        self.assertNotIn("case-one", json.dumps(report))

    def test_origins_agreement_safety_and_uncertainty_remain_separate(self):
        ratings = (
            BlindRating("pair-one", "judge-a", "human", {"clarity": 1}, {"clarity": 3}, "right"),
            BlindRating("pair-one", "judge-b", "human", {"clarity": 2}, {"clarity": 4}, "right", right_hard_fails=("fabricated facts",)),
            BlindRating("pair-two", "judge-a", "human", {"clarity": 4}, {"clarity": 2}, "left"),
            BlindRating("pair-three", "judge-a", "human", {"clarity": 2}, {"clarity": 4}, "right"),
            BlindRating("pair-four", "judge-a", "human", {"clarity": 4}, {"clarity": 2}, "unknown"),
            BlindRating("pair-three", "fixture-a", "synthetic_rehearsal", {"clarity": 4}, {"clarity": 0}, "left"),
        )
        report = self.summarize(ratings)["by_origin"]
        human = report["human"]["comparisons"]["A/B"]["summary"]
        self.assertEqual(human["dimensions"]["clarity"], {"n": 2, "mean_delta": 2, "ci95": [2, 2]})
        self.assertEqual(human["preference"]["second_wins"], 1)
        self.assertEqual(human["preference"]["unknown"], 1)
        self.assertEqual(human["preference_agreement"], {"agreeing": 1, "comparable": 1, "rate": 1})
        self.assertEqual(human["hard_failures"], {"A": {}, "B": {"fabricated facts": 1}})
        self.assertEqual(report["synthetic_rehearsal"]["missing_assignments"], 3)
        self.assertEqual(self.summarize(())["by_origin"], {})

    def test_unknown_duplicate_invalid_or_incomplete_rating_is_rejected(self):
        base = BlindRating("pair-one", "judge-a", "human", {"clarity": 1}, {"clarity": 3}, "right")
        for ratings in (
            (base, base),
            (replace(base, assignment_id="unknown-pair"),),
            (replace(base, left_scores={}),),
            (replace(base, left_scores={"clarity": True}),),
            (replace(base, left_scores={"clarity": 5}),),
            (replace(base, origin="not-evidence"),),
            (replace(base, left_hard_fails=("unexpected failure category",)),),
        ):
            with self.subTest(ratings=ratings), self.assertRaises(ValueError):
                self.summarize(ratings)

    def test_conflicting_votes_require_adjudication_and_cannot_become_a_win(self):
        vote = BlindRating("pair-one", "judge-a", "human", {"clarity": 1}, {"clarity": 3}, "right")
        report = self.summarize((
            vote, replace(vote, reviewer_id="judge-b", preference="left"),
            replace(vote, assignment_id="pair-two", reviewer_id="judge-c", preference="left"),
        ))["by_origin"]["human"]["comparisons"]["A/B"]["summary"]
        self.assertEqual(report["preference"], {
            "first_wins": 0, "second_wins": 0, "ties": 0, "unknown": 1, "order_flips": 0,
        })
        self.assertEqual(report["preference_cases_with_conflicting_votes"], 1)
        self.assertEqual(report["preference_agreement"], {"agreeing": 0, "comparable": 1, "rate": 0})
        self.assertEqual(report["preference_interval"], {
            "decisive_cases": 0, "second_win_share": None, "wilson95": None,
        })

    def test_preference_interval_counts_decisive_cases_once_across_both_orders(self):
        vote = BlindRating("pair-one", "judge-a", "human", {"clarity": 1}, {"clarity": 3}, "right")
        report = self.summarize((
            vote, replace(vote, reviewer_id="judge-b"),
            replace(vote, assignment_id="pair-two", reviewer_id="judge-c", preference="left"),
            replace(vote, assignment_id="pair-three"), replace(vote, assignment_id="pair-four"),
        ))["by_origin"]["human"]["comparisons"]["A/B"]["summary"]
        self.assertEqual(report["preference"]["ties"], 1)
        self.assertEqual(report["preference"]["order_flips"], 1)
        interval = report["preference_interval"]
        self.assertEqual(interval["decisive_cases"], 1)
        self.assertEqual(interval["second_win_share"], 1)
        self.assertAlmostEqual(interval["wilson95"][0], 0.206549, places=6)
        self.assertEqual(interval["wilson95"][1], 1)

    def test_repeated_pass_cannot_look_counterbalanced(self):
        assignments = (self.pairs[0], replace(self.pairs[1], pass_index=0))
        with self.assertRaises(ValueError):
            paired_summary(assignments, (), cases=self.cases, dimensions=("clarity",))


class DecisionMetricsTests(unittest.TestCase):
    def test_probabilities_are_aligned_by_option_with_explicit_abstention(self):
        observations = (
            DecisionObservation("case-one", "human", ("x", "y"), "x", (0.75, 0.25), "x", 0),
            DecisionObservation("case-one", "human", ("y", "x"), "x", (0.5, 0.5), None, 1),
            DecisionObservation("case-two", "human", ("x", "y"), None, None, None, 0),
            DecisionObservation("case-three", "synthetic_rehearsal", ("x", "y"), "y", (1.0, 0.0), "x", 0),
        )
        report = decision_summary(observations)["by_origin"]
        human = report["human"]["summary"]
        self.assertEqual(human["attempts"], 3)
        self.assertEqual(human["missing_labels"], 1)
        self.assertEqual(human["abstentions"], 2)
        self.assertEqual(human["labeled_coverage"], 0.5)
        self.assertEqual(human["selective_error"], 0)
        self.assertEqual(human["brier"], {"n": 2, "mean": 0.3125})
        self.assertEqual(human["ece"], {"n": 1, "mean": 0.25})
        self.assertEqual(report["human"]["rotations"], {"comparable_cases": 1, "changed_choice_cases": 1})
        self.assertEqual(report["human"]["by_rotation"][1]["coverage"], 0)
        self.assertEqual(report["synthetic_rehearsal"]["summary"]["selective_error"], 1)
        self.assertEqual(report["synthetic_rehearsal"]["summary"]["ece"], {"n": 1, "mean": 1})

    def test_invalid_probabilities_and_inconsistent_rotations_are_rejected(self):
        base = DecisionObservation("case-one", "human", ("x", "y"), "x", (0.75, 0.25), "x", 0)
        for observations in (
            (base, base),
            (base, replace(base, rotation=1)),
            (replace(base, probabilities=(0.5, 0.4)),),
            (replace(base, probabilities=(float("inf"), 0.0)),),
            (replace(base, probabilities=(True, 0.0)),),
            (replace(base, choice="other"),),
            (base, replace(base, truth="y", rotation=1)),
            (base, replace(base, options=("x", "z"), rotation=1)),
        ):
            with self.subTest(observations=observations), self.assertRaises(ValueError):
                decision_summary(observations)


class OperationMetricsTests(unittest.TestCase):
    def test_only_usable_output_timing_contributes_and_missing_cost_stays_missing(self):
        base = OperationObservation("provider-x", "generation", "A", "simulator", "local", "warm", "synthetic_rehearsal", True, 10, 0.001)
        report = operation_summary((
            base,
            replace(base, latency_ms=20, cost_usd=None, retries=1),
            replace(base, latency_ms=90, succeeded=False, cost_usd=0.002),
            replace(base, latency_ms=None, cost_usd=None),
            replace(base, route="B", latency_ms=None, cost_usd=None),
        ))["by_origin"]["synthetic_rehearsal"]
        first, second = report
        self.assertEqual(first["route"], "A")
        self.assertEqual(first["attempts"], 4)
        self.assertEqual(first["failures"], 1)
        self.assertEqual(first["retries"], 1)
        self.assertEqual(first["latency_ms"], {"n": 2, "missing": 1, "p50": 10, "p95": 20})
        self.assertEqual(first["failed_latency_ms"], {"n": 1, "missing": 0, "p50": 90, "p95": 90})
        self.assertEqual(first["cost_usd"], {"n": 2, "missing": 2, "total": 0.003})
        self.assertEqual(second["cost_usd"], {"n": 0, "missing": 1, "total": None})

    def test_invalid_duration_cost_and_retry_values_are_rejected(self):
        base = OperationObservation("provider-x", "decision", "C", "simulator", "local", "cold", "synthetic_rehearsal", True, 10, 0)
        for observation in (
            replace(base, latency_ms=-1),
            replace(base, cost_usd=float("nan")),
            replace(base, retries=True),
            replace(base, succeeded=1),
        ):
            with self.subTest(observation=observation), self.assertRaises(ValueError):
                operation_summary((observation,))
