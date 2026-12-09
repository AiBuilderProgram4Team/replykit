import json
from collections.abc import Awaitable, Callable
from datetime import datetime
from decimal import Decimal
from typing import Any

from evaluations.openrouter_decision import (
    DECISIONS_PATH, _ENDPOINT, _INPUT_RATE, _PROVIDER_ID, _QUESTION, _answer, _number, _read_response, _usage,
)
from services.runtime.decision_gateway import (
    DecisionLease, DecisionOperation, DecisionPin, PreparedDecision, _execute_bound_decision,
)
from services.runtime.harness import _utc_now
from starter.contracts import validate_payload


OPENROUTER_JEV_PIN = DecisionPin(
    _PROVIDER_ID, "typesafe/jev-1.14-20261014", f"{DECISIONS_PATH}:{_ENDPOINT}", is_cloud=True,
)
OPERATIONS = frozenset({DecisionOperation.SCORE, DecisionOperation.NOUL, DecisionOperation.BATCH})


def _result(
    status: str, reason: str | None = None, *, answer: dict[str, Any] | list[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    return {
        "status": status,
        "answer": answer,
        "provider": OPENROUTER_JEV_PIN.provider_id,
        "model_revision": OPENROUTER_JEV_PIN.model_revision,
        "limitations": [] if reason is None else [reason],
    }


def _choice_criteria(request: dict[str, Any]) -> dict[str, str]:
    return {f"option_{i:02d}": option for i, option in enumerate(request["options"], 1)}


def _wire_question(request: dict[str, Any]) -> dict[str, Any]:
    question: dict[str, Any] = {"type": request["kind"], "instructions": request["question"]}
    if request["kind"] == DecisionOperation.SCORE:
        question["criteria"] = request["levels"]
    elif request["kind"] == DecisionOperation.CHOICE:
        question["criteria"] = _choice_criteria(request)
    elif "criteria" in request:
        question["criteria"] = request["criteria"]
    return question


def _wire(state: str, questions: dict[str, dict[str, Any]]) -> bytes:
    return json.dumps({
        "model": OPENROUTER_JEV_PIN.model_revision,
        "state": state,
        "questions": {key: _wire_question(question) for key, question in questions.items()},
        "provider": {
            "only": [_ENDPOINT],
            "order": [_ENDPOINT],
            "allow_fallbacks": False,
            "zdr": True,
            "data_collection": "deny",
            "max_price": {"prompt": str(_INPUT_RATE), "completion": "0", "request": "0"},
        },
    }, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode("utf-8")


def _read_answer(answer: object, request: dict[str, Any]) -> dict[str, Any] | None:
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


def _batch_result(answers: dict[str, Any], questions: dict[str, dict[str, Any]]) -> dict[str, Any]:
    results = []
    for key, question in questions.items():
        raw_answer = answers[key]
        if question["kind"] == DecisionOperation.CHOICE:
            choice = _answer({"answers": {_QUESTION: raw_answer}}, _choice_criteria(question))
            if choice["status"] != "ok":
                return _result("abstain", "provider_refused")
            distribution = choice["distribution"]
            if list(distribution.values()).count(distribution[choice["answer"]]) > 1:
                return _result("abstain", "decision_ambiguous")
            answer = {"kind": "choice", "choice": choice["answer"], "distribution": distribution}
        else:
            answer = _read_answer(raw_answer, question)
            if answer is None:
                return _result("abstain", "provider_refused")
        results.append({"id": key, "answer": answer})
    return _result("ok", answer=results)


def _verified_result(
    raw: object, questions: dict[str, dict[str, Any]], max_bytes: int, max_input_tokens: int, max_output_tokens: int,
    maximum_batch_usd: Decimal | None,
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
            or usage.cost_credits > _INPUT_RATE * usage.input_tokens / 1_000_000
            or (maximum_batch_usd is not None and usage.cost_credits > maximum_batch_usd)):
        return _result("abstain", "usage_limit_exceeded")
    try:
        answers = response.get("answers")
        if not isinstance(answers, dict) or answers.keys() != questions.keys():
            raise ValueError("incorrect structured answer IDs")
        if maximum_batch_usd is not None:
            result = _batch_result(answers, questions)
            validate_payload("batch-decision-result.schema.json", result)
            return result
        answer = _read_answer(answers[_QUESTION], questions[_QUESTION])
        result = _result("abstain", "provider_refused") if answer is None else _result("ok", answer=answer)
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

    def prepare(request: object, lease: DecisionLease) -> PreparedDecision:
        operation = DecisionOperation(request.get("kind")) if isinstance(request, dict) else None
        if operation is None:
            raise ValueError("missing structured operation")
        if operation not in OPERATIONS:
            return _result("abstain", "unsupported_decision")
        maximum_batch_usd = None
        if operation == DecisionOperation.BATCH:
            validate_payload("batch-decision.schema.json", request)
            questions = request["questions"]
            if lease.spend is None or lease.spend.maximum_usd is None:
                return _result("blocked", "decision_cost_unbounded")
            maximum_batch_usd = lease.spend.maximum_usd
            if maximum_batch_usd == 0:
                return _result("blocked", "decision_cost_budget_exhausted")
        else:
            validate_payload("structured-decision.schema.json", request)
            questions = {_QUESTION: request}
        wire = _wire(request["state"], questions)
        if len(wire) > lease.budget.max_request_bytes:
            return _result("error", "request_too_large")

        async def dispatch() -> dict[str, Any]:
            reply = await transport(DECISIONS_PATH, wire)
            return _verified_result(
                reply, questions, lease.budget.max_response_bytes, max_input_tokens, max_output_tokens,
                maximum_batch_usd,
            )

        return dispatch

    return await _execute_bound_decision(
        raw, owner_id=owner_id, authorized_lease=authorized_lease, pin=OPENROUTER_JEV_PIN,
        prepare=prepare, result=_result, clock=clock, supports_circuit=True,
    )
