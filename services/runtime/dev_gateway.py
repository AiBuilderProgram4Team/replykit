import json
import os
from datetime import datetime, timedelta
from pathlib import Path

import uvicorn
from fastapi import FastAPI

from services.runtime.gateway import create_app
from services.runtime.harness import Authority, GenerationInput, Provider
from starter.guards import ContextBinding


_FIXTURE = Path(__file__).resolve().parents[2] / "tests" / "fixtures" / "contracts" / "execute.json"
_OUTPUT_FIELDS = ("status", "candidates", "facts", "hypotheses", "limitations")


def create_dev_app(bearer_token: str) -> FastAPI:
    exchange = json.loads(_FIXTURE.read_text(encoding="utf-8"))
    request = exchange["request"]
    context = request["context"]
    owner = "synthetic-owner"
    binding = ContextBinding(
        context["conversation_id"], context["session_id"], context["version"],
        context["draft_version"], context["recipient_verified"],
    )
    observed = datetime.fromisoformat(context["observed_at"])
    authority = Authority(
        owner, binding, request["policy"]["consent_version"],
        datetime.fromisoformat(request["expires_at"]), frozenset({"synthetic"}),
        False, False,
    )
    generated = json.dumps({key: exchange["result"][key] for key in _OUTPUT_FIELDS}).encode()

    async def generate(_prompt: GenerationInput) -> bytes:
        return generated

    return create_app(
        bearer_token=bearer_token, owner_id=owner, authorized_scope=lambda: authority,
        provider=Provider("synthetic", "synthetic-gateway-v1", generate),
        clock=lambda: observed + timedelta(seconds=1), synthetic_request=request,
    )


def main() -> None:
    if any(os.environ.get(name, "mock") != "mock" for name in ("MODEL_PROVIDER", "DECISION_PROVIDER")):
        raise SystemExit("dev gateway requires mock generation and decision providers")
    try:
        app = create_dev_app(os.environ.get("COMM_GATEWAY_TOKEN", ""))
        port = int(os.environ.get("COMM_GATEWAY_PORT", "8765"))
        if not 0 <= port <= 65_535:
            raise ValueError("invalid port")
    except ValueError:
        raise SystemExit("configure a random URL-safe dev token and a valid port") from None
    uvicorn.run(
        app, host="127.0.0.1", port=port, proxy_headers=False, ws="none",
        access_log=False, log_level="warning", limit_concurrency=16, timeout_keep_alive=2,
    )


if __name__ == "__main__":
    main()
