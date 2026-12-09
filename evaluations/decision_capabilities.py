"""Pinned decision capability discovery and synthetic contract evaluation."""

from __future__ import annotations

import asyncio
import json
from collections.abc import Awaitable, Callable, Sequence
from dataclasses import dataclass
from datetime import datetime, timedelta, timezone
from decimal import Decimal
from hashlib import sha256
from time import perf_counter
from typing import Any

from evaluations.decision_routes import openrouter_jev_choice_route
from evaluations.openrouter_decision import openrouter_decision_port
from evaluations.structured_decision import OPENROUTER_JEV_CAPABILITIES, execute_structured_decision
from evaluations.typesafe_decision import (
    execute_typesafe_choice, execute_typesafe_structured, typesafe_choice_capabilities,
    typesafe_structured_capabilities,
)
from services.runtime.anyjev import AnyJevExperiment
from services.runtime.decision_gateway import (
    DecisionAccountBudget, DecisionCapabilities, DecisionLease, DecisionOperation, DecisionPin,
    DecisionSpendGrant, anyjev_choice_route, execute_decision,
)
from services.runtime.harness import Authority
from starter.guards import ContextBinding


ANYJEV_FIXTURE_REVISION = "synthetic-tacit-v1"
TYPESAFE_FIXTURE_REVISION = "jev-1.14.0"
SYNTHETIC_STATE = "Synthetic conversation"
OWNER_ID = "owner"
MAXIMUM_USD = Decimal("0.006")
_SYNTHETIC_TIME = datetime(2026, 12, 9, tzinfo=timezone.utc)

Execution = Callable[[bytes, Callable[[], DecisionLease | None]], Awaitable[dict[str, Any]]]
Transport = Callable[[str, Any], Awaitable[Any]]


def _clock() -> datetime:
    return _SYNTHETIC_TIME


class ContractTransport:
    def __init__(self) -> None:
        self.calls: list[tuple[str, Any]] = []

    async def __call__(self, path: str, payload: Any) -> Any:
        self.calls.append((path, payload))
        raise RuntimeError("synthetic decision transport is disabled")


@dataclass(frozen=True)
class DecisionBinding:
    name: str
    capabilities: DecisionCapabilities
    execute: Execution

    def __post_init__(self) -> None:
        if (
            not isinstance(self.name, str) or not self.name.strip()
            or not isinstance(self.capabilities, DecisionCapabilities)
            or not callable(self.execute)
        ):
            raise ValueError("decision binding requires a name, capabilities and executor")


def build_bindings(
    transport: Transport,
    *,
    anyjev_revision: str = ANYJEV_FIXTURE_REVISION,
    typesafe_revision: str = TYPESAFE_FIXTURE_REVISION,
) -> tuple[DecisionBinding, ...]:
    anyjev = anyjev_choice_route(AnyJevExperiment(anyjev_revision, transport))
    legacy = openrouter_jev_choice_route(openrouter_decision_port(transport, authorize=lambda: True))
    return (
        DecisionBinding(
            "anyjev-tacit", anyjev.capabilities,
            lambda raw, lease, route=anyjev: execute_decision(
                raw, owner_id=OWNER_ID, authorized_lease=lease, route=route, clock=_clock,
            ),
        ),
        DecisionBinding(
            "openrouter-choice", legacy.capabilities,
            lambda raw, lease, route=legacy: execute_decision(
                raw, owner_id=OWNER_ID, authorized_lease=lease, route=route, clock=_clock,
            ),
        ),
        DecisionBinding(
            "openrouter-jev", OPENROUTER_JEV_CAPABILITIES,
            lambda raw, lease: execute_structured_decision(
                raw, owner_id=OWNER_ID, authorized_lease=lease, transport=transport, clock=_clock,
            ),
        ),
        DecisionBinding(
            "typesafe-choice", typesafe_choice_capabilities(typesafe_revision),
            lambda raw, lease: execute_typesafe_choice(
                raw, owner_id=OWNER_ID, authorized_lease=lease, model_revision=typesafe_revision,
                transport=transport, clock=_clock,
            ),
        ),
        DecisionBinding(
            "typesafe-numeric", typesafe_structured_capabilities(typesafe_revision),
            lambda raw, lease: execute_typesafe_structured(
                raw, owner_id=OWNER_ID, authorized_lease=lease, model_revision=typesafe_revision,
                transport=transport, clock=_clock,
            ),
        ),
    )


def capability_matrix(bindings: Sequence[DecisionBinding]) -> list[dict[str, Any]]:
    return [
        {
            "binding": binding.name,
            "provider": binding.capabilities.pin.provider_id,
            "model_revision": binding.capabilities.pin.model_revision,
            "endpoint": binding.capabilities.pin.endpoint,
            "cloud": binding.capabilities.pin.is_cloud,
            "circuit": binding.capabilities.supports_circuit,
            "operations": {
                operation.value: operation in binding.capabilities.operations
                for operation in DecisionOperation
            },
        }
        for binding in bindings
    ]


def _request(operation: DecisionOperation) -> dict[str, Any]:
    choice = {
        "kind": "choice", "question": "Which reply fits?",
        "options": ["Reply", "Clarify", "Ask again"], "state": SYNTHETIC_STATE,
    }
    if operation == DecisionOperation.CHOICE:
        return choice
    if operation == DecisionOperation.YES_NO:
        return {**choice, "kind": "yes_no"}
    if operation == DecisionOperation.SCORE:
        return {
            "kind": "score", "question": "Is the context complete?",
            "levels": ["Missing", "Partial", "Grounded"], "state": SYNTHETIC_STATE,
        }
    if operation == DecisionOperation.NOUL:
        return {"kind": "noul", "question": "Is the time explicit?", "state": SYNTHETIC_STATE}
    if operation == DecisionOperation.BATCH:
        return {
            "kind": "batch", "state": SYNTHETIC_STATE,
            "questions": {
                "choice": {
                    "kind": "choice", "question": "Which reply fits?",
                    "options": ["Reply", "Clarify"],
                },
                "score": {
                    "kind": "score", "question": "Is the context complete?",
                    "levels": ["Missing", "Grounded"],
                },
                "noul": {"kind": "noul", "question": "Is the time explicit?"},
            },
        }
    return {"kind": "structured_evaluation", "question": "Review the context", "state": SYNTHETIC_STATE}


def _encode(operation: DecisionOperation) -> bytes:
    return json.dumps(
        _request(operation), ensure_ascii=False, allow_nan=False, separators=(",", ":"),
    ).encode("utf-8")


def _lease(pin: DecisionPin, raw: bytes, account: DecisionAccountBudget) -> DecisionLease:
    authority = Authority(
        OWNER_ID, ContextBinding("chat", "session", 1, 1, False), "synthetic",
        _SYNTHETIC_TIME + timedelta(seconds=30), frozenset({pin.provider_id}), True, False,
    )
    digest = sha256(raw).hexdigest()
    return DecisionLease(
        authority, pin, digest, synthetic_approved=True,
        spend=DecisionSpendGrant(account, pin, digest, MAXIMUM_USD),
    )


async def _probe(
    binding: DecisionBinding, operation: DecisionOperation, transport: ContractTransport,
) -> dict[str, Any]:
    raw = _encode(operation)
    lease = _lease(binding.capabilities.pin, raw, DecisionAccountBudget(OWNER_ID, MAXIMUM_USD))
    before = len(transport.calls)
    started = perf_counter()
    outcome = await binding.execute(raw, lambda: lease)
    elapsed_ms = (perf_counter() - started) * 1_000
    calls = len(transport.calls) - before
    return {
        "binding": binding.name,
        "operation": operation.value,
        "advertised": operation in binding.capabilities.operations,
        "dispatched": calls > 0,
        "transport_calls": calls,
        "status": outcome["status"],
        "limitations": list(outcome["limitations"]),
        "elapsed_ms": round(elapsed_ms, 3),
        "policy": _policy(binding.name, transport.calls[before][1]) if calls else None,
    }


def _policy(binding: str, payload: Any) -> dict[str, Any] | None:
    try:
        wire = payload if isinstance(payload, dict) else json.loads(payload)
    except (TypeError, ValueError):
        return None
    provider = wire.get("provider") if isinstance(wire, dict) else None
    if not isinstance(provider, dict):
        return None
    return {
        "binding": binding,
        "allow_fallbacks": provider.get("allow_fallbacks"),
        "data_collection": provider.get("data_collection"),
        "zdr": provider.get("zdr"),
    }


async def _budget_check(binding: DecisionBinding, transport: ContractTransport) -> dict[str, Any]:
    unsupported = next(
        (operation for operation in DecisionOperation if operation not in binding.capabilities.operations), None,
    )
    supported = next(
        (operation for operation in DecisionOperation if operation in binding.capabilities.operations), None,
    )
    if unsupported is None or supported is None:
        raise ValueError(f"binding {binding.name} cannot exercise both capability states")
    account = DecisionAccountBudget(OWNER_ID, MAXIMUM_USD)
    raw = _encode(unsupported)
    lease = _lease(binding.capabilities.pin, raw, account)
    before = len(transport.calls)
    await binding.execute(raw, lambda: lease)
    unsupported_calls = len(transport.calls) - before
    raw = _encode(supported)
    lease = _lease(binding.capabilities.pin, raw, account)
    before = len(transport.calls)
    outcome = await binding.execute(raw, lambda: lease)
    supported_calls = len(transport.calls) - before
    return {
        "binding": binding.name,
        "unsupported": unsupported.value,
        "supported": supported.value,
        "unsupported_transport_calls": unsupported_calls,
        "supported_transport_calls": supported_calls,
        "preserved": (
            unsupported_calls == 0 and supported_calls == 1
            and outcome["limitations"] == ["provider_unavailable"]
        ),
    }


async def evaluate_bindings(bindings: Sequence[DecisionBinding], transport: ContractTransport) -> dict[str, Any]:
    bindings = tuple(bindings)
    names = [binding.name for binding in bindings]
    if not bindings or any(not isinstance(binding, DecisionBinding) for binding in bindings):
        raise ValueError("decision bindings are required")
    if len(set(names)) != len(names):
        raise ValueError("duplicate binding name")

    probes = [
        await _probe(binding, operation, transport)
        for binding in bindings
        for operation in DecisionOperation
    ]
    budget_checks = [await _budget_check(binding, transport) for binding in bindings]
    wire_policies = []
    seen_policies = set()
    for probe in probes:
        policy = probe["policy"]
        if policy is not None and policy["binding"] not in seen_policies:
            seen_policies.add(policy["binding"])
            wire_policies.append(policy)
    mismatches = [
        {"binding": probe["binding"], "operation": probe["operation"]}
        for probe in probes if probe["advertised"] != probe["dispatched"]
    ]
    return {
        "origin": "synthetic_contract_evaluation",
        "release_evidence": False,
        "live_calls": 0,
        "matrix": capability_matrix(bindings),
        "wire_policies": wire_policies,
        "probes": probes,
        "budget_checks": budget_checks,
        "summary": {
            "bindings": len(bindings),
            "operations": len(DecisionOperation),
            "probes": len(probes),
            "advertised": sum(probe["advertised"] for probe in probes),
            "dispatched": sum(probe["dispatched"] for probe in probes),
            "unsupported_without_dispatch": sum(
                not probe["advertised"] and not probe["dispatched"] for probe in probes
            ),
            "max_transport_calls": max((probe["transport_calls"] for probe in probes), default=0),
            "live_calls": 0,
            "mismatches": mismatches,
        },
    }


def main(argv: list[str] | None = None) -> int:
    if argv:
        raise ValueError("decision capability evaluation takes no arguments")
    transport = ContractTransport()
    report = asyncio.run(evaluate_bindings(build_bindings(transport), transport))
    print(json.dumps(report, indent=2, sort_keys=True, allow_nan=False))
    return 0 if not report["summary"]["mismatches"] else 1


if __name__ == "__main__":
    raise SystemExit(main())
