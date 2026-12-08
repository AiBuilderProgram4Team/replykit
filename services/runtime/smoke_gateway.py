import json
import math
import secrets
import socket
import statistics
import subprocess
import sys
import time
from pathlib import Path
from urllib.error import HTTPError
from urllib.request import ProxyHandler, Request, build_opener

from starter.contracts import validate_payload


def main() -> None:
    root = Path(__file__).resolve().parents[2]
    fixture = root / "tests" / "fixtures" / "contracts" / "execute.json"
    payload = json.dumps(json.loads(fixture.read_text(encoding="utf-8"))["request"]).encode()
    token = secrets.token_urlsafe()
    with socket.socket() as reservation:
        reservation.bind(("127.0.0.1", 0))
        port = reservation.getsockname()[1]
    process = subprocess.Popen(
        [sys.executable, "-m", "services.runtime.dev_gateway"],
        cwd=root,
        env={"COMM_GATEWAY_TOKEN": token, "COMM_GATEWAY_PORT": str(port)},
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
    )
    opener = build_opener(ProxyHandler({}))
    url = f"http://127.0.0.1:{port}/v1/execute"

    def post(raw: bytes, authenticated: bool = True) -> tuple[int, dict, float]:
        headers = {"Content-Type": "application/json"}
        if authenticated:
            headers["Authorization"] = f"Bearer {token}"
        started = time.perf_counter_ns()
        try:
            response = opener.open(Request(url, raw, headers), timeout=2)
        except HTTPError as rejected:
            response = rejected
        with response:
            body = response.read()
            elapsed_ms = (time.perf_counter_ns() - started) / 1_000_000
            return response.status, json.loads(body), elapsed_ms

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

        for raw, authenticate, expected_status, expected_error in (
            (payload, False, 401, "unauthorized"),
            (b"{", True, 400, "invalid_request"),
            (b" " * 65_537, True, 429, "request_too_large"),
            (b"{}", True, 403, "policy_blocked"),
        ):
            if post(raw, authenticate)[:2] != (expected_status, {"error": expected_error}):
                raise RuntimeError(f"expected sanitized HTTP {expected_status}")
        status, warmup, _ = post(payload)
        if status != 200 or warmup.get("status") != "ok":
            raise RuntimeError("expected successful synthetic result")
        validate_payload("result.schema.json", warmup)

        samples = []
        for _ in range(20):
            status, result, elapsed = post(payload)
            validate_payload("result.schema.json", result)
            if status != 200 or result != warmup:
                raise RuntimeError('synthetic result changed during the sample')
            samples.append(elapsed)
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
    samples.sort()
    p95 = samples[math.ceil(len(samples) * 0.95) - 1]
    print(
        "Loopback HTTP synthetic mock: 401 unauthenticated, 400 invalid JSON, "
        "429 oversized, 403 wrong fixture, 200 validated."
    )
    print(
        f"Revision {warmup['model_revision']}. {len(samples)} warm requests, zero failures, "
        f"p50 {statistics.median(samples):.2f} ms, p95 {p95:.2f} ms, "
        f"range {samples[0]:.2f} to {samples[-1]:.2f} ms, zero billed model calls."
    )


if __name__ == "__main__":
    main()
