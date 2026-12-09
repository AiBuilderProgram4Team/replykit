import argparse
import asyncio
import hashlib
import json
from collections import Counter
from pathlib import Path

from evaluations.benchmark_protocol import BenchmarkError, FrozenBenchmark, load_frozen_benchmark
from evaluations.benchmark_report import rehearsal_operations
from evaluations.benchmark_review import _write_private
from evaluations.benchmark_study import StudyCapture, collect_study
from evaluations.benchmark_variants import DecisionPort, GenerationPort, GenerationPrompt, VERSION
from services.runtime.anyjev import AnyJevExperiment


def _json(data: object) -> bytes:
    return json.dumps(data, ensure_ascii=False, sort_keys=True, allow_nan=False).encode("utf-8")


async def capture_rehearsal(benchmark: FrozenBenchmark, *, split: str) -> tuple[StudyCapture, dict]:
    if split not in ("smoke", "dev"):
        raise BenchmarkError("capture rehearsal requires the smoke or development partition")
    cases = tuple(case for case in benchmark.cases if case.split == split)
    async def generate(prompt: GenerationPrompt) -> bytes:
        request = prompt.input
        candidates = [{
            "intent": request.intent, "strategy": strategy, "style": "簡短", "text": text,
            "tradeoff": tradeoff, "evidence_refs": [request.context["messages"][0]["source_ref"]],
        } for strategy, text, tradeoff in (
            ("先表示理解", "收到，有需要再和我說。", "不要求立即答覆。"),
            ("留下確認空間", "你想晚一點再聊嗎？", "加一輪確認，對方可以婉拒。"),
        )] if request.task == "reply" else []
        return _json({"status": "ok", "candidates": candidates, "facts": [], "hypotheses": [],
                      "limitations": ["合成演練回覆"]})

    async def choose(_path: str, request: dict) -> dict:
        answer = "clarify" if json.loads(request["state"])["action"] == "understand" else "respond"
        options = request["options"]
        return {"answer": answer, "index": options.index(answer),
                "probs": {option: 0.75 if option == answer else 0.25 for option in options}}

    generation = GenerationPort("synthetic-fixture", "fixture-generation-v1", generate)
    anyjev = AnyJevExperiment("fixture-choice-v1", choose)

    async def decide(request: dict) -> dict:
        return await anyjev.decide(request, synthetic_approved=True)

    decision = DecisionPort("anyjev-experiment", anyjev.model_revision, decide)
    config = {"split": split, "variant_revision": VERSION, "generation_revision": generation.model_revision,
              "decision_revision": decision.model_revision, "external_calls": False}
    origin = "synthetic_rehearsal"
    capture = await collect_study(benchmark, split=split, generation=generation, decision=decision,
                                  run_config_digest=hashlib.sha256(_json(config)).hexdigest(), origin=origin)
    statuses = Counter(row.status for row in capture.operations if row.stage in "ABCD")
    return capture, {
        "origin": origin, "split": split, "cases": len(cases), "response_slots": sum(statuses.values()),
        "slot_statuses": dict(statuses), "fixture_generation_calls": sum(row.generation_calls for row in capture.operations),
        "fixture_decision_calls": sum(row.decision_calls for row in capture.operations),
        "external_model_calls": 0, "human_labels": 0, "release_evidence": False,
    }


def main() -> int:
    parser = argparse.ArgumentParser(description="Capture an offline benchmark rehearsal for blind review.")
    parser.add_argument("output", type=Path)
    parser.add_argument("--split", choices=("smoke", "dev"), required=True)
    parser.add_argument("--calibration-output", type=Path)
    parser.add_argument("--operations-output", type=Path)
    args = parser.parse_args()
    try:
        capture, summary = asyncio.run(capture_rehearsal(load_frozen_benchmark(), split=args.split))
        _write_private(args.output, capture.responses)
        if args.calibration_output:
            _write_private(args.calibration_output, capture.calibration)
        if args.operations_output:
            _write_private(args.operations_output, rehearsal_operations(capture))
    except (OSError, ValueError):
        parser.exit(1, "Cannot capture the rehearsal. Choose a new output file outside the repository.\n")
    print(json.dumps(summary, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
