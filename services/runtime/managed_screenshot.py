import argparse
import asyncio
import base64
import ipaddress
import json
import os
import re
import ssl
from collections.abc import Callable
from dataclasses import replace
from datetime import datetime, timedelta
from pathlib import Path
from time import monotonic as _monotonic
from uuid import UUID, uuid4

import uvicorn
from fastapi import FastAPI, Request
from fastapi.responses import JSONResponse
from starlette.requests import ClientDisconnect

from services.runtime.gateway import (
    _HTTP_FAILURES,
    AccountLimits,
    _AccountUsage,
    _authorized,
    _error,
    _read_json_wire,
    _run_until_disconnect,
    _utc_now,
)
from services.runtime.harness import Authority, Budget, Failure, GENERATION_FIELDS, GenerationInput, Provider, _decode, execute
from services.runtime.managed_screenshot_openrouter import (
    FIXTURE_EXCERPT,
    MAX_COST_NANO_USD,
    MODEL,
    ManagedGeneration,
    Transport,
    create_live_generator,
)
from services.runtime.model_demo import load_demo_exchange
from services.runtime.openrouter_demo import _local_key, _request
from starter.guards import ContextBinding


_SESSION_LIFETIME = timedelta(minutes=15)
_OWNER = "managed-screenshot-fixture"
_LIMITS = AccountLimits(8, 30, 4, 0, 0)
_BUDGET = Budget(max_request_bytes=4096, max_response_bytes=8192, timeout_seconds=5)
_LAN_SUBNETS = tuple(map(ipaddress.IPv4Network, ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16")))
_FIXTURE_SECTIONS = {
    "understanding": {
        "summary": "The sender suggests meeting at three.",
        "uncertainty": "The day, meeting place and time zone are unspecified.",
    },
    "draft": {
        "text": "Three might work for me. Which day and where would we meet?",
        "note": "Checks the missing details before you commit.",
    },
    "follow_up": {
        "question": "What should I check before agreeing?",
        "answer": "Confirm the day and meeting place, plus the time zone if it matters.",
    },
}


def _fixture_input(raw: bytes) -> tuple[UUID, str]:
    request = _decode(raw)
    if not isinstance(request, dict) or request.keys() != {"request_id", "excerpt"}:
        raise ValueError
    request_id, excerpt = request["request_id"], request["excerpt"]
    if not isinstance(request_id, str) or not isinstance(excerpt, str):
        raise ValueError
    identifier = UUID(request_id)
    if str(identifier) != request_id.lower() or identifier.version != 4:
        raise ValueError
    excerpt = " ".join(excerpt.replace("？", "?").split()).replace(" ?", "?")
    return identifier, excerpt


def create_managed_screenshot_app(
    bearer_token: str,
    *,
    openrouter_key: str | None = None,
    confirm_retention: bool = False,
    live_dispatches: int = 1,
    transport: Transport = _request,
    report_usage: bool = False,
    clock: Callable[[], datetime] = _utc_now,
    monotonic: Callable[[], float] = _monotonic,
) -> FastAPI:
    if not re.fullmatch(r"[A-Za-z0-9_-]{32,256}", bearer_token):
        raise ValueError("configure a random URL-safe managed screenshot token")
    live = openrouter_key is not None
    if live and (confirm_retention is not True or type(live_dispatches) is not int or not 1 <= live_dispatches <= 4):
        raise ValueError("live managed screenshot requires authorized retention settings and a dispatch limit")
    token = bearer_token.encode("ascii")
    exchange = load_demo_exchange()
    fixture = exchange["request"]
    context = fixture["context"]
    fixed_message, = context["messages"]
    fixture_result = json.dumps({field: exchange["result"][field] for field in GENERATION_FIELDS}).encode()
    expires_at = clock() + _SESSION_LIFETIME
    session_deadline = monotonic() + _SESSION_LIFETIME.total_seconds()
    binding = ContextBinding(
        context["conversation_id"], context["session_id"], context["version"],
        context["draft_version"], context["recipient_verified"],
    )

    def session_active() -> bool:
        return monotonic() < session_deadline and clock() < expires_at

    async def generate_fixture(_prompt: GenerationInput, workspace: bool) -> ManagedGeneration:
        return ManagedGeneration(fixture_result, _FIXTURE_SECTIONS if workspace else {})

    if live:
        generate = create_live_generator(
            openrouter_key, transport=transport, may_dispatch=session_active, report_usage=report_usage,
        )
        provider_id, model_revision = "openrouter", MODEL
        limits = AccountLimits(8, 30, live_dispatches, live_dispatches * MAX_COST_NANO_USD, MAX_COST_NANO_USD)
        budget = replace(_BUDGET, timeout_seconds=16)
    else:
        generate = generate_fixture
        provider_id, model_revision = "synthetic", "synthetic-gateway-v1"
        limits = _LIMITS
        budget = _BUDGET
    mode = "live" if live else "fixture"
    authority = Authority(
        _OWNER, binding, fixture["policy"]["consent_version"], expires_at,
        frozenset({provider_id}), live, False,
    )
    policy = fixture["policy"] | {
        "allowed_providers": [provider_id],
        "allow_cloud": live,
    }

    def authorized_scope() -> Authority | None:
        return authority if session_active() else None

    capacity = asyncio.Lock()
    usage = _AccountUsage(limits)
    dispatched_ids: set[UUID] = set()
    app = FastAPI(openapi_url=None, docs_url=None, redoc_url=None, redirect_slashes=False)

    async def managed(request: Request, *, workspace: bool) -> JSONResponse:
        if not _authorized(request, token):
            return _error(401, "unauthorized")
        if authorized_scope() is None:
            return _error(403, "expired")
        if request.url.query:
            return _error(400, "invalid_request")
        if capacity.locked():
            return _error(429, "busy")
        if not usage.admit_attempt(monotonic()):
            return _error(429, "rate_limited")

        sections: dict[str, dict[str, str]] = {}

        async def generate_for_request(prompt: GenerationInput) -> bytes:
            nonlocal sections
            generated = await generate(prompt, workspace)
            sections = generated.sections
            return generated.runtime

        async with capacity:
            try:
                async with asyncio.timeout(budget.timeout_seconds) as deadline:
                    raw = await _read_json_wire(request, 512)
                    if isinstance(raw, Failure):
                        return _error(_HTTP_FAILURES[raw], raw.value)
                    try:
                        identifier, excerpt = _fixture_input(raw)
                    except (RecursionError, ValueError):
                        return _error(400, "invalid_request")
                    if excerpt != FIXTURE_EXCERPT:
                        return _error(403, "policy_blocked")
                    if identifier in dispatched_ids:
                        return _error(409, "replayed_request")

                    now = clock()
                    capsule = fixture | {
                        "request_id": str(identifier),
                        "expires_at": (now + timedelta(seconds=30)).isoformat(),
                        "policy": policy,
                        "context": context | {
                            "observed_at": now.isoformat(),
                            "messages": [fixed_message | {"text": FIXTURE_EXCERPT}],
                        },
                    }

                    async def reserve_dispatch() -> Failure | None:
                        failure = await usage.reserve_dispatch()
                        if failure is None:
                            dispatched_ids.add(identifier)
                        return failure

                    remaining = deadline.when() - asyncio.get_running_loop().time()
                    if remaining <= 0:
                        return _error(429, "timeout")
                    result = await _run_until_disconnect(
                        request,
                        execute(
                            json.dumps(capsule).encode(), owner_id=_OWNER, authorized_scope=authorized_scope,
                            provider=Provider(provider_id, model_revision, generate_for_request, is_cloud=live),
                            budget=replace(budget, timeout_seconds=remaining), clock=clock,
                            reserve_dispatch=reserve_dispatch,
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
            if result["status"] != "ok" or (workspace and not sections):
                return _error(503, "provider_unavailable")
            candidates = [
                {key: item[key] for key in ("strategy", "text", "tradeoff")}
                for item in result["candidates"]
            ]
            return JSONResponse(
                {"request_id": str(identifier), "mode": mode, "candidates": candidates} | sections,
                headers={"Cache-Control": "no-store"},
            )

    @app.post("/v1/managed/reply")
    async def reply(request: Request) -> JSONResponse:
        return await managed(request, workspace=False)

    @app.post("/v1/managed/workspace")
    async def workspace(request: Request) -> JSONResponse:
        return await managed(request, workspace=True)

    return app


def _certificate_pin(cert: Path) -> str:
    with cert.open(encoding="ascii") as source:
        chain = source.read(65_537)
    begin, end = "-----BEGIN CERTIFICATE-----", "-----END CERTIFICATE-----"
    _, start, rest = chain.partition(begin)
    body, finish, _ = rest.partition(end)
    if len(chain) > 65_536 or not start or not finish:
        raise ValueError("provide a PEM certificate chain with the server leaf first")
    leaf = ssl.PEM_cert_to_DER_cert(start + body + finish)
    if not 1 <= len(leaf) <= 4096:
        raise ValueError("server leaf certificate exceeds the client allowance")
    return base64.b64encode(leaf).decode("ascii")


def _write_session(
    path: Path, *, origin: str, token: str, mode: str, certificate: str | None, expires_at: datetime,
    authority: str | None = None,
) -> None:
    payload = {
        "origin": origin, "token": token, "mode": mode, "certificate": certificate, "certificateAuthority": authority,
        "revision": str(uuid4()), "expiresAt": expires_at.isoformat().replace("+00:00", "Z"),
    }
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
        os.fchmod(stream.fileno(), 0o600)
        json.dump(payload, stream, separators=(",", ":"))


def main() -> None:
    parser = argparse.ArgumentParser(description="Run the local managed screenshot fixture.")
    parser.add_argument("--live", action="store_true")
    parser.add_argument("--confirm-retention", action="store_true")
    parser.add_argument("--live-dispatches", type=int, default=1)
    parser.add_argument("--lan-host", type=ipaddress.IPv4Address, help="bind to the specified RFC1918 IPv4 address")
    parser.add_argument("--tls-cert", type=Path, help="PEM certificate or chain with the server leaf first")
    parser.add_argument("--tls-key", type=Path, help="path to the corresponding PEM private key")
    parser.add_argument("--tls-ca", type=Path, help="optional private PEM issuer for the development session")
    parser.add_argument("--session-file", type=Path, help="write a new private session JSON file")
    args = parser.parse_args()
    if args.live != args.confirm_retention:
        parser.error("--live and --confirm-retention must be used together")
    if (args.tls_cert is None) != (args.tls_key is None):
        parser.error("--tls-cert and --tls-key must be used together")
    tls = args.tls_cert is not None
    if args.tls_ca is not None and not tls:
        parser.error("--tls-ca requires the server certificate and key")
    if args.lan_host is not None and not any(args.lan_host in subnet for subnet in _LAN_SUBNETS):
        parser.error("--lan-host must be an RFC1918 IPv4 address")
    if (args.lan_host is not None or args.live) and not tls:
        parser.error("HTTPS is required for a LAN listener or live verification")
    host = str(args.lan_host) if args.lan_host is not None else "127.0.0.1"
    token = os.environ.get("COMM_MANAGED_SCREENSHOT_TOKEN", "")
    try:
        port = int(os.environ.get("COMM_MANAGED_SCREENSHOT_PORT", "8766"))
        if not 1 <= port <= 65_535:
            raise ValueError
        if tls:
            context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            context.load_cert_chain(args.tls_cert, args.tls_key, password=lambda: "")
        certificate = _certificate_pin(args.tls_cert) if tls else None
        authority = _certificate_pin(args.tls_ca) if args.tls_ca is not None else None
        expires_at = _utc_now().replace(microsecond=0) + _SESSION_LIFETIME
        app = create_managed_screenshot_app(
            token, openrouter_key=_local_key() if args.live else None, live_dispatches=args.live_dispatches,
            confirm_retention=args.confirm_retention, report_usage=args.live,
        )
        if args.session_file is not None:
            scheme = "https" if tls else "http"
            _write_session(
                args.session_file, origin=f"{scheme}://{host}:{port}", token=token, certificate=certificate,
                mode="live" if args.live else "fixture", expires_at=expires_at, authority=authority,
            )
    except (OSError, ValueError):
        raise SystemExit("check the token, port, TLS files, live provider and unused session path") from None
    uvicorn.run(
        app, host=host, port=port, proxy_headers=False, ws="none", access_log=False, log_level="warning",
        limit_concurrency=16, timeout_keep_alive=2, workers=1,
        ssl_certfile=str(args.tls_cert) if tls else None, ssl_keyfile=str(args.tls_key) if tls else None,
        ssl_keyfile_password="" if tls else None,
    )


if __name__ == "__main__":
    main()
