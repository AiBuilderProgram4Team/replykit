import asyncio
import math
from collections.abc import Awaitable, Callable
from contextvars import ContextVar
from dataclasses import dataclass, field, replace
from datetime import datetime
from decimal import Decimal
from enum import StrEnum
from fractions import Fraction
from hashlib import sha256
from threading import Lock
from time import monotonic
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
class DecisionCapabilities:
    pin: DecisionPin
    operations: frozenset[DecisionOperation]
    supports_circuit: bool

    def __post_init__(self) -> None:
        if (
            not isinstance(self.pin, DecisionPin)
            or type(self.operations) is not frozenset or not self.operations
            or any(not isinstance(operation, DecisionOperation) for operation in self.operations)
            or type(self.supports_circuit) is not bool
        ):
            raise ValueError("decision capabilities require a pin and typed operations")


@dataclass(frozen=True)
class _CircuitPermit:
    epoch: int
    probe: bool


class DecisionCircuit:
    def __init__(
        self, pin: DecisionPin, *, failure_limit: int, cooldown_seconds: float,
        clock: Callable[[], float] = monotonic,
    ) -> None:
        if (type(failure_limit) is not int or failure_limit < 1
                or type(cooldown_seconds) not in (int, float)
                or not math.isfinite(cooldown_seconds) or cooldown_seconds <= 0):
            raise ValueError("decision circuit limits must be positive and finite")
        self._pin = pin
        self._failure_limit = failure_limit
        self._cooldown_seconds = cooldown_seconds
        self._clock = clock
        self._lock = Lock()
        self._epoch = 0
        self._failures = 0
        self._retry_at: float | None = None
        self._probe: _CircuitPermit | None = None

    @property
    def pin(self) -> DecisionPin:
        return self._pin

    def _now(self) -> float | None:
        try:
            now = self._clock()
            return now if type(now) in (float, int) and math.isfinite(now) else None
        except Exception:
            return None

    def _admit(self) -> _CircuitPermit | None:
        with self._lock:
            now = self._now()
            if now is None or self._probe is not None:
                return None
            if self._retry_at is None:
                return _CircuitPermit(self._epoch, probe=False)
            if now < self._retry_at:
                return None
            self._probe = _CircuitPermit(self._epoch, probe=True)
            return self._probe

    def _observe(self, permit: _CircuitPermit, success: bool | None) -> None:
        with self._lock:
            if success is None or permit.epoch != self._epoch:
                return
            if success:
                self._failures = 0
                if permit.probe:
                    self._retry_at = None
                    self._epoch += 1
                return
            self._failures += 1
            if permit.probe or self._failures >= self._failure_limit:
                now = self._now()
                self._retry_at = math.inf if now is None else now + self._cooldown_seconds
                self._failures = 0
                self._epoch += 1

    def _release(self, permit: _CircuitPermit) -> None:
        if not permit.probe:
            return
        with self._lock:
            if self._probe is permit:
                self._probe = None


@dataclass(frozen=True)
class ChoiceRoute:
    pin: DecisionPin
    choice_limit: int
    _dispatch: Callable[[dict[str, Any]], Awaitable[object]] = field(repr=False)
    supports_circuit: bool = False

    def __post_init__(self) -> None:
        if type(self.choice_limit) is not int or self.choice_limit < 2 or type(self.supports_circuit) is not bool:
            raise ValueError("invalid decision capability")

    @property
    def capabilities(self) -> DecisionCapabilities:
        return DecisionCapabilities(self.pin, frozenset({DecisionOperation.CHOICE}), self.supports_circuit)

    @property
    def operations(self) -> frozenset[DecisionOperation]:
        return self.capabilities.operations


def _validate_usd(value: Decimal) -> None:
    if (
        type(value) is not Decimal or not value.is_finite()
        or not 0 <= value <= Decimal("1000000000") or not -12 <= value.as_tuple().exponent <= 9
    ):
        raise ValueError("decision cost requires a Decimal from US$0 through US$1B with up to 12 decimal places")


class DecisionAccountBudget:
    def __init__(self, owner_id: str, ceiling_usd: Decimal) -> None:
        if not isinstance(owner_id, str) or not owner_id.strip():
            raise ValueError("decision account requires an owner")
        _validate_usd(ceiling_usd)
        self._owner_id = owner_id
        self._remaining = Fraction(ceiling_usd)
        self._lock = Lock()

    @property
    def owner_id(self) -> str:
        return self._owner_id

    def _reserve(self, maximum_usd: Decimal) -> bool:
        maximum = Fraction(maximum_usd)
        with self._lock:
            if maximum > self._remaining:
                return False
            self._remaining -= maximum
            return True


@dataclass(frozen=True)
class DecisionSpendGrant:
    account: DecisionAccountBudget
    pin: DecisionPin
    request_sha256: str
    maximum_usd: Decimal | None

    def __post_init__(self) -> None:
        if not isinstance(self.account, DecisionAccountBudget):
            raise ValueError("decision spend grant requires an account budget")
        if self.maximum_usd is not None:
            _validate_usd(self.maximum_usd)


class _DispatchAdmission:
    def __init__(self) -> None:
        self._lock = Lock()
        self._reserved = False

    def reserve(self, spend: DecisionSpendGrant | None) -> str | None:
        with self._lock:
            if self._reserved:
                return "decision_budget_exhausted"
            if spend is not None:
                if spend.maximum_usd is None:
                    return "decision_cost_unbounded"
                if not spend.account._reserve(spend.maximum_usd):
                    return "decision_cost_budget_exhausted"
            self._reserved = True
            return None


@dataclass(frozen=True)
class DecisionLease:
    authority: Authority
    pin: DecisionPin
    request_sha256: str
    budget: Budget = Budget()
    synthetic_approved: bool = False
    admission: _DispatchAdmission = field(default_factory=_DispatchAdmission, kw_only=True, repr=False)
    circuit: DecisionCircuit | None = field(default=None, kw_only=True, repr=False)
    spend: DecisionSpendGrant | None = field(default=None, kw_only=True, repr=False)


class _ProbeCleanup:
    def __init__(self) -> None:
        self._pending = 0
        self._release: Callable[[], None] | None = None

    def track(self, task: asyncio.Task[object] | None) -> None:
        if task is not None:
            self._pending += 1
            task.add_done_callback(self._completed)

    def _completed(self, _task: asyncio.Task[object]) -> None:
        self._pending -= 1
        if not self._pending and self._release is not None:
            self._release()
            self._release = None

    def release_when_idle(self, release: Callable[[], None]) -> None:
        if self._pending:
            self._release = release
        else:
            release()


_probe_cleanup: ContextVar[_ProbeCleanup | None] = ContextVar("decision_probe_cleanup", default=None)


def anyjev_choice_route(experiment: AnyJevExperiment) -> ChoiceRoute:
    async def decide(request: dict[str, Any]) -> object:
        cleanup = _probe_cleanup.get()
        if cleanup is None:
            return await experiment.decide(request, synthetic_approved=True)

        async def dispatch(path: str, body: dict[str, Any]) -> object:
            cleanup.track(asyncio.current_task())
            return await experiment.transport(path, body)

        return await replace(experiment, transport=dispatch).decide(request, synthetic_approved=True)

    pin = DecisionPin("anyjev-experiment", experiment.model_revision, ANYJEV_DECIDE_PATH)
    return ChoiceRoute(pin, _ANYJEV_MAX_CHOICES, decide, supports_circuit=True)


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
    if raw["status"] == "abstain" and raw["limitations"] == ["provider_unavailable"]:
        return _result(pin, "abstain", "provider_unavailable")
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
    capabilities = route.capabilities
    pin = capabilities.pin

    def prepare(_operation: DecisionOperation, request: dict[str, Any], lease: DecisionLease) -> PreparedDecision:
        validate_payload("decision.schema.json", request)
        options = tuple(request["options"])
        if not request["question"].strip() or any(not option.strip() for option in options):
            raise ValueError("blank question or option")
        if len(options) > route.choice_limit:
            return _result(pin, "abstain", "unsupported_decision")

        async def dispatch() -> dict[str, Any]:
            return _bounded_choice(await route._dispatch(request), options, pin, lease.budget.max_response_bytes)

        return dispatch

    return await _execute_bound_decision(
        raw, owner_id=owner_id, authorized_lease=authorized_lease, capabilities=capabilities,
        prepare=prepare, result=lambda status, reason: _result(pin, status, reason), clock=clock,
    )


PreparedDecision = dict[str, Any] | Callable[[], Awaitable[dict[str, Any]]]


async def _execute_bound_decision(
    raw: bytes,
    *,
    owner_id: str,
    authorized_lease: Callable[[], DecisionLease | None],
    capabilities: DecisionCapabilities,
    prepare: Callable[[DecisionOperation, dict[str, Any], DecisionLease], PreparedDecision],
    result: Callable[[str, str], dict[str, Any]],
    clock: Callable[[], datetime],
) -> dict[str, Any]:
    pin = capabilities.pin
    loop = asyncio.get_running_loop()
    started = loop.time()
    blocked = result("blocked", "decision_scope_denied")
    if not isinstance(raw, bytes):
        return result("error", "invalid_request")
    lease = _read_lease(authorized_lease)
    if lease is None or lease.synthetic_approved is not True or lease.pin != pin:
        return blocked
    circuit = lease.circuit
    if circuit is not None and (not isinstance(circuit, DecisionCircuit) or circuit.pin != pin):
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
    spend = lease.spend
    if spend is not None and (
        not isinstance(spend, DecisionSpendGrant) or spend.account.owner_id != owner_id
        or spend.pin != pin or spend.request_sha256 != lease.request_sha256
    ):
        return result("blocked", "decision_cost_scope_denied")
    if circuit is not None and not capabilities.supports_circuit:
        return result("blocked", "decision_circuit_unsupported")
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
        request = _decode(raw)
        if not isinstance(request, dict):
            raise ValueError("missing decision operation")
        operation = DecisionOperation(request.get("kind"))
        if operation not in capabilities.operations:
            return gate() or result("abstain", "unsupported_decision")
        prepared = prepare(operation, request, lease)
    except (RecursionError, TypeError, ValueError):
        return result("error", "invalid_request")
    if isinstance(prepared, dict):
        return gate() or prepared

    permit: _CircuitPermit | None = None
    cleanup: _ProbeCleanup | None = None
    dispatched = False

    async def invoke() -> dict[str, Any]:
        nonlocal permit, cleanup, dispatched
        if denial := gate():
            return denial
        if circuit is not None:
            permit = circuit._admit()
            if permit is None:
                return result("abstain", "decision_circuit_open")
        if reason := lease.admission.reserve(spend):
            return result("blocked", reason)
        if permit is not None and permit.probe:
            cleanup = _ProbeCleanup()
            cleanup.track(asyncio.current_task())
        dispatched = True
        token = _probe_cleanup.set(cleanup)
        try:
            return await prepared()
        finally:
            _probe_cleanup.reset(token)

    task = asyncio.create_task(invoke())
    task.add_done_callback(_consume_transport_exception)
    success = None
    try:
        done, _ = await asyncio.wait({task}, timeout=max(0.0, deadline - loop.time()))
        if denial := gate():
            if denial is timed_out:
                success = False
            return denial
        if not done:
            success = False
            return timed_out
        if task.cancelled():
            success = False
            return result("abstain", "provider_unavailable")
        outcome = task.result()
        if outcome["status"] == "ok":
            success = True
        elif outcome["status"] == "abstain" and outcome["limitations"] == ["provider_unavailable"]:
            success = False
        return outcome
    except Exception:
        denial = gate()
        if denial is None or denial is timed_out:
            success = False
        return denial or result("abstain", "provider_unavailable")
    finally:
        if not task.done():
            task.cancel()
        if circuit is not None and permit is not None:
            if dispatched:
                circuit._observe(permit, success)
            if cleanup is None:
                circuit._release(permit)
            else:
                cleanup.release_when_idle(lambda: circuit._release(permit))
