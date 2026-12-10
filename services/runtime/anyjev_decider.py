import math
from collections.abc import Callable
from datetime import datetime
from typing import Any, Protocol

from services.runtime.anyjev import _utf8_size
from services.runtime.decision_gateway import (
    DecisionCapabilities, DecisionLease, DecisionOperation, DecisionPin, PreparedDecision, _execute_bound_decision,
)
from services.runtime.harness import _utc_now
from starter.contracts import validate_payload


_UPSTREAM_REVISION = "1ffa57b5287572cd173e1dc83d8a8f2e8dedca00"
_PIN = DecisionPin("anyjev-decider-experiment", "synthetic-decider-v1", f"anyjev.Decider.decide@{_UPSTREAM_REVISION}")
ANYJEV_DECIDER_CAPABILITIES = DecisionCapabilities(_PIN, frozenset({DecisionOperation.BATCH}), supports_circuit=True)
_LEVEL = "L0"
_MAX_SCORE_LEVELS = 10


class QuestionFactory(Protocol):
    def choice(self, text: str, options: list[str], *, name: str) -> object: ...

    def score(self, text: str, *, levels: list[str], name: str) -> object: ...

    def noul(self, text: str, *, name: str) -> object: ...


class DecisionSet(Protocol):
    def to_dict(self) -> dict[str, Any]: ...


class AsyncDecider(Protocol):
    async def __call__(self, state: str, questions: list[object], *, level: str, require: str) -> DecisionSet: ...


def _result(status: str, reason: str | None = None, *, answer: list[dict[str, Any]] | None = None) -> dict[str, Any]:
    return {
        "status": status,
        "answer": answer,
        "provider": _PIN.provider_id,
        "model_revision": _PIN.model_revision,
        "limitations": [] if reason is None else [reason],
    }


def _bounded_number(value: object, maximum: float = 1) -> float:
    if type(value) not in (int, float) or not 0 <= value <= maximum:
        raise ValueError("invalid bounded number")
    return float(value)


def _normalized_answer(answer: object, question: dict[str, Any]) -> dict[str, Any] | None:
    kind = question["kind"]
    if not isinstance(answer, dict) or answer.get("kind") != kind or answer.get("level") != _LEVEL:
        raise ValueError("invalid calibrated answer")
    confidence = _bounded_number(answer.get("confidence"))
    selected = answer.get("answer")
    if kind == "noul":
        probability = _bounded_number(answer.get("probability"))
        if selected is not (probability >= 0.5) or not math.isclose(confidence, max(probability, 1 - probability)):
            raise ValueError("inconsistent binary answer")
        return {"kind": kind, "probability_true": probability}

    labels = question["options"] if kind == "choice" else question["levels"]
    distribution = answer.get("distribution")
    if not isinstance(distribution, dict) or distribution.keys() != set(labels):
        raise ValueError("unbound labels")
    probabilities = {label: _bounded_number(distribution[label]) for label in labels}
    if not math.isclose(math.fsum(probabilities.values()), 1, rel_tol=0, abs_tol=1e-6):
        raise ValueError("invalid distribution")
    if not math.isclose(confidence, max(probabilities.values())):
        raise ValueError("inconsistent confidence")
    if kind == "choice":
        if not isinstance(selected, str) or selected not in probabilities or probabilities[selected] != max(probabilities.values()):
            raise ValueError("unbound choice")
        if list(probabilities.values()).count(probabilities[selected]) != 1:
            return None
        return {"kind": kind, "choice": selected, "distribution": probabilities}

    score = _bounded_number(answer.get("value"), len(labels) - 1)
    buckets = list(probabilities.values())
    expected_score = math.fsum(index * probability for index, probability in enumerate(buckets))
    if score != _bounded_number(selected, len(labels) - 1) or not math.isclose(score, expected_score, abs_tol=1e-6):
        raise ValueError("inconsistent score")
    return {"kind": kind, "score": score, "probabilities": buckets}


def _verified_result(decisions: DecisionSet, questions: dict[str, Any], max_bytes: int) -> dict[str, Any]:
    try:
        raw = decisions.to_dict()
        if _utf8_size(raw) > max_bytes:
            return _result("abstain", "response_too_large")
        if not isinstance(raw, dict) or raw.get("level") != _LEVEL:
            raise ValueError("invalid result level")
        answers = raw.get("questions")
        if not isinstance(answers, dict) or answers.keys() != questions.keys():
            raise ValueError("unbound question IDs")
        results = []
        for question_id, question in questions.items():
            answer = _normalized_answer(answers[question_id], question)
            if answer is None:
                return _result("abstain", "decision_ambiguous")
            results.append({"id": question_id, "answer": answer})
        result = _result("ok", answer=results)
        if _utf8_size(result) > max_bytes:
            return _result("abstain", "response_too_large")
        validate_payload("batch-decision-result.schema.json", result)
    except (AttributeError, RecursionError, TypeError, ValueError):
        return _result("abstain", "invalid_provider_result")
    return result


async def execute_anyjev_decider_batch(
    raw: bytes,
    *,
    owner_id: str,
    authorized_lease: Callable[[], DecisionLease | None],
    question_factory: QuestionFactory,
    decide: AsyncDecider,
    clock: Callable[[], datetime] = _utc_now,
) -> dict[str, Any]:
    def prepare(_operation: DecisionOperation, request: dict[str, Any], lease: DecisionLease) -> PreparedDecision:
        validate_payload("batch-decision.schema.json", request)
        questions = request["questions"]
        if any(
            "criteria" in question or len(question.get("levels", ())) > _MAX_SCORE_LEVELS
            for question in questions.values()
        ):
            return _result("abstain", "unsupported_decision")

        async def dispatch() -> dict[str, Any]:
            typed_questions = []
            for question_id, question in questions.items():
                text = question["question"]
                match question["kind"]:
                    case "choice":
                        typed = question_factory.choice(text, question["options"], name=question_id)
                    case "score":
                        typed = question_factory.score(text, levels=question["levels"], name=question_id)
                    case "noul":
                        typed = question_factory.noul(text, name=question_id)
                    case _:
                        raise ValueError("unsupported question kind")
                typed_questions.append(typed)
            decisions = await decide(request["state"], typed_questions, level=_LEVEL, require=_LEVEL)
            return _verified_result(decisions, questions, lease.budget.max_response_bytes)

        return dispatch

    return await _execute_bound_decision(
        raw, owner_id=owner_id, authorized_lease=authorized_lease, capabilities=ANYJEV_DECIDER_CAPABILITIES,
        prepare=prepare, result=_result, clock=clock,
    )
