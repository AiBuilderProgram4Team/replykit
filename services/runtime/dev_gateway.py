import json
import os
import sys
from datetime import datetime, timedelta
from pathlib import Path

import uvicorn
from fastapi import FastAPI

from services.runtime.gateway import AccountLimits, GatewayAccount, create_account_app, create_app
from services.runtime.harness import Authority, GenerationInput, Provider
from starter.guards import ContextBinding


_FIXTURE = Path(__file__).resolve().parents[2] / "tests" / "fixtures" / "contracts" / "execute.json"
_OUTPUT_FIELDS = ("status", "candidates", "facts", "hypotheses", "limitations")


def create_dev_app(bearer_token: str, *, limited: bool = False) -> FastAPI:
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

    provider = Provider("synthetic", "synthetic-gateway-v1", generate)

    def scope() -> Authority:
        return authority

    def clock() -> datetime:
        return observed + timedelta(seconds=1)

    if limited:
        limits = AccountLimits(
            requests_per_window=4, window_seconds=30, max_dispatches=1,
            max_cost_nano_usd=0, dispatch_cost_nano_usd=0,
        )
        account = GatewayAccount(bearer_token, owner, scope, provider, limits)
        return create_account_app((account,), clock=clock, synthetic_request=request)
    return create_app(
        bearer_token=bearer_token, owner_id=owner, authorized_scope=scope,
        provider=provider, clock=clock, synthetic_request=request,
    )


def main() -> None:
    args = sys.argv[1:]
    if args not in ([], ["--limited-fixture"]):
        raise SystemExit("usage: python -m services.runtime.dev_gateway [--limited-fixture]")
    if any(os.environ.get(name, "mock") != "mock" for name in ("MODEL_PROVIDER", "DECISION_PROVIDER")):
        raise SystemExit("dev gateway requires mock generation and decision providers")
    try:
        app = create_dev_app(os.environ.get("COMM_GATEWAY_TOKEN", ""), limited=bool(args))
        port = int(os.environ.get("COMM_GATEWAY_PORT", "8765"))
        if not 0 <= port <= 65_535:
            raise ValueError("invalid port")
    except ValueError:
        raise SystemExit("configure a random URL-safe dev token and a valid port") from None
    serve(app, host="127.0.0.1", port=port)


def serve(app: FastAPI, *, host: str, port: int) -> None:
    uvicorn.run(
        app, host=host, port=port, proxy_headers=False, ws="none",
        access_log=False, log_level="warning", limit_concurrency=16, timeout_keep_alive=2,
    )


if __name__ == "__main__":
    main()
