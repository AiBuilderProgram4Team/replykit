import io
import json
import unittest
from contextlib import redirect_stdout
from dataclasses import replace
from unittest.mock import patch

from evaluations.decision_capabilities import (
    ContractTransport, build_bindings, capability_matrix, evaluate_bindings, main,
)
from evaluations.openrouter_decision import DECISIONS_PATH
from services.runtime.decision_gateway import DecisionOperation


BINDINGS = (
    "anyjev-tacit",
    "anyjev-decider",
    "openrouter-choice",
    "openrouter-jev",
    "typesafe-choice",
    "typesafe-numeric",
    "local-structured-evaluation",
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
        decider = rows["anyjev-decider"]
        self.assertFalse(decider["cloud"])
        self.assertTrue(decider["circuit"])
        self.assertEqual(decider["model_revision"], "synthetic-decider-v1")
        self.assertEqual(decider["endpoint"], "anyjev.Decider.decide@1ffa57b5287572cd173e1dc83d8a8f2e8dedca00")
        self.assertEqual({name for name, supported in decider["operations"].items() if supported}, {"batch"})
        evaluator = rows["local-structured-evaluation"]
        self.assertFalse(evaluator["cloud"])
        self.assertEqual({name for name, supported in evaluator["operations"].items() if supported}, {"structured_evaluation"})
        for name in ("openrouter-choice", "openrouter-jev", "typesafe-choice", "typesafe-numeric"):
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
        policies = report["wire_policies"]
        self.assertEqual(
            {(policy["binding"], policy.get("operation")) for policy in policies},
            {("openrouter-choice", "choice"), ("openrouter-jev", "score"),
             ("openrouter-jev", "noul"), ("openrouter-jev", "batch")},
        )
        for policy in policies:
            with self.subTest(binding=policy["binding"], operation=policy["operation"]):
                self.assertIs(policy["allow_fallbacks"], False)
                self.assertEqual(policy["data_collection"], "deny")
                self.assertIs(policy["zdr"], True)
                self.assertEqual(policy["only"], ["typesafe/zdr"])
                self.assertEqual(policy["order"], ["typesafe/zdr"])

    async def test_unsupported_operation_preserves_the_shared_budget(self):
        report = await evaluate_bindings(self.bindings, self.transport)
        self.assertEqual(len(report["budget_checks"]), len(self.bindings))
        for check in report["budget_checks"]:
            with self.subTest(binding=check["binding"]):
                self.assertTrue(check["preserved"])
                self.assertEqual(check["wrong_pin_transport_calls"], 0)
                self.assertEqual(check["unsupported_transport_calls"], 0)
                self.assertEqual(check["supported_transport_calls"], 1)
                self.assertEqual(check["exhausted_transport_calls"], 0)

    async def test_decider_batch_uses_one_local_invocation_per_available_reservation(self):
        report = await evaluate_bindings(self.bindings, self.transport)
        decider_calls = [payload for endpoint, payload in self.transport.calls if endpoint.startswith("anyjev.Decider")]
        self.assertEqual(len(decider_calls), 2)
        for call in decider_calls:
            self.assertEqual(call["level"], "L0")
            self.assertEqual(call["require"], "L0")
            self.assertEqual([(question["kind"], question["name"]) for question in call["questions"]],
                             [("choice", "choice"), ("score", "score"), ("noul", "noul")])

    async def test_grounding_evaluation_invokes_only_its_declared_local_endpoint(self):
        report = await evaluate_bindings(self.bindings, self.transport)
        evaluator = self.bindings[-1]
        self.assertEqual(evaluator.name, "local-structured-evaluation")
        calls = [payload for endpoint, payload in self.transport.calls if endpoint == evaluator.capabilities.pin.endpoint]
        self.assertEqual(len(calls), 2)
        self.assertEqual(calls[0], {
            "claim": "The time is explicit.", "evidence": (("line-1", "See you at eight."),),
        })
        self.assertEqual(report["summary"]["dispatched"], 10)

    def test_cli_rejects_wrong_result_pin(self):
        def defective_bindings(transport):
            first, *rest = build_bindings(transport)

            async def execute(raw, get_lease):
                outcome = await first.execute(raw, get_lease)
                if json.loads(raw)["kind"] == "choice" and outcome["status"] == "abstain":
                    return {**outcome, "model_revision": "synthetic-wrong-revision"}
                return outcome

            return (replace(first, execute=execute), *rest)

        output = io.StringIO()
        with patch("evaluations.decision_capabilities.build_bindings", defective_bindings), redirect_stdout(output):
            self.assertEqual(main([]), 1)
        self.assertIn({"binding": "anyjev-tacit", "operation": "choice", "failures": ["result_pin"]},
                      json.loads(output.getvalue())["summary"]["mismatches"])

    def test_cli_rejects_an_adapter_call_to_a_different_endpoint(self):
        class MismatchedEndpointTransport(ContractTransport):
            async def __call__(self, path, payload):
                if path.startswith("https://api.typesafe.ai/"):
                    path = "https://wrong-endpoint.invalid/synthetic"
                return await super().__call__(path, payload)

        output = io.StringIO()
        with patch("evaluations.decision_capabilities.ContractTransport", MismatchedEndpointTransport), redirect_stdout(output):
            self.assertEqual(main([]), 1)
        failures = json.loads(output.getvalue())["summary"]["mismatches"]
        self.assertIn({"binding": "typesafe-choice", "operation": "choice", "failures": ["transport_endpoint"]}, failures)

    def test_cli_identifies_the_failed_lease_gate(self):
        for reason, expected in (
            ("decision_scope_denied", "wrong_pin"),
            ("decision_cost_budget_exhausted", "budget_exhaustion"),
        ):
            with self.subTest(reason=reason):
                def defective_bindings(transport):
                    first, *rest = build_bindings(transport)

                    async def execute(raw, get_lease):
                        outcome = await first.execute(raw, get_lease)
                        if outcome["limitations"] == [reason]:
                            return {**outcome, "status": "abstain"}
                        return outcome

                    return (replace(first, execute=execute), *rest)

                output = io.StringIO()
                with patch("evaluations.decision_capabilities.build_bindings", defective_bindings), redirect_stdout(output):
                    self.assertEqual(main([]), 1)
                self.assertEqual(json.loads(output.getvalue())["summary"]["mismatches"], [
                    {"binding": "anyjev-tacit", "operation": "choice", "failures": [expected]},
                ])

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

    def test_cli_rejects_extra_dispatch_wrong_outcome_and_lost_budget(self):
        for failure, operation in (
            ("transport_calls", "choice"), ("outcome", "yes_no"), ("budget", "yes_no"),
        ):
            with self.subTest(failure=failure):
                def defective_bindings(transport):
                    first, *rest = build_bindings(transport)
                    matching_attempts = 0

                    async def execute(raw, get_lease):
                        nonlocal matching_attempts
                        outcome = await first.execute(raw, get_lease)
                        if json.loads(raw)["kind"] != operation:
                            return outcome
                        matching_attempts += 1
                        if failure == "transport_calls":
                            transport.calls.append(("/synthetic-duplicate", {}))
                        if failure == "outcome":
                            return {**outcome, "status": "blocked"}
                        if failure == "budget" and matching_attempts == 2:
                            lease = get_lease()
                            lease.admission.reserve(lease.spend)
                        return outcome

                    return (replace(first, execute=execute), *rest)

                output = io.StringIO()
                with (
                    patch("evaluations.decision_capabilities.build_bindings", defective_bindings),
                    redirect_stdout(output),
                ):
                    self.assertEqual(main([]), 1)
                mismatches = json.loads(output.getvalue())["summary"]["mismatches"]
                self.assertTrue(any(failure in row["failures"] for row in mismatches))

    def test_cli_rejects_bad_or_missing_policy_in_later_openrouter_operation(self):
        for drop_policy in (False, True):
            with self.subTest(drop_policy=drop_policy):
                class DefectiveBatchTransport(ContractTransport):
                    async def __call__(self, path, payload):
                        if path == DECISIONS_PATH:
                            body = json.loads(payload)
                            if len(body["questions"]) > 1:
                                if drop_policy:
                                    del body["provider"]
                                else:
                                    body["provider"]["zdr"] = False
                                payload = json.dumps(body).encode()
                        return await super().__call__(path, payload)

                output = io.StringIO()
                with (
                    patch("evaluations.decision_capabilities.ContractTransport", DefectiveBatchTransport),
                    redirect_stdout(output),
                ):
                    self.assertEqual(main([]), 1)
                mismatches = json.loads(output.getvalue())["summary"]["mismatches"]
                self.assertEqual(mismatches, [
                    {"binding": "openrouter-jev", "operation": "batch", "failures": ["wire_policy"]},
                ])
