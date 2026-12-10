import asyncio
import json
import os
import re
from dataclasses import replace
from datetime import datetime, timedelta
from pathlib import Path
from typing import Any

from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse
from starlette.requests import ClientDisconnect

from services.runtime.communication_intelligence import API_VERSION, EXTERNAL_TOOL_TASKS, ExternalFailure, execute_external
from services.runtime.dev_gateway import serve
from services.runtime.external_agent_consent import LocalAgentConsent
from services.runtime.external_agent_permissions import ExternalAgentGrant, ExternalAgentIdentity, fingerprint_context
from services.runtime.gateway import _HTTP_FAILURES, _authorized, _error, _read_json_wire, _run_until_disconnect
from services.runtime.harness import Authority, Budget, Failure, GenerationInput, Provider, _decode
from starter.guards import ContextBinding


_FIXTURE = Path(__file__).resolve().parents[2] / "tests/fixtures/contracts/execute.json"
_OUTPUT_FIELDS = ("status", "candidates", "facts", "hypotheses", "limitations")


def create_fixture_executor(*, budget: Budget = Budget()):
    exchange = json.loads(_FIXTURE.read_text(encoding="utf-8"))
    fixture = exchange["request"]
    context = fixture["context"]
    observed = datetime.fromisoformat(context["observed_at"])
    expiry = datetime.fromisoformat(fixture["expires_at"])
    identity = ExternalAgentIdentity("synthetic-owner", "synthetic-agent")
    contact_id = "synthetic-contact"
    binding = ContextBinding(context["conversation_id"], context["session_id"], context["version"],
                             context["draft_version"], context["recipient_verified"])
    consent = fixture["policy"]["consent_version"]
    providers = frozenset({"synthetic"})
    authority = Authority(identity.owner_id, binding, consent, expiry, providers, False, False)
    grant = ExternalAgentGrant(identity, contact_id, binding, consent, expiry,
                               frozenset(EXTERNAL_TOOL_TASKS), providers, context_digest=fingerprint_context(context))
    output = json.dumps({key: exchange["result"][key] for key in _OUTPUT_FIELDS}).encode()

    def clock() -> datetime:
        return observed + timedelta(seconds=1)

    registry = LocalAgentConsent(identity.owner_id, clock=clock)
    if registry.issue(grant) is None:
        raise ValueError("invalid synthetic fixture grant")
    grant_reader = registry.grant_reader(
        identity=identity, contact_id=contact_id, binding=binding, context_digest=grant.context_digest,
    )

    async def generate(_prompt: GenerationInput) -> bytes:
        return output

    provider = Provider("synthetic", "external-agent-fixture-v1", generate)

    async def execute_fixture(
        raw: bytes, *, timeout_seconds: float | None = None,
    ) -> dict[str, Any] | Failure | ExternalFailure:
        if len(raw) > budget.max_request_bytes:
            return Failure.REQUEST_TOO_LARGE
        try:
            invocation = _decode(raw)
        except (ValueError, RecursionError):
            return Failure.INVALID_REQUEST
        if not isinstance(invocation, dict) or not isinstance(invocation.get("operation"), str):
            return Failure.INVALID_REQUEST
        operation = invocation["operation"]
        task = EXTERNAL_TOOL_TASKS.get(operation)
        if task is None:
            return ExternalFailure.UNSUPPORTED_OPERATION
        if invocation != {"version": API_VERSION, "operation": operation, "request": fixture | {"task": task}}:
            return Failure.POLICY_BLOCKED
        remaining = budget.timeout_seconds if timeout_seconds is None else min(budget.timeout_seconds, timeout_seconds)
        if remaining <= 0:
            return Failure.TIMEOUT
        return await execute_external(
            raw, identity=identity, contact_id=contact_id, grant_reader=grant_reader,
            authority_reader=lambda: authority, provider=provider,
            budget=replace(budget, timeout_seconds=remaining), clock=clock,
        )

    return execute_fixture


def create_demo_app(token: str, *, budget: Budget = Budget()) -> FastAPI:
    if not re.fullmatch(r"[A-Za-z0-9_-]{32,}", token):
        raise ValueError("fixture token must be URL-safe and at least 32 characters")
    bearer = token.encode("ascii")
    execute_fixture = create_fixture_executor(budget=budget)
    active = asyncio.Lock()
    app = FastAPI(openapi_url=None, docs_url=None, redoc_url=None, redirect_slashes=False)

    def deny(request: Request) -> JSONResponse | None:
        if (request.client is None or request.client.host != "127.0.0.1"
                or request.url.hostname != "127.0.0.1" or "origin" in request.headers):
            return _error(403, "policy_blocked")
        if not _authorized(request, bearer):
            return _error(401, "unauthorized")
        return None

    @app.get("/v1/communication/capabilities")
    async def capabilities(request: Request) -> JSONResponse:
        if denied := deny(request):
            return denied
        return JSONResponse({"version": API_VERSION, "operations": sorted(EXTERNAL_TOOL_TASKS)},
                            headers={"Cache-Control": "no-store"})

    @app.post("/v1/communication")
    async def invoke(request: Request) -> JSONResponse:
        if denied := deny(request):
            return denied
        if active.locked():
            return _error(429, "busy")
        async with active:
            try:
                async with asyncio.timeout(budget.timeout_seconds) as limit:
                    raw = await _read_json_wire(request, budget.max_request_bytes)
                    if isinstance(raw, Failure):
                        return _error(_HTTP_FAILURES[raw], raw.value)
                    remaining = limit.when() - asyncio.get_running_loop().time()
                    result = await _run_until_disconnect(request, execute_fixture(raw, timeout_seconds=remaining))
            except TimeoutError:
                return _error(429, "timeout")
            except ClientDisconnect:
                return _error(400, "disconnected")

            if result is None:
                return _error(400, "disconnected")
            if isinstance(result, Failure):
                return _error(_HTTP_FAILURES[result], result.value)
            if isinstance(result, ExternalFailure):
                return _error(400, result.value)
            return JSONResponse(result, headers={"Cache-Control": "no-store"})

    return app


def main() -> None:
    try:
        app = create_demo_app(os.environ.get("REPLYKIT_COMMUNICATION_TOKEN", ""))
        port = int(os.environ.get("REPLYKIT_COMMUNICATION_PORT", "8765"))
        if not 1 <= port <= 65_535:
            raise ValueError("invalid port")
    except ValueError:
        raise SystemExit("Configure a synthetic fixture token and a valid loopback port") from None
    serve(app, host="127.0.0.1", port=port)


if __name__ == "__main__":
    main()
