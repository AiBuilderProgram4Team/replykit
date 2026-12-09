import asyncio
import json
import os
import re
from collections.abc import Callable
from dataclasses import replace
from datetime import timedelta
from pathlib import Path
from uuid import UUID

import uvicorn
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse
from starlette.requests import ClientDisconnect

from services.runtime.gateway import (
    _HTTP_FAILURES,
    _authorized,
    _error,
    _read_json_wire,
    _run_until_disconnect,
    _utc_now,
)
from services.runtime.harness import Authority, Budget, Failure, GENERATION_FIELDS, GenerationInput, Provider, _decode, execute
from starter.guards import ContextBinding


_FIXTURE = Path(__file__).resolve().parents[2] / "tests" / "fixtures" / "contracts" / "execute.json"
_OWNER = "synthetic-model-demo"


def load_demo_exchange() -> dict:
    return json.loads(_FIXTURE.read_text(encoding="utf-8"))


def _request_id(raw: bytes) -> str:
    data = _decode(raw)
    if not isinstance(data, dict) or data.keys() != {"request_id"}:
        raise ValueError
    identifier = data["request_id"]
    if not isinstance(identifier, str) or str(UUID(identifier)) != identifier.lower():
        raise ValueError
    return identifier


def create_demo_app(
    bearer_token: str,
    *,
    provider: Provider | None = None,
    cloud_authorized: Callable[[], bool] | None = None,
) -> FastAPI:
    if not re.fullmatch(r"[A-Za-z0-9_-]{32,}", bearer_token):
        raise ValueError("configure a random URL-safe demo bearer token")
    token = bearer_token.encode("ascii")
    exchange = load_demo_exchange()
    fixture = exchange["request"]
    context = fixture["context"]
    fixture_reply = json.dumps({key: exchange["result"][key] for key in GENERATION_FIELDS}).encode()
    binding = ContextBinding(
        context["conversation_id"], context["session_id"], context["version"],
        context["draft_version"], context["recipient_verified"],
    )
    capacity = asyncio.Lock()
    transport_capacity = asyncio.Lock()

    async def mock_reply(_prompt: GenerationInput) -> bytes:
        return fixture_reply

    selected = provider or Provider("synthetic", "synthetic-gateway-v1", mock_reply)
    budget = Budget(timeout_seconds=15 if selected.is_cloud else 1)

    async def generate(prompt: GenerationInput) -> bytes:
        async with transport_capacity:
            return await selected.generate(prompt)

    bounded_provider = replace(selected, generate=generate)
    app = FastAPI(openapi_url=None, docs_url=None, redoc_url=None, redirect_slashes=False)

    @app.post("/demo/reply")
    async def reply(request: Request) -> JSONResponse:
        if not _authorized(request, token):
            return _error(401, "unauthorized")
        if request.client is None or request.client.host != "127.0.0.1":
            return _error(403, "policy_blocked")
        if capacity.locked() or transport_capacity.locked():
            return _error(429, "busy")

        async with capacity:
            try:
                async with asyncio.timeout(budget.timeout_seconds) as deadline:
                    raw = await _read_json_wire(request, 128)
                    if isinstance(raw, Failure):
                        return _error(_HTTP_FAILURES[raw], raw.value)
                    try:
                        request_id = _request_id(raw)
                    except (RecursionError, ValueError):
                        return _error(400, "invalid_request")

                    observed_at = _utc_now()
                    expires_at = observed_at + timedelta(seconds=30)
                    policy = fixture["policy"] | {
                        "allowed_providers": [selected.provider_id],
                        "allow_cloud": selected.is_cloud,
                    }
                    authority = Authority(
                        _OWNER, binding, policy["consent_version"], expires_at,
                        frozenset({selected.provider_id}), selected.is_cloud, False,
                    )
                    capsule = fixture | {
                        "context": context | {"observed_at": observed_at.isoformat()},
                        "request_id": request_id,
                        "expires_at": expires_at.isoformat(),
                        "policy": policy,
                    }

                    def authorized_scope() -> Authority | None:
                        if selected.is_cloud and (cloud_authorized is None or cloud_authorized() is not True):
                            return None
                        return authority

                    remaining = deadline.when() - asyncio.get_running_loop().time()
                    if remaining <= 0:
                        return _error(429, "timeout")
                    result = await _run_until_disconnect(
                        request,
                        execute(
                            json.dumps(capsule).encode(),
                            owner_id=_OWNER, authorized_scope=authorized_scope, provider=bounded_provider,
                            budget=replace(budget, timeout_seconds=remaining),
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


def run_demo(
    *,
    provider: Provider | None = None,
    cloud_authorized: Callable[[], bool] | None = None,
) -> None:
    try:
        app = create_demo_app(
            os.environ.get("COMM_MODEL_DEMO_TOKEN", ""), provider=provider, cloud_authorized=cloud_authorized,
        )
        port = int(os.environ.get("COMM_MODEL_DEMO_PORT", "8765"))
        if not 1 <= port <= 65_535:
            raise ValueError("invalid port")
    except ValueError:
        raise SystemExit("configure a random URL-safe demo token and a valid port") from None
    uvicorn.run(
        app, host="127.0.0.1", port=port, proxy_headers=False, ws="none",
        access_log=False, log_level="warning", limit_concurrency=16, timeout_keep_alive=2,
    )


if __name__ == "__main__":
    run_demo()
