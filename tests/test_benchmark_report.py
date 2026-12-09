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
        self.assertIsNone(report["billing"]["by_stage_and_task"])
        self.assertIn("synthetic_rehearsal", report["operational"]["by_origin"])
        self.assertNotIn("fixture-reviewer", json.dumps(report))
        self.assertNotIn("fixture-generation-v1", json.dumps(report))

    async def test_primary_preference_diagnostic_has_no_p_value_without_ratings(self):
        report = self.build()
        self.assertEqual(report["primary_preference_diagnostic"], {
            contrast: {"cases": 4, "eligible_cases": 0, "decisive_cases": 0, "later_arm_wins": 0,
                       "one_sided_p": None, "bonferroni_p": None}
            for contrast in ("B>A", "C>B", "D>C")
        })
        self.assertFalse(report["release_evidence"])

    async def test_primary_preference_diagnostic_counts_independent_decisive_cases_once(self):
        review = prepare_review(self.benchmark, self.capture.responses, seed=_SEED)
        assignments = {
            (item.case_id, "".join(sorted((item.left_variant, item.right_variant))), item.pass_index): item
            for item in review.assignments
        }
        documents = []

        def rate(case, pair, pass_index, winners, reviewers=None):
            assignment = assignments[case, pair, pass_index]
            packet = review.packet(pass_index)
            row = next(row for row in packet["assignments"] if row["assignment_id"] == assignment.assignment_id)
            self.assertTrue(row["rateable"])
            if reviewers is None:
                reviewers = tuple(f"{case}-{pair}-{pass_index}-reviewer-{index}" for index in range(len(winners)))
            for winner, reviewer in zip(winners, reviewers, strict=True):
                preference = winner if winner in {"tie", "unknown"} else (
                    "left" if winner == assignment.left_variant else "right"
                )
                scores = dict.fromkeys(review.dimensions, 3)
                documents.append(_json({"receipt": packet["receipt"], "reviewer_id": reviewer, "ratings": [{
                    **{key: row[key] for key in ("assignment_id", "left_response_id", "right_response_id")},
                    "left_scores": scores, "right_scores": scores, "preference": preference,
                    "left_hard_fails": [], "right_hard_fails": [],
                }]}))

        rate("S03", "AB", 0, ("B", "B"))
        rate("S03", "AB", 1, ("B", "B"))
        rate("S06", "AB", 0, ("B", "B"))
        rate("S06", "AB", 1, ("B",))
        rate("S03", "BC", 0, ("C", "C"))
        rate("S03", "BC", 1, ("B", "B"))
        rate("S06", "BC", 0, ("C", "C"), ("repeated-reviewer", "fresh-first-reviewer"))
        rate("S06", "BC", 1, ("C", "C"), ("repeated-reviewer", "fresh-second-reviewer"))
        rate("S03", "CD", 0, ("tie", "tie"))
        rate("S03", "CD", 1, ("tie", "tie"))
        rate("S06", "CD", 0, ("C", "D"))
        rate("S06", "CD", 1, ("D", "D"))
        rate("S03", "AD", 0, ("D", "D"))
        rate("S03", "AD", 1, ("D", "D"))

        report = self.build(ratings=documents)
        self.assertEqual(report["primary_preference_diagnostic"], {
            "B>A": {"cases": 4, "eligible_cases": 1, "decisive_cases": 1, "later_arm_wins": 1,
                    "one_sided_p": "0.5", "bonferroni_p": "1"},
            "C>B": {"cases": 4, "eligible_cases": 1, "decisive_cases": 0, "later_arm_wins": 0,
                    "one_sided_p": None, "bonferroni_p": None},
            "D>C": {"cases": 4, "eligible_cases": 2, "decisive_cases": 0, "later_arm_wins": 0,
                    "one_sided_p": None, "bonferroni_p": None},
        })
        self.assertEqual(report["origin"], "synthetic_rehearsal")
        self.assertFalse(report["release_evidence"])
        encoded = json.dumps(report)
        self.assertNotIn("repeated-reviewer", encoded)
        self.assertNotIn("S03-AB-0-reviewer-0", encoded)

        rate("S06", "AB", 1, ("B",), ("fresh-s06-ab-1",))
        now_eligible = self.build(ratings=documents)["primary_preference_diagnostic"]["B>A"]
        self.assertEqual(now_eligible, {"cases": 4, "eligible_cases": 2, "decisive_cases": 2, "later_arm_wins": 2,
                                        "one_sided_p": "0.25", "bonferroni_p": "0.75"})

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
        self.assertIsNone(report["billing"]["by_stage_and_task"])
        self.assertNotIn("opaque-provider-metadata", json.dumps(report))
        self.assertFalse(report["release_evidence"])

    def build_measured_billing(self, ledger, *, response_slots=(), decision_slots=(), response_rows=None):
        response_document = json.loads(self.capture.responses) | {"origin": "measured"}
        decision_document = json.loads(self.capture.calibration) | {"origin": "measured"}
        if response_rows is not None:
            response_document["responses"] = response_rows
        retained_operations = set()
        for row in response_document["responses"]:
            slot = row["case_id"], row["variant"]
            if slot not in response_slots:
                row["result"] = None
            elif row["result"] is not None:
                retained_operations.add(slot)
        for row in decision_document["observations"]:
            if (row["case_id"], row["rotation"]) not in decision_slots:
                row["result"] = None
            elif row["rotation"] == 1 and row["result"] is not None:
                retained_operations.add((row["case_id"], "decision-reversed"))
        responses = _json(response_document)
        decisions = _json(decision_document)
        operation_document = json.loads(self.operations) | ledger | {
            "response_artifact_digest": _digest(responses), "decision_artifact_digest": _digest(decisions),
        }
        for row in operation_document["operations"]:
            if row["status"] == "ok" and (row["case_id"], row["stage"]) not in retained_operations:
                row["status"] = "error"
        operations = _json(operation_document)
        return self.build(responses=responses, decisions=decisions, operations=operations, verified_digests={
            "responses": _digest(responses), "decisions": _digest(decisions), "operations": _digest(operations),
        })

    async def test_scoped_billing_counts_shared_decisions_once_and_marks_partial_cost(self):
        billing = self.build_measured_billing({
            "attempts": {"generation": 2, "decision": 4},
            "receipts": [
                _receipt("S06", "A", "generation", "0.01250"),
                _receipt("S03", "C", "decision", "0"),
                _receipt("S06", "C", "decision", "0.00003"),
                _receipt("S03", "decision-reversed", "decision", "0.00002"),
                _receipt("S06", "decision-reversed", "decision", "0"),
            ],
            "confirmed_total_usd": None, "stop_reason": "usage_unconfirmed",
            "unconfirmed_attempt": {"case_id": "S03", "stage": "A", "kind": "generation"},
        }, response_slots={("S06", "A"), ("S03", "D"), ("S06", "D")},
            decision_slots={("S03", 0), ("S03", 1), ("S06", 0), ("S06", 1)})["billing"]
        self.assertEqual(billing["known_total_usd"], "0.01255")
        self.assertIsNone(billing["confirmed_total_usd"])
        self.assertEqual(billing["by_stage_and_task"], [
            {"stage": "A", "task": "understand", "kind": "generation", "attempts": 2, "receipts": 1,
             "unconfirmed_attempts": 1, "known_cost_usd": "0.01250", "confirmed_cost_usd": None},
            {"stage": "C", "task": "understand", "kind": "decision", "attempts": 2, "receipts": 2,
             "unconfirmed_attempts": 0, "known_cost_usd": "0.00003", "confirmed_cost_usd": "0.00003"},
            {"stage": "decision-reversed", "task": "understand", "kind": "decision", "attempts": 2, "receipts": 2,
             "unconfirmed_attempts": 0, "known_cost_usd": "0.00002", "confirmed_cost_usd": "0.00002"},
        ])
        self.assertNotIn("opaque-provider-metadata", json.dumps(billing))
        self.assertNotIn("S03", json.dumps(billing))

    async def test_scoped_billing_rejects_invalid_or_duplicate_port_references(self):
        receipt = _receipt("S03", "C", "decision", "0.00001")
        pending = {"case_id": "S06", "stage": "C", "kind": "decision"}
        ledger = {"attempts": {"decision": 2}, "receipts": [receipt], "confirmed_total_usd": None,
                  "stop_reason": "usage_unconfirmed", "unconfirmed_attempt": pending}
        self.build_measured_billing(ledger, decision_slots={("S03", 0)})
        for change in (
            {"receipts": [receipt | {"case_id": []}]},
            {"receipts": [receipt | {"case_id": "unknown"}]},
            {"receipts": [receipt | {"stage": "D"}]},
            {"receipts": [{key: value for key, value in receipt.items() if key != "stage"}]},
            {"unconfirmed_attempt": pending | {"case_id": "S03"}},
            {"unconfirmed_attempt": pending | {"kind": "generation"}},
            {"unconfirmed_attempt": None},
            {"attempts": {"decision": 1}, "confirmed_total_usd": "0.00001", "stop_reason": None},
            {"receipts": [receipt, receipt], "confirmed_total_usd": "0.00002", "stop_reason": None,
             "unconfirmed_attempt": None},
        ):
            with self.subTest(change=change), self.assertRaises(BenchmarkError):
                self.build_measured_billing(ledger | change, decision_slots={("S03", 0)})

    async def test_scoped_billing_does_not_accept_unaccounted_provider_results(self):
        empty = {"attempts": {}, "receipts": [], "confirmed_total_usd": "0", "stop_reason": None,
                 "unconfirmed_attempt": None}
        for stage, kind, responses, decisions in (
            ("A", "generation", {("S03", "A")}, ()),
            ("C", "decision", (), {("S03", 0)}),
            ("decision-reversed", "decision", (), {("S03", 1)}),
        ):
            for ledger in (empty, empty | {"attempts": {kind: 1}, "confirmed_total_usd": None,
                                           "stop_reason": "usage_unconfirmed", "unconfirmed_attempt": {
                                               "case_id": "S03", "stage": stage, "kind": kind,
                                           }}):
                with self.subTest(stage=stage, stop=ledger["stop_reason"]), self.assertRaises(BenchmarkError):
                    self.build_measured_billing(ledger, response_slots=responses, decision_slots=decisions)

    async def test_scoped_billing_requires_c_decision_for_local_abstention(self):
        empty = {"attempts": {}, "receipts": [], "confirmed_total_usd": "0", "stop_reason": None,
                 "unconfirmed_attempt": None}
        with self.assertRaises(BenchmarkError):
            self.build_measured_billing(empty, response_slots={("S03", "D")})

        responses = json.loads(self.capture.responses)["responses"]
        local_d = next(row["result"] for row in responses if (row["case_id"], row["variant"]) == ("S03", "D"))
        a = next(row for row in responses if (row["case_id"], row["variant"]) == ("S03", "A"))
        a["result"] = local_d
        operations = json.loads(self.operations)["operations"]
        a = next(row for row in operations if (row["case_id"], row["stage"]) == ("S03", "A"))
        a.update(status="abstain", generation_calls=0)
        with self.assertRaises(BenchmarkError):
            self.build_measured_billing(empty | {"operations": operations}, response_slots={("S03", "A")},
                                        response_rows=responses)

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


def _receipt(case_id, stage, kind, amount):
    return {"case_id": case_id, "stage": stage, "kind": kind, "served_model": "opaque-provider-metadata",
            "input_tokens": 10, "output_tokens": 20, "cost_usd": amount}
