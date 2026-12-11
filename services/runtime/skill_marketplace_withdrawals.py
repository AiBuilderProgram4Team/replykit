import os
import stat
from contextlib import ExitStack
from pathlib import Path
from threading import Lock

from services.runtime.harness import _decode
from services.runtime.skill_checkpoint import _checkpoint_directory, _pin
from services.runtime.skill_exchange import SkillExchangeRejected
from services.runtime.skill_package import SkillPackagePin


_FORMAT = "replykit-skill-withdrawals/v1"
_LEDGER_LIMIT = 65_536
_PIN_LIMIT = 128
_OPEN_FLAGS = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK


class SkillMarketplaceWithdrawals:
    def __init__(self, path: Path) -> None:
        self._path = path
        self._lock = Lock()
        self._pins: frozenset[SkillPackagePin] | None = frozenset()
        self.snapshot()

    def snapshot(self) -> frozenset[SkillPackagePin]:
        with self._lock:
            if self._pins is None:
                raise SkillExchangeRejected("withdrawal ledger capacity exhausted")
            try:
                current = _read_pins(self._path)
            except (OSError, ValueError, RecursionError):
                raise SkillExchangeRejected("withdrawal ledger unavailable or invalid") from None
            observed = self._pins | current
            if len(observed) > _PIN_LIMIT:
                self._pins = None
                raise SkillExchangeRejected("withdrawal ledger capacity exhausted")
            self._pins = observed
            return observed


def _read_pins(path: Path) -> frozenset[SkillPackagePin]:
    with ExitStack() as cleanup:
        directory = _checkpoint_directory(path, cleanup)
        return _read_pins_at(directory, path.name)


def _require_private_directory(directory: int) -> None:
    parent = os.fstat(directory)
    if parent.st_uid != os.getuid() or parent.st_mode & 0o022:
        raise SkillExchangeRejected("withdrawal ledger directory is not privately controlled")


def _read_pins_at(directory: int, name: str) -> frozenset[SkillPackagePin]:
    _require_private_directory(directory)
    with ExitStack() as cleanup:
        fd = os.open(name, _OPEN_FLAGS, dir_fd=directory)
        cleanup.callback(os.close, fd)
        before = os.fstat(fd)
        if (not stat.S_ISREG(before.st_mode) or before.st_uid != os.getuid() or before.st_nlink != 1
                or stat.S_IMODE(before.st_mode) != 0o600 or not 0 < before.st_size <= _LEDGER_LIMIT):
            raise SkillExchangeRejected("withdrawal ledger is not a bounded private regular file")
        with os.fdopen(fd, "rb", closefd=False) as file:
            raw = file.read(_LEDGER_LIMIT + 1)
        if len(raw) != before.st_size or os.fstat(fd).st_mtime_ns != before.st_mtime_ns:
            raise SkillExchangeRejected("withdrawal ledger changed during read")
    data = _decode(raw)
    if not isinstance(data, dict) or data.keys() != {"format", "pins"} or data["format"] != _FORMAT:
        raise SkillExchangeRejected("invalid withdrawal ledger format")
    fields = data["pins"]
    if not isinstance(fields, list) or len(fields) > _PIN_LIMIT:
        raise SkillExchangeRejected("invalid withdrawal ledger pin list")
    pins = frozenset(_pin(pin) for pin in fields)
    if len(pins) != len(fields):
        raise SkillExchangeRejected("duplicate withdrawal ledger pin")
    return pins
