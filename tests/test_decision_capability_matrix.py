import io
import json
import unittest
from contextlib import redirect_stdout

from evaluations.decision_capabilities import (
    ContractTransport, build_bindings, capability_matrix, evaluate_bindings, main,
)
from services.runtime.decision_gateway import DecisionOperation


BINDINGS = (
    "anyjev-tacit",
    "openrouter-choice",
    "openrouter-jev",
    "typesafe-choice",
    "typesafe-numeric",
)


class DecisionCapabilityMatrixTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.transport = ContractTransport()
        self.bindings = build_bindings(self.transport)

    def test_matrix_reports_every_binding_and_every_operation(self):
        rows = capability_matrix(self.bindings)
        self.assertEqual([row["binding"] for row in rows], list(BINDINGS))
        for binding, row in zip(self.bindings, rows):
            with self.subTest(binding=binding.name):
                self.assertEqual(row["provider"], binding.capabilities.pin.provider_id)
                self.assertEqual(row["model_revision"], binding.capabilities.pin.model_revision)
                self.assertEqual(row["endpoint"], binding.capabilities.pin.endpoint)
                self.assertEqual(row["cloud"], binding.capabilities.pin.is_cloud)
                self.assertEqual(row["circuit"], binding.capabilities.supports_circuit)
                self.assertEqual(set(row["operations"]), {operation.value for operation in DecisionOperation})
                self.assertEqual(
                    sum(row["operations"].values()), len(binding.capabilities.operations),
                )

    def test_cloud_and_local_bindings_keep_their_declared_pins(self):
        rows = {row["binding"]: row for row in capability_matrix(self.bindings)}
        self.assertFalse(rows["anyjev-tacit"]["cloud"])
        for name in BINDINGS[1:]:
            self.assertTrue(rows[name]["cloud"])
            self.assertTrue(rows[name]["endpoint"])

    async def test_every_advertised_operation_dispatches_once_and_others_abstain(self):
        report = await evaluate_bindings(self.bindings, self.transport)
        self.assertEqual(report["summary"]["mismatches"], [])
        self.assertEqual(report["summary"]["max_transport_calls"], 1)
        self.assertEqual(report["summary"]["live_calls"], 0)
        self.assertEqual(report["summary"]["probes"], len(self.bindings) * len(DecisionOperation))
        for probe in report["probes"]:
            with self.subTest(binding=probe["binding"], operation=probe["operation"]):
                self.assertEqual(probe["dispatched"], probe["advertised"])
                if probe["advertised"]:
                    self.assertEqual(probe["transport_calls"], 1)
                    self.assertEqual(probe["status"], "abstain")
                    self.assertEqual(probe["limitations"], ["provider_unavailable"])
                else:
                    self.assertEqual(probe["transport_calls"], 0)
                    self.assertEqual(probe["limitations"], ["unsupported_decision"])

    async def test_openrouter_wires_disable_fallback_and_data_collection(self):
        report = await evaluate_bindings(self.bindings, self.transport)
        policies = {policy["binding"]: policy for policy in report["wire_policies"]}
        for name in ("openrouter-choice", "openrouter-jev"):
            with self.subTest(binding=name):
                self.assertIs(policies[name]["allow_fallbacks"], False)
                self.assertEqual(policies[name]["data_collection"], "deny")
                self.assertIs(policies[name]["zdr"], True)
        self.assertEqual(set(policies), {"openrouter-choice", "openrouter-jev"})

    async def test_unsupported_operation_preserves_the_shared_budget(self):
        report = await evaluate_bindings(self.bindings, self.transport)
        self.assertEqual(len(report["budget_checks"]), len(self.bindings))
        for check in report["budget_checks"]:
            with self.subTest(binding=check["binding"]):
                self.assertTrue(check["preserved"])
                self.assertEqual(check["unsupported_transport_calls"], 0)
                self.assertEqual(check["supported_transport_calls"], 1)

    async def test_duplicate_binding_names_are_rejected_before_dispatch(self):
        with self.assertRaisesRegex(ValueError, "duplicate binding"):
            await evaluate_bindings((self.bindings[0], self.bindings[0]), self.transport)

    def test_cli_prints_a_synthetic_contract_report(self):
        output = io.StringIO()
        with redirect_stdout(output):
            code = main([])
        self.assertEqual(code, 0)
        report = json.loads(output.getvalue())
        self.assertEqual(report["origin"], "synthetic_contract_evaluation")
        self.assertFalse(report["release_evidence"])
        self.assertEqual(report["summary"]["mismatches"], [])
        self.assertEqual(report["summary"]["max_transport_calls"], 1)
