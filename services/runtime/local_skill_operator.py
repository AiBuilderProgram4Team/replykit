import argparse
import asyncio
import json
import math
import os
import re
import secrets
import ssl
from collections.abc import Callable
from dataclasses import asdict, dataclass, field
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

from services.runtime.gateway import _HTTP_FAILURES, _authorized, _error, _read_wire
from services.runtime.harness import Failure, _decode
from services.runtime.skill_exchange import (
    _ARCHIVE_LIMIT, ImportPermit, InstalledSkillSet, SkillExchangeRejected, SkillInstallationApproval, SkillQuarantine,
    SkillRevisionEvidence, SkillRollbackReview,
)
from services.runtime.skill_package import SkillPackagePin, VerifiedSkillPackage


_PERMISSIONS = frozenset({"selected_context"})
_REVIEW_LIFETIME = 120
_INSTALLATION_LIMIT = 64
_PAIRING_LIFETIME = 900
_PRIVATE_NETWORKS = tuple(map(IPv4Network, ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")))


class StaleSkillReview(ValueError):
    pass


class SkillPairingExpired(ValueError):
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


def _package_summary(package: VerifiedSkillPackage | SkillRevisionEvidence) -> dict:
    return {
        "pin": asdict(package.pin), "source": package.source, "source_revision": package.source_revision,
        "license": package.license, "permissions": sorted(package.permissions),
        "capabilities": sorted(package.capabilities), "context_requirements": sorted(package.context_requirements),
        "dependencies": [asdict(pin) for pin in package.dependencies],
    }


class LocalSkillOperator:
    def __init__(self, *, clock: Callable[[], float] = monotonic) -> None:
        self._scope = uuid4()
        self._registry = SkillQuarantine(self._scope)
        self._clock = clock
        self._pending: _ArchiveReview | None = None
        self._rollback_target: _RollbackTarget | None = None
        self._pending_rollback: _RollbackReview | None = None
        self._attempted_installs = 0
        self._lock = Lock()

    @property
    def installed(self) -> InstalledSkillSet:
        return self._registry.installed(scope=self._scope)

    def review(self, data: bytes, *, authorize: Callable[[], None] | None = None) -> dict:
        with self._lock:
            self._pending = None
            self._pending_rollback = None
            now = self._clock()
            if self._attempted_installs >= _INSTALLATION_LIMIT or not math.isfinite(now):
                raise SkillExchangeRejected("local skill review is unavailable")
            package = self._registry.preview_archive(data, scope=self._scope, permission_ceiling=_PERMISSIONS)
            installed = self.installed
            previous_pin = next((pin for pin in installed.pins if pin.name == package.pin.name), None)
            previous_package = None
            if previous_pin is not None:
                permissions, capabilities = installed.permissions_and_capabilities(previous_pin)
                previous_package = {"pin": asdict(previous_pin), "permissions": sorted(permissions),
                                    "capabilities": sorted(capabilities)}
            if authorize is not None:
                authorize()
            pending = _ArchiveReview(uuid4(), sha256(data).hexdigest(), now, data, package.pin, installed.generation)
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
            pins = [pin for pin in installed.pins if pin.name != pending.pin.name] + [pending.pin]
            permits = tuple(ImportPermit(self._scope, pin, _PERMISSIONS) for pin in pins)
            self._registry.stage_archive(pending.data, permits[-1])
            review = self._registry.review_installation(permits, scope=self._scope)
            approval = SkillInstallationApproval(self._scope, review.review_id)

            def authorize_publication() -> None:
                if authorize is not None:
                    authorize()
                if not pending.is_current(self._clock()):
                    raise StaleSkillReview("skill archive review is no longer current")

            updated = self._registry.install(review, permits, scope=self._scope, trusted_approvals=frozenset({approval}),
                                             authorize_publication=authorize_publication)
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
            authorize()
            self._pending_rollback = _RollbackReview(review, now)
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

            def authorize_publication() -> None:
                authorize()
                if not pending.is_current(self._clock()):
                    raise StaleSkillReview("skill rollback review is no longer current")

            permit = ImportPermit(self._scope, review.previous.pin, _PERMISSIONS)
            approval = SkillInstallationApproval(self._scope, review_id)
            installed = self._registry.rollback(review, permit, scope=self._scope, trusted_approvals=frozenset({approval}),
                                                authorize_publication=authorize_publication)
            self._rollback_target = None
            return installed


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


def _rollback_ids(raw: bytes, *keys: str) -> tuple[UUID, ...]:
    payload = _decode(raw)
    if type(payload) is not dict or payload.keys() != set(keys) or any(type(value) is not str for value in payload.values()):
        raise ValueError("invalid skill rollback request")
    ids = tuple(UUID(payload[key]) for key in keys)
    if any(identifier.version != 4 or str(identifier) != payload[key] for key, identifier in zip(keys, ids, strict=True)):
        raise ValueError("invalid skill rollback identifier")
    return ids


def _json(payload: dict) -> JSONResponse:
    return JSONResponse(payload, headers={"Cache-Control": "no-store"})


def _receipt(installed: InstalledSkillSet) -> JSONResponse:
    return _json({"generation": str(installed.generation), "pins": [asdict(pin) for pin in installed.pins]})


def create_app(token: str, operator: LocalSkillOperator | None = None, *,
               pairing: PrivateSkillPairing | None = None, clock: Callable[[], float] = monotonic) -> FastAPI:
    if type(token) is not str or not re.fullmatch(r"[A-Za-z0-9_-]{32,256}", token):
        raise ValueError("configure a distinct local skill operator bearer")
    expected = token.encode("ascii")
    operator = operator if operator is not None else LocalSkillOperator()
    app = FastAPI(openapi_url=None, docs_url=None, redoc_url=None, redirect_slashes=False)
    pairing_closed = False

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

    @app.post("/v1/local-skills/review")
    async def review_archive(request: Request) -> JSONResponse:
        data = await read(request, _ARCHIVE_LIMIT, "application/zip")
        if isinstance(data, JSONResponse):
            return data
        try:
            review = operator.review(data, authorize=require_pairing)
        except SkillPairingExpired:
            return _error(403, "policy_blocked")
        except SkillExchangeRejected:
            return _error(400, "archive_rejected")
        return _json(review)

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
            generation, = _rollback_ids(data, "generation")
            review = operator.review_rollback(generation, authorize=require_pairing)
        except SkillPairingExpired:
            return _error(403, "policy_blocked")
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
            review_id, generation = _rollback_ids(data, "review_id", "generation")
            installed = operator.rollback(review_id, generation, authorize=require_pairing)
        except SkillPairingExpired:
            return _error(403, "policy_blocked")
        except StaleSkillReview:
            return _error(409, "review_stale")
        except SkillExchangeRejected:
            return _error(409, "rollback_unavailable")
        except (ValueError, RecursionError):
            return _error(400, "invalid_request")
        return _receipt(installed)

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


def main() -> None:
    import uvicorn

    parser = argparse.ArgumentParser(description="Run the local Skills review operator.")
    parser.add_argument("--lan-host", type=IPv4Address)
    parser.add_argument("--peer", type=IPv4Address)
    parser.add_argument("--tls-cert", type=Path)
    parser.add_argument("--tls-key", type=Path)
    parser.add_argument("--tls-ca", type=Path)
    parser.add_argument("--pairing-file", type=Path)
    args = parser.parse_args()
    port_value = os.environ.get("REPLYKIT_SKILL_OPERATOR_PORT", "")
    if re.fullmatch(r"[0-9]{1,5}", port_value) is None or not 1 <= (port := int(port_value)) <= 65535:
        parser.error("configure REPLYKIT_SKILL_OPERATOR_PORT as a valid local port")
    selected = vars(args).values()
    if not any(selected):
        try:
            app = create_app(os.environ.get("REPLYKIT_SKILL_OPERATOR_TOKEN", ""))
        except ValueError:
            parser.error("configure a distinct local skill operator bearer")
        uvicorn.run(app, host="127.0.0.1", port=port, access_log=False, proxy_headers=False)
        return
    if not all(selected):
        parser.error("private pairing requires a host, peer, TLS certificate, key, CA and pairing file")
    from services.runtime.managed_screenshot import _certificate_pin

    try:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(args.tls_cert, args.tls_key, password="")
        leaf, authority = _certificate_pin(args.tls_cert), _certificate_pin(args.tls_ca)
        now = monotonic()
        issued_at = datetime.now(timezone.utc).replace(microsecond=0)
        pairing = PrivateSkillPairing(args.lan_host, port, args.peer, now, now + _PAIRING_LIFETIME)
        token = secrets.token_urlsafe(32)
        app = create_app(token, pairing=pairing)
        _write_pairing(args.pairing_file, pairing, token=token, leaf=leaf, authority=authority, issued_at=issued_at)
    except (OSError, ValueError):
        parser.error("provide valid private addresses, TLS files and a new pairing path")
    uvicorn.run(app, host=str(pairing.host), port=port, access_log=False, proxy_headers=False,
                ssl_certfile=str(args.tls_cert), ssl_keyfile=str(args.tls_key), ssl_keyfile_password="")


if __name__ == "__main__":
    main()
