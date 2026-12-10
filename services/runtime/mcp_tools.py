import asyncio
import json
import re
from collections.abc import Awaitable, Callable, Mapping
from copy import deepcopy
from datetime import datetime
from functools import cache
from typing import Any

from services.runtime.harness import Budget, Failure, _decode
from starter.contracts import CONTRACTS, SCHEMA_DIALECT, ContractViolation, validate_payload


_PROTOCOL_VERSION = "2026-07-28"
_VERSION_KEY = "io.modelcontextprotocol/protocolVersion"
_CAPABILITIES_KEY = "io.modelcontextprotocol/clientCapabilities"
_DESCRIPTIONS = {
    "reply": "Generate draft replies for one confirmed conversation excerpt.",
    "review": "Review a draft for tone, clarity, and tradeoffs in one confirmed excerpt.",
    "understand": "Describe one confirmed conversation excerpt with limitations and uncertainty.",
}
_RESULT_BINDINGS = {
    "conversation_id": "conversation_id",
    "session_id": "session_id",
    "context_version": "version",
    "draft_version": "draft_version",
}
Execute = Callable[[str, bytes], Awaitable[dict[str, Any] | Failure]]


class MCPProtocolError(ValueError):
    def __init__(self, code: int, message: str, data: dict[str, Any] | None = None) -> None:
        super().__init__(message)
        self.code = code
        self.data = data


@cache
def _schemas() -> dict[str, dict[str, Any]]:
    return {
        name: json.loads((CONTRACTS / f"{name}.schema.json").read_text(encoding="utf-8"))
        for name in ("request", "result", "context")
    }


def _definition(name: str, task: str) -> dict[str, Any]:
    schemas = _schemas()
    request = deepcopy(schemas["request"])
    del request["$schema"]
    request["properties"].update(
        task={"const": task},
        context={"$ref": "#/$defs/context"},
    )
    request["properties"]["policy"]["properties"]["allow_cloud"] = {"const": False}
    return {
        "name": name,
        "description": _DESCRIPTIONS[task],
        "inputSchema": {
            "$schema": SCHEMA_DIALECT,
            "type": "object",
            "additionalProperties": False,
            "properties": {"request": request},
            "required": ["request"],
            "$defs": {"context": deepcopy(schemas["context"])},
        },
        "outputSchema": deepcopy(schemas["result"]),
        "annotations": {"readOnlyHint": True, "openWorldHint": False},
    }


def _decode_params(raw: bytes, limit: int) -> dict[str, Any]:
    if not isinstance(raw, bytes) or len(raw) > limit:
        raise MCPProtocolError(-32602, "Invalid tool parameters")
    try:
        params = _decode(raw)
    except (ValueError, RecursionError):
        raise MCPProtocolError(-32602, "Invalid tool parameters") from None
    meta = params.get("_meta") if isinstance(params, dict) else None
    if (
        not isinstance(meta, dict)
        or not isinstance(meta.get(_VERSION_KEY), str)
        or not isinstance(meta.get(_CAPABILITIES_KEY), dict)
    ):
        raise MCPProtocolError(-32602, "Invalid protocol metadata")
    version = meta[_VERSION_KEY]
    if version != _PROTOCOL_VERSION:
        if re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", version) is None:
            raise MCPProtocolError(-32602, "Invalid protocol metadata")
        raise MCPProtocolError(
            -32022, "Unsupported protocol version",
            {"requested": version, "supported": [_PROTOCOL_VERSION]},
        )
    return params


def _tool_error(text: str) -> dict[str, Any]:
    return {"resultType": "complete", "isError": True, "content": [{"type": "text", "text": text}]}


def _json(value: object) -> bytes:
    return json.dumps(value, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode()


def _tool_result(result: dict[str, Any], request: dict[str, Any], limit: int) -> dict[str, Any]:
    validate_payload("result.schema.json", result)
    context = request["context"]
    if (
        result["status"] not in ("ok", "abstain")
        or result["request_id"] != request["request_id"]
        or any(result[field] != context[source] for field, source in _RESULT_BINDINGS.items())
        or datetime.fromisoformat(result["expires_at"].upper()) > datetime.fromisoformat(request["expires_at"].upper())
        or (result["status"] == "abstain" and any(result[field] for field in ("candidates", "facts", "hypotheses")))
    ):
        raise ContractViolation("unexpected runtime result")
    reply = {"resultType": "complete", "content": [], "isError": False, "structuredContent": result}
    encoded = _json(reply)
    if len(encoded) > limit:
        raise ContractViolation("tool result exceeds budget")
    return json.loads(encoded)


class MCPTools:
    def __init__(
        self,
        execute: Execute,
        allowed_tools: Callable[[], frozenset[str]],
        tool_tasks: Mapping[str, str],
        *,
        budget: Budget = Budget(),
    ) -> None:
        self._execute = execute
        self._allowed_tools = allowed_tools
        self._tool_tasks = dict(sorted((str(name), task) for name, task in tool_tasks.items()))
        if not set(self._tool_tasks.values()) <= _DESCRIPTIONS.keys():
            raise ValueError("unsupported tool task")
        self._budget = budget

    def _granted_tools(self) -> frozenset[str]:
        try:
            current = self._allowed_tools()
        except Exception:
            return frozenset()
        return current if isinstance(current, frozenset) else frozenset()

    async def handle(self, method: str, raw_params: bytes) -> dict[str, Any]:
        if method not in ("tools/list", "tools/call"):
            raise MCPProtocolError(-32601, "Method not found")
        params = _decode_params(raw_params, self._budget.max_request_bytes)
        granted = self._granted_tools()
        if method == "tools/list":
            if params.keys() != {"_meta"}:
                raise MCPProtocolError(-32602, "Invalid tool list parameters")
            result = {"resultType": "complete", "tools": [
                _definition(name, task) for name, task in self._tool_tasks.items() if name in granted
            ]}
            if len(_json(result)) > self._budget.max_response_bytes:
                raise MCPProtocolError(-32603, "Tool discovery unavailable")
            return result

        name = params.get("name")
        if params.keys() != {"_meta", "name", "arguments"} or not isinstance(name, str):
            raise MCPProtocolError(-32602, "Invalid tool call parameters")
        if name not in self._tool_tasks or name not in granted:
            raise MCPProtocolError(-32602, "Tool unavailable")
        arguments = params["arguments"]
        if not isinstance(arguments, dict) or arguments.keys() != {"request"}:
            return _tool_error("Invalid communication request")
        request = arguments["request"]
        try:
            validate_payload("request.schema.json", request)
            if request["task"] != self._tool_tasks[name] or request["policy"]["allow_cloud"]:
                return _tool_error("Invalid communication request")
            capsule = _json(request)
            if len(capsule) > self._budget.max_request_bytes:
                return _tool_error("Invalid communication request")
        except (ValueError, RecursionError):
            return _tool_error("Invalid communication request")

        try:
            async with asyncio.timeout(self._budget.timeout_seconds) as timeout:
                result = await self._execute(name, capsule)
            if timeout.expired() or name not in self._granted_tools() or not isinstance(result, dict):
                return _tool_error("Communication request unavailable")
            return _tool_result(result, request, self._budget.max_response_bytes)
        except Exception:
            return _tool_error("Communication request unavailable")
