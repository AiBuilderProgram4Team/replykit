import asyncio
import copy
import unittest

from services.runtime.anyjev import AnyJevExperiment
from services.runtime.harness import Budget
from starter.contracts import validate_payload


class AnyJevExperimentTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.request = {
            "kind": "choice",
            "question": "Which action matches the synthetic request?",
            "options": ["confirm", "clarify"],
            "state": "SYNTHETIC: Confirm an exercise time.",
        }
        self.response = {
            "answer": "confirm", "index": 0, "probs": {"confirm": 0.8, "clarify": 0.2},
            "margin": 1.386294, "route": "one_forward",
        }
        self.calls = []
        self.experiment = AnyJevExperiment("synthetic-tacit-v1", self.transport)

    async def transport(self, path, payload):
        self.calls.append((path, payload))
        return self.response

    async def test_maps_verified_choice_shape(self):
        result = await self.experiment.decide(self.request, synthetic_approved=True)
        validate_payload("decision-result.schema.json", result)
        self.assertEqual((result["status"], result["answer"]), ("ok", "confirm"))
        self.assertEqual(result["distribution"], {"confirm": 0.8, "clarify": 0.2})
        self.assertEqual(result["model_revision"], "synthetic-tacit-v1")
        self.assertEqual(self.calls, [("/v1/decide", self.request)])

    async def test_defaults_to_denied_without_trusted_approval(self):
        result = await self.experiment.decide(self.request)
        validate_payload("decision-result.schema.json", result)
        self.assertEqual((result["status"], result["answer"], self.calls), ("blocked", None, []))

    async def test_unsupported_kinds_abstain_without_transport(self):
        for kind in ("yes_no", "score", "noul"):
            with self.subTest(kind=kind):
                result = await self.experiment.decide(
                    {**self.request, "kind": kind}, synthetic_approved=True,
                )
                validate_payload("decision-result.schema.json", result)
                self.assertEqual(result["status"], "abstain")
                self.assertEqual(result["distribution"], {})
        self.assertEqual(self.calls, [])

    async def test_rejects_unbound_or_invalid_probability_data(self):
        response = copy.deepcopy(self.response)
        for mutation in (
            {"answer": "SYNTHETIC_PRIVATE_SENTINEL"},
            {"index": True},
            {"probs": {"confirm": 0.8, "clarify": 0.3}},
            {"probs": {"confirm": True, "clarify": 0}},
            {"probs": {"confirm": 0.8, "other": 0.2}},
            {"probs": {"confirm": float("nan"), "clarify": 0.2}},
            {"probs": {"confirm": 0.2, "clarify": 0.8}},
        ):
            with self.subTest(keys=tuple(mutation)):
                self.response = {**response, **mutation}
                result = await self.experiment.decide(self.request, synthetic_approved=True)
                validate_payload("decision-result.schema.json", result)
                self.assertEqual(result["status"], "abstain")
                self.assertEqual(result["limitations"], ["invalid_provider_result"])
        self.assertEqual(len(self.calls), 7)

    async def test_invalid_request_stops_before_transport(self):
        request = {**self.request, "options": ["confirm", "confirm"]}
        result = await self.experiment.decide(request, synthetic_approved=True)
        validate_payload("decision-result.schema.json", result)
        self.assertEqual(result["status"], "error")
        self.assertEqual(self.calls, [])

    async def test_unavailable_transport_is_sanitized_without_retry(self):
        async def unavailable(path, payload):
            self.calls.append((path, payload))
            raise RuntimeError("SYNTHETIC_PRIVATE_TRANSPORT_SENTINEL")

        result = await AnyJevExperiment("synthetic-tacit-v1", unavailable).decide(
            self.request, synthetic_approved=True,
        )
        validate_payload("decision-result.schema.json", result)
        self.assertEqual((result["status"], result["limitations"]), ("abstain", ["provider_unavailable"]))
        self.assertEqual(len(self.calls), 1)
        self.assertNotIn("SYNTHETIC_PRIVATE_TRANSPORT_SENTINEL", str(result))

    async def test_rejects_oversized_or_unencodable_state_before_transport(self):
        for state, reason in (
            ("x" * 65_536, "request_too_large"),
            ("\ud800", "invalid_request"),
        ):
            with self.subTest(reason=reason):
                result = await self.experiment.decide(
                    {**self.request, "state": state}, synthetic_approved=True,
                )
                self.assertEqual(result["limitations"], [reason])
        self.assertEqual(len(self.calls), 0)

    async def test_timeout_does_not_wait_for_uncooperative_transport(self):
        cancelled = asyncio.Event()
        release = asyncio.Event()
        completed = asyncio.Event()

        async def slow(path, payload):
            self.calls.append((path, payload))
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                cancelled.set()
                await release.wait()
            finally:
                completed.set()
            return self.response

        bounded = AnyJevExperiment(
            "synthetic-tacit-v1", slow, budget=Budget(timeout_seconds=0.08),
        )
        try:
            result = await asyncio.wait_for(bounded.decide(self.request, synthetic_approved=True), 1)
            self.assertEqual(result["status"], "abstain")
            self.assertEqual(result["limitations"], ["provider_unavailable"])
            await asyncio.wait_for(cancelled.wait(), 1)
            self.assertFalse(completed.is_set())
        finally:
            release.set()
            if self.calls:
                await asyncio.wait_for(completed.wait(), 1)
