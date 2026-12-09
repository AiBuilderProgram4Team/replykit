import json
import math
import secrets
import socket
import statistics
import subprocess
import sys
import time
from collections.abc import Callable
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timedelta
from http.client import HTTPConnection
from pathlib import Path

from services.runtime.harness import Budget
from starter.contracts import validate_payload
from starter.guards import ContextBinding, Suggestion, may_insert


HTTPProbe = Callable[..., tuple[int, dict, float]]


def verify_reply(request: dict, result: dict, now: datetime) -> None:
    validate_payload("result.schema.json", result)
    context = request["context"]
    active = ContextBinding(
        context["conversation_id"], context["session_id"], context["version"],
        context["draft_version"], context["recipient_verified"],
    )
    suggestion = Suggestion(
        ContextBinding(
            result["conversation_id"], result["session_id"], result["context_version"],
            result["draft_version"], active.recipient_verified,
        ),
        datetime.fromisoformat(result["expires_at"].upper()),
    )
    observed = datetime.fromisoformat(context["observed_at"].upper())
    requested_expiry = datetime.fromisoformat(request["expires_at"].upper())
    if (
        result["status"] != "ok"
        or result["request_id"] != request["request_id"]
        or suggestion.binding != active
        or not observed <= now < suggestion.expires_at <= requested_expiry
    ):
        raise RuntimeError("synthetic result does not match the active request")
    if may_insert(suggestion, active, now, explicitly_applied=True, consent_active=True):
        raise RuntimeError("synthetic result unexpectedly permits insertion")


def main() -> None:
    args = sys.argv[1:]
    if args not in ([], ["--limited-fixture"]):
        raise SystemExit("usage: python -m services.runtime.smoke_gateway [--limited-fixture]")
    root = Path(__file__).resolve().parents[2]
    fixture = root / "tests" / "fixtures" / "contracts" / "execute.json"
    exchange = json.loads(fixture.read_text(encoding="utf-8"))
    request = exchange["request"]
    validate_payload("request.schema.json", request)
    context = request["context"]
    now = datetime.fromisoformat(context["observed_at"].upper()) + timedelta(seconds=1)
    payload = json.dumps(request).encode()
    changed_draft = json.dumps(request | {
        "context": context | {"draft_version": context["draft_version"] + 1},
    }).encode()
    response_limit = Budget().max_response_bytes
    token = secrets.token_urlsafe()
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        port = reservation.getsockname()[1]
    process = subprocess.Popen(
        [sys.executable, "-m", "services.runtime.dev_gateway", *args],
        cwd=root,
        env={"COMM_GATEWAY_TOKEN": token, "COMM_GATEWAY_PORT": str(port)},
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
    )

    def call(raw: bytes, authenticated: bool = True, *, health: bool = False) -> tuple[int, dict, float]:
        headers = {"Content-Type": "application/json"}
        if authenticated:
            headers["Authorization"] = f"Bearer {token}"
        started = time.perf_counter_ns()
        connection = HTTPConnection("127.0.0.1", port, timeout=2)
        try:
            connection.request("GET" if health else "POST", "/healthz" if health else "/v1/execute", raw, headers)
            response = connection.getresponse()
            body = response.read(response_limit + 1)
            elapsed_ms = (time.perf_counter_ns() - started) / 1_000_000
            if len(body) > response_limit:
                raise RuntimeError("gateway reply exceeds the response budget")
            return response.status, json.loads(body), elapsed_ms
        finally:
            connection.close()

    try:
        for _ in range(100):
            if process.poll() is not None:
                raise RuntimeError("dev gateway stopped before startup")
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=0.05):
                    break
            except OSError:
                time.sleep(0.03)
        else:
            raise RuntimeError("dev gateway did not start")

        if args:
            probe_limits(call, payload, changed_draft, request, now)
        else:
            warmup, samples = benchmark(call, payload, changed_draft, request, exchange, now)
    finally:
        process.terminate()
        try:
            _, stderr = process.communicate(timeout=3)
        except subprocess.TimeoutExpired:
            process.kill()
            process.communicate()
            raise RuntimeError("dev gateway did not shut down") from None

    if stderr:
        raise RuntimeError("dev gateway emitted unexpected diagnostic output")
    if args:
        print("Loopback HTTP bounded fixture: health, auth, scope, atomic dispatch, quota and rate limits passed. Zero billed model calls.")
        return

    samples.sort()
    p95 = samples[math.ceil(len(samples) * 0.95) - 1]
    print(
        "Loopback HTTP synthetic mock: 401 unauthenticated, 400 invalid JSON, "
        "429 oversized, 403 wrong fixture and changed draft, 200 bound result with insertion denied."
    )
    print(
        f"Revision {warmup['model_revision']}. {len(samples)} warm requests, zero failures, "
        f"p50 {statistics.median(samples):.2f} ms, p95 {p95:.2f} ms, "
        f"range {samples[0]:.2f} to {samples[-1]:.2f} ms, zero billed model calls."
    )


def probe_limits(call: HTTPProbe, payload: bytes, changed_draft: bytes, request: dict, now: datetime) -> None:
    if call(b"", False, health=True)[:2] != (200, {"status": "ok"}):
        raise RuntimeError("expected content-free liveness")
    if call(payload, False)[:2] != (401, {"error": "unauthorized"}):
        raise RuntimeError("expected authenticated execution")
    if call(changed_draft)[:2] != (403, {"error": "policy_blocked"}):
        raise RuntimeError("expected fixed scope without consumption of dispatch quota")
    with ThreadPoolExecutor(max_workers=2) as pool:
        attempts = sorted(pool.map(call, (payload, payload)), key=lambda result: result[0])
    if [status for status, _, _ in attempts] != [200, 429]:
        raise RuntimeError("expected exactly one concurrent dispatch")
    verify_reply(request, attempts[0][1], now)
    if attempts[1][1] not in ({"error": "busy"}, {"error": "quota_exceeded"}):
        raise RuntimeError("expected bounded concurrent dispatch")
    following = [call(payload)[:2] for _ in range(3)]
    if following[0] != (429, {"error": "quota_exceeded"}) or following[-1] != (429, {"error": "rate_limited"}):
        raise RuntimeError("expected exhausted dispatch quota and rate window")


def benchmark(
    call: HTTPProbe, payload: bytes, changed_draft: bytes, request: dict, exchange: dict, now: datetime,
) -> tuple[dict, list[float]]:
    for raw, authenticate, expected_status, expected_error in (
        (payload, False, 401, "unauthorized"),
        (b"{", True, 400, "invalid_request"),
        (b" " * 65_537, True, 429, "request_too_large"),
        (b"{}", True, 403, "policy_blocked"),
        (changed_draft, True, 403, "policy_blocked"),
    ):
        if call(raw, authenticate)[:2] != (expected_status, {"error": expected_error}):
            raise RuntimeError(f"expected sanitized HTTP {expected_status}")
    status, warmup, _ = call(payload)
    if status != 200:
        raise RuntimeError("expected successful synthetic result")
    verify_reply(request, warmup, now)
    if (
        warmup["candidates"] != exchange["result"]["candidates"]
        or warmup["skill_versions"]
        or warmup["model_revision"] != "synthetic-gateway-v1"
    ):
        raise RuntimeError("unexpected content, model, or skill selection in synthetic result")

    samples = []
    for _ in range(20):
        status, result, elapsed = call(payload)
        if status != 200:
            raise RuntimeError("expected successful synthetic result")
        verify_reply(request, result, now)
        if result != warmup:
            raise RuntimeError("synthetic result changed during the sample")
        samples.append(elapsed)
    return warmup, samples


if __name__ == "__main__":
    main()
