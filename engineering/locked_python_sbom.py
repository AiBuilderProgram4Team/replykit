from __future__ import annotations

import hashlib
import json
import os
import re
import stat
import sys
from contextlib import ExitStack
from dataclasses import dataclass
from pathlib import Path


_ROOT = Path(__file__).resolve().parents[1]
_LOCKS = tuple(Path(f"engineering/dependency-lock/{group}.txt") for group in ("contracts", "gateway"))
_LOCK_LIMIT = 256 * 1024
_REF = "replykit-python-locks"
_HASH = re.compile(r"--hash=sha256:([0-9a-f]{64})")
_ENTRY = re.compile(
    r"(?P<name>[A-Za-z0-9]+(?:[-_.]+[A-Za-z0-9]+)*)==(?P<version>[0-9]+(?:\.[0-9]+)*)"
    r"(?:\s*;\s*(?P<marker>python_(?:full_)?version\s*(?:<=|>=|==|!=|<|>)\s*"
    r"(?P<quote>['\"])[0-9]+(?:\.[0-9]+)*(?P=quote)))?"
    rf"(?P<hashes>(?:\s+{_HASH.pattern})+)"
)


class LockRejected(ValueError):
    pass


@dataclass(frozen=True)
class _Pin:
    version: str
    marker: str | None
    hashes: tuple[str, ...]


def _read_lock(root: Path, lock: Path) -> bytes:
    file_flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
    dir_flags = file_flags | os.O_DIRECTORY
    try:
        with ExitStack() as cleanup:
            directory = os.open(root.anchor, dir_flags)
            cleanup.callback(os.close, directory)
            for part in (*root.parts[1:], *lock.parent.parts):
                directory = os.open(part, dir_flags, dir_fd=directory)
                cleanup.callback(os.close, directory)
            fd = os.open(lock.name, file_flags, dir_fd=directory)
            cleanup.callback(os.close, fd)
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
                raise LockRejected(f"{lock}: expected a regular repository file")
            if info.st_size > _LOCK_LIMIT:
                raise LockRejected(f"{lock}: dependency lock exceeds its size limit")
            with os.fdopen(fd, "rb", closefd=False) as file:
                data = file.read(_LOCK_LIMIT + 1)
    except OSError:
        raise LockRejected(f"{lock}: could not open a regular repository file") from None
    if len(data) > _LOCK_LIMIT:
        raise LockRejected(f"{lock}: dependency lock exceeds its size limit")
    return data


def _read_pins(lock: Path, data: bytes) -> dict[str, _Pin]:
    try:
        lines = data.decode("utf-8").splitlines()
    except UnicodeDecodeError:
        raise LockRejected(f"{lock}: dependency lock must be UTF-8") from None

    pins = {}
    entry = []
    for number, line in enumerate(lines, 1):
        if not entry:
            start = number
            if not line.strip() or line.lstrip().startswith("#"):
                continue
        if line.endswith("\\"):
            entry.append(line[:-1])
            continue
        entry.append(line)
        requirement = _ENTRY.fullmatch("".join(entry).strip())
        entry.clear()
        if requirement is None:
            raise LockRejected(f"{lock}:{start}: expected an exact version with SHA-256 allowlist")
        name = re.sub(r"[-_.]+", "-", requirement["name"]).lower()
        if name in pins:
            raise LockRejected(f"{lock}:{start}: duplicate dependency name")
        hashes = tuple(sorted(set(_HASH.findall(requirement["hashes"]))))
        pins[name] = _Pin(requirement["version"], requirement["marker"], hashes)

    if entry or not pins:
        raise LockRejected(f"{lock}: empty or unfinished dependency lock")
    return pins


def _property(name: str, value: str) -> dict[str, str]:
    return {"name": name, "value": value}


def build_sbom(root: Path = _ROOT) -> dict:
    root = root.resolve()
    metadata = [_property("replykit:sbom:scope", "python-requirements-locks")]
    components = {}
    for lock in _LOCKS:
        data = _read_lock(root, lock)
        prefix = f"replykit:pip:{lock.stem}"
        metadata.append(_property(f"{prefix}:lock-path", lock.as_posix()))
        metadata.append(_property(f"{prefix}:lock-sha256", hashlib.sha256(data).hexdigest()))
        for name, pin in _read_pins(lock, data).items():
            purl = f"pkg:pypi/{name}@{pin.version}"
            component = components.setdefault(name, {
                "type": "library", "name": name, "version": pin.version,
                "purl": purl, "bom-ref": purl, "properties": [],
            })
            if component["version"] != pin.version:
                raise LockRejected(f"{lock}: conflicting versions between dependency locks")
            properties = component["properties"]
            if pin.marker is not None:
                properties.append(_property(f"{prefix}:marker", pin.marker))
            properties.extend(_property(f"{prefix}:allowed-artifact-sha256", digest) for digest in pin.hashes)

    return {
        "$schema": "https://cyclonedx.org/schema/bom-1.6.schema.json",
        "bomFormat": "CycloneDX",
        "specVersion": "1.6",
        "version": 1,
        "metadata": {
            "component": {"type": "application", "name": "ReplyKit", "bom-ref": _REF},
            "lifecycles": [{"phase": "pre-build"}],
            "properties": metadata,
        },
        "components": sorted(components.values(), key=lambda component: component["purl"]),
        "compositions": [{"aggregate": "incomplete"}],
    }


def main() -> int:
    try:
        bom = build_sbom()
    except LockRejected as error:
        print(error, file=sys.stderr)
        return 1
    print(json.dumps(bom, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
