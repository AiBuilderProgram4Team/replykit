import asyncio
import json
import math
from collections.abc import Awaitable, Callable
from dataclasses import dataclass
from typing import Any

from services.runtime.harness import Budget
from starter.contracts import validate_payload


ANYJEV_DECIDE_PATH = "/v1/decide"
_ANYJEV_MAX_CHOICES = 26


def _utf8_size(payload: object) -> int:
    return len(json.dumps(payload, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode())


def _consume_transport_exception(task: asyncio.Future[object]) -> None:
    if not task.cancelled():
        task.exception()


@dataclass(frozen=True)
class AnyJevExperiment:
    model_revision: str
    transport: Callable[[str, dict[str, Any]], Awaitable[object]]
    budget: Budget = Budget()

    def __post_init__(self) -> None:
        if not self.model_revision.strip():
            raise ValueError("model revision is required")

    def _result(
        self,
        status: str,
        limitation: str | None = None,
        answer: str | None = None,
        distribution: dict[str, float] | None = None,
    ) -> dict[str, Any]:
        return {
            "status": status,
            "answer": answer,
            "distribution": {} if distribution is None else distribution,
            "provider": "anyjev-experiment",
            "model_revision": self.model_revision,
            "limitations": [] if limitation is None else [limitation],
        }

    async def decide(
        self, request: object, *, synthetic_approved: bool = False,
    ) -> dict[str, Any]:
        if synthetic_approved is not True:
            return self._result("blocked", "synthetic_approval_required")
        loop = asyncio.get_running_loop()
        deadline = loop.time() + self.budget.timeout_seconds
        try:
            if _utf8_size(request) > self.budget.max_request_bytes:
                return self._result("error", "request_too_large")
            validate_payload("decision.schema.json", request)
        except (RecursionError, TypeError, ValueError):
            return self._result("error", "invalid_request")

        options = tuple(request["options"])
        if request["kind"] != "choice" or len(options) > _ANYJEV_MAX_CHOICES:
            return self._result("abstain", "unsupported_decision")

        async def invoke() -> object:
            if loop.time() >= deadline:
                raise TimeoutError
            return await self.transport(ANYJEV_DECIDE_PATH, {**request, "options": list(options)})

        task = asyncio.create_task(invoke())
        try:
            done, _ = await asyncio.wait({task}, timeout=max(0.0, deadline - loop.time()))
            if not done or task.cancelled() or loop.time() >= deadline:
                return self._result("abstain", "provider_unavailable")
            raw = task.result()
        except Exception:
            return self._result("abstain", "provider_unavailable")
        finally:
            if task.done():
                _consume_transport_exception(task)
            else:
                task.add_done_callback(_consume_transport_exception)
                task.cancel()

        if not isinstance(raw, dict):
            return self._result("abstain", "invalid_provider_result")
        answer, index, probs = raw.get("answer"), raw.get("index"), raw.get("probs")
        if (
            type(index) is not int
            or not 0 <= index < len(options)
            or not isinstance(answer, str)
            or answer != options[index]
            or not isinstance(probs, dict)
            or probs.keys() != set(options)
        ):
            return self._result("abstain", "invalid_provider_result")

        distribution = probs.copy()
        result = self._result("ok", answer=answer, distribution=distribution)
        try:
            validate_payload("decision-result.schema.json", result)
            if _utf8_size(result) > self.budget.max_response_bytes:
                return self._result("abstain", "response_too_large")
        except (RecursionError, TypeError, ValueError):
            return self._result("abstain", "invalid_provider_result")
        if (
            not math.isclose(math.fsum(distribution.values()), 1.0, rel_tol=0, abs_tol=1e-6)
            or distribution[answer] != max(distribution.values())
        ):
            return self._result("abstain", "invalid_provider_result")
        if loop.time() >= deadline:
            return self._result("abstain", "provider_unavailable")
        return result
