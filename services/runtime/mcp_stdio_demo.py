import asyncio
import os
import sys
from asyncio.streams import FlowControlMixin
from collections.abc import Awaitable, Callable
from typing import Any

from services.runtime.harness import Budget, _decode
from services.runtime.mcp_tools import MCPProtocolError, MCPTools, _decode_params, _json, _PROTOCOL_VERSION


_MAX_FRAME_BYTES = 65_536
_MAX_PENDING = 4
_ENABLE_FIXTURE = "REPLYKIT_ENABLE_SYNTHETIC_MCP"
_SERVER_INFO = {"name": "replykit-synthetic-fixture", "version": "1"}
_Message = dict[str, Any]
_RequestID = str | int


def _valid_id(value: object) -> bool:
    if type(value) is str:
        return len(value) <= 128
    return type(value) is int and abs(value) < 2 ** 53


def _error(code: int, message: str, request_id: _RequestID | None = None,
           data: dict[str, Any] | None = None) -> _Message:
    body: _Message = {"jsonrpc": "2.0", "error": {"code": code, "message": message}}
    if request_id is not None:
        body["id"] = request_id
    if data is not None:
        body["error"]["data"] = data
    return body


async def _dispatch(method: str, params: object, tools: MCPTools) -> _Message:
    raw = _json(params)
    if method == "server/discover":
        if _decode_params(raw, _MAX_FRAME_BYTES).keys() != {"_meta"}:
            raise MCPProtocolError(-32602, "Invalid discovery parameters")
        return {
            "resultType": "complete",
            "supportedVersions": [_PROTOCOL_VERSION],
            "capabilities": {"tools": {}},
        }
    return await tools.handle(method, raw)


async def serve_stdio(reader: asyncio.StreamReader, emit: Callable[[bytes], Awaitable[None]], tools: MCPTools) -> None:
    pending: dict[_RequestID, asyncio.Task[None]] = {}
    receiver = asyncio.current_task()

    async def write(message: _Message) -> None:
        frame = _json(message)
        if len(frame) > _MAX_FRAME_BYTES:
            frame = _json(_error(-32603, "Result unavailable", message.get("id")))
        async with asyncio.timeout(1.0):
            await emit(frame + b"\n")

    async def respond(request_id: _RequestID, method: str, params: object) -> None:
        try:
            result = await _dispatch(method, params, tools)
            result["_meta"] = {"io.modelcontextprotocol/serverInfo": _SERVER_INFO}
            message = {"jsonrpc": "2.0", "id": request_id, "result": result}
        except MCPProtocolError as error:
            message = _error(error.code, str(error), request_id, error.data)
        except Exception:
            message = _error(-32603, "Result unavailable", request_id)

        if asyncio.current_task().cancelling():
            return
        try:
            await write(message)
        except (ConnectionError, TimeoutError):
            receiver.cancel()

    try:
        while True:
            try:
                line = await reader.readuntil(b"\n")
            except asyncio.LimitOverrunError:
                await write(_error(-32600, "Frame exceeds size limit"))
                break
            except asyncio.IncompleteReadError as error:
                if error.partial:
                    await write(_error(-32700, "Incomplete JSON-RPC frame"))
                break
            if len(line) > _MAX_FRAME_BYTES + 1:
                await write(_error(-32600, "Frame exceeds size limit"))
                break

            try:
                frame = _decode(line[:-1])
            except (ValueError, RecursionError):
                await write(_error(-32700, "Invalid JSON"))
                continue

            if not isinstance(frame, dict) or frame.get("jsonrpc") != "2.0":
                await write(_error(-32600, "Invalid JSON-RPC request"))
                continue

            method, params = frame.get("method"), frame.get("params", {})
            if frame.keys() - {"jsonrpc", "id", "method", "params"} or not isinstance(method, str):
                await write(_error(-32600, "Invalid JSON-RPC request"))
                continue
            if "id" not in frame:
                if method == "notifications/cancelled" and isinstance(params, dict):
                    target = params.get("requestId")
                    reason = params.get("reason", "")
                    if isinstance(reason, str) and _valid_id(target) and target in pending:
                        pending[target].cancel()
                continue

            request_id = frame["id"]
            if not _valid_id(request_id) or request_id in pending:
                await write(_error(-32600, "Invalid request ID"))
            elif len(pending) >= _MAX_PENDING:
                await write(_error(-32603, "Too many pending requests", request_id))
            else:
                task = asyncio.create_task(respond(request_id, method, params))
                pending[request_id] = task
                task.add_done_callback(lambda _, key=request_id: pending.pop(key, None))
    except (ConnectionError, TimeoutError):
        pass
    finally:
        tasks = tuple(pending.values())
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)


class _OutputProtocol(FlowControlMixin):
    def __init__(self, loop: asyncio.AbstractEventLoop) -> None:
        super().__init__(loop=loop)
        self.closed = loop.create_future()

    def connection_lost(self, error: Exception | None) -> None:
        super().connection_lost(error)
        if not self.closed.done():
            self.closed.set_result(None)

    def _get_close_waiter(self, stream: asyncio.StreamWriter) -> asyncio.Future[None]:
        return self.closed


async def _run(tools: MCPTools) -> None:
    loop = asyncio.get_running_loop()
    reader = asyncio.StreamReader(limit=_MAX_FRAME_BYTES)
    incoming, _ = await loop.connect_read_pipe(lambda: asyncio.StreamReaderProtocol(reader), sys.stdin.buffer)
    try:
        outgoing, protocol = await loop.connect_write_pipe(lambda: _OutputProtocol(loop), sys.stdout.buffer)
        writer = asyncio.StreamWriter(outgoing, protocol, None, loop)

        async def emit(line: bytes) -> None:
            writer.write(line)
            await writer.drain()

        try:
            await serve_stdio(reader, emit, tools)
        finally:
            writer.close()
            try:
                async with asyncio.timeout(1.0):
                    await writer.wait_closed()
            except TimeoutError:
                outgoing.abort()
    finally:
        incoming.close()


def main() -> int:
    if os.environ.get(_ENABLE_FIXTURE) != "1" or os.name != "posix":
        return 2

    from services.runtime.communication_intelligence import API_VERSION, EXTERNAL_TOOL_TASKS
    from services.runtime.external_agent_demo import create_fixture_executor

    budget = Budget()
    fixture = create_fixture_executor(budget=budget)

    async def invoke(name: str, raw: bytes):
        envelope = {"version": API_VERSION, "operation": name, "request": _decode(raw)}
        return await fixture(_json(envelope))

    tools = MCPTools(invoke, lambda: frozenset(EXTERNAL_TOOL_TASKS), EXTERNAL_TOOL_TASKS, budget=budget)
    try:
        asyncio.run(_run(tools))
    except (OSError, ValueError, asyncio.CancelledError):
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
