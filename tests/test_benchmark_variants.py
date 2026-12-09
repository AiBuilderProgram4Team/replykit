import asyncio
import json
import unittest
from dataclasses import replace
from unittest.mock import AsyncMock, patch

from evaluations.benchmark_protocol import BenchmarkError, load_frozen_benchmark
from evaluations.benchmark_variants import DecisionPort, GenerationPort, run_variant
from services.runtime.builtin_skills import BuiltInRegistry, SkillUnavailable
from services.runtime.harness import Budget
from starter.contracts import validate_payload


def generated(evidence="message-1"):
    candidates = [
        {
            "intent": "Respond with care", "strategy": strategy, "style": "brief",
            "text": "Acknowledge first.", "tradeoff": "Leaves space to respond.",
            "evidence_refs": [evidence],
        }
        for strategy in ("Acknowledge", "Invite a later conversation")
    ]
    return json.dumps({
        "status": "ok", "candidates": candidates, "facts": [], "hypotheses": [], "limitations": [],
    }).encode()


def choice(answer, options=("respond", "clarify")):
    return {
        "status": "ok", "answer": answer,
        "distribution": {option: 0.8 if option == answer else 0.2 for option in options},
        "provider": "local-decision", "model_revision": "decision-v1", "limitations": [],
    }


class VariantRunTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.benchmark = load_frozen_benchmark()
        self.model = AsyncMock(return_value=generated())
        self.generation = GenerationPort("local-generation", "generation-v1", self.model)
        self.assess = AsyncMock(return_value=choice("respond"))
        self.decision = DecisionPort("local-decision", "decision-v1", self.assess)

    async def run_cell(self, variant, case_id="S01", **kwargs):
        return await run_variant(self.benchmark, case_id, variant, **{
            "generation": self.generation, "decision": self.decision, **kwargs,
        })

    async def test_variants_use_identical_frozen_case_input_with_separate_treatments(self):
        invocations = []
        for variant in "ABCD":
            answer = await self.run_cell(variant)
            self.assertEqual(answer.status, "ok")
            self.assertEqual(len(answer.result["candidates"]), 2)
            invocations.append(self.model.await_args.args[0])

        first = invocations[0]
        self.assertTrue(all(prompt.input == first.input for prompt in invocations))
        self.assertEqual(first.input.task, "reply")
        self.assertEqual(first.language, "zh-TW")
        self.assertIsNone(first.skill)
        self.assertIsNone(first.decision)
        self.assertTrue(all(prompt.skill.skill_id == "reply-strategy" for prompt in invocations[1:]))
        self.assertFalse(invocations[1].skill.approved)
        self.assertIsNone(invocations[1].decision)
        self.assertEqual([prompt.decision for prompt in invocations[2:]], ["respond", "respond"])
        self.assertEqual(self.model.await_count, 4)
        self.assertEqual(self.assess.await_count, 2)
        with self.assertRaises(SkillUnavailable):
            BuiltInRegistry().resolve_approved("reply")

    async def test_d_abstains_on_insufficient_context_while_c_passes_assessment(self):
        self.assess.return_value = choice("clarify")
        case = self.benchmark.cases[0]
        result = await self.run_cell("D", request_id="explicit-abstention")
        self.assertEqual((result.status, result.limitation), ("abstain", "context_needs_clarification"))
        validate_payload("result.schema.json", result.result)
        self.assertEqual(result.result["status"], "abstain")
        self.assertEqual(result.result["request_id"], "explicit-abstention")
        self.assertEqual(result.result["conversation_id"], case.contact_id)
        self.assertEqual(result.result["session_id"], case.scenario_id)
        self.assertEqual((result.result["context_version"], result.result["draft_version"]), (1, 1))
        self.assertEqual(result.result["model_revision"], "decision-v1")
        self.assertEqual(result.result["candidates"], [])
        self.assertEqual(result.result["limitations"], ["目前的訊息不足以給出可靠的建議，請補充脈絡。"])
        self.model.assert_not_called()

        result = await self.run_cell("C")
        self.assertEqual(result.status, "ok")
        self.assertEqual(self.model.await_args.args[0].decision, "clarify")

    async def test_d_routes_a_tied_assessment_to_abstention(self):
        self.assess.return_value = choice("respond") | {"distribution": {"respond": 0.5, "clarify": 0.5}}
        result = await self.run_cell("D")
        self.assertEqual((result.status, result.limitation), ("abstain", "decision_ambiguous"))
        validate_payload("result.schema.json", result.result)
        self.assertEqual(result.result["limitations"], ["目前的訊息有多種可能解讀，請先釐清。"])
        self.model.assert_not_called()

    async def test_changed_candidate_artifact_is_not_a_frozen_treatment(self):
        recorded = BuiltInRegistry().preview_candidate("reply")
        replacement = replace(recorded, artifact_hash="1" * 64, strategy=("Different practice strategy",))
        with patch.object(BuiltInRegistry, "preview_candidate", return_value=replacement):
            result = await self.run_cell("B")
            self.assertEqual((result.status, result.limitation), ("blocked", "candidate_skill_changed"))
            self.model.assert_not_called()

    async def test_missing_failed_or_invalid_decision_never_falls_back(self):
        result = await self.run_cell("C", decision=None)
        self.assertEqual(result.status, "abstain")
        self.assess.return_value = choice("respond") | {"model_revision": "other-model"}
        result = await self.run_cell("D")
        self.assertEqual(result.status, "abstain")
        self.assess.side_effect = ValueError("unsanitized transport error")
        result = await self.run_cell("C")
        self.assertEqual(result.status, "abstain")
        self.assertIsNone(result.result)
        self.model.assert_not_called()
        self.assertNotIn("unsanitized", repr(result))

    async def test_unavailable_generator_does_not_produce_a_rateable_abstention(self):
        self.model.side_effect = ValueError("unsanitized transport error")
        result = await self.run_cell("A")
        self.assertEqual((result.status, result.limitation), ("abstain", "provider_unavailable"))
        self.assertIsNone(result.result)

    async def test_invalid_request_identity_cannot_dispatch_either_port(self):
        result = await self.run_cell("D", request_id=" ")
        self.assertEqual((result.status, result.limitation), ("error", "invalid_request"))
        self.assertEqual(self.assess.await_count, 0)
        self.assertEqual(self.model.await_count, 0)

    async def test_cloud_requires_exact_authorization_and_a_separate_skill_preview_approval(self):
        cloud_generation = replace(self.generation, is_cloud=True)
        cloud_decision = replace(self.decision, is_cloud=True)
        first = await self.run_cell("A", generation=cloud_generation)
        self.assertEqual(first.status, "blocked")
        second = await self.run_cell("B", generation=cloud_generation, authorize=lambda _: True)
        self.assertEqual(second.status, "blocked")
        third = await self.run_cell("D", decision=cloud_decision, authorize=lambda _: 1)
        self.assertEqual(third.status, "blocked")
        self.model.assert_not_called()
        self.assess.assert_not_called()

        approved = await self.run_cell(
            "B", generation=cloud_generation, authorize=lambda provider: provider == "local-generation",
            candidate_skills_approved=True,
        )
        self.assertEqual(approved.status, "ok")

    async def test_thawed_case_and_outcome_never_reach_a_model(self):
        base = self.benchmark.cases[0]
        replacement = replace(base, messages=(("other", "A different transcript."),))
        forged = replace(self.benchmark, cases=(replacement, *self.benchmark.cases[1:]))
        with self.assertRaises(BenchmarkError):
            await run_variant(forged, replacement.case_id, "A", generation=self.generation)

        outcome = await self.run_cell("D", "S07")
        self.assertEqual((outcome.status, outcome.limitation), ("unsupported", "outcome_is_separate"))
        self.model.assert_not_called()
        self.assess.assert_not_called()

    async def test_understand_default_and_option_order_are_explicit(self):
        normal = await self.run_cell("C", "S03")
        prompt = self.model.await_args.args[0]
        self.assertTrue(prompt.input.intent.strip())
        self.assertEqual(normal.decision_options, ("respond", "clarify"))
        rotated = await self.run_cell("C", "S03", rotation=1)
        self.assertEqual(rotated.decision_options, ("clarify", "respond"))
        self.assertEqual(self.assess.await_args.args[0]["options"], ["clarify", "respond"])
        self.assertEqual(rotated.decision["distribution"], normal.decision["distribution"])

    async def test_harness_rejects_unrelated_evidence_and_decision_consumes_deadline(self):
        self.model.return_value = generated("unrelated-message")
        invalid = await self.run_cell("A")
        self.assertEqual((invalid.status, invalid.limitation), ("error", "invalid_output"))
        self.model.reset_mock()

        async def slow_assessment(_):
            await asyncio.sleep(1)
            return choice("respond")

        result = await self.run_cell(
            "D", decision=replace(self.decision, decide=slow_assessment),
            budget=Budget(timeout_seconds=0.01),
        )
        self.assertEqual((result.status, result.limitation), ("abstain", "decision_unavailable"))
        self.model.assert_not_called()
