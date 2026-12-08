import json
from dataclasses import dataclass
from hashlib import sha256
from pathlib import Path

from starter.contracts import validate_payload


_PRODUCT_SKILLS = Path(__file__).resolve().parents[2] / "product-skills"
_BUILT_INS = {
    "reply": ("reply-strategy", "c6ae54bae5ff378227123f5bfbce73394714de76c25a52015cec255ec89b986a"),
    "understand": ("understand", "c66fee84c73cce4c7c95cb104f85e65bac2efadb00b6af1edf1f9d495b4e26be"),
    "review": ("firewall", "2a9dc3c69c71596b2484059661a6293db592e09c484fbae7e47574ed0b789e4f"),
}
_MAX_DOCUMENT_BYTES = 16_384


class SkillUnavailable(ValueError):
    pass


@dataclass(frozen=True)
class SkillApproval:
    skill_id: str
    version: str
    artifact_hash: str


@dataclass(frozen=True)
class SkillCandidate:
    skill_id: str
    version: str
    core_hash: str
    artifact_hash: str
    permissions: frozenset[str]
    core: str
    strategy: tuple[str, ...]
    rubric_id: str
    approved: bool


def _document(path: Path) -> bytes:
    if path.is_symlink() or not path.is_file():
        raise SkillUnavailable("invalid skill document")
    with path.open("rb") as file:
        data = file.read(_MAX_DOCUMENT_BYTES + 1)
    if len(data) > _MAX_DOCUMENT_BYTES:
        raise SkillUnavailable("invalid skill document")
    return data


def _manifest_object(pairs: list[tuple[str, object]]) -> dict[str, object]:
    result = dict(pairs)
    if len(result) != len(pairs):
        raise SkillUnavailable("invalid skill manifest")
    return result


@dataclass(frozen=True)
class BuiltInRegistry:
    directory: Path = _PRODUCT_SKILLS
    trusted_approvals: frozenset[SkillApproval] = frozenset()

    def preview_candidate(self, task: str) -> SkillCandidate:
        entry = _BUILT_INS.get(task)
        if entry is None:
            raise SkillUnavailable("unknown built-in skill")
        skill_id, expected_core_hash = entry
        directory = self.directory / skill_id
        if directory.is_symlink():
            raise SkillUnavailable("invalid skill directory")

        try:
            core_bytes = _document(directory / "core.txt")
            manifest_bytes = _document(directory / "manifest.json")
            manifest = json.loads(manifest_bytes.decode("utf-8"), object_pairs_hook=_manifest_object)
            validate_payload("skill.schema.json", manifest)
            core = core_bytes.decode("utf-8")
            strategy = tuple(manifest["strategy"])
            for instruction in strategy:
                instruction.encode("utf-8")
        except (OSError, RecursionError, ValueError):
            raise SkillUnavailable("invalid built-in skill data") from None

        core_hash = sha256(core_bytes).hexdigest()
        if (
            core_hash != expected_core_hash
            or manifest["core_hash"] != core_hash
            or manifest["id"] != skill_id
            or not manifest["version"].strip()
            or manifest["permissions"] != ["selected_context"]
            or manifest["rubric_id"] != "communication"
            or not strategy
            or any(not instruction.strip() for instruction in strategy)
        ):
            raise SkillUnavailable("built-in skill violates catalog constraints")

        return SkillCandidate(
            skill_id=skill_id,
            version=manifest["version"],
            core_hash=core_hash,
            artifact_hash=sha256(core_bytes + b"\0" + manifest_bytes).hexdigest(),
            permissions=frozenset(manifest["permissions"]),
            core=core,
            strategy=strategy,
            rubric_id=manifest["rubric_id"],
            approved=manifest["approved"],
        )

    def resolve_approved(self, task: str) -> SkillCandidate:
        candidate = self.preview_candidate(task)
        approval = SkillApproval(candidate.skill_id, candidate.version, candidate.artifact_hash)
        if not candidate.approved or approval not in self.trusted_approvals:
            raise SkillUnavailable("built-in skill requires trusted approval")
        return candidate
