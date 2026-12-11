import re
from collections.abc import Awaitable, Callable
from datetime import datetime
from typing import Any

from services.runtime.decision_gateway import (
    DecisionCapabilities, DecisionLease, DecisionOperation, DecisionPin, PreparedDecision, _execute_bound_decision,
)
from services.runtime.harness import _decode, _utc_now
from starter.contracts import validate_payload


EvaluationTransport = Callable[[DecisionPin, str, tuple[tuple[str, str], ...]], Awaitable[tuple[str, bytes]]]


def local_evaluation_capabilities(pin: DecisionPin) -> DecisionCapabilities:
    if pin.is_cloud or not re.fullmatch(r"local:[a-z0-9][a-z0-9._-]{0,63}", pin.endpoint):
        raise ValueError("structured evaluation requires a local pin")
    return DecisionCapabilities(pin, frozenset({DecisionOperation.STRUCTURED_EVALUATION}), supports_circuit=True)


async def execute_local_evaluation(
    raw: bytes, *, owner_id: str, authorized_lease: Callable[[], DecisionLease | None],
    pin: DecisionPin, transport: EvaluationTransport, clock: Callable[[], datetime] = _utc_now,
) -> dict[str, Any]:
    def result(status: str, reason: str | None = None, *, answer: dict[str, Any] | None = None) -> dict[str, Any]:
        return {
            "status": status, "answer": answer, "provider": pin.provider_id, "model_revision": pin.model_revision,
            "limitations": [] if reason is None else [reason],
        }

    try:
        capabilities = local_evaluation_capabilities(pin)
    except ValueError:
        return result("blocked", "decision_scope_denied")

    def prepare(_operation: DecisionOperation, request: dict[str, Any], lease: DecisionLease) -> PreparedDecision:
        validate_payload("decision-evaluation.schema.json", request)
        claim = request["claim"]
        evidence = tuple((row["id"], row["text"]) for row in request["evidence"])
        ids = frozenset(identifier for identifier, _ in evidence)
        if len(ids) != len(evidence) or not claim.strip() or any(not text.strip() for _, text in evidence):
            raise ValueError("invalid evaluation evidence")

        async def dispatch() -> dict[str, Any]:
            response = await transport(pin, claim, evidence)
            if (type(response) is not tuple or len(response) != 2 or type(response[0]) is not str
                    or response[0] != pin.model_revision or not isinstance(response[1], bytes)):
                return result("abstain", "invalid_provider_result")
            _, wire = response
            if len(wire) > lease.budget.max_response_bytes:
                return result("abstain", "response_too_large")
            try:
                answer = _decode(wire)
                validate_payload("decision-evaluation-answer.schema.json", answer)
                if not ids.issuperset(answer["evidence_refs"]):
                    raise ValueError("evidence outside the request")
            except (RecursionError, ValueError):
                return result("abstain", "invalid_provider_result")
            if answer["verdict"] == "uncertain":
                return result("abstain", "evaluation_uncertain")
            return result("ok", answer=answer)

        return dispatch

    return await _execute_bound_decision(
        raw, owner_id=owner_id, authorized_lease=authorized_lease, capabilities=capabilities,
        prepare=prepare, result=result, clock=clock,
    )
