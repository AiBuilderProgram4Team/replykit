import asyncio
import json
import re
from collections.abc import Awaitable, Callable
from dataclasses import dataclass, field, replace
from datetime import datetime, timezone
from functools import partial
from hashlib import sha256
from hmac import compare_digest
from time import monotonic as _monotonic
from typing import Any, TypeVar
from uuid import UUID

from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse
from starlette.requests import ClientDisconnect

from services.runtime.gateway_quota import QuotaUnavailable, SQLiteDispatchQuota
from services.runtime.harness import Authority, Budget, Failure, GenerationInput, InstalledSkillSelection, Provider, execute


_HTTP_FAILURES = {
    Failure.INVALID_REQUEST: 400,
    Failure.POLICY_BLOCKED: 403,
    Failure.EXPIRED: 403,
    Failure.TIMEOUT: 429,
    Failure.REQUEST_TOO_LARGE: 429,
    Failure.RESPONSE_TOO_LARGE: 429,
    Failure.INVALID_OUTPUT: 503,
    Failure.QUOTA_EXCEEDED: 429,
    Failure.QUOTA_UNAVAILABLE: 503,
}
Outcome = TypeVar("Outcome")


@dataclass(frozen=True)
class AccountLimits:
    requests_per_window: int
    window_seconds: int
    max_dispatches: int
    max_cost_nano_usd: int
    dispatch_cost_nano_usd: int

    def __post_init__(self) -> None:
        positive = (self.requests_per_window, self.window_seconds, self.max_dispatches)
        costs = (self.max_cost_nano_usd, self.dispatch_cost_nano_usd)
        if any(type(value) is not int or value <= 0 for value in positive) or any(
            type(value) is not int or value < 0 for value in costs
        ):
            raise ValueError("invalid gateway account limits")


@dataclass(frozen=True)
class GatewayAccount:
    bearer_token: str = field(repr=False)
    owner_id: str
    authorized_scope: Callable[[], Authority | None]
    provider: Provider
    limits: AccountLimits | None
    quota_id: UUID | None = None
    installed_skill: InstalledSkillSelection | None = None


@dataclass
class _AccountUsage:
    limits: AccountLimits
    durable_reservation: Callable[[], Awaitable[bool]] | None = None
    resets_at: float = 0
    attempts: int = 0
    dispatches: int = 0
    spent: int = 0

    def admit_attempt(self, now: float) -> bool:
        if not self.resets_at or now >= self.resets_at:
            self.resets_at = now + self.limits.window_seconds
            self.attempts = 0
        if self.attempts >= self.limits.requests_per_window:
            return False
        self.attempts += 1
        return True

    async def reserve_dispatch(self) -> Failure | None:
        if self.durable_reservation is not None:
            try:
                allowed = await self.durable_reservation()
            except QuotaUnavailable:
                return Failure.QUOTA_UNAVAILABLE
            return None if allowed else Failure.QUOTA_EXCEEDED

        cost = self.spent + self.limits.dispatch_cost_nano_usd
        if self.dispatches >= self.limits.max_dispatches or cost > self.limits.max_cost_nano_usd:
            return Failure.QUOTA_EXCEEDED
        self.dispatches += 1
        self.spent = cost
        return None


@dataclass(frozen=True)
class _Route:
    owner_id: str
    authorized_scope: Callable[[], Authority | None]
    provider: Provider
    capacity: asyncio.Lock
    transport_capacity: asyncio.Lock
    usage: _AccountUsage | None
    installed_skill: InstalledSkillSelection | None

    @classmethod
    def for_account(cls, account: GatewayAccount, usage: _AccountUsage | None) -> "_Route":
        transport_capacity = asyncio.Lock()
        provider = account.provider

        async def generate(prompt: GenerationInput) -> bytes:
            async with transport_capacity:
                return await provider.generate(prompt)

        return cls(
            account.owner_id, account.authorized_scope, replace(provider, generate=generate),
            asyncio.Lock(), transport_capacity, usage, account.installed_skill,
        )


def _error(status: int, code: str) -> JSONResponse:
    headers = {"Cache-Control": "no-store", "Connection": "close"}
    if status == 401:
        headers["WWW-Authenticate"] = "Bearer"
    return JSONResponse({"error": code}, status_code=status, headers=headers)


def _bearer_digest(request: Request) -> bytes | None:
    headers = request.headers.getlist("authorization")
    if len(headers) != 1:
        return None
    scheme, _, token = headers[0].partition(" ")
    if scheme.lower() != "bearer" or not re.fullmatch(r"[A-Za-z0-9_-]{32,}", token):
        return None
    return sha256(token.encode("ascii")).digest()


def _authorized(request: Request, expected: bytes) -> bool:
    digest = _bearer_digest(request)
    return digest is not None and compare_digest(digest, sha256(expected).digest())


async def _read_wire(request: Request, limit: int, *, media_type: str) -> bytes | Failure:
    content_type = request.headers.get("content-type", "").partition(";")[0].strip().lower()
    encoding = request.headers.get("content-encoding", "identity").strip().lower()
    if content_type != media_type or encoding != "identity":
        return Failure.INVALID_REQUEST

    sizes = request.headers.getlist("content-length")
    if len(sizes) > 1:
        return Failure.INVALID_REQUEST
    if sizes:
        if not sizes[0].isascii() or not sizes[0].isdigit():
            return Failure.INVALID_REQUEST
        try:
            declared = int(sizes[0])
        except ValueError:
            return Failure.REQUEST_TOO_LARGE
        if declared > limit:
            return Failure.REQUEST_TOO_LARGE

    body = bytearray()
    async for chunk in request.stream():
        if len(body) + len(chunk) > limit:
            return Failure.REQUEST_TOO_LARGE
        body.extend(chunk)
    if sizes and len(body) != declared:
        return Failure.INVALID_REQUEST
    return bytes(body)


async def _read_json_wire(request: Request, limit: int) -> bytes | Failure:
    return await _read_wire(request, limit, media_type="application/json")


async def _run_until_disconnect(
    request: Request,
    outcome: Awaitable[Outcome],
) -> Outcome | None:
    async def disconnected() -> None:
        while (await request.receive())["type"] != "http.disconnect":
            pass

    execution = asyncio.ensure_future(outcome)
    connection = asyncio.create_task(disconnected())
    try:
        await asyncio.wait({execution, connection}, return_when=asyncio.FIRST_COMPLETED)
        return None if connection.done() else execution.result()
    finally:
        for task in (execution, connection):
            if not task.done():
                task.cancel()
        await asyncio.gather(execution, connection, return_exceptions=True)


def _utc_now() -> datetime:
    return datetime.now(timezone.utc)


def create_app(
    *,
    bearer_token: str,
    owner_id: str,
    authorized_scope: Callable[[], Authority | None],
    provider: Provider,
    budget: Budget = Budget(),
    clock: Callable[[], datetime] = _utc_now,
    synthetic_request: dict[str, Any] | None = None,
    installed_skill: InstalledSkillSelection | None = None,
) -> FastAPI:
    return _build_app(
        (GatewayAccount(bearer_token, owner_id, authorized_scope, provider, None, installed_skill=installed_skill),),
        budget=budget, clock=clock, monotonic=_monotonic, synthetic_request=synthetic_request,
    )


def create_account_app(
    accounts: tuple[GatewayAccount, ...],
    *,
    budget: Budget = Budget(),
    clock: Callable[[], datetime] = _utc_now,
    monotonic: Callable[[], float] = _monotonic,
    synthetic_request: dict[str, Any] | None = None,
    quota_store: SQLiteDispatchQuota | None = None,
) -> FastAPI:
    if not accounts or any(account.limits is None for account in accounts):
        raise ValueError("each gateway account requires finite limits")
    return _build_app(
        accounts, budget=budget, clock=clock, monotonic=monotonic, synthetic_request=synthetic_request,
        quota_store=quota_store,
    )


def _build_app(
    accounts: tuple[GatewayAccount, ...],
    *,
    budget: Budget,
    clock: Callable[[], datetime],
    monotonic: Callable[[], float],
    synthetic_request: dict[str, Any] | None,
    quota_store: SQLiteDispatchQuota | None = None,
) -> FastAPI:
    routes = {}
    owners = set()
    quota_ids = set()
    for account in accounts:
        if not re.fullmatch(r"[A-Za-z0-9_-]{32,}", account.bearer_token):
            raise ValueError("configure a random URL-safe gateway bearer token")
        digest = sha256(account.bearer_token.encode("ascii")).digest()
        if digest in routes or not account.owner_id.strip() or account.owner_id in owners:
            raise ValueError("gateway account credentials and owners must be unique")
        usage = None
        if (limits := account.limits) is not None:
            reservation = None
            if quota_store is not None:
                quota_id = account.quota_id
                if not isinstance(quota_id, UUID) or quota_id.version != 4 or quota_id in quota_ids:
                    raise ValueError("durable gateway accounts require unique random quota IDs")
                quota_ids.add(quota_id)
                reservation = partial(
                    quota_store.reserve, quota_id, limits.max_dispatches,
                    limits.max_cost_nano_usd, limits.dispatch_cost_nano_usd,
                )
            usage = _AccountUsage(limits, reservation)
        routes[digest] = _Route.for_account(account, usage)
        owners.add(account.owner_id)

    fixture = json.dumps(synthetic_request, sort_keys=True) if synthetic_request is not None else None
    app = FastAPI(openapi_url=None, docs_url=None, redoc_url=None, redirect_slashes=False)

    @app.get("/healthz")
    async def health() -> JSONResponse:
        return JSONResponse({"status": "ok"}, headers={"Cache-Control": "no-store"})

    @app.post("/v1/execute")
    async def execute_http(request: Request) -> JSONResponse:
        digest = _bearer_digest(request)
        route = routes.get(digest) if digest is not None else None
        if route is None:
            return _error(401, "unauthorized")
        if route.provider.is_cloud:
            return _error(403, "policy_blocked")
        if route.capacity.locked() or route.transport_capacity.locked():
            return _error(429, "busy")
        usage = route.usage
        if usage is not None and not usage.admit_attempt(monotonic()):
            return _error(429, "rate_limited")

        async with route.capacity:
            try:
                async with asyncio.timeout(budget.timeout_seconds) as limit:
                    raw = await _read_json_wire(request, budget.max_request_bytes)
                    if isinstance(raw, Failure):
                        return _error(_HTTP_FAILURES[raw], raw.value)
                    if fixture is not None:
                        try:
                            canonical = json.dumps(json.loads(raw.decode("utf-8")), sort_keys=True)
                        except (RecursionError, ValueError):
                            return _error(400, "invalid_request")
                        if canonical != fixture:
                            return _error(403, "policy_blocked")

                    remaining = limit.when() - asyncio.get_running_loop().time()
                    if remaining <= 0:
                        return _error(429, "timeout")
                    result = await _run_until_disconnect(
                        request,
                        execute(
                            raw, owner_id=route.owner_id, authorized_scope=route.authorized_scope,
                            provider=route.provider, budget=replace(budget, timeout_seconds=remaining), clock=clock,
                            reserve_dispatch=usage.reserve_dispatch if usage is not None else None,
                            installed_skill=route.installed_skill,
                        ),
                    )
            except TimeoutError:
                return _error(429, "timeout")
            except ClientDisconnect:
                return _error(400, "disconnected")
            except Exception:
                return _error(503, "unavailable")

            if isinstance(result, Failure):
                return _error(_HTTP_FAILURES[result], result.value)
            if result is None:
                return _error(400, "disconnected")
            if result["status"] == "abstain" and result["limitations"] == ["provider_unavailable"]:
                return _error(503, "provider_unavailable")
            return JSONResponse(result, headers={"Cache-Control": "no-store"})

    return app
