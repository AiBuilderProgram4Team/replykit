from decimal import Context, Decimal, ROUND_HALF_EVEN, localcontext
from typing import Any


JEV_DECIMAL_CONTEXT = Context(prec=28, rounding=ROUND_HALF_EVEN)


def finite_number(value: object) -> Decimal:
    if type(value) not in (int, Decimal):
        raise ValueError("invalid Jev number")
    number = Decimal(value)
    if not number.is_finite():
        raise ValueError("nonfinite Jev number")
    return number


def numeric_question(request: dict[str, Any]) -> dict[str, Any]:
    question = {"type": request["kind"], "instructions": request["question"]}
    if request["kind"] == "score":
        question["criteria"] = request["levels"]
    elif "criteria" in request:
        question["criteria"] = request["criteria"]
    return question


def read_numeric_answer(answer: object, request: dict[str, Any]) -> dict[str, Any] | None:
    if answer == {"type": "refusal"}:
        return None
    if not isinstance(answer, dict) or answer.get("type") != request["kind"]:
        raise ValueError("unexpected structured answer")
    if "confidence" in answer and not 0 <= finite_number(answer["confidence"]) <= 1:
        raise ValueError("invalid confidence")

    if request["kind"] == "noul":
        probability = finite_number(answer.get("noul"))
        if answer.keys() - {"type", "noul", "confidence"} or not 0 <= probability <= 1:
            raise ValueError("invalid binary probability")
        return {"kind": "noul", "probability_true": float(probability)}

    levels = {str(index): level for index, level in enumerate(request["levels"])}
    buckets = answer.get("probabilities")
    score = finite_number(answer.get("score"))
    if (
        answer.keys() - {"type", "score", "legend", "probabilities", "confidence"}
        or not 0 <= score <= len(levels) - 1
        or not isinstance(buckets, dict) or buckets.keys() != levels.keys()
        or ("legend" in answer and answer["legend"] != levels)
    ):
        raise ValueError("invalid score scale")
    probabilities = [finite_number(buckets[index]) for index in levels]
    if any(not 0 <= p <= 1 for p in probabilities):
        raise ValueError("invalid bucket probabilities")
    with localcontext(JEV_DECIMAL_CONTEXT):
        if abs(sum(probabilities) - 1) > Decimal("0.000001"):
            raise ValueError("invalid bucket probabilities")
        expected_score = sum(index * p for index, p in enumerate(probabilities))
        if abs(score - expected_score) > Decimal("0.005"):
            raise ValueError("score disagrees with its bucket probabilities")
    return {"kind": "score", "score": float(score), "probabilities": list(map(float, probabilities))}
