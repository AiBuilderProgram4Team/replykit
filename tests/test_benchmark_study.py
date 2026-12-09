import json
import unittest
from dataclasses import replace

from evaluations.benchmark_calibration import prepare_calibration
from evaluations.benchmark_protocol import BenchmarkError, load_frozen_benchmark
from evaluations.benchmark_review import prepare_review
from evaluations.benchmark_study import collect_study
from evaluations.benchmark_variants import DecisionPort, GenerationPort


_CONFIG = "9" * 64


class StudyCaptureTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.benchmark = load_frozen_benchmark()
        self.generations = []
        self.decisions = []
        self.generation = GenerationPort("generation-fixture", "generation-v1", self._generate)
        self.decision = DecisionPort("decision-fixture", "decision-v1", self._decide)

    async def _generate(self, prompt):
        self.generations.append((prompt.input.task, prompt.skill is not None, prompt.decision))
        candidates = [{
            "intent": prompt.input.intent, "strategy": strategy, "style": "brief",
            "text": "I understand.", "tradeoff": "Leaves space for clarification.",
            "evidence_refs": [prompt.input.context["messages"][0]["source_ref"]],
        } for strategy in ("Acknowledge", "Invite clarification")]
        return json.dumps({
            "status": "ok", "candidates": candidates, "facts": [], "hypotheses": [], "limitations": [],
        }).encode()

    async def _decide(self, request):
        options = tuple(request["options"])
        task = json.loads(request["state"])["action"]
        self.decisions.append((task, options))
        answer = "clarify" if task == "review" and options[0] == "respond" else "respond"
        return {
            "status": "ok", "answer": answer, "provider": self.decision.provider_id,
            "model_revision": self.decision.model_revision, "limitations": [],
            "distribution": {option: 0.8 if option == answer else 0.2 for option in options},
        }

    async def collect(self, **overrides):
        return await collect_study(self.benchmark, **{
            "split": "dev", "run_config_digest": _CONFIG, "generation": self.generation,
            "decision": self.decision, **overrides,
        })

    async def test_shares_primary_decision_and_collects_rotation_without_generation(self):
        capture = await self.collect()
        responses = json.loads(capture.responses)
        calibration = json.loads(capture.calibration)
        expected_ids = {case.case_id for case in self.benchmark.cases if case.split == "dev"}
        self.assertEqual(responses["origin"], "synthetic_rehearsal")
        for artifact in (responses, calibration):
            self.assertEqual(artifact["format"], 1)
            self.assertEqual(artifact["run_config_digest"], _CONFIG)
            self.assertEqual(artifact["benchmark_digest"], self.benchmark.digest)
        results = {(row["case_id"], row["variant"]): row["result"] for row in responses["responses"]}
        self.assertEqual(set(results), {(case_id, variant) for case_id in expected_ids for variant in "ABCD"})
        self.assertEqual(results["S02", "D"]["status"], "abstain")
        self.assertEqual(results["S02", "C"]["status"], "ok")
        self.assertTrue(all(results["S07", variant] is None for variant in "ABCD"))
        self.assertEqual(self.decisions, [
            ("reply", ("respond", "clarify")), ("reply", ("clarify", "respond")),
            ("review", ("respond", "clarify")), ("review", ("clarify", "respond")),
        ])
        self.assertEqual(self.generations, [
            ("reply", False, None), ("reply", True, None), ("reply", True, "respond"), ("reply", True, "respond"),
            ("review", False, None), ("review", True, None), ("review", True, "clarify"),
        ])
        review = prepare_review(self.benchmark, capture.responses, seed="1" * 64)
        self.assertEqual(sum(row["rateable"] for row in review.packet(0)["assignments"]), 12)
        observations = calibration["observations"]
        self.assertEqual(len(observations), 4)
        self.assertEqual([row["result"]["answer"] for row in observations if row["case_id"] == "S02"], ["clarify", "respond"])
        labels = prepare_calibration(self.benchmark, capture.calibration, seed="2" * 64)
        self.assertEqual(labels.split, "dev")
        self.assertEqual(len(labels.packet()["cases"]), 2)
        self.assertEqual(sum(row.generation_calls for row in capture.operations), 7)
        self.assertEqual(sum(row.decision_calls for row in capture.operations), 4)
        self.assertTrue(all(row.elapsed_ms >= 0 for row in capture.operations))

    async def test_unavailable_primary_is_recorded_for_both_arms_without_retries(self):
        async def unavailable(request):
            if request["options"][0] == "respond":
                self.decisions.append(tuple(request["options"]))
                raise OSError("untrusted provider error")
            return await self._decide(request)

        capture = await self.collect(decision=replace(self.decision, decide=unavailable))
        responses = json.loads(capture.responses)["responses"]
        self.assertEqual(sum(row["result"] is not None for row in responses), 4)
        self.assertEqual(sum(row["result"] is None for row in json.loads(capture.calibration)["observations"]), 2)
        self.assertEqual(sum(row.decision_calls for row in capture.operations), 4)
        self.assertEqual(sum(row.generation_calls for row in capture.operations), 4)
        self.assertNotIn("untrusted provider error", repr(capture))

    async def test_stopping_dispatch_preserves_unavailable_slots_without_more_calls(self):
        capture = await self.collect(may_dispatch=lambda: len(self.generations) < 1)
        self.assertEqual(len(self.generations), 1)
        self.assertEqual(self.decisions, [])
        self.assertEqual(len(json.loads(capture.responses)["responses"]), 12)
        observations = json.loads(capture.calibration)["observations"]
        self.assertEqual(len(observations), 4)
        self.assertTrue(all(row["result"] is None for row in observations))

    async def test_rehearsal_rejects_cloud_ports_holdout_and_modified_config(self):
        for options in (
            {"split": "holdout"},
            {"generation": replace(self.generation, is_cloud=True)},
            {"decision": replace(self.decision, is_cloud=True)},
            {"run_config_digest": "unknown"},
            {"origin": "measured"},
        ):
            with self.subTest(options=options), self.assertRaises(BenchmarkError):
                await self.collect(**options)
        self.assertEqual(self.generations, [])
        self.assertEqual(self.decisions, [])

    async def test_measured_ports_require_separate_skill_and_holdout_authorization(self):
        options = {
            "origin": "measured", "generation": replace(self.generation, is_cloud=True),
            "decision": replace(self.decision, is_cloud=True), "authorize": lambda _: True,
            "may_dispatch": lambda: True,
        }
        with self.assertRaises(BenchmarkError):
            await self.collect(**options, split="holdout", holdout_approved=1)
        capture = await self.collect(**options)
        self.assertEqual(json.loads(capture.responses)["origin"], "measured")
        self.assertEqual(self.generations, [
            ("reply", False, None), ("review", False, None),
        ])
        self.assertEqual(self.decisions, [])
        self.assertEqual(sum(row.status == "blocked" for row in capture.operations if row.stage in "BCD"), 6)

    async def test_revoked_local_decision_authority_is_not_published_or_replayed(self):
        active = True

        async def revoke(request):
            nonlocal active
            active = False
            return await self._decide(request)

        capture = await self.collect(origin="measured", decision=replace(self.decision, decide=revoke),
                                     authorize=lambda provider_id: provider_id == self.generation.provider_id or active,
                                     may_dispatch=lambda: True)
        observations = json.loads(capture.calibration)["observations"]
        self.assertTrue(all(row["result"] is None for row in observations))
        self.assertTrue(all(row["result"] is None for row in json.loads(capture.responses)["responses"]
                            if row["variant"] in "CD"))
