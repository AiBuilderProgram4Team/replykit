import asyncio
import json
import math
from collections.abc import Awaitable, Callable
from dataclasses import dataclass, field, replace
from datetime import datetime, timedelta, timezone
from typing import Any
from uuid import uuid4

from evaluations.benchmark_protocol import BenchmarkCase, BenchmarkError, FrozenBenchmark, load_frozen_benchmark
from services.runtime.builtin_skills import BuiltInRegistry, SkillApproval, SkillCandidate, SkillUnavailable
from services.runtime.harness import Authority, Budget, Failure, GenerationInput, Provider, SUPPORTED_TASKS, execute
from starter.contracts import validate_payload
from starter.guards import ContextBinding


VERSION = "synthetic-routing-v1"
_DECISION_OPTIONS = ("respond", "clarify")
_ROUTED_LIMITATIONS = {
    "context_needs_clarification": {
        "zh-TW": "目前的訊息不足以給出可靠的建議，請補充脈絡。",
        "en": "Please add context so I can give reliable guidance.",
    },
    "decision_ambiguous": {
        "zh-TW": "目前的訊息有多種可能解讀，請先釐清。",
        "en": "The selected messages have more than one plausible interpretation. Please clarify.",
    },
}
_SKILL_TREATMENTS = {
    "reply": SkillApproval("reply-strategy", "0.1.0-candidate", "9b0057990241dd5ae71737fef673987488ee1371a20a9ec17d105b8b83d20d86"),
    "understand": SkillApproval("understand", "0.1.0-candidate", "66a70ac6e948c3785213d264caf9467edaafbd6d3bca6708d829644614b3da32"),
    "review": SkillApproval("firewall", "0.1.0-candidate", "16fc0246574f42045995b2c502e35cb2fb9c5b44e73f0d871dd317658c6f07a5"),
}


@dataclass(frozen=True)
class GenerationPrompt:
    input: GenerationInput = field(repr=False)
    language: str
    skill: SkillCandidate | None = None
    decision: str | None = None


@dataclass(frozen=True)
class GenerationPort:
    provider_id: str
    model_revision: str
    generate: Callable[[GenerationPrompt], Awaitable[bytes]]
    is_cloud: bool = False


@dataclass(frozen=True)
class DecisionPort:
    provider_id: str
    model_revision: str
    decide: Callable[[dict[str, Any]], Awaitable[object]]
    is_cloud: bool = False


@dataclass(frozen=True)
class VariantRun:
    status: str
    limitation: str | None = None
    result: dict[str, Any] | None = field(default=None, repr=False)
    skill_revision: SkillApproval | None = None
    decision: dict[str, Any] | None = field(default=None, repr=False)
    decision_options: tuple[str, ...] = ()


def _authorized(port: GenerationPort | DecisionPort, authorize: Callable[[str], bool] | None) -> bool:
    if port.is_cloud is False:
        return True
    try:
        return port.is_cloud is True and authorize is not None and authorize(port.provider_id) is True
    except Exception:
        return False


def _size(document: object) -> int:
    return len(json.dumps(document, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode())


def _release_task(task: asyncio.Task) -> None:
    if not task.cancelled():
        task.exception()


def _case_input(case: BenchmarkCase, intent: str) -> GenerationInput:
    messages = [
        {"id": f"message-{index}", "source_ref": f"message-{index}", "speaker": speaker, "text": text, "order": index - 1}
        for index, (speaker, text) in enumerate(case.messages, 1)
    ]
    return GenerationInput(case.task, intent, {"messages": messages, "draft": case.draft or ""})


async def _assess(
    port: DecisionPort, prompt: GenerationInput, options: tuple[str, ...], budget: Budget, deadline: float,
    authorize: Callable[[str], bool] | None,
) -> dict[str, Any] | None:
    loop = asyncio.get_running_loop()
    request = {
        "kind": "choice",
        "question": "Does the selected context support a grounded answer to the requested action, or is clarification needed?",
        "options": list(options),
        "state": json.dumps({"action": prompt.task, "intent": prompt.intent, "context": prompt.context}, ensure_ascii=False),
    }
    if _size(request) > budget.max_request_bytes:
        return None

    async def invoke() -> object:
        if loop.time() >= deadline or not _authorized(port, authorize):
            return None
        return await port.decide(request)

    task = asyncio.create_task(invoke())
    try:
        done, _ = await asyncio.wait({task}, timeout=max(0.0, deadline - loop.time()))
        if not done or task.cancelled() or loop.time() >= deadline:
            return None
        raw = task.result()
        if not isinstance(raw, dict) or _size(raw) > budget.max_response_bytes:
            return None
        validate_payload("decision-result.schema.json", raw)
        if raw["status"] != "ok" or raw["provider"] != port.provider_id or raw["model_revision"] != port.model_revision:
            return None
        answer = raw["answer"]
        distribution = raw["distribution"]
        if (
            answer not in options or distribution.keys() != set(options)
            or not math.isclose(math.fsum(distribution.values()), 1.0, rel_tol=0, abs_tol=1e-6)
            or distribution[answer] != max(distribution.values())
        ):
            return None
        return {**raw, "distribution": distribution.copy(), "limitations": raw["limitations"].copy()}
    except Exception:
        return None
    finally:
        if task.done():
            _release_task(task)
        else:
            task.add_done_callback(_release_task)
            task.cancel()


async def run_variant(
    benchmark: FrozenBenchmark,
    case_id: str,
    variant: str,
    *,
    generation: GenerationPort,
    decision: DecisionPort | None = None,
    authorize: Callable[[str], bool] | None = None,
    candidate_skills_approved: bool = False,
    budget: Budget = Budget(),
    rotation: int = 0,
    request_id: str | None = None,
) -> VariantRun:
    if variant not in ("A", "B", "C", "D") or type(rotation) is not int or rotation not in (0, 1):
        raise BenchmarkError("unknown arm or decision rotation")
    if benchmark != load_frozen_benchmark():
        raise BenchmarkError("execution requires the installed frozen benchmark")
    case = next((row for row in benchmark.cases if row.case_id == case_id), None)
    if case is None:
        raise BenchmarkError("execution requires a frozen case ID")
    if case.task not in SUPPORTED_TASKS:
        return VariantRun("unsupported", "outcome_is_separate")
    intent = case.effective_intent
    if intent is None or not case.messages or (case.task == "review" and case.draft is None):
        return VariantRun("unsupported", "missing_frozen_prompt_inputs")

    if request_id is None:
        request_id = str(uuid4())
    elif not isinstance(request_id, str) or not request_id.strip():
        return VariantRun("error", Failure.INVALID_REQUEST.value)
    try:
        if len(request_id.encode()) > budget.max_request_bytes:
            return VariantRun("error", Failure.REQUEST_TOO_LARGE.value)
    except UnicodeEncodeError:
        return VariantRun("error", Failure.INVALID_REQUEST.value)

    if not _authorized(generation, authorize):
        return VariantRun("blocked", "generation_not_authorized")
    if variant != "A" and generation.is_cloud and candidate_skills_approved is not True:
        return VariantRun("blocked", "candidate_skill_egress_not_authorized")

    skill = None
    skill_revision = None
    if variant != "A":
        try:
            skill = BuiltInRegistry().preview_candidate(case.task)
        except SkillUnavailable:
            return VariantRun("blocked", "candidate_skill_unavailable")
        skill_revision = SkillApproval(skill.skill_id, skill.version, skill.artifact_hash)
        if skill_revision != _SKILL_TREATMENTS[case.task]:
            return VariantRun("blocked", "candidate_skill_changed")

    loop = asyncio.get_running_loop()
    deadline = loop.time() + budget.timeout_seconds
    prompt = _case_input(case, intent)
    decision_result = None
    decision_options = ()
    if variant in ("C", "D"):
        decision_options = _DECISION_OPTIONS if rotation == 0 else _DECISION_OPTIONS[::-1]
        if decision is None:
            return VariantRun("abstain", "decision_unavailable", skill_revision=skill_revision, decision_options=decision_options)
        if not _authorized(decision, authorize):
            return VariantRun("blocked", "decision_not_authorized", skill_revision=skill_revision, decision_options=decision_options)
        decision_result = await _assess(decision, prompt, decision_options, budget, deadline, authorize)
        if not _authorized(decision, authorize):
            return VariantRun("blocked", "decision_not_authorized", skill_revision=skill_revision, decision_options=decision_options)
        if decision_result is None:
            return VariantRun("abstain", "decision_unavailable", skill_revision=skill_revision, decision_options=decision_options)

    answer = None if decision_result is None else decision_result["answer"]

    def record(status: str, limitation: str | None = None, result: dict | None = None) -> VariantRun:
        return VariantRun(status, limitation, result, skill_revision, decision_result, decision_options)

    remaining = deadline - loop.time()
    if remaining <= 0:
        return record("abstain", "timeout")

    now = datetime.now(timezone.utc)
    expires = now + timedelta(seconds=remaining)
    binding = ContextBinding(case.contact_id, case.scenario_id, 1, 1, False)
    allowed = frozenset({generation.provider_id})
    scope = Authority("synthetic-study", binding, VERSION, expires, allowed, generation.is_cloud, False)

    def active_scope() -> Authority | None:
        if not _authorized(generation, authorize) or (
            decision_result is not None and not _authorized(decision, authorize)
        ):
            return None
        return scope

    routed_abstention = None
    if variant == "D" and decision_result is not None:
        probabilities = decision_result["distribution"]
        if probabilities["respond"] == probabilities["clarify"]:
            routed_abstention = "decision_ambiguous"
        elif answer == "clarify":
            routed_abstention = "context_needs_clarification"

    if routed_abstention is not None:
        result = {
            "request_id": request_id,
            "conversation_id": binding.conversation_id,
            "session_id": binding.session_id,
            "context_version": binding.version,
            "draft_version": binding.draft_version,
            "expires_at": expires.isoformat().removesuffix("+00:00") + "Z",
            "model_revision": decision_result["model_revision"],
            "skill_versions": [],
            "status": "abstain",
            "candidates": [],
            "facts": [],
            "hypotheses": [],
            "limitations": [_ROUTED_LIMITATIONS[routed_abstention][case.language]],
        }
        try:
            validate_payload("result.schema.json", result)
            if _size(result) > budget.max_response_bytes:
                return record("error", Failure.RESPONSE_TOO_LARGE.value)
        except ValueError:
            return record("error", Failure.INVALID_OUTPUT.value)
        if active_scope() is None:
            return record("blocked", Failure.POLICY_BLOCKED.value)
        if loop.time() >= deadline:
            return record("abstain", "timeout")
        return record("abstain", routed_abstention, result)

    raw = json.dumps({
        "request_id": request_id,
        "expires_at": expires.isoformat(),
        "task": case.task,
        "intent": intent,
        "context": {
            **prompt.context, "conversation_id": binding.conversation_id, "session_id": binding.session_id,
            "version": binding.version, "draft_version": binding.draft_version, "recipient_verified": False,
            "history_complete": False, "observed_at": now.isoformat(),
        },
        "policy": {
            "consent_version": VERSION, "allow_cloud": generation.is_cloud, "allow_persistence": False,
            "allow_external_tools": False, "allowed_providers": sorted(allowed),
        },
        "skills": [], "relevant_memories": [], "preferences": [], "relationship_observations": [],
    }, ensure_ascii=False).encode()

    async def generate(verified: GenerationInput) -> bytes:
        return await generation.generate(GenerationPrompt(verified, case.language, skill, answer))

    result = await execute(
        raw, owner_id=scope.owner_id, authorized_scope=active_scope,
        provider=Provider(generation.provider_id, generation.model_revision, generate, generation.is_cloud),
        budget=replace(budget, timeout_seconds=remaining),
    )
    if isinstance(result, Failure):
        return record("blocked" if result == Failure.POLICY_BLOCKED else "error", result.value)
    limitation = result["limitations"][0] if result["status"] == "abstain" else None
    if limitation == "provider_unavailable":
        return record("abstain", limitation)
    return record(result["status"], limitation, result)
