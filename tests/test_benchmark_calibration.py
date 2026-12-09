import hashlib
import json
import tempfile
import unittest
from pathlib import Path

from evaluations.benchmark_calibration import calibration_report, main, prepare_calibration, render_labels
from evaluations.benchmark_protocol import BenchmarkError, load_frozen_benchmark


SEED = "ba" * 32


def encode(data):
    return json.dumps(data, ensure_ascii=False).encode()


class CalibrationTests(unittest.TestCase):
    def setUp(self):
        self.benchmark = load_frozen_benchmark()
        observed = {
            "status": "ok", "provider": "private-provider", "model_revision": "private-model",
            "answer": "respond", "distribution": {"respond": 0.75, "clarify": 0.25},
            "limitations": ["private model note"],
        }
        self.bundle = {
            "format": 1, "benchmark_digest": self.benchmark.digest, "run_config_digest": "c" * 64,
            "origin": "synthetic_rehearsal",
            "observations": [
                {"case_id": case_id, "rotation": rotation, "options": options,
                 "result": observed if rotation == 0 else None}
                for case_id in ("S03", "S06")
                for rotation, options in enumerate((["respond", "clarify"], ["clarify", "respond"]))
            ],
        }

    def prepare(self):
        return prepare_calibration(self.benchmark, encode(self.bundle), seed=SEED)

    def submission(self, packet, reviewer, pairs):
        return encode({
            "receipt": packet["receipt"], "reviewer_id": reviewer, "labels": [
                {"case_ref": row["case_ref"], "label": label} for row, label in pairs
            ],
        })

    def test_label_packet_preserves_effective_intent_and_is_blind_to_predicted_answers(self):
        packet = self.prepare().packet()
        self.assertEqual(len(packet["cases"]), 2)
        self.assertIn("receipt", packet)
        for item in packet["cases"]:
            self.assertIn(item["intent"], {case.effective_intent for case in self.benchmark.cases if case.task == "understand"})
            self.assertTrue(item["intent"])
        html = render_labels(packet)
        for identifier in ("S03", "S06", "private-provider", "private-model", "private model note",
                           "0.75", "rotation", "synthetic_rehearsal"):
            self.assertNotIn(identifier, encode(packet).decode())
            self.assertNotIn(identifier, html)
        self.assertIn("Content-Security-Policy", html)

    def test_two_rotations_retain_unlabeled_cases_and_abstentions(self):
        prepared = self.prepare()
        packet = prepared.packet()
        first, second = packet["cases"]
        label = self.submission(packet, "reviewer-a", [(first, "respond"), (second, "unknown")])
        report = calibration_report(prepared, [label])
        self.assertEqual(report["labeled_cases"], 1)
        self.assertEqual(report["unlabeled_cases"], 1)
        metrics = report["decision"]["by_origin"]["synthetic_rehearsal"]
        self.assertEqual(metrics["summary"]["attempts"], 4)
        self.assertEqual(metrics["summary"]["missing_labels"], 2)
        self.assertEqual(metrics["summary"]["abstentions"], 2)
        self.assertEqual(metrics["summary"]["labeled_coverage"], 0.5)
        self.assertAlmostEqual(metrics["summary"]["brier"]["mean"], 0.125)
        self.assertEqual(metrics["rotations"], {"changed_choice_cases": 2, "comparable_cases": 2})

    def test_conflict_is_unknown_duplicate_review_is_rejected_and_prepared_views_are_independent(self):
        prepared = self.prepare()
        packet = prepared.packet()
        first = packet["cases"][0]
        first["messages"][0] = ("other", "changed")
        self.assertNotEqual(prepared.packet(), packet)
        alice = self.submission(packet, "reviewer-a", [(first, "respond")])
        bob = self.submission(packet, "reviewer-b", [(first, "clarify")])
        result = calibration_report(prepared, [alice, bob])
        self.assertEqual(result["conflicting_cases"], 1)
        self.assertEqual(result["labeled_cases"], 0)
        with self.assertRaises(BenchmarkError):
            calibration_report(prepared, [alice, alice])

    def test_rejects_missing_reused_misordered_and_unfrozen_observations(self):
        ordered = self.bundle["observations"]
        invalid = (
            ordered[1:],
            [ordered[0], *ordered],
            [ordered[0], ordered[1] | {"options": ordered[0]["options"]}, *ordered[2:]],
            [ordered[0] | {"case_id": "unfrozen"}, *ordered[1:]],
        )
        for observations in invalid:
            self.bundle["observations"] = observations
            with self.assertRaises(BenchmarkError):
                self.prepare()
        holdout = next(case for case in self.benchmark.cases if case.split == "holdout" and case.task == "reply")
        self.bundle["observations"] = [row | {"case_id": holdout.case_id} for row in ordered[:2]]
        with self.assertRaises(BenchmarkError):
            self.prepare()

    def test_scores_probabilities_by_option_across_rotations_and_rejects_mixed_sources(self):
        first, reversed_order = self.bundle["observations"][:2]
        self.bundle["observations"] = [reversed_order, first]
        reversed_order["result"] = {
            **first["result"], "answer": "clarify", "distribution": {"clarify": 0.6, "respond": 0.4},
        }
        prepared = self.prepare()
        packet = prepared.packet()
        labels = self.submission(packet, "reviewer-a", [(packet["cases"][0], "clarify")])
        by_rotation = calibration_report(prepared, [labels])["decision"]["by_origin"]["synthetic_rehearsal"]["by_rotation"]
        self.assertAlmostEqual(by_rotation[0]["brier"]["mean"], 1.125)
        self.assertAlmostEqual(by_rotation[1]["brier"]["mean"], 0.32)
        self.assertEqual(by_rotation[0]["selective_error"], 1.0)
        self.assertEqual(by_rotation[1]["selective_error"], 0.0)
        reversed_order["result"]["model_revision"] = "different-revision"
        with self.assertRaises(BenchmarkError):
            self.prepare()

    def test_measured_ingest_requires_exact_verified_artifact_and_rebinding_is_rejected(self):
        self.bundle["origin"] = "measured"
        data = encode(self.bundle)
        verified = hashlib.sha256(data).hexdigest()
        for raw, digest in ((data, None), (data + b"\n", verified)):
            with self.assertRaises(BenchmarkError):
                prepare_calibration(self.benchmark, raw, seed=SEED, verified_artifact_digest=digest)
        prepared = prepare_calibration(self.benchmark, data, seed=SEED, verified_artifact_digest=verified)
        packet = prepared.packet()
        label = self.submission(packet, "reviewer-a", [(packet["cases"][0], "respond")])
        report = calibration_report(prepared, [label])
        self.assertEqual(set(report["decision"]["by_origin"]), {"human"})
        self.assertEqual(report["decision_artifact_digest"], verified)
        changed_data = data + b"\n"
        changed = prepare_calibration(self.benchmark, changed_data, seed=SEED,
                                      verified_artifact_digest=hashlib.sha256(changed_data).hexdigest())
        with self.assertRaises(BenchmarkError):
            calibration_report(changed, [label])

    def test_cli_outputs_review_html_privately_without_overwriting(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            artifact, seed, page = [root / name for name in ("decision.json", "seed.txt", "form.html")]
            artifact.write_bytes(encode(self.bundle))
            seed.write_text(SEED)
            argv = ["export", str(artifact), str(seed), str(page)]
            self.assertEqual(main(argv), 0)
            self.assertEqual(page.stat().st_mode & 0o777, 0o600)
            with self.assertRaises(SystemExit):
                main(argv)
