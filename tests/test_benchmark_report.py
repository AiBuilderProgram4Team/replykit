import hashlib
import json
import tempfile
import unittest
from contextlib import redirect_stdout
from io import StringIO
from pathlib import Path

from evaluations.benchmark_calibration import prepare_calibration
from evaluations.benchmark_collect import capture_rehearsal
from evaluations.benchmark_protocol import BenchmarkError, load_frozen_benchmark
from evaluations.benchmark_report import build_report, main, rehearsal_operations
from evaluations.benchmark_review import prepare_review


_SEED = "4" * 64


def _json(document):
    return json.dumps(document).encode()


def _digest(raw):
    return hashlib.sha256(raw).hexdigest()


class BenchmarkReportTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.benchmark = load_frozen_benchmark()
        self.capture, _ = await capture_rehearsal(self.benchmark, split="smoke")
        self.operations = rehearsal_operations(self.capture)

    def build(self, *, responses=None, decisions=None, operations=None, **kwargs):
        return build_report(
            self.benchmark, self.capture.responses if responses is None else responses,
            self.capture.calibration if decisions is None else decisions,
            self.operations if operations is None else operations, seed=_SEED, **kwargs,
        )

    async def test_rehearsal_joins_both_review_types_without_claiming_measurement(self):
        review = prepare_review(self.benchmark, self.capture.responses, seed=_SEED)
        packet = review.packet(0)
        pair = next(item for item in packet["assignments"] if item["rateable"])
        rating = {
            "receipt": packet["receipt"], "reviewer_id": "fixture-reviewer", "ratings": [{
                **{key: pair[key] for key in ("assignment_id", "left_response_id", "right_response_id")},
                "left_scores": dict.fromkeys(review.dimensions, 3), "right_scores": dict.fromkeys(review.dimensions, 3),
                "preference": "tie", "left_hard_fails": [], "right_hard_fails": [],
            }],
        }
        calibration = prepare_calibration(self.benchmark, self.capture.calibration, seed=_SEED).packet()
        label = {
            "receipt": calibration["receipt"], "reviewer_id": "fixture-reviewer",
            "labels": [{"case_ref": calibration["cases"][0]["case_ref"], "label": "clarify"}],
        }
        report = self.build(ratings=[_json(rating)], decision_labels=[_json(label)])
        self.assertEqual(report["origin"], "synthetic_rehearsal")
        self.assertFalse(report["release_evidence"])
        self.assertEqual(report["coverage"]["response_slots"], {"expected": 16, "available": 8})
        self.assertEqual(report["coverage"]["decision_slots"], {"expected": 4, "available": 4})
        self.assertEqual(report["coverage"]["pair_assignments"], {"expected": 48, "rateable": 24, "rated": 1})
        self.assertEqual(report["review_coverage"], {
            "by_pass": [
                {"pass_index": 0, "expected": 24, "rateable": 12, "rated": 1, "rated_by_at_least_two": 0},
                {"pass_index": 1, "expected": 24, "rateable": 12, "rated": 0, "rated_by_at_least_two": 0},
            ],
            "pairs_with_same_reviewer_in_both_passes": 0,
        })
        self.assertEqual(report["coverage"]["decision_cases"], {"expected": 2, "labeled": 1})
        self.assertEqual(report["billing"]["confirmed_total_usd"], "0")
        self.assertIn("synthetic_rehearsal", report["operational"]["by_origin"])
        self.assertNotIn("fixture-reviewer", json.dumps(report))
        self.assertNotIn("fixture-generation-v1", json.dumps(report))

    async def test_rejects_swapped_configuration_and_incomplete_operations(self):
        decisions = json.loads(self.capture.calibration)
        decisions["run_config_digest"] = "b" * 64
        with self.assertRaises(BenchmarkError):
            self.build(decisions=_json(decisions))
        operations = json.loads(self.operations)
        operations["operations"].pop()
        with self.assertRaises(BenchmarkError):
            self.build(operations=_json(operations))

    async def test_rejects_measured_artifacts_with_different_case_sets_even_with_verified_digests(self):
        responses = _json(json.loads(self.capture.responses) | {"origin": "measured"})
        decision_document = json.loads(self.capture.calibration)
        decisions = _json(decision_document | {"origin": "measured", "observations": [
            row for row in decision_document["observations"] if row["case_id"] == "S03"
        ]})
        operations = _json(json.loads(self.operations) | {
            "response_artifact_digest": _digest(responses), "decision_artifact_digest": _digest(decisions),
        })
        with self.assertRaises(BenchmarkError):
            self.build(responses=responses, decisions=decisions, operations=operations, verified_digests={
                "responses": _digest(responses), "decisions": _digest(decisions), "operations": _digest(operations),
            })

    async def test_unobserved_elapsed_has_missing_samples_instead_of_zeros(self):
        ledger = json.loads(self.operations)
        for row in ledger["operations"]:
            row["elapsed_ms"] = None
        report = self.build(operations=_json(ledger))
        stages = report["operational"]["by_origin"]["synthetic_rehearsal"]
        self.assertGreater(sum(stage["latency_ms"]["missing"] for stage in stages), 0)
        self.assertTrue(all(stage["latency_ms"]["p95"] is None for stage in stages))

    async def test_latency_counts_abstentions_that_reuse_a_decision(self):
        report = self.build()
        stage_rows = report["operational"]["by_origin"]["synthetic_rehearsal"]
        d_rows = [row for row in stage_rows if row["role"] == "D"]
        self.assertEqual(sum(row["attempts"] for row in d_rows), 2)
        self.assertEqual(sum(row["latency_ms"]["n"] for row in d_rows), 2)
        self.assertEqual(sum(row["failures"] for row in d_rows), 0)
        self.assertEqual(report["port_invocations"], {"generation": 6, "decision": 4})

    async def test_rejects_successful_operations_without_corresponding_dispatch(self):
        ledger = json.loads(self.operations)
        slot = next(row for row in ledger["operations"] if row["case_id"] == "S03" and row["stage"] == "A")
        slot["generation_calls"] = 0
        with self.assertRaises(BenchmarkError):
            self.build(operations=_json(ledger))

    async def test_requires_independent_digests_for_all_measured_files_and_preserves_unknown_usage(self):
        responses = _json(json.loads(self.capture.responses) | {"origin": "measured"})
        decisions = _json(json.loads(self.capture.calibration) | {"origin": "measured"})
        ledger = json.loads(self.operations) | {
            "response_artifact_digest": _digest(responses), "decision_artifact_digest": _digest(decisions),
            "attempts": {"generation": 2},
            "receipts": [{"kind": "generation", "served_model": "opaque-provider-metadata",
                          "input_tokens": 10, "output_tokens": 20, "cost_usd": "0.01250"}],
            "confirmed_total_usd": None, "stop_reason": "usage_unconfirmed",
        }
        operations = _json(ledger)
        trusted = {
            "responses": _digest(responses), "decisions": _digest(decisions), "operations": _digest(operations),
        }
        with self.assertRaises(BenchmarkError):
            self.build(responses=responses, decisions=decisions, operations=operations)
        with self.assertRaises(BenchmarkError):
            self.build(responses=responses, decisions=decisions, operations=operations + b" ",
                       verified_digests=trusted)
        report = self.build(responses=responses, decisions=decisions, operations=operations, verified_digests=trusted)
        self.assertIsNone(report["billing"]["confirmed_total_usd"])
        self.assertEqual(report["billing"]["known_total_usd"], "0.01250")
        self.assertEqual(report["billing"]["by_kind"]["generation"]["unconfirmed_attempts"], 1)
        self.assertEqual(report["billing"]["by_kind"]["generation"]["known_input_tokens"], 10)
        self.assertNotIn("opaque-provider-metadata", json.dumps(report))
        self.assertFalse(report["release_evidence"])

    async def test_cli_reads_existing_private_artifacts(self):
        with tempfile.TemporaryDirectory() as directory:
            output = Path(directory)
            paths = [output / name for name in ("responses.json", "decisions.json", "operations.json", "seed.txt")]
            for path, content in zip(paths, (self.capture.responses, self.capture.calibration,
                                              self.operations, _SEED.encode()), strict=True):
                path.write_bytes(content)
            stdout = StringIO()
            with redirect_stdout(stdout):
                self.assertEqual(main([str(path) for path in paths]), 0)
            self.assertEqual(json.loads(stdout.getvalue())["coverage"]["pair_assignments"]["rated"], 0)
