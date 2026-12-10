import argparse
import hashlib
import json
from collections import Counter
from pathlib import Path

from evaluations.benchmark_protocol import (
    BenchmarkError, FrozenBenchmark, PairAssignment, _object, _read, assign_pairs, load_frozen_benchmark,
)


_ARMS = {
    "agent_native": "General agent with its native communication behavior",
    "agent_prompt": "Same agent with the frozen communication prompt",
    "agent_skills": "Same agent and prompt with the frozen communication skills",
    "agent_core": "Same agent and prompt with authorized Communication Intelligence Core access",
    "standalone": "ReplyKit used directly with the same available context and intent",
}
_COMPONENTS = ("relationship_model", "outcome_learning", "decision_engine", "skill_evolution")
_REQUIRED_EVIDENCE = (
    "verified_agents_and_versioned_routes",
    "approved_privacy_and_scope_evidence",
    "authorized_provider_budget",
    "preregistered_heldout_and_longitudinal_protocol",
    "independent_blinded_human_ratings",
)


def _plan(benchmark: FrozenBenchmark) -> tuple[dict, str]:
    directory = Path(__file__).resolve().parent
    rubric_bytes = _read(directory, "rubrics/external-agent.json")
    rubric = _object(rubric_bytes)
    plan = {
        "revision": "external-agent-rehearsal-v1",
        "input_freeze": benchmark.digest,
        "rubric_version": rubric["version"],
        "rubric_digest": hashlib.sha256(rubric_bytes).hexdigest(),
        "arms": dict(_ARMS),
        "arm_order": tuple(_ARMS),
        "ablations": _COMPONENTS,
        "measures": tuple(rubric["measures"]),
        "passes": (0, 1),
    }
    return plan, hashlib.sha256(json.dumps(plan, sort_keys=True).encode("utf-8")).hexdigest()


def _coverage(assignments: tuple[PairAssignment, ...]) -> dict:
    return {
        "case_count": len({row.case_id for row in assignments}),
        "arm_pair_count": len({frozenset((row.left_variant, row.right_variant)) for row in assignments}),
        "presentation_count": len(assignments),
        "pass_counts": dict(Counter(row.pass_index for row in assignments)),
    }


def rehearse(benchmark: FrozenBenchmark) -> dict:
    cases = tuple(case for case in benchmark.cases if case.split in {"smoke", "dev"})
    if not cases:
        raise BenchmarkError("external agent rehearsal requires smoke or development cases")
    plan, digest = _plan(benchmark)
    partitions = {
        split: tuple(case for case in cases if case.split == split)
        for split in sorted({case.split for case in cases})
    }
    comparison = tuple(
        row for split, cohort in partitions.items()
        for row in assign_pairs(
            cohort, seed=f"synthetic-external-agent:{split}", benchmark_digest=digest, variants=plan["arm_order"],
        )
    )
    ablations = {
        component: _coverage(tuple(
            row for split, cohort in partitions.items()
            for row in assign_pairs(
                cohort, seed=f"synthetic-external-agent:{split}:{component}",
                benchmark_digest=digest, variants=("agent_core", f"without_{component}"),
            )
        )) for component in _COMPONENTS
    }
    return {
        "origin": "synthetic_rehearsal",
        "freeze": digest,
        "plan": plan,
        "case_splits": {split: len(cohort) for split, cohort in partitions.items()},
        "comparison": _coverage(comparison),
        "ablations": ablations,
        "model_calls": 0,
        "human_labels": 0,
        "privacy_accepted": False,
        "release_evidence": False,
        "measured": dict.fromkeys(plan["measures"]),
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="External agent study evidence")
    parser.add_argument("command", choices=("check-ready", "rehearse"))
    command = parser.parse_args(argv).command
    benchmark = load_frozen_benchmark()
    if command == "rehearse":
        report = rehearse(benchmark)
        status = 0
    else:
        plan, digest = _plan(benchmark)
        report = {
            "status": "blocked", "plan": plan, "freeze": digest,
            "missing": _REQUIRED_EVIDENCE, "release_evidence": False,
        }
        status = 1
    print(json.dumps(report, indent=2, sort_keys=True, allow_nan=False))
    return status


if __name__ == "__main__":
    raise SystemExit(main())
