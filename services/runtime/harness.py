from __future__ import annotations

import asyncio
import json
import math
from collections.abc import Awaitable, Callable
from dataclasses import dataclass, field
from datetime import datetime, timezone
from enum import StrEnum
from typing import TYPE_CHECKING, Any
from uuid import UUID

from starter.contracts import ContractViolation, validate_payload
from starter.guards import ContextBinding, may_use_provider

if TYPE_CHECKING:
    from services.runtime.skill_exchange import ImportPermit, SkillQuarantine
    from services.runtime.skill_package import SkillPackagePin, VerifiedSkillPackage


SUPPORTED_TASKS = frozenset({"reply", "understand", "review"})
ENRICHMENT_FIELDS = ("relevant_memories", "relationship_observations", "preferences", "skills")
GENERATION_FIELDS = frozenset({"status", "candidates", "facts", "hypotheses", "limitations"})


@dataclass(frozen=True)
class Authority:
    owner_id: str
    binding: ContextBinding
    consent_version: str
    expires_at: datetime
    allowed_providers: frozenset[str]
    allow_cloud: bool
    restricted_data: bool


@dataclass(frozen=True)
class Budget:
    max_request_bytes: int = 65_536
    max_response_bytes: int = 65_536
    timeout_seconds: float = 1.0

    def __post_init__(self) -> None:
        byte_caps = (self.max_request_bytes, self.max_response_bytes)
        if (
            any(type(cap) is not int or cap <= 0 for cap in byte_caps)
            or not math.isfinite(self.timeout_seconds)
            or self.timeout_seconds <= 0
        ):
            raise ValueError("runtime budgets must be positive and finite")


class Failure(StrEnum):
    POLICY_BLOCKED = "policy_blocked"
    INVALID_REQUEST = "invalid_request"
    EXPIRED = "expired"
    TIMEOUT = "timeout"
    REQUEST_TOO_LARGE = "request_too_large"
    RESPONSE_TOO_LARGE = "response_too_large"
    INVALID_OUTPUT = "invalid_output"
    QUOTA_EXCEEDED = "quota_exceeded"
    QUOTA_UNAVAILABLE = "quota_unavailable"


@dataclass(frozen=True)
class GenerationInput:
    task: str
    intent: str = field(repr=False)
    context: dict[str, Any] = field(repr=False)
    skill_guidance: str | None = field(default=None, repr=False)


@dataclass(frozen=True)
class Provider:
    provider_id: str
    model_revision: str
    generate: Callable[[GenerationInput], Awaitable[bytes]]
    is_cloud: bool = False
    accepts_skill_guidance: bool = False


@dataclass(frozen=True)
class InstalledSkillSelection:
    owner_id: str
    scope: UUID
    pin: SkillPackagePin
    generation: UUID
    registry: SkillQuarantine = field(repr=False)
    current_permits: Callable[[], tuple[ImportPermit, ...]] = field(repr=False)

    def resolve(self) -> VerifiedSkillPackage | None:
        if type(self.generation) is not UUID:
            return None
        try:
            return self.registry.resolve_installed(
                self.pin, self.current_permits(), scope=self.scope, expected_generation=self.generation,
            )
        except Exception:
            return None


def _unique_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate JSON property")
    return result


def _decode(raw: bytes) -> object:
    value = json.loads(raw.decode("utf-8"), object_pairs_hook=_unique_keys)
    json.dumps(value, ensure_ascii=False, allow_nan=False).encode("utf-8")
    return value


def _read_scope(authorized_scope: Callable[[], Authority | None]) -> Authority | None:
    try:
        return authorized_scope()
    except Exception:
        return None


def _as_utc(value: datetime) -> datetime:
    if value.utcoffset() is None:
        raise ValueError("timezone required")
    return value.astimezone(timezone.utc)


def _utc_now() -> datetime:
    return datetime.now(timezone.utc)


def _read_clock(clock: Callable[[], datetime]) -> datetime | None:
    try:
        return _as_utc(clock())
    except Exception:
        return None


def _release_provider(task: asyncio.Task[bytes | Failure]) -> None:
    if not task.cancelled():
        task.exception()


def _abstain(envelope: dict[str, Any], reason: str) -> dict[str, Any] | Failure:
    result = {
        **envelope,
        "status": "abstain",
        "candidates": [],
        "facts": [],
        "hypotheses": [],
        "limitations": [reason],
    }
    try:
        validate_payload("result.schema.json", result)
    except ContractViolation:
        return Failure.INVALID_OUTPUT
    return result


def _validate_output(
    raw: bytes,
    envelope: dict[str, Any],
    route: str,
    allowed_evidence: frozenset[str],
    max_bytes: int,
) -> dict[str, Any] | Failure:
    if not isinstance(raw, bytes):
        return Failure.INVALID_OUTPUT
    if len(raw) > max_bytes:
        return Failure.RESPONSE_TOO_LARGE

    try:
        generated = _decode(raw)
        if not isinstance(generated, dict) or generated.keys() != GENERATION_FIELDS:
            return Failure.INVALID_OUTPUT
        result = {**envelope, **generated}
        validate_payload("result.schema.json", result)
    except (RecursionError, ValueError):
        return Failure.INVALID_OUTPUT

    if result["status"] == "abstain":
        return _abstain(envelope, "provider_abstained")
    if result["status"] != "ok":
        return Failure.INVALID_OUTPUT

    candidates = result["candidates"]
    if any(not allowed_evidence.issuperset(candidate["evidence_refs"]) for candidate in candidates):
        return Failure.INVALID_OUTPUT
    if route == "reply":
        strategies = {candidate["strategy"].strip().casefold() for candidate in candidates}
        if (
            len(strategies) < 2
            or "" in strategies
            or any(not candidate["tradeoff"].strip() for candidate in candidates)
        ):
            return _abstain(envelope, "insufficient_reply_strategies")
    return result


def _bound_result(result: dict[str, Any] | Failure, max_bytes: int) -> dict[str, Any] | Failure:
    if isinstance(result, Failure):
        return result
    try:
        encoded = json.dumps(result, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    except UnicodeEncodeError:
        return Failure.INVALID_OUTPUT
    return result if len(encoded) <= max_bytes else Failure.RESPONSE_TOO_LARGE


async def execute(
    raw: bytes,
    *,
    owner_id: str,
    authorized_scope: Callable[[], Authority | None],
    provider: Provider,
    budget: Budget = Budget(),
    clock: Callable[[], datetime] = _utc_now,
    reserve_dispatch: Callable[[], Awaitable[Failure | None]] | None = None,
    installed_skill: InstalledSkillSelection | None = None,
) -> dict[str, Any] | Failure:
    loop = asyncio.get_running_loop()
    deadline = loop.time() + budget.timeout_seconds
    if not isinstance(raw, bytes):
        return Failure.INVALID_REQUEST
    if len(raw) > budget.max_request_bytes:
        return Failure.REQUEST_TOO_LARGE

    try:
        request = _decode(raw)
        validate_payload("request.schema.json", request)
        requested_expiry = _as_utc(datetime.fromisoformat(request["expires_at"].upper()))
        context = request["context"]
        observed_at = _as_utc(datetime.fromisoformat(context["observed_at"].upper()))
    except (OverflowError, RecursionError, ValueError):
        return Failure.INVALID_REQUEST

    scope = _read_scope(authorized_scope)
    policy = request["policy"]
    binding = ContextBinding(
        context["conversation_id"],
        context["session_id"],
        context["version"],
        context["draft_version"],
        context["recipient_verified"],
    )
    if (
        scope is None
        or not owner_id.strip()
        or not request["request_id"].strip()
        or not binding.conversation_id.strip()
        or not binding.session_id.strip()
        or not scope.consent_version.strip()
        or scope.owner_id != owner_id
        or scope.binding != binding
        or scope.consent_version != policy["consent_version"]
        or any(request[field] for field in ENRICHMENT_FIELDS)
    ):
        return Failure.POLICY_BLOCKED
    if not may_use_provider(
        provider.provider_id,
        scope.allowed_providers.intersection(policy["allowed_providers"]),
        scope.allow_cloud and policy["allow_cloud"],
        provider.is_cloud,
        scope.restricted_data,
    ):
        return Failure.POLICY_BLOCKED

    try:
        expiry = min(requested_expiry, _as_utc(scope.expires_at))
    except (OverflowError, ValueError):
        return Failure.POLICY_BLOCKED
    now = _read_clock(clock)
    if now is None:
        return Failure.POLICY_BLOCKED
    if now >= expiry or observed_at > now:
        return Failure.EXPIRED
    deadline = min(deadline, loop.time() + (expiry - now).total_seconds())

    route = request["task"]
    package = None
    guidance = None
    skill_versions = []
    if installed_skill is not None:
        if (type(installed_skill) is not InstalledSkillSelection or installed_skill.owner_id != owner_id
                or provider.is_cloud or provider.accepts_skill_guidance is not True):
            return Failure.POLICY_BLOCKED
        package = installed_skill.resolve()
        if package is None or route not in package.capabilities or package.permissions != frozenset({"selected_context"}):
            return Failure.POLICY_BLOCKED
        if (package.context_requirements and not context["draft"].strip()
                and not any(message["text"].strip() for message in context["messages"])):
            return Failure.POLICY_BLOCKED
        guidance = package.guidance()
        if len(raw) + len(guidance.encode("utf-8")) > budget.max_request_bytes:
            return Failure.REQUEST_TOO_LARGE
        pin = package.pin
        skill_versions.append(f"{pin.name}@{pin.version}#{pin.digest}")

    envelope = {
        "request_id": request["request_id"],
        "conversation_id": scope.binding.conversation_id,
        "session_id": scope.binding.session_id,
        "context_version": scope.binding.version,
        "draft_version": scope.binding.draft_version,
        "expires_at": expiry.isoformat().removesuffix("+00:00") + "Z",
        "model_revision": provider.model_revision,
        "skill_versions": skill_versions,
    }

    def gate() -> Failure | None:
        if _read_scope(authorized_scope) != scope:
            return Failure.POLICY_BLOCKED
        if installed_skill is not None and installed_skill.resolve() is not package:
            return Failure.POLICY_BLOCKED
        current_time = _read_clock(clock)
        if current_time is None:
            return Failure.POLICY_BLOCKED
        if current_time >= expiry:
            return Failure.EXPIRED
        if loop.time() >= deadline:
            return Failure.TIMEOUT
        return None

    if failure := gate():
        return failure

    if route not in SUPPORTED_TASKS:
        abstention = _bound_result(_abstain(envelope, "unsupported_task"), budget.max_response_bytes)
        return gate() or abstention
    evidence = frozenset(message["source_ref"] for message in context["messages"])
    prompt = GenerationInput(
        route, request["intent"], {"messages": context["messages"], "draft": context["draft"]}, guidance,
    )

    async def invoke() -> bytes | Failure:
        if failure := gate():
            return failure
        if reserve_dispatch is not None:
            if failure := await reserve_dispatch():
                return failure
            if failure := gate():
                return failure
        return await provider.generate(prompt)

    task = asyncio.create_task(invoke())
    try:
        done, _ = await asyncio.wait({task}, timeout=max(0.0, deadline - loop.time()))
        if not done:
            return gate() or Failure.TIMEOUT
        if (failure := gate()) is not None:
            return failure
        try:
            reply = task.result()
        except (Exception, asyncio.CancelledError):
            result = _abstain(envelope, "provider_unavailable")
        else:
            if isinstance(reply, Failure):
                return reply
            result = _validate_output(
                reply, envelope, route, evidence, budget.max_response_bytes,
            )
        bounded = _bound_result(result, budget.max_response_bytes)
        return gate() or bounded
    finally:
        if task.done():
            _release_provider(task)
        else:
            task.add_done_callback(_release_provider)
            task.cancel()
