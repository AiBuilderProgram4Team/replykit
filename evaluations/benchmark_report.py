import argparse
import hashlib
import json
from collections import Counter
from collections.abc import Mapping, Sequence
from dataclasses import asdict
from decimal import Decimal, DecimalException
from pathlib import Path

from evaluations.benchmark_calibration import calibration_report, prepare_calibration
from evaluations.benchmark_metrics import OperationObservation, _number, operation_summary
from evaluations.benchmark_protocol import BenchmarkError, FrozenBenchmark, _object, load_frozen_benchmark
from evaluations.benchmark_review import _MAX_BYTES, _read_private, prepare_review, review_summary
from evaluations.benchmark_study import StudyCapture, StudyOperation
from evaluations.confirmation_size import PRIMARY_COMPARISONS, primary_sign_diagnostic
from services.runtime.harness import SUPPORTED_TASKS


_KINDS = ("generation", "decision")
_VARIANTS = ("A", "B", "C", "D")
_REVERSED = "decision-reversed"
_STOP_REASONS = (None, "usage_unconfirmed", "dispatch_budget_unavailable", "pricing_above_estimate")
_STATUS = ("ok", "abstain", "unsupported", "blocked", "error")
_OPERATION_KEYS = frozenset(StudyOperation.__dataclass_fields__)


def _sha(raw: bytes) -> str:
    return hashlib.sha256(raw).hexdigest()


def _document(raw: bytes) -> dict:
    if not raw or len(raw) > _MAX_BYTES:
        raise BenchmarkError("report artifact exceeds bounds")
    return _object(raw)


def rehearsal_operations(capture: StudyCapture) -> bytes:
    responses, decisions = _document(capture.responses), _document(capture.calibration)
    if any(item.get("origin") != "synthetic_rehearsal" for item in (responses, decisions)):
        raise BenchmarkError("rehearsal operations require fixture evidence")
    return json.dumps({
        "plan_digest": responses["run_config_digest"], "response_artifact_digest": _sha(capture.responses),
        "decision_artifact_digest": _sha(capture.calibration), "attempts": {}, "receipts": [],
        "confirmed_total_usd": "0", "stop_reason": None, "release_evidence": False,
        "operations": [asdict(row) for row in capture.operations],
    }, allow_nan=False).encode("utf-8")


def _amount(value: object) -> Decimal:
    if not isinstance(value, str) or len(value) > 128:
        raise BenchmarkError("invalid study charge")
    try:
        charge = Decimal(value)
        if not charge.is_finite() or charge < 0:
            raise BenchmarkError("invalid study charge")
        return charge
    except DecimalException:
        raise BenchmarkError("invalid study charge") from None


def _consume_billing_port(entry: dict, remaining: dict[tuple[str, str, str], str]) -> tuple[str, str, str]:
    case_id, stage, kind = (entry[key] for key in ("case_id", "stage", "kind"))
    if not all(isinstance(value, str) for value in (case_id, stage, kind)):
        raise BenchmarkError("invalid provider billing scope")
    task = remaining.pop((case_id, stage, kind), None)
    if task is None:
        raise BenchmarkError("provider billing does not match a unique invoked port")
    return stage, task, kind


def _billing(
    document: dict, origin: str, calls: Counter, port_tasks: Mapping[tuple[str, str, str], str],
    successful_ports: set[tuple[str, str, str]],
) -> dict:
    attempts, receipts, stop = (document[key] for key in ("attempts", "receipts", "stop_reason"))
    if (not isinstance(attempts, dict) or set(attempts) - set(_KINDS)
            or any(type(count) is not int or not 0 <= count <= calls[kind] for kind, count in attempts.items())
            or not isinstance(receipts, list) or stop not in _STOP_REASONS):
        raise BenchmarkError("invalid study billing ledger")
    if origin == "synthetic_rehearsal" and (attempts or receipts or stop is not None):
        raise BenchmarkError("fixture evidence cannot contain provider attempts or receipts")

    found: Counter = Counter()
    input_tokens: Counter = Counter()
    output_tokens: Counter = Counter()
    charges = dict.fromkeys(_KINDS, Decimal(0))
    total = Decimal(0)
    scoped = "unconfirmed_attempt" in document
    scope_keys = {"case_id", "stage", "kind"}
    receipt_keys = {"kind", "served_model", "input_tokens", "output_tokens", "cost_usd"}
    if scoped:
        receipt_keys.update(scope_keys)
    remaining = dict(port_tasks)
    stage_receipts: Counter[tuple[str, str, str]] = Counter()
    stage_charges: dict[tuple[str, str, str], Decimal] = {}
    for receipt in receipts:
        if (not isinstance(receipt, dict) or receipt.keys() != receipt_keys
                or receipt["kind"] not in _KINDS or not isinstance(receipt["served_model"], str)
                or not receipt["served_model"].strip()
                or any(type(receipt[key]) is not int or receipt[key] < 0 for key in ("input_tokens", "output_tokens"))):
            raise BenchmarkError("invalid provider receipt")
        kind = receipt["kind"]
        charge = _amount(receipt["cost_usd"])
        try:
            charges[kind] += charge
            total += charge
            if scoped:
                group = _consume_billing_port(receipt, remaining)
                stage_receipts[group] += 1
                stage_charges[group] = stage_charges.get(group, Decimal(0)) + charge
        except DecimalException:
            raise BenchmarkError("provider receipt total exceeds bounds") from None
        found[kind] += 1
        input_tokens[kind] += receipt["input_tokens"]
        output_tokens[kind] += receipt["output_tokens"]

    if scoped and origin == "measured" and not successful_ports.isdisjoint(remaining):
        raise BenchmarkError("reported provider result lacks a confirmed billing receipt")

    missing = {kind: attempts.get(kind, 0) - found[kind] for kind in _KINDS}
    confirmed = document["confirmed_total_usd"]
    unconfirmed = stop == "usage_unconfirmed"
    total_matches = confirmed is None if unconfirmed else _amount(confirmed) == total
    if any(count < 0 for count in missing.values()) or sum(missing.values()) != int(unconfirmed) or not total_matches:
        raise BenchmarkError("provider receipts do not reconcile with study attempts")

    pending = document.get("unconfirmed_attempt")
    pending_group = None
    if scoped and unconfirmed:
        if (not isinstance(pending, dict) or pending.keys() != scope_keys
                or pending["kind"] not in _KINDS or missing[pending["kind"]] != 1):
            raise BenchmarkError("unconfirmed billing scope disagrees with provider attempts")
        pending_group = _consume_billing_port(pending, remaining)
        stage_receipts.setdefault(pending_group, 0)
    elif pending is not None:
        raise BenchmarkError("unexpected unconfirmed billing scope")

    by_stage_and_task = None
    if scoped and origin == "measured":
        by_stage_and_task = []
        for group, receipt_count in sorted(stage_receipts.items()):
            stage, task, kind = group
            unknown = group == pending_group
            cost = str(stage_charges.get(group, Decimal(0)))
            by_stage_and_task.append({
                "stage": stage, "task": task, "kind": kind, "attempts": receipt_count + unknown,
                "receipts": receipt_count, "unconfirmed_attempts": int(unknown),
                "known_cost_usd": cost, "confirmed_cost_usd": None if unknown else cost,
            })
    return {
        "confirmed_total_usd": None if unconfirmed else str(total), "known_total_usd": str(total),
        "stop_reason": stop,
        "by_kind": {kind: {"attempts": attempts.get(kind, 0), "receipts": found[kind],
                           "unconfirmed_attempts": missing[kind], "known_cost_usd": str(charges[kind]),
                           "known_input_tokens": input_tokens[kind], "known_output_tokens": output_tokens[kind]}
                    for kind in _KINDS},
        "by_stage_and_task": by_stage_and_task,
    }


def _observed_operations(document, cases, responses, decisions, origin):
    rows = document["operations"]
    if not isinstance(rows, list):
        raise BenchmarkError("operations must record every planned slot")
    expected = {(item["case_id"], item["variant"]): item["result"] for item in responses}
    decision_results = {
        (item["case_id"], "C" if item["rotation"] == 0 else _REVERSED): item["result"] for item in decisions
    }
    expected.update((slot, result) for slot, result in decision_results.items() if slot[1] == _REVERSED)

    scoped_measurement = origin == "measured" and "unconfirmed_attempt" in document
    seen = set()
    port_tasks: dict[tuple[str, str, str], str] = {}
    successful_ports = {(case_id, stage, "decision") for (case_id, stage), result in decision_results.items()
                        if result is not None}
    statuses: Counter = Counter()
    observations = []
    for row in rows:
        if not isinstance(row, dict) or row.keys() != _OPERATION_KEYS:
            raise BenchmarkError("invalid study operation")
        case_id, stage, status = (row[key] for key in ("case_id", "stage", "status"))
        if not isinstance(case_id, str) or not isinstance(stage, str) or status not in _STATUS:
            raise BenchmarkError("invalid study operation identity")
        slot = (case_id, stage)
        if slot not in expected or slot in seen:
            raise BenchmarkError("operation does not match a unique planned slot")
        seen.add(slot)
        result, elapsed = expected[slot], row["elapsed_ms"]
        generation, decision = row["generation_calls"], row["decision_calls"]
        task = cases[case_id].task
        available = result is not None
        if (any(type(count) is not int or count not in (0, 1) for count in (generation, decision))
                or generation and (stage == _REVERSED or task not in SUPPORTED_TASKS)
                or decision and (stage not in ("C", _REVERSED) or task not in SUPPORTED_TASKS)
                or status == "ok" and stage in _VARIANTS and not generation
                or decision_results.get(slot) is not None and not decision
                or (elapsed is not None and (not _number(elapsed) or elapsed < 0))
                or (row["limitation"] is not None and not isinstance(row["limitation"], str))
                or (status != result["status"] if available else status == "ok")):
            raise BenchmarkError("study operation disagrees with its response or decision")
        if generation:
            port_tasks[case_id, stage, "generation"] = task
            if available:
                successful_ports.add((case_id, stage, "generation"))
        elif (scoped_measurement and available and stage in _VARIANTS
              and (stage != "D" or status != "abstain" or decision_results.get((case_id, "C")) is None)):
            raise BenchmarkError("result without generation must be a D abstention from an available C decision")
        if decision:
            port_tasks[case_id, stage, "decision"] = task
        statuses[status] += 1
        if available or generation or decision:
            observations.append(OperationObservation(
                provider="study_pipeline", role=stage, route=task, device="local_cli",
                network="fixture_offline" if origin == "synthetic_rehearsal" else "unrecorded",
                warmth="uncontrolled", origin=origin, succeeded=available, latency_ms=elapsed, cost_usd=None,
            ))
    if seen != set(expected):
        raise BenchmarkError("study operations omitted planned slots")
    return port_tasks, successful_ports, statuses, observations


def build_report(
    benchmark: FrozenBenchmark, responses: bytes, decisions: bytes, operations: bytes, *, seed: str,
    ratings: Sequence[bytes] = (), decision_labels: Sequence[bytes] = (),
    adjudications: Sequence[bytes] = (),
    verified_digests: Mapping[str, str] | None = None,
) -> dict:
    response_document, decision_document, ledger = map(_document, (responses, decisions, operations))
    origin = response_document.get("origin")
    digests = {"responses": _sha(responses), "decisions": _sha(decisions), "operations": _sha(operations)}
    if origin == "measured" and verified_digests != digests:
        raise BenchmarkError("measured report requires all three independently verified artifact digests")
    review = prepare_review(benchmark, responses, seed=seed,
                            verified_artifact_digest=digests["responses"] if origin == "measured" else None)
    calibration = prepare_calibration(benchmark, decisions, seed=seed,
                                     verified_artifact_digest=digests["decisions"] if origin == "measured" else None)
    partition = {case.case_id: case for case in benchmark.cases if case.split == calibration.split}
    if (decision_document["origin"] != origin or review.run_config_digest != calibration.run_config_digest
            or set(partition) != {case.case_id for case in review.cases}
            or {row["case_id"] for row in decision_document["observations"]}
            != {case.case_id for case in partition.values() if case.task in SUPPORTED_TASKS}
            or ledger.keys() - {"unconfirmed_attempt"} != {
                "plan_digest", "response_artifact_digest", "decision_artifact_digest", "operations",
                "attempts", "receipts", "confirmed_total_usd", "stop_reason", "release_evidence",
            }
            or ledger["plan_digest"] != review.run_config_digest or ledger["release_evidence"] is not False
            or ledger["response_artifact_digest"] != digests["responses"]
            or ledger["decision_artifact_digest"] != digests["decisions"]):
        raise BenchmarkError("report artifacts do not bind to the same frozen partition and plan")

    response_rows, decision_rows = response_document["responses"], decision_document["observations"]
    port_tasks, successful_ports, statuses, observations = _observed_operations(
        ledger, partition, response_rows, decision_rows, origin,
    )
    calls = Counter(dict.fromkeys(_KINDS, 0))
    calls.update(kind for _, _, kind in port_tasks)
    billing = _billing(ledger, origin, calls, port_tasks, successful_ports)
    human = review_summary(review, ratings, adjudications=adjudications)
    decision = calibration_report(calibration, decision_labels)
    paired = human["paired"]
    rated_origin = paired["by_origin"].get(review.rating_origin, {})
    comparisons = rated_origin.get("comparisons", {})
    empty_diagnostic = primary_sign_diagnostic(len(review.cases), 0, 0, 0)
    primary_diagnostics = {
        f"{later}>{first}": comparisons[f"{first}/{later}"]["summary"]["primary_sign_test"]
        if f"{first}/{later}" in comparisons else empty_diagnostic.copy()
        for first, later in PRIMARY_COMPARISONS
    }
    rated = rated_origin.get("observed_assignments", 0)
    total_pairs = paired["expected_assignments"]
    return {
        "origin": origin, "case_split": calibration.split, "release_evidence": False,
        "benchmark_digest": benchmark.digest, "rubric_version": benchmark.rubric_version,
        "plan_digest": review.run_config_digest, "artifact_digests": digests,
        "coverage": {
            "response_slots": {"expected": len(response_rows), "available": sum(row["result"] is not None for row in response_rows)},
            "decision_slots": {"expected": len(decision_rows), "available": sum(row["result"] is not None for row in decision_rows)},
            "pair_assignments": {"expected": total_pairs, "rateable": total_pairs - human["unrateable_assignments"], "rated": rated},
            "decision_cases": {"expected": len(decision_rows) // 2, "labeled": decision["labeled_cases"]},
        },
        "operation_statuses": dict(statuses), "port_invocations": dict(calls),
        "operational": {"latency_scope": "local_cli_stage_elapsed", "decision_reuse": "C_to_D",
                        **operation_summary(observations)},
        "billing": billing, "paired_review": paired, "review_coverage": human["review_coverage"],
        "primary_preference_diagnostic": primary_diagnostics,
        "adjudicated_presentations": human["adjudicated_presentations"],
        "adjudication_abstentions": human["adjudication_abstentions"], "decision_calibration": decision,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Merge privately stored study, blind review and calibration evidence")
    for name in ("responses", "decisions", "operations", "seed"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--ratings", type=Path, action="append", default=[])
    parser.add_argument("--labels", type=Path, action="append", default=[])
    parser.add_argument("--adjudications", type=Path, action="append", default=[])
    for name in ("responses", "decisions", "operations"):
        parser.add_argument(f"--verified-{name}-digest")
    args = parser.parse_args(argv)
    trusted = {name: getattr(args, f"verified_{name}_digest") for name in ("responses", "decisions", "operations")}
    try:
        report = build_report(
            load_frozen_benchmark(), _read_private(args.responses), _read_private(args.decisions),
            _read_private(args.operations), seed=_read_private(args.seed).decode("ascii").strip(),
            ratings=[_read_private(path) for path in args.ratings],
            decision_labels=[_read_private(path) for path in args.labels], verified_digests=trusted,
            adjudications=[_read_private(path) for path in args.adjudications],
        )
        print(json.dumps(report, indent=2, sort_keys=True, allow_nan=False))
    except (OSError, ValueError):
        parser.exit(1, "Study report inputs are invalid or do not match the verified artifacts.\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
