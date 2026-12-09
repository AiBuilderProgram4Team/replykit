import json
import os
import secrets
import socket
import subprocess
from datetime import datetime, timedelta
from http.client import HTTPConnection
from pathlib import Path
from tempfile import TemporaryDirectory

from services.runtime.smoke_gateway import probe_limits


ROOT = Path(__file__).resolve().parents[2]


def replay(port: int, token: str) -> None:
    fixture = ROOT / "tests/fixtures/contracts/execute.json"
    request = json.loads(fixture.read_text(encoding="utf-8"))["request"]
    context = request["context"]
    payload = json.dumps(request).encode()
    changed_draft = json.dumps(request | {
        "context": context | {"draft_version": context["draft_version"] + 1},
    }).encode()
    now = datetime.fromisoformat(context["observed_at"]) + timedelta(seconds=1)

    def call(body: bytes, authenticated: bool = True, *, health: bool = False) -> tuple[int, dict, float]:
        headers = {"Content-Type": "application/json"}
        if authenticated:
            headers["Authorization"] = f"Bearer {token}"
        connection = HTTPConnection("127.0.0.1", port, timeout=2)
        try:
            connection.request("GET" if health else "POST", "/healthz" if health else "/v1/execute", body, headers)
            response = connection.getresponse()
            if response.getheader("Cache-Control") != "no-store":
                raise RuntimeError("fixture response must disable caching")
            return response.status, json.loads(response.read(65_537)), 0.0
        finally:
            connection.close()

    probe_limits(call, payload, changed_draft, request, now)


def main() -> None:
    with TemporaryDirectory(prefix="replykit-fixture-") as path:
        token_file = Path(path) / "bearer"
        token = secrets.token_urlsafe()
        token_file.write_text(token, encoding="ascii")
        token_file.chmod(0o444)
        with socket.socket() as reservation:
            reservation.bind(("127.0.0.1", 0))
            port = reservation.getsockname()[1]
        project = f"replykit-fixture-{secrets.token_hex(6)}"
        compose = ["docker", "compose", "--env-file", "/dev/null", "-p", project, "-f", "deploy/fixture/compose.yaml"]
        env = os.environ | {"REPLYKIT_FIXTURE_TOKEN_FILE": str(token_file), "REPLYKIT_FIXTURE_PORT": str(port)}

        def run(*args: str) -> None:
            subprocess.run([*compose, *args], cwd=ROOT, env=env, check=True, timeout=300)

        run("config", "--quiet")
        try:
            run("up", "--build", "--wait", "--wait-timeout", "30")
            replay(port, token)
            run("up", "--force-recreate", "--no-build", "--wait", "--wait-timeout", "30")
            replay(port, token)
        finally:
            run("down", "--rmi", "local")
    print("Self-host fixture passed Linux container startup, health, HTTP contract, and clean recreation.")


if __name__ == "__main__":
    main()
