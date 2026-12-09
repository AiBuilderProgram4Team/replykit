import hashlib
import itertools
import json
import shutil
import tempfile
import unittest
from collections import Counter
from dataclasses import asdict, replace
from pathlib import Path

from evaluations.benchmark_protocol import BenchmarkError, assign_pairs, load_frozen_benchmark


EVALUATIONS = Path(__file__).resolve().parents[1] / "evaluations"


class FrozenBenchmarkTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)
        shutil.copytree(EVALUATIONS / "fixtures", self.directory / "fixtures")
        shutil.copytree(EVALUATIONS / "rubrics", self.directory / "rubrics")
        self.lock_path = self.directory / "benchmark-lock.json"
        shutil.copyfile(EVALUATIONS / "benchmark-lock.json", self.lock_path)

    def test_inputs_cover_protected_slices_without_labels(self):
        study = load_frozen_benchmark(self.directory)
        self.assertEqual(study.digest, hashlib.sha256(self.lock_path.read_bytes()).hexdigest())
        self.assertEqual(study.rubric_version, "0.1-draft")
        self.assertIn("intent_alignment", study.dimensions)
        self.assertEqual(Counter(case.split for case in study.cases), {"smoke": 4, "dev": 3, "holdout": 8})
        held_out = [case for case in study.cases if case.split == "holdout"]
        self.assertEqual({case.language for case in held_out}, {"zh-TW", "en"})
        self.assertTrue({"sarcasm", "conflict", "group", "unknown_speaker", "ambiguous", "no_response"}
                        <= {tag for case in held_out for tag in case.tags})
        self.assertTrue(all(case.messages and case.intent for case in held_out))
        self.assertFalse(any("expect" in asdict(case) for case in held_out))

    def test_fixture_and_rubric_edits_fail_the_lock(self):
        for relative_path in ("fixtures/synthetic.jsonl", "fixtures/holdout-v1.jsonl", "rubrics/communication.json"):
            with self.subTest(path=relative_path):
                path = self.directory / relative_path
                original = path.read_bytes()
                path.write_bytes(original + b"\n")
                with self.assertRaises(BenchmarkError):
                    load_frozen_benchmark(self.directory)
                path.write_bytes(original)

    def test_resealed_cross_partition_contact_or_scenario_is_rejected(self):
        holdout = self.directory / "fixtures/holdout-v1.jsonl"
        first_case = json.loads(holdout.read_text().splitlines()[0])
        original_lock = json.loads(self.lock_path.read_text())
        for scope_field in ("contact_id", "scenario_id"):
            with self.subTest(scope=scope_field):
                changed = json.loads(json.dumps(original_lock))
                changed["seed_metadata"]["S01"][scope_field] = first_case[scope_field]
                self.lock_path.write_text(json.dumps(changed))
                with self.assertRaisesRegex(BenchmarkError, "partition"):
                    load_frozen_benchmark(self.directory)

    def test_resealed_holdout_cannot_duplicate_seed_content_or_add_labels(self):
        holdout = self.directory / "fixtures/holdout-v1.jsonl"
        original_rows = [json.loads(line) for line in holdout.read_text().splitlines()]
        seed_row = json.loads((self.directory / "fixtures/synthetic.jsonl").read_text().splitlines()[0])
        for change in ({"messages": seed_row["messages"]}, {"human_label": "win"}):
            with self.subTest(change=tuple(change)):
                altered = [original_rows[0] | change, *original_rows[1:]]
                holdout.write_text("\n".join(json.dumps(row) for row in altered) + "\n")
                lock = json.loads(self.lock_path.read_text())
                lock["files"]["fixtures/holdout-v1.jsonl"] = hashlib.sha256(holdout.read_bytes()).hexdigest()
                self.lock_path.write_text(json.dumps(lock))
                with self.assertRaises(BenchmarkError):
                    load_frozen_benchmark(self.directory)

    def test_resealed_case_cannot_reuse_existing_blind_ids(self):
        original = load_frozen_benchmark(self.directory)
        holdout_path = self.directory / "fixtures/holdout-v1.jsonl"
        rows = [json.loads(line) for line in holdout_path.read_text().splitlines()]
        rows[0]["intent"] = "SYNTHETIC changed intent"
        holdout_path.write_text("\n".join(json.dumps(row) for row in rows) + "\n")
        lock = json.loads(self.lock_path.read_text())
        lock["files"]["fixtures/holdout-v1.jsonl"] = hashlib.sha256(holdout_path.read_bytes()).hexdigest()
        self.lock_path.write_text(json.dumps(lock))
        resealed = load_frozen_benchmark(self.directory)
        self.assertNotEqual(original.digest, resealed.digest)
        self.assertEqual(tuple(case.case_id for case in original.cases), tuple(case.case_id for case in resealed.cases))

        old_slots = assign_pairs(
            (case for case in original.cases if case.split == "holdout"), seed="fixture-seed", benchmark_digest=original.digest,
        )
        new_slots = assign_pairs(
            (case for case in resealed.cases if case.split == "holdout"), seed="fixture-seed", benchmark_digest=resealed.digest,
        )
        old_ids = {value for slot in old_slots for key, value in asdict(slot.for_judge()).items() if key != "case_id"}
        new_ids = {value for slot in new_slots for key, value in asdict(slot.for_judge()).items() if key != "case_id"}
        self.assertTrue(old_ids.isdisjoint(new_ids))


class PairAssignmentTests(unittest.TestCase):
    def setUp(self):
        self.study = load_frozen_benchmark()
        self.cases = [case for case in self.study.cases if case.split == "holdout"][:2]

    def test_every_pair_is_counterbalanced_and_roles_are_blind(self):
        assignments = assign_pairs(self.cases, seed="fixture-seed", benchmark_digest=self.study.digest)
        self.assertEqual(len(assignments), 24)
        self.assertEqual(len({pair.assignment_id for pair in assignments}), 24)
        responses = []
        for case in self.cases:
            for variants in itertools.combinations("ABCD", 2):
                first, second = sorted((pair for pair in assignments if pair.case_id == case.case_id and
                                        {pair.left_variant, pair.right_variant} == set(variants)),
                                       key=lambda pair: pair.pass_index)
                self.assertEqual((first.pass_index, second.pass_index), (0, 1))
                self.assertEqual((first.left_variant, first.right_variant), (second.right_variant, second.left_variant))
            for pair in (item for item in assignments if item.case_id == case.case_id):
                packet = asdict(pair.for_judge())
                self.assertEqual(set(packet), {"assignment_id", "case_id", "left_response_id", "right_response_id"})
                self.assertEqual(packet["assignment_id"], pair.assignment_id)
                responses.extend((packet["left_response_id"], packet["right_response_id"]))
        self.assertEqual(len(set(responses)), 48)

    def test_assignment_is_reproducible_and_varies_with_seed(self):
        result = assign_pairs(self.cases, seed="fixture-seed", benchmark_digest=self.study.digest)
        self.assertEqual(result, assign_pairs(reversed(self.cases), seed="fixture-seed", benchmark_digest=self.study.digest))
        other = assign_pairs(self.cases, seed="second-seed", benchmark_digest=self.study.digest)
        self.assertTrue({pair.assignment_id for pair in result}.isdisjoint(pair.assignment_id for pair in other))

    def test_duplicate_and_mixed_partitions_fail_closed(self):
        with self.assertRaises(BenchmarkError):
            assign_pairs([self.cases[0], replace(self.cases[1], case_id=self.cases[0].case_id)],
                         seed="fixture-seed", benchmark_digest=self.study.digest)
        with self.assertRaises(BenchmarkError):
            assign_pairs([self.cases[0], next(case for case in self.study.cases if case.split == "dev")],
                         seed="fixture-seed", benchmark_digest=self.study.digest)
        with self.assertRaises(BenchmarkError):
            assign_pairs(self.cases, seed=" ", benchmark_digest=self.study.digest)

    def test_malformed_benchmark_digest_fails_closed(self):
        for digest in (None, b"a" * 64, "A" * 64, "f" * 63, "f" * 64 + "\n"):
            with self.subTest(digest=digest):
                with self.assertRaises(BenchmarkError):
                    assign_pairs(self.cases, seed="fixture-seed", benchmark_digest=digest)
