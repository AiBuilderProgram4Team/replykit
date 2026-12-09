"""Text Choice wire adapter for OpenRouter Decisions.

The injected transport must POST this bounded body to https://openrouter.ai once,
cap the response while reading, and raise on non-success HTTP status. Redirects
and retries are disabled. Price filters cap rates. Decisions reports token usage
and credits after dispatch and exposes no request token limits. Live callers
independently verify effective retention and enforce their spend ceiling.
"""

import asyncio
import json
import math
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from decimal import Decimal

from evaluations.benchmark_variants import DecisionPort
from services.runtime.anyjev import _consume_transport_exception
from services.runtime.harness import Budget, _unique_keys
from starter.contracts import validate_payload


DECISIONS_PATH = "/api/alpha/decisions"
MODEL = "typesafe/jev-1.14"
_SERVED_MODELS = frozenset({MODEL, "typesafe/jev-1.14-20261014"})
_PROVIDER_ID = "openrouter-jev"
_ENDPOINT = "typesafe/zdr"
_INPUT_RATE = Decimal("0.042")
_MAX_CHOICES = 26
_QUESTION = "assessment"


@dataclass(frozen=True)
class DecisionUsage:
    served_model: str
    input_tokens: int
    output_tokens: int
    cost_credits: Decimal


def _result(
    status: str, reason: str | None = None, *, answer: str | None = None,
    distribution: dict[str, float] | None = None,
) -> dict:
    return {
        "status": status,
        "answer": answer,
        "distribution": distribution if distribution is not None else {},
        "provider": _PROVIDER_ID,
        "model_revision": MODEL,
        "limitations": [] if reason is None else [reason],
    }


def _wire(request: dict, criteria: dict[str, str]) -> bytes:
    return json.dumps({
        "model": MODEL,
        "state": request["state"],
        "questions": {_QUESTION: {"type": "choice", "instructions": request["question"], "criteria": criteria}},
        "provider": {
            "only": [_ENDPOINT], "order": [_ENDPOINT], "allow_fallbacks": False,
            "zdr": True, "data_collection": "deny",
            "max_price": {"prompt": str(_INPUT_RATE), "completion": "0", "request": "0"},
        },
    }, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode("utf-8")


def _invalid_constant(_literal: str) -> None:
    raise ValueError("nonfinite JSON constant")


def _read_response(raw: bytes) -> dict:
    response = json.loads(raw.decode("utf-8"), object_pairs_hook=_unique_keys,
                          parse_float=Decimal, parse_constant=_invalid_constant)
    if (
        not isinstance(response, dict)
        or response.keys() - {"id", "model", "provider", "answers", "usage", "annotations"}
        or not isinstance(response.get("model"), str) or response["model"] not in _SERVED_MODELS
        or not isinstance(response.get("provider"), str) or response["provider"].casefold() != "typesafe"
        or response.get("annotations", []) != []
    ):
        raise ValueError("invalid Decisions response")
    return response


def _number(raw: object) -> Decimal:
    if type(raw) not in (int, Decimal):
        raise ValueError("invalid Decisions number")
    value = Decimal(raw)
    if not value.is_finite():
        raise ValueError("nonfinite Decisions number")
    return value


def _usage(response: dict) -> DecisionUsage:
    usage = response.get("usage")
    if not isinstance(usage, dict):
        raise ValueError("missing OpenRouter accounting")
    input_tokens, output_tokens = usage.get("input_tokens"), usage.get("output_tokens")
    cost = _number(usage.get("cost"))
    if (
        type(input_tokens) is not int or input_tokens <= 0
        or type(output_tokens) is not int or output_tokens < 0 or cost < 0
    ):
        raise ValueError("invalid OpenRouter accounting")
    return DecisionUsage(response["model"], input_tokens, output_tokens, cost)


def _verify_billing_metadata(raw: bytes, receipt_id: str, usage: DecisionUsage) -> None:
    response = json.loads(raw, parse_float=Decimal, object_pairs_hook=_unique_keys, parse_constant=_invalid_constant)
    receipt = response.get("data") if isinstance(response, dict) else None
    if (not isinstance(receipt, dict) or receipt.get("id") != receipt_id or receipt.get("api_type") != "decisions"
            or receipt.get("model") != usage.served_model or receipt.get("is_byok") is not False
            or not isinstance(receipt.get("provider_name"), str)
            or receipt["provider_name"].casefold() != "typesafe"
            or _number(receipt.get("total_cost")) != usage.cost_credits):
        raise ValueError("Decisions billing metadata did not verify")
    cancelled = receipt.get("cancelled")
    if cancelled is not None and cancelled is not False:
        raise ValueError("Decisions billing metadata did not verify")


def _answer(response: dict, criteria: dict[str, str]) -> dict:
    answers = response.get("answers")
    if not isinstance(answers, dict) or answers.keys() != {_QUESTION}:
        raise ValueError("invalid Decisions answer map")
    answer = answers[_QUESTION]
    if not isinstance(answer, dict):
        raise ValueError("invalid Decisions answer")
    if answer == {"type": "refusal"}:
        return _result("abstain", "provider_refused")
    winner, probabilities = answer.get("choice"), answer.get("probabilities")
    if (
        answer.get("type") != "choice" or answer.keys() - {"type", "choice", "probabilities", "confidence"}
        or not isinstance(winner, str) or winner not in criteria
        or not isinstance(probabilities, dict) or probabilities.keys() != criteria.keys()
    ):
        raise ValueError("invalid Choice response")
    amounts = {key: _number(probabilities[key]) for key in criteria}
    if (
        any(not 0 <= value <= 1 for value in amounts.values())
        or not math.isclose(math.fsum(amounts.values()), 1.0, rel_tol=0, abs_tol=1e-6)
        or amounts[winner] != max(amounts.values())
        or ("confidence" in answer and not 0 <= _number(answer["confidence"]) <= 1)
    ):
        raise ValueError("invalid Choice probabilities")
    result = _result("ok", answer=criteria[winner], distribution={criteria[key]: float(p) for key, p in amounts.items()})
    validate_payload("decision-result.schema.json", result)
    return result


def openrouter_decision_port(
    transport: Callable[[str, bytes], Awaitable[bytes]], *,
    authorize: Callable[[], bool] | None = None,
    budget: Budget = Budget(),
    max_input_tokens: int = 4_096,
    max_output_tokens: int = 1_024,
    record_usage: Callable[[DecisionUsage], None] | None = None,
    lookup_billing: Callable[[str], Awaitable[bytes]] | None = None,
) -> DecisionPort:
    if any(type(limit) is not int or limit <= 0 for limit in (max_input_tokens, max_output_tokens)):
        raise ValueError("invalid Decisions token limits")

    def approved() -> bool:
        try:
            return authorize is not None and authorize() is True
        except Exception:
            return False

    async def decide(request: dict) -> dict:
        loop = asyncio.get_running_loop()
        deadline = loop.time() + budget.timeout_seconds
        if not approved():
            return _result("blocked", "synthetic_approval_required")
        try:
            validate_payload("decision.schema.json", request)
            options = tuple(request["options"])
            if request["kind"] != "choice" or len(options) > _MAX_CHOICES:
                return _result("abstain", "unsupported_decision")
            if not request["question"].strip() or any(not option.strip() for option in options):
                raise ValueError("blank Choice criterion")
            criteria = {f"option_{i:02d}": option for i, option in enumerate(options, 1)}
            wire = _wire(request, criteria)
        except (RecursionError, TypeError, ValueError):
            return _result("error", "invalid_request")
        if len(wire) > budget.max_request_bytes:
            return _result("error", "request_too_large")

        async def invoke() -> bytes | None:
            if not approved() or loop.time() >= deadline:
                return None
            return await transport(DECISIONS_PATH, wire)

        task = asyncio.create_task(invoke())
        try:
            done, _ = await asyncio.wait({task}, timeout=max(0.0, deadline - loop.time()))
            if not done or task.cancelled() or loop.time() >= deadline:
                return _result("abstain", "provider_unavailable")
            raw = task.result()
        except Exception:
            return _result("abstain", "provider_unavailable")
        finally:
            if task.done():
                _consume_transport_exception(task)
            else:
                task.add_done_callback(_consume_transport_exception)
                task.cancel()

        if raw is None and not approved():
            return _result("blocked", "synthetic_approval_required")
        if not isinstance(raw, bytes):
            return _result("abstain", "invalid_provider_result")
        if len(raw) > budget.max_response_bytes:
            return _result("abstain", "response_too_large")
        try:
            response = _read_response(raw)
        except (ArithmeticError, RecursionError, ValueError):
            return _result("abstain", "invalid_provider_result")
        try:
            usage = _usage(response)
            flags = response["usage"]
            if "is_byok" in flags:
                if flags["is_byok"] is not False:
                    raise ValueError("Decisions billing is not confirmed managed")
            else:
                receipt_id = response.get("id")
                if lookup_billing is None or not isinstance(receipt_id, str) or not receipt_id or not approved():
                    raise ValueError("Decisions billing metadata unavailable")
                async with asyncio.timeout_at(deadline):
                    metadata = await lookup_billing(receipt_id)
                if not isinstance(metadata, bytes) or len(metadata) > budget.max_response_bytes or loop.time() >= deadline:
                    raise ValueError("Decisions billing metadata unavailable")
                _verify_billing_metadata(metadata, receipt_id, usage)
        except (ArithmeticError, OSError, RecursionError, TypeError, ValueError):
            return _result("abstain", "invalid_provider_usage")
        if record_usage is not None:
            try:
                record_usage(usage)
            except Exception:
                return _result("abstain", "usage_record_unavailable")
        if (
            usage.input_tokens > max_input_tokens or usage.output_tokens > max_output_tokens
            or usage.cost_credits > _INPUT_RATE * usage.input_tokens / 1_000_000
        ):
            return _result("abstain", "usage_limit_exceeded")
        try:
            result = _answer(response, criteria)
        except ValueError:
            return _result("abstain", "invalid_provider_result")
        if not approved():
            return _result("blocked", "synthetic_approval_required")
        if loop.time() >= deadline:
            return _result("abstain", "provider_unavailable")
        return result

    return DecisionPort(_PROVIDER_ID, MODEL, decide, is_cloud=True)
