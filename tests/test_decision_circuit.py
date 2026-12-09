import asyncio
import hashlib
import json
import unittest
from dataclasses import replace
from datetime import datetime, timedelta, timezone
from unittest.mock import AsyncMock

from evaluations.decision_routes import openrouter_jev_choice_route
from evaluations.openrouter_decision import openrouter_decision_port
from evaluations.structured_decision import OPENROUTER_JEV_PIN, execute_structured_decision
from services.runtime.anyjev import AnyJevExperiment
from services.runtime.decision_gateway import DecisionCircuit, DecisionLease, anyjev_choice_route, execute_decision
from services.runtime.harness import Authority, Budget
from starter.guards import ContextBinding


NOW = datetime(2026, 12, 9, tzinfo=timezone.utc)
REQUEST = {"kind": "choice", "question": "Respond or clarify?",
           "options": ["respond", "clarify"], "state": "SYNTHETIC"}
SUCCESS = {"answer": "clarify", "index": 1, "probs": {"respond": 0.1, "clarify": 0.9}}
TIE = {"answer": "clarify", "index": 1, "probs": {"respond": 0.5, "clarify": 0.5}}


class DecisionCircuitTests(unittest.IsolatedAsyncioTestCase):
    def setUp(self):
        self.transport = AsyncMock(return_value=SUCCESS)
        self.route = anyjev_choice_route(AnyJevExperiment("synthetic-tacit-v1", self.transport))
        self.authority = Authority(
            "owner", ContextBinding("contact", "session", 1, 0, False), "opt-in",
            NOW + timedelta(seconds=10), frozenset({"anyjev-experiment"}), False, False,
        )
        self.ticks = 0.0
        self.circuit = self.make_circuit(2)

    def make_circuit(self, failures, pin=None):
        return DecisionCircuit(
            self.route.pin if pin is None else pin, failure_limit=failures,
            cooldown_seconds=10.0, clock=lambda: self.ticks,
        )

    @staticmethod
    def encode(request):
        return json.dumps(request).encode()

    def grant(self, request=REQUEST, *, budget=Budget(), route=None):
        pin = (self.route if route is None else route).pin
        return DecisionLease(
            self.authority, pin, hashlib.sha256(self.encode(request)).hexdigest(),
            budget, synthetic_approved=True, circuit=self.circuit,
        )

    async def run_choice(self, request=REQUEST, *, lease=None, route=None, owner="owner"):
        grant = self.grant(request) if lease is None else lease
        return await execute_decision(
            self.encode(request), owner_id=owner, authorized_lease=lambda: grant,
            route=self.route if route is None else route, clock=lambda: NOW,
        )

    async def test_transport_failures_open_only_after_threshold_and_preserve_unspent_lease(self):
        self.transport.side_effect = [OSError("private synthetic sentinel"), OSError(), SUCCESS, SUCCESS]
        first = await self.run_choice()
        self.assertEqual(first["limitations"], ["provider_unavailable"])
        self.assertEqual((await self.run_choice())["limitations"], ["provider_unavailable"])
        grant = self.grant()
        denied = await self.run_choice(lease=grant)
        self.assertEqual(denied["limitations"], ["decision_circuit_open"])
        self.assertEqual(self.transport.await_count, 2)
        self.ticks = 10
        self.assertEqual((await self.run_choice(lease=grant))["status"], "ok")
        self.assertEqual((await self.run_choice())["status"], "ok")
        self.assertEqual(self.transport.await_count, 4)

    async def test_neutral_results_do_not_open_or_reset_and_success_resets_closed_circuit(self):
        self.transport.side_effect = [OSError(), SUCCESS, OSError(), TIE, OSError()]
        self.assertEqual((await self.run_choice())["limitations"], ["provider_unavailable"])
        self.assertEqual((await self.run_choice())["status"], "ok")
        self.assertEqual((await self.run_choice())["limitations"], ["provider_unavailable"])
        self.assertEqual((await self.run_choice(owner="other"))["status"], "blocked")
        self.assertEqual((await self.run_choice({**REQUEST, "kind": "noul"}))["limitations"], ["unsupported_decision"])
        self.assertEqual((await self.run_choice())["limitations"], ["decision_ambiguous"])
        self.assertEqual((await self.run_choice())["limitations"], ["provider_unavailable"])
        self.assertEqual((await self.run_choice())["limitations"], ["decision_circuit_open"])
        self.assertEqual(self.transport.await_count, 5)

    async def test_half_open_recovery_admits_one_probe_and_failure_restarts_cooldown(self):
        self.circuit = self.make_circuit(1)
        self.transport.side_effect = OSError()
        await self.run_choice()
        self.ticks = 10
        started, finish = asyncio.Event(), asyncio.Event()

        async def failed_probe(_, __):
            started.set()
            await finish.wait()
            raise OSError()

        self.transport.side_effect = failed_probe
        probe = asyncio.create_task(self.run_choice())
        await asyncio.wait_for(started.wait(), timeout=1)
        others = await asyncio.gather(*(self.run_choice() for _ in range(8)))
        self.assertTrue(all(row["limitations"] == ["decision_circuit_open"] for row in others))
        self.assertEqual(self.transport.await_count, 2)
        finish.set()
        self.assertEqual((await probe)["limitations"], ["provider_unavailable"])
        self.ticks = 19
        self.assertEqual((await self.run_choice())["limitations"], ["decision_circuit_open"])
        self.ticks = 20
        self.transport.side_effect = None
        self.assertEqual((await self.run_choice())["status"], "ok")

    async def test_cancelled_probe_keeps_slot_until_transport_cleanup_and_does_not_reopen(self):
        self.circuit = self.make_circuit(1)
        self.transport.side_effect = OSError()
        await self.run_choice()
        self.ticks = 10
        started, cleaning, finish, done = (asyncio.Event() for _ in range(4))

        async def stalled_probe(_, __):
            started.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                cleaning.set()
                await finish.wait()
                done.set()
                raise

        self.transport.side_effect = stalled_probe
        probe = asyncio.create_task(self.run_choice())
        await asyncio.wait_for(started.wait(), timeout=1)
        probe.cancel()
        with self.assertRaises(asyncio.CancelledError):
            await probe
        await asyncio.wait_for(cleaning.wait(), timeout=1)
        self.assertEqual((await self.run_choice())["limitations"], ["decision_circuit_open"])
        finish.set()
        await asyncio.wait_for(done.wait(), timeout=1)
        self.transport.side_effect = None

        async def wait_for_recovery():
            while True:
                result = await self.run_choice()
                if result["limitations"] != ["decision_circuit_open"]:
                    return result
                await asyncio.sleep(0)

        recovered = await asyncio.wait_for(wait_for_recovery(), timeout=1)
        self.assertEqual(recovered["status"], "ok")
        self.assertEqual(self.transport.await_count, 3)

    async def test_request_timeout_trips_circuit_and_late_closed_result_cannot_reset_it(self):
        self.circuit = self.make_circuit(1)
        started, finish = asyncio.Event(), asyncio.Event()

        async def late_success(_, __):
            started.set()
            await finish.wait()
            return SUCCESS

        self.transport.side_effect = late_success
        old = asyncio.create_task(self.run_choice())
        await asyncio.wait_for(started.wait(), timeout=1)

        async def waits(_, __):
            await asyncio.Future()

        self.transport.side_effect = waits
        timed = await self.run_choice(lease=self.grant(budget=Budget(timeout_seconds=0.1)))
        self.assertEqual(timed["limitations"], ["decision_timeout"])
        finish.set()
        self.assertEqual((await old)["status"], "ok")
        self.assertEqual((await self.run_choice())["limitations"], ["decision_circuit_open"])

    async def test_timed_out_probe_cannot_overlap_another_probe_after_cooldown(self):
        self.circuit = self.make_circuit(1)
        self.transport.side_effect = OSError()
        await self.run_choice()
        self.ticks = 10
        started, cleaning, finish = asyncio.Event(), asyncio.Event(), asyncio.Event()

        async def stalled_probe(_, __):
            started.set()
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                cleaning.set()
                await finish.wait()
                raise

        self.transport.side_effect = stalled_probe
        try:
            probe = asyncio.create_task(self.run_choice(lease=self.grant(budget=Budget(timeout_seconds=0.2))))
            await asyncio.wait_for(started.wait(), timeout=1)
            self.assertEqual((await probe)["limitations"], ["decision_timeout"])
            await asyncio.wait_for(cleaning.wait(), timeout=1)
            self.ticks = 20
            self.assertEqual((await self.run_choice())["limitations"], ["decision_circuit_open"])
            self.assertEqual(self.transport.await_count, 2)
        finally:
            finish.set()

    async def test_circuit_for_another_revision_never_admits_or_blocks_the_right_revision(self):
        self.circuit = self.make_circuit(1)
        self.transport.side_effect = OSError()
        await self.run_choice()
        other = anyjev_choice_route(AnyJevExperiment("synthetic-tacit-v2", self.transport))
        self.assertEqual((await self.run_choice(route=other, lease=self.grant(route=other)))["status"], "blocked")
        self.assertEqual(self.transport.await_count, 1)
        self.circuit = self.make_circuit(1, other.pin)
        self.transport.side_effect = None
        self.assertEqual((await self.run_choice(route=other, lease=self.grant(route=other)))["status"], "ok")

    async def test_structured_gateway_uses_same_trusted_lease_circuit(self):
        raw = self.encode({"kind": "noul", "question": "Is the time explicit?", "state": "SYNTHETIC"})
        authority = replace(self.authority, allowed_providers=frozenset({"openrouter-jev"}), allow_cloud=True)
        self.circuit = self.make_circuit(1, OPENROUTER_JEV_PIN)
        self.transport.side_effect = OSError()

        async def run():
            lease = DecisionLease(
                authority, OPENROUTER_JEV_PIN, hashlib.sha256(raw).hexdigest(),
                synthetic_approved=True, circuit=self.circuit,
            )
            return await execute_structured_decision(
                raw, owner_id="owner", authorized_lease=lambda: lease, transport=self.transport, clock=lambda: NOW,
            )

        self.assertEqual((await run())["limitations"], ["provider_unavailable"])
        self.assertEqual((await run())["limitations"], ["decision_circuit_open"])
        self.transport.assert_awaited_once()

    async def test_legacy_openrouter_choice_refuses_unobservable_circuit_but_ordinary_call_still_works(self):
        transport = AsyncMock(return_value=self.encode({
            "model": "typesafe/jev-1.14-20261014", "provider": "TypeSafe",
            "answers": {"assessment": {"type": "choice", "choice": "option_02",
                                       "probabilities": {"option_01": 0.1, "option_02": 0.9}}},
            "usage": {"input_tokens": 475, "output_tokens": 74, "cost": 0.00001995, "is_byok": False},
        }))
        route = openrouter_jev_choice_route(openrouter_decision_port(transport, authorize=lambda: True))
        self.authority = replace(self.authority, allowed_providers=frozenset({"openrouter-jev"}), allow_cloud=True)
        self.circuit = self.make_circuit(1, route.pin)
        lease = self.grant(route=route)
        denied = await self.run_choice(route=route, lease=lease)
        self.assertEqual((denied["status"], denied["limitations"]), ("blocked", ["decision_circuit_unsupported"]))
        transport.assert_not_awaited()
        result = await self.run_choice(route=route, lease=replace(lease, circuit=None))
        self.assertEqual((result["status"], result["answer"]), ("ok", "clarify"))
        transport.assert_awaited_once()

    async def test_anyjev_public_timeout_does_not_wait_for_noncooperative_cleanup_without_circuit(self):
        cleaning, release, stopped = (asyncio.Event() for _ in range(3))

        async def stalls(_, __):
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                cleaning.set()
                await release.wait()
            finally:
                stopped.set()

        route = anyjev_choice_route(AnyJevExperiment("synthetic-tacit-v1", stalls, Budget(timeout_seconds=0.01)))
        lease = replace(self.grant(route=route), circuit=None)
        pending = asyncio.create_task(self.run_choice(route=route, lease=lease))
        try:
            await asyncio.wait_for(cleaning.wait(), timeout=1)
            done, _ = await asyncio.wait({pending}, timeout=0.2)
            self.assertIn(pending, done, "The adapter timeout must publish while transport cleanup is held")
            self.assertEqual(pending.result()["limitations"], ["provider_unavailable"])
            self.assertFalse(stopped.is_set())
        finally:
            release.set()
            await asyncio.wait_for(stopped.wait(), timeout=1)
            await pending

    async def test_anyjev_probe_publishes_adapter_timeout_before_releasing_probe_slot(self):
        self.circuit = self.make_circuit(1)
        self.transport.side_effect = OSError()
        await self.run_choice()
        self.ticks = 10
        cleaning, release, stopped = (asyncio.Event() for _ in range(3))

        async def stalls(_, __):
            try:
                await asyncio.Future()
            except asyncio.CancelledError:
                cleaning.set()
                await release.wait()
            finally:
                stopped.set()

        route = anyjev_choice_route(AnyJevExperiment("synthetic-tacit-v1", stalls, Budget(timeout_seconds=0.01)))
        pending = asyncio.create_task(self.run_choice(route=route, lease=self.grant(route=route)))
        try:
            await asyncio.wait_for(cleaning.wait(), timeout=1)
            done, _ = await asyncio.wait({pending}, timeout=0.2)
            self.assertIn(pending, done)
            self.assertEqual(pending.result()["limitations"], ["provider_unavailable"])
            self.ticks = 20
            self.assertEqual((await self.run_choice())["limitations"], ["decision_circuit_open"])
            self.assertEqual(self.transport.await_count, 1)
            self.assertFalse(stopped.is_set())
        finally:
            release.set()
            await asyncio.wait_for(stopped.wait(), timeout=1)
            await pending
