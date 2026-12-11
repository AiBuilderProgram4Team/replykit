import asyncio
import json
import secrets
import sqlite3
import sys
import unittest
from contextlib import closing
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from pathlib import Path
from tempfile import TemporaryDirectory
from uuid import uuid4

from services.runtime.gateway import create_app
from services.runtime.harness import Authority, Budget, Provider
from starter.contracts import validate_payload
from starter.guards import ContextBinding
from tests.test_runtime import installed_skill_fixture


FIXTURE = Path(__file__).parent / "fixtures" / "contracts" / "execute.json"
CLOCK = datetime(2026, 1, 1, 12, 4, 15, tzinfo=timezone.utc)


class GatewayTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.token = secrets.token_urlsafe()
        self.headers = [
            (b"authorization", f"Bearer {self.token}".encode()),
            (b"content-type", b"application/json"),
        ]
        exchange = json.loads(FIXTURE.read_text(encoding="utf-8"))
        self.raw = json.dumps(exchange["request"]).encode()
        self.output = {
            key: exchange["result"][key]
            for key in ("status", "candidates", "facts", "hypotheses", "limitations")
        }
        self.calls = 0
        self.authority = Authority(
            "synthetic-owner",
            ContextBinding("synthetic-conversation-1", "synthetic-session-1", 4, 2, False),
            "synthetic-consent-1",
            CLOCK + timedelta(minutes=1),
            frozenset({"synthetic"}),
            False,
            False,
        )
        self.provider = Provider("synthetic", "synthetic-gateway-v1", self.generate)

    async def generate(self, _prompt):
        self.calls += 1
        return json.dumps(self.output).encode()

    def app(self, *, budget=Budget()):
        return create_app(
            bearer_token=self.token,
            owner_id="synthetic-owner",
            authorized_scope=lambda: self.authority,
            provider=self.provider,
            budget=budget,
            clock=lambda: CLOCK,
        )

    async def send(self, app, *, body=None, headers=None, disconnect=None, receive_body=None,
                   method="POST", path="/v1/execute"):
        emitted = []
        body = self.raw if body is None else body
        chunks = [body] if isinstance(body, bytes) else body
        received = 0

        async def receive():
            nonlocal received
            if received < len(chunks):
                if receive_body is not None:
                    await receive_body.wait()
                chunk = chunks[received]
                received += 1
                return {"type": "http.request", "body": chunk, "more_body": received < len(chunks)}
            if disconnect is not None:
                await disconnect.wait()
                return {"type": "http.disconnect"}
            await asyncio.Future()

        async def emit(message):
            emitted.append(message)

        await app({
            "type": "http",
            "asgi": {"version": "3.0"},
            "http_version": "1.1",
            "method": method,
            "scheme": "http",
            "path": path,
            "raw_path": path.encode(),
            "query_string": b"",
            "headers": self.headers if headers is None else headers,
            "client": ("127.0.0.1", 12345),
            "server": ("127.0.0.1", 8000),
        }, receive, emit)
        head, body = emitted
        return head["status"], json.loads(body["body"]), received

    async def test_rejects_unauthenticated_request_without_reading_body(self):
        status, result, received = await self.send(
            self.app(), headers=[(b"content-type", b"application/json")]
        )
        self.assertEqual((status, received, self.calls), (401, 0, 0))
        self.assertEqual(result, {"error": "unauthorized"})

    async def test_authenticated_route_uses_its_local_installed_skill_and_denies_after_uninstall(self):
        selection, _ = installed_skill_fixture()
        app = create_app(
            bearer_token=self.token, owner_id=self.authority.owner_id, authorized_scope=lambda: self.authority,
            provider=replace(self.provider, accepts_skill_guidance=True), clock=lambda: CLOCK,
            installed_skill=selection,
        )
        status, result, _ = await self.send(app)
        self.assertEqual(status, 200)
        self.assertEqual(result["skill_versions"], [f"synthetic-timing@1.0.0#{selection.pin.digest}"])
        self.assertEqual(self.calls, 1)
        selection.registry.uninstall(selection.generation, scope=selection.scope)
        status, result, _ = await self.send(app)
        self.assertEqual((status, result, self.calls), (403, {"error": "policy_blocked"}, 1))

    async def test_unambiguous_auth_header_required(self):
        for headers in (
            [(b"authorization", b"Bearer SYNTHETIC_SENTINEL")],
            self.headers + [(b"authorization", b"Bearer SYNTHETIC_SENTINEL")],
        ):
            status, result, received = await self.send(self.app(), headers=headers)
            self.assertEqual((status, received, self.calls), (401, 0, 0))
            self.assertNotIn("SYNTHETIC_SENTINEL", str(result))

    async def test_executes_valid_synthetic_request(self):
        status, result, _ = await self.send(self.app())
        self.assertEqual(status, 200)
        validate_payload("result.schema.json", result)
        self.assertEqual((result["status"], self.calls), ("ok", 1))

    async def test_malformed_and_oversized_are_sanitized(self):
        app = self.app(budget=Budget(max_request_bytes=32))
        for body, status, error in (
            (b'{"SYNTHETIC_SENTINEL":', 400, "invalid_request"),
            ([b"x" * 20, b"y" * 20, b"z" * 20], 429, "request_too_large"),
        ):
            with self.subTest(status=status):
                got, result, received = await self.send(app, body=body)
                self.assertEqual((got, result), (status, {"error": error}))
                self.assertLessEqual(received, 2)
        self.assertEqual(self.calls, 0)

    async def test_rejects_unverified_cloud_provider_despite_policy_opt_in(self):
        self.provider = replace(self.provider, is_cloud=True)
        self.authority = replace(self.authority, allow_cloud=True)
        request = json.loads(self.raw)
        request["policy"]["allow_cloud"] = True
        status, result, _ = await self.send(self.app(), body=json.dumps(request).encode())
        self.assertEqual((status, result, self.calls), (403, {"error": "policy_blocked"}, 0))

    async def test_concurrency_rejection_and_disconnect_release_capacity(self):
        started = asyncio.Event()
        released = asyncio.Event()
        disconnect = asyncio.Event()
        old_generate = self.provider.generate

        async def hold(prompt):
            if started.is_set():
                return await old_generate(prompt)
            started.set()
            try:
                await asyncio.Future()
            finally:
                released.set()

        self.provider = replace(self.provider, generate=hold)
        app = self.app()
        first = asyncio.create_task(self.send(app, disconnect=disconnect))
        try:
            await asyncio.wait_for(started.wait(), 1)
            status, result, received = await self.send(app)
            self.assertEqual((status, result, received), (429, {"error": "busy"}, 0))
        finally:
            disconnect.set()
            await asyncio.wait_for(first, 1)
        await asyncio.wait_for(released.wait(), 1)
        status, result, _ = await self.send(app)
        self.assertEqual((status, result["status"], self.calls), (200, "ok", 1))

    async def test_slow_body_consumes_request_budget_and_releases_capacity(self):
        validate_payload("request.schema.json", json.loads(self.raw))
        app = self.app(budget=Budget(timeout_seconds=0.08))
        stalled = asyncio.Event()
        status, result, received = await self.send(app, receive_body=stalled)
        self.assertEqual((status, result, received, self.calls), (429, {"error": "timeout"}, 0, 0))
        status, result, _ = await self.send(app)
        self.assertEqual((status, result.get("status"), self.calls), (200, "ok", 1), result)

    async def test_provider_unavailable_uses_sanitized_503(self):
        async def unavailable(_prompt):
            self.calls += 1
            raise RuntimeError("SYNTHETIC_PROVIDER_SENTINEL")

        self.provider = replace(self.provider, generate=unavailable)
        status, result, _ = await self.send(self.app())
        self.assertEqual(status, 503)
        self.assertEqual(result, {"error": "provider_unavailable"})
        self.assertEqual(self.calls, 1)

    def account(self, **changes):
        from services.runtime.gateway import AccountLimits, GatewayAccount

        return replace(GatewayAccount(
            bearer_token=self.token, owner_id=self.authority.owner_id,
            authorized_scope=lambda: self.authority, provider=self.provider,
            limits=AccountLimits(
                requests_per_window=4, window_seconds=30, max_dispatches=3,
                max_cost_nano_usd=4, dispatch_cost_nano_usd=3,
            ),
        ), **changes)

    def account_app(self, *accounts, **options):
        from services.runtime.gateway import create_account_app

        return create_account_app(accounts, clock=lambda: CLOCK, **options)

    async def test_identity_fixes_provider_and_context_lease_independently_of_body(self):
        other_token = secrets.token_urlsafe()
        other_authority = replace(self.authority, owner_id="other-owner", binding=replace(
            self.authority.binding, conversation_id="other-conversation",
        ))
        app = self.account_app(self.account(), self.account(
            bearer_token=other_token, owner_id=other_authority.owner_id,
            authorized_scope=lambda: other_authority,
            provider=replace(self.provider, model_revision="other-pinned-revision"),
        ))
        other_headers = [(b"authorization", f"Bearer {other_token}".encode()), self.headers[1]]

        self.assertEqual((await self.send(app, headers=other_headers))[:2],
                         (403, {"error": "policy_blocked"}))
        self.assertEqual(self.calls, 0)
        status, result, _ = await self.send(app)
        self.assertEqual((status, result["model_revision"]), (200, "synthetic-gateway-v1"))
        other_request = json.loads(self.raw)
        other_request["context"]["conversation_id"] = "other-conversation"
        status, result, _ = await self.send(app, body=json.dumps(other_request).encode(), headers=other_headers)
        self.assertEqual((status, result["model_revision"], self.calls), (200, "other-pinned-revision", 2))

    async def test_cost_reservation_is_atomic_and_spent_after_dispatch_error(self):
        entered = asyncio.Event()
        release = asyncio.Event()

        async def fail_after_dispatch(_prompt):
            self.calls += 1
            entered.set()
            await release.wait()
            raise RuntimeError("SYNTHETIC_PROVIDER_SENTINEL")

        app = self.account_app(self.account(provider=replace(self.provider, generate=fail_after_dispatch)))
        first = asyncio.create_task(self.send(app))
        try:
            await asyncio.wait_for(entered.wait(), 1)
            self.assertEqual(await self.send(app), (429, {"error": "busy"}, 0))
        finally:
            release.set()
        self.assertEqual((await first)[:2], (503, {"error": "provider_unavailable"}))
        self.assertEqual((await self.send(app))[:2], (429, {"error": "quota_exceeded"}))
        self.assertEqual(self.calls, 1)

    async def test_rate_window_counts_invalid_attempts_without_charging_dispatch(self):
        now = 50.0
        account = self.account()
        app = self.account_app(replace(account, limits=replace(account.limits, requests_per_window=2)),
                               monotonic=lambda: now)
        for _ in range(2):
            self.assertEqual((await self.send(app, body=b"broken"))[:2], (400, {"error": "invalid_request"}))
        now = 79.99
        self.assertEqual(await self.send(app), (429, {"error": "rate_limited"}, 0))
        now = 80
        self.assertEqual((await self.send(app))[0], 200)
        self.assertEqual((await self.send(app))[:2], (429, {"error": "quota_exceeded"}))
        self.assertEqual(self.calls, 1)

    def quota_path(self):
        temporary = TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        return Path(temporary.name).resolve() / "quota.sqlite3"

    async def test_durable_quota_bounds_concurrent_workers_and_survives_replacement(self):
        from services.runtime.gateway_quota import SQLiteDispatchQuota

        path = self.quota_path()
        store_id = uuid4()
        initial = SQLiteDispatchQuota.initialize(path, store_id=store_id)
        account = self.account(quota_id=uuid4())
        first = self.account_app(account, quota_store=initial)
        second = self.account_app(account, quota_store=SQLiteDispatchQuota(path, store_id=store_id))
        responses = await asyncio.gather(self.send(first), self.send(second))
        self.assertEqual(sorted(response[0] for response in responses), [200, 429])
        self.assertEqual(next(response[1] for response in responses if response[0] == 429),
                         {"error": "quota_exceeded"})
        self.assertEqual(self.calls, 1)

        rotated = replace(account, bearer_token=secrets.token_urlsafe())
        replacement_app = self.account_app(rotated, quota_store=SQLiteDispatchQuota(path, store_id=store_id))
        new_headers = [(b"authorization", f"Bearer {rotated.bearer_token}".encode()), self.headers[1]]
        self.assertEqual((await self.send(replacement_app))[:2], (401, {"error": "unauthorized"}))
        self.assertEqual((await self.send(replacement_app, headers=new_headers))[:2],
                         (429, {"error": "quota_exceeded"}))
        self.assertEqual(self.calls, 1)

    async def test_rate_window_reset_preserves_dispatch_budget_and_accounts_remain_isolated(self):
        from services.runtime.gateway_quota import SQLiteDispatchQuota

        first = self.account(quota_id=uuid4())
        first = replace(first, limits=replace(first.limits, requests_per_window=1, max_cost_nano_usd=6))
        other_owner = replace(self.authority, owner_id="other-quota-owner")
        second = self.account(quota_id=uuid4(), bearer_token=secrets.token_urlsafe(),
                              owner_id=other_owner.owner_id, authorized_scope=lambda: other_owner)
        now = 50.0
        path = self.quota_path()
        store = SQLiteDispatchQuota.initialize(path, store_id=uuid4())
        app = self.account_app(first, second, quota_store=store, monotonic=lambda: now)
        self.assertEqual((await self.send(app))[0], 200)
        self.assertEqual((await self.send(app))[:2], (429, {"error": "rate_limited"}))
        now = 80.0
        self.assertEqual((await self.send(app))[0], 200)
        now = 110.0
        self.assertEqual((await self.send(app))[:2], (429, {"error": "quota_exceeded"}))
        second_headers = [(b"authorization", f"Bearer {second.bearer_token}".encode()), self.headers[1]]
        self.assertEqual((await self.send(app, headers=second_headers))[0], 200)
        self.assertEqual(self.calls, 3)
        stored = path.read_bytes()
        for private in (first.bearer_token.encode(), first.owner_id.encode(), b"synthetic-conversation-1", b"synthetic-session-1"):
            self.assertNotIn(private, stored)

    async def test_durable_quota_fails_closed_when_database_busy_or_missing(self):
        from services.runtime.gateway_quota import SQLiteDispatchQuota

        path = self.quota_path()
        store = SQLiteDispatchQuota.initialize(path, store_id=uuid4())
        app = self.account_app(self.account(quota_id=uuid4()), quota_store=store)
        with closing(sqlite3.connect(path)) as locker, locker:
            locker.execute("BEGIN IMMEDIATE")
            self.assertEqual((await asyncio.wait_for(self.send(app), 0.5))[:2],
                             (503, {"error": "quota_unavailable"}))
        self.assertEqual(self.calls, 0)
        self.assertEqual((await self.send(app))[0], 200)
        path.rename(path.with_suffix(".saved"))
        self.assertEqual((await self.send(app))[:2], (503, {"error": "quota_unavailable"}))
        self.assertFalse(path.exists())
        self.assertEqual(self.calls, 1)

    async def test_distinct_initialized_quota_database_cannot_reset_dispatched_budget(self):
        from services.runtime.gateway_quota import SQLiteDispatchQuota

        path = self.quota_path()
        account = self.account(quota_id=uuid4())
        store_id = uuid4()
        store = SQLiteDispatchQuota.initialize(path, store_id=store_id)
        app = self.account_app(account, quota_store=store)
        self.assertEqual((await self.send(app))[0], 200)
        original = path.with_suffix(".original")
        path.rename(original)
        SQLiteDispatchQuota.initialize(path, store_id=uuid4())
        self.assertEqual((await self.send(app))[:2], (503, {"error": "quota_unavailable"}))
        replacement = self.account_app(account, quota_store=SQLiteDispatchQuota(path, store_id=store_id))
        self.assertEqual((await self.send(replacement))[:2], (503, {"error": "quota_unavailable"}))
        self.assertEqual(self.calls, 1)
        path.rename(path.with_suffix(".other"))
        original.rename(path)
        self.assertEqual((await self.send(replacement))[:2], (429, {"error": "quota_exceeded"}))
        self.assertEqual(self.calls, 1)

    async def test_quota_shared_by_separate_processes(self):
        from services.runtime.gateway_quota import SQLiteDispatchQuota

        path = self.quota_path()
        store_id = uuid4()
        SQLiteDispatchQuota.initialize(path, store_id=store_id)
        quota_id = uuid4()
        command = """
import asyncio
import sys
from pathlib import Path
from uuid import UUID
from services.runtime.gateway_quota import SQLiteDispatchQuota
store = SQLiteDispatchQuota(Path(sys.argv[1]), store_id=UUID(sys.argv[2]))
print(int(asyncio.run(store.reserve(UUID(sys.argv[3]), 1, 3, 3))))
"""

        async def worker():
            process = await asyncio.create_subprocess_exec(
                sys.executable, "-c", command, str(path), str(store_id), str(quota_id),
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
            )
            output, errors = await asyncio.wait_for(process.communicate(), 5)
            self.assertEqual((process.returncode, errors), (0, b""))
            return output.strip()

        self.assertEqual(sorted(await asyncio.gather(worker(), worker())), [b"0", b"1"])
        self.assertEqual(await worker(), b"0")

    async def test_revoked_authority_is_rechecked_after_quota_wait(self):
        from services.runtime.gateway_quota import SQLiteDispatchQuota

        waiting = asyncio.Event()
        release = asyncio.Event()

        class DelayedQuota(SQLiteDispatchQuota):
            async def reserve(self, *args):
                waiting.set()
                await release.wait()
                return await super().reserve(*args)

        store = DelayedQuota.initialize(self.quota_path(), store_id=uuid4())
        app = self.account_app(self.account(quota_id=uuid4()), quota_store=store)
        response = asyncio.create_task(self.send(app))
        try:
            await asyncio.wait_for(waiting.wait(), 1)
            self.authority = None
        finally:
            release.set()
        self.assertEqual((await response)[:2], (403, {"error": "policy_blocked"}))
        self.assertEqual(self.calls, 0)

    async def test_health_is_content_free_and_does_not_dispatch(self):
        app = self.account_app(self.account())
        self.assertEqual(await self.send(app, path="/healthz", method="GET", headers=[]),
                         (200, {"status": "ok"}, 0))
        self.assertEqual(self.calls, 0)

    async def test_disconnect_does_not_admit_more_work_while_transport_is_still_active(self):
        started = asyncio.Event()
        cancelled = asyncio.Event()
        allow_cleanup = asyncio.Event()
        finished = asyncio.Event()
        disconnect = asyncio.Event()
        generate = self.provider.generate

        async def slow_cleanup(prompt):
            if started.is_set():
                return await generate(prompt)
            started.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                cancelled.set()
                await allow_cleanup.wait()
            finally:
                finished.set()
            return json.dumps(self.output).encode()

        self.provider = replace(self.provider, generate=slow_cleanup)
        app = self.app()
        first = asyncio.create_task(self.send(app, disconnect=disconnect))
        try:
            await asyncio.wait_for(started.wait(), 1)
            disconnect.set()
            await asyncio.wait_for(first, 1)
            await asyncio.wait_for(cancelled.wait(), 1)
            status, result, received = await self.send(app)
            self.assertFalse(finished.is_set())
            self.assertEqual(status, 429)
            self.assertEqual((result, received), ({"error": "busy"}, 0))
        finally:
            allow_cleanup.set()
            await asyncio.wait_for(finished.wait(), 1)
        status, result, _ = await self.send(app)
        self.assertEqual((status, result["status"], self.calls), (200, "ok", 1))
