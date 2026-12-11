import json
import os
import stat
from collections.abc import Mapping
from dataclasses import dataclass, field
from hashlib import sha256
from pathlib import Path

import yaml

from starter.contracts import validate_payload


_REQUIRED = frozenset({"SKILL.md", "manifest.yaml"})
_DECLARATIONS = {"decisions.yaml": "decisions", "rubric.yaml": "rubric",
                 "examples.jsonl": "examples", "tests.jsonl": "tests"}
_KNOWN_FILES = _REQUIRED | frozenset(_DECLARATIONS) | {"CHANGELOG.md", "LICENSE"}
_FILE_LIMIT = 16_384
_MAX_DEPENDENCIES = 64
_DEFAULT_PERMISSIONS = frozenset({"selected_context"})


class SkillPackageRejected(ValueError):
    pass


@dataclass(frozen=True)
class SkillPackagePin:
    name: str
    version: str
    digest: str


@dataclass(frozen=True)
class VerifiedSkillPackage:
    pin: SkillPackagePin
    permissions: frozenset[str]
    capabilities: frozenset[str]
    context_requirements: frozenset[str]
    dependencies: tuple[SkillPackagePin, ...]
    source: str = field(repr=False)
    source_revision: str
    license: str
    documents: tuple[tuple[str, bytes], ...] = field(repr=False)

    def guidance(self) -> str:
        _, body = _skill_sections(dict(self.documents)["SKILL.md"].decode("utf-8"))
        return body


class _DeclarativeLoader(yaml.SafeLoader):
    depth = 0
    nodes = 0

    def compose_node(self, parent, index):
        self.nodes += 1
        self.depth += 1
        if self.depth > 20 or self.nodes > 1300 or self.peek_event().anchor is not None:
            raise SkillPackageRejected("unsupported YAML structure")
        result = super().compose_node(parent, index)
        self.depth -= 1
        return result

    def construct_mapping(self, node, deep=False):
        pairs = self.construct_pairs(node, deep=deep)
        if any(type(key) is not str for key, _ in pairs):
            raise SkillPackageRejected("invalid YAML mapping key")
        return _unique_mapping(pairs)


def _unique_mapping(pairs):
    mapping = dict(pairs)
    if len(mapping) != len(pairs):
        raise SkillPackageRejected("duplicate package metadata")
    return mapping


def _read_file(directory_fd: int, name: str) -> bytes:
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory_fd)
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode) or info.st_mode & 0o111 or info.st_nlink != 1:
            raise SkillPackageRejected("package files must be regular non-executable files")
        with os.fdopen(fd, "rb", closefd=False) as file:
            data = file.read(_FILE_LIMIT + 1)
    finally:
        os.close(fd)
    if not data or len(data) > _FILE_LIMIT:
        raise SkillPackageRejected("empty or oversized package file")
    return data


def _read_package(directory: Path) -> dict[str, bytes]:
    fd = os.open(directory, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        with os.scandir(fd) as entries:
            files = {}
            for entry in entries:
                if entry.name not in _KNOWN_FILES:
                    raise SkillPackageRejected("unrecognized package file")
                files[entry.name] = _read_file(fd, entry.name)
        if not _REQUIRED <= files.keys():
            raise SkillPackageRejected("package files missing")
        return files
    finally:
        os.close(fd)


def _skill_sections(document: str) -> tuple[str, str]:
    opening, *rest = document.splitlines()
    if opening != "---" or "---" not in rest:
        raise SkillPackageRejected("invalid Agent Skills frontmatter")
    closing = rest.index("---")
    body = "\n".join(rest[closing + 1:]).strip()
    if not body:
        raise SkillPackageRejected("empty skill instructions")
    return "\n".join(rest[:closing]), body


def _package_contract(files: dict[str, bytes]) -> dict:
    documents = {name: raw.decode("utf-8") for name, raw in files.items()}
    if any("\x00" in document for document in documents.values()):
        raise SkillPackageRejected("unsupported package encoding")
    frontmatter, _ = _skill_sections(documents["SKILL.md"])
    record = {"manifest": yaml.load(documents["manifest.yaml"], Loader=_DeclarativeLoader),
              "frontmatter": yaml.load(frontmatter, Loader=_DeclarativeLoader)}
    for name, key in _DECLARATIONS.items():
        if name not in documents:
            continue
        document = documents[name]
        if name.endswith(".yaml"):
            record[key] = yaml.load(document, Loader=_DeclarativeLoader)
        else:
            record[key] = [
                json.loads(line, object_pairs_hook=_unique_mapping)
                for line in document.splitlines() if line.strip()
            ]
    validate_payload("skill-package.schema.json", record)
    json.dumps(record, ensure_ascii=False, allow_nan=False).encode("utf-8")
    for key in ("decisions", "examples", "tests"):
        declarations = record.get(key, ())
        if len({entry["id"] for entry in declarations}) != len(declarations):
            raise SkillPackageRejected("duplicate declaration identity")
    return record


def _check_dependencies(
    package: VerifiedSkillPackage,
    known: Mapping[str, VerifiedSkillPackage],
) -> None:
    active = {package.pin.name}
    checked: set[SkillPackagePin] = set()

    def visit(parent: VerifiedSkillPackage) -> None:
        for pin in parent.dependencies:
            if pin.name in active:
                raise SkillPackageRejected("skill dependency cycle")
            dependency = known.get(pin.name)
            if dependency is None or dependency.pin != pin:
                raise SkillPackageRejected("missing or incompatible pinned dependency")
            if not dependency.permissions <= parent.permissions:
                raise SkillPackageRejected("dependency exceeds declared permissions")
            if pin in checked:
                continue
            if len(active) + len(checked) > _MAX_DEPENDENCIES:
                raise SkillPackageRejected("too many package dependencies")
            active.add(pin.name)
            visit(dependency)
            active.remove(pin.name)
            checked.add(pin)

    visit(package)


def verify_skill_package(
    directory: Path,
    *,
    allowed_permissions: frozenset[str] = _DEFAULT_PERMISSIONS,
    previous: VerifiedSkillPackage | None = None,
    known_dependencies: Mapping[str, VerifiedSkillPackage] | None = None,
) -> VerifiedSkillPackage:
    try:
        files = _read_package(directory)
    except SkillPackageRejected:
        raise
    except (OSError, ValueError):
        raise SkillPackageRejected("invalid skill package data") from None
    return verify_skill_package_bytes(
        directory.name, files, allowed_permissions=allowed_permissions,
        previous=previous, known_dependencies=known_dependencies,
    )


def verify_skill_package_bytes(
    name: str,
    documents: Mapping[str, bytes],
    *,
    allowed_permissions: frozenset[str] = _DEFAULT_PERMISSIONS,
    previous: VerifiedSkillPackage | None = None,
    known_dependencies: Mapping[str, VerifiedSkillPackage] | None = None,
) -> VerifiedSkillPackage:
    try:
        if not isinstance(documents, Mapping) or len(documents) > len(_KNOWN_FILES):
            raise SkillPackageRejected("invalid package document mapping")
        files = dict(documents)
        if not _REQUIRED <= files.keys() <= _KNOWN_FILES:
            raise SkillPackageRejected("unrecognized or missing package file")
        if any(type(content) is not bytes or not content or len(content) > _FILE_LIMIT for content in files.values()):
            raise SkillPackageRejected("empty, oversized or non-byte package file")
        record = _package_contract(files)
        manifest = record["manifest"]
        metadata = record["frontmatter"]
        provenance = manifest["provenance"]
        integrity = {name: sha256(raw).hexdigest() for name, raw in files.items() if name != "manifest.yaml"}
        if manifest["integrity"] != integrity:
            raise SkillPackageRejected("package integrity mismatch")
        if manifest["name"] != metadata["name"] or name != manifest["name"]:
            raise SkillPackageRejected("package identity mismatch")
        license = metadata.get("license", provenance["license"])
        if license != provenance["license"] and (license != "LICENSE" or license not in files):
            raise SkillPackageRejected("package license metadata mismatch")
        declared_version = metadata.get("metadata", {}).get("version", manifest["version"])
        if declared_version != manifest["version"]:
            raise SkillPackageRejected("package version metadata mismatch")

        permissions = frozenset(manifest["permissions"])
        context = frozenset(manifest["context_requirements"])
        if not context <= permissions <= allowed_permissions:
            raise SkillPackageRejected("package exceeds its permission ceiling")
        if previous is not None and (manifest["name"] != previous.pin.name
                                     or not permissions <= previous.permissions):
            raise SkillPackageRejected("package update requires permission review")
        dependencies = tuple(SkillPackagePin(**item) for item in manifest["dependencies"])
        if len({pin.name for pin in dependencies}) != len(dependencies):
            raise SkillPackageRejected("duplicate dependency name")
        canonical = json.dumps(manifest, sort_keys=True, separators=(",", ":"),
                               ensure_ascii=False, allow_nan=False).encode("utf-8")
        pin = SkillPackagePin(manifest["name"], manifest["version"], sha256(canonical).hexdigest())
        if previous is not None and previous.pin.version == pin.version and previous.pin != pin:
            raise SkillPackageRejected("changed artifact requires a new package version")
        package = VerifiedSkillPackage(
            pin=pin,
            permissions=permissions,
            capabilities=frozenset(manifest["capabilities"]),
            context_requirements=context,
            dependencies=dependencies,
            source=provenance["source"],
            source_revision=provenance["revision"],
            license=provenance["license"],
            documents=tuple(sorted((name, files[name]) for name in integrity)),
        )
        _check_dependencies(package, known_dependencies if known_dependencies is not None else {})
        return package
    except SkillPackageRejected:
        raise
    except (OSError, RecursionError, ValueError, yaml.YAMLError):
        raise SkillPackageRejected("invalid skill package data") from None
