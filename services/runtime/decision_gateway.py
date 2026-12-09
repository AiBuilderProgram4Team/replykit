import asyncio
import math
from collections.abc import Awaitable, Callable
from dataclasses import dataclass, field
from datetime import datetime
from enum import StrEnum
from hashlib import sha256
from threading import Lock
from typing import Any

from services.runtime.anyjev import (
    ANYJEV_DECIDE_PATH, _ANYJEV_MAX_CHOICES, AnyJevExperiment, _consume_transport_exception, _utf8_size,
)
from services.runtime.harness import Authority, Budget, _as_utc, _decode, _utc_now
from starter.contracts import validate_payload
from starter.guards import may_use_provider


class DecisionOperation(StrEnum):
    CHOICE = "choice"
    YES_NO = "yes_no"
    SCORE = "score"
    NOUL = "noul"
    BATCH = "batch"
    STRUCTURED_EVALUATION = "structured_evaluation"


@dataclass(frozen=True)
class DecisionPin:
    provider_id: str
    model_revision: str
    endpoint: str
    is_cloud: bool = False

    def __post_init__(self) -> None:
        if not all(isinstance(value, str) and value.strip() for value in (
            self.provider_id, self.model_revision, self.endpoint,
        )) or type(self.is_cloud) is not bool:
            raise ValueError("decision route requires an explicit provider, revision and endpoint")


@dataclass(frozen=True)
class ChoiceRoute:
    pin: DecisionPin
    choice_limit: int
    _dispatch: Callable[[dict[str, Any]], Awaitable[object]] = field(repr=False)

    def __post_init__(self) -> None:
        if type(self.choice_limit) is not int or self.choice_limit < 2:
            raise ValueError("invalid decision capability")

    @property
    def operations(self) -> frozenset[DecisionOperation]:
        return frozenset({DecisionOperation.CHOICE})


class _DispatchAdmission:
    def __init__(self) -> None:
        self._lock = Lock()
        self._reserved = False

    def reserve(self) -> bool:
        with self._lock:
            if self._reserved:
                return False
            self._reserved = True
            return True


@dataclass(frozen=True)
class DecisionLease:
    authority: Authority
    pin: DecisionPin
    request_sha256: str
    budget: Budget = Budget()
    synthetic_approved: bool = False
    admission: _DispatchAdmission = field(default_factory=_DispatchAdmission, kw_only=True, repr=False)


def anyjev_choice_route(experiment: AnyJevExperiment) -> ChoiceRoute:
    async def decide(request: dict[str, Any]) -> object:
        return await experiment.decide(request, synthetic_approved=True)

    pin = DecisionPin("anyjev-experiment", experiment.model_revision, ANYJEV_DECIDE_PATH)
    return ChoiceRoute(pin, _ANYJEV_MAX_CHOICES, decide)


def _read_lease(authorize: Callable[[], DecisionLease | None]) -> DecisionLease | None:
    try:
        lease = authorize()
    except Exception:
        return None
    return lease if isinstance(lease, DecisionLease) else None


def _result(
    pin: DecisionPin, status: str, reason: str | None = None, *,
    answer: str | None = None, distribution: dict[str, float] | None = None,
) -> dict[str, Any]:
    return {
        "status": status,
        "answer": answer,
        "distribution": {} if distribution is None else distribution,
        "provider": pin.provider_id,
        "model_revision": pin.model_revision,
        "limitations": [] if reason is None else [reason],
    }


def _bounded_choice(
    raw: object, options: tuple[str, ...], pin: DecisionPin, max_bytes: int,
) -> dict[str, Any]:
    try:
        if _utf8_size(raw) > max_bytes:
            return _result(pin, "abstain", "response_too_large")
        validate_payload("decision-result.schema.json", raw)
    except (RecursionError, TypeError, ValueError):
        return _result(pin, "abstain", "invalid_provider_result")
    if raw["provider"] != pin.provider_id or raw["model_revision"] != pin.model_revision:
        return _result(pin, "abstain", "invalid_provider_result")
    if raw["status"] == "blocked":
        return _result(pin, "blocked", "decision_scope_denied")
    if raw["status"] != "ok":
        return _result(pin, "abstain", "provider_abstained")
    answer, distribution = raw["answer"], raw["distribution"]
    if (
        answer not in options or distribution.keys() != set(options)
        or not math.isclose(math.fsum(distribution.values()), 1.0, rel_tol=0, abs_tol=1e-6)
        or distribution[answer] != max(distribution.values())
    ):
        return _result(pin, "abstain", "invalid_provider_result")
    if sum(probability == distribution[answer] for probability in distribution.values()) > 1:
        return _result(pin, "abstain", "decision_ambiguous")
    return _result(pin, "ok", answer=answer, distribution={option: distribution[option] for option in options})


async def execute_decision(
    raw: bytes,
    *,
    owner_id: str,
    authorized_lease: Callable[[], DecisionLease | None],
    route: ChoiceRoute,
    clock: Callable[[], datetime] = _utc_now,
) -> dict[str, Any]:
    pin = route.pin

    def prepare(request: object, budget: Budget) -> PreparedDecision:
        operation = DecisionOperation(request.get("kind")) if isinstance(request, dict) else None
        if operation is None:
            raise ValueError("missing decision operation")
        if operation not in route.operations:
            return _result(pin, "abstain", "unsupported_decision")
        validate_payload("decision.schema.json", request)
        options = tuple(request["options"])
        if not request["question"].strip() or any(not option.strip() for option in options):
            raise ValueError("blank question or option")
        if len(options) > route.choice_limit:
            return _result(pin, "abstain", "unsupported_decision")

        async def dispatch() -> dict[str, Any]:
            return _bounded_choice(await route._dispatch(request), options, pin, budget.max_response_bytes)

        return dispatch

    return await _execute_bound_decision(
        raw, owner_id=owner_id, authorized_lease=authorized_lease, pin=pin,
        prepare=prepare, result=lambda status, reason: _result(pin, status, reason), clock=clock,
    )


PreparedDecision = dict[str, Any] | Callable[[], Awaitable[dict[str, Any]]]


async def _execute_bound_decision(
    raw: bytes,
    *,
    owner_id: str,
    authorized_lease: Callable[[], DecisionLease | None],
    pin: DecisionPin,
    prepare: Callable[[object, Budget], PreparedDecision],
    result: Callable[[str, str], dict[str, Any]],
    clock: Callable[[], datetime],
) -> dict[str, Any]:
    loop = asyncio.get_running_loop()
    started = loop.time()
    blocked = result("blocked", "decision_scope_denied")
    if not isinstance(raw, bytes):
        return result("error", "invalid_request")
    lease = _read_lease(authorized_lease)
    if lease is None or lease.synthetic_approved is not True or lease.pin != pin:
        return blocked
    scope = lease.authority
    if (
        not owner_id.strip() or scope.owner_id != owner_id or not scope.consent_version.strip()
        or not scope.binding.conversation_id.strip() or not scope.binding.session_id.strip()
        or type(scope.allow_cloud) is not bool or type(scope.restricted_data) is not bool
        or not may_use_provider(pin.provider_id, scope.allowed_providers, scope.allow_cloud, pin.is_cloud,
                                scope.restricted_data)
    ):
        return blocked
    if len(raw) > lease.budget.max_request_bytes:
        return result("error", "request_too_large")
    if sha256(raw).hexdigest() != lease.request_sha256:
        return blocked
    try:
        expiry = _as_utc(scope.expires_at)
        now = _as_utc(clock())
    except (AttributeError, OverflowError, TypeError, ValueError):
        return blocked
    if now >= expiry:
        return blocked
    deadline = min(started + lease.budget.timeout_seconds, loop.time() + (expiry - now).total_seconds())
    timed_out = result("abstain", "decision_timeout")

    def gate() -> dict[str, Any] | None:
        if _read_lease(authorized_lease) != lease:
            return blocked
        try:
            if _as_utc(clock()) >= expiry:
                return blocked
        except (AttributeError, OverflowError, TypeError, ValueError):
            return blocked
        return timed_out if loop.time() >= deadline else None

    try:
        prepared = prepare(_decode(raw), lease.budget)
    except (RecursionError, TypeError, ValueError):
        return result("error", "invalid_request")
    if isinstance(prepared, dict):
        return gate() or prepared

    async def invoke() -> dict[str, Any]:
        if denial := gate():
            return denial
        if not lease.admission.reserve():
            return result("blocked", "decision_budget_exhausted")
        return await prepared()

    task = asyncio.create_task(invoke())
    task.add_done_callback(_consume_transport_exception)
    try:
        done, _ = await asyncio.wait({task}, timeout=max(0.0, deadline - loop.time()))
        if denial := gate():
            return denial
        if not done:
            return timed_out
        if task.cancelled():
            return result("abstain", "provider_unavailable")
        return task.result()
    except Exception:
        return gate() or result("abstain", "provider_unavailable")
    finally:
        if not task.done():
            task.cancel()
