import argparse
import asyncio
import base64
import ipaddress
import json
import os
import re
import secrets
import ssl
from collections.abc import Callable
from dataclasses import replace
from datetime import datetime, timedelta
from functools import partial
from hmac import compare_digest, digest
from pathlib import Path
from time import monotonic as _monotonic
from unicodedata import normalize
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
    MAX_CONFIRMED_EXCERPT_BYTES,
    MAX_COST_NANO_USD,
    MAX_FOLLOW_UP_QUESTION_BYTES,
    MAX_IMAGE_REQUEST_BYTES,
    MAX_MEMORY_REVIEW_BYTES,
    MAX_PRIOR_ANSWER_BYTES,
    MAX_PRIOR_QUESTION_BYTES,
    MODEL,
    ConfirmedModelInput,
    ManagedGeneration,
    ReplyLanguage,
    Transport,
    complete_memory_reply,
    complete_memory_review,
    create_live_generator,
    list_memory_models,
    memory_model_id,
    prepare_confirmed_excerpt,
    prepare_follow_up,
    prepare_image_workspace,
    prepare_memory_reply,
    prepare_memory_review,
)
from services.runtime.model_demo import load_demo_exchange
from services.runtime.openrouter_demo import _local_key, _request
from starter.guards import ContextBinding


_SESSION_LIFETIME = timedelta(minutes=15)
_DEMO_ENROLLMENT_LIFETIME = timedelta(minutes=60)
_DEMO_RENEWALS = 3
_MAX_RENEWAL_SEQUENCE = (1 << 63) - 1
_OWNER = "managed-screenshot-fixture"
_LIMITS = AccountLimits(8, 30, 4, 0, 0)
_BUDGET = Budget(max_request_bytes=4096, max_response_bytes=8192, timeout_seconds=5)
_CONFIRMED_REQUEST_WIRE_BYTES = 6 * MAX_CONFIRMED_EXCERPT_BYTES + 128
_FOLLOW_UP_REQUEST_WIRE_BYTES = _CONFIRMED_REQUEST_WIRE_BYTES + 6 * (
    MAX_FOLLOW_UP_QUESTION_BYTES + MAX_PRIOR_QUESTION_BYTES + MAX_PRIOR_ANSWER_BYTES
) + 192
_MEMORY_REVIEW_REQUEST_WIRE_BYTES = 6 * MAX_MEMORY_REVIEW_BYTES + 256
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


def _request_uuid(value: object) -> UUID:
    if not isinstance(value, str):
        raise ValueError
    identifier = UUID(value)
    if str(identifier) != value.lower() or identifier.version != 4:
        raise ValueError
    return identifier


def _request_input(
    raw: bytes, *, follow_up: bool, image: bool, allow_language: bool, allow_fixture_marker: bool,
) -> tuple[UUID, str, dict]:
    request = _decode(raw)
    content_key = "image_jpeg" if image else "excerpt"
    fields = {"request_id", content_key}
    if follow_up:
        fields.update(("workspace_id", "question", "history"))
    if allow_language and isinstance(request, dict) and "reply_language" in request:
        fields.add("reply_language")
    if allow_fixture_marker and isinstance(request, dict) and request.get("fixture_only") is True:
        fields.add("fixture_only")
    if not isinstance(request, dict) or request.keys() != fields:
        raise ValueError
    content = request[content_key]
    if not isinstance(content, str):
        raise ValueError
    return _request_uuid(request["request_id"]), content, request


def _follow_up_key(text: str) -> str:
    value = " ".join(normalize("NFKC", text).casefold().split())
    quotes = {'"': '"', "'": "'", "“": "”", "‘": "’", "「": "」", "『": "』"}
    if len(value) >= 2 and quotes.get(value[0]) == value[-1]:
        return value[1:-1].strip()
    return value


async def _read_demo_settings(
    request: Request, *, fields: set[str], optional_fields: tuple[str, ...] = (), limit: int = 64,
) -> dict | JSONResponse:
    try:
        async with asyncio.timeout(3):
            raw = await _read_json_wire(request, limit)
        if isinstance(raw, Failure):
            return _error(_HTTP_FAILURES[raw], raw.value)
        body = _decode(raw)
        if not isinstance(body, dict) or not fields <= body.keys() <= fields.union(optional_fields):
            return _error(400, "invalid_request")
        return body
    except (RecursionError, ValueError):
        return _error(400, "invalid_request")
    except ClientDisconnect:
        return _error(400, "disconnected")
    except TimeoutError:
        return _error(429, "timeout")


def create_managed_screenshot_app(
    bearer_token: str,
    *,
    openrouter_key: str | None = None,
    confirm_retention: bool = False,
    allow_confirmed_excerpts: bool = False,
    allow_confirmed_images: bool = False,
    allow_memory_review: bool = False,
    allow_memory_reply: bool = False,
    live_dispatches: int = 1,
    demo_unlimited: bool = False,
    renewal_token: str | None = None,
    renewal_without_expiry: bool = False,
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
    if type(allow_confirmed_excerpts) is not bool or type(allow_confirmed_images) is not bool:
        raise ValueError("invalid confirmed input scope")
    confirmed_pilot = allow_confirmed_excerpts or allow_confirmed_images
    if (confirmed_pilot and not live) or (allow_confirmed_excerpts and allow_confirmed_images):
        raise ValueError("confirmed input requires one explicitly enabled live scope")
    if type(allow_memory_review) is not bool or (allow_memory_review and not confirmed_pilot):
        raise ValueError("saved interaction review requires a private confirmed input scope")
    if type(allow_memory_reply) is not bool or (allow_memory_reply and not allow_memory_review):
        raise ValueError("saved interaction replies require a private saved interaction scope")
    if type(demo_unlimited) is not bool or (demo_unlimited and (not confirmed_pilot or live_dispatches != 1)):
        raise ValueError("unlimited demo requires a private live scope without a custom dispatch cap")
    if renewal_token is not None and (
        not demo_unlimited or not isinstance(renewal_token, str) or renewal_token == bearer_token
        or not re.fullmatch(r"[A-Za-z0-9_-]{32,256}", renewal_token)
    ):
        raise ValueError("phone renewal requires a separate random credential and a private demo")
    if type(renewal_without_expiry) is not bool or (renewal_without_expiry and renewal_token is None):
        raise ValueError("enrollment without expiry requires a private phone renewal credential")
    token = bearer_token.encode("ascii")
    enrollment_token = renewal_token.encode("ascii") if renewal_token is not None else None
    exchange = load_demo_exchange()
    fixture = exchange["request"]
    context = fixture["context"]
    fixed_message, = context["messages"]
    owner = _OWNER
    if confirmed_pilot:
        owner = "managed-screenshot-private-pilot"
        context = context | {"conversation_id": str(uuid4()), "session_id": str(uuid4())}
    fixture_result = json.dumps({field: exchange["result"][field] for field in GENERATION_FIELDS}).encode()
    started_at = clock().replace(microsecond=0)
    started_elapsed = monotonic()
    expires_at = started_at + _SESSION_LIFETIME
    session_deadline = started_elapsed + _SESSION_LIFETIME.total_seconds()
    enrollment_expiry = started_at + _DEMO_ENROLLMENT_LIFETIME
    enrollment_deadline = started_elapsed + _DEMO_ENROLLMENT_LIFETIME.total_seconds()
    binding = ContextBinding(
        context["conversation_id"], context["session_id"], context["version"],
        context["draft_version"], context["recipient_verified"],
    )

    def session_active() -> bool:
        return monotonic() < session_deadline and clock() < expires_at

    def enrollment_active() -> bool:
        return renewal_without_expiry or (monotonic() < enrollment_deadline and clock() < enrollment_expiry)

    async def generate_fixture(
        _prompt: GenerationInput, workspace: bool, _confirmed: ConfirmedModelInput | None,
    ) -> ManagedGeneration:
        return ManagedGeneration(fixture_result, _FIXTURE_SECTIONS if workspace else {})

    if live:
        generate = create_live_generator(
            openrouter_key, transport=transport, may_dispatch=session_active, report_usage=report_usage,
            allow_confirmed_excerpts=allow_confirmed_excerpts,
            allow_confirmed_images=allow_confirmed_images,
        )
        provider_id, model_revision = "openrouter", MODEL
        dispatch_reservation = 0 if confirmed_pilot else MAX_COST_NANO_USD
        limits = AccountLimits(8, 30, live_dispatches, live_dispatches * dispatch_reservation, dispatch_reservation)
        budget = replace(_BUDGET, timeout_seconds=28 if allow_confirmed_images else 16)
    else:
        generate = generate_fixture
        provider_id, model_revision = "synthetic", "synthetic-gateway-v1"
        limits = _LIMITS
        budget = _BUDGET
    mode = "live" if live else "fixture"
    authority = Authority(
        owner, binding, fixture["policy"]["consent_version"], expires_at,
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
    settings_usage = _AccountUsage(_LIMITS)
    demo_dispatches = 0
    demo_limit: int | None = None
    renewal_ids: set[UUID] = set()
    latest_renewal: UUID | None = None
    latest_sequence = 0
    dispatched_ids: set[UUID] = set()
    workspace_digests: dict[UUID, bytes] = {}
    app = FastAPI(openapi_url=None, docs_url=None, redoc_url=None, redirect_slashes=False)
    app.state.initial_session_expiry = expires_at
    app.state.enrollment_expiry = None if renewal_without_expiry else enrollment_expiry

    async def reserve(identifier: UUID, confirmed_scope: bool) -> Failure | None:
        nonlocal demo_dispatches
        if demo_unlimited and confirmed_scope:
            if demo_limit is not None and demo_dispatches >= demo_limit:
                return Failure.QUOTA_EXCEEDED
            demo_dispatches += 1
            failure = None
        else:
            failure = await usage.reserve_dispatch()
        if failure is None:
            dispatched_ids.add(identifier)
        return failure

    async def managed(request: Request, *, workspace: bool, follow_up: bool = False, image: bool = False) -> JSONResponse:
        if not _authorized(request, token):
            return _error(401, "unauthorized")
        if authorized_scope() is None:
            return _error(403, "expired")
        if image:
            confirmed_scope = allow_confirmed_images
        elif follow_up:
            confirmed_scope = confirmed_pilot
        else:
            confirmed_scope = workspace and allow_confirmed_excerpts
        if (follow_up or image) and not confirmed_scope:
            return _error(403, "policy_blocked")
        if confirmed_scope and request.scope["scheme"] != "https":
            return _error(403, "policy_blocked")
        if request.url.query:
            return _error(400, "invalid_request")
        if capacity.locked():
            return _error(429, "busy")
        if not usage.admit_attempt(monotonic()):
            return _error(429, "rate_limited")

        generated: ManagedGeneration | None = None
        confirmed: ConfirmedModelInput | None = None

        async def generate_for_request(prompt: GenerationInput) -> bytes:
            nonlocal generated
            generated = await generate(prompt, workspace, confirmed)
            return generated.runtime

        async with capacity:
            try:
                async with asyncio.timeout(budget.timeout_seconds) as deadline:
                    wire_limit = _CONFIRMED_REQUEST_WIRE_BYTES if confirmed_scope else 512
                    if follow_up:
                        wire_limit = _FOLLOW_UP_REQUEST_WIRE_BYTES
                    if image:
                        wire_limit = MAX_IMAGE_REQUEST_BYTES
                    raw = await _read_json_wire(request, wire_limit)
                    if isinstance(raw, Failure):
                        return _error(_HTTP_FAILURES[raw], raw.value)
                    try:
                        identifier, incoming, body = _request_input(
                            raw, follow_up=follow_up, image=image, allow_language=confirmed_scope and not follow_up,
                            allow_fixture_marker=workspace and not (live or image or follow_up),
                        )
                        reply_language = ReplyLanguage(body.get("reply_language", ReplyLanguage.TRADITIONAL_CHINESE))
                        excerpt = "" if image else incoming
                        if image:
                            confirmed = prepare_image_workspace(incoming, reply_language)
                        elif follow_up:
                            workspace_id = _request_uuid(body["workspace_id"])
                            confirmed = prepare_follow_up(excerpt, body["question"], body["history"])
                        elif confirmed_scope:
                            confirmed = prepare_confirmed_excerpt(excerpt, reply_language)
                    except (RecursionError, ValueError):
                        return _error(400, "invalid_request")
                    if confirmed is None:
                        normalized_excerpt = " ".join(excerpt.replace("？", "?").split()).replace(" ?", "?")
                        if normalized_excerpt != FIXTURE_EXCERPT:
                            return _error(403, "policy_blocked")
                    if identifier in dispatched_ids:
                        return _error(409, "replayed_request")
                    excerpt_digest = digest(token, excerpt.encode(), "sha256") if confirmed is not None and not image else b""
                    if follow_up and not compare_digest(workspace_digests.get(workspace_id, b""), excerpt_digest):
                        return _error(403, "policy_blocked")

                    now = clock()
                    message = fixed_message | {"text": FIXTURE_EXCERPT}
                    intent = fixture["intent"]
                    if confirmed is not None:
                        source = "managed-confirmed-image" if image else "managed-confirmed-excerpt"
                        message = {
                            "id": source, "speaker": "unknown", "order": 0, "source_ref": source, "text": confirmed.text,
                        }
                        intent = "Help the user understand and respond to the confirmed context."
                    capsule = fixture | {
                        "request_id": str(identifier),
                        "expires_at": (now + timedelta(seconds=30)).isoformat(),
                        "intent": intent,
                        "task": "understand" if follow_up else fixture["task"],
                        "policy": policy,
                        "context": context | {
                            "observed_at": now.isoformat(),
                            "messages": [message],
                        },
                    }

                    async def reserve_dispatch() -> Failure | None:
                        return await reserve(identifier, confirmed_scope)

                    remaining = deadline.when() - asyncio.get_running_loop().time()
                    if remaining <= 0:
                        return _error(429, "timeout")
                    result = await _run_until_disconnect(
                        request,
                        execute(
                            json.dumps(capsule, ensure_ascii=False).encode(), owner_id=owner, authorized_scope=authorized_scope,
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
            if result["status"] != "ok" or generated is None:
                return _error(503, "provider_unavailable")
            response = {"request_id": str(identifier), "mode": mode}
            if follow_up:
                if generated.answer is None:
                    return _error(503, "provider_unavailable")
                question_key = _follow_up_key(body["question"])
                if (question_key.endswith("?") or len(question_key) >= 8) and question_key == _follow_up_key(generated.answer):
                    return _error(502, "follow_up_unanswered")
                return JSONResponse(response | {"answer": generated.answer}, headers={"Cache-Control": "no-store"})
            if workspace and not generated.sections:
                return _error(503, "provider_unavailable")
            candidates = [
                {key: item[key] for key in ("strategy", "text", "tradeoff")}
                for item in result["candidates"]
            ]
            if confirmed is not None:
                if len(generated.reactions) != len(candidates):
                    return _error(503, "provider_unavailable")
                for candidate, reaction in zip(candidates, generated.reactions, strict=True):
                    candidate["possible_reaction"] = reaction
            if image:
                if generated.image_excerpt is None:
                    return _error(503, "provider_unavailable")
                response["image_excerpt"] = generated.image_excerpt
                excerpt_digest = digest(token, generated.image_excerpt.encode(), "sha256")
            completed = JSONResponse(
                response | {"candidates": candidates} | generated.sections,
                headers={"Cache-Control": "no-store"},
            )
            if confirmed is not None:
                workspace_digests[identifier] = excerpt_digest
            return completed

    @app.post("/v1/managed/reply")
    async def reply(request: Request) -> JSONResponse:
        return await managed(request, workspace=False)

    @app.post("/v1/managed/workspace")
    async def workspace(request: Request) -> JSONResponse:
        return await managed(request, workspace=True)

    @app.post("/v1/managed/image-workspace")
    async def image_workspace(request: Request) -> JSONResponse:
        return await managed(request, workspace=True, image=True)

    @app.post("/v1/managed/follow-up")
    async def follow_up(request: Request) -> JSONResponse:
        return await managed(request, workspace=False, follow_up=True)

    def memory_access_error(request: Request, enabled: bool) -> JSONResponse | None:
        if not _authorized(request, token):
            return _error(401, "unauthorized")
        if not session_active():
            return _error(403, "expired")
        if not enabled or openrouter_key is None or request.scope["scheme"] != "https":
            return _error(403, "policy_blocked")
        if request.url.query:
            return _error(400, "invalid_request")
        if capacity.locked():
            return _error(429, "busy")
        return None

    @app.get("/v1/managed/models")
    async def models(request: Request) -> JSONResponse:
        if error := memory_access_error(request, allow_memory_review):
            return error
        if not settings_usage.admit_attempt(monotonic()):
            return _error(429, "rate_limited")
        try:
            async with capacity, asyncio.timeout(budget.timeout_seconds):
                choices = await list_memory_models(openrouter_key, transport=transport)
                if not session_active():
                    return _error(403, "expired")
                return JSONResponse({"models": choices}, headers={"Cache-Control": "no-store"})
        except TimeoutError:
            return _error(429, "timeout")
        except Exception:
            return _error(503, "provider_unavailable") if session_active() else _error(403, "expired")

    async def saved_interaction(request: Request, *, draft_reply: bool) -> JSONResponse:
        if error := memory_access_error(request, allow_memory_reply if draft_reply else allow_memory_review):
            return error
        if not usage.admit_attempt(monotonic()):
            return _error(429, "rate_limited")

        try:
            async with capacity, asyncio.timeout(budget.timeout_seconds):
                fields = {"request_id", "lines"}
                if draft_reply:
                    fields.update(("model_id", "reply_language"))
                body = await _read_demo_settings(
                    request, fields=fields, optional_fields=() if draft_reply else ("model_id",),
                    limit=_MEMORY_REVIEW_REQUEST_WIRE_BYTES,
                )
                if isinstance(body, JSONResponse):
                    return body
                try:
                    identifier = _request_uuid(body["request_id"])
                    if str(identifier) != body["request_id"]:
                        raise ValueError
                    model = memory_model_id(body["model_id"]) if "model_id" in body else None
                    if draft_reply:
                        reply_language = ReplyLanguage(body["reply_language"])
                        reply_request = prepare_memory_reply(body["lines"], model, reply_language)
                        generate_saved = partial(complete_memory_reply, openrouter_key, reply_request)
                    else:
                        review = prepare_memory_review(body["lines"], model)
                        generate_saved = partial(complete_memory_review, openrouter_key, review)
                except ValueError:
                    return _error(400, "invalid_request")
                if not session_active():
                    return _error(403, "expired")
                if identifier in dispatched_ids:
                    return _error(409, "replayed_request")
                failure = await reserve(identifier, True)
                if failure is not None:
                    return _error(_HTTP_FAILURES[failure], failure.value)
                result = await _run_until_disconnect(request, generate_saved(
                    transport=transport,
                    may_dispatch=session_active, report_usage=report_usage,
                ))
                if result is None:
                    return _error(400, "disconnected")
                if not session_active():
                    return _error(403, "expired")
                response = {"request_id": str(identifier), "mode": "live",
                            ("candidates" if draft_reply else "findings"): result}
                if model is not None:
                    response["model_id"] = model
                return JSONResponse(response, headers={"Cache-Control": "no-store"})
        except TimeoutError:
            return _error(429, "timeout")
        except Exception:
            return _error(503, "provider_unavailable") if session_active() else _error(403, "expired")

    @app.post("/v1/managed/memory-review")
    async def memory_review(request: Request) -> JSONResponse:
        return await saved_interaction(request, draft_reply=False)

    @app.post("/v1/managed/memory-reply")
    async def memory_reply(request: Request) -> JSONResponse:
        return await saved_interaction(request, draft_reply=True)

    @app.api_route("/v1/managed/usage", methods=["GET", "POST"])
    async def demo_usage(request: Request) -> JSONResponse:
        nonlocal demo_limit
        if not _authorized(request, token):
            return _error(401, "unauthorized")
        if not session_active():
            return _error(403, "expired")
        if not demo_unlimited or request.scope["scheme"] != "https":
            return _error(403, "policy_blocked")
        if request.url.query:
            return _error(400, "invalid_request")
        if request.method == "POST":
            if capacity.locked():
                return _error(429, "busy")
            if not settings_usage.admit_attempt(monotonic()):
                return _error(429, "rate_limited")
            body = await _read_demo_settings(request, fields={"limit"})
            if isinstance(body, JSONResponse):
                return body
            requested = body["limit"]
            if requested is not None and (type(requested) is not int or not 1 <= requested <= 999):
                return _error(400, "invalid_request")
            if not _authorized(request, token):
                return _error(401, "unauthorized")
            if not session_active():
                return _error(403, "expired")
            if capacity.locked():
                return _error(429, "busy")
            demo_limit = requested
        return JSONResponse({"used": demo_dispatches, "limit": demo_limit}, headers={"Cache-Control": "no-store"})

    def renewed_session() -> JSONResponse:
        return JSONResponse(
            {"token": token.decode("ascii"), "expires_at": expires_at.isoformat().replace("+00:00", "Z")},
            headers={"Cache-Control": "no-store"},
        )

    @app.post("/v1/managed/renew")
    async def renew_demo(request: Request) -> JSONResponse:
        nonlocal token, expires_at, session_deadline, authority, latest_renewal, latest_sequence
        if enrollment_token is None or request.scope["scheme"] != "https":
            return _error(403, "policy_blocked")
        if not _authorized(request, enrollment_token):
            return _error(401, "unauthorized")
        if not enrollment_active():
            return _error(403, "expired")
        if request.url.query:
            return _error(400, "invalid_request")
        if not settings_usage.admit_attempt(monotonic()):
            return _error(429, "rate_limited")
        if renewal_without_expiry:
            body = await _read_demo_settings(request, fields={"request_id", "sequence"}, limit=96)
        else:
            body = await _read_demo_settings(request, fields={"request_id"})
        if isinstance(body, JSONResponse):
            return body
        try:
            identifier = _request_uuid(body["request_id"])
            if str(identifier) != body["request_id"]:
                raise ValueError
            sequence = body.get("sequence", 0)
            if renewal_without_expiry and (type(sequence) is not int or not 1 <= sequence <= _MAX_RENEWAL_SEQUENCE):
                raise ValueError
        except ValueError:
            return _error(400, "invalid_request")
        if not enrollment_active():
            return _error(403, "expired")
        if renewal_without_expiry:
            if sequence == latest_sequence and identifier == latest_renewal:
                if session_active():
                    return renewed_session()
            elif sequence != latest_sequence + 1 or identifier == latest_renewal:
                return _error(409, "replayed_request")
        else:
            if identifier == latest_renewal and session_active():
                return renewed_session()
            if identifier in renewal_ids:
                return _error(409, "replayed_request")
        if capacity.locked():
            return _error(429, "busy")
        if not renewal_without_expiry and len(renewal_ids) >= _DEMO_RENEWALS:
            return _error(429, "renewal_limit_reached")
        now = clock()
        elapsed = monotonic()
        remaining = _SESSION_LIFETIME.total_seconds()
        if not renewal_without_expiry:
            remaining = min(remaining, enrollment_deadline - elapsed, (enrollment_expiry - now).total_seconds())
        renewed_expiry = (now + timedelta(seconds=remaining)).replace(microsecond=0)
        if renewed_expiry <= now:
            return _error(403, "expired")
        renewed_token = secrets.token_urlsafe(32)
        token = renewed_token.encode("ascii")
        expires_at = renewed_expiry
        session_deadline = elapsed + (renewed_expiry - now).total_seconds()
        authority = replace(authority, expires_at=renewed_expiry)
        workspace_digests.clear()
        if renewal_without_expiry:
            dispatched_ids.clear()
            latest_sequence = sequence
        else:
            renewal_ids.add(identifier)
        latest_renewal = identifier
        return renewed_session()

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
    authority: str | None = None, input_scope: str = "practice",
    renewal_token: str | None = None, renewal_expiry: datetime | None = None,
    renewal_without_expiry: bool = False,
    memory_review: bool = False,
    memory_reply: bool = False,
) -> None:
    payload = {
        "origin": origin, "token": token, "mode": mode, "certificate": certificate, "certificateAuthority": authority,
        "revision": str(uuid4()), "expiresAt": expires_at.isoformat().replace("+00:00", "Z"),
        "inputScope": input_scope,
    }
    if memory_review:
        payload["memoryReview"] = True
    if memory_reply:
        payload["memoryReply"] = True
    if renewal_token is not None and renewal_without_expiry:
        payload["renewalToken"] = renewal_token
        payload["renewalWithoutExpiry"] = True
        payload["renewalSequence"] = 0
    elif renewal_token is not None and renewal_expiry is not None:
        payload["renewalToken"] = renewal_token
        payload["renewalExpiresAt"] = renewal_expiry.isoformat().replace("+00:00", "Z")
    descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, "w", encoding="utf-8") as stream:
        os.fchmod(stream.fileno(), 0o600)
        json.dump(payload, stream, separators=(",", ":"))


def main() -> None:
    parser = argparse.ArgumentParser(description="Run the local managed screenshot fixture.")
    parser.add_argument("--live", action="store_true")
    parser.add_argument("--confirm-retention", action="store_true")
    parser.add_argument("--allow-confirmed-excerpts", action="store_true",
                        help="enable confirmed excerpts for this private live HTTPS session")
    parser.add_argument("--allow-confirmed-images", action="store_true",
                        help="enable confirmed JPEG images for this private live HTTPS session")
    parser.add_argument("--allow-memory-review", action="store_true",
                        help="enable explicitly approved saved interaction review for this private live HTTPS session")
    parser.add_argument("--allow-memory-reply", action="store_true",
                        help="enable explicitly approved drafts from saved interactions for this private live HTTPS session")
    dispatch = parser.add_mutually_exclusive_group()
    dispatch.add_argument("--live-dispatches", type=int, default=1)
    dispatch.add_argument("--demo-unlimited", action="store_true",
                          help="omit the dispatch cap for confirmed input during this private demo session")
    parser.add_argument("--demo-phone-renewal", action="store_true",
                        help="allow up to three phone renewals in a 60-minute private demo enrollment")
    parser.add_argument("--demo-no-enrollment-expiry", action="store_true",
                        help="keep private phone enrollment valid until this server stops")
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
    if args.allow_confirmed_excerpts and args.allow_confirmed_images:
        parser.error("choose one confirmed input scope")
    if args.allow_memory_review and not (args.allow_confirmed_excerpts or args.allow_confirmed_images):
        parser.error("--allow-memory-review requires a confirmed live input scope")
    if args.allow_memory_reply and not args.allow_memory_review:
        parser.error("--allow-memory-reply requires --allow-memory-review")
    if args.demo_unlimited and not (args.allow_confirmed_excerpts or args.allow_confirmed_images):
        parser.error("--demo-unlimited requires a confirmed live input scope")
    if args.demo_phone_renewal and (not args.demo_unlimited or args.session_file is None):
        parser.error("--demo-phone-renewal requires --demo-unlimited and --session-file")
    if args.demo_no_enrollment_expiry and not args.demo_phone_renewal:
        parser.error("--demo-no-enrollment-expiry requires --demo-phone-renewal")
    input_scope = "practice"
    if args.allow_confirmed_excerpts or args.allow_confirmed_images:
        if not (args.live and args.confirm_retention and tls):
            parser.error("confirmed input requires live verification, retention confirmation and HTTPS")
        input_scope = "confirmedImage" if args.allow_confirmed_images else "confirmedExcerpt"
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
        renewal_token = secrets.token_urlsafe(32) if args.demo_phone_renewal else None
        app = create_managed_screenshot_app(
            token, openrouter_key=_local_key() if args.live else None, live_dispatches=args.live_dispatches,
            demo_unlimited=args.demo_unlimited,
            renewal_token=renewal_token, renewal_without_expiry=args.demo_no_enrollment_expiry,
            confirm_retention=args.confirm_retention, report_usage=args.live,
            allow_confirmed_excerpts=args.allow_confirmed_excerpts,
            allow_confirmed_images=args.allow_confirmed_images,
            allow_memory_review=args.allow_memory_review,
            allow_memory_reply=args.allow_memory_reply,
        )
        if args.session_file is not None:
            scheme = "https" if tls else "http"
            _write_session(
                args.session_file, origin=f"{scheme}://{host}:{port}", token=token, certificate=certificate,
                mode="live" if args.live else "fixture", expires_at=app.state.initial_session_expiry, authority=authority,
                input_scope=input_scope,
                renewal_token=renewal_token, renewal_expiry=app.state.enrollment_expiry,
                renewal_without_expiry=args.demo_no_enrollment_expiry,
                memory_review=args.allow_memory_review,
                memory_reply=args.allow_memory_reply,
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
