import json
import re
from collections.abc import Awaitable, Callable
from datetime import datetime
from decimal import Decimal
from typing import Any

from evaluations.jev_numeric import finite_number, numeric_question, read_numeric_answer
from services.runtime.anyjev import _utf8_size
from services.runtime.decision_gateway import (
    DecisionCapabilities, DecisionLease, DecisionOperation, DecisionPin, PreparedDecision, _bounded_choice,
    _execute_bound_decision, _result,
)
from services.runtime.harness import _unique_keys, _utc_now
from starter.contracts import validate_payload


SYSTEM_ONE_URL = "https://api.typesafe.ai/v1/systemone"
OPERATIONS = frozenset({DecisionOperation.CHOICE})
STRUCTURED_OPERATIONS = frozenset({DecisionOperation.SCORE, DecisionOperation.NOUL})
_QUESTION = "assessment"
_MAX_CHOICES = 26
_MAX_SCORE_LEVELS = 10


def typesafe_jev_pin(model_revision: str) -> DecisionPin:
    if (
        not isinstance(model_revision, str)
        or re.fullmatch(r"jev-[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}", model_revision) is None
    ):
        raise ValueError("TypeSafe requires a versioned Jev model ID")
    return DecisionPin("typesafe-system-one", model_revision, SYSTEM_ONE_URL, is_cloud=True)


def typesafe_choice_capabilities(model_revision: str) -> DecisionCapabilities:
    return DecisionCapabilities(typesafe_jev_pin(model_revision), OPERATIONS, supports_circuit=True)


def typesafe_structured_capabilities(model_revision: str) -> DecisionCapabilities:
    return DecisionCapabilities(typesafe_jev_pin(model_revision), STRUCTURED_OPERATIONS, supports_circuit=True)

def _probability(value: object) -> float:
    number = finite_number(value)
    if not 0 <= number <= 1:
        raise ValueError("System One probability out of range")
    return float(number)


def _read_response(
    raw: object, pin: DecisionPin, *,
    max_bytes: int, max_input_tokens: int, max_output_tokens: int,
) -> tuple[object, str | None]:
    invalid = None, "invalid_provider_result"
    if not isinstance(raw, bytes):
        return invalid
    if len(raw) > max_bytes:
        return None, "response_too_large"
    try:
        response = json.loads(raw.decode("utf-8"), object_pairs_hook=_unique_keys, parse_float=Decimal)
        if (
            not isinstance(response, dict) or response.keys() != {"model", "answers", "usage"}
            or response["model"] != pin.model_revision
        ):
            return invalid
        usage = response["usage"]
        if not isinstance(usage, dict) or usage.keys() != {"input_tokens", "output_tokens"}:
            return None, "invalid_provider_usage"
        input_tokens, output_tokens = usage["input_tokens"], usage["output_tokens"]
        if type(input_tokens) is not int or input_tokens <= 0 or type(output_tokens) is not int or output_tokens < 0:
            return None, "invalid_provider_usage"
        if input_tokens > max_input_tokens or output_tokens > max_output_tokens:
            return None, "usage_limit_exceeded"
        answers = response["answers"]
        if not isinstance(answers, dict) or answers.keys() != {_QUESTION}:
            return invalid
        return answers[_QUESTION], None
    except (ArithmeticError, RecursionError, TypeError, ValueError):
        return invalid


def _read_choice(answer: object, pin: DecisionPin, criteria: dict[str, str], max_bytes: int) -> dict[str, Any]:
    if not isinstance(answer, dict) or answer.keys() != {"type", "choice", "confidence", "probabilities"}:
        raise ValueError("incorrect System One Choice fields")
    choice, probabilities = answer["choice"], answer["probabilities"]
    if (
        answer["type"] != "choice" or not isinstance(choice, str) or choice not in criteria
        or not isinstance(probabilities, dict) or probabilities.keys() != criteria.keys()
    ):
        raise ValueError("incorrect System One Choice")
    _probability(answer["confidence"])
    distribution = {option: _probability(probabilities[key]) for key, option in criteria.items()}
    normalized = _result(pin, "ok", answer=criteria[choice], distribution=distribution)
    return _bounded_choice(normalized, tuple(criteria.values()), pin, max_bytes)


def _structured_result(
    pin: DecisionPin, status: str, reason: str | None = None, *, answer: dict[str, Any] | None = None,
) -> dict[str, Any]:
    return {
        "status": status,
        "answer": answer,
        "provider": pin.provider_id,
        "model_revision": pin.model_revision,
        "limitations": [] if reason is None else [reason],
    }


def _read_structured(
    answer: object, request: dict[str, Any], pin: DecisionPin, max_bytes: int,
) -> dict[str, Any]:
    fields = (
        {"type", "score", "confidence", "legend", "probabilities"}
        if request["kind"] == DecisionOperation.SCORE else {"type", "noul"}
    )
    if not isinstance(answer, dict) or answer.keys() != fields:
        raise ValueError("incorrect System One numeric fields")
    output = _structured_result(pin, "ok", answer=read_numeric_answer(answer, request))
    validate_payload("structured-decision-result.schema.json", output)
    if _utf8_size(output) > max_bytes:
        return _structured_result(pin, "abstain", "response_too_large")
    return output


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
    return await _execute_typesafe(
        raw, owner_id=owner_id, authorized_lease=authorized_lease, capabilities=typesafe_choice_capabilities(model_revision),
        transport=transport, max_input_tokens=max_input_tokens, max_output_tokens=max_output_tokens,
        clock=clock, result=_result,
    )


async def execute_typesafe_structured(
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
    """Execute a synthetic numeric fixture with one injected, non-retrying transport attempt."""
    return await _execute_typesafe(
        raw, owner_id=owner_id, authorized_lease=authorized_lease,
        capabilities=typesafe_structured_capabilities(model_revision), transport=transport,
        max_input_tokens=max_input_tokens, max_output_tokens=max_output_tokens, clock=clock, result=_structured_result,
    )


async def _execute_typesafe(
    raw: bytes, *, owner_id: str, authorized_lease: Callable[[], DecisionLease | None],
    capabilities: DecisionCapabilities, transport: Callable[[str, bytes], Awaitable[bytes]],
    max_input_tokens: int, max_output_tokens: int, clock: Callable[[], datetime],
    result: Callable[[DecisionPin, str, str], dict[str, Any]],
) -> dict[str, Any]:
    pin = capabilities.pin
    if any(type(limit) is not int or limit <= 0 for limit in (max_input_tokens, max_output_tokens)):
        raise ValueError("invalid System One token limits")

    def prepare(operation: DecisionOperation, request: dict[str, Any], lease: DecisionLease) -> PreparedDecision:
        criteria = None
        if operation == DecisionOperation.CHOICE:
            validate_payload("decision.schema.json", request)
            options = request["options"]
            if not request["question"].strip() or any(not option.strip() for option in options):
                raise ValueError("blank question or option")
            if len(options) > _MAX_CHOICES:
                return result(pin, "abstain", "unsupported_decision")
            criteria = {f"option_{index:02d}": option for index, option in enumerate(options, 1)}
            question = {"type": "choice", "instructions": request["question"], "criteria": criteria}
        else:
            validate_payload("structured-decision.schema.json", request)
            if operation == DecisionOperation.SCORE and len(request["levels"]) > _MAX_SCORE_LEVELS:
                return result(pin, "abstain", "unsupported_decision")
            question = numeric_question(request)
        if lease.spend is None or lease.spend.maximum_usd is None:
            return result(pin, "blocked", "decision_cost_unbounded")
        if lease.spend.maximum_usd == 0:
            return result(pin, "blocked", "decision_cost_budget_exhausted")

        wire = json.dumps({
            "model": pin.model_revision,
            "state": request["state"],
            "questions": {_QUESTION: question},
        }, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode("utf-8")
        if len(wire) > lease.budget.max_request_bytes:
            return result(pin, "error", "request_too_large")

        async def dispatch() -> dict[str, Any]:
            reply = await transport(pin.endpoint, wire)
            answer, reason = _read_response(
                reply, pin, max_bytes=lease.budget.max_response_bytes,
                max_input_tokens=max_input_tokens, max_output_tokens=max_output_tokens,
            )
            if reason is not None:
                return result(pin, "abstain", reason)
            try:
                if criteria is not None:
                    return _read_choice(answer, pin, criteria, lease.budget.max_response_bytes)
                return _read_structured(answer, request, pin, lease.budget.max_response_bytes)
            except (ArithmeticError, RecursionError, TypeError, ValueError):
                return result(pin, "abstain", "invalid_provider_result")

        return dispatch

    return await _execute_bound_decision(
        raw, owner_id=owner_id, authorized_lease=authorized_lease, capabilities=capabilities, prepare=prepare,
        result=lambda status, reason: result(pin, status, reason), clock=clock,
    )
