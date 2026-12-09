from __future__ import annotations

import os
import re
import stat
import struct
import zlib
from bisect import bisect_left
from collections.abc import Iterator
from contextlib import ExitStack
from dataclasses import dataclass
from hashlib import sha1, sha256
from io import BytesIO
from typing import BinaryIO


_FILE = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
_DIRECTORY = _FILE | os.O_DIRECTORY
_PACK_LIMIT = 64 * 1024 * 1024
_OBJECT_COUNT_LIMIT = 32_768
_PACK_COUNT_LIMIT = 16
_DIRECTORY_ENTRY_LIMIT = 128
_DELTA_DEPTH_LIMIT = 50
_KINDS = {"commit": 1, "tree": 2, "blob": 3}
_INDEX_TABLE_START = 1_032


class PackedObjectRejected(ValueError):
    pass


def object_digest(raw: bytes, width: int) -> bytes:
    return (sha1(raw, usedforsecurity=False) if width == 20 else sha256(raw)).digest()


def _regular_file(directory: int, name: str, limit: int, cleanup: ExitStack) -> tuple[BinaryIO, int]:
    fd = os.open(name, _FILE, dir_fd=directory)
    cleanup.callback(os.close, fd)
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or not 1 <= info.st_size <= limit:
        raise PackedObjectRejected("invalid pack file")
    return cleanup.enter_context(os.fdopen(fd, "rb", closefd=False)), info.st_size


@dataclass(frozen=True)
class _Entry:
    oid: bytes
    offset: int
    end: int
    crc: int


@dataclass(frozen=True)
class _Pack:
    file: BinaryIO
    width: int
    by_oid: dict[bytes, _Entry]
    by_offset: dict[int, _Entry]

    def read(self, entry: _Entry, kind: str, limit: int, depth: int = 0) -> bytes:
        length = entry.end - entry.offset
        if depth > _DELTA_DEPTH_LIMIT or not 1 <= length <= 2 * limit + 8_192:
            raise PackedObjectRejected("packed Git object exceeds limits")
        self.file.seek(entry.offset)
        encoded = self.file.read(length)
        if len(encoded) != length or zlib.crc32(encoded) != entry.crc:
            raise PackedObjectRejected("invalid packed Git object checksum")
        stream = BytesIO(encoded)
        flags = _byte(stream)
        code = (flags >> 4) & 7
        size = flags & 15
        if flags & 128:
            size += _size(stream) << 4

        base = None
        if code == 6:
            base = self.by_offset.get(entry.offset - _base_distance(stream))
        elif code == 7:
            base = self.by_oid.get(stream.read(self.width))
        elif code != _KINDS[kind]:
            raise PackedObjectRejected("unexpected packed Git object type")

        if code in {6, 7}:
            if base is None:
                raise PackedObjectRejected("packed Git delta requires an in-pack base")
            if size > 2 * limit + 128:
                raise PackedObjectRejected("packed Git delta exceeds size limit")
        elif size > limit:
            raise PackedObjectRejected("packed Git object exceeds size limit")

        decoder = zlib.decompressobj()
        content = decoder.decompress(stream.read(), size + 1)
        if len(content) != size or not decoder.eof or decoder.unused_data:
            raise PackedObjectRejected("invalid packed Git zlib stream")
        if base is not None:
            content = _apply_delta(self.read(base, kind, limit, depth + 1), content, limit)
        header = f"{kind} {len(content)}".encode("ascii")
        if object_digest(header + b"\0" + content, self.width) != entry.oid:
            raise PackedObjectRejected("packed Git object does not match its pinned identity")
        return content


def _byte(stream: BytesIO) -> int:
    value = stream.read(1)
    if not value:
        raise PackedObjectRejected("truncated packed Git field")
    return value[0]


def _size(stream: BytesIO) -> int:
    size = 0
    for shift in range(0, 63, 7):
        value = _byte(stream)
        size |= (value & 127) << shift
        if not value & 128:
            return size
    raise PackedObjectRejected("oversized packed Git integer")


def _base_distance(stream: BytesIO) -> int:
    value = _byte(stream)
    distance = value & 127
    while value & 128:
        value = _byte(stream)
        distance = ((distance + 1) << 7) | (value & 127)
        if distance >= _PACK_LIMIT:
            raise PackedObjectRejected("invalid packed Git delta distance")
    return distance


def _copy_field(stream: BytesIO, opcode: int, start: int, width: int) -> int:
    return sum(
        _byte(stream) << (index * 8)
        for index in range(width)
        if opcode & (1 << (start + index))
    )


def _apply_delta(base: bytes, payload: bytes, limit: int) -> bytes:
    stream = BytesIO(payload)
    base_size = _size(stream)
    result_size = _size(stream)
    if base_size != len(base) or result_size > limit:
        raise PackedObjectRejected("invalid packed Git delta sizes")

    result = bytearray()
    while stream.tell() < len(payload):
        opcode = _byte(stream)
        if opcode & 128:
            offset = _copy_field(stream, opcode, 0, 4)
            length = _copy_field(stream, opcode, 4, 3) or 65_536
            if offset + length > len(base):
                raise PackedObjectRejected("invalid packed Git copy range")
            chunk = base[offset:offset + length]
        else:
            chunk = stream.read(opcode)
            if not opcode or len(chunk) != opcode:
                raise PackedObjectRejected("invalid packed Git insertion")
        if len(result) + len(chunk) > result_size:
            raise PackedObjectRejected("packed Git delta exceeds its declared size")
        result.extend(chunk)
    if len(result) != result_size:
        raise PackedObjectRejected("incomplete packed Git delta")
    return bytes(result)


def _read_pack_index(directory: int, name: str, width: int) -> tuple[bytes, int]:
    limit = _INDEX_TABLE_START + _OBJECT_COUNT_LIMIT * (width + 8) + 2 * width
    with ExitStack() as cleanup:
        index, length = _regular_file(directory, name, limit, cleanup)
        data = index.read(limit + 1)
    if len(data) != length or length < _INDEX_TABLE_START + 2 * width or data[:8] != b"\xfftOc\0\0\0\2":
        raise PackedObjectRejected("unsupported Git pack index")
    (count,) = struct.unpack_from(">I", data, _INDEX_TABLE_START - 4)
    if count > _OBJECT_COUNT_LIMIT or length != _INDEX_TABLE_START + count * (width + 8) + 2 * width:
        raise PackedObjectRejected("unsupported Git pack index layout")
    if object_digest(data[:-width], width) != data[-width:]:
        raise PackedObjectRejected("invalid Git pack index checksum")
    return data, count


def _entries(data: bytes, count: int, width: int, end: int) -> Iterator[_Entry]:
    ids_end = _INDEX_TABLE_START + count * width
    offsets_start = ids_end + count * 4
    keys = [data[start:start + width] for start in range(_INDEX_TABLE_START, ids_end, width)]
    if any(a >= b for a, b in zip(keys, keys[1:])):
        raise PackedObjectRejected("invalid Git pack index object order")
    checksums = struct.unpack_from(f">{count}I", data, ids_end)
    offsets = struct.unpack_from(f">{count}I", data, offsets_start)
    ordered = sorted(zip(offsets, keys, checksums))
    boundary = end
    for offset, oid, crc in reversed(ordered):
        if not 12 <= offset < boundary:
            raise PackedObjectRejected("invalid Git pack index offset")
        yield _Entry(oid, offset, boundary, crc)
        boundary = offset
    if boundary != 12:
        raise PackedObjectRejected("Git pack index has no first entry")


class PackedObjects:
    def __init__(self, objects: int, width: int, cleanup: ExitStack) -> None:
        self.directory = os.open("pack", _DIRECTORY, dir_fd=objects)
        cleanup.callback(os.close, self.directory)
        self.width = width
        self.cleanup = cleanup
        self.packs: dict[str, _Pack] = {}
        pattern = re.compile(rf"pack-[a-f0-9]{{{width * 2}}}\.idx")
        with os.scandir(self.directory) as entries:
            self.indexes = []
            for number, entry in enumerate(entries, 1):
                if number > _DIRECTORY_ENTRY_LIMIT:
                    raise PackedObjectRejected("Git pack directory exceeds limits")
                if pattern.fullmatch(entry.name):
                    self.indexes.append(entry.name)
                    if len(self.indexes) > _PACK_COUNT_LIMIT:
                        raise PackedObjectRejected("Git pack count exceeds limits")

    def read(self, oid: str, kind: str, limit: int) -> bytes:
        identifier = bytes.fromhex(oid)
        for name in self.indexes:
            pack = self.packs.get(name)
            if pack is None:
                data, count = _read_pack_index(self.directory, name, self.width)
                width = self.width

                def oid_at(item: int) -> bytes:
                    offset = _INDEX_TABLE_START + item * width
                    return data[offset:offset + width]

                match = bisect_left(range(count), identifier, key=oid_at)
                if match == count or oid_at(match) != identifier:
                    continue
                pack = self._open_pack(name, data, count)
                self.packs[name] = pack
            entry = pack.by_oid.get(identifier)
            if entry is not None:
                return pack.read(entry, kind, limit)
        raise PackedObjectRejected("required Git object is missing from selected repository")

    def _open_pack(self, name: str, data: bytes, count: int) -> _Pack:
        file, length = _regular_file(self.directory, name[:-4] + ".pack", _PACK_LIMIT, self.cleanup)
        width = self.width
        if length < 12 + width or file.read(12) != struct.pack(">4sII", b"PACK", 2, count):
            raise PackedObjectRejected("invalid Git pack header")
        file.seek(length - width)
        digest = file.read(width)
        if digest != data[-2 * width:-width] or digest.hex() != name[5:-4]:
            raise PackedObjectRejected("Git pack and index identities differ")
        entries = tuple(_entries(data, count, width, length - width))
        return _Pack(file, width, {entry.oid: entry for entry in entries}, {entry.offset: entry for entry in entries})
