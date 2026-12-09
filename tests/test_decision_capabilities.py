import hashlib
import json
import unittest
from datetime import datetime, timedelta, timezone
from decimal import Decimal
from functools import partial
from unittest.mock import AsyncMock

from evaluations.decision_routes import openrouter_jev_choice_route
from evaluations.openrouter_decision import openrouter_decision_port
from evaluations.structured_decision import OPENROUTER_JEV_CAPABILITIES, execute_structured_decision
from evaluations.typesafe_decision import (
    execute_typesafe_choice, execute_typesafe_structured, typesafe_choice_capabilities,
    typesafe_structured_capabilities,
)
from services.runtime.anyjev import AnyJevExperiment
from services.runtime.decision_gateway import (
    DecisionAccountBudget, DecisionCircuit, DecisionLease, DecisionOperation, DecisionSpendGrant,
    anyjev_choice_route, execute_decision,
)
from services.runtime.harness import Authority
from starter.guards import ContextBinding


NOW = datetime(2026, 12, 9, tzinfo=timezone.utc)
STATE = "Synthetic conversation"
REVISION = "jev-1.14.0"
CHOICE = {"kind": "choice", "question": "Which action fits?", "options": ["Reply", "Clarify"]}
SCORE = {"kind": "score", "question": "Is the context complete?", "levels": ["Missing", "Grounded"]}
NOUL = {"kind": "noul", "question": "Is the time explicit?"}
REQUESTS = {
    DecisionOperation.CHOICE: CHOICE,
    DecisionOperation.YES_NO: {**CHOICE, "kind": "yes_no"},
    DecisionOperation.SCORE: SCORE,
    DecisionOperation.NOUL: NOUL,
    DecisionOperation.BATCH: {"kind": "batch", "questions": {"choice": CHOICE, "score": SCORE, "noul": NOUL}},
    DecisionOperation.STRUCTURED_EVALUATION: {"kind": "structured_evaluation", "question": "Review the context"},
}


class DecisionCapabilitiesTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.transport = AsyncMock(side_effect=RuntimeError("synthetic transport failure"))
        self.local = anyjev_choice_route(AnyJevExperiment("synthetic-tacit-v1", self.transport))
        self.legacy = openrouter_jev_choice_route(
            openrouter_decision_port(self.transport, authorize=lambda: True),
        )

    def run_request(self, adapter, capabilities, operation, *, account=None, authorized=True, circuit=False):
        raw = json.dumps({**REQUESTS[operation], "state": STATE}).encode()
        digest = hashlib.sha256(raw).hexdigest()
        pin = capabilities.pin
        authority = Authority(
            "owner", ContextBinding("chat", "session", 1, 1, False), "synthetic",
            NOW + timedelta(seconds=10), frozenset({pin.provider_id}), True, False,
        )
        maximum = Decimal("0.006")
        account = account if account is not None else DecisionAccountBudget("owner", maximum)
        lease = DecisionLease(
            authority, pin, digest, synthetic_approved=True,
            spend=DecisionSpendGrant(account, pin, digest, maximum),
            circuit=DecisionCircuit(pin, failure_limit=1, cooldown_seconds=1) if circuit else None,
        )
        return adapter(raw, owner_id="owner", authorized_lease=lambda: lease if authorized else None, clock=lambda: NOW)

    async def test_discovery_matches_dispatch_for_every_known_operation(self):
        cases = (
            (self.local.capabilities, partial(execute_decision, route=self.local),
             "synthetic-tacit-v1", {DecisionOperation.CHOICE}, True),
            (self.legacy.capabilities, partial(execute_decision, route=self.legacy),
             "typesafe/jev-1.14", {DecisionOperation.CHOICE}, False),
            (OPENROUTER_JEV_CAPABILITIES, partial(execute_structured_decision, transport=self.transport),
             "typesafe/jev-1.14-20261014", {DecisionOperation.SCORE, DecisionOperation.NOUL, DecisionOperation.BATCH}, True),
            (typesafe_choice_capabilities(REVISION),
             partial(execute_typesafe_choice, model_revision=REVISION, transport=self.transport),
             REVISION, {DecisionOperation.CHOICE}, True),
            (typesafe_structured_capabilities(REVISION),
             partial(execute_typesafe_structured, model_revision=REVISION, transport=self.transport),
             REVISION, {DecisionOperation.SCORE, DecisionOperation.NOUL}, True),
        )

        for capabilities, adapter, revision, expected_operations, supports_circuit in cases:
            self.assertEqual(capabilities.operations, expected_operations)
            self.assertEqual(capabilities.pin.model_revision, revision)
            self.assertEqual(capabilities.supports_circuit, supports_circuit)
            for operation in DecisionOperation:
                with self.subTest(pin=capabilities.pin, operation=operation, operations=expected_operations):
                    self.transport.reset_mock()
                    outcome = await self.run_request(adapter, capabilities, operation)
                    self.assertEqual(outcome["model_revision"], revision)
                    self.assertEqual(outcome["status"], "abstain")
                    if operation in expected_operations:
                        self.transport.assert_awaited_once()
                        self.assertEqual(outcome["limitations"], ["provider_unavailable"])
                    else:
                        self.transport.assert_not_awaited()
                        self.assertEqual(outcome["limitations"], ["unsupported_decision"])

    async def test_unsupported_operation_preserves_spend_and_requires_scope(self):
        capabilities = typesafe_choice_capabilities(REVISION)
        adapter = partial(execute_typesafe_choice, model_revision=REVISION, transport=self.transport)
        account = DecisionAccountBudget("owner", Decimal("0.006"))

        blocked = await self.run_request(adapter, capabilities, DecisionOperation.NOUL, authorized=False)
        unsupported = await self.run_request(adapter, capabilities, DecisionOperation.NOUL, account=account)
        self.assertEqual(blocked["limitations"], ["decision_scope_denied"])
        self.assertEqual(unsupported["limitations"], ["unsupported_decision"])
        self.transport.assert_not_awaited()

        supported = await self.run_request(adapter, capabilities, DecisionOperation.CHOICE, account=account)
        self.assertEqual(supported["limitations"], ["provider_unavailable"])
        self.transport.assert_awaited_once()

    async def test_reported_circuit_incompatibility_blocks_before_transport(self):
        self.assertFalse(self.legacy.capabilities.supports_circuit)
        outcome = await self.run_request(
            partial(execute_decision, route=self.legacy), self.legacy.capabilities, DecisionOperation.CHOICE, circuit=True,
        )
        self.assertEqual(outcome["limitations"], ["decision_circuit_unsupported"])
        self.transport.assert_not_awaited()
