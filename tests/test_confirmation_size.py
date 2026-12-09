import json
import subprocess
import sys
import unittest
from decimal import Decimal
from pathlib import Path

from evaluations.confirmation_size import primary_sign_diagnostic


ROOT = Path(__file__).resolve().parents[1]


def run_cli(*arguments):
    return subprocess.run(
        [sys.executable, "-m", "evaluations.confirmation_size", *arguments],
        cwd=ROOT, capture_output=True, text=True, timeout=10, check=False,
    )


class ConfirmationSizeTests(unittest.TestCase):
    def test_primary_sign_test_preserves_small_nonzero_tails(self):
        result = primary_sign_diagnostic(2000, 2000, 2000, 2000)
        one_sided = Decimal(result["one_sided_p"])
        adjusted = Decimal(result["bonferroni_p"])
        self.assertGreater(one_sided, 0)
        self.assertEqual(one_sided.adjusted(), -603)
        self.assertEqual(float(adjusted / one_sided), 3)

    def read_report(self, result, expected_code=0):
        self.assertEqual(result.returncode, expected_code, result.stderr)
        report = json.loads(result.stdout)
        self.assertIs(report["release_evidence"], False)
        return report

    def evaluate(self, n):
        return self.read_report(run_cli("evaluate", "--decisive-cases", str(n), "--decisive-win-rate", "0.65"))

    def test_evaluate_reproduces_frozen_design_examples(self):
        for n, critical, null_tail, power, joint_bound in (
            (8, 8, 0.00390625, 0.03186448128906251, 0.0),
            (101, 62, 0.014044733973889133, 0.8073850397834245, 0.4221551193502733),
        ):
            with self.subTest(decisive_cases=n):
                result = self.evaluate(n)
                self.assertEqual(result["decisive_cases"], n)
                self.assertEqual(result["critical_wins"], critical)
                self.assertAlmostEqual(result["null_tail_at_critical"], null_tail, places=12)
                self.assertAlmostEqual(result["per_contrast_power"], power, places=12)
                self.assertAlmostEqual(result["all_primary_power_lower_bound"], joint_bound, places=12)

    def test_evaluate_detects_when_no_possible_win_count_rejects(self):
        result = self.evaluate(5)
        self.assertEqual(result["decisive_cases"], 5)
        self.assertIsNone(result["critical_wins"])
        self.assertIsNone(result["null_tail_at_critical"])
        self.assertEqual(result["per_contrast_power"], 0)
        self.assertEqual(result["all_primary_power_lower_bound"], 0)

        result = self.read_report(run_cli(
            "evaluate", "--decisive-cases", "3", "--decisive-win-rate", "0.65", "--family-alpha", "0.375",
        ))
        self.assertEqual(result["critical_wins"], 3)
        self.assertEqual(result["null_tail_at_critical"], 0.125)

    def test_plan_distinguishes_individual_power_from_all_primary_power(self):
        for scope, decisive, enrolled, power_key, weakest_n, weakest_power in (
            ("each", 101, 127, "per_contrast_power", 102, 0.7859958928620746),
            ("all", 145, 182, "all_primary_power_lower_bound", 146, 0.7790241689629218),
        ):
            with self.subTest(scope=scope):
                result = self.read_report(run_cli(
                    "plan", "--decisive-win-rate", "0.65", "--target-power", "0.8",
                    "--power-scope", scope, "--nondecisive-rate", "0.20", "--max-decisive-cases", "200",
                ))
                self.assertIs(result["target_met"], True)
                self.assertEqual(result["decisive_cases"], decisive)
                self.assertEqual(result["planned_case_count"], enrolled)
                self.assertGreaterEqual(result[power_key], 0.8)
                self.assertLess(self.evaluate(decisive - 1)[power_key], 0.8)
                window = result["retention_window"]
                self.assertEqual(window["minimum_decisive_cases"], weakest_n)
                self.assertEqual(window["weakest_power_decisive_cases"], weakest_n)
                self.assertAlmostEqual(window["weakest_power"], weakest_power, places=12)
                self.assertIs(window["target_holds"], False)

    def test_bounded_search_does_not_claim_a_plan_when_power_is_too_low(self):
        result = self.read_report(run_cli(
            "plan", "--decisive-win-rate", "0.65", "--target-power", "0.8",
            "--power-scope", "all", "--nondecisive-rate", "0.20", "--max-decisive-cases", "100",
        ), expected_code=1)
        self.assertIs(result["target_met"], False)
        self.assertIsNone(result["planned_case_count"])
        self.assertIsNone(result["retention_window"])

    def test_checks_a_proposed_enrollment_and_preserves_exact_assumptions(self):
        result = self.read_report(run_cli(
            "plan", "--decisive-win-rate", "0.65", "--target-power", "0.8", "--power-scope", "all",
            "--nondecisive-rate", "0.20", "--check-enrolled-cases", "189",
        ))
        self.assertEqual(result["nondecisive_rate"], "0.20")
        self.assertEqual(result["target_power"], "0.8")
        window = result["checked_retention_window"]
        self.assertEqual(window["minimum_decisive_cases"], 152)
        self.assertEqual(window["maximum_decisive_cases"], 189)
        self.assertEqual(window["weakest_power_decisive_cases"], 153)
        self.assertAlmostEqual(window["weakest_power"], 0.8024611637086358, places=12)
        self.assertIs(window["target_holds"], True)

        inadequate = self.read_report(run_cli(
            "plan", "--decisive-win-rate", "0.65", "--target-power", "0.8", "--power-scope", "all",
            "--nondecisive-rate", "0.20", "--check-enrolled-cases", "182",
        ), expected_code=1)
        self.assertIs(inadequate["target_met"], True)
        self.assertIs(inadequate["checked_retention_window"]["target_holds"], False)

    def test_rejects_invalid_assumptions(self):
        for arguments in (
            ("evaluate", "--decisive-cases", "8", "--decisive-win-rate", "NaN"),
            ("evaluate", "--decisive-cases", "8", "--decisive-win-rate", "0.5"),
            ("evaluate", "--decisive-cases", "0", "--decisive-win-rate", "0.65"),
            ("evaluate", "--decisive-cases", "8", "--decisive-win-rate", "0.65", "--family-alpha", "0"),
            ("plan", "--decisive-win-rate", "0.65", "--target-power", "0.8", "--power-scope", "each",
             "--nondecisive-rate", "1"),
        ):
            with self.subTest(arguments=arguments):
                result = run_cli(*arguments)
                self.assertEqual(result.returncode, 2, result.stderr)
                self.assertEqual(result.stdout, "")
