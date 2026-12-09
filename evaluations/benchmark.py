import argparse
import json
import os
from collections import Counter

from evaluations.benchmark_metrics import (
    BlindRating,
    DecisionObservation,
    OperationObservation,
    decision_summary,
    operation_summary,
    paired_summary,
)
from evaluations.benchmark_protocol import FrozenBenchmark, assign_pairs, load_frozen_benchmark
from evaluations.openrouter_study import configured_study_key


def readiness(benchmark: FrozenBenchmark) -> dict:
    try:
        configured_study_key()
        openrouter_configured = True
    except (OSError, ValueError):
        openrouter_configured = False
    return {
        "status": "blocked",
        "freeze": benchmark.digest,
        "inputs": {
            "frozen_cases": dict(sorted(Counter(case.split for case in benchmark.cases).items())),
            "openrouter_study_key_configured": openrouter_configured,
            "provider_key_configured": openrouter_configured or bool(os.environ.get("MODEL_API_KEY")),
            "decision_key_configured": openrouter_configured or bool(os.environ.get("DECISION_API_KEY")),
        },
        "missing": [
            "approved_provider_endpoints_and_effective_retention",
            "authorized_live_provider_runs",
            "human_blinded_ratings",
            "validated_sample_size_and_regression_thresholds",
        ],
    }


def rehearse(benchmark: FrozenBenchmark) -> dict:
    origin = "synthetic_rehearsal"
    cases = tuple(case for case in benchmark.cases if case.split in {"smoke", "dev"})
    if not cases:
        raise ValueError("rehearsal requires frozen smoke or development cases")
    splits = sorted({case.split for case in cases})
    assignments = tuple(
        assignment
        for split in splits
        for assignment in assign_pairs(
            (case for case in cases if case.split == split),
            seed=f"synthetic-rehearsal-v1:{split}", benchmark_digest=benchmark.digest,
        )
    )
    scores = dict.fromkeys(benchmark.dimensions, 3)
    ratings = tuple(
        BlindRating(
            assignment_id=assignment.assignment_id, reviewer_id="rehearsal", origin=origin,
            left_scores=scores, right_scores=scores, preference="tie",
        )
        for assignment in assignments
    )
    decisions = (
        DecisionObservation(cases[0].case_id, origin, ("x", "y"), "x", (0.75, 0.25), "x", 0),
        DecisionObservation(cases[0].case_id, origin, ("y", "x"), "x", (0.25, 0.75), None, 1),
    )
    operations = (
        OperationObservation("mock", "A", "reply", "fixture", "offline", "warm", origin, True, 4.0, 0.0),
        OperationObservation("mock", "A", "reply", "fixture", "offline", "warm", origin, False, None, 0.0),
    )
    return {
        "origin": origin,
        "freeze": benchmark.digest,
        "case_splits": splits,
        "pair_count": len(assignments),
        "model_calls": 0,
        "human_labels": 0,
        "release_evidence": False,
        "paired": paired_summary(assignments, ratings, cases=cases, dimensions=benchmark.dimensions),
        "decisions": decision_summary(decisions),
        "operations": operation_summary(operations),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("command", choices=("check-ready", "rehearse"))
    command = parser.parse_args(argv).command
    benchmark = load_frozen_benchmark()
    report = readiness(benchmark) if command == "check-ready" else rehearse(benchmark)
    print(json.dumps(report, indent=2, sort_keys=True, allow_nan=False))
    return 1 if command == "check-ready" else 0


if __name__ == "__main__":
    raise SystemExit(main())
