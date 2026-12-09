import json
import re
from collections.abc import Awaitable, Callable
from datetime import datetime
from decimal import Decimal
from typing import Any

from services.runtime.decision_gateway import (
    DecisionLease, DecisionOperation, DecisionPin, PreparedDecision, _bounded_choice, _execute_bound_decision, _result,
)
from services.runtime.harness import _unique_keys, _utc_now
from starter.contracts import validate_payload


SYSTEM_ONE_URL = "https://api.typesafe.ai/v1/systemone"
OPERATIONS = frozenset({DecisionOperation.CHOICE})
_QUESTION = "assessment"
_MAX_CHOICES = 26


def typesafe_jev_pin(model_revision: str) -> DecisionPin:
    if (
        not isinstance(model_revision, str)
        or re.fullmatch(r"jev-[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}", model_revision) is None
    ):
        raise ValueError("TypeSafe requires a versioned Jev model ID")
    return DecisionPin("typesafe-system-one", model_revision, SYSTEM_ONE_URL, is_cloud=True)


def _probability(value: object) -> float:
    if type(value) not in (int, Decimal) or not 0 <= value <= 1:
        raise ValueError("System One probability out of range")
    return float(value)


def _read_choice(
    raw: object, pin: DecisionPin, criteria: dict[str, str], *,
    max_bytes: int, max_input_tokens: int, max_output_tokens: int,
) -> dict[str, Any]:
    invalid = _result(pin, "abstain", "invalid_provider_result")
    if not isinstance(raw, bytes):
        return invalid
    if len(raw) > max_bytes:
        return _result(pin, "abstain", "response_too_large")
    try:
        response = json.loads(raw.decode("utf-8"), object_pairs_hook=_unique_keys, parse_float=Decimal)
        if (
            not isinstance(response, dict) or response.keys() != {"model", "answers", "usage"}
            or response["model"] != pin.model_revision
        ):
            return invalid
        usage = response["usage"]
        if not isinstance(usage, dict) or usage.keys() != {"input_tokens", "output_tokens"}:
            return _result(pin, "abstain", "invalid_provider_usage")
        input_tokens, output_tokens = usage["input_tokens"], usage["output_tokens"]
        if type(input_tokens) is not int or input_tokens <= 0 or type(output_tokens) is not int or output_tokens < 0:
            return _result(pin, "abstain", "invalid_provider_usage")
        if input_tokens > max_input_tokens or output_tokens > max_output_tokens:
            return _result(pin, "abstain", "usage_limit_exceeded")
        answers = response["answers"]
        if not isinstance(answers, dict) or answers.keys() != {_QUESTION}:
            return invalid
        answer = answers[_QUESTION]
        if not isinstance(answer, dict) or answer.keys() != {"type", "choice", "confidence", "probabilities"}:
            return invalid
        choice, probabilities = answer["choice"], answer["probabilities"]
        if (
            answer["type"] != "choice" or not isinstance(choice, str) or choice not in criteria
            or not isinstance(probabilities, dict) or probabilities.keys() != criteria.keys()
        ):
            return invalid
        _probability(answer["confidence"])
        distribution = {option: _probability(probabilities[key]) for key, option in criteria.items()}
        normalized = _result(pin, "ok", answer=criteria[choice], distribution=distribution)
        return _bounded_choice(normalized, tuple(criteria.values()), pin, max_bytes)
    except (ArithmeticError, RecursionError, TypeError, ValueError):
        return invalid


async def execute_typesafe_choice(
    raw: bytes,
    *,
    owner_id: str,
    authorized_lease: Callable[[], DecisionLease | None],
    model_revision: str,
    transport: Callable[[str, bytes], Awaitable[bytes]],
    max_input_tokens: int = 4096,
    max_output_tokens: int = 1024,
    clock: Callable[[], datetime] = _utc_now,
) -> dict[str, Any]:
    """Execute a synthetic fixture with one injected, non-retrying transport attempt."""
    pin = typesafe_jev_pin(model_revision)
    if any(type(limit) is not int or limit <= 0 for limit in (max_input_tokens, max_output_tokens)):
        raise ValueError("invalid System One token limits")

    def prepare(request: object, lease: DecisionLease) -> PreparedDecision:
        operation = DecisionOperation(request.get("kind")) if isinstance(request, dict) else None
        if operation is None:
            raise ValueError("missing decision operation")
        if operation not in OPERATIONS:
            return _result(pin, "abstain", "unsupported_decision")
        validate_payload("decision.schema.json", request)
        options = request["options"]
        if not request["question"].strip() or any(not option.strip() for option in options):
            raise ValueError("blank question or option")
        if len(options) > _MAX_CHOICES:
            return _result(pin, "abstain", "unsupported_decision")
        if lease.spend is None or lease.spend.maximum_usd is None:
            return _result(pin, "blocked", "decision_cost_unbounded")
        if lease.spend.maximum_usd == 0:
            return _result(pin, "blocked", "decision_cost_budget_exhausted")

        criteria = {f"option_{index:02d}": option for index, option in enumerate(options, 1)}
        wire = json.dumps({
            "model": pin.model_revision,
            "state": request["state"],
            "questions": {_QUESTION: {"type": "choice", "instructions": request["question"], "criteria": criteria}},
        }, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode("utf-8")
        if len(wire) > lease.budget.max_request_bytes:
            return _result(pin, "error", "request_too_large")

        async def dispatch() -> dict[str, Any]:
            reply = await transport(pin.endpoint, wire)
            return _read_choice(
                reply, pin, criteria, max_bytes=lease.budget.max_response_bytes,
                max_input_tokens=max_input_tokens, max_output_tokens=max_output_tokens,
            )

        return dispatch

    return await _execute_bound_decision(
        raw, owner_id=owner_id, authorized_lease=authorized_lease, pin=pin, prepare=prepare,
        result=lambda status, reason: _result(pin, status, reason), clock=clock, supports_circuit=True,
    )
