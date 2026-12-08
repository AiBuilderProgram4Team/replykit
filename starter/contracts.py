import json
import math
from functools import cache
from pathlib import Path
from urllib.parse import urljoin

import yaml
from jsonschema import Draft202012Validator, FormatChecker
from jsonschema.exceptions import SchemaError
from referencing import Registry
from referencing.exceptions import Unresolvable
from referencing.jsonschema import DRAFT202012
from rfc3339_validator import validate_rfc3339


CONTRACTS = Path(__file__).resolve().parents[1] / "specs" / "contracts"
BASE_URI = "https://contracts.invalid/specs/"
SCHEMA_DIALECT = "https://json-schema.org/draft/2020-12/schema"
REQUIRED_SCHEMAS = {
    "context.schema.json",
    "decision-result.schema.json",
    "decision.schema.json",
    "event.schema.json",
    "request.schema.json",
    "result.schema.json",
    "skill.schema.json",
}


class ContractViolation(ValueError):
    pass


def _references(value: object):
    if isinstance(value, dict):
        for key, child in value.items():
            if key in ("$ref", "$dynamicRef"):
                yield child
            else:
                yield from _references(child)
    elif isinstance(value, list):
        for child in value:
            yield from _references(child)


def _date_time_valid(value: object) -> bool:
    if not isinstance(value, str):
        return True
    return value == value.strip() and validate_rfc3339(value.upper())


def _load_validators(directory: Path) -> dict[str, Draft202012Validator]:
    try:
        schemas = {
            path.name: json.loads(path.read_text(encoding="utf-8"))
            for path in sorted(directory.glob("*.schema.json"))
        }
        if not REQUIRED_SCHEMAS <= schemas.keys():
            raise ContractViolation("required contract schema missing")
        openapi = yaml.safe_load((directory / "openapi.yaml").read_text(encoding="utf-8"))
        format_checker = FormatChecker()
        format_checker.checks("date-time")(_date_time_valid)
        for schema in schemas.values():
            if schema.get("$schema") != SCHEMA_DIALECT:
                raise ContractViolation("unexpected schema dialect")
            Draft202012Validator.check_schema(schema)

        documents = {**schemas, "openapi.yaml": openapi}
        registry = Registry().with_resources(
            (urljoin(BASE_URI, name), DRAFT202012.create_resource(document))
            for name, document in documents.items()
        )
        for name, document in documents.items():
            resolver = registry.resolver(urljoin(BASE_URI, name))
            for reference in _references(document):
                resolver.lookup(reference)

        operation = openapi["paths"]["/v1/execute"]["post"]
        request_schema = operation["requestBody"]["content"]["application/json"]["schema"]
        result_schema = operation["responses"]["200"]["content"]["application/json"]["schema"]
        endpoint_uri = urljoin(BASE_URI, "openapi.yaml")
        for spec, expected_name in (
            (request_schema, "request.schema.json"),
            (result_schema, "result.schema.json"),
        ):
            if urljoin(endpoint_uri, spec["$ref"]) != urljoin(BASE_URI, expected_name):
                raise ContractViolation("unexpected execute schema binding")
    except ContractViolation:
        raise
    except (AttributeError, KeyError, OSError, SchemaError, TypeError, Unresolvable, ValueError, yaml.YAMLError):
        raise ContractViolation("invalid contract definitions") from None

    return {
        name: Draft202012Validator(
            {"$ref": urljoin(BASE_URI, name)},
            registry=registry,
            format_checker=format_checker,
        )
        for name in schemas
    }


def check_contracts(directory: Path = CONTRACTS) -> None:
    _load_validators(directory)


@cache
def _validators() -> dict[str, Draft202012Validator]:
    return _load_validators(CONTRACTS)


def _is_json_value(value: object) -> bool:
    if isinstance(value, dict):
        return all(isinstance(key, str) and _is_json_value(item) for key, item in value.items())
    if isinstance(value, list):
        return all(_is_json_value(item) for item in value)
    if isinstance(value, float):
        return math.isfinite(value)
    return value is None or isinstance(value, (str, int, bool))


def validate_payload(name: str, payload: object) -> None:
    validator = _validators().get(name)
    if validator is None:
        raise ContractViolation("unknown payload contract")

    try:
        json_value = _is_json_value(payload)
    except RecursionError:
        json_value = False

    if not json_value:
        raise ContractViolation("invalid JSON payload")

    if not validator.is_valid(payload):
        raise ContractViolation("invalid contract payload")
