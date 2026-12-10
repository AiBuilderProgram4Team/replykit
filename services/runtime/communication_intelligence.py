import asyncio
import json
from collections.abc import Callable
from dataclasses import replace
from datetime import datetime
from enum import StrEnum
from types import MappingProxyType
from typing import Any

from services.runtime.external_agent_permissions import (
    ExternalAgentGrant, ExternalAgentIdentity, ExternalTool, authorize_external_agent, fingerprint_context,
)
from services.runtime.harness import Authority, Budget, Failure, Provider, _decode, _utc_now, execute
from starter.contracts import validate_payload
from starter.guards import ContextBinding


API_VERSION = "1"
EXTERNAL_TOOL_TASKS = MappingProxyType({
    ExternalTool.UNDERSTAND_CONVERSATION: "understand",
    ExternalTool.GENERATE_REPLY: "reply",
    ExternalTool.EVALUATE_REPLY: "review",
})


class ExternalFailure(StrEnum):
    UNSUPPORTED_OPERATION = "unsupported_operation"


async def execute_external(
    raw: bytes,
    *,
    identity: ExternalAgentIdentity,
    contact_id: str,
    grant_reader: Callable[[], ExternalAgentGrant | None],
    authority_reader: Callable[[], Authority | None],
    provider: Provider,
    budget: Budget = Budget(),
    clock: Callable[[], datetime] = _utc_now,
) -> dict[str, Any] | Failure | ExternalFailure:
    loop = asyncio.get_running_loop()
    deadline = loop.time() + budget.timeout_seconds
    if not isinstance(raw, bytes):
        return Failure.INVALID_REQUEST
    if len(raw) > budget.max_request_bytes:
        return Failure.REQUEST_TOO_LARGE

    try:
        invocation = _decode(raw)
        validate_payload("communication-intelligence-request.schema.json", invocation)
    except (RecursionError, ValueError):
        return Failure.INVALID_REQUEST

    operation = ExternalTool(invocation["operation"])
    task = EXTERNAL_TOOL_TASKS.get(operation)
    if task is None:
        return ExternalFailure.UNSUPPORTED_OPERATION
    request = invocation["request"]
    if request["task"] != task:
        return Failure.INVALID_REQUEST

    context = request["context"]
    binding = ContextBinding(
        context["conversation_id"], context["session_id"], context["version"],
        context["draft_version"], context["recipient_verified"],
    )
    try:
        grant = grant_reader()
        authority = authority_reader()
        admitted = authorize_external_agent(
            identity=identity, tool=operation, contact_id=contact_id, binding=binding,
            context_digest=fingerprint_context(context), grant=grant, authority=authority, provider=provider, now=clock(),
        )
    except Exception:
        return Failure.POLICY_BLOCKED
    if admitted is None:
        return Failure.POLICY_BLOCKED

    def current_scope() -> Authority | None:
        if grant_reader() != grant or authority_reader() != authority:
            return None
        return admitted

    capsule = json.dumps(request, ensure_ascii=False, separators=(",", ":"), allow_nan=False).encode("utf-8")
    remaining = deadline - loop.time()
    if remaining <= 0:
        return Failure.TIMEOUT
    return await execute(
        capsule, owner_id=admitted.owner_id, authorized_scope=current_scope, provider=provider,
        budget=replace(budget, timeout_seconds=remaining), clock=clock,
    )
