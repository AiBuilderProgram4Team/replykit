import copy
import json
import shutil
import tempfile
import unittest
from pathlib import Path

from starter.contracts import ContractViolation, check_contracts, validate_payload


ROOT = Path(__file__).resolve().parents[1]
CONTRACTS = ROOT / "specs" / "contracts"
EXECUTE_FIXTURE = ROOT / "tests" / "fixtures" / "contracts" / "execute.json"


class ContractTests(unittest.TestCase):
    def setUp(self):
        self.exchange = json.loads(EXECUTE_FIXTURE.read_text(encoding="utf-8"))

    def test_contract_documents_and_references(self):
        check_contracts()

    def test_producer_and_consumer_accept_wire_fixtures(self):
        for name in ("request", "result"):
            with self.subTest(name=name):
                wire = json.dumps(self.exchange[name], allow_nan=False)
                validate_payload(f"{name}.schema.json", json.loads(wire))

    def test_request_rejects_invalid_nested_context(self):
        request = self.exchange["request"]
        request["context"]["history_complete"] = True
        with self.assertRaises(ContractViolation):
            validate_payload("request.schema.json", request)

    def test_request_rejects_invalid_date_times(self):
        for value in (
            "2026-01-01T12:05:00",
            "2026-02-30T12:05:00Z",
            "2026-01-01 12:05:00Z",
            "2026-01-01T12:05:00Z\n",
        ):
            with self.subTest(value=value):
                request = copy.deepcopy(self.exchange["request"])
                request["expires_at"] = value
                with self.assertRaises(ContractViolation):
                    validate_payload("request.schema.json", request)

    def test_policy_rejection_exposes_no_payload_text(self):
        request = self.exchange["request"]
        sentinel = "SYNTHETIC_PRIVATE_SENTINEL"
        request["policy"]["allow_external_tools"] = sentinel
        with self.assertRaises(ContractViolation) as error:
            validate_payload("request.schema.json", request)
        self.assertNotIn(sentinel, str(error.exception))
        self.assertIsNone(error.exception.__cause__)
        self.assertIsNone(error.exception.__context__)

    def test_result_rejects_malformed_candidate(self):
        result = self.exchange["result"]
        del result["candidates"][0]["strategy"]
        with self.assertRaises(ContractViolation):
            validate_payload("result.schema.json", result)

    def test_decision_distribution_rejects_nonfinite_wire_number(self):
        decision_result = {
            "status": "ok",
            "answer": "ask",
            "distribution": {"ask": float("nan")},
            "provider": "synthetic",
            "model_revision": "synthetic-revision-1",
            "limitations": [],
        }
        with self.assertRaises(ContractViolation):
            validate_payload("decision-result.schema.json", decision_result)

    def test_decision_distribution_rejects_nonstring_json_key(self):
        decision_result = {
            "status": "ok",
            "answer": None,
            "distribution": {0: 1.0},
            "provider": "synthetic",
            "model_revision": "synthetic-revision-1",
            "limitations": [],
        }
        with self.assertRaises(ContractViolation):
            validate_payload("decision-result.schema.json", decision_result)

    def test_missing_standalone_schema_fails_integrity_check(self):
        for name in ("event.schema.json", "skill.schema.json"):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as temporary:
                directory = Path(temporary) / "contracts"
                shutil.copytree(CONTRACTS, directory)
                (directory / name).unlink()
                with self.assertRaises(ContractViolation):
                    check_contracts(directory)

    def test_unknown_contract_names_fail_closed(self):
        with self.assertRaises(ContractViolation):
            validate_payload("unknown.schema.json", self.exchange["request"])

    def test_invalid_schema_cannot_pass_integrity_check(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary) / "contracts"
            shutil.copytree(CONTRACTS, directory)
            path = directory / "context.schema.json"
            schema = json.loads(path.read_text(encoding="utf-8"))
            schema["properties"]["messages"]["maxItems"] = "two hundred"
            path.write_text(json.dumps(schema), encoding="utf-8")
            with self.assertRaises(ContractViolation):
                check_contracts(directory)

    def test_openapi_refs_fail_closed_for_invalid_targets(self):
        for reference in (
            "./missing.schema.json",
            "./request.schema.json#/missing",
            "https://example.invalid/request.schema.json",
            "../request.schema.json",
            "./result.schema.json",
        ):
            with self.subTest(reference=reference), tempfile.TemporaryDirectory() as temporary:
                directory = Path(temporary) / "contracts"
                shutil.copytree(CONTRACTS, directory)
                path = directory / "openapi.yaml"
                source = path.read_text(encoding="utf-8")
                path.write_text(source.replace("./request.schema.json", reference), encoding="utf-8")
                with self.assertRaises(ContractViolation):
                    check_contracts(directory)

    def test_schema_ref_with_missing_pointer_fails_even_before_payload_validation(self):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary) / "contracts"
            shutil.copytree(CONTRACTS, directory)
            path = directory / "request.schema.json"
            schema = json.loads(path.read_text(encoding="utf-8"))
            schema["properties"]["context"]["$ref"] = "context.schema.json#/missing"
            path.write_text(json.dumps(schema), encoding="utf-8")
            with self.assertRaises(ContractViolation):
                check_contracts(directory)

    def test_schema_refs_require_a_repository_relative_schema_target(self):
        for reference in (
            "context.schema.json#/$schema",
            "https://contracts.invalid/specs/context.schema.json",
            "openapi.yaml",
        ):
            with self.subTest(reference=reference), tempfile.TemporaryDirectory() as temporary:
                directory = Path(temporary) / "contracts"
                shutil.copytree(CONTRACTS, directory)
                path = directory / "request.schema.json"
                schema = json.loads(path.read_text(encoding="utf-8"))
                schema["properties"]["context"]["$ref"] = reference
                path.write_text(json.dumps(schema), encoding="utf-8")
                with self.assertRaises(ContractViolation):
                    check_contracts(directory)

    def test_schema_refs_reject_rebasing_and_dynamic_refs(self):
        for context in (
            {"$id": "scoped/", "$ref": "context.schema.json"},
            {"$dynamicRef": "context.schema.json"},
        ):
            with self.subTest(context=context), tempfile.TemporaryDirectory() as temporary:
                directory = Path(temporary) / "contracts"
                shutil.copytree(CONTRACTS, directory)
                path = directory / "request.schema.json"
                schema = json.loads(path.read_text(encoding="utf-8"))
                schema["properties"]["context"] = context
                path.write_text(json.dumps(schema), encoding="utf-8")
                with self.assertRaises(ContractViolation):
                    check_contracts(directory)
