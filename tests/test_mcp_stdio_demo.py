import asyncio
import json
import os
from pathlib import Path
import sys
from unittest import IsolatedAsyncioTestCase, skipUnless

from services.runtime.mcp_stdio_demo import serve_stdio
from services.runtime.mcp_tools import MCPTools


_VERSION = "io.modelcontextprotocol/protocolVersion"
_CAPABILITIES = "io.modelcontextprotocol/clientCapabilities"
_FIXTURE = Path(__file__).parent / "fixtures" / "contracts" / "execute.json"
_OPT_IN = "REPLYKIT_ENABLE_SYNTHETIC_MCP"


def _frame(method, *, request_id=None, **params):
    frame = {"jsonrpc": "2.0", "method": method, "params": params}
    if request_id is not None:
        frame["id"] = request_id
    return _line(frame)


def _line(value):
    return json.dumps(value).encode() + b"\n"


class MCPStdioCancellationTests(IsolatedAsyncioTestCase):
    async def test_cancel_notifies_no_result_and_keeps_other_methods_available(self):
        request = json.loads(_FIXTURE.read_bytes())["request"]
        reader = asyncio.StreamReader(limit=65_536)
        output = asyncio.Queue()
        started = asyncio.Event()
        stopped = asyncio.Event()

        async def execute(*_):
            started.set()
            try:
                await asyncio.Future()
            finally:
                stopped.set()

        async def send(frame):
            await output.put(json.loads(frame))

        tools = MCPTools(execute, lambda: frozenset({"generate_reply"}), {"generate_reply": "reply"})
        server = asyncio.create_task(serve_stdio(reader, send, tools))
        self.addAsyncCleanup(self.finish, reader, server)
        meta = {_VERSION: "2026-07-28", _CAPABILITIES: {}}
        reader.feed_data(_frame("tools/call", request_id=1, _meta=meta, name="generate_reply",
                                arguments={"request": request}))
        await asyncio.wait_for(started.wait(), 2)

        reader.feed_data(_frame("notifications/cancelled", requestId=1, reason="PRIVATE REASON"))
        await asyncio.wait_for(stopped.wait(), 2)
        reader.feed_data(_frame("server/discover", request_id=2, _meta=meta))
        response = await asyncio.wait_for(output.get(), 2)
        self.assertEqual(response["id"], 2)
        self.assertEqual(response["result"]["supportedVersions"], ["2026-07-28"])
        self.assertTrue(output.empty())

    async def test_duplicate_ids_and_excess_pending_requests_do_not_dispatch(self):
        request = json.loads(_FIXTURE.read_bytes())["request"]
        reader = asyncio.StreamReader(limit=65_536)
        output = asyncio.Queue()
        started = asyncio.Queue()
        release = asyncio.Event()

        async def execute(*_):
            await started.put(True)
            await release.wait()
            return {"unexpected": "unavailable"}

        async def send(frame):
            await output.put(json.loads(frame))

        tools = MCPTools(execute, lambda: frozenset({"generate_reply"}), {"generate_reply": "reply"})
        server = asyncio.create_task(serve_stdio(reader, send, tools))
        self.addAsyncCleanup(self.finish, reader, server)
        params = {
            "_meta": {_VERSION: "2026-07-28", _CAPABILITIES: {}},
            "name": "generate_reply",
            "arguments": {"request": request},
        }
        reader.feed_data(b"".join(_frame("tools/call", request_id=value, **params) for value in (1, 1, 2, 3, 4, 5)))
        duplicate = await asyncio.wait_for(output.get(), 2)
        excess = await asyncio.wait_for(output.get(), 2)
        self.assertEqual(duplicate["error"]["code"], -32600)
        self.assertNotIn("id", duplicate)
        self.assertEqual(excess["id"], 5)
        self.assertEqual(excess["error"]["code"], -32603)
        for _ in range(4):
            await asyncio.wait_for(started.get(), 2)
        self.assertTrue(started.empty())
        release.set()
        accepted = [await asyncio.wait_for(output.get(), 2) for _ in range(4)]
        self.assertEqual({message["id"] for message in accepted}, {1, 2, 3, 4})

    async def finish(self, reader, server):
        reader.feed_eof()
        await asyncio.wait_for(server, 2)


@skipUnless(os.name == "posix", "synthetic stdio subprocess requires POSIX pipes")
class MCPStdioSubprocessTests(IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.env = {key: val for key, val in os.environ.items() if key != _OPT_IN}

    async def launch(self, *, enabled):
        if enabled:
            self.env[_OPT_IN] = "1"
        process = await asyncio.create_subprocess_exec(
            sys.executable, "-m", "services.runtime.mcp_stdio_demo", env=self.env,
            stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
        )
        self.addAsyncCleanup(self.finish, process)
        return process

    async def finish(self, process):
        if process.stdin and not process.stdin.is_closing():
            process.stdin.close()
        try:
            await asyncio.wait_for(process.wait(), 3)
        except TimeoutError:
            process.kill()
            await process.wait()

    async def send(self, process, frame):
        process.stdin.write(frame)
        await process.stdin.drain()
        line = await asyncio.wait_for(process.stdout.readline(), 3)
        self.assertTrue(line, "fixture exited before sending its reply")
        return json.loads(line)

    async def test_process_refuses_without_explicit_opt_in(self):
        process = await self.launch(enabled=False)
        stdout, _ = await asyncio.wait_for(process.communicate(), 3)
        self.assertNotEqual(process.returncode, 0)
        self.assertEqual(stdout, b"")

    async def test_real_stdio_discovery_call_validation_and_shutdown(self):
        process = await self.launch(enabled=True)
        meta = {_VERSION: "2026-07-28", _CAPABILITIES: {}}
        discover = await self.send(process, _frame("server/discover", request_id=1, _meta=meta))
        self.assertEqual(discover["result"]["supportedVersions"], ["2026-07-28"])
        self.assertEqual(discover["result"]["capabilities"], {"tools": {}})
        tools = await self.send(process, _frame("tools/list", request_id="list", _meta=meta))
        self.assertEqual(tools["id"], "list")
        self.assertEqual({tool["name"] for tool in tools["result"]["tools"]},
                         {"generate_reply", "understand_conversation", "evaluate_reply"})
        fixture = json.loads(_FIXTURE.read_bytes())
        for number, operation, task in ((2, "generate_reply", "reply"),
                                        (3, "understand_conversation", "understand"),
                                        (4, "evaluate_reply", "review")):
            reply = await self.send(process, _frame("tools/call", request_id=number, _meta=meta, name=operation,
                                                   arguments={"request": fixture["request"] | {"task": task}}))
            self.assertEqual(reply["id"], number)
            self.assertFalse(reply["result"]["isError"])
            self.assertEqual(reply["result"]["structuredContent"]["request_id"], fixture["request"]["request_id"])

        changed = fixture["request"] | {"intent": "PRIVATE INPUT"}
        blocked = await self.send(process, _frame("tools/call", request_id=5, _meta=meta, name="generate_reply",
                                                  arguments={"request": changed}))
        self.assertTrue(blocked["result"]["isError"])
        self.assertNotIn("PRIVATE INPUT", str(blocked))
        bad = await self.send(process, b'{"not a valid request"}\n')
        self.assertEqual(bad["error"]["code"], -32700)
        denied = await self.send(process, _frame("tools/call", request_id=6, _meta=meta, name="send_message",
                                                 arguments={"request": fixture["request"]}))
        self.assertEqual(denied["error"]["code"], -32602)
        legacy = await self.send(process, _frame("server/discover", request_id=7,
                                                 _meta=meta | {_VERSION: "2025-11-25"}))
        self.assertEqual(legacy["error"]["code"], -32022)

        process.stdin.close()
        self.assertEqual(await asyncio.wait_for(process.wait(), 3), 0)
        self.assertEqual(await process.stdout.read(), b"")
        self.assertEqual(await process.stderr.read(), b"")

    async def test_overlong_frame_refuses_and_exits(self):
        process = await self.launch(enabled=True)
        reply = await self.send(process, b" " * 65_537 + b"\n")
        self.assertEqual(reply["error"]["code"], -32600)
        self.assertEqual(await asyncio.wait_for(process.wait(), 3), 0)
