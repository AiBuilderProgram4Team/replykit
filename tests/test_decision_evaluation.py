import asyncio
import hashlib
import json
import unittest
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from unittest.mock import AsyncMock

from services.runtime.decision_evaluation import execute_local_evaluation
from services.runtime.decision_gateway import DecisionLease, DecisionPin
from services.runtime.harness import Authority, Budget
from starter.contracts import validate_payload
from starter.guards import ContextBinding


NOW = datetime(2026, 12, 11, tzinfo=timezone.utc)
PIN = DecisionPin("fixture-local-model", "synthetic-v1", "local:structured-output")
REQUEST = {
    "kind": "structured_evaluation",
    "claim": "The meeting starts at eight.",
    "evidence": [{"id": "a", "text": "The meeting starts at eight."}, {"id": "b", "text": "I will be there."}],
}


class LocalDecisionEvaluationTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.transport = AsyncMock(return_value=(PIN.model_revision, b'{"verdict":"supported","evidence_refs":["a"]}'))
        self.lease = self.grant(REQUEST)

    @staticmethod
    def encode(request):
        return json.dumps(request, ensure_ascii=False).encode()

    def grant(self, request, budget=Budget()):
        authority = Authority(
            "owner", ContextBinding("chat", "session", 1, 0, True), "synthetic",
            NOW + timedelta(seconds=10), frozenset({PIN.provider_id}), False, False,
        )
        return DecisionLease(authority, PIN, hashlib.sha256(self.encode(request)).hexdigest(), budget,
                             synthetic_approved=True)

    async def run_evaluation(self, request=REQUEST, owner="owner", pin=PIN):
        outcome = await execute_local_evaluation(
            self.encode(request), owner_id=owner, authorized_lease=lambda: self.lease,
            pin=pin, transport=self.transport, clock=lambda: NOW,
        )
        validate_payload("decision-evaluation-result.schema.json", outcome)
        return outcome

    async def test_bound_local_grounding_uses_only_the_selected_evidence_and_one_dispatch(self):
        outcome = await self.run_evaluation()
        self.assertEqual(outcome["status"], "ok")
        self.assertEqual(outcome["answer"], {"verdict": "supported", "evidence_refs": ["a"]})
        self.assertEqual(outcome["model_revision"], PIN.model_revision)
        self.transport.assert_awaited_once_with(PIN, REQUEST["claim"], tuple((row["id"], row["text"]) for row in REQUEST["evidence"]))
        self.assertEqual((await self.run_evaluation())["limitations"], ["decision_budget_exhausted"])
        self.transport.assert_awaited_once()

    async def test_only_supported_evidence_can_be_cited_and_uncertainty_abstains(self):
        for wire, limitation in (
            (b'{"verdict":"supported","evidence_refs":["faked"]}', "invalid_provider_result"),
            (b'{"verdict":"supported","evidence_refs":[]}', "invalid_provider_result"),
            (b'{"verdict":"supported","evidence_refs":["a"],"confidence":1}', "invalid_provider_result"),
            (b'{"verdict":"unsupported","evidence_refs":["a","a"]}', "invalid_provider_result"),
            (b'{"verdict":"uncertain","evidence_refs":["a"]}', "evaluation_uncertain"),
        ):
            with self.subTest(wire=wire):
                self.lease = self.grant(REQUEST)
                self.transport.return_value = (PIN.model_revision, wire)
                outcome = await self.run_evaluation()
                self.assertEqual(outcome["status"], "abstain")
                self.assertIsNone(outcome["answer"])
                self.assertEqual(outcome["limitations"], [limitation])

    async def test_drift_and_response_byte_limit_fail_closed(self):
        self.transport.return_value = ("another-version", self.transport.return_value[1])
        self.assertEqual((await self.run_evaluation())["limitations"], ["invalid_provider_result"])
        self.lease = self.grant(REQUEST, Budget(max_response_bytes=12))
        self.transport.return_value = (PIN.model_revision, b'{"verdict":"supported","evidence_refs":["a"]}')
        self.assertEqual((await self.run_evaluation())["limitations"], ["response_too_large"])

    async def test_invalid_request_and_scope_disagreements_do_not_dispatch(self):
        invalid = REQUEST | {"evidence": [*REQUEST["evidence"], {"id": "a", "text": "Another line"}]}
        self.lease = self.grant(invalid)
        self.assertEqual((await self.run_evaluation(invalid))["status"], "error")
        self.lease = self.grant(REQUEST)
        self.assertEqual((await self.run_evaluation(REQUEST | {"claim": "Changed"}))["status"], "blocked")
        self.assertEqual((await self.run_evaluation(owner="other"))["status"], "blocked")
        cloud = replace(PIN, is_cloud=True)
        self.lease = replace(self.lease, pin=cloud, authority=replace(self.lease.authority, allow_cloud=True))
        self.assertEqual((await self.run_evaluation(pin=cloud))["status"], "blocked")
        self.transport.assert_not_awaited()

    async def test_revocation_while_the_model_runs_drops_the_assessment(self):
        started = asyncio.Event()
        release = asyncio.Event()

        async def evaluate(*_):
            started.set()
            await release.wait()
            return self.transport.return_value

        self.transport.side_effect = evaluate
        task = asyncio.create_task(self.run_evaluation())
        await asyncio.wait_for(started.wait(), timeout=2)
        self.lease = None
        release.set()
        self.assertEqual((await task)["status"], "blocked")

    async def test_a_remote_endpoint_cannot_be_advertised_as_local(self):
        remote = replace(PIN, endpoint="https://fixture.invalid/model")
        self.lease = replace(self.lease, pin=remote)
        self.assertEqual((await self.run_evaluation(pin=remote))["status"], "blocked")
        self.transport.assert_not_awaited()
