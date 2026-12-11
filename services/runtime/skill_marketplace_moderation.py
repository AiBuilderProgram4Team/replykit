import argparse
import fcntl
import json
import os
from contextlib import ExitStack
from dataclasses import asdict
from pathlib import Path
from uuid import UUID, uuid4

from services.runtime.skill_checkpoint import _checkpoint_directory, _pin
from services.runtime.skill_exchange import SkillExchangeRejected
from services.runtime.skill_marketplace_reports import MarketplaceReports
from services.runtime.skill_marketplace_withdrawals import (
    _FORMAT, _LEDGER_LIMIT, _OPEN_FLAGS, _PIN_LIMIT, _read_pins_at, _require_private_directory,
)
from services.runtime.skill_package import SkillPackagePin


def withdraw_report(report_queue: Path, ledger: Path, report_id: UUID) -> dict:
    identifier = str(report_id)
    report = next((row for row in MarketplaceReports(report_queue).rows() if row["report_id"] == identifier), None)
    if report is None:
        raise SkillExchangeRejected("report receipt not found")
    pin = _pin(report["pin"])
    added = _append_pin(ledger, pin)
    return {"report_id": identifier, "pin": asdict(pin), "added": added}


def _append_pin(ledger: Path, pin: SkillPackagePin) -> bool:
    with ExitStack() as cleanup:
        directory = _checkpoint_directory(ledger, cleanup)
        _require_private_directory(directory)
        fcntl.flock(directory, fcntl.LOCK_EX)
        pins = _read_pins_at(directory, ledger.name)
        if pin in pins:
            descriptor = os.open(ledger.name, _OPEN_FLAGS, dir_fd=directory)
            cleanup.callback(os.close, descriptor)
            os.fsync(descriptor)
            os.fsync(directory)
            _require_current_directory(ledger, directory)
            return False

        if len(pins) >= _PIN_LIMIT:
            raise SkillExchangeRejected("withdrawal ledger capacity exhausted")
        ordered = sorted(pins | {pin}, key=lambda item: (item.name, item.version, item.digest))
        payload = json.dumps({"format": _FORMAT, "pins": [asdict(item) for item in ordered]},
                             separators=(",", ":")).encode()
        if len(payload) > _LEDGER_LIMIT:
            raise SkillExchangeRejected("withdrawal ledger capacity exhausted")
        temporary = f".marketplace-withdrawal-{uuid4().hex}"
        descriptor = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600,
                             dir_fd=directory)
        try:
            with os.fdopen(descriptor, "wb") as candidate:
                os.fchmod(candidate.fileno(), 0o600)
                candidate.write(payload)
                candidate.flush()
                os.fsync(candidate.fileno())
            _require_current_directory(ledger, directory)
            os.replace(temporary, ledger.name, src_dir_fd=directory, dst_dir_fd=directory)
            os.fsync(directory)
            _require_current_directory(ledger, directory)
        finally:
            try:
                os.unlink(temporary, dir_fd=directory)
            except FileNotFoundError:
                pass
        return True


def _require_current_directory(ledger: Path, directory: int) -> None:
    with ExitStack() as cleanup:
        current = _checkpoint_directory(ledger, cleanup)
        if not os.path.samestat(os.fstat(directory), os.fstat(current)):
            raise SkillExchangeRejected("withdrawal ledger directory changed")
        _require_private_directory(current)


def _receipt(value: str) -> UUID:
    try:
        receipt = UUID(value)
    except ValueError:
        raise argparse.ArgumentTypeError("expected a canonical report receipt") from None
    if str(receipt) != value or receipt.version != 4:
        raise argparse.ArgumentTypeError("expected a canonical report receipt")
    return receipt


def main() -> None:
    parser = argparse.ArgumentParser(description="Explicitly withdraw the exact revision in a local marketplace report.")
    withdraw = parser.add_subparsers(dest="command", required=True).add_parser("withdraw")
    withdraw.add_argument("--report-queue", type=Path, required=True)
    withdraw.add_argument("--withdrawal-ledger", type=Path, required=True)
    withdraw.add_argument("--report-id", type=_receipt, required=True)
    args = parser.parse_args()
    try:
        result = withdraw_report(args.report_queue, args.withdrawal_ledger, args.report_id)
    except (OSError, ValueError, RecursionError):
        withdraw.error("cannot confirm withdrawal for this receipt and ledger")
    print(json.dumps(result, separators=(",", ":")))


if __name__ == "__main__":
    main()
