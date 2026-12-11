import argparse
import asyncio
import json
import math
import os
import re
import secrets
import ssl
import stat
from collections.abc import AsyncIterator, Callable, Iterable, Mapping
from contextlib import asynccontextmanager
from dataclasses import asdict, dataclass, field, replace
from datetime import datetime, timedelta, timezone
from hashlib import sha256
from hmac import compare_digest
from ipaddress import IPv4Address, IPv4Network
from pathlib import Path
from threading import Lock
from time import monotonic
from uuid import UUID, uuid4

from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse
from starlette.requests import ClientDisconnect
from starlette.types import Lifespan

from services.runtime.gateway import _HTTP_FAILURES, _authorized, _error, _read_wire
from services.runtime.harness import Failure, _decode
from services.runtime.local_skill_marketplace import (
    MARKETPLACE_LIMIT, MARKETPLACE_REVIEW_LIMIT, SkillMarketplace, package_summary as _package_summary,
)
from services.runtime.skill_checkpoint import (
    _REVISION_LIMIT, ArchiveRevisionGrant, CheckpointDurabilityUncertain, reopen_installed_checkpoint,
    write_installed_checkpoint,
)
from services.runtime.skill_exchange import (
    _ARCHIVE_LIMIT, ImportPermit, InstalledSkillSet, SkillExchangeRejected, SkillInstallationApproval, SkillQuarantine,
    SkillRemovalReview, SkillRevisionEvidence, SkillRollbackReview,
)
from services.runtime.skill_marketplace_reports import (
    MARKETPLACE_REPORT_LIMIT, MarketplaceReport, MarketplaceReports, MarketplaceReportsUnavailable,
)
from services.runtime.skill_marketplace_withdrawals import SkillMarketplaceWithdrawals
from services.runtime.skill_package import SkillPackagePin, VerifiedSkillPackage


_PERMISSIONS = frozenset({"selected_context"})
_ACTIVATION_ACTIONS = frozenset({"reply", "understand", "review"})
_REVIEW_LIFETIME = 120
_ACTIVATION_LIFETIME = 120
_INSTALLATION_LIMIT = 64
_PAIRING_LIFETIME = 900
_PRIVATE_NETWORKS = tuple(map(IPv4Network, ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")))


class StaleSkillReview(ValueError):
    pass


class SkillPairingExpired(ValueError):
    pass


class SkillWithdrawn(SkillExchangeRejected):
    pass


@dataclass(frozen=True)
class PrivateSkillPairing:
    host: IPv4Address
    port: int
    peer: IPv4Address
    issued_at: float
    expires_at: float

    def __post_init__(self) -> None:
        if (not all(isinstance(address, IPv4Address) and any(address in network for network in _PRIVATE_NETWORKS)
                    for address in (self.host, self.peer))
                or type(self.port) is not int or not 1 <= self.port <= 65535
                or not 0 < self.expires_at - self.issued_at <= _PAIRING_LIFETIME):
            raise ValueError("invalid private skill pairing")

    @property
    def authority(self) -> str:
        return f"{self.host}:{self.port}"


@dataclass(frozen=True)
class _ArchiveReview:
    id: UUID
    digest: str
    issued_at: float
    data: bytes = field(repr=False)
    pin: SkillPackagePin
    installed_generation: UUID

    def is_current(self, now: float) -> bool:
        return self.issued_at <= now < self.issued_at + _REVIEW_LIFETIME


@dataclass(frozen=True)
class _RollbackTarget:
    generation: UUID
    pin: SkillPackagePin


@dataclass(frozen=True)
class _RollbackReview:
    review: SkillRollbackReview
    issued_at: float

    def is_current(self, now: float) -> bool:
        return self.issued_at <= now < self.issued_at + _REVIEW_LIFETIME


@dataclass(frozen=True)
class _RemovalReview:
    review: SkillRemovalReview
    channel: UUID
    issued_at: float

    def is_current(self, now: float) -> bool:
        return self.issued_at <= now < self.issued_at + _REVIEW_LIFETIME


@dataclass(frozen=True)
class _ActivationGrant:
    id: UUID
    channel: UUID
    generation: UUID
    pin: SkillPackagePin
    action: str
    permits: tuple[ImportPermit, ...]
    observed_at: float
    expires_at: float

    def is_current(self, now: float) -> bool:
        return self.observed_at <= now < self.expires_at

    def receipt(self, now: float) -> dict:
        return {"activation_id": str(self.id), "generation": str(self.generation), "pin": asdict(self.pin),
                "action": self.action, "expires_in": min(_ACTIVATION_LIFETIME, math.ceil(self.expires_at - now))}


class LocalSkillOperator:
    def __init__(self, *, clock: Callable[[], float] = monotonic,
                 withdrawals: "SkillMarketplaceWithdrawals | None" = None) -> None:
        self._scope = uuid4()
        self._registry = SkillQuarantine(self._scope)
        self._clock = clock
        self._pending: _ArchiveReview | None = None
        self._rollback_target: _RollbackTarget | None = None
        self._pending_rollback: _RollbackReview | None = None
        self._pending_removal: _RemovalReview | None = None
        self._pending_activation: _ActivationGrant | None = None
        self._active_activation: _ActivationGrant | None = None
        self._attempted_installs = 0
        self._withdrawals = withdrawals
        self._lock = Lock()

    @property
    def installed(self) -> InstalledSkillSet:
        return self._registry.installed(scope=self._scope)

    def withdrawn_pins(self) -> frozenset[SkillPackagePin]:
        return self._withdrawals.snapshot() if self._withdrawals is not None else frozenset()

    def _require_unwithdrawn(self, pins: Iterable[SkillPackagePin]) -> None:
        if not self.withdrawn_pins().isdisjoint(pins):
            raise SkillWithdrawn("skill revision or its dependency was withdrawn")

    def _authorize_publication(self, pins: Iterable[SkillPackagePin], authorize: Callable[[], None] | None) -> None:
        if authorize is not None:
            authorize()
        self._require_unwithdrawn(pins)
        if self._withdrawals is not None and authorize is not None:
            authorize()

    def authorize_marketplace_report(self, pin: SkillPackagePin, authorize: Callable[[], None]) -> None:
        if self._withdrawals is None:
            raise SkillExchangeRejected("marketplace reporting requires a withdrawal ledger")
        self._authorize_publication((pin,), authorize)

    @staticmethod
    def _dependency_closure(pin: SkillPackagePin,
                            dependencies: Mapping[SkillPackagePin, tuple[SkillPackagePin, ...]],
                            *, complete: bool = True) -> set[SkillPackagePin]:
        closure: set[SkillPackagePin] = set()
        remaining = [pin]
        while remaining:
            current = remaining.pop()
            if current in closure:
                continue
            if complete and current not in dependencies:
                raise SkillExchangeRejected("skill requires exact installed dependency pins")
            closure.add(current)
            remaining.extend(dependencies.get(current, ()))
        return closure

    def _candidate_closure(self, package: VerifiedSkillPackage | SkillRevisionEvidence, installed: InstalledSkillSet,
                           *, complete: bool = True) -> set[SkillPackagePin]:
        dependencies = {revision.pin: revision.dependencies for revision in installed.revisions}
        dependencies[package.pin] = package.dependencies
        return self._dependency_closure(package.pin, dependencies, complete=complete)

    def save_installed_checkpoint(self, path: Path) -> dict:
        with self._lock:
            target = self._rollback_target
            rollback = asdict(target.pin) if target is not None and target.generation == self.installed.generation else None
            digest = write_installed_checkpoint(path, self._registry, scope=self._scope)
            return {"scope": str(self._scope), "digest": digest, "rollback": rollback}

    @classmethod
    def reopen_installed(
        cls, path: Path, *, expected_digest: str, scope: UUID, archives: Mapping[SkillPackagePin, bytes],
        rollback: SkillPackagePin | None = None, clock: Callable[[], float] = monotonic,
        withdrawals: "SkillMarketplaceWithdrawals | None" = None,
    ) -> "LocalSkillOperator":
        if any(type(data) is not bytes or not 0 < len(data) <= _ARCHIVE_LIMIT for data in archives.values()):
            raise SkillExchangeRejected("restore requires bounded, independently approved archives")
        grants = {pin: ArchiveRevisionGrant(ImportPermit(scope, pin, _PERMISSIONS), data) for pin, data in archives.items()}
        operator = cls(clock=clock, withdrawals=withdrawals)
        operator._registry = reopen_installed_checkpoint(path, expected_digest=expected_digest, scope=scope, grants=grants)
        operator._scope = scope
        if rollback is not None:
            generation = operator.installed.generation
            operator._registry.validate_rollback_candidate(generation, ImportPermit(scope, rollback, _PERMISSIONS), scope=scope)
            operator._rollback_target = _RollbackTarget(generation, rollback)
        return operator

    def review(self, data: bytes, *, authorize: Callable[[], None] | None = None) -> dict:
        with self._lock:
            self._pending = None
            self._pending_rollback = None
            now = self._clock()
            if self._attempted_installs >= _INSTALLATION_LIMIT or not math.isfinite(now):
                raise SkillExchangeRejected("local skill review is unavailable")
            package = self._registry.preview_archive(data, scope=self._scope, permission_ceiling=_PERMISSIONS,
                                                     reselect_verified_archive=True)
            installed = self.installed
            previous_pin = next((pin for pin in installed.pins if pin.name == package.pin.name), None)
            previous_package = None
            if previous_pin is not None:
                permissions, capabilities = installed.permissions_and_capabilities(previous_pin)
                previous_package = {"pin": asdict(previous_pin), "permissions": sorted(permissions),
                                    "capabilities": sorted(capabilities)}
            pending = _ArchiveReview(uuid4(), sha256(data).hexdigest(), now, data, package.pin, installed.generation)
            self._authorize_publication(self._candidate_closure(package, installed, complete=False), authorize)
            if not pending.is_current(self._clock()):
                raise StaleSkillReview("skill archive review is no longer current")
            self._pending = pending
            return {"review_id": str(pending.id), "archive_digest": pending.digest, "package": _package_summary(package),
                    "guidance": package.guidance(), "previous_version": previous_pin.version if previous_pin else None,
                    "previous_package": previous_package}

    def install(self, review_id: UUID, digest: str, *, authorize: Callable[[], None] | None = None) -> InstalledSkillSet:
        with self._lock:
            pending = self._pending
            now = self._clock()
            installed = self.installed
            if (pending is None or installed.generation != pending.installed_generation
                    or not pending.is_current(now)):
                self._pending = None
                raise StaleSkillReview("skill archive review is no longer current")
            if review_id != pending.id or not compare_digest(digest, pending.digest):
                raise StaleSkillReview("skill archive review is no longer current")
            self._pending = None
            self._attempted_installs += 1
            self._require_unwithdrawn((pending.pin,))
            pins = [pin for pin in installed.pins if pin.name != pending.pin.name] + [pending.pin]
            permits = tuple(ImportPermit(self._scope, pin, _PERMISSIONS) for pin in pins)
            self._registry.stage_archive(pending.data, permits[-1], reselect_verified_archive=True)
            review = self._registry.review_installation(permits, scope=self._scope)
            approval = SkillInstallationApproval(self._scope, review.review_id)
            dependencies = {revision.pin: revision.dependencies for revision in review.entries}
            proposed = self._dependency_closure(pending.pin, dependencies)

            def authorize_publication() -> None:
                self._authorize_publication(proposed, authorize)
                if not pending.is_current(self._clock()):
                    raise StaleSkillReview("skill archive review is no longer current")

            updated = self._registry.install(review, permits, scope=self._scope, trusted_approvals=frozenset({approval}),
                                             authorize_publication=authorize_publication)
            self._pending_removal = None
            self._pending_activation = self._active_activation = None
            self._rollback_target = None
            previous = next((revision for revision in installed.revisions if revision.pin.name == pending.pin.name), None)
            permissions, _capabilities = updated.permissions_and_capabilities(pending.pin)
            if previous is not None and previous.pin != pending.pin and previous.permissions <= permissions:
                self._rollback_target = _RollbackTarget(updated.generation, previous.pin)
            return updated

    def installed_catalog(self) -> dict:
        with self._lock:
            installed = self.installed
            target = self._rollback_target
            can_rollback = (target is not None and target.generation == installed.generation
                            and self._attempted_installs < _INSTALLATION_LIMIT)
            if can_rollback and target is not None:
                try:
                    permit = ImportPermit(self._scope, target.pin, _PERMISSIONS)
                    previous = self._registry.validate_rollback_candidate(installed.generation, permit, scope=self._scope)
                    self._require_unwithdrawn(self._candidate_closure(previous, installed))
                except SkillExchangeRejected:
                    can_rollback = False
            return {"generation": str(installed.generation),
                    "packages": [_package_summary(revision) for revision in installed.revisions],
                    "rollback": asdict(target.pin) if can_rollback else None}

    def review_rollback(self, generation: UUID, *, authorize: Callable[[], None]) -> dict:
        with self._lock:
            target = self._rollback_target
            now = self._clock()
            if (target is None or target.generation != generation or not math.isfinite(now)
                    or self._attempted_installs >= _INSTALLATION_LIMIT):
                raise StaleSkillReview("no rollback target for this generation")
            self._pending = None
            self._pending_rollback = None
            permit = ImportPermit(self._scope, target.pin, _PERMISSIONS)
            review = self._registry.review_rollback(generation, permit, scope=self._scope)
            pending = _RollbackReview(review, now)
            self._authorize_publication(self._candidate_closure(review.previous, self.installed), authorize)
            if not pending.is_current(self._clock()):
                raise StaleSkillReview("skill rollback review is no longer current")
            self._pending_rollback = pending
            return {"review_id": str(review.review_id), "generation": str(review.generation),
                    "current": _package_summary(review.current), "previous": _package_summary(review.previous)}

    def rollback(self, review_id: UUID, generation: UUID, *, authorize: Callable[[], None]) -> InstalledSkillSet:
        with self._lock:
            pending = self._pending_rollback
            if pending is None or not pending.is_current(self._clock()) or generation != self.installed.generation:
                self._pending_rollback = None
                raise StaleSkillReview("skill rollback review is no longer current")
            review = pending.review
            if review.review_id != review_id or review.generation != generation:
                raise StaleSkillReview("skill rollback review is no longer current")
            self._pending_rollback = None
            self._attempted_installs += 1
            proposed = self._candidate_closure(review.previous, self.installed)

            def authorize_publication() -> None:
                self._authorize_publication(proposed, authorize)
                if not pending.is_current(self._clock()):
                    raise StaleSkillReview("skill rollback review is no longer current")

            permit = ImportPermit(self._scope, review.previous.pin, _PERMISSIONS)
            approval = SkillInstallationApproval(self._scope, review_id)
            installed = self._registry.rollback(review, permit, scope=self._scope, trusted_approvals=frozenset({approval}),
                                                authorize_publication=authorize_publication)
            self._pending_removal = None
            self._pending_activation = self._active_activation = None
            self._rollback_target = None
            return installed

    def review_removal(
        self, generation: UUID, pin: SkillPackagePin, *, channel: UUID, authorize: Callable[[], None],
    ) -> dict:
        with self._lock:
            now = self._clock()
            if generation != self.installed.generation or not math.isfinite(now):
                raise StaleSkillReview("skill removal review is no longer current")
            self._pending_removal = None
            review = self._registry.review_removal(generation, pin, scope=self._scope)
            pending = _RemovalReview(review, channel, now)
            authorize()
            if not pending.is_current(self._clock()) or generation != self.installed.generation:
                raise StaleSkillReview("skill removal review is no longer current")
            self._pending_removal = pending
            return {"review_id": str(review.review_id), "generation": str(review.generation),
                    "current": _package_summary(review.current)}

    def remove(
        self, review_id: UUID, generation: UUID, *, channel: UUID, authorize: Callable[[], None],
    ) -> InstalledSkillSet:
        with self._lock:
            pending = self._pending_removal
            if (pending is None or not pending.is_current(self._clock())
                    or pending.review.generation != self.installed.generation):
                self._pending_removal = None
                raise StaleSkillReview("skill removal review is no longer current")
            review = pending.review
            if review.review_id != review_id or review.generation != generation or pending.channel != channel:
                raise StaleSkillReview("skill removal review is no longer current")
            self._pending_removal = None

            def authorize_publication() -> None:
                authorize()
                if not pending.is_current(self._clock()):
                    raise StaleSkillReview("skill removal review is no longer current")

            approval = SkillInstallationApproval(self._scope, review_id)
            installed = self._registry.remove(review, scope=self._scope, trusted_approvals=frozenset({approval}),
                                               authorize_publication=authorize_publication)
            self._pending = self._pending_rollback = None
            self._pending_activation = self._active_activation = None
            self._rollback_target = None
            return installed

    def _activation_permits(self, installed: InstalledSkillSet, pin: SkillPackagePin) -> tuple[ImportPermit, ...]:
        dependencies = {revision.pin: revision.dependencies for revision in installed.revisions}
        closure = self._dependency_closure(pin, dependencies)
        self._require_unwithdrawn(closure)
        return tuple(ImportPermit(self._scope, current, _PERMISSIONS) for current in dependencies if current in closure)

    def _activation_package(self, generation: UUID, pin: SkillPackagePin, action: str
                            ) -> tuple[VerifiedSkillPackage, tuple[ImportPermit, ...]]:
        installed = self.installed
        if installed.generation != generation:
            raise SkillExchangeRejected("activation requires the current installed generation")
        permits = self._activation_permits(installed, pin)
        package = self._registry.resolve_installed(pin, permits, scope=self._scope, expected_generation=generation)
        if action not in package.capabilities:
            raise SkillExchangeRejected("activation action is not supported by the installed skill")
        return package, permits

    def review_activation(
        self, generation: UUID, pin: SkillPackagePin, action: str, *, channel: UUID, authorize: Callable[[], None],
    ) -> dict:
        with self._lock:
            now = self._clock()
            package, permits = self._activation_package(generation, pin, action)
            draft = _ActivationGrant(uuid4(), channel, generation, pin, action, permits, now, now + _REVIEW_LIFETIME)
            preview = {"review_id": str(draft.id), "generation": str(generation), "package": _package_summary(package),
                       "action": action, "guidance": package.guidance()}
            self._authorize_publication((permit.pin for permit in permits), authorize)
            if not draft.is_current(self._clock()) or self.installed.generation != generation:
                raise StaleSkillReview("skill activation review is no longer current")
            self._pending_activation = draft
            return preview

    def _verify_activation(self, grant: _ActivationGrant, authorize: Callable[[], None]) -> float:
        started = self._clock()
        if not grant.is_current(started):
            raise SkillExchangeRejected("skill activation grant is no longer current")
        _, current_permits = self._activation_package(grant.generation, grant.pin, grant.action)
        if current_permits != grant.permits:
            raise SkillExchangeRejected("skill activation permits changed")
        self._authorize_publication((permit.pin for permit in current_permits), authorize)
        now = self._clock()
        if not started <= now < grant.expires_at or self.installed.generation != grant.generation:
            raise SkillExchangeRejected("skill activation grant is no longer current")
        return now

    def activate(
        self, review_id: UUID, generation: UUID, *, channel: UUID, pairing_deadline: float,
        authorize: Callable[[], None],
    ) -> dict:
        with self._lock:
            pending = self._pending_activation
            if (pending is None or pending.id != review_id or pending.generation != generation
                    or pending.channel != channel):
                raise StaleSkillReview("skill activation review is no longer current")
            self._pending_activation = None
            if not pending.is_current(self._clock()):
                raise StaleSkillReview("skill activation review is no longer current")
            now = self._verify_activation(pending, authorize)
            expires_at = min(now + _ACTIVATION_LIFETIME, pairing_deadline)
            if expires_at <= now:
                raise SkillPairingExpired
            active = replace(pending, id=uuid4(), observed_at=now, expires_at=expires_at)
            self._active_activation = active
            return active.receipt(now)

    def _verified_active(
        self, activation_id: UUID, generation: UUID, channel: UUID, authorize: Callable[[], None],
    ) -> tuple[_ActivationGrant, float]:
        active = self._active_activation
        if (active is None or active.id != activation_id or active.generation != generation
                or active.channel != channel):
            raise SkillExchangeRejected("skill activation grant is no longer current")
        try:
            return active, self._verify_activation(active, authorize)
        except (SkillExchangeRejected, SkillPairingExpired):
            self._active_activation = None
            raise

    def activation_status(
        self, activation_id: UUID, generation: UUID, *, channel: UUID, authorize: Callable[[], None],
    ) -> dict:
        with self._lock:
            active, now = self._verified_active(activation_id, generation, channel, authorize)
            self._active_activation = replace(active, observed_at=now)
            return active.receipt(now)

    def deactivate(
        self, activation_id: UUID, generation: UUID, *, channel: UUID, authorize: Callable[[], None],
    ) -> dict:
        with self._lock:
            self._verified_active(activation_id, generation, channel, authorize)
            self._active_activation = None
            return {"revoked": True}


def _install_input(raw: bytes) -> tuple[UUID, str]:
    payload = _decode(raw)
    if (type(payload) is not dict or payload.keys() != {"review_id", "archive_digest"}
            or any(type(value) is not str for value in payload.values())):
        raise ValueError("invalid skill installation request")
    digest = payload["archive_digest"]
    review_id = UUID(payload["review_id"])
    if str(review_id) != payload["review_id"] or review_id.version != 4 or not re.fullmatch(r"[a-f0-9]{64}", digest):
        raise ValueError("invalid skill installation review")
    return review_id, digest


def _canonical_id(text: str) -> UUID:
    identifier = UUID(text)
    if identifier.version != 4 or str(identifier) != text:
        raise ValueError("invalid skill request identifier")
    return identifier


def _request_ids(raw: bytes, *keys: str) -> tuple[UUID, ...]:
    payload = _decode(raw)
    if type(payload) is not dict or payload.keys() != set(keys) or any(type(value) is not str for value in payload.values()):
        raise ValueError("invalid skill request")
    return tuple(_canonical_id(payload[key]) for key in keys)


def _generation_and_pin(payload: dict) -> tuple[UUID, SkillPackagePin]:
    pin, generation = payload["pin"], payload["generation"]
    if (type(generation) is not str
            or type(pin) is not dict or pin.keys() != {"name", "version", "digest"}
            or any(type(value) is not str for value in pin.values())
            or not 1 <= len(pin["name"]) <= 64 or not re.fullmatch(r"[a-z0-9]+(-[a-z0-9]+)*", pin["name"])
            or not 1 <= len(pin["version"]) <= 32 or not re.fullmatch(r"(0|[1-9][0-9]*)(\.(0|[1-9][0-9]*)){2}", pin["version"])
            or not re.fullmatch(r"[a-f0-9]{64}", pin["digest"])):
        raise ValueError("invalid installed skill pin request")
    return _canonical_id(generation), SkillPackagePin(**pin)


def _removal_input(raw: bytes) -> tuple[UUID, SkillPackagePin]:
    payload = _decode(raw)
    if type(payload) is not dict or payload.keys() != {"generation", "pin"}:
        raise ValueError("invalid skill removal request")
    return _generation_and_pin(payload)


def _activation_input(raw: bytes) -> tuple[UUID, SkillPackagePin, str]:
    payload = _decode(raw)
    if type(payload) is not dict or payload.keys() != {"generation", "pin", "action"}:
        raise ValueError("invalid skill activation request")
    action = payload["action"]
    if type(action) is not str or action not in _ACTIVATION_ACTIONS:
        raise ValueError("invalid skill activation request")
    return (*_generation_and_pin(payload), action)


def _json(payload: dict) -> JSONResponse:
    return JSONResponse(payload, headers={"Cache-Control": "no-store"})


def _receipt(installed: InstalledSkillSet) -> JSONResponse:
    return _json({"generation": str(installed.generation), "pins": [asdict(pin) for pin in installed.pins]})


def create_app(token: str, operator: LocalSkillOperator | None = None, *,
               pairing: PrivateSkillPairing | None = None, clock: Callable[[], float] = monotonic,
               lifespan: Lifespan[FastAPI] | None = None, marketplace: SkillMarketplace | None = None,
               market_reports: MarketplaceReports | None = None) -> FastAPI:
    if type(token) is not str or not re.fullmatch(r"[A-Za-z0-9_-]{32,256}", token):
        raise ValueError("configure a distinct local skill operator bearer")
    expected = token.encode("ascii")
    operator = operator if operator is not None else LocalSkillOperator()
    app = FastAPI(openapi_url=None, docs_url=None, redoc_url=None, redirect_slashes=False, lifespan=lifespan)
    pairing_closed = False
    channel = uuid4()
    pairing_deadline = pairing.expires_at if pairing is not None else math.inf

    def require_pairing() -> None:
        nonlocal pairing_closed
        if pairing is not None:
            pairing_closed = pairing_closed or not pairing.issued_at <= clock() < pairing.expires_at
            if pairing_closed:
                raise SkillPairingExpired

    def trusted_address(request: Request) -> bool:
        hosts = request.headers.getlist("host")
        if request.client is None or len(hosts) != 1:
            return False
        if pairing is None:
            return (request.client.host == "127.0.0.1"
                    and re.fullmatch(r"127\.0\.0\.1(?::[0-9]{1,5})?", hosts[0]) is not None)
        return (request.scope["scheme"] == "https" and request.client.host == str(pairing.peer)
                and hosts[0] == pairing.authority and not request.scope.get("query_string"))

    def request_denial(request: Request) -> JSONResponse | None:
        if not trusted_address(request):
            return _error(403, "policy_blocked")
        if not _authorized(request, expected):
            return _error(401, "unauthorized")
        try:
            require_pairing()
        except SkillPairingExpired:
            return _error(403, "policy_blocked")
        return None

    async def read(request: Request, limit: int, media_type: str) -> bytes | JSONResponse:
        denial = request_denial(request)
        if denial is not None:
            return denial
        try:
            async with asyncio.timeout(3):
                raw = await _read_wire(request, limit, media_type=media_type)
            require_pairing()
        except SkillPairingExpired:
            return _error(403, "policy_blocked")
        except ClientDisconnect:
            return _error(400, "disconnected")
        except TimeoutError:
            return _error(429, "timeout")
        return _error(_HTTP_FAILURES[raw], raw.value) if isinstance(raw, Failure) else raw

    def preview_archive(data: bytes) -> JSONResponse:
        try:
            review = operator.review(data, authorize=require_pairing)
        except SkillPairingExpired:
            return _error(403, "policy_blocked")
        except StaleSkillReview:
            return _error(409, "review_stale")
        except SkillWithdrawn:
            return _error(410, "skill_withdrawn")
        except SkillExchangeRejected:
            return _error(400, "archive_rejected")
        return _json(review)

    @app.post("/v1/local-skills/review")
    async def review_archive(request: Request) -> JSONResponse:
        data = await read(request, _ARCHIVE_LIMIT, "application/zip")
        return data if isinstance(data, JSONResponse) else preview_archive(data)

    @app.get("/v1/local-skills/marketplace")
    async def marketplace_catalog(request: Request) -> JSONResponse:
        denial = request_denial(request)
        if denial is not None:
            return denial
        try:
            withdrawn = operator.withdrawn_pins()
            catalog = marketplace.catalog(excluding=withdrawn) if marketplace is not None else {"entries": []}
            current_withdrawn = operator.withdrawn_pins()
            require_pairing()
            if withdrawn != current_withdrawn:
                return _error(409, "marketplace_changed")
        except SkillPairingExpired:
            return _error(403, "policy_blocked")
        except SkillExchangeRejected:
            return _error(503, "marketplace_unavailable")
        return _json(catalog)

    @app.post("/v1/local-skills/marketplace-review")
    async def marketplace_review(request: Request) -> JSONResponse:
        if marketplace is None:
            denial = request_denial(request)
            return denial if denial is not None else _error(409, "marketplace_entry_unavailable")
        data = await read(request, MARKETPLACE_REVIEW_LIMIT, "application/json")
        if isinstance(data, JSONResponse):
            return data
        try:
            archive = marketplace.approved_archive(data)
        except SkillExchangeRejected:
            return _error(409, "marketplace_entry_unavailable")
        return preview_archive(archive)

    @app.post("/v1/local-skills/marketplace-report")
    async def marketplace_report(request: Request) -> JSONResponse:
        if marketplace is None or market_reports is None:
            denial = request_denial(request)
            return denial if denial is not None else _error(503, "marketplace_reporting_unavailable")
        data = await read(request, MARKETPLACE_REPORT_LIMIT, "application/json")
        if isinstance(data, JSONResponse):
            return data
        try:
            if request.scope.get("query_string"):
                raise ValueError("marketplace report only accepts JSON")
            report = MarketplaceReport.from_wire(data)
        except (ValueError, RecursionError):
            return _error(400, "invalid_request")
        try:
            marketplace.require_approved_entry(report.pin, report.archive_digest)
        except SkillExchangeRejected:
            return _error(409, "marketplace_entry_unavailable")
        try:
            identifier = market_reports.record(
                report, authorize=lambda: operator.authorize_marketplace_report(report.pin, require_pairing),
            )
        except SkillPairingExpired:
            return _error(403, "policy_blocked")
        except SkillWithdrawn:
            return _error(410, "skill_withdrawn")
        except (SkillExchangeRejected, MarketplaceReportsUnavailable, OSError):
            return _error(503, "marketplace_reporting_unavailable")
        return _json({"report_id": identifier, "status": "received"})

    @app.post("/v1/local-skills/install")
    async def install_archive(request: Request) -> JSONResponse:
        data = await read(request, 256, "application/json")
        if isinstance(data, JSONResponse):
            return data
        try:
            review_id, digest = _install_input(data)
            installed = operator.install(review_id, digest, authorize=require_pairing)
        except SkillPairingExpired:
            return _error(403, "policy_blocked")
        except StaleSkillReview:
            return _error(409, "review_stale")
        except SkillWithdrawn:
            return _error(410, "skill_withdrawn")
        except SkillExchangeRejected:
            return _error(409, "installation_rejected")
        except (ValueError, RecursionError):
            return _error(400, "invalid_request")
        return _receipt(installed)

    @app.get("/v1/local-skills/installed")
    async def installed_catalog(request: Request) -> JSONResponse:
        denial = request_denial(request)
        if denial is not None:
            return denial
        try:
            catalog = operator.installed_catalog()
            require_pairing()
        except SkillPairingExpired:
            return _error(403, "policy_blocked")
        return _json(catalog)

    @app.post("/v1/local-skills/rollback-review")
    async def review_rollback(request: Request) -> JSONResponse:
        data = await read(request, 256, "application/json")
        if isinstance(data, JSONResponse):
            return data
        try:
            generation, = _request_ids(data, "generation")
            review = operator.review_rollback(generation, authorize=require_pairing)
        except SkillPairingExpired:
            return _error(403, "policy_blocked")
        except SkillWithdrawn:
            return _error(410, "skill_withdrawn")
        except (SkillExchangeRejected, StaleSkillReview):
            return _error(409, "rollback_unavailable")
        except (ValueError, RecursionError):
            return _error(400, "invalid_request")
        return _json(review)

    @app.post("/v1/local-skills/rollback")
    async def confirm_rollback(request: Request) -> JSONResponse:
        data = await read(request, 256, "application/json")
        if isinstance(data, JSONResponse):
            return data
        try:
            review_id, generation = _request_ids(data, "review_id", "generation")
            installed = operator.rollback(review_id, generation, authorize=require_pairing)
        except SkillPairingExpired:
            return _error(403, "policy_blocked")
        except StaleSkillReview:
            return _error(409, "review_stale")
        except SkillWithdrawn:
            return _error(410, "skill_withdrawn")
        except SkillExchangeRejected:
            return _error(409, "rollback_unavailable")
        except (ValueError, RecursionError):
            return _error(400, "invalid_request")
        return _receipt(installed)

    @app.post("/v1/local-skills/removal-review")
    async def review_removal(request: Request) -> JSONResponse:
        data = await read(request, 512, "application/json")
        if isinstance(data, JSONResponse):
            return data
        try:
            review = operator.review_removal(*_removal_input(data), channel=channel, authorize=require_pairing)
        except SkillPairingExpired:
            return _error(403, "policy_blocked")
        except StaleSkillReview:
            return _error(409, "review_stale")
        except SkillExchangeRejected:
            return _error(409, "removal_unavailable")
        except (ValueError, RecursionError):
            return _error(400, "invalid_request")
        return _json(review)

    @app.post("/v1/local-skills/remove")
    async def confirm_removal(request: Request) -> JSONResponse:
        data = await read(request, 256, "application/json")
        if isinstance(data, JSONResponse):
            return data
        try:
            installed = operator.remove(*_request_ids(data, "review_id", "generation"),
                                        channel=channel, authorize=require_pairing)
        except SkillPairingExpired:
            return _error(403, "policy_blocked")
        except StaleSkillReview:
            return _error(409, "review_stale")
        except SkillExchangeRejected:
            return _error(409, "removal_unavailable")
        except (ValueError, RecursionError):
            return _error(400, "invalid_request")
        return _receipt(installed)

    async def activation_request(request: Request, act: Callable[[bytes], dict], limit: int = 256) -> JSONResponse:
        data = await read(request, limit, "application/json")
        if isinstance(data, JSONResponse):
            return data
        try:
            return _json(act(data))
        except SkillPairingExpired:
            return _error(403, "policy_blocked")
        except StaleSkillReview:
            return _error(409, "review_stale")
        except SkillWithdrawn:
            return _error(410, "skill_withdrawn")
        except SkillExchangeRejected:
            return _error(409, "activation_unavailable")
        except (ValueError, RecursionError):
            return _error(400, "invalid_request")

    @app.post("/v1/local-skills/activation-review")
    async def activation_review(request: Request) -> JSONResponse:
        return await activation_request(request, lambda data: operator.review_activation(
            *_activation_input(data), channel=channel, authorize=require_pairing,
        ), 512)

    @app.post("/v1/local-skills/activate")
    async def activate(request: Request) -> JSONResponse:
        return await activation_request(request, lambda data: operator.activate(
            *_request_ids(data, "review_id", "generation"),
            channel=channel, pairing_deadline=pairing_deadline, authorize=require_pairing,
        ))

    @app.post("/v1/local-skills/activation-status")
    async def activation_status(request: Request) -> JSONResponse:
        return await activation_request(request, lambda data: operator.activation_status(
            *_request_ids(data, "activation_id", "generation"), channel=channel, authorize=require_pairing,
        ))

    @app.post("/v1/local-skills/deactivate")
    async def deactivate(request: Request) -> JSONResponse:
        return await activation_request(request, lambda data: operator.deactivate(
            *_request_ids(data, "activation_id", "generation"), channel=channel, authorize=require_pairing,
        ))

    return app


def _write_pairing(path: Path, pairing: PrivateSkillPairing, *, token: str, leaf: str, authority: str,
                   issued_at: datetime) -> None:
    payload = {
        "origin": f"https://{pairing.authority}", "token": token,
        "certificate": leaf, "certificateAuthority": authority,
        "issuedAt": issued_at.isoformat().replace("+00:00", "Z"),
        "expiresAt": (issued_at + timedelta(seconds=pairing.expires_at - pairing.issued_at)).isoformat().replace("+00:00", "Z"),
    }
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
        os.fchmod(stream.fileno(), 0o600)
        json.dump(payload, stream, separators=(",", ":"))


def _read_approved_archive(path: Path) -> bytes:
    descriptor = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(descriptor, "rb") as stream:
        metadata = os.fstat(stream.fileno())
        if not stat.S_ISREG(metadata.st_mode) or not 0 < metadata.st_size <= _ARCHIVE_LIMIT:
            raise SkillExchangeRejected("restore requires a bounded regular archive file")
        data = stream.read(_ARCHIVE_LIMIT + 1)
        if len(data) != metadata.st_size:
            raise SkillExchangeRejected("approved archive changed while reading")
        return data


def _operator_from_args(args: argparse.Namespace, withdrawals: SkillMarketplaceWithdrawals | None) -> LocalSkillOperator:
    if args.restore_installed_checkpoint is None:
        if any(value is not None for value in (args.approved_checkpoint_sha256, args.restore_scope, args.rollback_revision)) or args.approved_revision:
            raise SkillExchangeRejected("restore authorization needs a checkpoint")
        return LocalSkillOperator(withdrawals=withdrawals)
    if (args.approved_checkpoint_sha256 is None or re.fullmatch(r"[0-9a-f]{64}", args.approved_checkpoint_sha256) is None
            or args.restore_scope is None):
        raise SkillExchangeRejected("restore requires the trusted digest and scope")
    if args.save_installed_checkpoint == args.restore_installed_checkpoint:
        raise SkillExchangeRejected("a checkpoint save must use a new path")
    if len(args.approved_revision) > _REVISION_LIMIT:
        raise SkillExchangeRejected("too many restore revisions")
    archives = {}
    for name, version, digest, filename in args.approved_revision:
        pin = SkillPackagePin(name, version, digest)
        if pin in archives:
            raise SkillExchangeRejected("restore requires one archive per approved revision")
        archives[pin] = _read_approved_archive(Path(filename))
    return LocalSkillOperator.reopen_installed(
        args.restore_installed_checkpoint, expected_digest=args.approved_checkpoint_sha256,
        scope=args.restore_scope, archives=archives,
        rollback=SkillPackagePin(*args.rollback_revision) if args.rollback_revision else None,
        withdrawals=withdrawals,
    )


def main() -> None:
    import uvicorn

    parser = argparse.ArgumentParser(description="Run the local Skills review operator.")
    parser.add_argument("--lan-host", type=IPv4Address)
    parser.add_argument("--peer", type=IPv4Address)
    parser.add_argument("--tls-cert", type=Path)
    parser.add_argument("--tls-key", type=Path)
    parser.add_argument("--tls-ca", type=Path)
    parser.add_argument("--pairing-file", type=Path)
    parser.add_argument("--save-installed-checkpoint", type=Path, help="write a new installed checkpoint on a graceful stop")
    parser.add_argument("--restore-installed-checkpoint", type=Path, help="reopen an explicitly approved installed checkpoint")
    parser.add_argument("--approved-checkpoint-sha256")
    parser.add_argument("--restore-scope", type=UUID)
    parser.add_argument("--approved-revision", action="append", nargs=4, default=[], metavar=("NAME", "VERSION", "SHA256", "ARCHIVE"))
    parser.add_argument("--rollback-revision", nargs=3, metavar=("NAME", "VERSION", "SHA256"))
    parser.add_argument("--marketplace-revision", action="append", nargs=4, default=[], metavar=("NAME", "VERSION", "SHA256", "ARCHIVE"))
    parser.add_argument("--marketplace-withdrawals", type=Path, help="read the private, append-only withdrawal ledger")
    parser.add_argument("--marketplace-reports", type=Path, help="accept reports into the private prepared queue")
    args = parser.parse_args()
    port_value = os.environ.get("REPLYKIT_SKILL_OPERATOR_PORT", "")
    if re.fullmatch(r"[0-9]{1,5}", port_value) is None or not 1 <= (port := int(port_value)) <= 65535:
        parser.error("configure REPLYKIT_SKILL_OPERATOR_PORT as a valid local port")
    pairing_values = (args.lan_host, args.peer, args.tls_cert, args.tls_key, args.tls_ca, args.pairing_file)
    if any(pairing_values) and not all(pairing_values):
        parser.error("private pairing requires a host, peer, TLS certificate, key, CA and pairing file")
    if args.marketplace_revision and args.marketplace_withdrawals is None:
        parser.error("a curated marketplace requires a private withdrawal ledger")
    if args.marketplace_reports is not None and not args.marketplace_revision:
        parser.error("marketplace reporting requires a curated marketplace")
    try:
        withdrawals = SkillMarketplaceWithdrawals(args.marketplace_withdrawals) if args.marketplace_withdrawals else None
    except (OSError, ValueError):
        parser.error("provide a valid private marketplace withdrawal ledger")
    try:
        operator = _operator_from_args(args, withdrawals)
    except (OSError, ValueError):
        parser.error("restore requires a verified installed checkpoint and exact approved revision archives")
    if len(args.marketplace_revision) > MARKETPLACE_LIMIT:
        parser.error("too many curated marketplace revisions")
    try:
        marketplace = SkillMarketplace(tuple(
            (SkillPackagePin(name, version, digest), _read_approved_archive(Path(filename)))
            for name, version, digest, filename in args.marketplace_revision
        ), permission_ceiling=_PERMISSIONS) if args.marketplace_revision else None
    except (OSError, ValueError):
        parser.error("marketplace requires bounded, verified archives for exact approved pins")
    try:
        market_reports = MarketplaceReports(args.marketplace_reports) if args.marketplace_reports is not None else None
    except MarketplaceReportsUnavailable:
        parser.error("provide a valid private marketplace report queue")

    @asynccontextmanager
    async def lifespan(_app: FastAPI) -> AsyncIterator[None]:
        yield
        checkpoint_path = args.save_installed_checkpoint
        if checkpoint_path is None or not server.started or server.force_exit:
            return
        try:
            receipt = operator.save_installed_checkpoint(checkpoint_path)
        except CheckpointDurabilityUncertain as exc:
            raise RuntimeError(f"installed checkpoint was published with uncertain durability (SHA256 {exc.digest})") from None
        except (OSError, ValueError):
            raise RuntimeError("installed checkpoint could not be saved at the new local path") from None
        print(json.dumps(receipt, separators=(",", ":")), flush=True)

    if all(pairing_values):
        from services.runtime.managed_screenshot import _certificate_pin

        try:
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(args.tls_cert, args.tls_key, password="")
            leaf, authority = _certificate_pin(args.tls_cert), _certificate_pin(args.tls_ca)
            now = monotonic()
            issued_at = datetime.now(timezone.utc).replace(microsecond=0)
            pairing = PrivateSkillPairing(args.lan_host, port, args.peer, now, now + _PAIRING_LIFETIME)
            token = secrets.token_urlsafe(32)
            app = create_app(token, operator=operator, pairing=pairing, lifespan=lifespan, marketplace=marketplace,
                             market_reports=market_reports)
            _write_pairing(args.pairing_file, pairing, token=token, leaf=leaf, authority=authority, issued_at=issued_at)
        except (OSError, ValueError):
            parser.error("provide valid private addresses, TLS files and a new pairing path")
        config = uvicorn.Config(app, host=str(pairing.host), port=port, access_log=False, proxy_headers=False,
                                ssl_certfile=str(args.tls_cert), ssl_keyfile=str(args.tls_key), ssl_keyfile_password="")
    else:
        try:
            app = create_app(os.environ.get("REPLYKIT_SKILL_OPERATOR_TOKEN", ""), operator=operator,
                             lifespan=lifespan, marketplace=marketplace, market_reports=market_reports)
        except ValueError:
            parser.error("configure a distinct local skill operator bearer")
        config = uvicorn.Config(app, host="127.0.0.1", port=port, access_log=False, proxy_headers=False)

    server = uvicorn.Server(config)
    server.run()


if __name__ == "__main__":
    main()
