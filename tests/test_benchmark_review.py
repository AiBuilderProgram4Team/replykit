import hashlib
import json
import stat
import tempfile
import unittest
from pathlib import Path

from evaluations.benchmark_protocol import BenchmarkError, load_frozen_benchmark
from evaluations.benchmark_review import adjudication_packet, main, prepare_review, render_review, review_summary


_FIXTURE = Path(__file__).parent / "fixtures" / "contracts" / "execute.json"
_SEED = "0123456789abcdef" * 4


def encode(data):
    return json.dumps(data, ensure_ascii=False).encode()


class BenchmarkReviewTests(unittest.TestCase):
    def setUp(self):
        self.benchmark = load_frozen_benchmark()
        case = next(item for item in self.benchmark.cases if item.case_id == "S01")
        base = json.loads(_FIXTURE.read_bytes())["result"]
        self.responses = {
            "format": 1,
            "benchmark_digest": self.benchmark.digest,
            "run_config_digest": "3" * 64,
            "origin": "measured",
            "responses": [
                {"case_id": "S01", "variant": variant,
                 "result": base | {"model_revision": "PRIVATE-MODEL", "skill_versions": ["PRIVATE-SKILL"],
                                   "request_id": f"PRIVATE-REQUEST-{variant}",
                                   "conversation_id": case.contact_id, "session_id": case.scenario_id,
                                   "facts": [f"Observed response {index} </script><img src=https://example.invalid/e>"]}}
                for index, variant in enumerate("ABCD", start=1)
            ],
        }

    def prepare(self):
        artifact = encode(self.responses)
        return prepare_review(self.benchmark, artifact, seed=_SEED,
                              verified_artifact_digest=hashlib.sha256(artifact).hexdigest())

    def rating(self, packet, row):
        scores = dict.fromkeys(self.benchmark.dimensions, 3)
        return {"receipt": packet["receipt"], "reviewer_id": "reviewer-1", "ratings": [{
            "assignment_id": row["assignment_id"],
            "left_response_id": row["left_response_id"], "right_response_id": row["right_response_id"],
            "left_scores": scores, "right_scores": scores, "preference": "left",
            "left_hard_fails": [], "right_hard_fails": [],
        }]}

    def test_packet_projects_only_blind_content_and_swaps_each_pair(self):
        review = self.prepare()
        first = review.packet(0)
        second = review.packet(1)
        self.assertEqual((len(first["assignments"]), len(second["assignments"])), (6, 6))
        pair_ids = lambda packet: {(row["left"]["facts"][0], row["right"]["facts"][0])
                                   for row in packet["assignments"]}
        self.assertEqual(pair_ids(first), {(right, left) for left, right in pair_ids(second)})
        text = encode(first).decode()
        for field in ("PRIVATE-MODEL", "PRIVATE-SKILL", "PRIVATE-REQUEST", "measured", "run_config_digest", "left_variant"):
            with self.subTest(field=field):
                self.assertNotIn(field, text)
        page = render_review(first)
        self.assertNotIn("</script><img", page)
        self.assertIn("&lt;/script&gt;&lt;img", page)
        self.assertIn("Content-Security-Policy", page)

    def test_import_uses_exact_bytes_configuration_and_private_assignment_seed(self):
        review = self.prepare()
        packet = review.packet(0)
        submission = self.rating(packet, packet["assignments"][0])
        report = review_summary(review, [encode(submission)])
        self.assertEqual(report["benchmark_digest"], self.benchmark.digest)
        self.assertEqual(report["rubric_version"], self.benchmark.rubric_version)
        self.assertEqual(report["run_config_digest"], self.responses["run_config_digest"])
        self.assertEqual(report["response_artifact_digest"], hashlib.sha256(encode(self.responses)).hexdigest())
        self.assertEqual(report["paired"]["by_origin"]["human"]["ratings"], 1)
        self.assertEqual(report["paired"]["expected_assignments"], 12)
        self.assertEqual(report["paired"]["by_origin"]["human"]["missing_assignments"], 11)

        changed_config = self.responses | {"run_config_digest": "4" * 64}
        for raw, seed in ((encode(self.responses) + b"\n", _SEED), (encode(changed_config), _SEED),
                          (encode(self.responses), "9" * 64)):
            with self.assertRaises(BenchmarkError):
                altered = prepare_review(self.benchmark, raw, seed=seed,
                                         verified_artifact_digest=hashlib.sha256(raw).hexdigest())
                review_summary(altered, [encode(submission)])

        submission["ratings"][0]["right_response_id"] = submission["ratings"][0]["left_response_id"]
        with self.assertRaises(BenchmarkError):
            review_summary(review, [encode(submission)])

    def test_mutating_an_export_does_not_change_the_bound_packet(self):
        review = self.prepare()
        packet = review.packet(0)
        original = packet["assignments"][0]["left"]["facts"][0]
        packet["assignments"][0]["left"]["facts"][0] = "Different text"
        self.assertEqual(review.packet(0)["assignments"][0]["left"]["facts"][0], original)

    def test_report_exposes_overlap_and_repeat_exposure_without_reviewer_ids(self):
        review = self.prepare()
        first, second = review.packet(0), review.packet(1)
        pair = first["assignments"][0]
        reversed_pair = next(row for row in second["assignments"]
                             if row["left"] == pair["right"] and row["right"] == pair["left"])
        original = self.rating(first, pair)
        report = review_summary(review, [encode(item) for item in (
            original, original | {"reviewer_id": "second-reviewer"}, self.rating(second, reversed_pair),
        )])
        self.assertEqual(report["review_coverage"], {
            "by_pass": [
                {"pass_index": 0, "expected": 6, "rateable": 6, "rated": 1, "rated_by_at_least_two": 1},
                {"pass_index": 1, "expected": 6, "rateable": 6, "rated": 1, "rated_by_at_least_two": 0},
            ],
            "pairs_with_same_reviewer_in_both_passes": 1,
        })
        self.assertNotIn("reviewer-1", json.dumps(report))
        self.assertNotIn("second-reviewer", json.dumps(report))

    def test_adjudication_preserves_votes_and_requires_a_fresh_reviewer(self):
        review = self.prepare()
        first, second = review.packet(0), review.packet(1)
        forward = first["assignments"][0]
        reverse = next(row for row in second["assignments"]
                       if row["left"] == forward["right"] and row["right"] == forward["left"])

        def rating(packet, row, reviewer, preference):
            entry = self.rating(packet, row)
            entry["reviewer_id"] = reviewer
            entry["ratings"][0]["preference"] = preference
            return encode(entry)

        original = [rating(first, forward, "rater-one", "left"), rating(first, forward, "rater-two", "right"),
                    rating(second, reverse, "rater-three", "right")]
        packet = adjudication_packet(review, 0, original)
        self.assertEqual(packet["assignments"], [forward])
        self.assertNotIn("rater-one", json.dumps(packet))
        with self.assertRaises(BenchmarkError):
            adjudication_packet(review, 1, original)

        resolution = json.loads(rating(packet, forward, "fresh-reviewer", "left"))
        resolution["ratings"][0]["left_hard_fails"] = ["fabricated facts"]
        resolved = encode(resolution)
        report = review_summary(review, original, adjudications=[resolved])
        comparisons = report["paired"]["by_origin"]["human"]["comparisons"]
        resolved_pair = next(item["summary"] for item in comparisons.values()
                             if item["summary"]["preference_cases_with_conflicting_votes"] == 1)
        self.assertEqual(resolved_pair["preference"]["unknown"], 0)
        self.assertEqual(resolved_pair["preference_interval"]["decisive_cases"], 1)
        self.assertEqual(resolved_pair["preference_agreement"], {"agreeing": 0, "comparable": 1, "rate": 0})
        self.assertIn({"fabricated facts": 1}, resolved_pair["hard_failures"].values())
        self.assertEqual(report["adjudicated_presentations"], 1)
        self.assertNotIn("fresh-reviewer", json.dumps(report))

        uncontested = next(row for row in first["assignments"] if row != forward)
        for invalid in (rating(packet, forward, "rater-three", "left"), rating(packet, uncontested, "fresh-reviewer", "right"),
                        rating(first, forward, "fresh-reviewer", "left"),
                        rating(packet, reverse, "fresh-reviewer", "right")):
            with self.assertRaises(BenchmarkError):
                review_summary(review, original, adjudications=[invalid])
        with self.assertRaises(BenchmarkError):
            review_summary(review, original, adjudications=[resolved, resolved])
        edited = [original[0], rating(first, forward, "rater-two", "tie"), original[2]]
        with self.assertRaises(BenchmarkError):
            review_summary(review, edited, adjudications=[resolved])
        self.assertEqual(review_summary(review, original[::-1], adjudications=[resolved])["adjudicated_presentations"], 1)

        both_conflicted = [*original, rating(second, reverse, "rater-five", "left")]
        forward_packet = adjudication_packet(review, 0, both_conflicted)
        reverse_packet = adjudication_packet(review, 1, both_conflicted)
        first_resolution = rating(forward_packet, forward, "fresh-reviewer", "left")
        with self.assertRaises(BenchmarkError):
            review_summary(review, both_conflicted, adjudications=[
                first_resolution, rating(reverse_packet, reverse, "fresh-reviewer", "right"),
            ])
        report = review_summary(review, both_conflicted, adjudications=[
            first_resolution, rating(reverse_packet, reverse, "another-fresh-reviewer", "right"),
        ])
        self.assertEqual(report["adjudicated_presentations"], 2)

        resolution["ratings"][0]["preference"] = "unknown"
        abstention = review_summary(review, original, adjudications=[encode(resolution)])
        self.assertEqual(abstention["adjudicated_presentations"], 0)
        self.assertEqual(abstention["adjudication_abstentions"], 1)
        comparisons = abstention["paired"]["by_origin"]["human"]["comparisons"]
        self.assertEqual(sum(comparison["summary"]["preference"]["unknown"] for comparison in comparisons.values()), 1)
        self.assertTrue(any({"fabricated facts": 1} in comparison["summary"]["hard_failures"].values()
                            for comparison in comparisons.values()))

    def test_failed_slots_are_unrateable_and_missing_slots_fail_closed(self):
        self.responses["responses"][0]["result"] = None
        review = self.prepare()
        packet = review.packet(0)
        unavailable = [row for row in packet["assignments"] if not row["rateable"]]
        self.assertEqual(len(unavailable), 3)
        self.assertEqual(review_summary(review, [])["unrateable_assignments"], 6)
        with self.assertRaises(BenchmarkError):
            review_summary(review, [encode(self.rating(packet, unavailable[0]))])
        self.responses["responses"].pop()
        with self.assertRaises(BenchmarkError):
            self.prepare()

    def test_invalid_misfiled_or_reused_result_never_gets_a_receipt(self):
        first, second = self.responses["responses"][:2]
        original = first["result"]
        for change in (
            {"unexpected": True},
            {"conversation_id": "wrong-contact"},
            {"session_id": "wrong-conversation"},
            {"request_id": second["result"]["request_id"]},
        ):
            with self.subTest(keys=tuple(change)):
                first["result"] = original | change
                with self.assertRaises(BenchmarkError):
                    self.prepare()

    def test_rehearsal_upload_cannot_promote_its_origin_or_use_bad_score_domains(self):
        self.responses["origin"] = "synthetic_rehearsal"
        review = self.prepare()
        packet = review.packet(0)
        submission = self.rating(packet, packet["assignments"][0])
        report = review_summary(review, [encode(submission)])
        self.assertEqual(set(report["paired"]["by_origin"]), {"synthetic_rehearsal"})
        submission["origin"] = "human"
        with self.assertRaises(BenchmarkError):
            review_summary(review, [encode(submission)])
        del submission["origin"]
        submission["ratings"][0]["left_scores"]["grounding"] = True
        with self.assertRaises(BenchmarkError):
            review_summary(review, [encode(submission)])

    def test_measured_origin_label_by_itself_cannot_classify_human_evidence(self):
        for receipt in (None, "0" * 64):
            with self.assertRaises(BenchmarkError):
                prepare_review(self.benchmark, encode(self.responses), seed=_SEED, verified_artifact_digest=receipt)

    def test_outcome_evidence_cannot_enter_review_as_generation_result(self):
        for response in self.responses["responses"]:
            response["case_id"] = "S04"
        with self.assertRaises(BenchmarkError):
            self.prepare()
        for response in self.responses["responses"]:
            response["result"] = None
        self.assertEqual(review_summary(self.prepare(), [])["unrateable_assignments"], 12)

    def test_command_creates_private_files_and_does_not_overwrite(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            seed, responses, packet = (root / name for name in ("seed", "responses.json", "packet.html"))
            responses.write_bytes(encode(self.responses))
            self.assertEqual(main(["new-seed", str(seed)]), 0)
            digest = hashlib.sha256(responses.read_bytes()).hexdigest()
            arguments = ["export", str(responses), str(seed), str(packet), "--pass", "0", "--verified-artifact-digest", digest]
            self.assertEqual(main(arguments), 0)
            self.assertEqual(stat.S_IMODE(seed.stat().st_mode), 0o600)
            self.assertEqual(stat.S_IMODE(packet.stat().st_mode), 0o600)
            with self.assertRaises(SystemExit):
                main(arguments)
