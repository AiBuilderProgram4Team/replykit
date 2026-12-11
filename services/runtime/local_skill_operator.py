import asyncio
import math
import os
import re
from collections.abc import Callable
from dataclasses import asdict, dataclass, field
from hashlib import sha256
from hmac import compare_digest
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
)
from services.runtime.skill_package import SkillPackagePin, VerifiedSkillPackage


_PERMISSIONS = frozenset({"selected_context"})
_REVIEW_LIFETIME = 120
_INSTALLATION_LIMIT = 64


class StaleSkillReview(ValueError):
    pass


@dataclass(frozen=True)
class _ArchiveReview:
    id: UUID
    digest: str
    issued_at: float
    data: bytes = field(repr=False)
    pin: SkillPackagePin
    installed_generation: UUID


def _package_summary(package: VerifiedSkillPackage) -> dict:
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
        self._attempted_installs = 0
        self._lock = Lock()

    @property
    def installed(self) -> InstalledSkillSet:
        return self._registry.installed(scope=self._scope)

    def review(self, data: bytes) -> dict:
        with self._lock:
            self._pending = None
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
            pending = _ArchiveReview(uuid4(), sha256(data).hexdigest(), now, data, package.pin, installed.generation)
            self._pending = pending
            return {"review_id": str(pending.id), "archive_digest": pending.digest, "package": _package_summary(package),
                    "guidance": package.guidance(), "previous_version": previous_pin.version if previous_pin else None,
                    "previous_package": previous_package}

    def install(self, review_id: UUID, digest: str) -> InstalledSkillSet:
        with self._lock:
            pending = self._pending
            now = self._clock()
            installed = self.installed
            if (pending is None or installed.generation != pending.installed_generation
                    or not pending.issued_at <= now < pending.issued_at + _REVIEW_LIFETIME):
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
            return self._registry.install(review, permits, scope=self._scope, trusted_approvals=frozenset({approval}))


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


def create_app(token: str, operator: LocalSkillOperator | None = None) -> FastAPI:
    if type(token) is not str or not re.fullmatch(r"[A-Za-z0-9_-]{32,256}", token):
        raise ValueError("configure a distinct local skill operator bearer")
    expected = token.encode("ascii")
    operator = operator if operator is not None else LocalSkillOperator()
    app = FastAPI(openapi_url=None, docs_url=None, redoc_url=None, redirect_slashes=False)

    async def read(request: Request, limit: int, media_type: str) -> bytes | JSONResponse:
        hosts = request.headers.getlist("host")
        if (request.client is None or request.client.host != "127.0.0.1" or len(hosts) != 1
                or not re.fullmatch(r"127\.0\.0\.1(?::[0-9]{1,5})?", hosts[0])):
            return _error(403, "policy_blocked")
        if not _authorized(request, expected):
            return _error(401, "unauthorized")
        try:
            async with asyncio.timeout(3):
                raw = await _read_wire(request, limit, media_type=media_type)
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
            review = operator.review(data)
        except SkillExchangeRejected:
            return _error(400, "archive_rejected")
        return JSONResponse(review, headers={"Cache-Control": "no-store"})

    @app.post("/v1/local-skills/install")
    async def install_archive(request: Request) -> JSONResponse:
        data = await read(request, 256, "application/json")
        if isinstance(data, JSONResponse):
            return data
        try:
            review_id, digest = _install_input(data)
            installed = operator.install(review_id, digest)
        except StaleSkillReview:
            return _error(409, "review_stale")
        except SkillExchangeRejected:
            return _error(409, "installation_rejected")
        except (ValueError, RecursionError):
            return _error(400, "invalid_request")
        return JSONResponse({"generation": str(installed.generation), "pins": [asdict(pin) for pin in installed.pins]},
                            headers={"Cache-Control": "no-store"})

    return app


def main() -> None:
    import uvicorn

    try:
        port = int(os.environ.get("REPLYKIT_SKILL_OPERATOR_PORT", ""))
        if not 1 <= port <= 65535:
            raise ValueError
        app = create_app(os.environ.get("REPLYKIT_SKILL_OPERATOR_TOKEN", ""))
    except ValueError:
        raise SystemExit("Configure a local skill operator port and a distinct random bearer.") from None
    uvicorn.run(app, host="127.0.0.1", port=port, access_log=False, proxy_headers=False)


if __name__ == "__main__":
    main()
