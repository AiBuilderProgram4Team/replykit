import argparse
import fcntl
import json
import os
import re
import stat
from collections.abc import Callable, Iterator
from contextlib import ExitStack, contextmanager
from dataclasses import asdict, dataclass
from pathlib import Path
from uuid import UUID, uuid4

from services.runtime.harness import _decode
from services.runtime.skill_checkpoint import _checkpoint_directory, _pin
from services.runtime.skill_package import SkillPackagePin


MARKETPLACE_REPORT_LIMIT = 512
_FORMAT = "replykit-marketplace-reports/v1"
_QUEUE_LIMIT = 65_536
_RECORD_LIMIT = 128
_FILE_FLAGS = os.O_NOFOLLOW | os.O_NONBLOCK
_REASONS = frozenset({"security", "privacy", "misleading", "other"})
_FIELDS = {"pin", "archive_digest", "reason"}


class MarketplaceReportsUnavailable(ValueError):
    pass


@dataclass(frozen=True)
class MarketplaceReport:
    pin: SkillPackagePin
    archive_digest: str
    reason: str

    @classmethod
    def from_fields(cls, value: dict) -> "MarketplaceReport":
        digest, reason = value["archive_digest"], value["reason"]
        if not (type(digest) is str and re.fullmatch(r"[0-9a-f]{64}", digest)
                and type(reason) is str and reason in _REASONS):
            raise ValueError("invalid marketplace report metadata")
        return cls(_pin(value["pin"]), digest, reason)

    @classmethod
    def from_wire(cls, raw: bytes) -> "MarketplaceReport":
        value = _decode(raw)
        if type(value) is not dict or value.keys() != _FIELDS:
            raise ValueError("invalid marketplace report fields")
        return cls.from_fields(value)


def _envelope(records: dict[MarketplaceReport, str]) -> dict:
    return {"format": _FORMAT, "reports": [{"report_id": receipt, **asdict(report)} for report, receipt in records.items()]}


class MarketplaceReports:
    def __init__(self, path: Path):
        self._path = path
        self.rows()

    @contextmanager
    def _directory(self) -> Iterator[int]:
        with ExitStack() as cleanup:
            try:
                directory = _checkpoint_directory(self._path, cleanup)
                info = os.fstat(directory)
                if info.st_uid != os.getuid() or info.st_mode & 0o077:
                    raise ValueError("marketplace report queue directory must be private")
            except (OSError, ValueError):
                raise MarketplaceReportsUnavailable("marketplace report queue directory unavailable") from None
            yield directory

    def _read(self, directory: int) -> dict[MarketplaceReport, str]:
        try:
            descriptor = os.open(self._path.name, os.O_RDONLY | _FILE_FLAGS, dir_fd=directory)
            with os.fdopen(descriptor, "rb") as queue:
                info = os.fstat(queue.fileno())
                if (not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1
                        or stat.S_IMODE(info.st_mode) != 0o600 or not 0 < info.st_size <= _QUEUE_LIMIT):
                    raise ValueError("marketplace report queue must be a bounded private file")
                raw = queue.read(_QUEUE_LIMIT + 1)
                if len(raw) != info.st_size or os.fstat(queue.fileno()).st_mtime_ns != info.st_mtime_ns:
                    raise ValueError("marketplace report queue changed during read")
            return _records(raw)
        except (OSError, ValueError, RecursionError):
            raise MarketplaceReportsUnavailable("marketplace report queue unavailable or invalid") from None

    def rows(self) -> list[dict]:
        with self._directory() as directory:
            return _envelope(self._read(directory))["reports"]

    def record(self, report: MarketplaceReport, *, authorize: Callable[[], None]) -> str:
        with self._directory() as directory:
            try:
                fcntl.flock(directory, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except OSError:
                raise MarketplaceReportsUnavailable("marketplace report queue busy") from None
            records = self._read(directory)
            if report in records:
                os.fsync(directory)
                authorize()
                return records[report]
            if len(records) >= _RECORD_LIMIT:
                raise MarketplaceReportsUnavailable("marketplace report queue full")

            identifier = str(uuid4())
            records[report] = identifier
            temporary = f".marketplace-report-{uuid4().hex}"
            try:
                descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | _FILE_FLAGS, 0o600,
                                     dir_fd=directory)
            except OSError:
                raise MarketplaceReportsUnavailable("marketplace report queue is unwritable") from None
            try:
                with os.fdopen(descriptor, "w") as candidate:
                    os.fchmod(candidate.fileno(), 0o600)
                    json.dump(_envelope(records), candidate, separators=(",", ":"), ensure_ascii=True)
                    candidate.flush()
                    os.fsync(candidate.fileno())
                authorize()
                os.replace(temporary, self._path.name, src_dir_fd=directory, dst_dir_fd=directory)
                os.fsync(directory)
            finally:
                try:
                    os.unlink(temporary, dir_fd=directory)
                except FileNotFoundError:
                    pass
            return identifier


def _records(raw: bytes) -> dict[MarketplaceReport, str]:
    value = _decode(raw)
    if type(value) is not dict or value.keys() != {"format", "reports"} or value["format"] != _FORMAT:
        raise ValueError("invalid marketplace report queue format")
    reports = value["reports"]
    if type(reports) is not list or len(reports) > _RECORD_LIMIT:
        raise ValueError("invalid marketplace report count")
    records: dict[MarketplaceReport, str] = {}
    identifiers: set[str] = set()
    for row in reports:
        if type(row) is not dict or row.keys() != _FIELDS | {"report_id"}:
            raise ValueError("invalid stored marketplace report fields")
        identifier = row["report_id"]
        if type(identifier) is not str or len(identifier) != 36:
            raise ValueError("invalid stored marketplace report identifier")
        receipt = UUID(identifier)
        report = MarketplaceReport.from_fields(row)
        if str(receipt) != identifier or receipt.version != 4 or identifier in identifiers or report in records:
            raise ValueError("invalid or duplicate stored marketplace report")
        identifiers.add(identifier)
        records[report] = identifier
    return records


def main() -> None:
    parser = argparse.ArgumentParser(description="Read the operator's private marketplace report queue.")
    parser.add_argument("report_queue", type=Path)
    args = parser.parse_args()
    try:
        reports = MarketplaceReports(args.report_queue).rows()
    except MarketplaceReportsUnavailable:
        parser.error("provide a valid private marketplace report queue")
    print(json.dumps({"format": _FORMAT, "reports": reports}, separators=(",", ":")))


if __name__ == "__main__":
    main()
