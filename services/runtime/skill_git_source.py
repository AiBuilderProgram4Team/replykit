from __future__ import annotations

import os
import re
import stat
import zlib
from collections.abc import Callable, Mapping
from contextlib import ExitStack
from dataclasses import dataclass, field
from pathlib import Path
from typing import TYPE_CHECKING
from uuid import UUID

from services.runtime.skill_git_pack import PackedObjectRejected, PackedObjects, object_digest
from services.runtime.skill_package import (
    _FILE_LIMIT, _KNOWN_FILES, SkillPackageRejected, VerifiedSkillPackage, verify_skill_package_bytes,
)

if TYPE_CHECKING:
    from services.runtime.skill_exchange import ImportPermit


_DIRECTORY = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_NONBLOCK
_FILE = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
_TREE_MODES = frozenset({b"40000", b"100644", b"100755", b"120000", b"160000"})
_OBJECT_LIMITS = {"commit": 65_536, "tree": 262_144, "blob": _FILE_LIMIT}


class GitSkillSourceRejected(ValueError):
    pass


@dataclass(frozen=True)
class GitImportPermit:
    repository: Path = field(repr=False)
    commit: str
    package_path: str = field(repr=False)
    approval: ImportPermit


@dataclass(frozen=True)
class GitSkillSnapshot:
    scope: UUID
    commit: str
    package: VerifiedSkillPackage


@dataclass(frozen=True)
class _TreeEntry:
    mode: bytes
    oid: str


def _package_parts(permit: GitImportPermit, scope: UUID) -> list[str]:
    if scope != permit.approval.scope:
        raise GitSkillSourceRejected("skill source scope mismatch")
    if not re.fullmatch(r"[a-f0-9]{40}(?:[a-f0-9]{24})?", permit.commit):
        raise GitSkillSourceRejected("skill source requires an exact commit ID")
    if not 1 <= len(permit.package_path) <= 256:
        raise GitSkillSourceRejected("invalid selected package directory")
    parts = permit.package_path.split("/")
    if (
        len(parts) > 8
        or parts[-1] != permit.approval.pin.name
        or any(not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}", part) for part in parts)
    ):
        raise GitSkillSourceRejected("invalid selected package directory")
    return parts


def _open_objects(repository: Path, cleanup: ExitStack) -> int:
    parts = repository.parts
    if not 2 <= len(parts) <= 64 or parts[0] != "/" or any(part == ".." for part in parts):
        raise GitSkillSourceRejected("local repository requires a canonical absolute path")
    directory = os.open("/", _DIRECTORY)
    cleanup.callback(os.close, directory)
    for part in (*parts[1:], ".git", "objects"):
        directory = os.open(part, _DIRECTORY, dir_fd=directory)
        cleanup.callback(os.close, directory)
    return directory


def _read_loose_object(objects: int, oid: str, kind: str) -> bytes:
    body_limit = _OBJECT_LIMITS[kind]
    compressed_limit = body_limit + 8_192
    with ExitStack() as cleanup:
        directory = os.open(oid[:2], _DIRECTORY, dir_fd=objects)
        cleanup.callback(os.close, directory)
        fd = os.open(oid[2:], _FILE, dir_fd=directory)
        cleanup.callback(os.close, fd)
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or not 1 <= info.st_size <= compressed_limit:
            raise GitSkillSourceRejected("invalid loose Git object")
        with os.fdopen(fd, "rb", closefd=False) as file:
            compressed = file.read(compressed_limit + 1)

    decoder = zlib.decompressobj()
    raw = decoder.decompress(compressed, body_limit + 33)
    if len(compressed) > compressed_limit or not decoder.eof or decoder.unused_data:
        raise GitSkillSourceRejected("invalid or oversized loose Git object")
    header, separator, content = raw.partition(b"\0")
    if not separator or len(content) > body_limit or header != f"{kind} {len(content)}".encode("ascii"):
        raise GitSkillSourceRejected("unexpected Git object type or size")
    if object_digest(raw, len(oid) // 2).hex() != oid:
        raise GitSkillSourceRejected("Git object does not match its pinned identity")
    return content


def _read_tree(read_object: Callable[[str, str], bytes], oid: str) -> dict[bytes, _TreeEntry]:
    payload = read_object(oid, "tree")
    oid_bytes = len(oid) // 2
    entries = {}
    cursor = 0
    while cursor < len(payload):
        separator = payload.find(b" ", cursor, cursor + 7)
        if separator < 0 or payload[cursor:separator] not in _TREE_MODES:
            raise GitSkillSourceRejected("invalid Git tree mode")
        end = payload.find(b"\0", separator + 1, separator + 257)
        if end < 0 or end + 1 + oid_bytes > len(payload):
            raise GitSkillSourceRejected("invalid Git tree entry")
        name = payload[separator + 1:end]
        if not name or name.lower() in {b".", b"..", b".git"} or b"/" in name or b"\\" in name or name in entries:
            raise GitSkillSourceRejected("unsafe Git tree name")
        object_end = end + 1 + oid_bytes
        entries[name] = _TreeEntry(payload[cursor:separator], payload[end + 1:object_end].hex())
        cursor = object_end
    return entries


def _package_documents(read_object: Callable[[str, str], bytes], commit: str, parts: list[str]) -> dict[str, bytes]:
    first_line = read_object(commit, "commit").partition(b"\n")[0]
    tree = re.fullmatch(rb"tree ([a-f0-9]+)", first_line)
    if tree is None or len(tree[1]) != len(commit):
        raise GitSkillSourceRejected("pinned commit has no valid Git tree")
    oid = tree[1].decode("ascii")
    for part in parts:
        item = _read_tree(read_object, oid).get(part.encode("ascii"))
        if item is None or item.mode != b"40000":
            raise GitSkillSourceRejected("selected skill directory is absent or unsafe")
        oid = item.oid
    entries = _read_tree(read_object, oid)
    allowlist = {name.encode("ascii"): name for name in _KNOWN_FILES}
    if not {b"SKILL.md", b"manifest.yaml"} <= entries.keys() <= allowlist.keys() or any(
        item.mode != b"100644" for item in entries.values()
    ):
        raise GitSkillSourceRejected("selected tree contains unsupported skill files")
    return {allowlist[name]: read_object(item.oid, "blob") for name, item in entries.items()}


def read_git_skill(
    permit: GitImportPermit,
    *,
    scope: UUID,
    previous: VerifiedSkillPackage | None = None,
    known_dependencies: Mapping[str, VerifiedSkillPackage] | None = None,
) -> GitSkillSnapshot:
    parts = _package_parts(permit, scope)
    try:
        with ExitStack() as cleanup:
            objects = _open_objects(permit.repository, cleanup)
            packs: PackedObjects | None = None

            def read_object(oid: str, kind: str) -> bytes:
                nonlocal packs
                try:
                    return _read_loose_object(objects, oid, kind)
                except FileNotFoundError:
                    if packs is None:
                        packs = PackedObjects(objects, len(permit.commit) // 2, cleanup)
                    return packs.read(oid, kind, _OBJECT_LIMITS[kind])

            files = _package_documents(read_object, permit.commit, parts)
        package = verify_skill_package_bytes(
            parts[-1], files, allowed_permissions=permit.approval.permission_ceiling,
            previous=previous, known_dependencies=known_dependencies,
        )
    except (OSError, zlib.error, PackedObjectRejected, SkillPackageRejected):
        raise GitSkillSourceRejected("local Git skill source rejected") from None
    if package.pin != permit.approval.pin:
        raise GitSkillSourceRejected("Git package does not match the import permit")
    return GitSkillSnapshot(scope, permit.commit, package)
