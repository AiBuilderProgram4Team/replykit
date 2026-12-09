import asyncio
import json
from collections.abc import Callable
from dataclasses import dataclass, field, replace
from time import perf_counter

from evaluations.benchmark_protocol import BenchmarkError, FrozenBenchmark, _DIGEST, load_frozen_benchmark
from evaluations.benchmark_variants import (
    DecisionPort,
    GenerationPort,
    GenerationPrompt,
    VariantRun,
    _assess,
    _DECISION_OPTIONS,
    run_variant,
)
from services.runtime.harness import Budget, GenerationInput, SUPPORTED_TASKS


@dataclass(frozen=True)
class StudyOperation:
    case_id: str
    stage: str
    status: str
    limitation: str | None
    elapsed_ms: float
    generation_calls: int
    decision_calls: int


@dataclass(frozen=True)
class StudyCapture:
    responses: bytes = field(repr=False)
    calibration: bytes = field(repr=False)
    operations: tuple[StudyOperation, ...]


@dataclass
class _Dispatch:
    generation: int = 0
    decision: int = 0
    denied: bool = False

    def operation(self, case_id: str, stage: str, started: float, run: VariantRun) -> StudyOperation:
        status, limitation = ("blocked", "collection_dispatch_denied") if self.denied else (run.status, run.limitation)
        return StudyOperation(case_id, stage, status, limitation, round((perf_counter() - started) * 1_000, 3),
                              self.generation, self.decision)


def _encode(data: dict) -> bytes:
    return json.dumps(data, ensure_ascii=False, sort_keys=True, allow_nan=False).encode("utf-8")


async def collect_study(
    benchmark: FrozenBenchmark, *, split: str, generation: GenerationPort, decision: DecisionPort,
    run_config_digest: str, origin: str = "synthetic_rehearsal",
    authorize: Callable[[str], bool] | None = None, candidate_skills_approved: bool = False,
    may_dispatch: Callable[[], bool] | None = None, holdout_approved: bool = False, budget: Budget = Budget(),
    on_stage_started: Callable[[str, str], None] | None = None,
) -> StudyCapture:
    if benchmark != load_frozen_benchmark() or split not in ("smoke", "dev", "holdout"):
        raise BenchmarkError("study collection requires one installed frozen partition")
    if not isinstance(run_config_digest, str) or not _DIGEST.fullmatch(run_config_digest):
        raise BenchmarkError("study collection requires a sealed run configuration digest")
    if origin == "synthetic_rehearsal":
        if split == "holdout" or generation.is_cloud is not False or decision.is_cloud is not False:
            raise BenchmarkError("rehearsal cannot use cloud ports or protected holdout")
    elif origin == "measured":
        if not callable(authorize) or not callable(may_dispatch) or split == "holdout" and holdout_approved is not True:
            raise BenchmarkError("measured collection requires authorized providers, dispatch control and holdout scope")
    else:
        raise BenchmarkError("unknown study collection origin")

    def permitted(provider_id: str) -> bool:
        try:
            return authorize is None or authorize(provider_id) is True
        except Exception:
            return False

    def require_dispatch(provider_id: str, counts: _Dispatch, *, decision_scoped: bool = False) -> None:
        try:
            dispatch_allowed = may_dispatch is None or may_dispatch() is True
        except Exception:
            dispatch_allowed = False
        if not dispatch_allowed or not permitted(provider_id) or decision_scoped and not permitted(decision.provider_id):
            counts.denied = True
            raise PermissionError("study dispatch denied")

    responses = []
    observations = []
    operations = []
    for case in (case for case in benchmark.cases if case.split == split):
        primary_request = None
        primary_result = None
        for variant in "ABCD":
            if on_stage_started is not None:
                on_stage_started(case.case_id, variant)
            started = perf_counter()
            counts = _Dispatch()
            decision_scoped = variant in "CD"

            async def generate(
                prompt: GenerationPrompt, *, slot: _Dispatch = counts, scoped: bool = decision_scoped,
            ) -> bytes:
                require_dispatch(generation.provider_id, slot, decision_scoped=scoped)
                slot.generation += 1
                return await generation.generate(prompt)

            if variant == "C":
                async def decide_primary(request: dict, *, slot: _Dispatch = counts) -> object:
                    nonlocal primary_request
                    require_dispatch(decision.provider_id, slot)
                    primary_request = {**request, "options": request["options"].copy()}
                    slot.decision += 1
                    return await decision.decide(request)

                slot_decision = replace(decision, decide=decide_primary)
            elif variant == "D":
                async def replay(request: dict) -> object:
                    return primary_result if request == primary_request and permitted(decision.provider_id) else None

                slot_decision = replace(decision, decide=replay)
            else:
                slot_decision = None
            run = await run_variant(
                benchmark, case.case_id, variant, generation=replace(generation, generate=generate),
                decision=slot_decision, authorize=authorize, candidate_skills_approved=candidate_skills_approved,
                budget=budget,
            )
            if variant == "C":
                primary_result = run.decision if permitted(decision.provider_id) else None
            if run.result is not None and (
                not permitted(generation.provider_id) or decision_scoped and not permitted(decision.provider_id)
            ):
                run = VariantRun("blocked", "collection_authority_revoked")
            responses.append({"case_id": case.case_id, "variant": variant, "result": run.result})
            operations.append(counts.operation(case.case_id, variant, started, run))

        if case.task not in SUPPORTED_TASKS:
            continue
        observations.append({"case_id": case.case_id, "rotation": 0, "options": _DECISION_OPTIONS,
                             "result": primary_result})
        reverse_options = _DECISION_OPTIONS[::-1]
        if on_stage_started is not None:
            on_stage_started(case.case_id, "decision-reversed")
        reverse = None
        counts = _Dispatch()
        started = perf_counter()
        if primary_request is not None:
            state = json.loads(primary_request["state"])
            prompt = GenerationInput(state["action"], state["intent"], state["context"])

            async def decide_reverse(request: dict) -> object:
                require_dispatch(decision.provider_id, counts)
                counts.decision += 1
                return await decision.decide(request)

            loop = asyncio.get_running_loop()
            reverse = await _assess(replace(decision, decide=decide_reverse), prompt, reverse_options,
                                    budget, loop.time() + budget.timeout_seconds, authorize)
            if not permitted(decision.provider_id):
                reverse = None
        observations.append({"case_id": case.case_id, "rotation": 1, "options": reverse_options, "result": reverse})
        run = VariantRun("ok") if reverse is not None else VariantRun("abstain", "decision_unavailable")
        operations.append(counts.operation(case.case_id, "decision-reversed", started, run))

    metadata = {"format": 1, "benchmark_digest": benchmark.digest, "run_config_digest": run_config_digest, "origin": origin}
    return StudyCapture(_encode({**metadata, "responses": responses}), _encode({**metadata, "observations": observations}),
                        tuple(operations))
