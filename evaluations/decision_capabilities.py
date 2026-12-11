"""Pinned decision capability discovery and synthetic contract evaluation."""

from __future__ import annotations

import asyncio
import json
from collections.abc import Awaitable, Callable, Sequence
from dataclasses import dataclass, replace
from datetime import datetime, timedelta, timezone
from decimal import Decimal
from hashlib import sha256
from time import perf_counter
from typing import Any

from evaluations.decision_routes import openrouter_jev_choice_route
from evaluations.openrouter_decision import _ENDPOINT, _PROVIDER_ID, openrouter_decision_port
from evaluations.structured_decision import OPENROUTER_JEV_CAPABILITIES, execute_structured_decision
from evaluations.typesafe_decision import (
    execute_typesafe_choice, execute_typesafe_structured, typesafe_choice_capabilities,
    typesafe_structured_capabilities,
)
from services.runtime.anyjev import AnyJevExperiment
from services.runtime.anyjev_decider import ANYJEV_DECIDER_CAPABILITIES, execute_anyjev_decider_batch
from services.runtime.decision_evaluation import execute_local_evaluation, local_evaluation_capabilities
from services.runtime.decision_gateway import (
    DecisionAccountBudget, DecisionCapabilities, DecisionLease, DecisionOperation, DecisionPin,
    DecisionSpendGrant, anyjev_choice_route, execute_decision,
)
from services.runtime.harness import Authority
from starter.guards import ContextBinding


ANYJEV_FIXTURE_REVISION = "synthetic-tacit-v1"
TYPESAFE_FIXTURE_REVISION = "jev-1.14.0"
LOCAL_EVALUATION_FIXTURE_PIN = DecisionPin("local-structured-model", "synthetic-grounding-v1", "local:grounding")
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


class _DeciderQuestions:
    @staticmethod
    def choice(text: str, options: list[str], *, name: str) -> dict[str, Any]:
        return {"kind": "choice", "name": name, "question": text, "options": options}

    @staticmethod
    def score(text: str, *, levels: list[str], name: str) -> dict[str, Any]:
        return {"kind": "score", "name": name, "question": text, "levels": levels}

    @staticmethod
    def noul(text: str, *, name: str) -> dict[str, Any]:
        return {"kind": "noul", "name": name, "question": text}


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
    questions = _DeciderQuestions()

    async def decide(state: str, typed_questions: list[object], *, level: str, require: str) -> Any:
        return await transport(ANYJEV_DECIDER_CAPABILITIES.pin.endpoint, {
            "state": state, "questions": typed_questions, "level": level, "require": require,
        })

    async def evaluate(pin: DecisionPin, claim: str, evidence: tuple[tuple[str, str], ...]) -> tuple[str, bytes]:
        return await transport(pin.endpoint, {"claim": claim, "evidence": evidence})

    return (
        DecisionBinding(
            "anyjev-tacit", anyjev.capabilities,
            lambda raw, lease, route=anyjev: execute_decision(
                raw, owner_id=OWNER_ID, authorized_lease=lease, route=route, clock=_clock,
            ),
        ),
        DecisionBinding(
            "anyjev-decider", ANYJEV_DECIDER_CAPABILITIES,
            lambda raw, lease: execute_anyjev_decider_batch(
                raw, owner_id=OWNER_ID, authorized_lease=lease, question_factory=questions, decide=decide, clock=_clock,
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
        DecisionBinding(
            "local-structured-evaluation", local_evaluation_capabilities(LOCAL_EVALUATION_FIXTURE_PIN),
            lambda raw, lease: execute_local_evaluation(
                raw, owner_id=OWNER_ID, authorized_lease=lease, pin=LOCAL_EVALUATION_FIXTURE_PIN,
                transport=evaluate, clock=_clock,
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
    return {
        "kind": "structured_evaluation", "claim": "The time is explicit.",
        "evidence": [{"id": "line-1", "text": "See you at eight."}],
    }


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


def _matches_pin(outcome: dict[str, Any], pin: DecisionPin) -> bool:
    return outcome.get("provider") == pin.provider_id and outcome.get("model_revision") == pin.model_revision


async def _probe(
    binding: DecisionBinding, operation: DecisionOperation, transport: ContractTransport,
    account: DecisionAccountBudget | None = None,
) -> dict[str, Any]:
    raw = _encode(operation)
    pin = binding.capabilities.pin
    lease = _lease(pin, raw, account or DecisionAccountBudget(OWNER_ID, MAXIMUM_USD))
    before = len(transport.calls)
    started = perf_counter()
    outcome = await binding.execute(raw, lambda: lease)
    elapsed_ms = (perf_counter() - started) * 1_000
    requests = transport.calls[before:]
    calls = len(requests)
    advertised = operation in binding.capabilities.operations
    expected_limitation = "provider_unavailable" if advertised else "unsupported_decision"
    status, limitations = outcome.get("status"), outcome.get("limitations")
    policy = None
    failures = []
    if calls != int(advertised):
        failures.append("transport_calls")
    if status != "abstain" or limitations != [expected_limitation]:
        failures.append("outcome")
    if not _matches_pin(outcome, pin):
        failures.append("result_pin")
    endpoint = pin.endpoint.removesuffix(f":{_ENDPOINT}") if pin.provider_id == _PROVIDER_ID else pin.endpoint
    if any(path != endpoint for path, _ in requests):
        failures.append("transport_endpoint")
    if calls and pin.provider_id == _PROVIDER_ID:
        policy = _policy(binding.name, operation, requests[0][1])
        if (
            policy is None or policy["allow_fallbacks"] is not False
            or policy["data_collection"] != "deny" or policy["zdr"] is not True
            or policy["only"] != [_ENDPOINT] or policy["order"] != [_ENDPOINT]
        ):
            failures.append("wire_policy")
    return {
        "binding": binding.name,
        "operation": operation.value,
        "advertised": advertised,
        "dispatched": calls > 0,
        "transport_calls": calls,
        "status": status,
        "limitations": limitations,
        "elapsed_ms": round(elapsed_ms, 3),
        "policy": policy,
        "failures": failures,
    }


def _policy(binding: str, operation: DecisionOperation, payload: Any) -> dict[str, Any] | None:
    try:
        wire = payload if isinstance(payload, dict) else json.loads(payload)
    except (TypeError, ValueError):
        return None
    provider = wire.get("provider") if isinstance(wire, dict) else None
    if not isinstance(provider, dict):
        return None
    return {
        "binding": binding,
        "operation": operation.value,
        "allow_fallbacks": provider.get("allow_fallbacks"),
        "data_collection": provider.get("data_collection"),
        "zdr": provider.get("zdr"),
        "only": provider.get("only"),
        "order": provider.get("order"),
    }


async def _blocked_probe(
    binding: DecisionBinding, raw: bytes, lease: DecisionLease, transport: ContractTransport, reason: str,
) -> tuple[int, bool]:
    before = len(transport.calls)
    outcome = await binding.execute(raw, lambda: lease)
    calls = len(transport.calls) - before
    return calls, (calls == 0 and outcome.get("status") == "blocked" and outcome.get("limitations") == [reason]
                   and _matches_pin(outcome, binding.capabilities.pin))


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
    raw = _encode(supported)
    pin = binding.capabilities.pin
    wrong_pin = replace(pin, model_revision=f"{pin.model_revision}-mismatch")
    wrong_calls, wrong_denied = await _blocked_probe(
        binding, raw, _lease(wrong_pin, raw, account), transport, "decision_scope_denied",
    )
    unsupported_probe = await _probe(binding, unsupported, transport, account)
    supported_probe = await _probe(binding, supported, transport, account)
    exhausted_calls, exhausted_denied = await _blocked_probe(
        binding, raw, _lease(pin, raw, account), transport, "decision_cost_budget_exhausted",
    )
    failures = []
    if not wrong_denied:
        failures.append("wrong_pin")
    if unsupported_probe["failures"] or supported_probe["failures"]:
        failures.append("budget")
    if not exhausted_denied:
        failures.append("budget_exhaustion")
    return {
        "binding": binding.name,
        "unsupported": unsupported.value,
        "supported": supported.value,
        "unsupported_transport_calls": unsupported_probe["transport_calls"],
        "supported_transport_calls": supported_probe["transport_calls"],
        "wrong_pin_transport_calls": wrong_calls,
        "exhausted_transport_calls": exhausted_calls,
        "preserved": not failures,
        "failures": failures,
    }


async def evaluate_bindings(bindings: Sequence[DecisionBinding], transport: ContractTransport) -> dict[str, Any]:
    bindings = tuple(bindings)
    if not bindings or any(not isinstance(binding, DecisionBinding) for binding in bindings):
        raise ValueError("decision bindings are required")
    names = [binding.name for binding in bindings]
    if len(set(names)) != len(names):
        raise ValueError("duplicate binding name")

    probes = [
        await _probe(binding, operation, transport)
        for binding in bindings
        for operation in DecisionOperation
    ]
    budget_checks = [await _budget_check(binding, transport) for binding in bindings]
    mismatches = [
        {"binding": probe["binding"], "operation": probe["operation"], "failures": probe["failures"]}
        for probe in probes if probe["failures"]
    ]
    mismatches.extend(
        {"binding": check["binding"], "operation": check["supported"], "failures": check["failures"]}
        for check in budget_checks if check["failures"]
    )
    return {
        "origin": "synthetic_contract_evaluation",
        "release_evidence": False,
        "live_calls": 0,
        "matrix": capability_matrix(bindings),
        "wire_policies": [probe["policy"] for probe in probes if probe["policy"] is not None],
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
