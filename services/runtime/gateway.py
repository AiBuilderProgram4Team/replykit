import asyncio
import json
import re
from collections.abc import Awaitable, Callable
from dataclasses import replace
from datetime import datetime, timezone
from hmac import compare_digest
from typing import Any

from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse
from starlette.requests import ClientDisconnect

from services.runtime.harness import Authority, Budget, Failure, GenerationInput, Provider, execute


_HTTP_FAILURES = {
    Failure.INVALID_REQUEST: 400,
    Failure.POLICY_BLOCKED: 403,
    Failure.EXPIRED: 403,
    Failure.TIMEOUT: 429,
    Failure.REQUEST_TOO_LARGE: 429,
    Failure.RESPONSE_TOO_LARGE: 429,
    Failure.INVALID_OUTPUT: 503,
}


def _error(status: int, code: str) -> JSONResponse:
    headers = {"Cache-Control": "no-store", "Connection": "close"}
    if status == 401:
        headers["WWW-Authenticate"] = "Bearer"
    return JSONResponse({"error": code}, status_code=status, headers=headers)


def _authorized(request: Request, expected: bytes) -> bool:
    headers = request.headers.getlist("authorization")
    if len(headers) != 1:
        return False
    scheme, _, token = headers[0].partition(" ")
    return scheme.lower() == "bearer" and compare_digest(token.encode("latin-1"), expected)


async def _read_json_wire(request: Request, limit: int) -> bytes | Failure:
    content_type = request.headers.get("content-type", "").partition(";")[0].strip().lower()
    encoding = request.headers.get("content-encoding", "identity").strip().lower()
    if content_type != "application/json" or encoding != "identity":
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


async def _run_until_disconnect(
    request: Request,
    outcome: Awaitable[dict[str, Any] | Failure],
) -> dict[str, Any] | Failure | None:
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
) -> FastAPI:
    if not re.fullmatch(r"[A-Za-z0-9_-]{32,}", bearer_token):
        raise ValueError("configure a random URL-safe dev bearer token")
    token = bearer_token.encode("ascii")
    fixture = json.dumps(synthetic_request, sort_keys=True) if synthetic_request is not None else None
    capacity = asyncio.Lock()
    transport_capacity = asyncio.Lock()

    async def generate(prompt: GenerationInput) -> bytes:
        async with transport_capacity:
            return await provider.generate(prompt)

    bounded_provider = replace(provider, generate=generate)
    app = FastAPI(openapi_url=None, docs_url=None, redoc_url=None, redirect_slashes=False)

    @app.post("/v1/execute")
    async def execute_http(request: Request) -> JSONResponse:
        if not _authorized(request, token):
            return _error(401, "unauthorized")
        if provider.is_cloud:
            return _error(403, "policy_blocked")
        if capacity.locked() or transport_capacity.locked():
            return _error(429, "busy")

        async with capacity:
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
                            raw, owner_id=owner_id, authorized_scope=authorized_scope,
                            provider=bounded_provider, budget=replace(budget, timeout_seconds=remaining), clock=clock,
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
