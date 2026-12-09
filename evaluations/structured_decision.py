import json
from collections.abc import Awaitable, Callable
from datetime import datetime
from decimal import Decimal
from typing import Any

from evaluations.openrouter_decision import (
    DECISIONS_PATH, _ENDPOINT, _INPUT_RATE, _PROVIDER_ID, _QUESTION, _number, _read_response, _usage,
)
from services.runtime.decision_gateway import (
    DecisionLease, DecisionOperation, DecisionPin, PreparedDecision, _execute_bound_decision,
)
from services.runtime.harness import Budget, _utc_now
from starter.contracts import validate_payload


OPENROUTER_JEV_PIN = DecisionPin(
    _PROVIDER_ID, "typesafe/jev-1.14-20261014", f"{DECISIONS_PATH}:{_ENDPOINT}", is_cloud=True,
)
OPERATIONS = frozenset({DecisionOperation.SCORE, DecisionOperation.NOUL})


def _result(status: str, reason: str | None = None, *, answer: dict[str, Any] | None = None) -> dict[str, Any]:
    return {
        "status": status,
        "answer": answer,
        "provider": OPENROUTER_JEV_PIN.provider_id,
        "model_revision": OPENROUTER_JEV_PIN.model_revision,
        "limitations": [] if reason is None else [reason],
    }


def _wire(request: dict[str, Any]) -> bytes:
    question: dict[str, Any] = {"type": request["kind"], "instructions": request["question"]}
    if request["kind"] == DecisionOperation.SCORE:
        question["criteria"] = request["levels"]
    elif "criteria" in request:
        question["criteria"] = request["criteria"]
    return json.dumps({
        "model": OPENROUTER_JEV_PIN.model_revision,
        "state": request["state"],
        "questions": {_QUESTION: question},
        "provider": {
            "only": [_ENDPOINT],
            "order": [_ENDPOINT],
            "allow_fallbacks": False,
            "zdr": True,
            "data_collection": "deny",
            "max_price": {"prompt": str(_INPUT_RATE), "completion": "0", "request": "0"},
        },
    }, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode("utf-8")


def _read_answer(response: dict[str, Any], request: dict[str, Any]) -> dict[str, Any] | None:
    answers = response.get("answers")
    if not isinstance(answers, dict) or answers.keys() != {_QUESTION}:
        raise ValueError("missing structured assessment")
    answer = answers[_QUESTION]
    if answer == {"type": "refusal"}:
        return None
    if not isinstance(answer, dict) or answer.get("type") != request["kind"]:
        raise ValueError("unexpected structured answer")
    if "confidence" in answer and not 0 <= _number(answer["confidence"]) <= 1:
        raise ValueError("invalid confidence")

    if request["kind"] == DecisionOperation.NOUL:
        probability = _number(answer.get("noul"))
        if answer.keys() - {"type", "noul", "confidence"} or not 0 <= probability <= 1:
            raise ValueError("invalid binary probability")
        return {"kind": "noul", "probability_true": float(probability)}

    levels = {str(index): level for index, level in enumerate(request["levels"])}
    buckets = answer.get("probabilities")
    score = _number(answer.get("score"))
    if (
        answer.keys() - {"type", "score", "legend", "probabilities", "confidence"}
        or not 0 <= score <= len(levels) - 1
        or not isinstance(buckets, dict) or buckets.keys() != levels.keys()
        or ("legend" in answer and answer["legend"] != levels)
    ):
        raise ValueError("invalid score scale")
    probabilities = [_number(buckets[index]) for index in levels]
    if (any(not 0 <= p <= 1 for p in probabilities)
            or abs(sum(probabilities) - 1) > Decimal("0.000001")):
        raise ValueError("invalid bucket probabilities")
    expected_score = sum(index * p for index, p in enumerate(probabilities))
    if abs(score - expected_score) > Decimal("0.005"):
        raise ValueError("score disagrees with its bucket probabilities")
    return {"kind": "score", "score": float(score), "probabilities": list(map(float, probabilities))}


def _verified_result(
    raw: object, request: dict[str, Any], max_bytes: int, max_input_tokens: int, max_output_tokens: int,
) -> dict[str, Any]:
    if not isinstance(raw, bytes):
        return _result("abstain", "invalid_provider_result")
    if len(raw) > max_bytes:
        return _result("abstain", "response_too_large")
    try:
        response = _read_response(raw)
        if response["model"] != OPENROUTER_JEV_PIN.model_revision:
            raise ValueError("wrong served revision")
    except (ArithmeticError, RecursionError, ValueError):
        return _result("abstain", "invalid_provider_result")
    try:
        usage = _usage(response)
        if response["usage"].get("is_byok") is not False:
            raise ValueError("unverified managed billing")
    except (ArithmeticError, TypeError, ValueError):
        return _result("abstain", "invalid_provider_usage")
    if (usage.input_tokens > max_input_tokens or usage.output_tokens > max_output_tokens
            or usage.cost_credits > _INPUT_RATE * usage.input_tokens / 1_000_000):
        return _result("abstain", "usage_limit_exceeded")
    try:
        answer = _read_answer(response, request)
        if answer is None:
            return _result("abstain", "provider_refused")
        result = _result("ok", answer=answer)
        validate_payload("structured-decision-result.schema.json", result)
    except (ArithmeticError, RecursionError, ValueError):
        return _result("abstain", "invalid_provider_result")
    return result


async def execute_structured_decision(
    raw: bytes,
    *,
    owner_id: str,
    authorized_lease: Callable[[], DecisionLease | None],
    transport: Callable[[str, bytes], Awaitable[bytes]],
    max_input_tokens: int = 4096,
    max_output_tokens: int = 1024,
    clock: Callable[[], datetime] = _utc_now,
) -> dict[str, Any]:
    if any(type(limit) is not int or limit <= 0 for limit in (max_input_tokens, max_output_tokens)):
        raise ValueError("invalid Decisions token limits")

    def prepare(request: object, budget: Budget) -> PreparedDecision:
        operation = DecisionOperation(request.get("kind")) if isinstance(request, dict) else None
        if operation is None:
            raise ValueError("missing structured operation")
        if operation not in OPERATIONS:
            return _result("abstain", "unsupported_decision")
        validate_payload("structured-decision.schema.json", request)
        wire = _wire(request)
        if len(wire) > budget.max_request_bytes:
            return _result("error", "request_too_large")

        async def dispatch() -> dict[str, Any]:
            reply = await transport(DECISIONS_PATH, wire)
            return _verified_result(reply, request, budget.max_response_bytes, max_input_tokens, max_output_tokens)

        return dispatch

    return await _execute_bound_decision(
        raw, owner_id=owner_id, authorized_lease=authorized_lease, pin=OPENROUTER_JEV_PIN,
        prepare=prepare, result=_result, clock=clock, supports_circuit=True,
    )
