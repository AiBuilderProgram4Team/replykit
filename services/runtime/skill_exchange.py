import json
import re
import stat
from collections.abc import Callable, Mapping
from dataclasses import dataclass, field
from enum import StrEnum
from functools import partial
from graphlib import CycleError, TopologicalSorter
from hashlib import sha256
from io import BytesIO
from pathlib import Path
from threading import RLock
from uuid import UUID, uuid4
from zipfile import ZIP_STORED, BadZipFile, ZipFile, ZipInfo

import yaml

from services.runtime.builtin_skills import _BUILT_INS
from services.runtime.skill_git_source import GitImportPermit, GitSkillSourceRejected, read_git_skill
from services.runtime.skill_package import (
    _FILE_LIMIT, _KNOWN_FILES, _REQUIRED,
    SkillPackagePin, SkillPackageRejected, VerifiedSkillPackage, verify_skill_package, verify_skill_package_bytes,
)


class SkillExchangeRejected(ValueError):
    pass


_ARCHIVE_LIMIT = len(_KNOWN_FILES) * (_FILE_LIMIT + 512)
_RESERVED_SKILL_NAMES = frozenset(_BUILT_INS) | frozenset(name for name, _ in _BUILT_INS.values())


@dataclass(frozen=True)
class ImportPermit:
    scope: UUID
    pin: SkillPackagePin
    permission_ceiling: frozenset[str]


@dataclass(frozen=True)
class SharePermit:
    scope: UUID
    source_pin: SkillPackagePin
    archive_digest: str
    review_id: UUID


class SkillAcquisition(StrEnum):
    LOCAL = "local"
    ARCHIVE = "archive"
    GIT = "git"
    FORK = "fork"


@dataclass(frozen=True)
class StagedSkill:
    package: VerifiedSkillPackage
    parent: SkillPackagePin | None = None
    git_commit: str | None = None
    acquisition: SkillAcquisition = SkillAcquisition.LOCAL


@dataclass(frozen=True)
class SkillRevisionEvidence:
    pin: SkillPackagePin
    source: str = field(repr=False)
    source_revision: str
    license: str = field(repr=False)
    permissions: frozenset[str]
    capabilities: frozenset[str]
    context_requirements: frozenset[str]
    dependencies: tuple[SkillPackagePin, ...]
    git_commit: str | None


@dataclass(frozen=True)
class SkillFileChange:
    name: str
    before: str | None
    after: str | None


@dataclass(frozen=True)
class SkillUpdateReview:
    current: SkillRevisionEvidence
    proposed: SkillRevisionEvidence
    changed_files: tuple[SkillFileChange, ...]


@dataclass(frozen=True)
class SkillInstallationReview:
    scope: UUID
    selection_revision: UUID
    entries: tuple[SkillRevisionEvidence, ...]
    review_id: UUID


@dataclass(frozen=True)
class SkillInstallationApproval:
    scope: UUID
    review_id: UUID


@dataclass(frozen=True)
class SkillRollbackReview:
    scope: UUID
    generation: UUID
    current: SkillRevisionEvidence
    previous: SkillRevisionEvidence
    review_id: UUID


@dataclass(frozen=True)
class SkillRemovalReview:
    scope: UUID
    generation: UUID
    current: SkillRevisionEvidence
    review_id: UUID


@dataclass(frozen=True)
class InstalledSkillSet:
    generation: UUID
    _packages: tuple[VerifiedSkillPackage, ...] = field(repr=False)

    @property
    def pins(self) -> tuple[SkillPackagePin, ...]:
        return tuple(package.pin for package in self._packages)

    @property
    def revisions(self) -> tuple[SkillRevisionEvidence, ...]:
        return tuple(_revision_evidence(package, None) for package in self._packages)

    def permissions_and_capabilities(self, pin: SkillPackagePin) -> tuple[frozenset[str], frozenset[str]]:
        for package in self._packages:
            if package.pin == pin:
                return package.permissions, package.capabilities
        raise SkillExchangeRejected("skill pin is not installed")


@dataclass(frozen=True)
class PreparedSkillExport:
    scope: UUID
    source_pin: SkillPackagePin
    package_pin: SkillPackagePin
    digest: str
    review_id: UUID


@dataclass(frozen=True)
class _PendingShare:
    review: PreparedSkillExport
    documents: tuple[tuple[str, bytes], ...] = field(repr=False)
    archive: bytes = field(repr=False)


def _version_number(version: str) -> tuple[int, ...]:
    return tuple(int(component) for component in version.split("."))


def _require_installation_approval(
    scope: UUID, review_id: UUID, approvals: frozenset[SkillInstallationApproval],
) -> None:
    if type(approvals) is not frozenset or not any(
        type(approval) is SkillInstallationApproval and type(approval.scope) is UUID and approval.scope == scope
        and type(approval.review_id) is UUID and approval.review_id == review_id
        for approval in approvals
    ):
        raise SkillExchangeRejected("installation requires exact trusted approval")


def _parent_reference(pin: SkillPackagePin) -> str:
    return f"urn:replykit:skill:sha256:{pin.digest}"


def _verify_directory(directory, permit, previous, dependencies):
    if directory.name != permit.pin.name:
        raise SkillExchangeRejected("directory does not match the import permit")
    return verify_skill_package(
        directory, allowed_permissions=permit.permission_ceiling,
        previous=previous, known_dependencies=dependencies,
    )


def _verify_git(permit, scope, previous, dependencies):
    return read_git_skill(permit, scope=scope, previous=previous, known_dependencies=dependencies).package


def _archive_bytes(name: str, documents: tuple[tuple[str, bytes], ...]) -> bytes:
    stream = BytesIO()
    with ZipFile(stream, "w", compression=ZIP_STORED) as archive:
        for filename, contents in documents:
            archive.writestr(ZipInfo(f"{name}/{filename}"), contents)
    return stream.getvalue()


def _read_archive(data: bytes, name: str | None = None) -> tuple[str, dict[str, bytes]]:
    if type(data) is not bytes or not 1 <= len(data) <= _ARCHIVE_LIMIT:
        raise SkillExchangeRejected("invalid skill archive size")
    files: dict[str, bytes] = {}
    try:
        with ZipFile(BytesIO(data)) as archive:
            entries = archive.infolist()
            if not len(_REQUIRED) <= len(entries) <= len(_KNOWN_FILES):
                raise SkillExchangeRejected("invalid skill archive document count")
            if name is None:
                name = entries[0].filename.partition("/")[0]
            if len(name) > 64 or not re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", name):
                raise SkillExchangeRejected("invalid skill archive name")
            prefix = f"{name}/"
            for entry in entries:
                filename = entry.filename.removeprefix(prefix)
                mode = entry.external_attr >> 16
                if (not entry.filename.startswith(prefix) or entry.orig_filename != entry.filename
                        or filename not in _KNOWN_FILES or filename in files
                        or entry.flag_bits or entry.compress_type != ZIP_STORED
                        or stat.S_IFMT(mode) not in {0, stat.S_IFREG} or mode & 0o111
                        or not 0 <= entry.header_offset < len(data)
                        or not 1 <= entry.file_size == entry.compress_size <= _FILE_LIMIT):
                    raise SkillExchangeRejected("unsupported skill archive entry")
                with archive.open(entry) as stream:
                    contents = stream.read(_FILE_LIMIT + 1)
                if len(contents) != entry.file_size:
                    raise SkillExchangeRejected("skill archive document size mismatch")
                files[filename] = contents
    except SkillExchangeRejected:
        raise
    except (BadZipFile, EOFError, ValueError, NotImplementedError):
        raise SkillExchangeRejected("invalid skill archive") from None
    if not _REQUIRED <= files.keys() or _archive_bytes(name, tuple(sorted(files.items()))) != data:
        raise SkillExchangeRejected("skill archive differs from the canonical exchange format")
    return name, files


def _verify_archive(
    data: bytes, permit: ImportPermit, previous: VerifiedSkillPackage | None,
    dependencies: Mapping[str, VerifiedSkillPackage],
) -> VerifiedSkillPackage:
    name, files = _read_archive(data, permit.pin.name)
    return verify_skill_package_bytes(
        name, files,
        allowed_permissions=permit.permission_ceiling, previous=previous, known_dependencies=dependencies,
    )


def _revision_evidence(package: VerifiedSkillPackage, git_commit: str | None) -> SkillRevisionEvidence:
    return SkillRevisionEvidence(
        package.pin, package.source, package.source_revision, package.license, package.permissions,
        package.capabilities, package.context_requirements, package.dependencies, git_commit,
    )


def _file_digests(package: VerifiedSkillPackage) -> dict[str, str]:
    return {"manifest.yaml": package.pin.digest, **{
        name: sha256(contents).hexdigest() for name, contents in package.documents
    }}


def _check_selected(revisions: Mapping[str, StagedSkill]) -> None:
    for skill in revisions.values():
        for dependency in skill.package.dependencies:
            target = revisions.get(dependency.name)
            if target is None or target.package.pin != dependency:
                raise SkillExchangeRejected("selected skills require the existing dependency pin")


_VerifyPackage = Callable[[VerifiedSkillPackage | None, dict[str, VerifiedSkillPackage]], VerifiedSkillPackage]


def _valid_pin(pin: object) -> bool:
    return type(pin) is SkillPackagePin and all(
        type(value) is str for value in (pin.name, pin.version, pin.digest)
    )


class SkillQuarantine:
    def __init__(self, scope: UUID):
        self._scope = scope
        self._history: dict[tuple[str, str], StagedSkill] = {}
        self._selected: dict[str, StagedSkill] = {}
        self._selection_revision = uuid4()
        self._pending_installation: SkillInstallationReview | None = None
        self._pending_rollback: SkillRollbackReview | None = None
        self._pending_removal: SkillRemovalReview | None = None
        self._installed = InstalledSkillSet(uuid4(), ())
        self._committed_pins: set[SkillPackagePin] = set()
        self._pending_share: _PendingShare | None = None
        self._lock = RLock()

    def _require_scope(self, scope: UUID) -> None:
        if type(scope) is not UUID or scope != self._scope:
            raise SkillExchangeRejected("skill exchange scope mismatch")

    def current(self, name: str, *, scope: UUID) -> StagedSkill | None:
        self._require_scope(scope)
        with self._lock:
            return self._selected.get(name)

    def deselect(self, expected: SkillPackagePin, *, scope: UUID) -> None:
        self._require_scope(scope)
        with self._lock:
            current = self._selected.get(expected.name)
            if current is None:
                known = self._history.get((expected.name, expected.version))
                if known is not None and known.package.pin == expected:
                    return
            if current is None or current.package.pin != expected:
                raise SkillExchangeRejected("deselection requires the current skill pin")
            remaining = self._selected.copy()
            del remaining[expected.name]
            _check_selected(remaining)
            self._replace_selection(remaining)

    def _has_history(self, name: str) -> bool:
        return any(pin_name == name for pin_name, _version in self._history)

    def _authorized_revision(self, permit: ImportPermit) -> StagedSkill:
        self._require_scope(permit.scope)
        pin = permit.pin
        revision = self._history.get((pin.name, pin.version))
        if revision is None or revision.package.pin != pin:
            raise SkillExchangeRejected("unknown skill revision")
        if not revision.package.permissions <= permit.permission_ceiling:
            raise SkillExchangeRejected("skill exceeds its current permission ceiling")
        return revision

    def _selected_packages(self) -> dict[str, VerifiedSkillPackage]:
        return {name: skill.package for name, skill in self._selected.items()}

    def _permits_by_pin(self, permits: tuple[ImportPermit, ...]) -> dict[SkillPackagePin, ImportPermit]:
        if type(permits) is not tuple:
            raise SkillExchangeRejected("invalid installation permits")
        approved: dict[SkillPackagePin, ImportPermit] = {}
        for permit in permits:
            if (type(permit) is not ImportPermit or not _valid_pin(permit.pin)
                    or type(permit.permission_ceiling) is not frozenset
                    or any(type(permission) is not str for permission in permit.permission_ceiling)):
                raise SkillExchangeRejected("invalid installation permit")
            self._require_scope(permit.scope)
            if permit.pin in approved:
                raise SkillExchangeRejected("installation requires one permit per skill pin")
            approved[permit.pin] = permit
        return approved

    def _installation_selection(self, permits: tuple[ImportPermit, ...]) -> tuple[StagedSkill, ...]:
        approved = self._permits_by_pin(permits)
        if approved.keys() != {revision.package.pin for revision in self._selected.values()}:
            raise SkillExchangeRejected("installation review requires exact selected pins")
        for permit in approved.values():
            revision = self._authorized_revision(permit)
            if revision.package.pin.name in _RESERVED_SKILL_NAMES:
                raise SkillExchangeRejected("installation review cannot shadow a built-in skill")
        return self._ordered_selection(self._selected)

    @staticmethod
    def _ordered_selection(selected: dict[str, StagedSkill]) -> tuple[StagedSkill, ...]:
        _check_selected(selected)
        dependencies = {
            name: tuple(sorted(pin.name for pin in selected[name].package.dependencies))
            for name in sorted(selected)
        }
        try:
            order = tuple(TopologicalSorter(dependencies).static_order())
        except CycleError:
            raise SkillExchangeRejected("selected skill dependency cycle") from None
        return tuple(selected[name] for name in order)

    def review_installation(
        self, permits: tuple[ImportPermit, ...], *, scope: UUID
    ) -> SkillInstallationReview:
        self._require_scope(scope)
        with self._lock:
            selected = self._installation_selection(permits)
            if self._pending_installation is not None:
                return self._pending_installation
            entries = tuple(
                _revision_evidence(revision.package, revision.git_commit) for revision in selected
            )
            review = SkillInstallationReview(scope, self._selection_revision, entries, uuid4())
            self._pending_installation = review
            return review

    def _reviewed_installation(
        self, review: SkillInstallationReview, permits: tuple[ImportPermit, ...]
    ) -> tuple[StagedSkill, ...]:
        if (type(review) is not SkillInstallationReview or type(review.review_id) is not UUID
                or review != self._pending_installation):
            raise SkillExchangeRejected("installation review is no longer valid")
        return self._installation_selection(permits)

    def validate_installation_review(
        self, review: SkillInstallationReview, permits: tuple[ImportPermit, ...], *, scope: UUID,
    ) -> None:
        self._require_scope(scope)
        with self._lock:
            self._reviewed_installation(review, permits)

    def install(
        self, review: SkillInstallationReview, permits: tuple[ImportPermit, ...], *, scope: UUID,
        trusted_approvals: frozenset[SkillInstallationApproval] = frozenset(),
        authorize_publication: Callable[[], None] | None = None,
    ) -> InstalledSkillSet:
        self._require_scope(scope)
        with self._lock:
            selected = self._reviewed_installation(review, permits)
            _require_installation_approval(scope, review.review_id, trusted_approvals)
            if authorize_publication is not None:
                authorize_publication()
            self._pending_installation = None
            self._pending_rollback = None
            return self._commit_installed(selected)

    def _commit_installed(self, selected: tuple[StagedSkill, ...]) -> InstalledSkillSet:
        self._installed = InstalledSkillSet(uuid4(), tuple(revision.package for revision in selected))
        self._committed_pins.update(self._installed.pins)
        self._pending_removal = None
        return self._installed

    def _rollback_selection(
        self, generation: UUID, permit: ImportPermit,
    ) -> tuple[VerifiedSkillPackage, StagedSkill, tuple[StagedSkill, ...]]:
        if type(generation) is not UUID or generation != self._installed.generation:
            raise SkillExchangeRejected("rollback requires the current installed generation")
        self._permits_by_pin((permit,))
        target = self._authorized_revision(permit)
        installed = {package.pin.name: package for package in self._installed._packages}
        pin = target.package.pin
        current = installed.get(pin.name)
        if (current is None or pin.name in _RESERVED_SKILL_NAMES
                or _version_number(pin.version) >= _version_number(current.pin.version)
                or not target.package.permissions <= current.permissions):
            raise SkillExchangeRejected("rollback requires an older revision within current permissions")
        selected = {pin.name: target}
        for name, package in installed.items():
            if name != pin.name:
                revision = self._history.get((name, package.pin.version))
                if revision is None or revision.package.pin != package.pin:
                    raise SkillExchangeRejected("rollback requires exact installed revisions")
                selected[name] = revision
        return current, target, self._ordered_selection(selected)

    def review_rollback(self, generation: UUID, permit: ImportPermit, *, scope: UUID) -> SkillRollbackReview:
        self._require_scope(scope)
        with self._lock:
            current, previous, _ordered = self._rollback_selection(generation, permit)
            review = SkillRollbackReview(scope, generation, _revision_evidence(current, None),
                                         _revision_evidence(previous.package, previous.git_commit), uuid4())
            self._pending_rollback = review
            self._pending_installation = None
            return review

    def validate_rollback_candidate(self, generation: UUID, permit: ImportPermit, *, scope: UUID) -> SkillRevisionEvidence:
        self._require_scope(scope)
        with self._lock:
            _current, previous, _selected = self._rollback_selection(generation, permit)
            return _revision_evidence(previous.package, previous.git_commit)

    def rollback(
        self, review: SkillRollbackReview, permit: ImportPermit, *, scope: UUID,
        trusted_approvals: frozenset[SkillInstallationApproval] = frozenset(),
        authorize_publication: Callable[[], None] | None = None,
    ) -> InstalledSkillSet:
        self._require_scope(scope)
        with self._lock:
            if (type(review) is not SkillRollbackReview or type(permit) is not ImportPermit or review != self._pending_rollback
                    or review.previous.pin != permit.pin):
                raise SkillExchangeRejected("rollback review is no longer valid")
            _current, _previous, selected = self._rollback_selection(review.generation, permit)
            _require_installation_approval(scope, review.review_id, trusted_approvals)
            if authorize_publication is not None:
                authorize_publication()
            self._replace_selection({revision.package.pin.name: revision for revision in selected})
            return self._commit_installed(selected)

    def installed(self, *, scope: UUID) -> InstalledSkillSet:
        self._require_scope(scope)
        with self._lock:
            return self._installed

    def _removal_selection(
        self, generation: UUID, pin: SkillPackagePin,
    ) -> tuple[StagedSkill, tuple[StagedSkill, ...]]:
        if type(generation) is not UUID or generation != self._installed.generation:
            raise SkillExchangeRejected("removal requires the current installed generation")
        if not _valid_pin(pin) or pin not in self._installed.pins:
            raise SkillExchangeRejected("removal requires an exact installed pin")
        selected = {current.name: self._history[current.name, current.version] for current in self._installed.pins}
        removed = selected.pop(pin.name)
        return removed, self._ordered_selection(selected)

    def review_removal(self, generation: UUID, pin: SkillPackagePin, *, scope: UUID) -> SkillRemovalReview:
        self._require_scope(scope)
        with self._lock:
            removed, _ = self._removal_selection(generation, pin)
            review = SkillRemovalReview(scope, generation, _revision_evidence(removed.package, removed.git_commit), uuid4())
            self._pending_removal = review
            return review

    def remove(
        self, review: SkillRemovalReview, *, scope: UUID,
        trusted_approvals: frozenset[SkillInstallationApproval] = frozenset(),
        authorize_publication: Callable[[], None] | None = None,
    ) -> InstalledSkillSet:
        self._require_scope(scope)
        with self._lock:
            if type(review) is not SkillRemovalReview or review != self._pending_removal:
                raise SkillExchangeRejected("removal review is no longer valid")
            _, selected = self._removal_selection(review.generation, review.current.pin)
            _require_installation_approval(scope, review.review_id, trusted_approvals)
            if authorize_publication is not None:
                authorize_publication()
            self._replace_selection({revision.package.pin.name: revision for revision in selected})
            return self._commit_installed(selected)

    def uninstall(self, expected_generation: UUID, *, scope: UUID) -> InstalledSkillSet:
        self._require_scope(scope)
        with self._lock:
            if type(expected_generation) is not UUID or self._installed.generation != expected_generation:
                raise SkillExchangeRejected("uninstallation requires the current installed generation")
            self._pending_installation = None
            self._pending_rollback = None
            return self._commit_installed(())

    def resolve_installed(
        self, pin: SkillPackagePin, permits: tuple[ImportPermit, ...], *, scope: UUID,
        expected_generation: UUID | None = None,
    ) -> VerifiedSkillPackage:
        self._require_scope(scope)
        with self._lock:
            if expected_generation is not None and (
                type(expected_generation) is not UUID or self._installed.generation != expected_generation
            ):
                raise SkillExchangeRejected("installed skills changed")
            packages = {package.pin: package for package in self._installed._packages}
            if not _valid_pin(pin) or pin not in packages:
                raise SkillExchangeRejected("skill pin is not installed")
            grants = self._permits_by_pin(permits)
            remaining = [pin]
            required: set[SkillPackagePin] = set()
            while remaining:
                current_pin = remaining.pop()
                if current_pin in required:
                    continue
                package = packages.get(current_pin)
                permit = grants.get(current_pin)
                if package is None or permit is None or not package.permissions <= permit.permission_ceiling:
                    raise SkillExchangeRejected("installed skill or dependency lacks current permission")
                required.add(current_pin)
                remaining.extend(package.dependencies)
            if grants.keys() != required:
                raise SkillExchangeRejected("installed skill requires exact dependency permits")
            return packages[pin]

    def _checkpoint(self, scope: UUID) -> tuple[tuple[StagedSkill, ...], tuple[SkillPackagePin, ...]]:
        self._require_scope(scope)
        with self._lock:
            return tuple(self._history.values()), tuple(skill.package.pin for skill in self._selected.values())

    def _installed_checkpoint(self, scope: UUID) -> tuple[tuple[StagedSkill, ...], tuple[SkillPackagePin, ...]]:
        self._require_scope(scope)
        with self._lock:
            revisions = tuple(self._history[pin.name, pin.version] for pin in self._committed_pins)
            return revisions, self._installed.pins

    @classmethod
    def _reopen_verified(
        cls, scope: UUID, revisions: Mapping[SkillPackagePin, StagedSkill], selected: tuple[SkillPackagePin, ...],
        *, installed: bool = False,
    ) -> 'SkillQuarantine':
        quarantine = cls(scope)
        quarantine._history = {(pin.name, pin.version): revision for pin, revision in revisions.items()}
        quarantine._selected = {pin.name: revisions[pin] for pin in selected}
        _check_selected(quarantine._selected)
        if installed:
            if any(pin.name in _RESERVED_SKILL_NAMES for pin in revisions):
                raise SkillExchangeRejected("installed checkpoint cannot shadow a built-in skill")
            quarantine._committed_pins.update(revisions)
            quarantine._commit_installed(quarantine._ordered_selection(quarantine._selected))
        return quarantine

    def _select(self, revision: StagedSkill) -> StagedSkill:
        package = revision.package
        pin = package.pin
        identity = (pin.name, pin.version)
        if identity in self._history:
            existing = self._history[identity]
            if existing.package.pin != pin or existing.parent != revision.parent:
                raise SkillExchangeRejected("changed contents require a new skill version")
            revision = existing
        active = {**self._selected, pin.name: revision}
        _check_selected(active)
        self._history[identity] = revision
        self._replace_selection(active)
        return revision

    def _replace_selection(self, revisions: dict[str, StagedSkill]) -> None:
        self._selected = revisions
        self._selection_revision = uuid4()
        self._pending_installation = None
        self._pending_rollback = None
        self._pending_share = None

    def stage_local(self, directory: Path, permit: ImportPermit) -> StagedSkill:
        return self._stage(permit, partial(_verify_directory, directory, permit))

    def stage_git(self, permit: GitImportPermit) -> StagedSkill:
        return self._stage(permit.approval, partial(_verify_git, permit, self._scope),
                           acquisition=SkillAcquisition.GIT, git_commit=permit.commit)

    def stage_archive(self, data: bytes, permit: ImportPermit, *, reselect_verified_archive: bool = False) -> StagedSkill:
        return self._stage(permit, partial(_verify_archive, data, permit), acquisition=SkillAcquisition.ARCHIVE,
                           reselect_verified_archive=reselect_verified_archive)

    def preview_archive(self, data: bytes, *, scope: UUID, permission_ceiling: frozenset[str],
                        reselect_verified_archive: bool = False) -> VerifiedSkillPackage:
        self._require_scope(scope)
        name, files = _read_archive(data)
        with self._lock:
            current = self._selected.get(name)
            reinstalling = current is None and self._has_history(name)
            if name in _RESERVED_SKILL_NAMES or (reinstalling and not reselect_verified_archive):
                raise SkillExchangeRejected("skill is unavailable for local installation review")
            try:
                candidate = verify_skill_package_bytes(
                    name, files, allowed_permissions=permission_ceiling, previous=current.package if current else None,
                    known_dependencies=self._selected_packages(),
                )
            except SkillPackageRejected as error:
                raise SkillExchangeRejected("skill package rejected by verification") from error
            if reinstalling:
                self._require_reselectable(candidate.pin, reselect_verified_archive)
            parent = self._check_staged_transition(candidate, current)
            _check_selected({**self._selected, name: StagedSkill(candidate, parent, acquisition=SkillAcquisition.ARCHIVE)})
            return candidate

    def review_local_update(self, directory: Path, permit: ImportPermit) -> SkillUpdateReview:
        return self._review_update(permit, partial(_verify_directory, directory, permit))

    def review_git_update(self, permit: GitImportPermit) -> SkillUpdateReview:
        return self._review_update(permit.approval, partial(_verify_git, permit, self._scope), git_commit=permit.commit)

    def _read_candidate(
        self, permit: ImportPermit, verify: _VerifyPackage, previous: VerifiedSkillPackage | None
    ) -> VerifiedSkillPackage:
        try:
            candidate = verify(previous, self._selected_packages())
        except (SkillPackageRejected, GitSkillSourceRejected) as error:
            raise SkillExchangeRejected("skill package rejected by verification") from error
        if candidate.pin != permit.pin:
            raise SkillExchangeRejected("package does not match the import permit")
        return candidate

    def _review_update(
        self, permit: ImportPermit, verify: _VerifyPackage, *, git_commit: str | None = None
    ) -> SkillUpdateReview:
        self._require_scope(permit.scope)
        with self._lock:
            current = self._selected.get(permit.pin.name)
            if current is None:
                raise SkillExchangeRejected("no selected skill to review")
            proposed = self._read_candidate(permit, verify, None)
            if _version_number(proposed.pin.version) <= _version_number(current.package.pin.version):
                raise SkillExchangeRejected("update review requires a newer version")
            before = _file_digests(current.package)
            after = _file_digests(proposed)
            changes = tuple(
                SkillFileChange(name, before.get(name), after.get(name))
                for name in sorted(before.keys() | after.keys())
                if before.get(name) != after.get(name)
            )
            return SkillUpdateReview(
                _revision_evidence(current.package, current.git_commit),
                _revision_evidence(proposed, git_commit),
                changes,
            )

    def _stage(
        self,
        permit: ImportPermit,
        verify: _VerifyPackage,
        *,
        acquisition: SkillAcquisition = SkillAcquisition.LOCAL,
        git_commit: str | None = None,
        reselect_verified_archive: bool = False,
    ) -> StagedSkill:
        self._require_scope(permit.scope)
        with self._lock:
            current = self._selected.get(permit.pin.name)
            reinstalling = current is None and self._has_history(permit.pin.name)
            if reinstalling:
                self._require_reselectable(permit.pin, reselect_verified_archive)
            candidate = self._read_candidate(permit, verify, current.package if current else None)
            if reinstalling:
                return self._select(self._authorized_revision(permit))
            parent = self._check_staged_transition(candidate, current)
            return self._select(StagedSkill(candidate, parent, git_commit, acquisition))

    @staticmethod
    def _check_staged_transition(candidate: VerifiedSkillPackage, current: StagedSkill | None) -> SkillPackagePin | None:
        if current is None:
            return None
        if _version_number(candidate.pin.version) < _version_number(current.package.pin.version):
            raise SkillExchangeRejected("use explicit restore for an older skill revision")
        parent = current.parent
        if parent is not None and (
            candidate.source != _parent_reference(parent)
            or candidate.source_revision != parent.digest
            or candidate.license != current.package.license
        ):
            raise SkillExchangeRejected("fork update changes the parent or license")
        return parent

    def _require_restore_permissions(self, revision: StagedSkill) -> None:
        name = revision.package.pin.name
        current = self._selected.get(name)
        previous = (current,) if current is not None else (
            known for (entry, _version), known in self._history.items() if entry == name
        )
        if any(not revision.package.permissions <= known.package.permissions for known in previous):
            raise SkillExchangeRejected("restoring would increase skill permissions")

    def _require_reselectable(self, pin: SkillPackagePin, reselect_verified_archive: bool) -> None:
        revision = self._history.get((pin.name, pin.version))
        if not reselect_verified_archive or revision is None or revision.package.pin != pin:
            raise SkillExchangeRejected("restore a deselected skill before updating")
        if pin not in self._committed_pins and (
            revision.acquisition != SkillAcquisition.ARCHIVE
            or any(committed.name == pin.name for committed in self._committed_pins)
        ):
            raise SkillExchangeRejected("restore a deselected skill before updating")
        self._require_restore_permissions(revision)

    def restore(self, permit: ImportPermit) -> StagedSkill:
        with self._lock:
            revision = self._authorized_revision(permit)
            self._require_restore_permissions(revision)
            return self._select(revision)

    def fork(self, permit: ImportPermit, *, name: str, version: str) -> StagedSkill:
        with self._lock:
            parent = self._authorized_revision(permit).package
            if self._has_history(name):
                raise SkillExchangeRejected("fork requires a new skill identity")
            fork, _ = self._derive(parent, name, version, shareable=False, known_dependencies=self._selected_packages())
            return self._select(StagedSkill(fork, parent.pin, acquisition=SkillAcquisition.FORK))

    def prepare_share(self, permit: ImportPermit, *, name: str, version: str) -> PreparedSkillExport:
        with self._lock:
            source = self._authorized_revision(permit).package
            if not source.permissions <= {"selected_context"}:
                raise SkillExchangeRejected("private-data permissions cannot appear in a shareable package")
            if self._has_history(name):
                raise SkillExchangeRejected("a filtered export requires a new skill identity")
            package, files = self._derive(source, name, version, shareable=True, known_dependencies=self._selected_packages())
            documents = tuple(sorted(files.items()))
            archive_bytes = _archive_bytes(name, documents)
            review = PreparedSkillExport(self._scope, source.pin, package.pin, sha256(archive_bytes).hexdigest(), uuid4())
            self._pending_share = _PendingShare(review, documents, archive_bytes)
            return review

    def _share_under_review(self, prepared: PreparedSkillExport, scope: UUID) -> _PendingShare:
        self._require_scope(scope)
        pending = self._pending_share
        if pending is None or pending.review != prepared:
            raise SkillExchangeRejected("this share review is no longer current")
        return pending

    def review_share(self, prepared: PreparedSkillExport, *, scope: UUID) -> tuple[tuple[str, bytes], ...]:
        with self._lock:
            return self._share_under_review(prepared, scope).documents

    def cancel_share(self, *, scope: UUID) -> None:
        with self._lock:
            self._require_scope(scope)
            self._pending_share = None

    def export(self, prepared: PreparedSkillExport, permit: SharePermit) -> bytes:
        with self._lock:
            pending = self._share_under_review(prepared, permit.scope)
            if (prepared.source_pin != permit.source_pin or prepared.digest != permit.archive_digest
                    or prepared.review_id != permit.review_id):
                raise SkillExchangeRejected("share approval does not match the archived bytes")
            self._pending_share = None
            return pending.archive

    @staticmethod
    def _derive(
        parent: VerifiedSkillPackage, name: str, version: str, *, shareable: bool,
        known_dependencies: Mapping[str, VerifiedSkillPackage],
    ) -> tuple[VerifiedSkillPackage, dict[str, bytes]]:
        if not (isinstance(name, str) and len(name) <= 64 and re.fullmatch(r"[a-z0-9]+(?:-[a-z0-9]+)*", name)):
            raise SkillExchangeRejected("invalid derived skill identity")
        if not (isinstance(version, str) and len(version) <= 32
                and re.fullmatch(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}", version)):
            raise SkillExchangeRejected("invalid derived skill version")
        files = dict(parent.documents)
        if shareable:
            files = {key: value for key, value in files.items() if key in {"SKILL.md", "decisions.yaml", "rubric.yaml", "LICENSE"}}
        _, *decoded = files["SKILL.md"].decode("utf-8").splitlines(keepends=True)
        delimiter = next(index for index, line in enumerate(decoded) if line.splitlines() == ["---"])
        original_header = yaml.safe_load("".join(decoded[:delimiter]))
        metadata = {} if shareable else original_header.get("metadata", {})
        header = {**original_header, "name": name, "metadata": {**metadata, "version": version}}
        if shareable:
            header.pop("compatibility", None)
        body = "".join(decoded[delimiter + 1:])
        files["SKILL.md"] = ("---\n" + json.dumps(header) + "\n---\n" + body).encode()
        manifest = {
            "format": "replykit-skill/v1",
            "name": name,
            "version": version,
            "runtime": "replykit-runtime/v1",
            "permissions": sorted(parent.permissions),
            "context_requirements": sorted(parent.context_requirements),
            "capabilities": sorted(parent.capabilities),
            "dependencies": [
                {"name": pin.name, "version": pin.version, "digest": pin.digest}
                for pin in parent.dependencies
            ],
            "provenance": {"source": _parent_reference(parent.pin), "revision": parent.pin.digest, "license": parent.license},
            "integrity": {filename: sha256(contents).hexdigest() for filename, contents in files.items()},
        }
        files["manifest.yaml"] = json.dumps(manifest).encode()
        try:
            derived = verify_skill_package_bytes(
                name, files,
                allowed_permissions=parent.permissions,
                known_dependencies=known_dependencies,
            )
        except SkillPackageRejected as error:
            raise SkillExchangeRejected("derived skill package rejected") from error
        return derived, files
