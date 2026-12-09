import json
import re
from dataclasses import asdict, dataclass, field, replace
from hashlib import sha256
from threading import Lock

from services.runtime.builtin_skills import BuiltInRegistry, SkillApproval, _MAX_DOCUMENT_BYTES
from starter.contracts import ContractViolation, validate_payload


class EvolutionDenied(ValueError):
    pass


@dataclass(frozen=True)
class StrategyPatch:
    parent: SkillApproval
    version: str
    strategy: tuple[str, ...]


@dataclass(frozen=True)
class Proposal:
    parent: SkillApproval
    version: str
    strategy: tuple[str, ...] = field(repr=False)
    core_bytes: bytes = field(repr=False)
    reviewed_manifest_bytes: bytes = field(repr=False)
    activation_manifest_bytes: bytes = field(repr=False)
    reviewed: SkillApproval
    activation: SkillApproval
    parent_revision: int


@dataclass(frozen=True)
class RegressionEvidence:
    parent: SkillApproval
    candidate: SkillApproval
    suite_hash: str
    reviewer: str
    protected_passed: bool
    privacy_passed: bool
    target_improved: bool
    adequate_samples: bool
    parent_revision: int

    @property
    def digest(self) -> str:
        return sha256(_canonical_bytes(asdict(self))).hexdigest()


@dataclass(frozen=True)
class HumanApproval:
    activation: SkillApproval
    regression_digest: str
    approver: str


@dataclass(frozen=True)
class Activation:
    approval: SkillApproval
    core_bytes: bytes = field(repr=False)
    manifest_bytes: bytes = field(repr=False)
    revision: int


@dataclass(frozen=True)
class _Snapshot:
    activation: Activation
    evidence: RegressionEvidence


def _canonical_bytes(value: dict) -> bytes:
    return json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode("utf-8")


def _passing_evidence_digest(evidence: RegressionEvidence) -> str | None:
    if (
        type(evidence) is not RegressionEvidence
        or type(evidence.parent_revision) is not int
        or evidence.parent_revision < 0
        or not isinstance(evidence.reviewer, str)
        or not evidence.reviewer.strip()
        or not isinstance(evidence.suite_hash, str)
        or not re.fullmatch(r"[0-9a-f]{64}", evidence.suite_hash)
        or any(disposition is not True for disposition in (
            evidence.protected_passed, evidence.privacy_passed, evidence.target_improved, evidence.adequate_samples,
        ))
    ):
        return None
    try:
        return evidence.digest
    except (TypeError, UnicodeEncodeError):
        return None


def _require_authority(
    activation: SkillApproval,
    evidence: RegressionEvidence,
    trusted_regressions: frozenset[RegressionEvidence],
    trusted_approvals: frozenset[HumanApproval],
) -> None:
    digest = _passing_evidence_digest(evidence)
    if digest is None or not any(
        _passing_evidence_digest(receipt) == digest for receipt in trusted_regressions
    ):
        raise EvolutionDenied("independent regression evidence does not authorize activation")
    if not any(
        approval.activation == activation
        and approval.regression_digest == digest
        and approval.approver.strip()
        and approval.approver.strip().casefold() != evidence.reviewer.strip().casefold()
        for approval in trusted_approvals
    ):
        raise EvolutionDenied("exact human approval is required")


class EvolutionHarness:
    def __init__(self, task: str, registry: BuiltInRegistry = BuiltInRegistry()) -> None:
        self._base = registry.preview_candidate(task)
        self._base_reference = SkillApproval(self._base.skill_id, self._base.version, self._base.artifact_hash)
        self._history: list[_Snapshot] = []
        self._used_versions = {self._base.version}
        self._revision = 0
        self._lock = Lock()

    @property
    def champion(self) -> Activation | None:
        with self._lock:
            return self._history[-1].activation if self._history else None

    @property
    def reference(self) -> SkillApproval:
        with self._lock:
            return self._reference()

    def _reference(self) -> SkillApproval:
        return self._history[-1].activation.approval if self._history else self._base_reference

    def propose(self, patch: StrategyPatch) -> Proposal:
        with self._lock:
            return self._propose(patch)

    def _propose(self, patch: StrategyPatch) -> Proposal:
        parent = self._reference()
        if (
            patch.parent != parent or not isinstance(patch.version, str)
            or not patch.version.strip() or patch.version in self._used_versions
            or len(patch.version) > _MAX_DOCUMENT_BYTES
        ):
            raise EvolutionDenied("patch must name the current parent and a new version")
        if not isinstance(patch.strategy, tuple) or not patch.strategy or any(
            not isinstance(line, str) or not line.strip() for line in patch.strategy
        ):
            raise EvolutionDenied("strategy must contain nonblank text")
        if sum(len(line) + 2 for line in patch.strategy) > _MAX_DOCUMENT_BYTES:
            raise EvolutionDenied("skill manifest exceeds the registry limit")

        core_bytes = self._base.core.encode("utf-8")
        manifest = {
            "id": self._base.skill_id,
            "version": patch.version,
            "core_hash": self._base.core_hash,
            "permissions": sorted(self._base.permissions),
            "strategy": list(patch.strategy),
            "rubric_id": self._base.rubric_id,
            "parent_version": parent.version,
            "approved": False,
        }
        try:
            reviewed_bytes = _canonical_bytes(manifest)
            activation_bytes = _canonical_bytes(manifest | {"approved": True})
            if max(len(reviewed_bytes), len(activation_bytes)) > _MAX_DOCUMENT_BYTES:
                raise EvolutionDenied("skill manifest exceeds the registry limit")
            validate_payload("skill.schema.json", manifest)
        except (ContractViolation, UnicodeEncodeError):
            raise EvolutionDenied("invalid strategy patch") from None

        reviewed = SkillApproval(
            parent.skill_id, patch.version, sha256(core_bytes + b"\0" + reviewed_bytes).hexdigest(),
        )
        activation = SkillApproval(
            parent.skill_id, patch.version, sha256(core_bytes + b"\0" + activation_bytes).hexdigest(),
        )
        return Proposal(
            parent, patch.version, patch.strategy, core_bytes, reviewed_bytes, activation_bytes,
            reviewed, activation, self._revision,
        )

    def promote(
        self,
        proposal: Proposal,
        evidence: RegressionEvidence,
        *,
        trusted_regressions: frozenset[RegressionEvidence] = frozenset(),
        trusted_approvals: frozenset[HumanApproval] = frozenset(),
    ) -> Activation:
        with self._lock:
            expected = self._propose(StrategyPatch(proposal.parent, proposal.version, proposal.strategy))
            if (
                type(proposal.parent_revision) is not int or proposal != expected
                or evidence.parent != expected.parent or evidence.candidate != expected.reviewed
                or evidence.parent_revision != expected.parent_revision
            ):
                raise EvolutionDenied("proposal or regression evidence does not match the reviewed bytes")
            _require_authority(expected.activation, evidence, trusted_regressions, trusted_approvals)
            revision = self._revision + 1
            active = Activation(expected.activation, expected.core_bytes, expected.activation_manifest_bytes, revision)
            self._history.append(_Snapshot(active, evidence))
            self._used_versions.add(expected.version)
            self._revision = revision
            return active

    def rollback(
        self,
        expected_active: Activation,
        *,
        trusted_regressions: frozenset[RegressionEvidence] = frozenset(),
        trusted_approvals: frozenset[HumanApproval] = frozenset(),
    ) -> Activation | None:
        with self._lock:
            if (
                type(expected_active) is not Activation or type(expected_active.revision) is not int
                or not self._history or self._history[-1].activation != expected_active
            ):
                raise EvolutionDenied("rollback must name the current activation")
            restored = self._history[-2] if len(self._history) > 1 else None
            revision = self._revision + 1
            if restored is not None:
                _require_authority(
                    restored.activation.approval, restored.evidence, trusted_regressions, trusted_approvals,
                )
                restored = replace(restored, activation=replace(restored.activation, revision=revision))
            self._history.pop()
            if restored is not None:
                self._history[-1] = restored
            self._revision = revision
            return restored.activation if restored is not None else None
