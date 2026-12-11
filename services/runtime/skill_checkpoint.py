import ctypes
import json
import os
import re
import stat
import sys
from collections.abc import Mapping
from contextlib import ExitStack
from dataclasses import asdict, dataclass, field, replace
from graphlib import TopologicalSorter
from hashlib import sha256
from pathlib import Path
from uuid import UUID, uuid4

from services.runtime.skill_exchange import (
    ImportPermit, SkillAcquisition, SkillExchangeRejected, SkillQuarantine, StagedSkill,
    _parent_reference, _verify_archive, _version_number,
)
from services.runtime.skill_git_source import GitImportPermit, read_git_skill
from services.runtime.skill_package import SkillPackagePin, VerifiedSkillPackage, verify_skill_package


_LEGACY_FORMAT = "replykit-skill-quarantine/v1"
_FORMAT = "replykit-skill-quarantine/v2"
_DESELECTED_FORMAT = "replykit-skill-quarantine/v3"
_INSTALLED_FORMAT = "replykit-installed-skills/v1"
_CHECKPOINT_LIMIT = 262_144
_REVISION_LIMIT = 128
_DIGEST = re.compile(r"[0-9a-f]{64}")
_COMMIT = re.compile(r"[0-9a-f]{40}(?:[0-9a-f]{24})?")
_NAME = re.compile(r"[a-z0-9]+(?:-[a-z0-9]+)*")
_VERSION = re.compile(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}")
_DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_NONBLOCK
_RENAME_EXCL = 0x00000004
_RENAME_NOREPLACE = 1


class CheckpointDurabilityUncertain(SkillExchangeRejected):
    def __init__(self, digest: str):
        super().__init__("checkpoint was published with uncertain directory durability")
        self.digest = digest


@dataclass(frozen=True)
class LocalRevisionGrant:
    approval: ImportPermit
    directory: Path = field(repr=False)
    parent: SkillPackagePin | None = None


@dataclass(frozen=True)
class ArchiveRevisionGrant:
    approval: ImportPermit
    data: bytes = field(repr=False)
    parent: SkillPackagePin | None = None


@dataclass(frozen=True)
class GitRevisionGrant:
    source: GitImportPermit
    parent: SkillPackagePin | None = None

    @property
    def approval(self) -> ImportPermit:
        return self.source.approval


@dataclass(frozen=True)
class ForkRevisionGrant:
    approval: ImportPermit
    parent: SkillPackagePin


RevisionGrant = LocalRevisionGrant | ArchiveRevisionGrant | GitRevisionGrant | ForkRevisionGrant
_GRANT_ACQUISITIONS = {
    LocalRevisionGrant: SkillAcquisition.LOCAL,
    ArchiveRevisionGrant: SkillAcquisition.ARCHIVE,
    GitRevisionGrant: SkillAcquisition.GIT,
    ForkRevisionGrant: SkillAcquisition.FORK,
}


@dataclass(frozen=True)
class _Revision:
    pin: SkillPackagePin
    dependencies: tuple[SkillPackagePin, ...]
    parent: SkillPackagePin | None
    git_commit: str | None
    acquisition: SkillAcquisition

    @classmethod
    def staged(cls, revision: StagedSkill) -> '_Revision':
        return cls(revision.package.pin, revision.package.dependencies, revision.parent, revision.git_commit,
                   revision.acquisition)

    @property
    def required(self) -> tuple[SkillPackagePin, ...]:
        return (*self.dependencies, self.parent) if self.parent else self.dependencies


def _checkpoint_directory(path: Path, cleanup: ExitStack) -> int:
    parts = path.parts
    try:
        encoded_path = os.fsencode(path)
    except UnicodeError:
        raise SkillExchangeRejected("checkpoint requires a filesystem-encoded path") from None
    if not 2 <= len(parts) <= 64 or parts[0] != "/" or ".." in parts or b"\0" in encoded_path:
        raise SkillExchangeRejected("checkpoint requires a canonical absolute file path")
    directory = os.open("/", _DIRECTORY)
    cleanup.callback(os.close, directory)
    for part in parts[1:-1]:
        directory = os.open(part, _DIRECTORY, dir_fd=directory)
        cleanup.callback(os.close, directory)
    return directory


def _publish_checkpoint(directory: int, temporary: str, filename: str) -> None:
    library = ctypes.CDLL(None, use_errno=True)
    if sys.platform == "darwin":
        rename = getattr(library, "renameatx_np", None)
        flags = _RENAME_EXCL
    elif sys.platform == "linux":
        rename = getattr(library, "renameat2", None)
        flags = _RENAME_NOREPLACE
    else:
        rename = None
    if rename is None:
        raise SkillExchangeRejected("checkpoint requires exclusive atomic rename support")
    rename.argtypes = (ctypes.c_int, ctypes.c_char_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_uint)
    rename.restype = ctypes.c_int
    if rename(directory, os.fsencode(temporary), directory, os.fsencode(filename), flags) != 0:
        raise OSError(ctypes.get_errno(), "exclusive checkpoint publication failed")


def write_checkpoint(path: Path, quarantine: SkillQuarantine, *, scope: UUID) -> str:
    staged, selected = quarantine._checkpoint(scope)
    return _write_checkpoint(path, staged, selected, scope=scope, installed=False)


def write_installed_checkpoint(path: Path, quarantine: SkillQuarantine, *, scope: UUID) -> str:
    committed, selected = quarantine._installed_checkpoint(scope)
    return _write_checkpoint(path, committed, selected, scope=scope, installed=True)


def _write_checkpoint(
    path: Path, staged: tuple[StagedSkill, ...], selected: tuple[SkillPackagePin, ...], *, scope: UUID, installed: bool,
) -> str:
    if len(staged) > _REVISION_LIMIT:
        raise SkillExchangeRejected("too many checkpoint revisions")
    revisions = sorted((_Revision.staged(skill) for skill in staged), key=lambda item: (item.pin.name, item.pin.version))
    if installed:
        known = {item.pin for item in revisions}
        if not known.issuperset(selected) or any(not known.issuperset(item.required) for item in revisions):
            raise SkillExchangeRejected("installed checkpoint requires complete committed provenance")
        checkpoint_format = _INSTALLED_FORMAT
    else:
        all_selected = {pin.name for pin in selected} == {item.pin.name for item in revisions}
        checkpoint_format = _FORMAT if all_selected else _DESELECTED_FORMAT
    data = json.dumps({
        "format": checkpoint_format, "scope": str(scope),
        "revisions": [asdict(item) for item in revisions],
        "selected": [asdict(pin) for pin in sorted(selected, key=lambda pin: pin.name)],
    }, separators=(",", ":"), sort_keys=True).encode("ascii")
    if len(data) > _CHECKPOINT_LIMIT:
        raise SkillExchangeRejected("checkpoint exceeds its size limit")
    digest = sha256(data).hexdigest()
    published = False
    try:
        with ExitStack() as cleanup:
            directory = _checkpoint_directory(path, cleanup)
            temporary = f".replykit-checkpoint-{uuid4().hex}"
            fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600, dir_fd=directory)
            cleanup.callback(os.close, fd)
            try:
                with os.fdopen(fd, "wb", closefd=False) as file:
                    os.fchmod(fd, 0o600)
                    file.write(data)
                    file.flush()
                    os.fsync(fd)
                _publish_checkpoint(directory, temporary, path.name)
                published = True
            finally:
                if not published:
                    os.unlink(temporary, dir_fd=directory)
            os.fsync(directory)
    except OSError:
        if published:
            raise CheckpointDurabilityUncertain(digest) from None
        raise SkillExchangeRejected("checkpoint could not be published") from None
    return digest


def _read_checkpoint(path: Path) -> bytes:
    with ExitStack() as cleanup:
        directory = _checkpoint_directory(path, cleanup)
        fd = os.open(path.name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
        cleanup.callback(os.close, fd)
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1
                or stat.S_IMODE(info.st_mode) != 0o600 or not 1 <= info.st_size <= _CHECKPOINT_LIMIT):
            raise SkillExchangeRejected("checkpoint must be a bounded private regular file")
        with os.fdopen(fd, "rb", closefd=False) as file:
            data = file.read(_CHECKPOINT_LIMIT + 1)
    if len(data) > _CHECKPOINT_LIMIT:
        raise SkillExchangeRejected("checkpoint exceeds its size limit")
    return data


def _unique_fields(pairs: list[tuple[str, object]]) -> dict[str, object]:
    result = dict(pairs)
    if len(result) != len(pairs):
        raise SkillExchangeRejected("duplicate checkpoint field")
    return result


def _matches(value: object, pattern: re.Pattern[str], limit: int) -> bool:
    return isinstance(value, str) and len(value) <= limit and pattern.fullmatch(value) is not None


def _pin(data: object) -> SkillPackagePin:
    if not isinstance(data, dict) or data.keys() != {"name", "version", "digest"}:
        raise SkillExchangeRejected("invalid checkpoint pin")
    if not (_matches(data["name"], _NAME, 64) and _matches(data["version"], _VERSION, 32)
            and _matches(data["digest"], _DIGEST, 64)):
        raise SkillExchangeRejected("invalid checkpoint pin")
    return SkillPackagePin(data["name"], data["version"], data["digest"])


def _revision(data: object, *, legacy: bool) -> _Revision:
    fields = {"pin", "dependencies", "parent", "git_commit"}
    if not legacy:
        fields.add("acquisition")
    if not isinstance(data, dict) or data.keys() != fields:
        raise SkillExchangeRejected("invalid checkpoint revision")
    dependencies = data["dependencies"]
    commit = data["git_commit"]
    if (not isinstance(dependencies, list) or len(dependencies) > _REVISION_LIMIT
            or (commit is not None and not _matches(commit, _COMMIT, 64))):
        raise SkillExchangeRejected("invalid checkpoint revision")
    parent = _pin(data["parent"]) if data["parent"] is not None else None
    if legacy:
        acquisition = SkillAcquisition.GIT if commit else SkillAcquisition.LOCAL
    else:
        acquisition = SkillAcquisition(data["acquisition"])
        if (acquisition is SkillAcquisition.GIT) != (commit is not None) or (
            acquisition is SkillAcquisition.FORK and parent is None
        ):
            raise SkillExchangeRejected("invalid checkpoint acquisition")
    return _Revision(_pin(data["pin"]), tuple(_pin(pin) for pin in dependencies), parent, commit, acquisition)


def _infer_legacy_forks(revisions: dict[SkillPackagePin, _Revision]) -> None:
    seen: set[str] = set()
    for pin in sorted(revisions, key=lambda pin: _version_number(pin.version)):
        revision = revisions[pin]
        if pin.name not in seen and revision.parent is not None and revision.git_commit is None:
            revisions[pin] = replace(revision, acquisition=SkillAcquisition.FORK)
        seen.add(pin.name)


def _parse_checkpoint(
    data: bytes, scope: UUID, *, installed: bool,
) -> tuple[dict[SkillPackagePin, _Revision], tuple[SkillPackagePin, ...]]:
    record = json.loads(data, object_pairs_hook=_unique_fields)
    formats = (_INSTALLED_FORMAT,) if installed else (_FORMAT, _LEGACY_FORMAT, _DESELECTED_FORMAT)
    if (not isinstance(record, dict) or record.keys() != {"format", "scope", "revisions", "selected"}
            or record["format"] not in formats
            or record["scope"] != str(scope)):
        raise SkillExchangeRejected("invalid checkpoint format or scope")
    revisions = record["revisions"]
    selected = record["selected"]
    if not all(isinstance(values, list) and len(values) <= _REVISION_LIMIT for values in (revisions, selected)):
        raise SkillExchangeRejected("invalid checkpoint entries")
    legacy = record["format"] == _LEGACY_FORMAT
    parsed = tuple(_revision(item, legacy=legacy) for item in revisions)
    by_pin = {item.pin: item for item in parsed}
    selected_pins = tuple(_pin(item) for item in selected)
    selected_names = {pin.name for pin in selected_pins}
    if (len({(pin.name, pin.version) for pin in by_pin}) != len(parsed)
            or set(selected_pins) - by_pin.keys()
            or len(selected_pins) != len(selected_names)
            or (record["format"] in (_FORMAT, _LEGACY_FORMAT) and selected_names != {pin.name for pin in by_pin})):
        raise SkillExchangeRejected("invalid checkpoint version selection")
    if legacy:
        _infer_legacy_forks(by_pin)
    return by_pin, selected_pins


def _check_grants(
    revisions: Mapping[SkillPackagePin, _Revision], grants: Mapping[SkillPackagePin, RevisionGrant], scope: UUID
) -> None:
    if revisions.keys() != grants.keys():
        raise SkillExchangeRejected("checkpoint requires a separate grant for every revision")
    for pin, revision in revisions.items():
        grant = grants[pin]
        acquisition = _GRANT_ACQUISITIONS.get(type(grant))
        if acquisition is None:
            raise SkillExchangeRejected("invalid revision grant")
        if acquisition is not revision.acquisition:
            raise SkillExchangeRejected("checkpoint acquisition does not match its independent grant")
        commit = grant.source.commit if isinstance(grant, GitRevisionGrant) else None
        if (grant.approval.scope != scope or grant.approval.pin != pin or grant.parent != revision.parent
                or commit != revision.git_commit or any(required not in revisions for required in revision.required)
                or (revision.parent and revision.parent.name == pin.name)):
            raise SkillExchangeRejected("checkpoint revision does not match its independent grant")


def _dependency_packages(
    revision: _Revision, verified: Mapping[SkillPackagePin, StagedSkill],
) -> dict[str, VerifiedSkillPackage]:
    packages = {}
    pending = list(revision.dependencies)
    while pending:
        pin = pending.pop()
        if pin.name in packages:
            if packages[pin.name].pin != pin:
                raise SkillExchangeRejected("competing dependency versions in checkpoint")
            continue
        package = verified[pin].package
        packages[pin.name] = package
        pending.extend(package.dependencies)
    return packages


def _verify_revision(
    revision: _Revision, grant: RevisionGrant, verified: Mapping[SkillPackagePin, StagedSkill],
) -> StagedSkill:
    approval = grant.approval
    dependencies = _dependency_packages(revision, verified)
    parent = verified[revision.parent].package if revision.parent else None
    if isinstance(grant, GitRevisionGrant):
        package = read_git_skill(grant.source, scope=approval.scope, known_dependencies=dependencies).package
    elif isinstance(grant, ArchiveRevisionGrant):
        package = _verify_archive(grant.data, approval, None, dependencies)
    elif isinstance(grant, LocalRevisionGrant):
        if grant.directory.name != approval.pin.name:
            raise SkillExchangeRejected("directory does not match the revision grant")
        package = verify_skill_package(grant.directory, allowed_permissions=approval.permission_ceiling,
                                       known_dependencies=dependencies)
    else:
        if parent is None:
            raise SkillExchangeRejected("reopening a derived fork requires its approved parent")
        package, _ = SkillQuarantine._derive(parent, revision.pin.name, revision.pin.version, shareable=False,
                                             known_dependencies=dependencies)
    if (package.pin != revision.pin or package.dependencies != revision.dependencies
            or not package.permissions <= approval.permission_ceiling):
        raise SkillExchangeRejected("reopened package does not match its independent grant")
    if parent is not None and (package.source != _parent_reference(parent.pin) or package.source_revision != parent.pin.digest
                               or package.license != parent.license):
        raise SkillExchangeRejected("reopened fork changes the parent or license")
    return StagedSkill(package, revision.parent, revision.git_commit, revision.acquisition)


def reopen_checkpoint(
    path: Path, *, expected_digest: str, scope: UUID, grants: Mapping[SkillPackagePin, RevisionGrant],
) -> SkillQuarantine:
    return _reopen_checkpoint(path, expected_digest=expected_digest, scope=scope, grants=grants, installed=False)


def reopen_installed_checkpoint(
    path: Path, *, expected_digest: str, scope: UUID, grants: Mapping[SkillPackagePin, RevisionGrant],
) -> SkillQuarantine:
    return _reopen_checkpoint(path, expected_digest=expected_digest, scope=scope, grants=grants, installed=True)


def _reopen_checkpoint(
    path: Path, *, expected_digest: str, scope: UUID, grants: Mapping[SkillPackagePin, RevisionGrant], installed: bool,
) -> SkillQuarantine:
    if not _matches(expected_digest, _DIGEST, 64) or len(grants) > _REVISION_LIMIT:
        raise SkillExchangeRejected("reopening requires a trusted checkpoint digest and bounded revision grants")
    try:
        data = _read_checkpoint(path)
        if sha256(data).hexdigest() != expected_digest:
            raise SkillExchangeRejected("checkpoint digest mismatch")
        revisions, selected = _parse_checkpoint(data, scope, installed=installed)
        grants = dict(grants)
        _check_grants(revisions, grants, scope)
        order = tuple(TopologicalSorter({pin: item.required for pin, item in revisions.items()}).static_order())
        verified = {}
        for pin in order:
            verified[pin] = _verify_revision(revisions[pin], grants[pin], verified)
        return SkillQuarantine._reopen_verified(scope, verified, selected, installed=installed)
    except SkillExchangeRejected:
        raise
    except (OSError, ValueError, RecursionError):
        raise SkillExchangeRejected("checkpoint or independently authorized revision could not be verified") from None
